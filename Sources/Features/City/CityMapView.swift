import SwiftUI
import Combine
import UIKit
import CoreLocation

// «Живая карта города» (А5457): полноэкранная карта заведений, акций, очередей, потеряшек, событий и отключений.
// Вход: Главная → «Карта города»; «Мой город» → «На карте»; пост с местом → «На карте». Только при features.city_map.
// Обновление каждые 90 с, пока экран открыт (и сразу при возврате из фона). Последний ответ хранится на диске:
// карта открывается сразу, свежие данные подтягиваются в фоне.

@MainActor
enum CityMapLinks {
    /// «Как дойти»: маршрут в Apple Картах по координатам.
    static func route(lat: Double, lng: Double, name: String) {
        var comps = URLComponents(string: "https://maps.apple.com/")
        comps?.queryItems = [
            URLQueryItem(name: "daddr", value: "\(lat),\(lng)"),
            URLQueryItem(name: "dirflg", value: "d"),
        ]
        open(comps?.url)
    }

    /// Показать точку во внешних Картах (карта города выключена).
    static func show(lat: Double, lng: Double, label: String) {
        var comps = URLComponents(string: "https://maps.apple.com/")
        comps?.queryItems = [
            URLQueryItem(name: "ll", value: "\(lat),\(lng)"),
            URLQueryItem(name: "q", value: label),
        ]
        open(comps?.url)
    }

    // Другие приложения карт: схемы должны быть в LSApplicationQueriesSchemes (project.yml).
    static var hasYandexMaps: Bool { canOpen("yandexmaps://") }
    static var hasYandexNavi: Bool { canOpen("yandexnavi://") }
    static var has2GIS: Bool { canOpen("dgis://") }

    static func openYandexMaps(lat: Double, lng: Double) {
        open(URL(string: "yandexmaps://maps.yandex.ru/?rtext=~\(lat),\(lng)&rtt=auto"))
    }

    static func openYandexNavi(lat: Double, lng: Double) {
        open(URL(string: "yandexnavi://build_route_on_map?lat_to=\(lat)&lon_to=\(lng)"))
    }

    static func open2GIS(lat: Double, lng: Double) {
        open(URL(string: "dgis://2gis.ru/routeSearch/rsType/car/to/\(lng),\(lat)"))
    }

    /// Запасной вариант без установленных приложений — сайт Яндекс Карт.
    static func openYandexWeb(lat: Double, lng: Double) {
        open(URL(string: "https://yandex.ru/maps/?rtext=~\(lat),\(lng)&rtt=auto"))
    }

    private static func canOpen(_ s: String) -> Bool {
        guard let u = URL(string: s) else { return false }
        return UIApplication.shared.canOpenURL(u)
    }

    private static func open(_ url: URL?) {
        if let u = url {
            UIApplication.shared.open(u, options: [:], completionHandler: nil)
        }
    }
}

private enum MapSelection {
    case shop(CityMapShop)
    case feed(CityMapFeedPoint)
    case outage(CityMapOutage)
    case place(FeedPlace)
}

private enum MapRoute {
    case shop(String)
    case post(Int)
}

private struct CityMapRouteTarget {
    var lat: Double
    var lng: Double
    var name: String
    /// П-91: адрес заведения (если сервер прислал) — показываем в диалоге «Как дойти».
    var address: String? = nil
}

/// Что показывает диалог выбора: приложение для маршрута или список заведений «в этом здании».
private enum CityMapChoice {
    case route(CityMapRouteTarget)
    case group([String])
}

struct CityMapView: View {
    /// Открыть с центром на месте поста (и маркером).
    var focus: FeedPlace? = nil
    /// Пост, с которого открыли карту: если он есть среди точек ленты — его карточка открывается сама.
    var postId: Int? = nil

    /// kM_ios_promos: «Все» из блока «Акции в городе» — карта сразу с включённым «Только акции».
    init(focus: FeedPlace? = nil, postId: Int? = nil, promoOnly: Bool = false) {
        self.focus = focus
        self.postId = postId
        _onlyPromo = State(initialValue: promoOnly)
    }

    @ObservedObject private var features = FeaturesStore.shared
    @ObservedObject private var session = Session.shared
    /// onChange по сети, а не onReceive: тот срабатывает при появлении и при каждом пересчёте body.
    @ObservedObject private var net = NetworkMonitor.shared
    @StateObject private var locator = CityLocator()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var searchFocused: Bool

    @State private var data: CityMapData?
    @State private var loading = true
    @State private var failed = false
    @State private var disabled = false
    @State private var startLat: Double?
    @State private var startLng: Double?
    @State private var startZoom = 12.0
    @State private var shownCity = -1

    @State private var onlyOpen = false
    @State private var onlyPromo = false
    @State private var onlyQueue = false
    @State private var showLost = true
    @State private var showEvents = true
    @State private var showOutages = true
    @State private var showPromoBadges = true
    @State private var showQueueBadges = true
    @State private var showLayers = false

    @State private var pins: [CityMapPin] = []
    @State private var selection: MapSelection?
    @State private var command: CityMapCommand?
    @State private var commandSeq = 0
    @State private var query = ""
    @State private var userCoord: CLLocationCoordinate2D?
    @State private var route: MapRoute?
    @State private var toast: String?
    @State private var choice: CityMapChoice?

    @State private var mapFailed = false
    @State private var reloadToken = 0
    /// Человек уже двигал карту сам — «Где я» в фоне камеру больше не трогает.
    @State private var userTouched = false
    /// Камера уже один раз переехала к человеку сама.
    @State private var autoCentered = false
    /// «Где я» нажата вручную: камеру двигаем всегда.
    @State private var explicitLocate = false
    @State private var openedPost = false
    /// Когда данные карты успешно загружены в последний раз (обновление при возврате из фона — не чаще 30 с).
    @State private var lastLoadAt = Date.distantPast
    @State private var wentBackground = false
    /// Когда получены показанные данные карты (ответ сервера или время файла кэша) — для «данные от …».
    @State private var dataAt: Date?
    /// П-91: когда последний раз приходил ПОЛНЫЙ ответ; между ними — лёгкое обновление part=live.
    @State private var lastFullAt = Date.distantPast
    /// П-91: сервер не знает part=live (вернул полный ответ) — дальше только полные запросы.
    @State private var liveUnsupported = false

    private var styleURL: URL {
        CityMapAPI.styleURL(features.current.cityMapStyle, dark: colorScheme == .dark,
                            darkRaw: features.current.cityMapStyleDark)
    }

    var body: some View {
        baseView
            .confirmationDialog(choiceTitle, isPresented: Binding(
                get: { choice != nil },
                set: { if !$0 { choice = nil } }
            ), titleVisibility: .visible) {
                choiceButtons
            } message: {
                if let m = choiceMessage { Text(m) }
            }
            .sheet(isPresented: $showLayers) { layersSheet }
            .navigationDestination(isPresented: Binding(
                get: { route != nil },
                set: { if !$0 { route = nil } }
            )) {
                routeView
            }
    }

    private var baseView: some View {
        ZStack(alignment: .top) {
            mapLayer
            if startLat != nil && !disabled {
                overlayTop
                overlayBottom
            }
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Карта города")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: session.cityId) { await refreshLoop() }
        .onAppear { applyFocus() }
        .onChange(of: locator.stamp) { _ in onLocated() }
        // Общая карта: при уже выданном разрешении сразу показать «я» (как было). У карты поста — нет: камера на посте.
        .onAppear { if focus == nil { locator.startIfAllowed() } }
        .onChange(of: locator.deniedStamp) { _ in
            explicitLocate = false
            showToast("Нет доступа к геолокации. Разрешите её в Настройках")
        }
        .onChange(of: filterKey) { _ in filtersChanged() }
        .onChange(of: locator.failStamp) { _ in locateFailed() }
        .onChange(of: scenePhase) { phase in scenePhaseChanged(phase) }
        .onChange(of: net.online) { on in
            // Сеть вернулась: не ждём 90-секундного круга — обновляем сразу (но не чаще раза в 5 с).
            if on && !disabled && Date().timeIntervalSince(lastLoadAt) > 5 { reload() }
        }
    }

    /// «Где я» не смогла определить место: сбрасываем флаг (иначе позже камера сама уедет) и говорим об этом.
    /// Тихое определение при входе (explicitLocate = false) молчит.
    private func locateFailed() {
        if !explicitLocate { return }
        explicitLocate = false
        showToast("Не удалось определить место")
    }

    /// Возврат из ФОНА (не из «неактивно» — шторка, вызов): данные могли устареть — обновляем, но не чаще раза в 30 с.
    private func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .background {
            wentBackground = true
            return
        }
        if phase == .active && wentBackground {
            wentBackground = false
            if data != nil && !disabled && Date().timeIntervalSince(lastLoadAt) > 30 { reload() }
        }
    }

    @ViewBuilder private var routeView: some View {
        switch route {
        case .shop(let slug): OrgView(shopSlug: slug, source: "map")
        case .post(let id): CityPostScreen(postId: id)
        case .none: EmptyView()
        }
    }

    // MARK: Карта

    @ViewBuilder private var mapLayer: some View {
        if disabled {
            // Раздел выключен: кэшированную карту не показываем.
            VStack(spacing: YMSpace.md) {
                Text("🗺️").ymFont(44)
                Text("Раздел временно недоступен").font(YMFont.headline).foregroundStyle(YMColor.text)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let la = startLat, let lo = startLng {
            CityMapCanvas(
                styleURL: styleURL,
                startLat: la, startLng: lo, startZoom: startZoom,
                pins: pins,
                outages: visibleOutages,
                userCoordinate: userCoord,
                command: command,
                onSelectPin: { pinId in selectPin(pinId) },
                onSelectOutage: { id in selectOutage(id) },
                selectedPinId: selectedPinId,
                reloadToken: reloadToken,
                onSelectGroup: { ids in choice = .group(ids) },
                onTapEmpty: { tappedEmpty() },
                onUserGesture: { started in if started { userTouched = true } },
                onLoadFailed: { mapFailed = true }
            )
            .ignoresSafeArea(edges: .bottom)
        } else if failed {
            ErrorRetryView(message: "Не удалось загрузить карту") { reload() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Данные для карты

    /// Всё, что меняет набор маркеров на карте: при смене пересчитываем pins один раз, а не в каждом body.
    private var filterKey: String {
        "\(onlyOpen)|\(onlyPromo)|\(onlyQueue)|\(showLost)|\(showEvents)|\(showOutages)|\(showPromoBadges)|\(showQueueBadges)"
    }

    private var visibleOutages: [CityMapOutage] {
        guard showOutages, let d = data else { return [] }
        return d.outages
    }

    private var selectedPinId: String? {
        guard let sel = selection else { return nil }
        switch sel {
        case .shop(let s): return "shop-\(s.id)"
        case .feed(let f): return "feed-\(f.postId)"
        case .place: return "focus"
        case .outage: return nil
        }
    }

    private func recomputePins() {
        var out: [CityMapPin] = []
        if let d = data {
            for s in d.shops {
                if onlyOpen && !s.openNow { continue }
                if onlyPromo && s.promo == nil { continue }
                if onlyQueue && s.queue == nil { continue }
                out.append(shopPin(s))
            }
            for f in d.feed {
                let isLost = f.topic == "lost" || f.topic == "found"
                if isLost && !showLost { continue }
                if !isLost && !showEvents { continue }
                out.append(CityMapPin(id: "feed-\(f.postId)", kind: feedKind(f.topic), lat: f.lat, lng: f.lng))
            }
        }
        if let f = focus {
            // Пост уже есть среди точек ленты — отдельный маркер места не рисуем (два маркера в одной точке).
            var feedShown = false
            if let pid = postId { feedShown = out.contains(where: { $0.id == "feed-\(pid)" }) }
            if !feedShown { out.append(CityMapPin(id: "focus", kind: .place, lat: f.lat, lng: f.lng)) }
        }
        pins = out
    }

    private func filtersChanged() {
        recomputePins()
        revalidateSelection()
    }

    private func shopPin(_ s: CityMapShop) -> CityMapPin {
        return CityMapPin(id: "shop-\(s.id)", kind: CityMapPinKind.shopKind(s.kind),
                          lat: s.lat, lng: s.lng, closed: !s.openNow, promo: s.promo != nil && showPromoBadges,
                          queueLevel: showQueueBadges ? s.queue?.level : nil,
                          queueWait: showQueueBadges ? s.queue?.waitMin : nil,
                          logo: s.logoForPin, title: s.name, approx: s.addressApprox)
    }

    private func feedKind(_ topic: String) -> CityMapPinKind {
        switch topic {
        case "lost": return .lost
        case "found": return .found
        default: return .event
        }
    }

    /// Карточка могла устареть (обновление данных, смена фильтров): берём свежий объект по id или закрываем.
    private func revalidateSelection() {
        guard let sel = selection, let d = data else { return }
        switch sel {
        case .shop(let s):
            if let n = d.shops.first(where: { $0.id == s.id }), pins.contains(where: { $0.id == "shop-\(s.id)" }) {
                selection = .shop(n)
            } else {
                selection = nil
            }
        case .feed(let f):
            if let n = d.feed.first(where: { $0.postId == f.postId }), pins.contains(where: { $0.id == "feed-\(f.postId)" }) {
                selection = .feed(n)
            } else {
                selection = nil
            }
        case .outage(let o):
            if showOutages, let n = d.outages.first(where: { $0.postId == o.postId }) {
                selection = .outage(n)
            } else {
                selection = nil
            }
        case .place:
            break
        }
    }

    /// Хоть один фильтр включён, а заведений на карте нет — подсказка «Сбросить».
    private var noShopsForFilters: Bool {
        guard let d = data, !d.shops.isEmpty, onlyOpen || onlyPromo || onlyQueue else { return false }
        return !pins.contains(where: { $0.id.hasPrefix("shop-") })
    }

    private func resetFilters() {
        onlyOpen = false
        onlyPromo = false
        onlyQueue = false
    }

    // MARK: Верх: поиск и слои

    private var overlayTop: some View {
        VStack(alignment: .leading, spacing: 8) {
            searchField
            if !searchResults.isEmpty {
                resultsList
            } else if searchQuery.count >= 2 {
                nothingFound
            }
            chipsRow
            if failed { staleBanner }
            if mapFailed { mapFailedBanner }
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.top, 8)
    }

    private var searchQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(YMColor.muted)
            TextField("Найти заведение", text: $query)
                .font(YMFont.body)
                .submitLabel(.search)
                .focused($searchFocused)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(YMColor.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Очистить")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
    }

    /// Поиск по названию, виду («аптека», «ресторан») и слову «акция».
    private func matches(_ s: CityMapShop, _ q: String) -> Bool {
        if s.name.localizedCaseInsensitiveContains(q) { return true }
        if let a = s.address, a.localizedCaseInsensitiveContains(q) { return true }
        if CityMapText.kindTitle(s.kind).localizedCaseInsensitiveContains(q) { return true }
        if s.promo != nil && q.lowercased().hasPrefix("акци") { return true }
        return false
    }

    private var searchResults: [CityMapShop] {
        let q = searchQuery
        guard q.count >= 2, let d = data else { return [] }
        return Array(d.shops.filter { matches($0, q) }.prefix(6))
    }

    private var resultsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(searchResults) { s in
                Button { pickShop(s) } label: { resultRow(s) }
                    .buttonStyle(.plain)
            }
        }
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
    }

    private func resultRow(_ s: CityMapShop) -> some View {
        let kind = CityMapPinKind.shopKind(s.kind)
        var meta = CityMapText.hours(openNow: s.openNow, openUntil: s.openUntil, opensAt: s.opensAt)
        if let u = userCoord {
            let m = CLLocation(latitude: u.latitude, longitude: u.longitude)
                .distance(from: CLLocation(latitude: s.lat, longitude: s.lng))
            // Приблизительная геопозиция: грубо («~1 км»), точные метры от неточной точки не показываем.
            meta = "\(meta) · \(locator.isApproximate ? CityMapText.approxDistance(m) : CityMapText.distance(m))"
        }
        return HStack(spacing: 10) {
            Image(systemName: CityMapPinStyle.symbol(kind))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 28, height: 28)
                .background(Color(CityMapPinStyle.color(kind)), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(s.name).font(YMFont.subhead).foregroundStyle(YMColor.text).lineLimit(1)
                Text(meta).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var nothingFound: some View {
        Text("Ничего не найдено")
            .font(YMFont.subhead).foregroundStyle(YMColor.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
    }

    private var chipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                layersButton
                chip("Открыто сейчас", $onlyOpen)
                chip("Только акции", $onlyPromo)
                chip("Только очереди", $onlyQueue)
            }
            .padding(.vertical, 2)
        }
    }

    private var layersButton: some View {
        Button { Haptics.selection(); searchFocused = false; showLayers = true } label: {
            Image(systemName: "square.3.layers.3d")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(YMColor.text)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(YMColor.surface, in: Capsule())
                .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Слои карты")
    }

    private func chip(_ title: String, _ on: Binding<Bool>) -> some View {
        Button { Haptics.selection(); on.wrappedValue.toggle() } label: {
            Text(title)
                .font(YMFont.subhead)
                .foregroundStyle(on.wrappedValue ? YMPalette.goldInk : YMColor.text)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(on.wrappedValue ? YMUi.accentFill : YMColor.surface, in: Capsule())
                .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on.wrappedValue ? .isSelected : [])
    }

    private var staleBanner: some View {
        HStack(spacing: 10) {
            Text(staleText).font(YMFont.caption).foregroundStyle(YMColor.text)
            Spacer(minLength: 0)
            Button { reload() } label: {
                Text("Повторить").font(YMFont.caption).foregroundStyle(YMColor.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1)
    }

    /// «Не удалось обновить карту · данные от 14:05» (другой день — с датой).
    private var staleText: String {
        guard let at = dataAt else { return "Не удалось обновить карту" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = Calendar.current.isDateInToday(at) ? "HH:mm" : "d MMM, HH:mm"
        return "Не удалось обновить карту · данные на \(f.string(from: at))"
    }

    private var mapFailedBanner: some View {
        HStack(spacing: 10) {
            Text("Карта не загрузилась").font(YMFont.caption).foregroundStyle(YMColor.text)
            Spacer(minLength: 0)
            Button { retryMapStyle() } label: {
                Text("Повторить").font(YMFont.caption).foregroundStyle(YMColor.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1)
    }

    private func retryMapStyle() {
        mapFailed = false
        reloadToken += 1
    }

    // MARK: Слои

    private var layersSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Слои карты").font(YMFont.headline).foregroundStyle(YMColor.text)
                Spacer(minLength: 0)
                Button { showLayers = false } label: {
                    Text("Готово").font(YMFont.subhead).foregroundStyle(YMColor.accent)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, YMSpace.lg).padding(.vertical, 14)
            List {
                Section {
                    Toggle("Потеряшки и находки", isOn: $showLost)
                    Toggle("События", isOn: $showEvents)
                    Toggle("Отключения воды, света, газа", isOn: $showOutages)
                    Toggle("Значки акций", isOn: $showPromoBadges)
                    Toggle("Значки очередей", isOn: $showQueueBadges)
                }
                Section {
                    Text("Значок-звезда на заведении — идёт акция. Подпись «свободно» или «≈ N мин» — очередь по данным кассы. Цветной круг на карте — зона отключения.")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
            .listStyle(.insetGrouped)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .modifier(CityMapSheetDetents())
    }

    // MARK: Диалог выбора

    private var choiceTitle: String {
        guard let c = choice else { return "" }
        switch c {
        case .route: return "Как дойти"
        case .group(let ids): return "В этом здании: \(ids.count)"
        }
    }

    private var choiceMessage: String? {
        if case .route(let t)? = choice, let a = t.address, !a.isEmpty { return a }
        return nil
    }

    @ViewBuilder private var choiceButtons: some View {
        switch choice {
        case .route(let t):
            if CityMapLinks.hasYandexMaps {
                Button("Яндекс Карты") { CityMapLinks.openYandexMaps(lat: t.lat, lng: t.lng) }
            }
            if CityMapLinks.hasYandexNavi {
                Button("Яндекс Навигатор") { CityMapLinks.openYandexNavi(lat: t.lat, lng: t.lng) }
            }
            if CityMapLinks.has2GIS {
                Button("2ГИС") { CityMapLinks.open2GIS(lat: t.lat, lng: t.lng) }
            }
            if !CityMapLinks.hasYandexMaps {
                Button("Яндекс Карты в браузере") { CityMapLinks.openYandexWeb(lat: t.lat, lng: t.lng) }
            }
            Button("Apple Карты") { CityMapLinks.route(lat: t.lat, lng: t.lng, name: t.name) }
        case .group(let ids):
            ForEach(ids, id: \.self) { id in
                Button(pinTitle(id)) { selectPin(id) }
            }
        case .none:
            EmptyView()
        }
    }

    private func pinTitle(_ pinId: String) -> String {
        guard let d = data else { return pinId }
        if pinId.hasPrefix("shop-"), let id = Int(pinId.dropFirst(5)), let s = d.shops.first(where: { $0.id == id }) {
            return s.name
        }
        if pinId.hasPrefix("feed-"), let id = Int(pinId.dropFirst(5)), let f = d.feed.first(where: { $0.postId == id }) {
            return f.title.isEmpty ? topicTitle(f.topic) : f.title
        }
        return "Место на карте"
    }

    private func askRoute(lat: Double, lng: Double, name: String, address: String? = nil) {
        choice = .route(CityMapRouteTarget(lat: lat, lng: lng, name: name, address: address))
    }

    // MARK: Низ: «Где я», подсказка, карточка

    private var overlayBottom: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            if let t = toast {
                Text(t)
                    .font(YMFont.caption).foregroundStyle(Color.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.75), in: Capsule())
            }
            if selection == nil, let d = data, d.shops.isEmpty { emptyShopsHint }
            if selection == nil && noShopsForFilters { noMatchesHint }
            HStack {
                Spacer(minLength: 0)
                Button { locateMe() } label: {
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
            if let sel = selection {
                card(sel)
            }
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.bottom, 44)
    }

    private func locateMe() {
        Haptics.light()
        explicitLocate = true
        // Свежая точка (< 2 мин) отдаётся сразу, без нового запроса к GPS.
        locator.requestNear()
    }

    private var emptyShopsHint: some View {
        Text("Заведения пока не отмечены на карте — они появятся, когда владельцы укажут адрес")
            .font(YMFont.caption).foregroundStyle(YMColor.text)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1)
    }

    private var noMatchesHint: some View {
        HStack(spacing: 10) {
            Text("Ничего не подходит под фильтры").font(YMFont.caption).foregroundStyle(YMColor.text)
            Button { resetFilters() } label: {
                Text("Сбросить").font(YMFont.caption).foregroundStyle(YMColor.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1)
    }

    @ViewBuilder private func card(_ sel: MapSelection) -> some View {
        switch sel {
        case .shop(let s): shopCard(s)
        case .feed(let f): feedCard(f)
        case .outage(let o): outageCard(o)
        case .place(let p): placeCard(p)
        }
    }

    private func cardShell<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Карточка на токенах темы (в тёмной теме белый фон давал нечитаемый светлый текст).
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(color: Color.black.opacity(0.18), radius: 10, y: 3)
        .overlay(alignment: .topTrailing) {
            Button { selection = nil } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.gray.opacity(0.7))
                    .padding(8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Закрыть")
        }
        // Свайп вниз закрывает карточку.
        .gesture(
            DragGesture(minimumDistance: 24).onEnded { v in
                if v.translation.height > 50 { selection = nil }
            }
        )
    }

    /// «350 м · пешком ≈ 5 мин» от точки «я»; нет точки — nil.
    private func distanceLine(lat: Double, lng: Double) -> String? {
        guard let u = userCoord else { return nil }
        let m = CLLocation(latitude: u.latitude, longitude: u.longitude)
            .distance(from: CLLocation(latitude: lat, longitude: lng))
        // Приблизительная геопозиция: «~N км» и без «пешком ≈ N мин» от неточной точки.
        if locator.isApproximate { return CityMapText.approxDistance(m) }
        let d = CityMapText.distance(m)
        if m > 5000 { return d }
        return "\(d) · пешком ≈ \(CityMapText.walkMinutes(m)) мин"
    }

    private func shopCard(_ s: CityMapShop) -> some View {
        cardShell {
            HStack(spacing: 12) {
                logo(s)
                VStack(alignment: .leading, spacing: 3) {
                    Text(s.name).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(2)
                    Text(CityMapText.hours(openNow: s.openNow, openUntil: s.openUntil, opensAt: s.opensAt))
                        .font(YMFont.caption)
                        .foregroundStyle(s.openNow ? YMColor.statusDone : YMColor.muted)
                    if let ad = s.address, !ad.isEmpty {
                        Text(ad).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(2)
                    }
                    if let dl = distanceLine(lat: s.lat, lng: s.lng) {
                        Text(dl).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    }
                }
                Spacer(minLength: 24)
            }
            if let p = s.promo {
                Label(p.title, systemImage: "tag.fill")
                    .font(YMFont.caption).foregroundStyle(YMColor.accent)
            }
            if let q = s.queue {
                Label(CityMapText.queue(q), systemImage: "person.2.fill")
                    .font(YMFont.caption).foregroundStyle(YMColor.text.opacity(0.7))
            }
            HStack(spacing: 10) {
                Button { openShop(s) } label: { Text("Открыть меню") }
                    .buttonStyle(YMPrimaryButtonStyle())
                // П-94: частное жильё — точка примерная, маршрут по ней не строим.
                if !s.addressApprox {
                    Button { askRoute(lat: s.lat, lng: s.lng, name: s.name, address: s.address) } label: { Text("Как дойти") }
                        .buttonStyle(YMSecondaryButtonStyle())
                }
            }
            if s.addressApprox {
                Text("Точный адрес — после подтверждения брони")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
        }
    }

    private func logo(_ s: CityMapShop) -> some View {
        ZStack {
            Circle().fill(YMUi.accentFill)
            Text(String(s.name.prefix(1)).uppercased())
                .font(.system(size: 20, weight: .heavy)).foregroundStyle(YMPalette.goldInk)
            if let url = API.imageURL(s.logoForPin) {
                CachedAsyncImage(url: url, maxPixel: 200) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        Color.clear
                    }
                }
                .clipShape(Circle())
            }
        }
        .frame(width: 54, height: 54)
    }

    /// Круг Ф: «Потеряшка · опубликовано 5 дек, 14:30» (даты нет — только тема).
    private func feedCaption(_ f: CityMapFeedPoint) -> String {
        let t = topicTitle(f.topic)
        let d = CityMapText.dateTime(f.createdAt)
        if d.isEmpty { return t }
        return "\(t) · опубликовано \(d)"
    }

    private func feedCard(_ f: CityMapFeedPoint) -> some View {
        cardShell {
            Text(feedCaption(f)).font(YMFont.caption).foregroundStyle(YMColor.muted)
            if let url = API.imageURL(f.photo) {
                CachedAsyncImage(url: url, maxPixel: 600) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        YMUi.photoBg
                    }
                }
                .frame(height: 120)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            Text(f.title).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(3)
            Button { openPost(f.postId) } label: { Text("Открыть пост") }
                .buttonStyle(YMPrimaryButtonStyle())
        }
    }

    private func outageCard(_ o: CityMapOutage) -> some View {
        cardShell {
            Text(CityMapText.outageLine(kind: o.kind, from: o.from, to: o.to)).font(YMFont.caption).foregroundStyle(YMColor.muted)
            Text(o.title).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(3)
            Button { openPost(o.postId) } label: { Text("Открыть пост") }
                .buttonStyle(YMPrimaryButtonStyle())
        }
    }

    /// Место из поста, которого нет среди точек ленты (запись скрыта или без широты в city-map).
    private func placeCard(_ p: FeedPlace) -> some View {
        cardShell {
            Text("Место из записи").font(YMFont.caption).foregroundStyle(YMColor.muted)
            Text(p.caption).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(3)
            if let dl = distanceLine(lat: p.lat, lng: p.lng) {
                Text(dl).font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            Button { askRoute(lat: p.lat, lng: p.lng, name: p.caption) } label: { Text("Как дойти") }
                .buttonStyle(YMSecondaryButtonStyle())
        }
    }

    private func topicTitle(_ t: String) -> String {
        switch t {
        case "lost": return "Потеряшка"
        case "found": return "Нашлось"
        case "event": return "Событие"
        default: return "Запись из «Мой город»"
        }
    }

    // MARK: Действия

    private func selectPin(_ pinId: String) {
        searchFocused = false
        if pinId == "focus", let f = focus {
            selection = .place(f)
            return
        }
        guard let d = data else { return }
        if pinId.hasPrefix("shop-"), let id = Int(pinId.dropFirst(5)), let s = d.shops.first(where: { $0.id == id }) {
            selection = .shop(s)
        } else if pinId.hasPrefix("feed-"), let id = Int(pinId.dropFirst(5)), let f = d.feed.first(where: { $0.postId == id }) {
            selection = .feed(f)
        }
    }

    private func selectOutage(_ id: Int) {
        searchFocused = false
        guard let o = data?.outages.first(where: { $0.postId == id }) else { return }
        selection = .outage(o)
    }

    private func tappedEmpty() {
        searchFocused = false
        selection = nil
    }

    private func pickShop(_ s: CityMapShop) {
        query = ""
        searchFocused = false
        selection = .shop(s)
        moveTo(lat: s.lat, lng: s.lng, zoom: 16)
    }

    private func moveTo(lat: Double, lng: Double, zoom: Double?) {
        commandSeq += 1
        command = CityMapCommand(id: commandSeq, lat: lat, lng: lng, zoom: zoom)
    }

    private func openShop(_ s: CityMapShop) {
        if s.slug.isEmpty { return }
        route = .shop(s.slug)
    }

    private func openPost(_ id: Int) {
        if id > 0 { route = .post(id) }
    }

    private func applyFocus() {
        if let f = focus, startLat == nil {
            startLat = f.lat
            startLng = f.lng
            startZoom = 16
        }
        recomputePins()
    }

    /// Пришла точка человека. Кнопка «Где я» — камера едет всегда. Тихое определение при входе — только ставит
    /// точку «я»; камеру двигает один раз, если карту ещё не трогали и человек в пределах ~30 км от центра города.
    private func onLocated() {
        guard let la = locator.lat, let lo = locator.lng else { return }
        userCoord = CLLocationCoordinate2D(latitude: la, longitude: lo)
        if explicitLocate {
            explicitLocate = false
            // Круг Е (geo №10): человек не в этом городе — точку «я» показываем, а камеру из города не уводим.
            if let sLa = startLat, let sLo = startLng, !isInCity(lat: la, lng: lo, centerLat: sLa, centerLng: sLo) {
                showToast("Вы находитесь за пределами этого города. Карта осталась на городе")
                return
            }
            moveTo(lat: la, lng: lo, zoom: 15)
            if locator.isApproximate {
                showToast("Место определено приблизительно. Включите «Точная геопозиция» в Настройках")
            }
            return
        }
        if focus != nil || userTouched || autoCentered { return }
        guard let sLa = startLat, let sLo = startLng else { return }
        if isInCity(lat: la, lng: lo, centerLat: sLa, centerLng: sLo) {
            autoCentered = true
            moveTo(lat: la, lng: lo, zoom: 15)
        }
    }

    /// П-91: «человек в городе» — по границам bbox, иначе по radius_km от центра; сервер ничего не прислал — прежние 30 км.
    private func isInCity(lat: Double, lng: Double, centerLat: Double, centerLng: Double) -> Bool {
        if let b = data?.bbox { return b.contains(lat: lat, lng: lng) }
        let m = CLLocation(latitude: lat, longitude: lng).distance(from: CLLocation(latitude: centerLat, longitude: centerLng))
        let km = data?.radiusKm ?? 30
        return m <= km * 1000
    }

    private func showToast(_ text: String) {
        toast = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if toast == text { toast = nil }
        }
    }

    // MARK: Загрузка

    private func reload() {
        Task { @MainActor in await load() }
    }

    private func refreshLoop() async {
        // Сначала — последний сохранённый ответ этого города: карта появляется сразу, без ожидания сети.
        let key = session.cityId ?? 0
        if shownCity != -1 && shownCity != key {
            data = nil
            lastFullAt = .distantPast   // другой город: сначала полный ответ, а не part=live поверх его дискового кэша
            selection = nil
            recomputePins()
        }
        if data == nil {
            // Разбор JSON кэша — не на главном потоке; на главный приходит готовая модель.
            let cid = session.cityId
            let cached: CityMapData? = await Task.detached(priority: .userInitiated) { () -> CityMapData? in
                CityMapCache.load(cityId: cid)
            }.value
            if data == nil, !disabled, session.cityId == cid, let c = cached {
                applyData(c, cityKey: key)
                dataAt = CityMapView.cacheFileDate(cityId: cid)
            }
        }
        while !Task.isCancelled {
            await load()
            // Раздел выключен — не выходим навсегда, а редко перепроверяем: включат — карта вернётся сама.
            try? await Task.sleep(nanoseconds: disabled ? 300_000_000_000 : 90_000_000_000)
        }
    }

    private func load() async {
        // Город запоминаем до запроса: пока ответ шёл, его могли сменить — ответ чужого города отбрасываем.
        let requestedCity = session.cityId
        do {
            // П-91: между полными загрузками (раз в 10 минут) — лёгкое part=live (часы, акции, очереди).
            if data != nil, !liveUnsupported, !disabled, Date().timeIntervalSince(lastFullAt) < 600 {
                let live = try await CityMapAPI.fetchLive(cityId: requestedCity)
                if session.cityId != requestedCity { return }
                if let full = live.full {
                    liveUnsupported = true
                    applyData(full, cityKey: requestedCity ?? 0)
                    lastFullAt = Date()
                } else if !live.items.isEmpty, var cur = data {
                    cur.merge(live: live.items)
                    applyData(cur, cityKey: requestedCity ?? 0)
                }
                finishLoad()
                return
            }
            let d = try await CityMapAPI.fetch(cityId: requestedCity)
            if session.cityId != requestedCity { return }
            applyData(d, cityKey: requestedCity ?? 0)
            lastFullAt = Date()
            finishLoad()
        } catch {
            loading = false
            if let c = error as? CityError, c.isFeatureDisabled {
                disabled = true
            } else if !(error is CancellationError) {
                failed = true
            }
        }
    }

    private func finishLoad() {
        lastLoadAt = Date()
        dataAt = lastLoadAt
        failed = false
        disabled = false
        loading = false
    }

    /// Время файла кэша карты (имя файла как в CityMapCache.fileURL).
    private static func cacheFileDate(cityId: Int?) -> Date? {
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let path = dir.appendingPathComponent("yumurta-citymap-\(cityId ?? 0).json").path
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return attrs?[.modificationDate] as? Date
    }

    private func applyData(_ d: CityMapData, cityKey: Int) {
        data = d
        recomputePins()
        // Город сменили, пока карта открыта: камера — на центр нового города (карту поста не трогаем).
        if shownCity != -1 && shownCity != cityKey && focus == nil, let la = d.centerLat, let lo = d.centerLng {
            moveTo(lat: la, lng: lo, zoom: d.zoom)
        }
        shownCity = cityKey
        if startLat == nil, let la = d.centerLat, let lo = d.centerLng {
            startLat = la
            startLng = lo
            startZoom = d.zoom
        }
        if startLat == nil {
            // сервер не прислал центр: берём первое заведение
            if let s = d.shops.first {
                startLat = s.lat
                startLng = s.lng
                startZoom = 12
            }
        }
        if startLat == nil {
            startLat = 55.7558
            startLng = 37.6173
            startZoom = 10
        }
        revalidateSelection()
        openPostCardIfNeeded()
    }

    /// Карта из поста: если пост есть среди точек ленты — сразу его карточка.
    private func openPostCardIfNeeded() {
        if openedPost { return }
        guard let pid = postId, let d = data, let f = d.feed.first(where: { $0.postId == pid }) else { return }
        openedPost = true
        selection = .feed(f)
    }
}

/// Лист «Слои»: на iOS 16+ — средняя высота (presentationDetents есть с 16.0).
private struct CityMapSheetDetents: ViewModifier {
    func body(content: Content) -> some View {
        content.presentationDetents([.medium, .large])
    }
}
