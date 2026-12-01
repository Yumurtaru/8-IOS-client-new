import SwiftUI
import UIKit
import CoreLocation

// «Живая карта города» (А5457): полноэкранная карта заведений, акций, очередей, потеряшек, событий и отключений.
// Вход: Главная → «Карта города»; «Мой город» → «На карте»; пост с местом → «На карте». Только при features.city_map.
// Обновление каждые 90 с, пока экран открыт.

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
}

private enum MapRoute {
    case shop(String)
    case post(Int)
}

struct CityMapView: View {
    /// Открыть с центром на месте поста (и маркером).
    var focus: FeedPlace? = nil

    @ObservedObject private var features = FeaturesStore.shared
    @ObservedObject private var session = Session.shared
    @StateObject private var locator = CityLocator()

    @State private var data: CityMapData?
    @State private var loading = true
    @State private var failed = false
    @State private var disabled = false
    @State private var startLat: Double?
    @State private var startLng: Double?
    @State private var startZoom = 12.0

    @State private var onlyOpen = false
    @State private var onlyPromo = false
    @State private var onlyQueue = false
    @State private var showLost = true
    @State private var showEvents = true
    @State private var showOutages = true

    @State private var selection: MapSelection?
    @State private var command: CityMapCommand?
    @State private var commandSeq = 0
    @State private var query = ""
    @State private var userCoord: CLLocationCoordinate2D?
    @State private var route: MapRoute?
    @State private var toast: String?

    private var styleURL: URL { CityMapAPI.styleURL(features.current.cityMapStyle) }

    var body: some View {
        ZStack(alignment: .top) {
            mapLayer
            if startLat != nil {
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
            showToast("Нет доступа к геолокации. Разрешите её в Настройках")
        }
        .navigationDestination(isPresented: Binding(
            get: { route != nil },
            set: { if !$0 { route = nil } }
        )) {
            routeView
        }
    }

    @ViewBuilder private var routeView: some View {
        switch route {
        case .shop(let slug): OrgView(shopSlug: slug)
        case .post(let id): CityPostScreen(postId: id)
        case .none: EmptyView()
        }
    }

    // MARK: Карта

    @ViewBuilder private var mapLayer: some View {
        if let la = startLat, let lo = startLng {
            CityMapCanvas(
                styleURL: styleURL,
                startLat: la, startLng: lo, startZoom: startZoom,
                pins: visiblePins,
                outages: visibleOutages,
                userCoordinate: userCoord,
                command: command,
                onSelectPin: { pinId in selectPin(pinId) },
                onSelectOutage: { id in selectOutage(id) }
            )
            .ignoresSafeArea(edges: .bottom)
        } else if disabled {
            VStack(spacing: YMSpace.md) {
                Text("🗺️").ymFont(44)
                Text("Раздел временно недоступен").font(YMFont.headline).foregroundStyle(YMColor.text)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if failed {
            ErrorRetryView(message: "Не удалось загрузить карту") { reload() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Данные для карты

    private var visiblePins: [CityMapPin] {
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
            out.append(CityMapPin(id: "focus", kind: .place, lat: f.lat, lng: f.lng))
        }
        return out
    }

    private var visibleOutages: [CityMapOutage] {
        guard showOutages, let d = data else { return [] }
        return d.outages
    }

    private func shopPin(_ s: CityMapShop) -> CityMapPin {
        return CityMapPin(id: "shop-\(s.id)", kind: CityMapPinKind.shopKind(s.kind),
                          lat: s.lat, lng: s.lng, closed: !s.openNow, promo: s.promo != nil,
                          queueLevel: s.queue?.level, queueWait: s.queue?.waitMin,
                          logo: s.logo, title: s.name)
    }

    private func feedKind(_ topic: String) -> CityMapPinKind {
        switch topic {
        case "lost": return .lost
        case "found": return .found
        default: return .event
        }
    }

    // MARK: Верх: поиск и слои

    private var overlayTop: some View {
        VStack(alignment: .leading, spacing: 8) {
            searchField
            if !searchResults.isEmpty { resultsList }
            chipsRow
            if failed { staleBanner }
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.top, 8)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(YMColor.muted)
            TextField("Найти заведение", text: $query)
                .font(YMFont.body)
                .submitLabel(.search)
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

    private var searchResults: [CityMapShop] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2, let d = data else { return [] }
        return Array(d.shops.filter { $0.name.localizedCaseInsensitiveContains(q) }.prefix(6))
    }

    private var resultsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(searchResults) { s in
                Button { pickShop(s) } label: {
                    HStack {
                        Text(s.name).font(YMFont.subhead).foregroundStyle(YMColor.text).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
    }

    private var chipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("Открыто сейчас", $onlyOpen)
                chip("Акции", $onlyPromo)
                chip("Очереди", $onlyQueue)
                chip("Потеряшки", $showLost)
                chip("События", $showEvents)
                chip("Отключения", $showOutages)
            }
            .padding(.vertical, 2)
        }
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
    }

    private var staleBanner: some View {
        HStack(spacing: 10) {
            Text("Не удалось обновить карту").font(YMFont.caption).foregroundStyle(YMColor.text)
            Spacer(minLength: 0)
            Button { reload() } label: {
                Text("Повторить").font(YMFont.caption).foregroundStyle(YMColor.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1)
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
            HStack {
                Spacer(minLength: 0)
                Button { Haptics.light(); locator.request() } label: {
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
            if let sel = selection {
                card(sel)
            }
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.bottom, 44)
    }

    private var emptyShopsHint: some View {
        Text("Заведения пока не отмечены на карте — они появятся, когда владельцы укажут адрес")
            .font(YMFont.caption).foregroundStyle(YMColor.text)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: Color.black.opacity(0.10), radius: 4, y: 1)
    }

    @ViewBuilder private func card(_ sel: MapSelection) -> some View {
        switch sel {
        case .shop(let s): shopCard(s)
        case .feed(let f): feedCard(f)
        case .outage(let o): outageCard(o)
        }
    }

    private func cardShell<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
    }

    private func shopCard(_ s: CityMapShop) -> some View {
        cardShell {
            HStack(spacing: 12) {
                logo(s)
                VStack(alignment: .leading, spacing: 3) {
                    Text(s.name).font(YMFont.headline).foregroundStyle(Color.black).lineLimit(2)
                    Text(CityMapText.hours(openNow: s.openNow, openUntil: s.openUntil, opensAt: s.opensAt))
                        .font(YMFont.caption)
                        .foregroundStyle(s.openNow ? YMColor.statusDone : YMColor.muted)
                }
                Spacer(minLength: 24)
            }
            if let p = s.promo {
                Label(p.title, systemImage: "tag.fill")
                    .font(YMFont.caption).foregroundStyle(YMColor.accent)
            }
            if let q = s.queue {
                Label(CityMapText.queue(q), systemImage: "person.2.fill")
                    .font(YMFont.caption).foregroundStyle(Color.black.opacity(0.7))
            }
            HStack(spacing: 10) {
                Button { openShop(s) } label: { Text("Открыть меню") }
                    .buttonStyle(YMPrimaryButtonStyle())
                Button { CityMapLinks.route(lat: s.lat, lng: s.lng, name: s.name) } label: { Text("Как дойти") }
                    .buttonStyle(YMSecondaryButtonStyle())
            }
        }
    }

    private func logo(_ s: CityMapShop) -> some View {
        ZStack {
            Circle().fill(YMUi.accentFill)
            Text(String(s.name.prefix(1)).uppercased())
                .font(.system(size: 20, weight: .heavy)).foregroundStyle(YMPalette.goldInk)
            if let url = API.imageURL(s.logo) {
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

    private func feedCard(_ f: CityMapFeedPoint) -> some View {
        cardShell {
            Text(topicTitle(f.topic)).font(YMFont.caption).foregroundStyle(YMColor.muted)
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
            Text(f.title).font(YMFont.headline).foregroundStyle(Color.black).lineLimit(3)
            Button { openPost(f.postId) } label: { Text("Открыть пост") }
                .buttonStyle(YMPrimaryButtonStyle())
        }
    }

    private func outageCard(_ o: CityMapOutage) -> some View {
        cardShell {
            Text(CityMapText.outageLine(kind: o.kind, to: o.to)).font(YMFont.caption).foregroundStyle(YMColor.muted)
            Text(o.title).font(YMFont.headline).foregroundStyle(Color.black).lineLimit(3)
            Button { openPost(o.postId) } label: { Text("Открыть пост") }
                .buttonStyle(YMPrimaryButtonStyle())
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
        guard let d = data else { return }
        if pinId.hasPrefix("shop-"), let id = Int(pinId.dropFirst(5)), let s = d.shops.first(where: { $0.id == id }) {
            selection = .shop(s)
        } else if pinId.hasPrefix("feed-"), let id = Int(pinId.dropFirst(5)), let f = d.feed.first(where: { $0.postId == id }) {
            selection = .feed(f)
        }
    }

    private func selectOutage(_ id: Int) {
        guard let o = data?.outages.first(where: { $0.postId == id }) else { return }
        selection = .outage(o)
    }

    private func pickShop(_ s: CityMapShop) {
        query = ""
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
    }

    private func onLocated() {
        guard let la = locator.lat, let lo = locator.lng else { return }
        userCoord = CLLocationCoordinate2D(latitude: la, longitude: lo)
        moveTo(lat: la, lng: lo, zoom: 15)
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
        while !Task.isCancelled {
            await load()
            if disabled { return }
            try? await Task.sleep(nanoseconds: 90_000_000_000)
        }
    }

    private func load() async {
        do {
            let d = try await CityMapAPI.fetch(cityId: session.cityId)
            data = d
            failed = false
            loading = false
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
        } catch {
            loading = false
            if let c = error as? CityError, c.isFeatureDisabled {
                disabled = true
            } else if !(error is CancellationError) {
                failed = true
            }
        }
    }
}
