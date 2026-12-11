import SwiftUI

//
//  ListingView.swift — листинги: категория организаций / товары магазина / сортировка.
//  Дизайн 1:1 с ListingPhone.dc.html (screen = category | shop | sort).
//
//  ПУБЛИЧНЫЕ INIT-СИГНАТУРЫ (для централизованной навигации):
//    ListingView(orgType: String, title: String, cityId: Int?)
//        // screen "category": список организаций по типу (restaurant|store|service|all)
//    ListingView(shop: Shop)
//        // screen "shop": 2-в-ряд сетка товаров магазина
//
//  screen "sort" — bottom-sheet, показывается внутри как модалка (SortSheet).
//
//  API (реальные методы старого клиента):
//    GET  api/v1/organizations?type=&city_id=   -> [Shop]   (список по типу)
//    GET  api/v1/shops                          -> [Shop]   (все)
//    GET  api/v1/shops/{slug}/products          -> [Product](товары магазина)
//
//  Внутренние переходы (организация → OrgView, товар → ProductView) — локально.
//  Деньги — Decimal через Money. Токены — YM*.
//

// MARK: - Sort options

enum ListingSort: String, CaseIterable, Identifiable {
    // А56: «По умолчанию» — порядок сервера (продвигаемые первыми, затем
    // перемешанный раз в 3 дня). Первым пунктом и исходным значением.
    case byDefault = "По умолчанию"
    case rating   = "По рейтингу"
    case nearest  = "Ближе ко мне"
    case fastest  = "Быстрее доставка"
    case cheapest = "Сначала недорогие"
    var id: String { rawValue }
    /// Значение параметра sort для сервера: он сортирует ВСЮ выборку, а не одну
    /// загруженную страницу.
    var apiValue: String {
        switch self {
        case .byDefault: return "default"
        case .rating:   return "rating"
        case .nearest:  return "distance"
        case .fastest:  return "cook_time"
        case .cheapest: return "price"
        }
    }
    var icon: String {
        switch self {
        case .byDefault: return "sparkles"
        case .rating:   return "star.fill"
        case .nearest:  return "location.fill"
        case .fastest:  return "bolt.fill"
        case .cheapest: return "rublesign"
        }
    }
}

// MARK: - ViewModel

@MainActor
final class ListingViewModel: ObservableObject {
    enum Screen { case category, shop }

    @Published var orgs: [Shop] = []
    @Published var products: [Product] = []
    @Published var loading = true
    // Догрузка заведений (волна А3): сервер отдаёт по 100 и meta.has_more.
    @Published var orgsHasMore = false
    @Published var orgsMoreFailed = false
    @Published private(set) var orgsPage = 1
    private var loadingMore = false
    /// Номер выборки: сменили фильтр/сортировку во время догрузки — её ответ выбрасывается.
    private var orgsGen = 0
    private var orgsPath = "api/v1/shops"
    private var orgsQuery: [String: String] = [:]
    /// Запрос, по которому список `orgs` на экране. Новая выборка (другая
    /// категория, фильтр, сортировка) не загрузилась — раньше под новыми чипами
    /// оставались заведения прежней выборки, без слова об ошибке.
    private var orgsLoadedKey: String?
    @Published var error: String?
    // А56: исходно — порядок сервера (раньше «По рейтингу» + локальная
    // сортировка сдвигала продвигаемые заведения с первых мест).
    @Published var sort: ListingSort = .byDefault
    // Фильтры-чипы: индекс → активность (по набору для контекста).
    @Published var activeFilters: Set<String> = []

    // Категории раздела (Магазины/Услуги). Ряд-чипов + выбранная категория (nil = «Все»).
    @Published var categories: [OrgCategory] = []
    @Published var pickedCategoryId: Int?

    /// Координаты для «Ближе ко мне» — из АДРЕСА ДОСТАВКИ, не из GPS: разрешение
    /// на геолокацию приложение не просит, да и человеку важно, что ближе к его
    /// дому. Нет адреса — пункт сортировки не показываем, чтобы он не
    /// притворялся рабочим.
    @Published var geo: (lat: Double, lng: Double)?
    var hasGeo: Bool { geo != nil }
    /// Пункты сортировки, доступные прямо сейчас.
    var sortOptions: [ListingSort] { ListingSort.allCases.filter { $0 != .nearest || hasGeo } }

    let screen: Screen
    let orgType: String        // restaurant | store | service | all
    let cityId: Int?
    let shop: Shop?
    let title: String

    /// Показывать ряд категорий: только раздел организаций типа store/service
    /// (сервер org-categories/with-counts отдаёт данные лишь для них).
    var showCategoryRow: Bool {
        // Открыт из плитки категории — категория уже выбрана, ряд не нужен (как Android).
        screen == .category && fixedCategory == nil && (orgType == "store" || orgType == "service")
    }
    /// Категория, с которой экран открыт из «Категорий» (nil — весь раздел).
    let fixedCategory: Int?

    init(orgType: String, title: String, cityId: Int?, categoryId: Int? = nil) {
        screen = .category; self.orgType = orgType; self.cityId = cityId
        self.shop = nil; self.title = title
        // Плитка категории раньше открывала ВЕСЬ раздел под названием категории:
        // в «Аптеках» показывались все магазины. Фильтр уходит в запрос category_id.
        self.fixedCategory = categoryId
        self.pickedCategoryId = categoryId
    }
    init(shop: Shop) {
        screen = .shop; self.shop = shop; orgType = "store"; cityId = nil
        self.title = shop.name ?? "Магазин"
        self.fixedCategory = nil
    }

    /// Фильтры, которые считает только клиент: у /organizations нет параметра
    /// rating, поэтому «4.5+» не перезапрашивает список (раньше — скелетон, сброс
    /// прокрутки и догруженных страниц ради фильтра по уже загруженному).
    /// Круг У: «4.5+» теперь серверный (rating=4.5, П-94 №12) — локальный проход остаётся страховкой.
    private static let localOnlyFilters: Set<String> = []
    /// Серверные фильтры, с которыми запрошена текущая выборка заведений.
    private var requestedServerFilters: Set<String>?

    /// Смена набора фильтров: перезапрос — только если поменялись серверные.
    /// Товары магазина фильтруются на клиенте целиком — перезапрос не нужен.
    func filtersChanged() async {
        guard screen == .category else { return }
        guard activeFilters.subtracting(Self.localOnlyFilters) != requestedServerFilters else { return }
        await load()
    }

    /// Фильтры-чипы по контексту.
    var filterChips: [String] {
        screen == .shop ? ["Скидки", "Халяль", "Новинки"] : ["Открыто", "Бесплатная доставка", "4.5+"]
    }

    /// Категории раздела (грузим один раз при входе, только для store/service).
    func loadCategories() async {
        guard showCategoryRow else { return }
        var q: [String: String] = ["type": orgType]
        if let cid = cityId { q["city_id"] = String(cid) }
        categories = (try? await API.shared.list("api/v1/org-categories/with-counts", query: q)) ?? []
    }

    /// Выбор категории в ряду (nil = «Все») → перезагрузка списка организаций.
    func pickCategory(_ id: Int?) async {
        guard pickedCategoryId != id else { return }
        pickedCategoryId = id
        await load()
    }

    /// Подтянуть координаты адреса доставки (один раз за сессию экрана).
    func loadGeo() async {
        guard screen == .category, geo == nil, Session.shared.isLoggedIn else { return }
        let list: [Address] = (try? await API.shared.list("api/v1/profile/addresses")) ?? []
        let pick = list.first { $0.isDefaultBool && $0.lat != nil && $0.lng != nil }
            ?? list.first { $0.lat != nil && $0.lng != nil }
        if let a = pick, let la = a.lat, let ln = a.lng { geo = (la, ln); DeliveryGeo.remember(lat: la, lng: ln) }
    }

    func load() async {
        loading = true; error = nil
        switch screen {
        case .category:
            orgsGen += 1
            let myGen = orgsGen
            orgsPage = 1; orgsHasMore = false; orgsMoreFailed = false; loadingMore = false
            requestedServerFilters = activeFilters.subtracting(Self.localOnlyFilters)
            do {
                var q: [String: String] = [:]
                if let cid = cityId { q["city_id"] = String(cid) }
                // Фильтры и сортировку считает СЕРВЕР — иначе они применялись бы
                // только к загруженной странице. Локальный проход в sortedOrgs
                // оставлен: он совпадает с серверным и спасает на старом сервере.
                q["sort"] = sort.apiValue
                if let g = geo { q["lat"] = String(g.lat); q["lng"] = String(g.lng) }
                if activeFilters.contains("Открыто") { q["open"] = "1" }
                if activeFilters.contains("Бесплатная доставка") { q["free_delivery"] = "1" }
                if activeFilters.contains("4.5+") { q["rating"] = "4.5" }
                if orgType == "all" {
                    orgsPath = "api/v1/shops"
                } else {
                    q["type"] = orgType
                    if let catId = pickedCategoryId { q["category_id"] = String(catId) }
                    orgsPath = "api/v1/organizations"
                }
                orgsQuery = q
                let gen = orgsGen
                let first: Page<Shop> = try await API.shared.page(orgsPath, query: q)
                guard gen == orgsGen else { return }
                orgs = first.items
                orgsHasMore = first.hasMore
                orgsLoadedKey = Self.key(orgsPath, q)
            } catch is CancellationError {
            } catch {
                // Ошибку устаревшего запроса не показываем поверх свежей выборки.
                guard myGen == orgsGen else { return }
                // Не та выборка, что на экране, — убираем её: покажется ошибка
                // с «Повторить», а не чужой список под новым фильтром.
                if orgsLoadedKey != Self.key(orgsPath, orgsQuery) { orgs = []; orgsHasMore = false }
                self.error = error.localizedDescription
            }
        case .shop:
            guard let slug = shop?.slug else { error = "Нет данных магазина"; loading = false; return }
            do {
                products = try await API.shared.list("api/v1/shops/\(slug)/products")
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
        loading = false
    }

    private static func key(_ path: String, _ q: [String: String]) -> String {
        path + "?" + q.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
    }

    /// Следующая страница заведений. Зовёт подвал списка, когда он виден.
    func loadMore() async {
        guard screen == .category, orgsHasMore, !loadingMore, !loading else { return }
        loadingMore = true; orgsMoreFailed = false
        let gen = orgsGen, next = orgsPage + 1
        var q = orgsQuery; q["page"] = String(next)
        do {
            let p: Page<Shop> = try await API.shared.page(orgsPath, query: q)
            guard gen == orgsGen else { return }
            let known = Set(orgs.map(\.id))
            orgs += p.items.filter { !known.contains($0.id) }
            orgsPage = next
            orgsHasMore = p.hasMore && !p.items.isEmpty
        } catch {
            // Уже показанное не трогаем; подвал покажет «Показать ещё».
            if gen == orgsGen && !(error is CancellationError) { orgsMoreFailed = true }
        }
        if gen == orgsGen { loadingMore = false }
    }

    /// Тот же фильтр и та же сортировка, что уже применил сервер. Проход
    /// оставлен намеренно: на старом сервере без is_open / free_delivery /
    /// avg_check / distance_km он просто ничего не отбрасывает.
    var sortedOrgs: [Shop] {
        var list = orgs
        if activeFilters.contains("Открыто") { list = list.filter { $0.isOpen ?? true } }
        if activeFilters.contains("4.5+") { list = list.filter { ($0.rating ?? 0) >= 4.5 } }
        // nil = поля нет (старый сервер) → заведение не отбрасываем.
        if activeFilters.contains("Бесплатная доставка") { list = list.filter { $0.freeDelivery ?? true } }
        switch sort {
        // А56: «По умолчанию» — НЕ сортируем, показываем в порядке сервера.
        case .byDefault: break
        case .rating:   list.sort { ($0.rating ?? 0) > ($1.rating ?? 0) }
        // Без координат и без среднего чека — в конец списка, а не в начало.
        case .nearest:  list.sort { ($0.distanceKm ?? .greatestFiniteMagnitude) < ($1.distanceKm ?? .greatestFiniteMagnitude) }
        case .fastest:  list.sort { ($0.avgCookTime ?? Int.max) < ($1.avgCookTime ?? Int.max) }
        case .cheapest: list.sort { ($0.avgCheck ?? .greatestFiniteMagnitude) < ($1.avgCheck ?? .greatestFiniteMagnitude) }
        }
        return list
    }

    var filteredProducts: [Product] {
        var list = products
        if activeFilters.contains("Халяль") { list = list.filter { $0.isHalal == true } }
        // Меню отдаёт старую цену в price_old — с одним oldPrice фильтр был всегда пуст.
        if activeFilters.contains("Скидки") { list = list.filter { ($0.oldPriceAny ?? 0) > ($0.price ?? 0) } }
        // TODO(API): «Новинки» требует поля created_at/isNew в Product — его нет.
        if sort == .cheapest { list.sort { ($0.price ?? 0) < ($1.price ?? 0) } }
        return list
    }
}

// MARK: - ListingView

/// Куда уводит экран листинга: карточка организации или карточка товара.
/// Один enum вместо двух @State — см. комментарий у route ниже.
private enum ListingRoute {
    case shop(Shop)
    case product(Int)
}

struct ListingView: View {
    @StateObject private var vm: ListingViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showSort = false
    // .task срабатывает и при возврате назад из карточки (NavigationStack):
    // раньше список каждый раз грузился заново — скелетон, страница 1, позиция
    // прокрутки потеряна.
    @State private var didLoad = false
    // ОДНО состояние перехода на экран. Пока их было два (организация и товар),
    // закрытие гасило только одно: второе оставалось заполненным после «назад»,
    // и следующая же перерисовка (смена режима списка, сортировка, обновление)
    // снова открывала прошлый экран — причём не тот, на который нажали.
    @State private var route: ListingRoute?
    @State private var showBecomeSeller = false

    /// Переход как на Главной (go): если SwiftUI снял экран, не вызвав сеттер
    /// (тап по вкладке, программный возврат), route «висел», и новое
    /// присваивание ничего не открывало. Сначала сбрасываем, потом идём.
    private func go(_ r: ListingRoute) {
        if route == nil { route = r; return }
        route = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { route = r }
    }

    init(orgType: String, title: String, cityId: Int?, categoryId: Int? = nil) {
        _vm = StateObject(wrappedValue: ListingViewModel(orgType: orgType, title: title, cityId: cityId, categoryId: categoryId))
    }
    init(shop: Shop) {
        _vm = StateObject(wrappedValue: ListingViewModel(shop: shop))
    }

    var body: some View {
        VStack(spacing: 0) {
            StaleDataBanner()
            header
            if vm.showCategoryRow && !vm.categories.isEmpty {
                categoryRow
            }
            filterRow
            if vm.loading {
                loadingState
            } else if let e = vm.error, isEmpty {
                errorState(e)
            } else {
                listBody
            }
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationBarHidden(true)
        .task {
            guard !didLoad else { return }
            didLoad = true
            // Отдельная задача (как на Главной): ушли на другую вкладку во время
            // первой загрузки — .task отменялся, список оставался пустым
            // («Ничего не найдено»), а повторно он уже не грузился (didLoad).
            await Task {
                // Ряд категорий списку не нужен — грузим параллельно: раньше список
                // ждал ещё и этот запрос, и скелетон висел на один запрос дольше.
                let model = vm
                async let cats: Void = model.loadCategories()
                // Координаты адреса доставки — до первой загрузки, чтобы сервер сразу
                // вернул distance_km и сортировка «Ближе ко мне» работала с первого раза.
                await vm.loadGeo()
                await vm.load()
                await cats
            }.value
        }
        // Смена сортировки и набора фильтров — это НОВЫЙ запрос к серверу:
        // он применяет их ко всей выборке, а не к загруженной странице.
        .onChange(of: vm.sort) { _ in Task { await vm.load() } }
        // «4.5+» и фильтры товаров магазина — на клиенте, без перезапроса (filtersChanged).
        .onChange(of: vm.activeFilters) { _ in Task { await vm.filtersChanged() } }
        .sheet(isPresented: $showSort) {
            SortSheet(selection: $vm.sort, options: vm.sortOptions)
                // А56: пунктов стало 5 — шторка выше, чтобы «Применить» не уезжала.
                .presentationDetents([.height(420)])
                .ymSheetChrome(onClose: { showSort = false })
        }
        .sheet(isPresented: $showBecomeSeller) {
            NavigationStack { BecomeSellerView() }
        }
        // ОДИН destination на одно состояние route: гасить нечего, кроме него,
        // поэтому «хвоста» от прошлого перехода не остаётся.
        // (Свой NavigationStack этот экран не создаёт — он сам открыт внутри
        // стека вкладки, поэтому здесь isPresented, а не path.)
        .navigationDestination(isPresented: Binding(
            get: { route != nil }, set: { if !$0 { route = nil } }
        )) {
            switch route {
            case .shop(let s):     OrgView(shop: s)
            case .product(let id): ProductView(id: id)
            case .none:            EmptyView()
            }
        }
    }

    private var isEmpty: Bool {
        vm.screen == .category ? vm.orgs.isEmpty : vm.products.isEmpty
    }

    // MARK: Header (‹ title/subtitle)

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            Button { Haptics.light(); dismiss() } label: {
                Image(systemName: "chevron.left")
                    .accessibilityLabel("Назад")
                    .ymIcon(17, weight: .semibold)
                    .foregroundStyle(YMColor.text)
                    .frame(width: 38, height: 38)
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.title)
                    .ymFont(20, weight: .heavy)
                    .foregroundStyle(YMColor.text)
                    .lineLimit(1)
                if let sub = subtitle {
                    Text(sub)
                        .ymFont(12)
                        .foregroundStyle(YMColor.muted)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private var subtitle: String? {
        if vm.screen == .shop {
            return joinedNonEmpty([vm.shop?.category, vm.shop?.address], separator: " · ")
        }
        // Считаем то, что видно после фильтров: было «35 заведений» над пятью строками «4.5+».
        let n = vm.sortedOrgs.count
        return n > 0 ? "\(n) \(orgWord(n))" : nil
    }

    private func orgWord(_ n: Int) -> String {
        let n1 = n % 10, n2 = n % 100
        if n2 >= 11 && n2 <= 14 { return "заведений" }
        if n1 == 1 { return "заведение" }
        if n1 >= 2 && n1 <= 4 { return "заведения" }
        return "заведений"
    }

    // MARK: Category row (раздел Магазины/Услуги → фильтр по категории)

    private var categoryRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // «Все» — сброс категории.
                Chip(label: "Все", active: vm.pickedCategoryId == nil) {
                    Haptics.selection()
                    Task { await vm.pickCategory(nil) }
                }
                ForEach(vm.categories) { cat in
                    Chip(label: cat.name ?? "—", active: vm.pickedCategoryId == cat.id) {
                        Haptics.selection()
                        Task { await vm.pickCategory(cat.id) }
                    }
                }
            }
            .padding(.horizontal, YMSpace.xl)
        }
        .padding(.bottom, 12)
    }

    // MARK: Filter + sort row

    private var filterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // Кнопка сортировки → bottom-sheet.
                Button { Haptics.selection(); showSort = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.arrow.down")
                            .ymIcon(12, weight: .bold)
                        Text(vm.sort.rawValue)
                            .ymFont(13, weight: .bold)
                    }
                    .foregroundStyle(YMColor.text)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous)
                        .strokeBorder(YMColor.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)

                // Фильтры-чипы.
                ForEach(vm.filterChips, id: \.self) { chip in
                    let active = vm.activeFilters.contains(chip)
                    Chip(label: chip, active: active) {
                        Haptics.selection()
                        if active { vm.activeFilters.remove(chip) } else { vm.activeFilters.insert(chip) }
                    }
                }
            }
            .padding(.horizontal, YMSpace.xl)
        }
        .padding(.bottom, 12)
    }

    // MARK: Body

    @ViewBuilder private var listBody: some View {
        if vm.screen == .category {
            ScrollView {
                let orgs = vm.sortedOrgs
                LazyVStack(spacing: 12) {
                    ForEach(Array(orgs.enumerated()), id: \.element.id) { idx, shop in
                        OrgListRow(shop: shop) {
                            Haptics.light()
                            go(.shop(shop))
                        }
                        // Промо-карточка «Стать продавцом» после каждых 3 заведений.
                        if (idx + 1) % 3 == 0 {
                            BecomeSellerPromoCard { showBecomeSeller = true }
                        }
                    }
                    if orgs.isEmpty { emptyState }
                    if vm.orgsHasMore {
                        LoadMoreFooter(page: vm.orgsPage, failed: vm.orgsMoreFailed) { await vm.loadMore() }
                    }
                }
                .padding(.horizontal, YMSpace.xl)
                .padding(.bottom, 24)
            }
        } else {
            // shop: 2-в-ряд сетка товаров.
            ScrollView {
                let cols = [GridItem(.adaptive(minimum: 130), spacing: 12)]
                LazyVGrid(columns: cols, spacing: 12) {
                    ForEach(vm.filteredProducts) { p in
                        ProductGridCard(product: p) {
                            Haptics.light()
                            go(.product(p.id))
                        } onAdd: {
                            go(.product(p.id))
                        }
                    }
                }
                .padding(.horizontal, YMSpace.xl)
                .padding(.bottom, 24)
                if vm.filteredProducts.isEmpty { emptyState }
            }
        }
    }

    // MARK: States

    private var loadingState: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(0..<5, id: \.self) { _ in
                    SkeletonBox(radius: YMRadius.card).frame(height: 96)
                }
            }
            .padding(.horizontal, YMSpace.xl)
        }
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: YMSpace.md) {
            Image(systemName: "wifi.exclamationmark")
                .ymIcon(34, weight: .semibold)
                .foregroundStyle(YMColor.muted)
            Text(message)
                .font(YMFont.callout)
                .foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
            Button("Повторить") { Task { await vm.load() } }
                .buttonStyle(YMSecondaryButtonStyle())
                .frame(maxWidth: 200)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, YMSpace.xxxl)
    }

    private var emptyState: some View {
        // Без фильтров «Попробуйте изменить фильтры» сбивало: менять нечего,
        // в разделе (новый город, пустая категория) просто пока никого нет.
        let filtered = !vm.activeFilters.isEmpty
            || (vm.pickedCategoryId != nil && vm.pickedCategoryId != vm.fixedCategory)
        return VStack(spacing: YMSpace.sm) {
            Text(filtered ? "Ничего не найдено" : "Здесь пока пусто")
                .font(YMFont.title3)
                .foregroundStyle(YMColor.text)
            Text(filtered ? "Попробуйте изменить фильтры." : "Загляните позже или выберите другой раздел.")
                .font(YMFont.callout)
                .foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
            if filtered {
                Button("Сбросить фильтры") { resetFilters() }
                    .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                    .padding(.top, YMSpace.xs)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.lg)
        .padding(.top, 60)
    }

    /// «Ничего не найдено» после фильтра: сразу вернуть полный список.
    private func resetFilters() {
        Haptics.selection()
        let catChanged = vm.pickedCategoryId != vm.fixedCategory
        // Смена чипов сама перезагружает список (onChange); категория — отдельным вызовом.
        if !vm.activeFilters.isEmpty { vm.activeFilters = [] }
        if catChanged { Task { await vm.pickCategory(vm.fixedCategory) } }
    }
}

// MARK: - OrgListRow (строка организации в листинге)

/// Строка организации: фото 76, статус, доставка, расстояние.
struct OrgListRow: View {
    let shop: Shop
    var onTap: () -> Void = {}

    private var isOpen: Bool { shop.isOpen ?? true }

    /// Время на фото: delivery_time (если когда-нибудь придёт) или avg_cook_time.
    private var cookTimeText: String? {
        if let t = shop.deliveryTime, !t.isEmpty { return t }
        guard let m = shop.avgCookTime, m > 0 else { return nil }
        return "\(m) мин"
    }

    var body: some View {
        // Волна 2: тап по спонсорскому заведению — ads/click (fire-and-forget), затем обычный переход.
        Button(action: { AdsClick.tapped(shop, placement: "shops"); onTap() }) {
            HStack(spacing: 12) {
                ZStack(alignment: .bottomLeading) {
                    // Слот 76 pt (228 px на @3x): баннер приходит вариантом 1200 px —
                    // раскодируем не больше 240 px, чтобы не держать в памяти полный кадр.
                    PhotoPlaceholder(url: API.imageURL(shop.cover ?? shop.banner ?? shop.logo),
                                     label: "ФОТО", radius: YMRadius.control, tone: shop.id, maxPixel: 240)
                        .frame(width: 76, height: 76)
                    // Паритет с Android: delivery_time сервер не отдаёт, время
                    // приготовления приходит в avg_cook_time — бейдж «N мин».
                    if let t = cookTimeText {
                        Text(t)
                            .ymFont(10, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.black.opacity(0.55), in: Capsule())
                            .padding(6)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(shop.name ?? "—")
                            .ymFont(15.5, weight: .heavy)
                            .foregroundStyle(YMColor.text)
                            .lineLimit(1)
                        Spacer(minLength: 6)
                        if let r = shop.rating, r > 0 {
                            HStack(spacing: 4) {
                                Text("★").foregroundStyle(YMColor.accent)
                                Text(RatingFmt.one(r)).foregroundStyle(YMColor.text)
                            }
                            .ymFont(13, weight: .bold)
                        }
                    }
                    // Паритет с Android: category сервер не шлёт — тип заведения словами.
                    if let cat = shop.category ?? orgTypeLabel(shop.type), !cat.isEmpty {
                        Text(cat)
                            .ymFont(12.5)
                            .foregroundStyle(YMColor.muted)
                            .lineLimit(1)
                    }
                    // Паритет с Android: платное продвижение помечаем «Реклама» —
                    // сервер ставит такие заведения первыми (is_promoted).
                    if let ad = shop.sponsoredLabel {
                        SponsoredBadge(text: ad)
                    } else if (shop.isPromoted ?? 0) == 1 {
                        StatusPill(text: "Реклама", kind: .pending, solid: false)
                    }
                    HStack(spacing: 8) {
                        Text(shop.statusLabel(open: isOpen))
                            .ymFont(11.5, weight: .bold)
                            .foregroundStyle(isOpen ? YMColor.statusDone : YMColor.statusCancel)
                        // Способы получения — готовой строкой с сервера.
                        if let fulfillment = shop.fulfillmentLabel, !fulfillment.isEmpty {
                            Text("· \(fulfillment)")
                                .ymFont(11.5)
                                .foregroundStyle(YMColor.muted)
                        }
                        // Паритет с Android: адрес заведения в той же строке.
                        if let addr = shop.address, !addr.isEmpty {
                            Text("· \(addr)")
                                .ymFont(11.5)
                                .foregroundStyle(YMColor.muted)
                                .lineLimit(1)
                        }
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .opacity(isOpen ? 1 : 0.55)   // закрытую организацию приглушаем (кроме статуса)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous)
                .strokeBorder(YMColor.hairline, lineWidth: 1))
        }
        .buttonStyle(CardPressStyle())
    }
}

// MARK: - ProductGridCard (2-в-ряд товар магазина)

/// Карточка товара для сетки магазина: фото, цена, ХАЛЯЛЬ, золотой «+».
struct ProductGridCard: View {
    let product: Product
    var onTap: () -> Void = {}
    var onAdd: () -> Void = {}

    /// Цена за 100 г / 100 мл (nil — цена как раньше).
    private var per100: UnitPriceDisplay? { UnitPrice.of(product) }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    // Плитка шире 70 pt: превью 200 px мылит — card 600 px.
                    PhotoPlaceholder(url: API.imageURL(product.photo),
                                     label: "ФОТО", radius: YMRadius.card, tone: product.id, fit: true, maxPixel: 600, emptyNote: PhotoPlaceholder.noProductPhoto)
                        .frame(height: 120)
                        .frame(maxWidth: .infinity)
                    if product.isHalal == true {
                        HalalBadge().padding(8)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(product.name ?? "—")
                        .ymFont(14, weight: .bold)
                        .foregroundStyle(YMColor.text)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let unit = product.unit, !unit.isEmpty {
                        Text(unit)
                            .ymFont(11.5)
                            .foregroundStyle(YMColor.muted)
                            .lineLimit(1)
                    }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(per100?.main ?? Money.format(Money.dec(product.price)))
                            .ymFont(15, weight: .heavy)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .foregroundStyle(YMColor.text)
                        if let sub = per100?.sub {
                            Text(sub).ymFont(11).foregroundStyle(YMColor.muted).lineLimit(1)
                        }
                        if let w = product.wholesaleLabel {
                            Text(w).ymFont(11).foregroundStyle(YMColor.muted).lineLimit(1)
                        }
                    }
                    Spacer()
                    Button {
                        Haptics.light()
                        onAdd()
                    } label: {
                        Image(systemName: "plus")
                            .accessibilityLabel("Добавить в корзину")
                            .ymIcon(15, weight: .heavy)
                            .foregroundStyle(YMColor.onAccent)
                            .frame(width: 30, height: 30)
                            // Тень — на фоновом круге, а не на составной кнопке (без offscreen-прохода в каждой ячейке).
                            .background(Circle().fill(YMColor.accent).shadow(color: YMPalette.gold.opacity(0.5), radius: 8, y: 2))
                            .contentShape(Circle().inset(by: -7))   // зона нажатия 44 pt
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous)
                .strokeBorder(YMColor.hairline, lineWidth: 1))
        }
        .buttonStyle(CardPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(a11yLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Добавить в корзину") { if product.stopped != true { onAdd() } }
    }

    /// Название, цена и оптовая цена одной фразой для VoiceOver.
    private var a11yLabel: String {
        var parts: [String] = [product.name ?? "Товар"]
        if product.stopped == true {
            parts.append("нет в наличии")
        } else {
            if let d = per100 {
                parts.append(d.main)
                if let sub = d.sub { parts.append(sub) }
            } else {
                parts.append(Money.format(Money.dec(product.price)))
            }
            if let w = product.wholesaleLabel, !w.isEmpty { parts.append("оптовая цена " + w) }
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - SortSheet (bottom-sheet сортировки)

/// Bottom-sheet «Сортировка»: выбранный — золотой ✓, кнопка «Применить».
struct SortSheet: View {
    @Binding var selection: ListingSort
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ListingSort

    /// Доступные пункты: «Ближе ко мне» появляется только когда есть адрес
    /// доставки, от которого считать расстояние.
    let options: [ListingSort]

    init(selection: Binding<ListingSort>, options: [ListingSort] = ListingSort.allCases) {
        _selection = selection
        self.options = options
        _draft = State(initialValue: selection.wrappedValue)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Сортировка")
                .ymFont(18, weight: .heavy)
                .foregroundStyle(YMColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 20)
                .padding(.horizontal, YMSpace.xl)

            VStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { i, opt in
                    Button {
                        Haptics.selection()
                        draft = opt
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: opt.icon)
                                .ymIcon(15)
                                .foregroundStyle(draft == opt ? YMColor.accent : YMColor.muted)
                                .frame(width: 24)
                            Text(opt.rawValue)
                                .font(.custom(YMFont.golosName(draft == opt ? .heavy : .semibold), fixedSize: 15))
                                .foregroundStyle(YMColor.text)
                            Spacer()
                            if draft == opt {
                                Image(systemName: "checkmark")
                                    .ymIcon(15, weight: .heavy)
                                    .foregroundStyle(YMColor.accent)
                            }
                        }
                        .padding(.vertical, 15)
                        .padding(.horizontal, YMSpace.xl)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if i < options.count - 1 {
                        Divider().overlay(YMColor.hairline).padding(.horizontal, YMSpace.xl)
                    }
                }
            }
            .padding(.top, 8)

            Button {
                Haptics.medium()
                selection = draft
                dismiss()
            } label: {
                Text("Применить")
            }
            .buttonStyle(YMPrimaryButtonStyle())
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, 12)

            Spacer(minLength: 8)
        }
        .background(YMColor.bg.ignoresSafeArea())
    }
}

/// Тип заведения словами, как на Android (orgTypeLabel). Неизвестный код — nil:
/// служебное слово («lodging», «cafe») человеку не показываем.
func orgTypeLabel(_ type: String?) -> String? {
    switch (type ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
    case "store", "shop":       return "Магазин"
    case "restaurant", "cafe":  return "Ресторан"
    case "service":             return "Услуги"
    case "lodging":             return "Жильё"
    default:                    return nil
    }
}
