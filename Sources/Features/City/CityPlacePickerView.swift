import SwiftUI
import CoreLocation

// «Мой город»: выбор места для записи (А5457). Карта с маркером по центру экрана:
// человек двигает карту, нажимает «Готово» — берётся координата центра. «Где я» — по нажатию.

struct CityPlacePickerView: View {
    /// Уже выбранное место (при правке) — карта открывается на нём.
    var initial: FeedPlace? = nil
    let onDone: (Double, Double) -> Void
    /// Круг Е (geo №1, №3): точка адреса доставки. «Готово» — только после движения карты (или «Где я», или найденного дома)
    /// и при масштабе от 16; точка вне города — только «Всё равно сохранить»; карта не загрузилась — «Готово» неактивна.
    var addressMode = false
    /// Город адреса на сервере (geo/reverse, карта города). nil — адрес в другом городе, чем в шапке: сервер его не знает.
    var addressCityId: Int? = nil
    /// «Город, улица, дом» — центр карты для адреса в другом городе (геокодер телефона).
    var addressQuery: String? = nil

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var features = FeaturesStore.shared
    @ObservedObject private var session = Session.shared
    @StateObject private var locator = CityLocator()
    @Environment(\.colorScheme) private var colorScheme

    @State private var startLat: Double?
    @State private var startLng: Double?
    @State private var startZoom = 12.0
    @State private var center: CLLocationCoordinate2D?
    @State private var command: CityMapCommand?
    @State private var commandSeq = 0
    @State private var userCoord: CLLocationCoordinate2D?
    @State private var failed = false
    @State private var hint: String?
    /// Карту двигали пальцем (булавка «поднята» пока идёт движение).
    @State private var lifted = false
    @State private var userMoved = false
    /// Центр — запасная Москва (у города нет координат): «Готово» только после сдвига карты.
    @State private var startIsFallback = false
    @State private var explicitLocate = false
    @State private var addressText: String?
    @State private var geoTask: Task<Void, Never>?
    /// П-91: поиск адреса (geo/search).
    @State private var searchText = ""
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool
    /// Режим адреса: масштаб карты, сбой загрузки, точка вне города, «Где я» дал грубую точку.
    @State private var curZoom = 0.0
    @State private var mapFailed = false
    @State private var outOfCity = false
    @State private var approxLocated = false
    private static let minAddressZoom = 16.0

    private var styleURL: URL {
        CityMapAPI.styleURL(features.current.cityMapStyle, dark: colorScheme == .dark,
                            darkRaw: features.current.cityMapStyleDark)
    }

    private var canDone: Bool {
        if addressMode { return addressReady }
        return !(startIsFallback && !userMoved)
    }

    /// Город для geo/reverse и карты: в режиме адреса — город адреса, иначе город шапки.
    private var geoCityId: Int? { addressMode ? addressCityId : session.cityId }

    private var addressReady: Bool {
        guard startLat != nil, !mapFailed, !failed else { return false }
        guard userMoved || initial != nil else { return false }
        return curZoom >= Self.minAddressZoom
    }

    /// Что мешает «Готово» в режиме адреса (объяснение под картой).
    private var readinessHint: String? {
        guard addressMode, startLat != nil, !outOfCity else { return nil }
        if mapFailed { return "Карта не загрузилась — закройте её и откройте снова" }
        if !(userMoved || initial != nil) {
            return approxLocated ? "Место определено приблизительно — передвиньте карту к дому"
                                 : "Передвиньте карту к дому или нажмите «Моё местоположение»"
        }
        if curZoom < Self.minAddressZoom { return "Приблизьте карту, чтобы точнее указать дом" }
        return nil
    }

    var body: some View {
        ZStack {
            mapLayer
            if startLat != nil {
                pinView
                searchBar
                controls
            }
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Место на карте")
        .navigationBarTitleDisplayMode(.inline)
        .task { await prepare() }
        .onChange(of: locator.stamp) { _ in onLocated() }
        .onChange(of: locator.deniedStamp) { _ in
            explicitLocate = false
            showHint("Нет доступа к геолокации. Разрешите её в Настройках")
        }
        .onChange(of: locator.failStamp) { _ in locateFailed() }
    }

    /// «Где я» не смогла определить место: флаг сбрасываем (иначе позже карта сама уедет) и подсказываем.
    /// Тихое определение при входе молчит.
    private func locateFailed() {
        if !explicitLocate { return }
        explicitLocate = false
        showHint("Не удалось определить место")
    }

    private func showHint(_ text: String) {
        hint = text
        let job: Task<Void, Never> = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if hint == text { hint = nil }
        }
        _ = job
    }

    /// Булавка по центру карты. Контейнер игнорирует нижнюю безопасную зону так же, как карта, —
    /// иначе острие булавки не совпадает с координатой, которую берём с центра карты.
    private var pinView: some View {
        ZStack {
            Image(systemName: "mappin")
                .font(.system(size: 36, weight: .bold))
                .foregroundStyle(YMColor.statusCancel)
                .shadow(color: Color.black.opacity(0.3), radius: lifted ? 6 : 3, y: lifted ? 6 : 2)
                .offset(y: lifted ? -26 : -18)
                .animation(.easeOut(duration: 0.15), value: lifted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
    }

    @ViewBuilder private var mapLayer: some View {
        if let la = startLat, let lo = startLng {
            CityMapCanvas(
                styleURL: styleURL,
                startLat: la, startLng: lo, startZoom: startZoom,
                userCoordinate: userCoord,
                command: command,
                clustering: false,
                onCenterChange: { c in centerChanged(c) },
                onUserGesture: { started in
                    if started { userMoved = true }
                    lifted = started
                },
                onLoadFailed: { mapFailed = true },
                onZoomChange: { z in curZoom = z }
            )
            .ignoresSafeArea(edges: .bottom)
        } else if failed {
            ErrorRetryView(message: "Не удалось загрузить карту") { retry() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            if let h = hint {
                Text(h)
                    .font(YMFont.caption).foregroundStyle(Color.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.75), in: Capsule())
            }
            if let rh = readinessHint {
                Text(rh)
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(YMColor.surface, in: Capsule())
            }
            if outOfCity {
                Text("Метка за пределами города. Передвиньте её ближе")
                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(YMColor.surface, in: Capsule())
            } else if let a = addressText, !a.isEmpty {
                Text(a)
                    .font(YMFont.caption).foregroundStyle(YMColor.text)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(YMColor.surface, in: Capsule())
                    .shadow(color: Color.black.opacity(0.12), radius: 4, y: 1)
            }
            HStack {
                Spacer(minLength: 0)
                Button { Haptics.light(); explicitLocate = true; locator.requestNear() } label: {
                    Image(systemName: "location.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(YMColor.accent)
                        .frame(width: 46, height: 46)
                        .background(YMColor.surface, in: Circle())
                        .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Моё местоположение")
            }
            Button { done() } label: { Text(addressMode && outOfCity ? "Всё равно сохранить" : "Готово") }
                .buttonStyle(YMPrimaryButtonStyle())
                .disabled(!canDone)
                .opacity(canDone ? 1 : 0.5)
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.bottom, 44)
    }

    /// П-91: строка поиска адреса сверху. Найдено — камера едет к точке, булавка остаётся по центру.
    private var searchBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(YMColor.muted)
                TextField("Найти адрес", text: $searchText)
                    .font(YMFont.body)
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .onSubmit { runSearch() }
                if searching {
                    ProgressView()
                } else if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(YMColor.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Очистить")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.top, 8)
    }

    private func runSearch() {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.count < 3 { showHint("Введите адрес: улица и дом"); return }
        searchFocused = false
        searchTask?.cancel()
        let cid = geoCityId
        let job: Task<Void, Never> = Task { @MainActor in
            await performSearch(q, cityId: cid)
        }
        searchTask = job
    }

    private func performSearch(_ q: String, cityId: Int?) async {
        searching = true
        // Адрес в другом городе: сервер ищет только в городе шапки — ищем геокодером «город адреса, текст».
        if addressMode && addressCityId == nil {
            let city = (addressQuery ?? "").components(separatedBy: ",").first ?? ""
            let full = city.isEmpty ? q : "\(city), \(q)"
            let marks = try? await CLGeocoder().geocodeAddressString(full)
            if Task.isCancelled { return }
            searching = false
            if let c = marks?.first?.location?.coordinate, CLLocationCoordinate2DIsValid(c) {
                userMoved = true
                commandSeq += 1
                command = CityMapCommand(id: commandSeq, lat: c.latitude, lng: c.longitude, zoom: 17)
            } else {
                showHint("Адрес не найден")
            }
            return
        }
        let r = await CityMapAPI.search(query: q, cityId: cityId)
        if Task.isCancelled { return }
        searching = false
        if r.found {
            userMoved = true
            commandSeq += 1
            command = CityMapCommand(id: commandSeq, lat: r.lat, lng: r.lng, zoom: 17)
            return
        }
        switch r.reason ?? "" {
        case "no_address": showHint("Не нашли такой дом. Уточните адрес")
        case "rate_limited": showHint("Слишком много запросов. Попробуйте чуть позже")
        case "unavailable", "network": showHint("Поиск адреса сейчас недоступен")
        default: showHint("Адрес не найден")
        }
    }

    private func done() {
        let c = center ?? CLLocationCoordinate2D(latitude: startLat ?? 0, longitude: startLng ?? 0)
        onDone(c.latitude, c.longitude)
        dismiss()
    }

    private func onLocated() {
        guard let la = locator.lat, let lo = locator.lng else { return }
        userCoord = CLLocationCoordinate2D(latitude: la, longitude: lo)
        // Адрес в другом городе: тихое определение не переносит камеру на текущее место человека.
        if !explicitLocate && addressMode && addressCityId == nil { return }
        // Тихое определение при входе не должно отбирать карту у человека, который её уже двигает.
        if !explicitLocate && (userMoved || initial != nil) { return }
        let wasExplicit = explicitLocate
        explicitLocate = false
        // Круг Е (geo №5): грубая точка (выключена «Точная геопозиция») — предупреждение; в адресе она
        // не считается выбором дома, карту всё равно нужно передвинуть.
        let approx = locator.isApproximate
        approxLocated = approx
        if approx && wasExplicit { showHint("Место определено приблизительно. Передвиньте карту к дому") }
        // В режиме адреса тихое определение при входе выбором точки не считается: нужен «Где я» или движение карты.
        if !addressMode || (wasExplicit && !approx) { userMoved = true }
        commandSeq += 1
        command = CityMapCommand(id: commandSeq, lat: la, lng: lo, zoom: approx ? 14 : 16)
    }

    private func centerChanged(_ c: CLLocationCoordinate2D) {
        center = c
        scheduleAddress(c)
    }

    /// Адрес под булавкой: запрос после паузы 0,4 с, чтобы не дёргать геокодер на каждом кадре движения.
    private func scheduleAddress(_ c: CLLocationCoordinate2D) {
        geoTask?.cancel()
        let job: Task<Void, Never> = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return }
            let r = await addressFor(c)
            if Task.isCancelled { return }
            addressText = r.text
            outOfCity = r.outOfCity
        }
        geoTask = job
    }

    private func addressFor(_ c: CLLocationCoordinate2D) async -> (text: String?, outOfCity: Bool) {
        if addressMode {
            // Адрес другого города сервер не знает (он считает от города шапки) — только геокодер телефона, без проверки «вне города».
            guard let cid = addressCityId else { return (await deviceAddress(c), false) }
            let r = await CityMapAPI.reverseChecked(lat: c.latitude, lng: c.longitude, cityId: cid)
            if r.outOfCity { return (nil, true) }
            if let s = r.label { return (s, false) }
            return (await deviceAddress(c), false)
        }
        // П-91: адрес с сервера; нет (старый сервер, не нашли, недоступен) — геокодер устройства.
        if let s = await CityMapAPI.reverse(lat: c.latitude, lng: c.longitude, cityId: session.cityId) { return (s, false) }
        return (await deviceAddress(c), false)
    }

    /// Адрес в другом городе: центр карты — по тексту «город, улица, дом» (сначала целиком, затем один город).
    private func geocodeAddressQuery(_ q: String) async -> CLLocationCoordinate2D? {
        var tries = [q]
        if let first = q.components(separatedBy: ",").first, first != q { tries.append(first) }
        for t in tries {
            if let marks = try? await CLGeocoder().geocodeAddressString(t),
               let c = marks.first?.location?.coordinate, CLLocationCoordinate2DIsValid(c) {
                return c
            }
        }
        return nil
    }

    private func deviceAddress(_ c: CLLocationCoordinate2D) async -> String? {
        let loc = CLLocation(latitude: c.latitude, longitude: c.longitude)
        guard let marks = try? await CLGeocoder().reverseGeocodeLocation(loc), let m = marks.first else { return nil }
        var parts: [String] = []
        if let s = m.thoroughfare, !s.isEmpty {
            if let n = m.subThoroughfare, !n.isEmpty { parts.append("\(s), \(n)") } else { parts.append(s) }
        } else if let n = m.name, !n.isEmpty {
            parts.append(n)
        }
        if let city = m.locality, !city.isEmpty { parts.append(city) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func retry() {
        failed = false
        mapFailed = false
        Task { @MainActor in await prepare() }
    }

    private func prepare() async {
        if startLat != nil { return }
        if let p = initial {
            startLat = p.lat
            startLng = p.lng
            startZoom = 16
            curZoom = 16
            center = p.coordinate
            return
        }
        if addressMode, addressCityId == nil, let q = addressQuery, !q.isEmpty,
           let c = await geocodeAddressQuery(q) {
            if startLat != nil { return }
            startLat = c.latitude
            startLng = c.longitude
            startZoom = 14
            curZoom = 14
            center = c
            return
        }
        // Центр и зум города — из сохранённого ответа карты (разбор не на главном потоке): сеть только без кэша.
        let cid = geoCityId
        let cached: CityMapData? = await Task.detached(priority: .userInitiated) { () -> CityMapData? in
            CityMapCache.load(cityId: cid)
        }.value
        if startLat != nil { return }
        if let c = cached, let la = c.centerLat, let lo = c.centerLng {
            startLat = la
            startLng = lo
            startZoom = c.zoom
            curZoom = c.zoom
            center = CLLocationCoordinate2D(latitude: la, longitude: lo)
            locator.startIfAllowed()
            return
        }
        do {
            // Нужен только центр города: слой «center» (без заведений и ленты) вместо всех заведений.
            let d = try await CityMapAPI.fetch(cityId: cid, layers: "center")
            if startLat != nil { return }
            if let la = d.centerLat, let lo = d.centerLng {
                startLat = la
                startLng = lo
                startZoom = d.zoom
                curZoom = d.zoom
            } else {
                startLat = 55.7558
                startLng = 37.6173
                startZoom = 10
                curZoom = 10
                startIsFallback = true
            }
            if let la = startLat, let lo = startLng {
                center = CLLocationCoordinate2D(latitude: la, longitude: lo)
            }
            // Разрешение на геолокацию уже есть — сразу ставим карту на человека.
            locator.startIfAllowed()
        } catch {
            failed = true
        }
    }
}
