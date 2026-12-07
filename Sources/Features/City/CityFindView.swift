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
    /// Растёт при каждой ошибке определения места (нет сигнала и т.п.).
    @Published var failStamp = 0
    /// Круг Е (geo №5): точность последней точки в метрах (нет — nil) и «Точная геопозиция» выключена.
    @Published var accuracy: Double?
    @Published var reducedAccuracy = false
    /// Последняя определённая точка грубая — для карточек, где нет доступа к самому locator.
    static var lastApproximate = false
    /// Точка приблизительная: выключена «Точная геопозиция» или ошибка больше 500 м.
    var isApproximate: Bool { reducedAccuracy || (accuracy ?? 0) > 500 }

    private func noteAccuracy(_ loc: CLLocation) {
        accuracy = loc.horizontalAccuracy >= 0 ? loc.horizontalAccuracy : nil
        reducedAccuracy = manager.accuracyAuthorization == .reducedAccuracy
        CityLocator.lastApproximate = isApproximate
    }
    /// Человек нажал, ждём ответа на системный запрос разрешения.
    private var pending = false
    private let manager = CLLocationManager()
    /// Когда определена последняя точка (не @Published: нужна только экрану при возврате).
    private(set) var fixedAt: Date?

    /// Точки нет или она старше 2 минут — стоит обновить.
    var isStale: Bool {
        guard lat != nil, let t = fixedAt else { return true }
        return Date().timeIntervalSince(t) > 120
    }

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
        if let l = locations.last { noteAccuracy(l) }
        lat = c.latitude
        lng = c.longitude
        fixedAt = Date()
        stamp += 1
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Растёт только при сбое запроса точки; для карты ничего не меняется (она на него не смотрит).
        failStamp += 1
    }

    /// «Рядом» в поиске: свежая (< 2 мин) точка отдаётся сразу, без нового запроса к GPS.
    func requestNear() {
        if allowed, let loc = manager.location,
           Date().timeIntervalSince(loc.timestamp) < 120,
           CLLocationCoordinate2DIsValid(loc.coordinate) {
            noteAccuracy(loc)
            lat = loc.coordinate.latitude
            lng = loc.coordinate.longitude
            fixedAt = loc.timestamp
            stamp += 1
            return
        }
        request()
    }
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
        // Приблизительная геопозиция: «~1 км» вместо «≈ 350 м» (как на Android).
        if CityLocator.lastApproximate { return "~\(max(1, Int((Double(d) / 1000).rounded()))) км" }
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

    /// «магазине / магазинах» для «Нашлось в N …».
    static func shopsWord(_ n: Int) -> String {
        n % 10 == 1 && n % 100 != 11 ? "магазине" : "магазинах"
    }

    /// «час / часа / часов» для срока брони.
    static func hoursWord(_ n: Int) -> String {
        let m10 = n % 10
        let m100 = n % 100
        if m10 == 1 && m100 != 11 { return "час" }
        if m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14) { return "часа" }
        return "часов"
    }

    /// Бронь просрочена по часам: hold_until уже в прошлом, а статус ещё «reserved».
    static func holdPassed(_ r: CityReservation) -> Bool {
        guard r.status == "reserved", let d = CityJSON.date(r.holdUntil) else { return false }
        return d < Date()
    }

    /// Потолок одной брони — как на сервере: min(10, 50% свободного, но не меньше одной единицы).
    static func reserveCap(avail: Double?, fractional: Bool) -> Double {
        guard let a = avail, a > 0 else { return 10 }
        let minUnit = fractional ? 0.1 : 1.0
        var cap = min(10.0, max(a * 0.5, min(a, minUnit)))
        if !fractional { cap = cap.rounded(.down) }
        return max(minUnit, (cap * 1000).rounded() / 1000)
    }
}

// MARK: - История запросов

enum CityFindHistory {
    private static let key = "city_find_history"

    static func load() -> [String] {
        (UserDefaults.standard.array(forKey: key) as? [String]) ?? []
    }

    static func add(_ s: String) -> [String] {
        var list = load().filter { $0.lowercased() != s.lowercased() }
        list.insert(s, at: 0)
        if list.count > 10 { list = Array(list.prefix(10)) }
        UserDefaults.standard.set(list, forKey: key)
        return list
    }

    static func remove(_ s: String) -> [String] {
        let list = load().filter { $0 != s }
        UserDefaults.standard.set(list, forKey: key)
        return list
    }

    /// Выход / вход другого человека: чужие запросы не показываем.
    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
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
    @State private var suggestions: [CityFindSuggestion] = []
    /// П-91: фильтры «В наличии» и «Можно забронировать» (серверные in_stock / reservable).
    @State private var inStockOnly = false
    @State private var reservableOnly = false
    /// П-91: «Часто ищут» на пустом поле. Нет ручки (старый сервер) — пусто, блок не показываем.
    @State private var popular: [CityFindPopular] = []
    @State private var popularCity = 0
    @State private var wantNear = false
    @State private var sheet: FindSheet?
    @State private var productRoute: Int?
    @State private var toast: String?
    @State private var gen = 0
    /// Ошибка подгрузки следующей страницы (первая страница при этом остаётся на экране).
    @State private var moreError = false
    /// Показать «Настройки» рядом с чипами (геолокация запрещена).
    @State private var showSettings = false
    /// Сколько магазинов нашлось (meta.groups); 0 — неизвестно.
    @State private var groups = 0
    /// Недавние запросы (UserDefaults, не больше 10).
    @State private var history: [String] = CityFindHistory.load()
    /// Текст, выбранный из подсказки/скана: по нему подсказки не запрашиваем.
    @State private var skipSuggestFor = ""
    /// После брони выдача устарела — обновим при закрытии листа.
    @State private var needRefresh = false
    /// Город, в котором запущен текущий поиск: подгрузка идёт им же, а не текущим городом сессии.
    @State private var searchCity: Int?
    /// Уходила ли в последний поиск точка пользователя (первая точка после поиска перезапускает его).
    @State private var searchUsedGeo = false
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
                    if showSettings { settingsRow }
                    if showSuggestions { suggestBlock }
                    if showHistory { historyBlock }
                    if showPopular { popularBlock }
                    if loading && !items.isEmpty {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    resultsBlock
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .scrollDismissesKeyboard(.immediately)
        .background(YMColor.bg.ignoresSafeArea())
        .navigationBarHidden(false)
        .navigationTitle("Найти в городе")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                NavigationLink {
                    CityMyReservationsView()
                } label: {
                    Text("Мои брони")
                }
            }
        }
        .task(id: q) { await loadSuggestions() }
        .task(id: session.cityId) { await loadPopular() }
        .onAppear { if locator.isStale { locator.startIfAllowed() } }
        .onChange(of: locator.stamp) { _ in locationUpdated() }
        .onChange(of: session.cityId) { _ in rerun() }
        .onChange(of: locator.deniedStamp) { _ in
            if wantNear {
                wantNear = false
                showSettings = true
                toast = "Нет доступа к геолокации. Разрешите её в настройках телефона"
            }
        }
        .onChange(of: locator.failStamp) { _ in
            if wantNear {
                wantNear = false
                toast = "Не удалось определить место"
            }
        }
        .errorToast($toast)
        .sheet(item: $sheet, onDismiss: { refreshAfterSheet() }) { s in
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
                chip("Открыто сейчас", selected: openNow) { toggleOpenNow() }
                chip("В наличии", selected: inStockOnly) { toggleInStock() }
                chip("Можно забронировать", selected: reservableOnly) { toggleReservable() }
            }
        }
    }

    private func toggleInStock() {
        inStockOnly.toggle()
        rerun()
    }

    private func toggleReservable() {
        reservableOnly.toggle()
        rerun()
    }

    private func toggleOpenNow() {
        openNow.toggle()
        rerun()
    }

    /// Пришла новая точка: поиск перезапускаем только для «Рядом» или если первый поиск ушёл без точки.
    private func locationUpdated() {
        showSettings = false
        var force = false
        if wantNear {
            wantNear = false
            sort = "near"
            // Приблизительная геопозиция: предупреждаем, расстояния ниже будут грубыми («~1 км»).
            if locator.isApproximate { toast = "Место определено приблизительно. Расстояния показаны грубо" }
            force = true
        }
        if sort == "near" || !searchUsedGeo { force = true }
        if force { rerun() }
    }

    /// Геолокация запрещена: ведём в настройки приложения.
    private var settingsRow: some View {
        Button { openAppSettings() } label: {
            Label("Открыть настройки геолокации", systemImage: "gearshape")
                .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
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
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func setSort(_ s: String) {
        sort = s
        rerun()
    }

    private func nearTapped() {
        if hasGeo {
            setSort("near")
        } else {
            wantNear = true
            locator.requestNear()
        }
    }

    private func clear() {
        q = ""
        searchedQ = ""
        items = []
        nextCursor = nil
        error = nil
        suggestions = []
        // Иначе после крестика во время загрузки навсегда остаётся скелетон.
        loading = false
        loadingMore = false
        moreError = false
        groups = 0
        gen += 1
    }

    // MARK: История запросов

    private var showHistory: Bool {
        focused && trimmed.isEmpty && !history.isEmpty
    }

    private var historyBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(history, id: \.self) { s in
                historyRow(s)
            }
        }
        .ymCard(radius: 16)
    }

    private func historyRow(_ s: String) -> some View {
        HStack(spacing: 0) {
            Button { pick(s) } label: {
                HStack {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(YMColor.muted)
                    Text(s).font(YMFont.body).foregroundStyle(YMColor.text)
                    Spacer(minLength: 0)
                }
                .padding(.leading, 14).padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { history = CityFindHistory.remove(s) } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(YMColor.muted)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Удалить из истории")
        }
    }

    // MARK: Подсказки

    private var showSuggestions: Bool {
        focused && trimmed.count >= 2 && !suggestions.isEmpty
    }

    private var suggestBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(suggestions) { sg in
                Button { pick(sg.text) } label: {
                    HStack {
                        Image(systemName: sg.symbol).foregroundStyle(YMColor.muted)
                        Text(sg.text).font(YMFont.body).foregroundStyle(YMColor.text)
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

    // MARK: Часто ищут

    private var showPopular: Bool {
        focused && trimmed.isEmpty && !popular.isEmpty
    }

    private var popularBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Часто ищут")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
                .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 4)
            ForEach(popular) { p in
                Button { pick(p.text) } label: {
                    HStack {
                        Image(systemName: "flame").foregroundStyle(YMColor.muted)
                        Text(p.text).font(YMFont.body).foregroundStyle(YMColor.text)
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

    private func loadPopular() async {
        guard let cid = session.cityId, cid > 0 else { popular = []; return }
        if popularCity != cid { popular = []; popularCity = cid }   // не показывать «Часто ищут» прежнего города
        if let list = try? await CityAPI.popular(cityId: cid) {
            if Task.isCancelled { return }
            popular = list
        }
    }

    private func pick(_ s: String) {
        skipSuggestFor = s.trimmingCharacters(in: .whitespacesAndNewlines)
        q = s
        focused = false
        suggestions = []
        startSearch()
    }

    private func loadSuggestions() async {
        let t = trimmed
        if t.count < 2 { suggestions = []; return }
        // Текст только что выбран из подсказки/истории/скана — подсказки не нужны.
        if t == skipSuggestFor { return }
        // Текст изменили руками — пропуск снят: если снова наберут тот же запрос, подсказки покажутся.
        skipSuggestFor = ""
        try? await Task.sleep(nanoseconds: 250_000_000)
        if Task.isCancelled { return }
        if let list = try? await CityAPI.suggestions(q: t, cityId: session.cityId) {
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
            ErrorRetryView(message: e) { rerun() }
                .frame(maxWidth: .infinity).padding(.top, YMSpace.xl)
        } else if searchedQ.isEmpty {
            hint
        } else if items.isEmpty {
            VStack(spacing: YMSpace.sm) {
                Text("🔎").ymFont(40)
                Text("Ничего не нашлось").font(YMFont.headline).foregroundStyle(YMColor.text)
                Text(emptyHint)
                    .font(YMFont.body).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity).padding(.top, YMSpace.xxxl)
        } else {
            if groups > 0 {
                Text("Нашлось в \(groups) \(CityFindText.shopsWord(groups))")
                    .font(YMFont.subhead).foregroundStyle(YMColor.muted)
            }
            ForEach(items) { it in
                CityFindCard(item: it,
                             onReserve: { reserveTapped(it) },
                             onOrder: { productRoute = it.product.id })
                    .onAppear { if nearEnd(it) { loadMore() } }
            }
            if loadingMore {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, YMSpace.lg)
            }
            if moreError {
                moreErrorRow
            }
        }
    }

    private var emptyHint: String {
        if openNow || inStockOnly || reservableOnly { return "Попробуйте другое слово или уберите фильтры" }
        return "Попробуйте другое слово"
    }

    /// Карточка среди последних пяти — пора подгружать следующую страницу.
    private func nearEnd(_ it: CityFindItem) -> Bool {
        items.suffix(5).contains(where: { $0.id == it.id })
    }

    private var moreErrorRow: some View {
        HStack(spacing: 8) {
            Text("Не удалось загрузить ещё")
                .font(YMFont.subhead).foregroundStyle(YMColor.muted)
            Button { loadMore() } label: {
                Text("Повторить").font(YMFont.subhead).foregroundStyle(YMColor.accent)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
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

    /// Новый поиск по тексту из поля (Enter, подсказка, история, скан). saveHistory = false для штрихкодов.
    private func startSearch(saveHistory: Bool = true) {
        let t = trimmed
        guard t.count >= 2 else { return }
        focused = false
        suggestions = []
        if saveHistory { history = CityFindHistory.add(t) }
        beginSearch(t)
    }

    /// Повтор того же поиска (фильтры, сортировка, точка, город, «Повторить»): по searchedQ, а не по полю —
    /// поле, фокус и историю не трогаем.
    private func rerun() {
        guard searchedQ.count >= 2 else { return }
        beginSearch(searchedQ)
    }

    private func beginSearch(_ t: String) {
        searchedQ = t
        searchCity = session.cityId
        searchUsedGeo = hasGeo
        gen += 1
        let myGen = gen
        loading = true
        loadingMore = false
        moreError = false
        error = nil
        nextCursor = nil
        Task { await runSearch(cursor: nil, myGen: myGen) }
    }

    private func loadMore() {
        guard let cur = nextCursor, !loadingMore, !loading else { return }
        loadingMore = true
        moreError = false
        let myGen = gen
        Task { await runSearch(cursor: cur, myGen: myGen) }
    }

    private func runSearch(cursor: String?, myGen: Int) async {
        if searchCity == nil {
            error = "Выберите город на главной странице"
            loading = false
            loadingMore = false
            return
        }
        let useSort = (sort == "near" && !hasGeo) ? "relevance" : sort
        do {
            let page = try await CityAPI.find(q: searchedQ, cityId: searchCity, lat: locator.lat, lng: locator.lng,
                                              sort: useSort, openNow: openNow, cursor: cursor,
                                              inStock: inStockOnly, reservable: reservableOnly)
            guard myGen == gen else { return }
            if cursor == nil {
                items = page.items
            } else {
                var seen = Set<String>()
                for it in items { seen.insert(it.id) }
                for it in page.items where !seen.contains(it.id) { items.append(it) }
            }
            nextCursor = page.nextCursor
            if cursor == nil { groups = page.groups }
            error = nil
        } catch {
            guard myGen == gen else { return }
            if let c = error as? CityError, c.isFeatureDisabled { disabled = true }
            if cursor == nil {
                items = []
                groups = 0
                self.error = CityAPI.message(error)
            } else {
                // Первая страница остаётся на экране; ниже — «Повторить».
                moreError = true
            }
        }
        if myGen == gen { loading = false; loadingMore = false }
    }

    /// Лист закрыт; если бронь прошла — остатки в выдаче устарели, обновляем её.
    private func closeReserve() {
        sheet = nil
    }

    /// Бронь создана: если лист уже закрыт (onDismiss прошёл раньше) — обновляем выдачу сразу.
    private func reservedDone() {
        needRefresh = true
        if sheet == nil { refreshAfterSheet() }
    }

    private func refreshAfterSheet() {
        if needRefresh {
            needRefresh = false
            rerun()
        }
    }

    private func reserveTapped(_ it: CityFindItem) {
        if !session.isLoggedIn { sheet = .login; return }
        sheet = .reserve(it)
    }

    @ViewBuilder
    private func sheetContent(_ s: FindSheet) -> some View {
        switch s {
        case .reserve(let it):
            CityReserveSheet(item: it, onClose: { closeReserve() }, onNeedLogin: { sheet = .login },
                             onReserved: { reservedDone() })
        case .login:
            NavigationStack {
                AuthView(onAuthed: { sheet = nil })
            }
            .environmentObject(Session.shared)
        case .scanner:
            BarcodeScannerScreen(onCode: { code in
                skipSuggestFor = code.trimmingCharacters(in: .whitespacesAndNewlines)
                q = code
                // Штрихкод в историю запросов не пишем.
                DispatchQueue.main.async { startSearch(saveHistory: false) }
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
        .contentShape(Rectangle())
        .onTapGesture { onOrder() }  // вся карточка ведёт к товару; кнопки внутри перехватывают нажатие сами
    }

    private var metaLine: String {
        var parts = [CityFindText.hours(item.shop)]
        if let d = CityFindText.distance(item.distanceM) { parts.append(d) }
        return parts.joined(separator: " · ")
    }

    /// Старая цена: при показе за 100 г — тоже за 100 г, иначе как раньше.
    private func oldPriceText(_ d: UnitPriceDisplay?) -> String? {
        if let d { return d.old }
        if let o = item.oldPrice { return Money.format(o) }
        return nil
    }

    @ViewBuilder private var priceRow: some View {
        if let p = item.price {
            let per100 = UnitPrice.of(item)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(per100?.main ?? Money.format(p)).font(YMFont.headline).foregroundStyle(YMColor.text)
                    if let oldText = oldPriceText(per100) {
                        Text(oldText).font(YMFont.caption).foregroundStyle(YMColor.muted).strikethrough()
                            .accessibilityLabel("Старая цена \(oldText)")
                    }
                }
                if let sub = per100?.sub {
                    Text(sub).font(YMFont.caption).foregroundStyle(YMColor.muted)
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
            if item.shop.addressApprox {
                Text("Точный адрес — после подтверждения брони")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            HStack(spacing: 8) {
                if !item.shop.addressApprox {
                    Button { CityMaps.route(to: item.shop) } label: {
                        Label("Как дойти", systemImage: "location")
                            .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.plain)
                }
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
    /// Бронь создана — выдача за листом устарела (необязательный: другие места вызова не меняются).
    var onReserved: (() -> Void)? = nil

    @State private var qty: Double = 1
    /// Круг Т (city №2): необязательный комментарий к брони (сервер читает comment, до 200 знаков).
    @State private var comment = ""
    @State private var errorCode = ""
    @State private var askCancel = false
    @State private var key = UUID().uuidString.lowercased()
    @State private var busy = false
    @State private var error: String?
    @State private var done: CityReservation?
    @State private var cancelBusy = false
    @State private var cancelled = false
    @State private var started = false
    /// А5454: потолок одной брони из ответа not_enough_stock (details.available).
    @State private var serverMax: Double? = nil

    /// Сервер ответил invalid_qty: штучный товар с «весовой» единицей — дальше только целые.
    /// По JSON отличить 5 от 5.0 нельзя (json_encode без PRESERVE_ZERO_FRACTION), поэтому признак выясняем по ответу.
    @State private var forceInt = false

    private var fractional: Bool {
        if forceInt { return false }
        // П-91: сервер сам говорит, дробный ли товар; нет поля — прежняя эвристика по единице.
        if let f = item.qtyFractional { return f }
        let u = item.product.unit.lowercased()
        if u == "кг" || u == "kg" || u == "г" || u == "л" { return true }
        if let q = item.qty, q != q.rounded() { return true }
        return false
    }
    private var step: Double { fractional ? 0.1 : 1 }
    private var minQty: Double { fractional ? 0.1 : 1 }
    private var maxQty: Double {
        // Как на сервере: не больше 10 и не больше половины свободного остатка (но не меньше единицы).
        // П-91: потолок брони от сервера (reserve_max); нет — формула.
        var base = CityFindText.reserveCap(avail: item.qty, fractional: fractional)
        if let m = item.reserveMax { base = m }
        if let q = item.qty, q > 0 { base = min(base, q) }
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
                        .disabled(busy)
                }
            }
            // Пока идёт «Бронируем…», лист не закрываем: иначе бронь создастся «в никуда».
            .interactiveDismissDisabled(busy)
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
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Количество")
            .accessibilityValue("\(CityJSON.qtyText(qty)) \(item.product.unit)")
            .accessibilityAdjustableAction { dir in
                switch dir {
                case .increment: change(step)
                case .decrement: change(-step)
                @unknown default: break
                }
            }
            TextField("Комментарий (необязательно)", text: $comment)
                .font(YMFont.body)
                .padding(14)
                .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                .onChange(of: comment) { v in
                    if v.count > 200 { comment = String(v.prefix(200)) }
                }
            if let t = totalText {
                HStack {
                    Text("Сумма").font(YMFont.body).foregroundStyle(YMColor.muted)
                    Spacer(minLength: 0)
                    Text(t).font(YMFont.headline).foregroundStyle(YMColor.text)
                }
            }
            Text(holdNote)
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
            if let e = error {
                Text(e).font(YMFont.callout).foregroundStyle(YMColor.statusCancel)
                if errorCode == "reserve_limit" {
                    NavigationLink { CityMyReservationsView() } label: {
                        Text("Мои брони").font(YMFont.subhead).foregroundStyle(YMColor.accent)
                    }
                }
            }
            Button { reserve() } label: { Text(busy ? "Бронируем…" : "Забронировать") }
                .buttonStyle(YMPrimaryButtonStyle())
                .disabled(busy)
        }
        // Круг Т (city №2): ключ повтора привязан к содержимому (количество + комментарий), как Android:
        // после обрыва с другим количеством сервер не вернёт прежнюю бронь на старое число.
        .onChange(of: qty) { _ in key = UUID().uuidString.lowercased() }
        .onChange(of: comment) { _ in key = UUID().uuidString.lowercased() }
    }

    /// П-91: срок брони из настроек магазина (shop.reserve_hours); нет — прежний общий текст.
    private var holdNote: String {
        if let h = item.shop.reserveHours {
            return "Оплата в магазине при получении. Бронь держится \(h) \(CityFindText.hoursWord(h)), потом снимается сама."
        }
        return "Оплата в магазине при получении. Бронь держится несколько часов, потом снимается сама."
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
        let s = String(format: "%.3f", qty)
        guard let q = Decimal(string: s) else { return nil }
        return Money.format(p * q)
    }

    private func reserve() {
        guard !busy else { return }
        busy = true
        error = nil
        errorCode = ""
        let sendQty = qty
        let sendKey = key
        let sendComment = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let r = try await CityAPI.reserve(shopId: item.shop.id, productId: item.product.id, qty: sendQty, key: sendKey, comment: sendComment)
                done = r
                onReserved?()
                Haptics.success()
            } catch {
                if let c = error as? CityError {
                    errorCode = c.code
                    if c.needsLogin { onNeedLogin() }
                    else if c.code == "not_enough_stock", let avail = CityJSON.double(c.details["available"]), avail > 0 {
                        // details.available — максимум для ОДНОЙ брони, а не весь остаток.
                        serverMax = avail
                        qty = min(qty, maxQty)
                        self.error = "Можно забронировать не больше " + CityJSON.qtyText(avail) + " " + item.product.unit
                        key = UUID().uuidString.lowercased()
                    }
                    else if c.code == "invalid_qty" {
                        // Сервер считает товар штучным — переключаем на целые и округляем.
                        forceInt = true
                        qty = min(maxQty, max(minQty, qty.rounded()))
                        self.error = c.message
                        key = UUID().uuidString.lowercased()
                    }
                    else {
                        // reserve_daily_limit, reserve_blocked и прочие — готовый текст сервера.
                        self.error = c.message
                        // Окончательный отказ сервера — следующая попытка с новым ключом
                        // (в т.ч. 409 idempotency_conflict). Ключ оставляем только при «busy», 5xx и обрыве:
                        // там исход мог записаться.
                        if c.status >= 400 && c.status < 500 && c.code != "busy" { key = UUID().uuidString.lowercased() }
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
                if !r.shop.addressApprox {
                    Button { CityMaps.route(to: r.shop) } label: { Label("Как дойти", systemImage: "location") }
                        .buttonStyle(YMPrimaryButtonStyle())
                }
                Button { askCancel = true } label: { Text(cancelBusy ? "Отменяем…" : "Отменить бронь") }
                    .buttonStyle(YMSecondaryButtonStyle())
                    .disabled(cancelBusy)
                    .confirmationDialog("Отменить бронь?", isPresented: $askCancel, titleVisibility: .visible) {
                        Button("Отменить бронь", role: .destructive) { cancel(r) }
                        Button("Не отменять", role: .cancel) {}
                    }
            }
            NavigationLink { CityMyReservationsView() } label: {
                Text("Мои брони").font(YMFont.subhead).foregroundStyle(YMColor.accent)
            }
            if let e = error {
                Text(e).font(YMFont.callout).foregroundStyle(YMColor.statusCancel)
            }
            Button { onClose() } label: { Text("Готово") }
                .buttonStyle(YMGhostButtonStyle())
        }
    }

    private func successLine(_ r: CityReservation) -> String {
        let t = r.holdClock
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
                // Круг Т (city №3): бронь уже выдана / в работе (409) — состояние на сервере другое, обновляем выдачу.
                if let c = error as? CityError, c.status == 409 { onReserved?() }
            }
            cancelBusy = false
        }
    }
}

// MARK: - Мои брони

struct CityMyReservationsView: View {
    @ObservedObject private var session = Session.shared
    @Environment(\.scenePhase) private var scenePhase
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
        .navigationTitle("Мои брони товаров")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: session.isLoggedIn) { await load() }
        .refreshable { await load(gesture: true) }
        .onChange(of: scenePhase) { phase in
            // Вернулись в приложение: брони могли истечь, пока оно было свёрнуто.
            if phase == .active { Task { await load() } }
        }
        .errorToast($toast)
        .confirmationDialog("Отменить бронь?",
                            isPresented: Binding(get: { askCancel != nil }, set: { if !$0 { askCancel = nil } }),
                            titleVisibility: .visible, presenting: askCancel) { r in
            Button("Отменить бронь", role: .destructive) { doCancel(r) }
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

    private func holdLine(_ r: CityReservation) -> String {
        let t = r.holdClock
        if t.isEmpty { return "Код брони: \(r.pickupCode)" }
        // Срок прошёл, а сервер ещё не снял бронь — не пишем «до», которое уже прошло.
        let head = CityFindText.holdPassed(r) ? "Истекает" : "До \(t)"
        return "\(head) · код брони: \(r.pickupCode)"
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
                // Раз в минуту пересчитываем подпись: «До 18:40» сменится на «Истекает» без перезапроса.
                TimelineView(.periodic(from: Date(), by: 60)) { _ in
                    Text(holdLine(r))
                        .font(YMFont.body).foregroundStyle(YMColor.text)
                }
                HStack(spacing: 8) {
                    if !r.shop.addressApprox {
                        Button { CityMaps.route(to: r.shop) } label: { Text("Как дойти") }
                            .buttonStyle(YMSecondaryButtonStyle())
                    }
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

    /// gesture — обновление жестом: без сети список остаётся, но человек должен увидеть, что не обновилось.
    private func load(gesture: Bool = false) async {
        guard session.isLoggedIn else { list = nil; return }
        error = nil
        do {
            list = try await CityAPI.reservations()
        } catch is CancellationError {
            // Обновление прервано.
        } catch {
            if list == nil { self.error = CityAPI.message(error) } else if gesture { toast = CityAPI.message(error) }
        }
    }

    private func doCancel(_ r: CityReservation) {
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
                // Круг Т (city №3): 409 (already_issued / cannot_cancel) — бронь уже выдана или в работе: перечитать список.
                if let c = error as? CityError, c.status == 409 { await load() }
            }
            cancelId = nil
        }
    }
}
