import SwiftUI
import CoreLocation
import UIKit

// «Найти в городе сейчас» (А5454): поиск товара по наличию в магазинах города, подсказки,
// бронь на 1–24 ч, «Мои брони». Вход: Главная → «Найти товар в городе»; вкладка «Поиск» → строка сверху;
// Профиль → «Мои брони».

// MARK: - Геолокация (только по просьбе человека или если разрешение уже есть)

final class CityLocator: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var lat: Double?
    @Published var lng: Double?
    @Published var denied = false
    /// Растёт при каждом новом определении места (для onChange).
    @Published var stamp = 0
    /// Растёт при каждом отказе после нажатия (для onChange: повторные нажатия тоже дают реакцию).
    @Published var deniedStamp = 0
    /// Человек нажал, ждём ответа на системный запрос разрешения.
    private var pending = false
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    private var allowed: Bool {
        let s = manager.authorizationStatus
        return s == .authorizedWhenInUse || s == .authorizedAlways
    }

    /// Разрешение уже есть — тихо определяем место; иначе ничего не спрашиваем.
    func startIfAllowed() {
        if allowed { manager.requestLocation() }
    }

    /// Человек нажал «Рядом».
    func request() {
        let s = manager.authorizationStatus
        if s == .notDetermined {
            pending = true
            manager.requestWhenInUseAuthorization()
        } else if allowed {
            manager.requestLocation()
        } else {
            denyNow()
        }
    }

    /// Человек нажал, но доступа нет: каждое нажатие даёт реакцию (счётчик, а не флаг).
    private func denyNow() {
        denied = true
        deniedStamp += 1
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // iOS зовёт это сразу при создании менеджера — без нажатия человека ничего не делаем.
        guard pending else { return }
        let s = manager.authorizationStatus
        if s == .authorizedWhenInUse || s == .authorizedAlways {
            pending = false
            manager.requestLocation()
        } else if s == .denied || s == .restricted {
            pending = false
            denyNow()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let c = locations.last?.coordinate, CLLocationCoordinate2DIsValid(c) else { return }
        lat = c.latitude
        lng = c.longitude
        stamp += 1
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

// MARK: - Карты и звонок

@MainActor
enum CityMaps {
    /// «Как дойти»: маршрут в Apple Картах по координатам; без координат — по адресу.
    static func route(to shop: CityShopCard) {
        var comps = URLComponents(string: "https://maps.apple.com/")
        if let la = shop.lat, let lo = shop.lng, !(la == 0 && lo == 0) {
            comps?.queryItems = [
                URLQueryItem(name: "daddr", value: "\(la),\(lo)"),
                URLQueryItem(name: "dirflg", value: "d"),
            ]
        } else {
            let q = shop.address.isEmpty ? shop.name : shop.address
            comps?.queryItems = [URLQueryItem(name: "q", value: q)]
        }
        if let url = comps?.url {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    static func call(_ phone: String) {
        let digits = phone.filter { $0.isNumber || $0 == "+" }
        if !digits.isEmpty, let url = URL(string: "tel:" + digits) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
}

// MARK: - Подписи

enum CityFindText {
    static func availability(_ it: CityFindItem) -> String {
        let q = it.qty.map { CityJSON.qtyText($0) } ?? ""
        switch it.availability {
        case "in_stock": return q.isEmpty ? "Есть в наличии" : "Есть \(q) \(it.product.unit)"
        case "low": return q.isEmpty ? "Мало" : "Мало: \(q) \(it.product.unit)"
        default: return "Обычно есть"
        }
    }

    static func hours(_ s: CityShopCard) -> String {
        if s.openNow {
            if let u = s.openUntil, !u.isEmpty { return "Открыто до \(u)" }
            return "Открыто"
        }
        if let a = s.opensAt, !a.isEmpty { return "Откроется в \(a)" }
        return "Закрыто"
    }

    static func distance(_ m: Int?) -> String? {
        guard let d = m, d >= 0 else { return nil }
        if d < 1000 {
            let r = max(10, (d + 5) / 10 * 10)
            return "≈ \(r) м"
        }
        let km = String(format: "%.1f", Double(d) / 1000).replacingOccurrences(of: ".", with: ",")
        return "≈ \(km) км"
    }

    static func updated(_ it: CityFindItem) -> String? {
        guard it.availability != "usually", let s = it.stockAt else { return nil }
        let a = CityJSON.ago(s)
        return a.isEmpty ? nil : "обновлено \(a)"
    }
}

// MARK: - Экран поиска

private enum FindSheet: Identifiable {
    case reserve(CityFindItem)
    case login
    case scanner

    var id: String {
        switch self {
        case .reserve(let it): return "reserve-\(it.id)"
        case .login: return "login"
        case .scanner: return "scanner"
        }
    }
}

struct CityFindView: View {
    @ObservedObject private var session = Session.shared
    @StateObject private var locator = CityLocator()

    @State private var q = ""
    @State private var searchedQ = ""
    @State private var sort = "relevance"
    @State private var openNow = false
    @State private var items: [CityFindItem] = []
    @State private var nextCursor: String?
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    @State private var disabled = false
    @State private var suggestions: [String] = []
    @State private var wantNear = false
    @State private var sheet: FindSheet?
    @State private var productRoute: Int?
    @State private var toast: String?
    @State private var gen = 0
    @FocusState private var focused: Bool

    private var trimmed: String { q.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasGeo: Bool { locator.lat != nil && locator.lng != nil }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: YMSpace.md) {
                if disabled {
                    Text("Раздел временно недоступен")
                        .font(YMFont.headline).foregroundStyle(YMColor.text)
                        .frame(maxWidth: .infinity).padding(.top, 60)
                } else {
                    searchBar
                    chips
                    if showSuggestions { suggestBlock }
                    resultsBlock
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationBarHidden(false)
        .navigationTitle("Найти в городе")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: q) { await loadSuggestions() }
        .onAppear { locator.startIfAllowed() }
        .onChange(of: locator.stamp) { _ in
            if wantNear {
                wantNear = false
                sort = "near"
            }
            if !searchedQ.isEmpty { startSearch() }
        }
        .onChange(of: locator.deniedStamp) { _ in
            if wantNear {
                wantNear = false
                toast = "Нет доступа к геолокации. Разрешите её в настройках телефона"
            }
        }
        .errorToast($toast)
        .sheet(item: $sheet) { s in
            sheetContent(s)
        }
        .navigationDestination(isPresented: Binding(
            get: { productRoute != nil },
            set: { if !$0 { productRoute = nil } }
        )) {
            if let id = productRoute { ProductView(id: id) }
        }
    }

    // MARK: Поле

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(focused ? YMColor.accent : YMColor.muted)
            TextField("Что нужно найти? Например, молоко", text: $q)
                .font(YMFont.body)
                .foregroundStyle(YMColor.text)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($focused)
                .onSubmit { startSearch() }
            if !q.isEmpty {
                Button { clear() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(YMColor.muted)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Очистить")
            }
            if BarcodeScanner.isAvailable {
                Button { focused = false; sheet = .scanner } label: {
                    Image(systemName: "barcode.viewfinder").foregroundStyle(YMColor.muted)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Сканировать штрихкод")
            }
        }
        .padding(.horizontal, 15)
        .frame(minHeight: 46)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                .strokeBorder(focused ? YMColor.accent : YMColor.hairline, lineWidth: focused ? 1.5 : 1)
        )
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("Сначала подходящие", selected: sort == "relevance") { setSort("relevance") }
                chip("Подешевле", selected: sort == "cheap") { setSort("cheap") }
                chip("Рядом", selected: sort == "near") { nearTapped() }
                chip("Открыто сейчас", selected: openNow) { openNow.toggle(); if !searchedQ.isEmpty { startSearch() } }
            }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button { Haptics.selection(); action() } label: {
            Text(title)
                .font(YMFont.subhead)
                .foregroundStyle(selected ? YMPalette.goldInk : YMColor.text)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(selected ? YMUi.accentFill : YMColor.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(YMColor.hairline, lineWidth: selected ? 0 : 1))
        }
        .buttonStyle(.plain)
    }

    private func setSort(_ s: String) {
        sort = s
        if !searchedQ.isEmpty { startSearch() }
    }

    private func nearTapped() {
        if hasGeo {
            setSort("near")
        } else {
            wantNear = true
            locator.request()
        }
    }

    private func clear() {
        q = ""
        searchedQ = ""
        items = []
        nextCursor = nil
        error = nil
        suggestions = []
        gen += 1
    }

    // MARK: Подсказки

    private var showSuggestions: Bool {
        focused && trimmed.count >= 2 && !suggestions.isEmpty
    }

    private var suggestBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(suggestions, id: \.self) { s in
                Button { pick(s) } label: {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(YMColor.muted)
                        Text(s).font(YMFont.body).foregroundStyle(YMColor.text)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .ymCard(radius: 16)
    }

    private func pick(_ s: String) {
        q = s
        focused = false
        suggestions = []
        startSearch()
    }

    private func loadSuggestions() async {
        let t = trimmed
        if t.count < 2 { suggestions = []; return }
        try? await Task.sleep(nanoseconds: 250_000_000)
        if Task.isCancelled { return }
        if let list = try? await CityAPI.suggest(q: t, cityId: session.cityId) {
            if Task.isCancelled { return }
            suggestions = Array(list.prefix(8))
        }
    }

    // MARK: Результаты

    @ViewBuilder private var resultsBlock: some View {
        if loading && items.isEmpty {
            ForEach([-1, -2, -3], id: \.self) { _ in  // отрицательные id: в Lazy-стеке не совпадут с id результатов
                SkeletonBox(radius: YMRadius.card).frame(height: 150)
            }
        } else if let e = error, items.isEmpty {
            ErrorRetryView(message: e) { startSearch() }
                .frame(maxWidth: .infinity).padding(.top, YMSpace.xl)
        } else if searchedQ.isEmpty {
            hint
        } else if items.isEmpty {
            VStack(spacing: YMSpace.sm) {
                Text("🔎").ymFont(40)
                Text("Ничего не нашлось").font(YMFont.headline).foregroundStyle(YMColor.text)
                Text("Попробуйте другое слово или уберите фильтр «Открыто сейчас»")
                    .font(YMFont.body).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.top, YMSpace.xxxl)
        } else {
            ForEach(items) { it in
                CityFindCard(item: it,
                             onReserve: { reserveTapped(it) },
                             onOrder: { productRoute = it.product.id })
                    .onAppear { if it.id == items.last?.id { loadMore() } }
            }
            if loadingMore {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, YMSpace.lg)
            }
        }
    }

    private var hint: some View {
        VStack(spacing: YMSpace.sm) {
            Text("📍").ymFont(40)
            Text("Найдите товар в магазинах города")
                .font(YMFont.headline).foregroundStyle(YMColor.text)
            Text("Покажем, где он есть прямо сейчас. Нужное можно забронировать и забрать в магазине.")
                .font(YMFont.body).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, YMSpace.xxxl)
    }

    private func startSearch() {
        let t = trimmed
        guard t.count >= 2 else { return }
        focused = false
        searchedQ = t
        suggestions = []
        gen += 1
        let myGen = gen
        loading = true
        error = nil
        nextCursor = nil
        Task { await runSearch(cursor: nil, myGen: myGen) }
    }

    private func loadMore() {
        guard let cur = nextCursor, !loadingMore, !loading else { return }
        loadingMore = true
        let myGen = gen
        Task { await runSearch(cursor: cur, myGen: myGen) }
    }

    private func runSearch(cursor: String?, myGen: Int) async {
        if session.cityId == nil {
            error = "Выберите город на главной странице"
            loading = false
            loadingMore = false
            return
        }
        let useSort = (sort == "near" && !hasGeo) ? "relevance" : sort
        do {
            let page = try await CityAPI.find(q: searchedQ, cityId: session.cityId, lat: locator.lat, lng: locator.lng,
                                              sort: useSort, openNow: openNow, cursor: cursor)
            guard myGen == gen else { return }
            if cursor == nil {
                items = page.items
            } else {
                var seen = Set<String>()
                for it in items { seen.insert(it.id) }
                for it in page.items where !seen.contains(it.id) { items.append(it) }
            }
            nextCursor = page.nextCursor
            error = nil
        } catch {
            guard myGen == gen else { return }
            if let c = error as? CityError, c.isFeatureDisabled { disabled = true }
            if cursor == nil { items = [] }
            self.error = CityAPI.message(error)
        }
        if myGen == gen { loading = false; loadingMore = false }
    }

    private func reserveTapped(_ it: CityFindItem) {
        if !session.isLoggedIn { sheet = .login; return }
        sheet = .reserve(it)
    }

    @ViewBuilder
    private func sheetContent(_ s: FindSheet) -> some View {
        switch s {
        case .reserve(let it):
            CityReserveSheet(item: it, onClose: { sheet = nil }, onNeedLogin: { sheet = .login })
        case .login:
            NavigationStack {
                AuthView(onAuthed: { sheet = nil })
            }
            .environmentObject(Session.shared)
        case .scanner:
            BarcodeScannerScreen(onCode: { code in
                q = code
                DispatchQueue.main.async { startSearch() }
            })
        }
    }
}

// MARK: - Карточка результата

struct CityFindCard: View {
    let item: CityFindItem
    let onReserve: () -> Void
    let onOrder: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: YMSpace.md) {
            HStack(alignment: .top, spacing: 12) {
                PhotoPlaceholder(url: API.imageURL(item.product.photo), label: "ФОТО", radius: 12, fit: true, maxPixel: 300)
                    .frame(width: 68, height: 68)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.product.name).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(2)
                    priceRow
                    Text(CityFindText.availability(item))
                        .font(YMFont.subhead)
                        .foregroundStyle(item.availability == "low" ? YMColor.statusPending : YMColor.statusDone)
                    if let u = CityFindText.updated(item) {
                        Text(u).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    }
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.shop.name).font(YMFont.subhead).foregroundStyle(YMColor.text)
                if !item.shop.address.isEmpty {
                    Text(item.shop.address).font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                Text(metaLine).font(YMFont.caption)
                    .foregroundStyle(item.shop.openNow ? YMColor.statusDone : YMColor.muted)
            }
            actions
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
    }

    private var metaLine: String {
        var parts = [CityFindText.hours(item.shop)]
        if let d = CityFindText.distance(item.distanceM) { parts.append(d) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var priceRow: some View {
        if let p = item.price {
            HStack(spacing: 6) {
                Text(Money.format(p)).font(YMFont.headline).foregroundStyle(YMColor.text)
                if let o = item.oldPrice {
                    Text(Money.format(o)).font(YMFont.caption).foregroundStyle(YMColor.muted).strikethrough()
                }
            }
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if item.canReserve {
                    Button { onReserve() } label: { Text("Забронировать") }
                        .buttonStyle(YMPrimaryButtonStyle())
                }
                if item.canDeliver {
                    Button { onOrder() } label: { Text("Заказать") }
                        .buttonStyle(YMSecondaryButtonStyle())
                }
            }
            HStack(spacing: 8) {
                Button { CityMaps.route(to: item.shop) } label: {
                    Label("Как дойти", systemImage: "location")
                        .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.plain)
                if let ph = item.shop.phone, !ph.isEmpty {
                    Button { CityMaps.call(ph) } label: {
                        Label("Позвонить", systemImage: "phone")
                            .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Бронь

struct CityReserveSheet: View {
    let item: CityFindItem
    let onClose: () -> Void
    let onNeedLogin: () -> Void

    @State private var qty: Double = 1
    @State private var key = UUID().uuidString.lowercased()
    @State private var busy = false
    @State private var error: String?
    @State private var done: CityReservation?
    @State private var cancelBusy = false
    @State private var cancelled = false
    @State private var started = false
    /// А5454: потолок одной брони из ответа not_enough_stock (details.available).
    @State private var serverMax: Double? = nil

    private var fractional: Bool {
        let u = item.product.unit.lowercased()
        if u == "кг" || u == "kg" { return true }
        if let q = item.qty, q != q.rounded() { return true }
        return false
    }
    private var step: Double { fractional ? 0.1 : 1 }
    private var minQty: Double { fractional ? 0.1 : 1 }
    private var maxQty: Double {
        let base = item.qty ?? 999
        if let s = serverMax { return max(minQty, min(base, s)) }
        return max(minQty, base)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YMSpace.lg) {
                    if let r = done { successBlock(r) } else { formBlock }
                }
                .padding(YMSpace.xl)
            }
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle(done == nil ? "Бронь" : "Готово")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { onClose() }
                }
            }
            .onAppear {
                if !started {
                    started = true
                    qty = min(maxQty, max(minQty, 1))
                }
            }
        }
    }

    // ── Форма ──
    private var formBlock: some View {
        VStack(alignment: .leading, spacing: YMSpace.lg) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.product.name).font(YMFont.title3).foregroundStyle(YMColor.text)
                Text(item.shop.name).font(YMFont.body).foregroundStyle(YMColor.muted)
                if !item.shop.address.isEmpty {
                    Text(item.shop.address).font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
            HStack {
                Text("Количество").font(YMFont.body).foregroundStyle(YMColor.text)
                Spacer(minLength: 0)
                stepperButton("minus") { change(-step) }
                Text("\(CityJSON.qtyText(qty)) \(item.product.unit)")
                    .font(YMFont.headline).foregroundStyle(YMColor.text)
                    .frame(minWidth: 80)
                stepperButton("plus") { change(step) }
            }
            .padding(14)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            if let t = totalText {
                HStack {
                    Text("Сумма").font(YMFont.body).foregroundStyle(YMColor.muted)
                    Spacer(minLength: 0)
                    Text(t).font(YMFont.headline).foregroundStyle(YMColor.text)
                }
            }
            Text("Оплата в магазине при получении. Бронь держится несколько часов, потом снимается сама.")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
            if let e = error {
                Text(e).font(YMFont.callout).foregroundStyle(YMColor.statusCancel)
            }
            Button { reserve() } label: { Text(busy ? "Бронируем…" : "Забронировать") }
                .buttonStyle(YMPrimaryButtonStyle())
                .disabled(busy)
        }
    }

    private func stepperButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button { Haptics.light(); action() } label: {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(YMUi.text)
                .frame(width: 40, height: 40)
                .background(YMUi.stepperBg, in: Circle())
        }
        .buttonStyle(.plain)
    }

    private func change(_ delta: Double) {
        let next = ((qty + delta) * 10).rounded() / 10
        qty = min(maxQty, max(minQty, next))
    }

    private var totalText: String? {
        guard let p = item.price else { return nil }
        let s = String(format: "%.1f", qty)
        guard let q = Decimal(string: s) else { return nil }
        return Money.format(p * q)
    }

    private func reserve() {
        guard !busy else { return }
        busy = true
        error = nil
        let sendQty = qty
        let sendKey = key
        Task {
            do {
                let r = try await CityAPI.reserve(shopId: item.shop.id, productId: item.product.id, qty: sendQty, key: sendKey)
                done = r
                Haptics.success()
            } catch {
                if let c = error as? CityError {
                    if c.needsLogin { onNeedLogin() }
                    else if c.code == "not_enough_stock", let avail = CityJSON.double(c.details["available"]), avail > 0 {
                        // details.available — максимум для ОДНОЙ брони, а не весь остаток.
                        serverMax = avail
                        qty = min(qty, maxQty)
                        self.error = "Можно забронировать не больше " + CityJSON.qtyText(avail) + " " + item.product.unit
                        key = UUID().uuidString.lowercased()
                    }
                    else {
                        // reserve_daily_limit, reserve_blocked и прочие — готовый текст сервера.
                        self.error = c.message
                        // Окончательный отказ сервера — следующая попытка с новым ключом.
                        if c.status >= 400 && c.status < 500 { key = UUID().uuidString.lowercased() }
                    }
                } else {
                    // Исход неизвестен (нет связи) — повтор пойдёт с тем же ключом.
                    self.error = CityAPI.message(error)
                }
            }
            busy = false
        }
    }

    // ── Успех ──
    private func successBlock(_ r: CityReservation) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.lg) {
            Text(cancelled ? "Бронь отменена" : "Забронировано")
                .font(YMFont.title2).foregroundStyle(YMColor.text)
            if !cancelled {
                Text(successLine(r)).font(YMFont.body).foregroundStyle(YMColor.text)
                VStack(spacing: 6) {
                    Text("Код брони").font(YMFont.caption).foregroundStyle(YMColor.muted)
                    Text(r.pickupCode).ymFont(44, weight: .heavy).foregroundStyle(YMColor.text)
                    Text("Назовите его на кассе").font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                .frame(maxWidth: .infinity)
                .padding(YMSpace.lg)
                .ymCard(radius: 20)
                Button { CityMaps.route(to: r.shop) } label: { Label("Как дойти", systemImage: "location") }
                    .buttonStyle(YMPrimaryButtonStyle())
                Button { cancel(r) } label: { Text(cancelBusy ? "Отменяем…" : "Отменить бронь") }
                    .buttonStyle(YMSecondaryButtonStyle())
                    .disabled(cancelBusy)
            }
            if let e = error {
                Text(e).font(YMFont.callout).foregroundStyle(YMColor.statusCancel)
            }
            Button { onClose() } label: { Text("Готово") }
                .buttonStyle(YMGhostButtonStyle())
        }
    }

    private func successLine(_ r: CityReservation) -> String {
        let t = CityJSON.clock(r.holdUntil)
        let until = t.isEmpty ? "" : " до \(t)"
        return "Забронировано\(until) в «\(r.shop.name)»"
    }

    private func cancel(_ r: CityReservation) {
        guard !cancelBusy else { return }
        cancelBusy = true
        error = nil
        Task {
            do {
                _ = try await CityAPI.cancelReservation(r.id)
                cancelled = true
            } catch {
                self.error = CityAPI.message(error)
            }
            cancelBusy = false
        }
    }
}

// MARK: - Мои брони

struct CityMyReservationsView: View {
    @ObservedObject private var session = Session.shared
    @State private var list: [CityReservation]?
    @State private var error: String?
    @State private var cancelId: Int?
    @State private var askCancel: CityReservation?
    @State private var toast: String?
    @State private var showAuth = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: YMSpace.md) {
                content
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationBarHidden(false)
        .navigationTitle("Мои брони")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: session.isLoggedIn) { await load() }
        .refreshable { await load() }
        .errorToast($toast)
        .confirmationDialog("Отменить бронь?",
                            isPresented: Binding(get: { askCancel != nil }, set: { if !$0 { askCancel = nil } }),
                            titleVisibility: .visible) {
            Button("Отменить бронь", role: .destructive) { doCancel() }
            Button("Не отменять", role: .cancel) {}
        }
        .sheet(isPresented: $showAuth) {
            NavigationStack {
                AuthView(onAuthed: { showAuth = false })
            }
            .environmentObject(Session.shared)
        }
    }

    @ViewBuilder private var content: some View {
        if !session.isLoggedIn {
            VStack(spacing: YMSpace.md) {
                Text("Войдите, чтобы увидеть свои брони").font(YMFont.body).foregroundStyle(YMColor.muted)
                Button { showAuth = true } label: { Text("Войти") }
                    .buttonStyle(YMPrimaryButtonStyle())
            }
            .padding(.top, YMSpace.xl)
        } else if let l = list {
            if l.isEmpty {
                Text("У вас пока нет броней").font(YMFont.body).foregroundStyle(YMColor.muted)
                    .padding(.top, YMSpace.lg)
            } else {
                ForEach(l) { r in card(r) }
            }
        } else if let e = error {
            ErrorRetryView(message: e) { Task { await load() } }
        } else {
            SkeletonBox(radius: YMRadius.card).frame(height: 130)
        }
    }

    private func statusColor(_ s: String) -> Color {
        switch s {
        case "issued": return YMColor.statusDone
        case "cancelled", "expired": return YMColor.statusCancel
        default: return YMColor.accent
        }
    }

    private func card(_ r: CityReservation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.product.name).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(2)
                    Text("\(CityJSON.qtyText(r.qty)) \(r.product.unit) в «\(r.shop.name)»")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                Spacer(minLength: 8)
                Text(r.statusLabel)
                    .ymText(YMText.badge)
                    .foregroundStyle(statusColor(r.status))
                    .padding(.horizontal, 9).padding(.vertical, 3)
                    .background(statusColor(r.status).opacity(0.16), in: Capsule())
            }
            if r.status == "reserved" {
                let t = CityJSON.clock(r.holdUntil)
                Text(t.isEmpty ? "Код брони: \(r.pickupCode)" : "До \(t) · код брони: \(r.pickupCode)")
                    .font(YMFont.body).foregroundStyle(YMColor.text)
                HStack(spacing: 8) {
                    Button { CityMaps.route(to: r.shop) } label: { Text("Как дойти") }
                        .buttonStyle(YMSecondaryButtonStyle())
                    Button { askCancel = r } label: { Text(cancelId == r.id ? "Отменяем…" : "Отменить") }
                        .buttonStyle(YMSecondaryButtonStyle())
                        .disabled(cancelId != nil)
                }
            }
            if let tot = r.total {
                Text("Сумма: \(Money.format(tot))").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
    }

    private func load() async {
        guard session.isLoggedIn else { list = nil; return }
        error = nil
        do {
            list = try await CityAPI.reservations()
        } catch is CancellationError {
            // Обновление прервано.
        } catch {
            if list == nil { self.error = CityAPI.message(error) }
        }
    }

    private func doCancel() {
        guard let r = askCancel else { return }
        askCancel = nil
        cancelId = r.id
        Task {
            do {
                let upd = try await CityAPI.cancelReservation(r.id)
                if var l = list, let i = l.firstIndex(where: { $0.id == r.id }) {
                    l[i] = upd
                    list = l
                }
            } catch {
                toast = CityAPI.message(error)
            }
            cancelId = nil
        }
    }
}
