import SwiftUI

// MARK: - HomeViewModel

/// Модель Главной. Тянет данные ровно теми же вызовами/типами, что старый клиент
/// (см. 3 IOS-client HomeView): cities, banners, popular ([CatalogItem]),
/// организации ([Shop]) через /organizations|/shops. Деньги — Decimal (Money).
@MainActor
final class HomeViewModel: ObservableObject {
    @Published var banners: [Banner] = []
    @Published var popular: [CatalogItem] = []      // «Популярное в городе»
    /// «Сейчас заказывают» без товаров, уже показанных в «Популярном» (паритет с Android).
    var recommendationsShown: [CatalogItem] {
        let shown = Set(popular.map(\.uid))
        return recommendations.filter { !shown.contains($0.uid) }
    }
    @Published var recommendations: [CatalogItem] = [] // «Рекомендуем вам» (персонально)
    @Published var orderedAgain: [OrderedAgainShop] = [] // «Вы заказывали» (ordered_again)
    @Published var oftenBought: [CatalogItem] = []        // «Вы часто берёте» (often_bought, П-72 п.6)
    @Published var shops: [Shop] = []               // список организаций
    /// «Повторить заказ»: последний завершённый заказ (не запись, не бронь); гостю — nil.
    @Published var lastOrder: Order?
    @Published var kind: OrgKind = .all
    @Published var loading = true
    /// Тихое обновление поверх показанного («потянуть», смена чипа, возврат из фона):
    /// скелетон не ставим, прежние блоки остаются на месте до ответа.
    @Published var refreshing = false
    /// Круг У: растёт при каждой повторной загрузке Главной того же города.
    @Published var loadTick = 0
    @Published var error: String?
    /// Раздел, по которому сейчас на экране список заведений и «Популярное».
    /// Пока идёт смена чипа, заголовок и «Все» держатся за него, а не за новый чип.
    @Published private(set) var shownKind: OrgKind = .all
    /// Город, по которому сейчас на экране данные (nil — ещё ничего не показано).
    private var shownCityId: Int?
    /// Время последней свежей загрузки (не из офлайн-кэша) — для возврата из фона.
    private var loadedAt: Date?
    /// Для какого раздела|города и для какого аккаунта|города лежат «Популярное»
    /// и личные подборки: при сбое обновления ТОГО ЖЕ ключа прежнее не обнуляем.
    private var popularKey: String?
    private var recKey: String?

    private var didInitialLoad = false
    /// Город, подставленный самим load(): onChange на него не перезагружает данные повторно.
    var autoPickedCityId: Int?

    /// OrgKind → серверный typeFilter (как в старом клиенте: all|restaurant|store|service).
    private func typeParam(_ k: OrgKind) -> String {
        switch k {
        case .all:         return "all"
        case .restaurants: return "restaurant"
        case .shops:       return "store"
        case .services:    return "service"
        case .lodging:     return "lodging"
        }
    }

    func firstLoad(session: Session) async {
        guard !didInitialLoad else { return }
        didInitialLoad = true
        await load(session: session)
    }

    /// Полная загрузка (первый вход и pull-to-refresh).
    /// Номер выборки. Запросы не отменяются: «Рестораны» → сразу «Магазины»,
    /// и ответ по ресторанам, пришедший последним, оставался на экране под
    /// чипом «Магазины», а первый закончившийся запрос раньше времени гасил
    /// скелетон. Теперь применяется только ответ последней выборки.
    private var gen = 0

    /// Скелетон — только когда показывать нечего или на экране другой город:
    /// карточки прежнего города вели бы в чужую корзину. Иначе — тихо поверх.
    private func beginLoad(session: Session) {
        error = nil
        if (shops.isEmpty && popular.isEmpty) || shownCityId != session.cityId {
            loading = true
        } else {
            refreshing = true
        }
    }

    /// Итог выборки: снимаем индикаторы, запоминаем, что на экране и когда загружено.
    private func finishLoad(_ myGen: Int, session: Session, bumpStories: Bool = false) {
        guard myGen == gen else { return }
        loading = false
        refreshing = false
        // Круг У: повторная загрузка того же города («потянуть», возврат из фона) — лента сторис перечитывается.
        if bumpStories, shownCityId != nil, shownCityId == session.cityId { loadTick += 1 }
        shownCityId = session.cityId
        shownKind = kind
        // Ответ из офлайн-кэша «свежим» не считаем — возврат из фона перечитает.
        if error == nil && OfflineCache.shared.staleAt == nil { loadedAt = Date() }
    }

    /// Возврат из фона или на вкладку: данным больше 10 минут — тихо перечитываем
    /// (как Android refreshIfStale): иначе утром висели вчерашние «Открыто» и акции.
    func refreshIfStale(session: Session) {
        guard didInitialLoad, !loading, !refreshing else { return }
        if let at = loadedAt, Date().timeIntervalSince(at) < 600 { return }
        Task { await load(session: session) }
    }

    func load(session: Session) async {
        gen += 1
        let myGen = gen
        beginLoad(session: session)
        // Города: если город ещё не выбран (нет id) — берём первый как в старом клиенте.
        if session.cityId == nil,
           let cities: [City] = try? await API.shared.list("api/v1/cities", query: ["with_orgs": "1"]),
           let first = cities.first,
           session.cityId == nil {   // пользователь мог выбрать город, пока шёл запрос
            autoPickedCityId = first.id
            session.cityId = first.id
            session.cityName = session.cityName ?? first.name
        }
        // Баннеры здесь больше не запрашиваем: ленту сторис грузит сама
        // StoriesView (по городу), а этот запрос шёл без города, и его ответ
        // никто не читал — лишний запрос на каждом входе и обновлении.
        // Три независимых запроса — параллельно: раньше шли друг за другом,
        // и скелетон Главной висел сумму их времён.
        // «Повторить заказ» — тоже параллельно и до снятия скелетона: раньше карточка
        // приходила позже и вставлялась в начало ленты, сдвигая её вниз под пальцем.
        // Запрос общий с виджетами (in-flight + 10 с), обычно быстрее остальных.
        async let rec: Void = loadRecommendations(session: session)
        async let sec: Void = loadSections(session: session, myGen: myGen)
        async let last: Void = loadLastOrder(session: session)
        await loadShops(session: session, myGen: myGen)
        _ = await (rec, sec, last)
        finishLoad(myGen, session: session, bumpStories: true)
        // Флаг нужен только на момент подстановки; не даём ему залипнуть.
        autoPickedCityId = nil
    }

    /// «Рекомендуем вам» — персональные товары: GET api/v1/recommendations?city_id=
    /// -> RecommendationsResp, товары в .popular. Для гостей сервер отдаёт пусто.
    /// Не зависит от чипа-типа (как в Android) — только от города.
    private func loadRecommendations(session: Session) async {
        var q: [String: String] = [:]
        if let cid = session.cityId { q["city_id"] = String(cid) }
        // Пока шёл запрос, сменился аккаунт — подборка прежнего человека не нужна.
        let t = session.token
        let c = session.cityId
        let key = "\(t ?? "-")|\(c.map(String.init) ?? "-")"
        let resp: RecommendationsResp? = try? await API.shared.get("api/v1/recommendations", query: q)
        // Сменили город, пока шёл запрос: опоздавший ответ клал подборку
        // прежнего города под новый — товары, которые сюда не возят.
        guard session.token == t, session.cityId == c else { return }
        // Сбой обновления: подборки того же аккаунта и города оставляем
        // (раньше «потянуть» на плохой сети стирало их); чужие — убираем.
        guard resp != nil else {
            if recKey != key { recommendations = []; orderedAgain = []; oftenBought = [] }
            return
        }
        recKey = key
        recommendations = resp?.popular ?? []
        orderedAgain = resp?.orderedAgain ?? []
        oftenBought = resp?.oftenBought ?? []
    }

    /// Последний завершённый заказ для карточки «Повторить заказ»: один запрос
    /// первой страницы списка, только вошедшему. Сбой — прежнее значение не трогаем.
    private func loadLastOrder(session: Session) async {
        guard session.isLoggedIn else { lastOrder = nil; return }
        let t = session.token
        // Общий запрос с виджетами (in-flight + 10 с), а не отдельный GET на холодном старте.
        guard let page = await OrdersFirstPageShared.load() else { return }
        guard session.token == t else { return }
        lastOrder = Self.pickLastDone(page.items)
    }

    /// Статус «done», не запись на услугу, не бронь жилья, есть заведение и номер;
    /// список сервер отдаёт от новых к старым.
    static func pickLastDone(_ list: [Order]) -> Order? {
        list.first { o in
            o.id > 0 && OrderFlow.isDone(o.status) && o.isAppointment != true
                && (o.shopType ?? "").lowercased() != "lodging"
                && !(o.shopName ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    /// Сменился аккаунт (вход/выход): личную подборку перечитываем, прежнюю
    /// убираем сразу — она собрана по заказам другого человека.
    func reloadRecommendations(session: Session) async {
        recommendations = []
        orderedAgain = []
        oftenBought = []
        recKey = nil
        lastOrder = nil
        await loadRecommendations(session: session)
        await loadLastOrder(session: session)
    }

    /// Смена типа-чипа: перегружаем только зависящие от типа секции/список.
    func changeKind(_ k: OrgKind, session: Session) async {
        kind = k
        gen += 1
        let myGen = gen
        // Без скелетона: прежний список остаётся (притушенным) под индикатором,
        // пока не придёт новый — лента не прыгает и полки не перезапрашиваются.
        beginLoad(session: session)
        // Параллельно, как и в load(): секции и список друг от друга не зависят.
        async let sec: Void = loadSections(session: session, myGen: myGen)
        await loadShops(session: session, myGen: myGen)
        await sec
        finishLoad(myGen, session: session)
    }

    // «Популярное в городе» — /api/v1/popular (как в старом клиенте), фильтр по type/city.
    private func loadSections(session: Session, myGen: Int) async {
        let key = "\(kind.rawValue)|\(session.cityId ?? 0)"
        var q: [String: String] = [:]
        if let cid = session.cityId { q["city_id"] = String(cid) }
        if kind != .all { q["type"] = typeParam(kind) }
        do {
            let list: [CatalogItem] = try await API.shared.list("api/v1/popular", query: q)
            guard myGen == gen else { return }
            popular = list
            popularKey = key
        } catch {
            guard myGen == gen else { return }
            // Сбой обновления того же раздела и города — прежнее «Популярное» не
            // обнуляем (раньше «потянуть» на плохой сети стирало карусель).
            if popularKey != key { popular = [] }
        }
    }

    // Список организаций. Рестораны/магазины/услуги → /organizations; «Все» → /shops.
    private func loadShops(session: Session, myGen: Int) async {
        // Для какого раздела и города список уже на экране. При сбое загрузки
        // ДРУГОГО раздела (или города) старый список не оставляем: под чипом
        // «Магазины» висели рестораны, под новым городом — заведения прежнего.
        let key = "\(kind.rawValue)|\(session.cityId ?? 0)"
        do {
            var q: [String: String] = [:]
            if let cid = session.cityId { q["city_id"] = String(cid) }
            var path = "api/v1/organizations"
            switch kind {
            case .all:
                path = "api/v1/shops"
            case .restaurants:
                q["type"] = "restaurant"
            case .shops:
                q["type"] = "store"
            case .services:
                q["type"] = "service"
            case .lodging:
                // Сюда мы в норме не попадаем: чип «Жильё» открывает раздел и
                // возвращается на место (см. ChipRow ниже). Ветка нужна, чтобы
                // switch был полным, и на всякий случай отдаёт согласованный
                // список — отели/квартиры, а не чужие организации.
                q["type"] = "lodging"
            }
            let list: [Shop] = try await API.shared.list(path, query: q)
            guard myGen == gen else { return }
            shops = list
            shopsKey = key
        } catch is CancellationError {
            // отмена (быстрый повторный запрос) — молча
        } catch {
            guard myGen == gen else { return }
            if shopsKey != key { shops = [] }
            self.error = error.localizedDescription
        }
    }
    private var shopsKey: String?
}

// MARK: - HomeView

struct HomeView: View {
    @EnvironmentObject private var session: Session
    @EnvironmentObject private var router: DeepLinkRouter
    @EnvironmentObject private var coord: NavCoordinator
    @StateObject private var vm = HomeViewModel()
    @ObservedObject private var net = NetworkMonitor.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    // Избранное — с сервером, как в Поиске и разделе «Избранное». Раньше
    // сердечки на Главной жили только на экране: нажатие ничего не сохраняло,
    // а уже добавленное в избранное здесь не отмечалось.
    @State private var favShops: Set<Int> = []
    /// id товаров «Популярное» / «Рекомендуем» в избранном.
    @State private var favPopular: Set<Int> = []
    /// id, по которым запрос ♥ ещё в пути: двойной тап слал POST и DELETE
    /// вперемешку, а loadFavs затирал ещё не подтверждённую отметку.
    @State private var favBusyShops: Set<Int> = []
    @State private var favBusyProducts: Set<Int> = []
    /// ♥ не сохранилось — причина коротким сообщением (раньше откат был молча).
    @State private var favError: String?
    /// Гость нажал ♥ — сначала вход.
    @State private var showAuth = false
    @State private var appeared = false
    /// Чип, выбранный до нажатия на «Жильё» — к нему возвращаемся (см. ChipRow).
    @State private var lastKind: OrgKind = .all
    /// А97: GET /api/v1/features — карточка «Отправить посылку» только при parcels: true.
    @ObservedObject private var features = FeaturesStore.shared
    /// Гость нажал «Отправить посылку» — после входа открываем форму.
    @State private var parcelAfterAuth = false
    private var showParcelCard: Bool { features.current.parcels == true }

    // Единый маршрут навигации таба. ВАЖНО: несколько .navigationDestination(isPresented:)
    // в одном NavigationStack конфликтуют в SwiftUI (срабатывает только первый) — поэтому
    // держим ОДИН destination на enum-маршрут.
    private enum HomeRoute {
        case shop(Shop)
        case orgSlug(String)
        case product(Int)
        case orgPromo(String)             // П-106: «Акции в городе» -> source promo
        case productFrom(Int, VisitFrom)  // П-106: товар из push/ссылки — источник с переходом
        case listing(orgType: String, title: String)
        case becomeSeller
        case about
        case cityFeed      // А5453 «Мой город»
        case cityFind      // А5454 «Найти в городе»
        case hanging       // А5456 «Подвешено в городе»
        case cityMap       // А5457 «Карта города»
        case cityChat      // А5459 «Чат города»
    }
    @State private var route: HomeRoute?

    /// Переход с корня таба. Тап по вкладке снимает стек, но SwiftUI не всегда
    /// сбрасывает navigationDestination(isPresented:) — route оставался «висеть»,
    /// и повторное присваивание не меняло Binding: тап по организации или
    /// популярному товару ничего не открывал. Сначала сбрасываем, потом идём.
    private func go(_ r: HomeRoute) {
        if route == nil { route = r; return }
        route = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { route = r }
    }

    /// Выбор в шторке города. Вопрос про корзину готовим ДО смены (нужен прежний город),
    /// город меняется сразу в любом случае — отказ от смены не нужен (решение владельца №1).
    private func pickCity(_ id: Int, _ name: String) {
        // Запасная строка «текущий город» без id (список не загрузился):
        // раньше уходил city_id=0, и Главная грузила не тот город.
        guard id > 0 else { showCitySheet = false; return }
        if id != session.cityId {
            cityCartQuestion = Cart.shared.cityChangeQuestion(to: id, from: session.cityId, fromName: session.cityName)
        }
        session.cityName = name
        session.cityId = id            // смена cityId → onChange ниже перезагрузит данные
        showCitySheet = false
    }

    /// Алерт — только когда шторка уже закрылась (два окна сразу iOS 16 не покажет).
    private func showCityCartAlertIfNeeded() {
        if cityCartQuestion != nil { cityCartAlert = true }
    }

    private func clearCartForCity() {
        cityCartQuestion = nil
        Cart.shared.clearForCityChange()
    }

    // Смена города с шапки Главной.
    @State private var showCitySheet = false
    /// Решение владельца №1: после смены города — «Очистить корзину?», если в ней товары
    /// из другого города. Текст готовит Cart.cityChangeQuestion; алерт — после закрытия шторки.
    @State private var cityCartQuestion: String?
    @State private var cityCartAlert = false
    // Кнопка «Наверх»: прокручено дальше экрана / счётчик нажатий.
    @State private var showTop = false
    @State private var topTick = 0
    @Environment(\.accessibilityReduceMotion) private var ymReduceMotion
    // Профиль открывается из шапки (кнопка в правом углу) — модально.
    // Флаг живёт в NavCoordinator (profileOpen): пуш и ссылка закрывают
    // шторку перед переходом, иначе заказ/чат открывались под ней.

    var body: some View { AnyView(rootScreenBody) }

    // Стирание типа корня (как в ProfileView, 4847301): глубокий тип View переполнял стек.
    @ViewBuilder private var rootScreenBody: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: []) {
                    Color.clear.frame(height: 0).id("homeTop")
                    StaleDataBanner()
                    header
                    // Поиск на Главной — витрина (text=nil), тап через собственный onTap
                    // компонента уводит на вкладку «Поиск» (индекс 1).
                    // Вкладка «Поиск» сразу ставит курсор в поле — клавиатура с первого
                    // касания (раньше нужно было тапнуть ещё раз уже там).
                    SearchField(onTap: { openSearchFocused() })
                        .padding(.horizontal, YMSpace.xl)
                        .padding(.top, 14)

                    // Сторис-лента (баннеры города). Пусто/ошибка → сама рисует EmptyView.
                    // Отступ сверху (6) перенесён внутрь StoriesView — только при баннерах.
                    StoriesView(cityId: session.cityId, reloadTick: vm.loadTick)

                    // А5453/А5454: «Мой город» и «Найти товар в городе» — только при features.city_feed / city_find.
                    CityHomeCards(onFeed: { go(.cityFeed) })
                    // А5456: «Подвешено в городе» — только при features.gifts и city_total_qty > 0.
                    HangingHomeBlock(cityId: session.cityId, onOpen: { go(.hanging) })

                    // Чип «Отправить посылку» — по тому же правилу, что карточка А97
                    // (сервер прямо сказал parcels: true), тап — как «Профиль → Отправить посылку».
                    ChipRow(selected: $vm.kind,
                            extra: showParcelCard ? (label: "Отправить посылку", action: { openParcel() }) : nil) { k in
                        // «Жильё» — не фильтр, а отдельный раздел: у него свой
                        // поиск по датам и гостям. Открываем его поверх таба и
                        // возвращаем чип на прежний, чтобы список под ним
                        // остался тем, что человек видел до нажатия.
                        if k == .lodging {
                            vm.kind = lastKind
                            coord.openLodging()
                            return
                        }
                        lastKind = k
                        // Остальные чипы (Все/Рестораны/Магазины/Услуги) — инлайн-загрузка.
                        Task { await vm.changeKind(k, session: session) }
                    }
                    .padding(.top, 12)

                    // ЯКОРЬ ЗАВИСИМОСТИ SwiftUI — НЕ УДАЛЯТЬ (это та самая «отладочная» строка,
                    // с которой «Магазины» заработали). Внутри LazyVStack секция списка не
                    // перерисовывалась при смене раздела/города — явное чтение
                    // vm.kind/vm.shops/vm.error/session.cityId в теле экрана заставляет body
                    // переоценивать список. Раскладка полная (как у рабочей строки), цвет —
                    // прозрачный, поэтому текста на экране не видно.
                    Text("город=\(session.cityId.map(String.init) ?? "нет") · раздел=\(vm.kind.rawValue) · пришло=\(vm.shops.count)\(vm.error.map { " · \($0)" } ?? "")")
                        .ymFont(11, weight: .semibold)
                        .foregroundStyle(.clear)
                        // Строка невидима глазом, но VoiceOver читал её вслух
                        // («город=1 · раздел=all · пришло=12», а при сбое — и
                        // текст ошибки). Скрываем из доступности и убираем из
                        // раскладки, зависимость body от полей сохраняется.
                        .accessibilityHidden(true)
                        .frame(maxWidth: .infinity, maxHeight: 0, alignment: .leading)
                        .clipped()

                    // kM_ios_promos: вместо баннера «О Yumurta» — акции заведений города
                    // («О Yumurta» теперь в Профиле).
                    CityPromosBlock(cityId: session.cityId, onOpenShop: { go(.orgPromo($0)) })

                    if vm.loading {
                        loadingSkeleton
                    } else if let e = vm.error, vm.shops.isEmpty, vm.popular.isEmpty {
                        errorState(e)
                    } else {
                        // Смена чипа: прежний раздел остаётся на месте притушенным
                        // (тап по нему отключён) под индикатором — без скелетона и прыжка.
                        content
                            .opacity(kindSwitching ? 0.45 : 1)
                            .allowsHitTesting(!kindSwitching)
                            .overlay(alignment: .top) {
                                if kindSwitching {
                                    ProgressView()
                                        .tint(YMColor.accent)
                                        .padding(.top, 28)
                                        .accessibilityLabel("Обновляем")
                                }
                            }
                    }

                    Color.clear.frame(height: 24)
                }
                .ymReadableWidth()
                .ymTrackScrollFar(space: "homeScroll", isFar: $showTop)
            }
            .coordinateSpace(name: "homeScroll")
            .onChange(of: topTick) { _ in
                withAnimation(ymReduceMotion ? nil : .easeInOut(duration: 0.4)) { proxy.scrollTo("homeTop", anchor: .top) }
            }
            }
            .background(YMColor.bg.ignoresSafeArea())
            .navigationBarHidden(true)
            .overlay(alignment: .bottomTrailing) {
                if showTop {
                    ScrollTopButton { topTick += 1 }
                        .padding(.trailing, YMForm.screenPadding)
                        .padding(.bottom, 16)
                        .transition(.opacity)
                }
            }
            .animation(ymReduceMotion ? nil : .easeOut(duration: YMDur.floatingCart), value: showTop)
            // Отдельная задача: отмена задачи экрана (переход на другую вкладку
            // по push при холодном старте, жест обновления) раньше обрывала
            // загрузку, все try? давали [] — и главная оставалась пустой до
            // ручного обновления, потому что первая загрузка уже «случилась».
            .refreshable { await Task { await vm.load(session: session) }.value }
            .task { await Task { await vm.firstLoad(session: session) }.value }
            // А97: что включено на площадке (кэш на минуту — запрос не чаще раза в минуту).
            .task { await features.refresh() }
            .onAppear {
                Task { await features.refresh() }
                // Возврат на вкладку: данные старше 10 минут — тихо перечитываем.
                if net.online { vm.refreshIfStale(session: session) }
            }
            // Возврат из фона (как Android ON_RESUME → refreshIfStale): утром не
            // висят вчерашние «Открыто/Закрыто», акции и популярное.
            .onChange(of: scenePhase) { phase in
                if phase == .active && net.online { vm.refreshIfStale(session: session) }
            }
            // Отметки избранного: по входу/выходу и при возврате на Главную
            // (сердечко могли поменять в заведении или в Поиске).
            .task(id: session.isLoggedIn) { await loadFavs() }
            // Город выбирается в онбординге ПОСЛЕ первой загрузки главной (HomeView рендерится
            // под онбордингом). Поэтому при смене cityId (онбординг / шторка города) —
            // перезагружаем данные под новый город, иначе организации не появляются.
            .onChange(of: session.cityId) { newId in
                if let auto = vm.autoPickedCityId, auto == newId {
                    vm.autoPickedCityId = nil
                    return
                }
                Task { await vm.load(session: session) }
            }
            // Причина отказа ♥ на Главной.
            .errorToast($favError)
            // Переходы из карточек: организация → OrgView, популярный товар → ProductView.
            // ОДИН destination на все переходы таба (организация / товар / листинг категорий).
            .navigationDestination(isPresented: Binding(
                get: { route != nil }, set: { if !$0 { route = nil } }
            )) {
                switch route {
                case .shop(let s):                   OrgView(shop: s, source: "home")
                case .orgSlug(let slug):             OrgView(shopSlug: slug, source: "home")
                case .orgPromo(let slug):            OrgView(shopSlug: slug, source: "promo")
                case .product(let id):               ProductView(id: id, source: "home")
                case .productFrom(let id, let from): ProductView(id: id, source: from.source, campaign: from.campaign)
                case .listing(let type, let title):  ListingView(orgType: type, title: title, cityId: session.cityId)
                case .becomeSeller:                  BecomeSellerView()
                case .about:                         AboutView()
                case .cityFeed:                      CityFeedView()
                case .cityFind:                      CityFindView()
                case .hanging:                       HangingCityView(cityId: session.cityId)
                case .cityMap:                       CityMapView()
                case .cityChat:                      ChatRoomsView()
                case .none:                          EmptyView()
                }
            }
            // Смена города с шапки: выбор → Session (id/name) + перезагрузка данных.
            .sheet(isPresented: $showCitySheet, onDismiss: { showCityCartAlertIfNeeded() }) {
                CityPickerSheet(
                    currentId: session.cityId,
                    currentName: session.cityName
                ) { id, name in
                    pickCity(id, name)
                }
            }
            // Решение владельца №1: город уже сменён; «Оставить» — корзина остаётся как есть.
            .alert("Очистить корзину?", isPresented: $cityCartAlert) {
                Button("Очистить", role: .destructive) { clearCartForCity() }
                Button("Оставить", role: .cancel) { cityCartQuestion = nil }
            } message: {
                Text(cityCartQuestion ?? "")
            }
            // Профиль модально (вкладки профиля больше нет — доступ из шапки).
            .sheet(isPresented: $coord.profileOpen) {
                ProfileView()
                    .ymSheetChrome()
                    .environmentObject(session)
                    .environmentObject(Cart.shared)
                    .environmentObject(DeepLinkRouter.shared)
                    .environmentObject(NavCoordinator.shared)
                    // Заведение и товар из «Избранного» внутри шторки: общие окна
                    // корзины отсюда не видны — эти экраны показывают их сами.
                    .environment(\.ymNestedPresentation, true)
            }
            // Пуш «цена снизилась / снова в наличии» (product_id) — карточка товара.
            // onAppear — холодный старт: значение выставлено до появления экрана.
            .onChange(of: coord.pendingProductId) { id in openPendingProduct(id) }
            .onAppear { openPendingProduct(coord.pendingProductId) }
            // «Рекомендуем вам» — личная подборка по заказам: после выхода и входа
            // другим человеком на Главной оставалась подборка прежнего.
            .onChange(of: session.token) { _ in
                Task { await vm.reloadRecommendations(session: session) }
            }
            // Сеть вернулась: если экран остался на сохранённых данных или с ошибкой — обновляем сами.
            .onChange(of: net.online) { online in
                if online { reloadAfterNetworkBack() }
            }
        }
    }

    /// Тап по строке поиска: вкладка «Поиск» и сразу фокус в поле.
    private func openSearchFocused() {
        Haptics.light()
        SearchFocusRequest.shared.request()
        router.requestedTab = 1
    }

    /// Идёт смена чипа поверх показанного прежнего раздела.
    private var kindSwitching: Bool { vm.refreshing && vm.shownKind != vm.kind }

    private func reloadAfterNetworkBack() {
        guard !vm.loading, !vm.refreshing else { return }
        guard OfflineCache.shared.staleAt != nil || vm.error != nil else { return }
        Task { await vm.load(session: session) }
    }

    // MARK: Header (kicker «ВАШ ГОРОД» + город ▾ + аватар)

    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Ваш город".uppercased())
                    .ymFont(11, weight: .semibold)
                    .tracking(1.2)
                    .foregroundStyle(YMColor.accent)
                Button {
                    Haptics.selection()
                    showCitySheet = true   // шторка выбора города
                } label: {
                    HStack(spacing: 5) {
                        // Город ещё не выбран (первый запуск без сети) — раньше здесь
                        // стояла «Москва», хотя заведения были не московские.
                        Text(session.cityName ?? "Выберите город")
                            .ymFont(19, weight: .bold)
                            .foregroundStyle(YMColor.text)
                        Text("▾")
                            .ymFont(12)
                            .foregroundStyle(YMColor.muted)
                            .offset(y: 1)
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer()
            HStack(spacing: 10) {
                // Код для бонусов в одно нажатие (гость - сначала вход).
                BonusCodeButton {
                    Image(systemName: "qrcode")
                        .ymIcon(17, weight: .semibold)
                        .foregroundStyle(YMColor.accent)
                        .frame(width: 42, height: 42)
                        .background(YMColor.surface2, in: Circle())
                        .overlay(Circle().strokeBorder(YMColor.accent, lineWidth: 1.5))
                }
                avatar
            }
        }
        .padding(.horizontal, YMSpace.xl)
        .padding(.top, 6)
    }

    // Кнопка профиля в правом углу шапки (профиль убран из нижних вкладок).
    private var avatar: some View {
        Button {
            Haptics.selection()
            coord.profileOpen = true
        } label: {
            Image(systemName: "person.fill")
                .accessibilityLabel("Профиль")
                .ymIcon(17, weight: .semibold)
                .foregroundStyle(YMColor.accent)
                .frame(width: 42, height: 42)
                .background(YMColor.surface2, in: Circle())
                .overlay(Circle().strokeBorder(YMColor.accent, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
    }

    // MARK: Content

    private var content: some View {
        VStack(spacing: 0) {
            // Обновление не удалось, а прежний список на экране — говорим об этом
            // (раньше молча оставались старые данные, как будто всё свежее).
            if vm.error != nil && !vm.shops.isEmpty && !vm.refreshing {
                refreshFailedRow
            }
            // «Повторить заказ из …» — последний завершённый заказ (гостю и без заказов — нет карточки).
            if let lo = vm.lastOrder {
                RepeatOrderCard(shopName: lo.shopName ?? "") {
                    // Экран заказа сам выполняет повтор (GET reorder, вопрос при корзине другого заведения).
                    OrderRepeatIntent.open(lo.id, repeatOrder: true)
                }
                .padding(.horizontal, YMSpace.xl)
                .padding(.top, 16)
            }

            // «Купить снова» — товары, которые клиент уже заказывал (гостю и без данных — полки нет).
            BuyAgainShelf { go(.product($0)) }

            // «Вы заказывали» — заведения, где клиент уже заказывал (у гостя пусто — блока нет).
            let again = vm.orderedAgain.filter { !($0.slug ?? "").isEmpty }.prefix(10)
            if !again.isEmpty {
                SectionHeader(title: "Вам как всегда?", actionTitle: nil, action: nil)
                    .padding(.top, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: YMSpace.md) {
                        ForEach(Array(again)) { s in
                            OrderedAgainCard(shop: s) { go(.orgSlug(s.slug ?? "")) }
                        }
                    }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.top, 4)
                }
            }

            // «Вы часто берёте» (П-72 п.6) - блок рисуется, только если сервер прислал товары.
            OftenBoughtRow(items: Array(vm.oftenBought.prefix(10))) { go(.product($0)) }

            // «Популярное в городе» — горизонтальная карусель PopularCard.
            if !vm.popular.isEmpty {
                SectionHeader(title: "Популярное в городе", actionTitle: "Все") {
                    // Раньше «Все» уводило на вкладку «Поиск» с пустым полем. Сервер
                    // отдаёт подборку целиком (12, без страниц) — ведём в список
                    // заведений текущего раздела, как «Все» у списка ниже.
                    go(.listing(orgType: sectionOrgType, title: sectionTitle))
                }
                .padding(.top, 16)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: YMSpace.md) {
                        ForEach(Array(vm.popular.enumerated()), id: \.element.uid) { idx, item in
                            PopularCard(
                                title: item.name ?? "—",
                                tag: item.category ?? item.shopName,
                                rating: nil,
                                photoURL: API.imageURL(item.photo),   // карточка 146 pt — card 600 px, не превью
                                tone: idx,
                                // Паритет с Android: цена в карточке подборки.
                                priceText: UnitPrice.of(item)?.main ?? Money.format(Money.dec(item.price)),
                                wholesaleLabel: item.wholesaleLabel,
                                unitPriceText: UnitPrice.of(item)?.sub,
                                isFav: favPopular.contains(item.id),
                                onFav: { setFavProduct(item.id, on: $0) }
                            ) {
                                go(.product(item.id))   // → карточка товара
                            }
                            .equatable()
                        }
                    }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.top, 4)
                }
            }

            // «Рекомендуем вам» — персональные товары (рисуем только если непусто).
            if !vm.recommendationsShown.isEmpty {
                SectionHeader(title: "Сейчас заказывают", actionTitle: nil, action: nil)
                    .padding(.top, 18)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: YMSpace.md) {
                        ForEach(Array(vm.recommendationsShown.enumerated()), id: \.element.uid) { idx, item in
                            PopularCard(
                                title: item.name ?? "—",
                                tag: item.category ?? item.shopName,
                                rating: nil,
                                photoURL: API.imageURL(item.photo),   // карточка 146 pt — card 600 px, не превью
                                tone: idx,
                                // Паритет с Android: цена в карточке подборки.
                                priceText: UnitPrice.of(item)?.main ?? Money.format(Money.dec(item.price)),
                                wholesaleLabel: item.wholesaleLabel,
                                unitPriceText: UnitPrice.of(item)?.sub,
                                isFav: favPopular.contains(item.id),
                                onFav: { setFavProduct(item.id, on: $0) }
                            ) {
                                go(.product(item.id))   // → карточка товара
                            }
                            .equatable()
                        }
                    }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.top, 4)
                }
            }

            // «Рестораны» / организации — вертикальный список OrgCard.
            if !vm.shops.isEmpty {
                SectionHeader(title: sectionTitle, actionTitle: "Все") {
                    // «Все» → раздел листингом (при чипе «Все» — все заведения города).
                    go(.listing(orgType: sectionOrgType, title: sectionTitle))
                }
                .padding(.top, 18)
                LazyVStack(spacing: YMSpace.lg) {
                    ForEach(Array(vm.shops.enumerated()), id: \.element.id) { idx, shop in
                        VStack(spacing: YMSpace.lg) {
                            OrgCard(shop: shop, tone: idx, isFav: favShops.contains(shop.id),
                                    onFav: { setFavShop(shop.id, on: $0) }) {
                                go(.shop(shop))   // → карточка организации
                            }
                            .equatable()
                            .opacity(appeared || reduceMotion ? 1 : 0)
                            .offset(y: appeared || reduceMotion ? 0 : 12)
                            .animation(
                                YMMotion.adaptive(YMMotion.spring.delay(Double(idx) * 0.04),
                                                  reduceMotion: reduceMotion),
                                value: appeared
                            )
                            // А97: «Отправить посылку» — после второго заведения (меньше — после последнего).
                            if showParcelCard && idx == min(1, vm.shops.count - 1) {
                                ParcelPromoCard { openParcel() }
                            }
                            // Промо-карточка «Стать продавцом» после каждых 3 заведений.
                            if (idx + 1) % 3 == 0 {
                                BecomeSellerPromoCard { go(.becomeSeller) }
                            }
                        }
                    }
                }
                .padding(.horizontal, YMSpace.xl)
                .padding(.top, 4)
                .onAppear { appeared = true }
            } else if let e = vm.error, !vm.popular.isEmpty {
                // «Популярное» пришло, а список заведений — нет (таймаут на
                // мобильной сети): под каруселью было пусто, без ошибки и «Повторить».
                errorState(e)
            }

            if vm.popular.isEmpty && vm.shops.isEmpty {
                emptyState
            }
            // А97: заведений нет (пустой город / раздел) — карточка посылки отдельно.
            if showParcelCard && vm.shops.isEmpty && vm.error == nil {
                ParcelPromoCard { openParcel() }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.top, 18)
            }
        }
        // Вход для ♥ гостя. Шторка — на содержимом, а не на корне экрана:
        // там уже висят выбор города и профиль.
        .sheet(isPresented: $showAuth, onDismiss: {
            // А97: гость нажимал «Отправить посылку» — вошёл: открываем форму.
            guard parcelAfterAuth else { return }
            parcelAfterAuth = false
            if session.isLoggedIn { openParcel() }
        }) {
            NavigationStack {
                AuthView(onAuthed: { showAuth = false })
            }
            .environmentObject(session)
        }
    }

    /// А97: «Отправить посылку» — тот же экран, что «Профиль → Отправить посылку» (в шторке профиля).
    /// Гость — сначала вход.
    private func openParcel() {
        guard session.isLoggedIn else {
            parcelAfterAuth = true
            showAuth = true
            return
        }
        coord.profileOpen = true
        ProfilePushIntent.open(.parcelNew)
    }

    /// Заголовок — по разделу, который РЕАЛЬНО на экране (shownKind): пока идёт
    /// смена чипа, под «Магазинами» ещё притушенные рестораны.
    private var sectionTitle: String {
        switch vm.shownKind {
        // Под «Все» список смешанный (магазины, услуги) — не «Рестораны».
        case .all:               return "Заведения"
        case .restaurants:       return "Рестораны"
        case .shops:             return "Магазины"
        case .services:          return "Услуги"
        // Чип «Жильё» не остаётся выбранным: он открывает раздел и
        // возвращается на прежний (см. ChipRow выше). Ветка нужна, чтобы
        // switch был полным, и на всякий случай даёт осмысленный заголовок.
        case .lodging:           return "Жильё"
        }
    }

    /// orgType раздела для листинга. «Все» — листинг всех типов (/shops), а не
    /// вкладка «Поиск» с пустым полем, как раньше.
    private var sectionOrgType: String {
        switch vm.shownKind {
        case .all:         return "all"
        case .restaurants: return "restaurant"
        case .shops:       return "store"
        case .services:    return "service"
        case .lodging:     return "lodging"
        }
    }

    // MARK: States

    private var loadingSkeleton: some View {
        VStack(spacing: YMSpace.lg) {
            // карусель
            HStack(spacing: YMSpace.md) {
                ForEach(0..<3, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonBox(radius: YMRadius.card).frame(width: 146, height: 104)
                        SkeletonBox().frame(width: 110, height: 12)
                        SkeletonBox().frame(width: 70, height: 10)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // крупные карточки
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    SkeletonBox(radius: YMRadius.card).frame(height: 150)
                    SkeletonBox().frame(width: 160, height: 16)
                    SkeletonBox().frame(width: 200, height: 12)
                }
            }
        }
        .padding(.horizontal, YMSpace.xl)
        .padding(.top, 20)
    }

    /// «Не удалось обновить» над сохранённым списком (как Android).
    private var refreshFailedRow: some View {
        HStack(spacing: YMSpace.md) {
            Image(systemName: "exclamationmark.triangle")
                .ymIcon(15, weight: .semibold)
                .foregroundStyle(YMColor.muted)
                .accessibilityHidden(true)
            Text("Не удалось обновить")
                .font(YMFont.callout)
                .foregroundStyle(YMColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Повторить") {
                Haptics.light()
                Task { await vm.load(session: session) }
            }
            .font(YMFont.subhead)
            .foregroundStyle(YMColor.accent)
            .frame(minHeight: 44)
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.vertical, YMSpace.xs)
        .ymCard(radius: YMRadius.card)
        .padding(.horizontal, YMSpace.xl)
        .padding(.top, 16)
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
            Button("Повторить") { Task { await vm.load(session: session) } }
                .buttonStyle(YMSecondaryButtonStyle())
                .frame(maxWidth: 200)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xxxl)
        .padding(.top, 60)
    }

    private var emptyState: some View {
        VStack(spacing: YMSpace.sm) {
            Text("Пока пусто")
                .font(YMFont.title3)
                .foregroundStyle(YMColor.text)
            Text("В вашем городе для выбранного раздела пока нет заведений.")
                .font(YMFont.callout)
                .foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
            // Пустой город/раздел был тупиком: только текст, без действия.
            // Город — та же шторка, что в шапке.
            Button(session.cityId == nil ? "Выбрать город" : "Выбрать другой город") {
                Haptics.selection()
                showCitySheet = true
            }
            .buttonStyle(YMSecondaryButtonStyle())
            .frame(maxWidth: 240)
            .padding(.top, YMSpace.sm)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xxxl)
        .padding(.top, 50)
    }

    private func openPendingProduct(_ id: Int?) {
        guard let id, id > 0 else { return }
        let from = coord.pendingProductFrom
        coord.pendingProductId = nil
        coord.pendingProductFrom = VisitFrom()
        go(.productFrom(id, from))
    }

    // MARK: Fav bindings (с сервером, откат при ошибке)

    private func setFavShop(_ id: Int, on: Bool) {
        guard session.isLoggedIn else { showAuth = true; return }
        // Предыдущий запрос по этому заведению ещё идёт — тап игнорируем.
        guard !favBusyShops.contains(id) else { return }
        favBusyShops.insert(id)
        if on { favShops.insert(id) } else { favShops.remove(id) }
        Task {
            do {
                if on { try await API.shared.postVoid("api/v1/favorites/\(id)") }
                else  { try await API.shared.deleteVoid("api/v1/favorites/\(id)") }
                await MainActor.run { OrgFavIds.shared.mark(id, on: on) }
            } catch {
                await MainActor.run {
                    if on { favShops.remove(id) } else { favShops.insert(id) }
                    favError = error.userMessage
                }
            }
            await MainActor.run { _ = favBusyShops.remove(id) }
        }
    }
    private func setFavProduct(_ id: Int, on: Bool) {
        guard session.isLoggedIn else { showAuth = true; return }
        // Предыдущий запрос по этому товару ещё идёт — тап игнорируем.
        guard !favBusyProducts.contains(id) else { return }
        favBusyProducts.insert(id)
        if on { favPopular.insert(id) } else { favPopular.remove(id) }
        Task {
            do {
                if on { try await API.shared.postVoid("api/v1/product-favorites/\(id)") }
                else  { try await API.shared.deleteVoid("api/v1/product-favorites/\(id)") }
                await FavReloadGate.productChanged()   // Круг Ц
            } catch {
                await MainActor.run {
                    if on { favPopular.remove(id) } else { favPopular.insert(id) }
                    favError = error.userMessage
                }
            }
            await MainActor.run { _ = favBusyProducts.remove(id) }
        }
    }

    /// Отметки избранного с сервера. Гостю — пусто (сердечки прежнего аккаунта
    /// не остаются). Сбой — прежние отметки не трогаем.
    private func loadFavs() async {
        guard session.isLoggedIn else { favShops = []; favPopular = []; return }
        // Круг Ц: не чаще раза в 60 с, если избранное не менялось.
        guard await FavReloadGate.shouldLoadFavs(screen: "home") else { return }
        // Для id с запросом «в пути» оставляем локальную отметку — ответ
        // сервера мог быть снят до этого нажатия.
        // Версия набора избранных заведений — до запроса (перф №7).
        let favVer = await MainActor.run { OrgFavIds.shared.version }
        // Два независимых запроса — параллельно (раньше шли друг за другом).
        async let idsReq: [Int]? = try? await API.shared.list("api/v1/product-favorites/ids")
        async let favsReq: [Shop]? = try? await API.shared.list("api/v1/favorites")
        let (idsRes, favsRes) = await (idsReq, favsReq)
        if idsRes != nil || favsRes != nil { await FavReloadGate.markLoaded(screen: "home") }
        if let ids = idsRes {
            var next = Set(ids)
            for b in favBusyProducts { if favPopular.contains(b) { next.insert(b) } else { next.remove(b) } }
            favPopular = next
        }
        if let favs = favsRes {
            // Перф №7: набор id для карточки заведения — пока нет нажатий «в пути»
            // и не было тапов по ♥ с момента запроса.
            if favBusyShops.isEmpty {
                let serverIds = favs.map { $0.id }
                await MainActor.run { OrgFavIds.shared.replace(with: serverIds, ifVersion: favVer) }
            }
            var next = Set(favs.map { $0.id })
            for b in favBusyShops { if favShops.contains(b) { next.insert(b) } else { next.remove(b) } }
            favShops = next
        }
    }
}

// MARK: - ParcelPromoCard (А97)

/// «Отправить посылку» между заведениями — в стиле карточки «Добавьте свою организацию»
/// (BecomeSellerPromoCard). Тексты — общие с Android (HomeScreen.ParcelPromoCard).
struct ParcelPromoCard: View {
    var onTap: () -> Void

    var body: some View {
        Button {
            Haptics.light()
            onTap()
        } label: {
            VStack(alignment: .leading, spacing: YMSpace.sm) {
                Text("КУРЬЕР YUMURTA")
                    .font(YMFont.styled(.caption2, .semibold))
                    .foregroundStyle(YMColor.accent)
                Text("Отправить посылку")
                    .font(YMFont.title3).foregroundStyle(YMColor.text)
                Text("Курьер заберёт и привезёт документы, пакеты, коробки и грузы. Людей и животных не возим.")
                    .font(YMFont.callout).foregroundStyle(YMColor.muted)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text("Вызвать курьера").font(YMFont.headline).foregroundStyle(YMColor.accent)
                    Image(systemName: "arrow.right").font(.system(size: 13, weight: .bold)).foregroundStyle(YMColor.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(YMSpace.lg)
            .background(YMColor.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous)
                    .strokeBorder(YMColor.accent.opacity(0.45), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - CityPickerSheet (смена города с Главной)

/// Шторка выбора города: GET api/v1/cities -> [City]. Поиск по названию,
/// текущий город подсвечен золотом + галочкой. Пусто/ошибка → показываем хотя бы
/// текущий город, чтобы список никогда не был пустым (паритет с Android CityPickerSheet).
private struct CityPickerSheet: View {
    let currentId: Int?
    let currentName: String?
    var onPick: (Int, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var cities: [City] = []
    @State private var query = ""
    @State private var loading = true
    /// Список не загрузился (сеть/сервер). Раньше это выглядело как
    /// «Город не найден» (или один текущий город), и повторить было нельзя.
    @State private var loadFailed = false

    // Fallback: если сервер пуст/ошибка — хотя бы текущий город.
    private var source: [City] {
        if !cities.isEmpty { return cities }
        if let name = currentName, !name.isEmpty {
            return [City(id: currentId ?? 0, name: name, region: nil)]
        }
        return []
    }
    private var filtered: [City] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return source }
        return source.filter { ($0.name ?? "").range(of: q, options: .caseInsensitive) != nil }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: YMSpace.md) {
                TextField("Поиск города", text: $query)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, YMSpace.lg)
                    .padding(.vertical, 12)
                    .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                        .strokeBorder(YMColor.hairline, lineWidth: 1))
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.top, YMSpace.md)

                if loading {
                    VStack(spacing: YMSpace.sm) {
                        ForEach(0..<6, id: \.self) { _ in
                            SkeletonBox(radius: YMRadius.control).frame(height: 54)
                        }
                    }
                    .padding(.horizontal, YMSpace.xl)
                } else if loadFailed && cities.isEmpty {
                    VStack(spacing: YMSpace.sm) {
                        Text("Не удалось загрузить список городов. Проверьте интернет.")
                            .font(YMFont.callout)
                            .foregroundStyle(YMColor.muted)
                            .multilineTextAlignment(.center)
                        Button("Повторить") { Task { await loadCities() } }
                            .font(YMFont.styled(.callout, .bold))
                            .foregroundStyle(YMColor.accent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.top, 40)
                } else if filtered.isEmpty {
                    Text("Город не найден")
                        .font(YMFont.callout)
                        .foregroundStyle(YMColor.muted)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                } else {
                    ScrollView {
                        LazyVStack(spacing: YMSpace.sm) {
                            ForEach(filtered) { city in
                                cityRow(city)
                            }
                        }
                        .padding(.horizontal, YMSpace.xl)
                        .padding(.bottom, YMSpace.xl)
                    }
                }
                Spacer(minLength: 0)
            }
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle("Выбор города")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                        .foregroundStyle(YMColor.accent)
                }
            }
            .task { await loadCities() }
        }
    }

    private func cityRow(_ city: City) -> some View {
        let name = city.name ?? "—"
        let selected: Bool = {
            if let id = currentId { return id == city.id }
            return name.caseInsensitiveCompare(currentName ?? "") == .orderedSame
        }()
        return Button {
            Haptics.selection()
            onPick(city.id, name)
        } label: {
            HStack {
                Text(name)
                    .font(.custom(YMFont.golosName(selected ? .bold : .medium), fixedSize: 16))
                    .foregroundStyle(selected ? YMColor.accent : YMColor.text)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .ymIcon(14, weight: .bold)
                        .foregroundStyle(YMColor.accent)
                }
            }
            .padding(.horizontal, YMSpace.lg)
            .padding(.vertical, 14)
            .background(selected ? YMColor.accent.opacity(0.10) : YMColor.surface2,
                        in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                .strokeBorder(selected ? YMColor.accent.opacity(0.5) : YMColor.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func loadCities() async {
        loading = true; loadFailed = false
        do {
            cities = try await API.shared.list("api/v1/cities", query: ["with_orgs": "1"])
        } catch is CancellationError {
        } catch {
            loadFailed = true
        }
        loading = false
    }
}

// MARK: - Карточка «Повторить заказ»

/// «Повторить заказ из <заведение>»: тап открывает заказ и кладёт его состав в корзину.
private struct RepeatOrderCard: View {
    let shopName: String
    let onTap: () -> Void

    var body: some View {
        Button(action: { Haptics.light(); onTap() }) {
            HStack(spacing: YMSpace.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Повторить заказ")
                        .font(YMFont.headline).foregroundStyle(YMColor.text)
                    Text("из \(shopName)")
                        .font(YMFont.subhead).foregroundStyle(YMColor.muted).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("Повторить")
                    .font(YMFont.subhead).foregroundStyle(YMColor.onAccent)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(YMColor.accent, in: Capsule())
            }
            .padding(YMSpace.lg)
            .ymCard(radius: YMRadius.card)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Повторить заказ из \(shopName)")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Карточка «Вы заказывали»

/// Логотип (или буква), название, ★ рейтинг (если > 0), «N заказов».
private struct OrderedAgainCard: View {
    let shop: OrderedAgainShop
    let onTap: () -> Void

    private var name: String { shop.name ?? "" }

    /// Рейтинг, округлённый до одного знака, "4.8"; nil — нет оценок.
    private var ratingText: String? {
        guard let r = shop.rating, r > 0 else { return nil }
        // Запятая, как везде в приложении («4,8», а не «4.8»).
        return RatingFmt.one(r)
    }

    private var ordersText: String? {
        guard let n = shop.orders, n > 0 else { return nil }
        let m10 = n % 10, m100 = n % 100
        let w: String
        if m10 == 1 && m100 != 11 { w = "заказ" }
        else if (2...4).contains(m10) && !(12...14).contains(m100) { w = "заказа" }
        else { w = "заказов" }
        return "\(n) \(w)"
    }

    private var a11y: String {
        var parts: [String] = []
        if !name.isEmpty { parts.append(name) }
        if let r = ratingText { parts.append("рейтинг " + r.replacingOccurrences(of: ".", with: ",")) }
        if let o = ordersText { parts.append(o) }
        return parts.joined(separator: ", ") + ", кнопка"
    }

    var body: some View {
        Button(action: { Haptics.light(); onTap() }) {
            VStack(spacing: 4) {
                Group {
                    if let url = API.thumbURL(shop.logoThumb, shop.logo) {
                        PhotoPlaceholder(url: url, label: "", radius: 28, tone: shop.id, fit: false)
                    } else {
                        ZStack {
                            Circle().fill(YMColor.surface2)
                            Text(String(name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                                .ymFont(20, weight: .bold)
                                .foregroundStyle(YMColor.text)
                        }
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(Circle())

                Text(name)
                    .ymFont(14, weight: .bold)
                    .foregroundStyle(YMColor.text)
                    .lineLimit(1)
                if let r = ratingText {
                    Text("★ " + r).ymFont(12).foregroundStyle(YMColor.muted).lineLimit(1)
                }
                if let o = ordersText {
                    Text(o).ymFont(12).foregroundStyle(YMColor.muted).lineLimit(1)
                }
            }
            .padding(12)
            .frame(width: 132)
            // Редизайн (этап 12): белая карточка, радиус 20, «+» в углу (тап по карточке открывает заведение, как раньше).
            .background(YMUi.card, in: RoundedRectangle(cornerRadius: YMForm.cardRadius, style: .continuous))
            .overlay(alignment: .topTrailing) {
                Image(systemName: "plus")
                    .ymIcon(13, weight: .bold)
                    .foregroundStyle(YMColor.onAccent)
                    .frame(width: 28, height: 28)
                    .background(YMColor.accent, in: Circle())
                    .padding(8)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(CardPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(a11y)
        .accessibilityAddTraits(.isButton)
    }
}
