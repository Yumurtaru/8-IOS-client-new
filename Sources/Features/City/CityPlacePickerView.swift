import SwiftUI
import CoreLocation

// «Мой город»: выбор места для записи (А5457). Карта с маркером по центру экрана:
// человек двигает карту, нажимает «Готово» — берётся координата центра. «Где я» — по нажатию.

struct CityPlacePickerView: View {
    /// Уже выбранное место (при правке) — карта открывается на нём.
    var initial: FeedPlace? = nil
    let onDone: (Double, Double) -> Void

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

    private var styleURL: URL {
        CityMapAPI.styleURL(features.current.cityMapStyle, dark: colorScheme == .dark,
                            darkRaw: features.current.cityMapStyleDark)
    }

    private var canDone: Bool {
        !(startIsFallback && !userMoved)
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
                }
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
            if let a = addressText, !a.isEmpty {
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
                .accessibilityLabel("Где я")
            }
            Button { done() } label: { Text("Готово") }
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
        let cid = session.cityId
        let job: Task<Void, Never> = Task { @MainActor in
            await performSearch(q, cityId: cid)
        }
        searchTask = job
    }

    private func performSearch(_ q: String, cityId: Int?) async {
        searching = true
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
        // Тихое определение при входе не должно отбирать карту у человека, который её уже двигает.
        if !explicitLocate && (userMoved || initial != nil) { return }
        explicitLocate = false
        userMoved = true
        commandSeq += 1
        command = CityMapCommand(id: commandSeq, lat: la, lng: lo, zoom: 16)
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
            let text = await addressFor(c)
            if Task.isCancelled { return }
            addressText = text
        }
        geoTask = job
    }

    private func addressFor(_ c: CLLocationCoordinate2D) async -> String? {
        // П-91: адрес с сервера; нет (старый сервер, не нашли, недоступен) — геокодер устройства.
        if let s = await CityMapAPI.reverse(lat: c.latitude, lng: c.longitude, cityId: session.cityId) { return s }
        return await deviceAddress(c)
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
        Task { @MainActor in await prepare() }
    }

    private func prepare() async {
        if startLat != nil { return }
        if let p = initial {
            startLat = p.lat
            startLng = p.lng
            startZoom = 16
            center = p.coordinate
            return
        }
        // Центр и зум города — из сохранённого ответа карты (разбор не на главном потоке): сеть только без кэша.
        let cid = session.cityId
        let cached: CityMapData? = await Task.detached(priority: .userInitiated) { () -> CityMapData? in
            CityMapCache.load(cityId: cid)
        }.value
        if startLat != nil { return }
        if let c = cached, let la = c.centerLat, let lo = c.centerLng {
            startLat = la
            startLng = lo
            startZoom = c.zoom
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
            } else {
                startLat = 55.7558
                startLng = 37.6173
                startZoom = 10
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
