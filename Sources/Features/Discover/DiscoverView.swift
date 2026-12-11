//
//  DiscoverView.swift — Поиск / Категории / Избранное (premium-клиент)
//
//  Три раздела «Обзора» из макета DiscoverPhone (search | categories | favorites).
//  Строго на дизайн-токенах (YMColor/YMFont/YMSpace/YMRadius), light + dark,
//  Dynamic Type, Reduce Motion. ♥ — пружина + Haptics.
//
//  ТОЧКИ ВХОДА (для навигации / RootTabView):
//    • DiscoverView(mode: .search)      — таб «Поиск»
//    • DiscoverView(mode: .categories)  — раздел «Категории»
//    • DiscoverView(mode: .favorites)   — таб «Избранное»
//  Алиасы для читаемости точек входа табов:
//    • SearchScreen()      == DiscoverView(mode: .search)
//    • CategoriesScreen()  == DiscoverView(mode: .categories)
//    • FavoritesScreen()   == DiscoverView(mode: .favorites)
//
//  ПРИВЯЗКА К API (как в старом Search/Profile):
//    • Поиск:        GET  api/v1/search/smart?q=&city_id=&facets=1[&category_id=]  → {shops, products, facets?}
//    • Категории:    GET  api/v1/org-categories/with-counts?type=store|service|restaurant → [OrgCategory]
//    • Избранное:    GET  api/v1/favorites → [Shop]  ·  GET api/v1/product-favorites → [Product]
//    • Toggle fav:   POST/DELETE api/v1/favorites/{id}  ·  POST/DELETE api/v1/product-favorites/{id}
//  Локальная история/недавние — SearchHistoryStore / RecentStore.
//

import SwiftUI

enum DiscoverMode { case search, categories, favorites }

// MARK: - Точки входа-алиасы (читаемость в RootTabView / навигации)

struct SearchScreen: View { var body: some View { DiscoverView(mode: .search) } }
struct CategoriesScreen: View { var body: some View { DiscoverView(mode: .categories) } }
struct FavoritesScreen: View { var body: some View { DiscoverView(mode: .favorites) } }

// MARK: - Фокус поиска с Главной

/// Тап по строке поиска на Главной: вкладка «Поиск» сразу ставит курсор в поле
/// и открывает клавиатуру (одно касание вместо двух, как в Лавке/Ozon/WB).
/// Флаг одноразовый: срабатывает при первом появлении/обновлении поиска.
final class SearchFocusRequest: ObservableObject {
    static let shared = SearchFocusRequest()
    @Published private(set) var tick = 0
    private var pending = false
    private init() {}

    func request() {
        pending = true
        tick &+= 1
    }

    /// true — фокус запрошен и ещё не выдан (после вызова флаг снят).
    func consume() -> Bool {
        let p = pending
        pending = false
        return p
    }
}

// MARK: - DiscoverView

struct DiscoverView: View {
    let mode: DiscoverMode
    init(mode: DiscoverMode) { self.mode = mode }

    var body: some View {
        switch mode {
        case .search:     SearchSection()
        case .categories: CategoriesSection()
        case .favorites:  FavoritesSection()
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - ПОИСК
// ─────────────────────────────────────────────────────────────────────────────

/// Ответ /search/smart (как в старом клиенте): {shops, products}.
private struct SearchSmartResult: Decodable {
    let shops: [Shop]?
    let products: [Product]?
    /// Фасеты (запрос с facets=1, сайт Т22). Старый сервер поля не шлёт — nil, ряда чипов нет.
    let facets: SearchFacets?
    /// П-94: каким исправлением нашлось (раскладка / опечатка); nil — запрос как есть или старый сервер.
    let corrected: String?
    enum CodingKeys: String, CodingKey { case shops, products, facets, corrected }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shops = try c.decodeIfPresent([Shop].self, forKey: .shops)
        products = try c.decodeIfPresent([Product].self, forKey: .products)
        // Битые фасеты не должны ронять сам поиск.
        facets = (try? c.decodeIfPresent(SearchFacets.self, forKey: .facets)) ?? nil
        let corr = (try? c.decodeIfPresent(String.self, forKey: .corrected)) ?? nil
        corrected = (corr ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : corr
    }
}

/// Ответ /search/suggest: data.suggestions = [{type: product|organization, text}],
/// data.popular = [строки] (частые запросы города, могут отсутствовать/быть пустыми).
/// Разбор терпимый: любая битая часть — просто пусто, поиск от этого не страдает.
private struct SearchSuggestReply: Decodable {
    let suggestions: [String]
    let popular: [String]
    /// П-83: куда ведёт подсказка (ключ — текст в нижнем регистре). Пусто — старый сервер: тап кладёт текст в поиск.
    let targets: [String: SuggestTarget]
    enum CodingKeys: String, CodingKey { case suggestions, popular }
    private struct Item: Decodable {
        let text: String?
        let type: String?
        let id: Int?
        let slug: String?
        enum CodingKeys: String, CodingKey { case text, type, id, slug }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = ((try? c.decodeIfPresent(String.self, forKey: .text)) ?? nil)
            type = ((try? c.decodeIfPresent(String.self, forKey: .type)) ?? nil)
            id = (try? c.decode(LenientInt.self, forKey: .id))?.wrappedValue
            slug = ((try? c.decodeIfPresent(String.self, forKey: .slug)) ?? nil)
        }
        var target: SuggestTarget? {
            switch (type ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
            case "product":
                if let i = id, i > 0 { return .product(i) }
                return nil
            case "organization":
                let s = (slug ?? "").trimmingCharacters(in: .whitespaces)
                return s.isEmpty ? nil : .org(s)
            default: return nil
            }
        }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let items = ((try? c.decodeIfPresent([Item].self, forKey: .suggestions)) ?? nil) ?? []
        suggestions = SearchSuggestReply.clean(items.compactMap { $0.text }, limit: 8)
        var tg: [String: SuggestTarget] = [:]
        for it in items {
            let key = (it.text ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            if key.isEmpty { continue }
            if tg[key] == nil, let t = it.target { tg[key] = t }
        }
        targets = tg
        let pop = ((try? c.decodeIfPresent([String].self, forKey: .popular)) ?? nil) ?? []
        popular = SearchSuggestReply.clean(pop, limit: 8)
    }
    /// Без пустых и повторов (регистр не учитывается), не больше limit.
    static func clean(_ raw: [String], limit: Int) -> [String] {
        var seen = Set<String>(); var out: [String] = []
        for s in raw {
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { continue }
            if seen.insert(t.lowercased()).inserted { out.append(t) }
            if out.count >= limit { break }
        }
        return out
    }
}

/// data.facets: {"categories":[{"id":3,"name":"Пицца","count":12}],
/// "price":{"min":"490.00","max":"950.00"}}; price = null при пустой выдаче.
private struct SearchFacets: Decodable {
    @LossyList var categories: [SearchFacetCategory]?
    let price: SearchFacetPrice?
}

private struct SearchFacetCategory: Codable, Hashable, Identifiable {
    let id: Int
    let name: String
    let count: Int
    enum CodingKeys: String, CodingKey { case id, name, count }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // id/count — int, но терпимо к строкам; нет id (0) — чип не показываем.
        id = (try? c.decode(LenientInt.self, forKey: .id))?.wrappedValue ?? 0
        name = ((try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil) ?? ""
        count = (try? c.decode(LenientInt.self, forKey: .count))?.wrappedValue ?? 0
    }
}

/// Деньги строкой ("490.00") — только Decimal. В экране поиска полей цены (price_min/
/// price_max) нет, поэтому плейсхолдеры «от 490» / «до 950» пока негде показать.
private struct SearchFacetPrice: Codable, Hashable {
    @LenientDecimal var min: Decimal?
    @LenientDecimal var max: Decimal?
}

/// Единый маршрут перехода для всех секций вкладки (поиск / категории / избранное).
///
/// ПОЧЕМУ ОДНО СОСТОЯНИЕ, А НЕ ДВА. Раньше переход хранился в двух @State
/// (`pushedShop` и `pushedProduct`) и на экране висело два
/// `navigationDestination(isPresented:)`. SwiftUI оставляет в силе только один
/// из них — у второго перестаёт срабатывать закрытие, и его @State так и
/// остаётся заполненным после возврата назад. Дальше ЛЮБАЯ перерисовка экрана
/// (переключение сегмента «Организации ⇄ Товары», обновление списка) снова
/// видела «есть куда переходить» и повторно открывала прошлый экран: тап по
/// «Товары» открывал организацию, тап по «Организации» — товар.
///
/// РЕШЕНИЕ: ОДНО состояние `route` и ОДИН `navigationDestination` на экран —
/// ровно так, как на Главной (HomeView.HomeRoute), которая работает.
///
/// Почему НЕ `NavigationStack(path:)`: экраны, которые открываются отсюда
/// (OrgView, ProductView, ListingView), толкают дальше своими средствами —
/// `navigationDestination(isPresented:)` и обычным NavigationLink. Эти переходы
/// физически не попадают в типизированный path, поэтому path перестаёт
/// соответствовать реальной глубине стека: после «назад» в нём остаётся запись,
/// и следующая перерисовка открывает прошлый экран заново. Пока ВСЕ экраны
/// приложения не переведены на один общий маршрут, один флаг честнее path.
/// Куда ведёт подсказка поиска типа product / organization (П-83: id и slug в suggestions[]).
private enum SuggestTarget: Hashable {
    case product(Int)
    case org(String)
}

private enum DiscoverRoute: Hashable {
    case shop(Shop)
    case orgSlug(String)
    case product(Int)
    case listing(orgType: String, title: String, categoryId: Int?)
    case cityFind   // А5454 «Найти в городе»
    case categories // «Все категории» из Поиска (паритет с Android)
}

private struct SearchSection: View {
    @EnvironmentObject private var session: Session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Жирное вхождение в подсказках растёт с крупным шрифтом так же, как
    // остальная строка (.ymFont, YMScaledFont): при обычном размере — 14.5.
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var hlScaled: CGFloat = 14.5
    @FocusState private var focused: Bool
    /// Запрос фокуса с Главной (тап по строке поиска там).
    @ObservedObject private var focusReq = SearchFocusRequest.shared

    @State private var q = ""
    @State private var shops: [Shop] = []
    @State private var products: [Product] = []
    @State private var loading = false
    /// Поиск не выполнился (сеть/сервер) — раньше показывалось «Ничего не найдено».
    @State private var searchFailed = false
    @State private var searchTask: Task<Void, Never>?
    /// Номер последнего запущенного запроса: отменённый запрос гасит индикатор,
    /// только если после него не стартовал новый (иначе «крутилка» пропадала при живом поиске).
    @State private var searchSeq = 0
    /// Обрезанный текст последнего запущенного поиска: пробел в конце или в
    /// начале не меняет запрос — раньше он отменял идущий поиск и слал тот же заново.
    @State private var searchedKey = ""
    /// Фасеты поиска (сайт Т22): категории выдачи. Держим фасеты ЗАПРОСА БЕЗ фильтра
    /// категории — при выбранной категории ряд чипов не исчезает и можно переключиться.
    @State private var facets: SearchFacets?
    @State private var correctedQuery: String?
    /// Выбранная категория (category_id); nil — «Все».
    @State private var categoryId: Int?
    // Пустые на старте — заполняет .onAppear ниже. Начальное значение @State
    // вычисляется при КАЖДОЙ пересборке экрана (а она идёт с корня вкладок при
    // любом изменении корзины, сети, сессии): чтение настроек и разбор JSON
    // «недавно смотрели» шли на главном потоке впустую — результат отбрасывался.
    @State private var history: [String] = []
    @State private var recent: [RecentProduct] = []
    /// Подсказки сервера (/search/suggest) к набранному тексту и «Популярное» города.
    @State private var serverSuggest: [String] = []
    @State private var serverTargets: [String: SuggestTarget] = [:]
    @State private var serverPopular: [String] = []
    @State private var suggestTask: Task<Void, Never>?

    // Локальные избранные (оптимистично; toggle синхронизируется с сервером).
    @State private var favShops: Set<Int> = []
    @State private var favProducts: Set<Int> = []
    /// Товары, по которым запрос ♥ ещё идёт: повторный тап игнорируем (как на
    /// Главной) — двойной тап слал POST и DELETE разом, итог на сервере был случайным.
    @State private var favBusyProducts: Set<Int> = []
    /// ♥ не сохранилось — причина коротким сообщением (раньше откат был молча).
    @State private var favError: String?
    /// Гость нажал ♥ — сначала вход (избранное хранится в аккаунте).
    @State private var showAuth = false

    // Навигация внутри своего NavigationStack: одно состояние на переход.
    @State private var route: DiscoverRoute?

    /// Голосовой ввод и сканер штрихкодов в строке поиска.
    @StateObject private var voice = VoiceSearcher()
    @State private var showScanner = false
    /// Сообщение про голосовой поиск (нет доступа к микрофону и т.п.).
    @State private var voiceError: String?

    /// Переход с корня таба. Тап по вкладке снимает стек, но SwiftUI не всегда
    /// сбрасывает navigationDestination(isPresented:) — route оставался «висеть»,
    /// и тап по найденному ничего не открывал. Сначала сбрасываем, потом идём.
    private func go(_ r: DiscoverRoute) {
        if route == nil { route = r; return }
        route = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { route = r }
    }

    private var trimmed: String { q.trimmingCharacters(in: .whitespaces) }
    private var showResults: Bool { !shops.isEmpty || !products.isEmpty }
    private var showSuggestState: Bool { trimmed.count < 2 }
    /// Категории для чипов: без пустых/без названия.
    private var facetCategories: [SearchFacetCategory] {
        (facets?.categories ?? []).filter { $0.id > 0 && !$0.name.isEmpty }
    }
    private var selectedCategoryName: String? {
        guard let id = categoryId else { return nil }
        return facetCategories.first(where: { $0.id == id })?.name
    }

    // Живые подсказки из истории + недавних (совпадение выделяется жирным).
    private var suggestions: [String] {
        guard trimmed.count >= 1 else { return [] }
        let ql = trimmed.lowercased()
        var pool = serverSuggest
        pool.append(contentsOf: history)
        pool.append(contentsOf: recent.map { $0.name })
        var seen = Set<String>(); var out: [String] = []
        for s in pool where serverSuggest.contains(s) || s.lowercased().contains(ql) {
            let key = s.lowercased()
            if seen.insert(key).inserted { out.append(s) }
            if out.count >= 8 { break }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                // А5454: строка «Найти товар в городе» (только при features.city_find).
                if trimmed.isEmpty { CityFindRowIfEnabled(onTap: { go(.cityFind) }) }
                if !facetCategories.isEmpty && trimmed.count >= 2 { facetChips }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !suggestions.isEmpty {
                            suggestionsBlock
                        } else if showSuggestState {
                            recentAndPopularBlock
                        }
                        if showResults { resultsBlock }
                        else if loading { loadingBlock }
                        else if searchFailed {
                            VStack(spacing: YMSpace.sm) {
                                Text("Не удалось выполнить поиск").font(YMFont.title3).foregroundStyle(YMColor.text)
                                Button("Повторить") { scheduleSearch() }.foregroundStyle(YMColor.accent)
                            }
                            .frame(maxWidth: .infinity).padding(.top, 60)
                        }
                        else if !showSuggestState && trimmed.count >= 2 {
                            emptyResults
                            // Пустая выдача — не тупик: частые запросы города и категории.
                            if categoryId == nil { emptyHelpBlock }
                        }
                    }
                    .padding(.top, YMSpace.sm)
                    .padding(.bottom, YMSpace.xxxl)
                }
            }
            .background(YMColor.bg.ignoresSafeArea())
            .navigationBarHidden(true)
            // ОДИН destination на экран (см. DiscoverRoute).
            .navigationDestination(isPresented: Binding(
                get: { route != nil }, set: { if !$0 { route = nil } }
            )) {
                switch route {
                case .shop(let s):     OrgView(shop: s, source: "search", searchQuery: q)
                case .orgSlug(let slug): OrgView(shopSlug: slug, source: "search", searchQuery: q)
                case .product(let id): ProductView(id: id, source: "search", searchQuery: q)
                case .cityFind:        CityFindView()
                case .categories:      CategoriesSection(embedded: true)
                default:               EmptyView()
                }
            }
        }
        // Тап по строке поиска на Главной — сразу курсор в поле.
        .onChange(of: focusReq.tick) { _ in focusIfRequested() }
        .onAppear { focusIfRequested() }
        // По входу/выходу: сердечки прежнего аккаунта не должны оставаться.
        .task(id: session.isLoggedIn) { await loadFavIds() }
        // «Популярное» города — запросы с сервера; нет данных/связи — блока нет.
        .task(id: session.cityId) { await loadPopular() }
        // Экран поиска живёт всю сессию: историю и «недавно смотрели» читаем
        // при каждом появлении, иначе они не обновлялись (и после смены
        // аккаунта показывали чужие).
        .onAppear {
            history = SearchHistoryStore.load(); recent = RecentStore.load()
            Task { await refreshRecent() }
        }
        // Тот же запрос без пробелов по краям — новый поиск не нужен (после
        // ошибки — ищем снова, как раньше).
        // Новый текст запроса — категория сбрасывается (фасеты прежнего запроса не годятся).
        .onChange(of: q) { _ in
            if trimmed != searchedKey { categoryId = nil; facets = nil }
            if trimmed != searchedKey || searchFailed { scheduleSearch() }
        }
        // Сменили город на Главной — результаты прежнего города под тем же
        // запросом оставались до следующей буквы. Ищем заново.
        .onChange(of: session.cityId) { _ in categoryId = nil; facets = nil; scheduleSearch() }
        .errorToast($favError)
        .onAppear {
            voice.onText = { text in q = text }
            // Круг У: надиктованный запрос — в историю поиска (как Android); частичные не пишем.
            voice.onFinal = { text in q = text; recordHistory() }
        }
        .onDisappear { voice.stop(silent: true) }
        // Отказ в доступе к микрофону / распознаванию — понятным сообщением.
        .onChange(of: voice.message) { text in
            if let text = text {
                voiceError = text
                voice.message = nil
            }
        }
        .errorToast($voiceError, bottom: 70)
        .sheet(isPresented: $showAuth) {
            NavigationStack {
                AuthView(onAuthed: { showAuth = false })
            }
            .environmentObject(Session.shared)
        }
    }

    // ── Поле ввода с золотой рамкой + «Отмена» ──
    private var searchBar: some View {
        HStack(spacing: YMSpace.md) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(focused ? YMColor.accent : YMColor.muted)
                TextField("Рестораны, товары, услуги…", text: $q)
                    .font(YMFont.body)
                    .foregroundStyle(YMColor.text)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($focused)
                    .onSubmit { recordHistory() }
                if !q.isEmpty {
                    Button { q = ""; clearResults() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(YMColor.muted)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle().inset(by: -4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Очистить")
                }
                Button {
                    focused = false
                    voice.toggle()
                } label: {
                    Image(systemName: voice.listening ? "mic.fill" : "mic")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(voice.listening ? YMColor.statusCancel : YMColor.muted)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle().inset(by: -4))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(voice.listening ? "Остановить голосовой поиск" : "Голосовой поиск")
                if BarcodeScanner.isAvailable {
                    Button {
                        voice.stop()
                        focused = false
                        showScanner = true
                    } label: {
                        Image(systemName: "barcode.viewfinder")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(YMColor.muted)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle().inset(by: -4))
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
            if focused || !q.isEmpty {
                Button("Отмена") {
                    q = ""; clearResults(); focused = false
                }
                .ymFont(15, weight: .bold)
                .foregroundStyle(YMColor.accent)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, YMSpace.xl)
        .padding(.top, YMSpace.sm)
        .padding(.bottom, YMSpace.md)
        .animation(YMMotion.adaptive(YMMotion.snappy, reduceMotion: reduceMotion), value: focused)
        // Сканер висит на строке поиска, а не на корне экрана: на корне уже есть шторка входа.
        .fullScreenCover(isPresented: $showScanner) {
            BarcodeScannerScreen(onCode: { code in
                // Серверный поиск ищет по названиям; код подставляется в обычный поиск как есть.
                q = code
                recordHistory()
            })
        }
    }

    // ── Подсказки (совпадение выделено) ──
    private var suggestionsBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionKicker("Подсказки")
            ForEach(suggestions, id: \.self) { s in
                Button {
                    // П-83: подсказка товара/заведения открывает карточку; без id/slug — текст в поиск, как раньше.
                    if let t = serverTargets[s.trimmingCharacters(in: .whitespaces).lowercased()] {
                        focused = false; recordHistory()
                        switch t {
                        case .product(let pid): go(.product(pid))
                        case .org(let slug):    go(.orgSlug(slug))
                        }
                    } else {
                        q = s; focused = false; recordHistory()
                    }
                } label: {
                    HStack(spacing: YMSpace.md) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14))
                            .foregroundStyle(YMColor.muted)
                            .accessibilityHidden(true)
                        highlighted(s)
                            .ymFont(14.5, weight: .regular)
                            .foregroundStyle(YMColor.text)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.left")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(YMColor.muted)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // ── Недавние + недавно смотрели ──
    private var recentAndPopularBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Вход в «Все категории» (плитки → листинг заведений категории), как на Android.
            allCategoriesRow
            // Новый человек: ни истории, ни «недавно смотрели» — под полем был
            // пустой экран, вкладка выглядела сломанной. Подсказываем, что искать.
            if history.isEmpty && recent.isEmpty {
                VStack(spacing: YMSpace.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(YMColor.muted)
                    Text("Что ищем?").font(YMFont.title3).foregroundStyle(YMColor.text)
                    Text("Введите название заведения, блюда, товара или услуги — покажем, что есть в вашем городе.")
                        .font(YMFont.callout).foregroundStyle(YMColor.muted)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, YMSpace.xxxl)
                .padding(.top, 60)
            }
            if !history.isEmpty {
                HStack {
                    sectionKicker("Недавние запросы")
                    Spacer()
                    Button("Очистить") { SearchHistoryStore.clear(); history = [] }
                        .font(.custom(YMFont.golosName(.semibold), fixedSize: 12))
                        .foregroundStyle(YMColor.accent)
                        .padding(.trailing, YMSpace.xl)
                }
                FlowChips(items: history) { term in q = term; recordHistory() }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.bottom, YMSpace.md)
            }
            if !serverPopular.isEmpty {
                sectionKicker("Популярное")
                FlowChips(items: serverPopular, icon: "magnifyingglass") { term in q = term; recordHistory() }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.bottom, YMSpace.md)
            }
            if !recent.isEmpty {
                sectionKicker("Недавно смотрели")
                ForEach(recent) { r in
                    Button { go(.product(r.id)) } label: {
                        HStack(spacing: YMSpace.md) {
                            PhotoPlaceholder(url: API.imageURL(r.photo), label: "ФОТО", radius: 12, tone: r.id, fit: true, emptyNote: PhotoPlaceholder.noProductPhoto)
                                .frame(width: 44, height: 44)
                            Text(r.name).font(YMFont.body).foregroundStyle(YMColor.text).lineLimit(1)
                            Spacer(minLength: 8)
                            // Круг Д: старую цену не выдаём за текущую — показываем только свежую.
                            if RecentStore.priceIsFresh(r) {
                                Text(Money.format(Money.parse(r.price)))
                                    .font(.custom(YMFont.golosName(.semibold), fixedSize: 13))
                                    .foregroundStyle(YMColor.muted)
                            }
                        }
                        .padding(.horizontal, YMSpace.xl)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // ── Результаты: Товары (горизонтально) + Организации (строки со ★) ──
    /// Без обёртки VStack: элементы — прямые дети внешнего LazyVStack (строки организаций создаются лениво).
    @ViewBuilder private var resultsBlock: some View {
        Group {
            if let corr = correctedQuery, !corr.isEmpty, !(products.isEmpty && shops.isEmpty) {
                Text("Показаны результаты по запросу «\(corr)»")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .padding(.horizontal, YMSpace.xl).padding(.top, YMSpace.sm)
            }
            if !products.isEmpty {
                sectionKicker("Результаты · Товары")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: YMSpace.md) {
                        ForEach(Array(products.enumerated()), id: \.element.id) { idx, p in
                            productResultCard(p, tone: idx)
                        }
                    }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.vertical, YMSpace.sm)
                }
            }
            if !shops.isEmpty {
                sectionKicker("Организации")
                ForEach(Array(shops.enumerated()), id: \.element.id) { idx, s in
                    orgResultRow(s, tone: idx)
                }
            }
        }
    }

    private func productResultCard(_ p: Product, tone: Int) -> some View {
        Button { rememberQuery(); go(.product(p.id)) } label: {
            VStack(alignment: .leading, spacing: 7) {
                PhotoPlaceholder(url: API.imageURL(p.photo), label: "ФОТО", radius: 16, tone: tone, fit: true, maxPixel: 600, emptyNote: PhotoPlaceholder.noProductPhoto)
                    .frame(width: 150, height: 96)
                    .overlay(alignment: .bottomLeading) {
                        if (p.isPromoted ?? 0) == 1 {
                            Text("Реклама")
                                .font(.custom(YMFont.golosName(.bold), fixedSize: 10))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Color.black.opacity(0.55), in: Capsule())
                                .padding(6)
                        }
                    }
                Text(p.name ?? "—")
                    .ymFont(13.5, weight: .bold)
                    .foregroundStyle(YMColor.text).lineLimit(1)
                // П-22.3: из какого заведения товар (поле необязательное).
                if let sn = p.shopName?.trimmingCharacters(in: .whitespaces), !sn.isEmpty {
                    Text(sn)
                        .ymFont(11.5, weight: .regular)
                        .foregroundStyle(YMColor.muted).lineLimit(1)
                }
                Text(UnitPrice.of(p)?.main ?? Money.format(Money.parse(p.price)))
                    .ymFont(12, weight: .regular)
                    .foregroundStyle(YMColor.muted)
                if let sub = UnitPrice.of(p)?.sub {
                    Text(sub).ymFont(11, weight: .regular).foregroundStyle(YMColor.muted).lineLimit(1)
                }
                if let w = p.wholesaleLabel {
                    Text(w).ymFont(11, weight: .regular).foregroundStyle(YMColor.muted).lineLimit(1)
                }
            }
            .frame(width: 150, alignment: .leading)
        }
        .buttonStyle(CardPressStyle())
        // ♥ — СНАРУЖИ кнопки карточки (как в FavProductCard): не кнопка в кнопке. Вид тот же.
        .overlay(alignment: .topTrailing) {
            HeartButton(isFav: favProduct(p.id), size: 26, favColor: YMColor.statusCancel).padding(6)
        }
    }

    private func orgResultRow(_ s: Shop, tone: Int) -> some View {
        Button { rememberQuery(); AdsClick.tapped(s, placement: "search"); go(.shop(s)) } label: {
            HStack(spacing: YMSpace.md) {
                PhotoPlaceholder(url: API.thumbURL(s.logoThumb, s.logo ?? s.cover), label: "ЛОГО", radius: 12, tone: tone)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(s.name ?? "—").ymFont(14, weight: .bold).foregroundStyle(YMColor.text).lineLimit(1)
                    if let cat = s.category, !cat.isEmpty {
                        Text(cat).ymFont(12, weight: .regular).foregroundStyle(YMColor.muted).lineLimit(1)
                    }
                    // Волна 2: спонсорское заведение — «Реклама · <юр. имя>».
                    if let ad = s.sponsoredLabel {
                        SponsoredBadge(text: ad)
                    }
                }
                Spacer(minLength: 8)
                if let r = s.rating, r > 0 {
                    HStack(spacing: 4) {
                        Text("★").foregroundStyle(YMColor.accent)
                        Text(RatingFmt.one(r)).foregroundStyle(YMColor.text)
                    }
                    .font(.system(size: 13, weight: .bold))
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var loadingBlock: some View {
        VStack(spacing: YMSpace.md) {
            ForEach(0..<4, id: \.self) { _ in
                SkeletonBox().frame(height: 56)
            }
        }
        .padding(.horizontal, YMSpace.xl)
        .padding(.top, YMSpace.md)
    }

    private var emptyResults: some View {
        VStack(spacing: YMSpace.sm) {
            if categoryId != nil {
                Text("Ничего не нашли в категории «\(selectedCategoryName ?? "")»")
                    .font(YMFont.title3).foregroundStyle(YMColor.text)
                    .multilineTextAlignment(.center)
                Button("Искать во всех категориях") { selectCategory(nil) }
                    .font(.custom(YMFont.golosName(.bold), fixedSize: 15))
                    .foregroundStyle(YMColor.accent)
                    .padding(.top, YMSpace.xs)
            } else {
                Text("Ничего не найдено").font(YMFont.title3).foregroundStyle(YMColor.text)
                Text("Попробуйте изменить запрос.").font(YMFont.callout).foregroundStyle(YMColor.muted)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xl)
        .padding(.top, 60)
    }

    /// Под «Ничего не найдено»: частые запросы города, «Найти товар в городе» и категории.
    private var emptyHelpBlock: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !serverPopular.isEmpty {
                sectionKicker("Часто ищут")
                FlowChips(items: serverPopular, icon: "magnifyingglass") { term in q = term; recordHistory() }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.bottom, YMSpace.md)
            }
            CityFindRowIfEnabled(onTap: { focused = false; go(.cityFind) })
            allCategoriesRow
        }
        .padding(.top, YMSpace.xl)
    }

    /// Строка «Все категории» → сетка категорий заведений.
    private var allCategoriesRow: some View {
        Button {
            Haptics.selection()
            focused = false
            go(.categories)
        } label: {
            HStack(spacing: YMSpace.md) {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(YMColor.accent)
                    .accessibilityHidden(true)
                Text("Все категории")
                    .font(YMFont.body)
                    .foregroundStyle(YMColor.text)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(YMColor.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, YMSpace.xl)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isButton)
    }

    /// Фокус по запросу с Главной. Открытый поверх экран (товар, заведение)
    /// закрываем — человек хотел искать. Задержка: поле должно успеть появиться
    /// после смены вкладки, иначе @FocusState не срабатывает.
    private func focusIfRequested() {
        guard focusReq.consume() else { return }
        route = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
    }

    // ── Фасеты: чипы категорий «Пицца · 12» ──
    private var facetChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: YMSpace.sm) {
                facetChip("Все", selected: categoryId == nil, a11y: "Все категории") { selectCategory(nil) }
                ForEach(facetCategories) { cat in
                    facetChip("\(cat.name) · \(cat.count)", selected: categoryId == cat.id,
                              a11y: "\(cat.name), \(Self.goodsText(cat.count))") {
                        // Повторный тап по выбранной снимает выбор.
                        selectCategory(categoryId == cat.id ? nil : cat.id)
                    }
                }
            }
            .padding(.horizontal, YMSpace.xl)
        }
        .padding(.bottom, YMSpace.sm)
    }

    private func facetChip(_ title: String, selected: Bool, a11y: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.custom(YMFont.golosName(.semibold), fixedSize: 13)).lineLimit(1)
                .foregroundStyle(selected ? YMColor.onAccent : YMColor.text)
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(selected ? YMColor.accent : YMColor.surface,
                            in: RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous)
                    .strokeBorder(selected ? Color.clear : YMColor.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(a11y)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// «1 товар», «2 товара», «12 товаров».
    private static func goodsText(_ n: Int) -> String {
        let m100 = n % 100, m10 = n % 10
        let w: String
        if m100 >= 11 && m100 <= 14 { w = "товаров" }
        else if m10 == 1 { w = "товар" }
        else if m10 >= 2 && m10 <= 4 { w = "товара" }
        else { w = "товаров" }
        return "\(n) \(w)"
    }

    /// Выбор категории — сразу перезапрос с category_id (без дебаунса: это тап, а не набор).
    private func selectCategory(_ id: Int?) {
        guard categoryId != id else { return }
        categoryId = id
        let query = trimmed
        guard query.count >= 2 else { return }
        searchTask?.cancel()
        searchTask = Task { await runSearch(query) }
    }

    // ── helpers ──
    private func sectionKicker(_ t: String) -> some View {
        Text(t.uppercased())
            .font(.custom(YMFont.golosName(.heavy), fixedSize: 12)).tracking(0.6)
            .foregroundStyle(YMColor.muted)
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.md).padding(.bottom, YMSpace.sm)
    }

    /// Текст с выделенным вхождением запроса (bold).
    private func highlighted(_ s: String) -> Text {
        // Ищем прямо в s без учёта регистра — диапазон тогда принадлежит самой s.
        // Раньше искали в s.lowercased() и переносили индексы на s: у «İ»
        // строчная форма длиннее, и на названии вроде «İstanbul Kebap» с
        // запросом «bul» индекс уходил за конец строки — вылет при поиске.
        guard !trimmed.isEmpty, let r = s.range(of: trimmed, options: .caseInsensitive) else { return Text(s) }
        let pre = String(s[s.startIndex..<r.lowerBound])
        let mid = String(s[r])
        let post = String(s[r.upperBound..<s.endIndex])
        let hl = min(hlScaled, 14.5 * (dynamicTypeSize.isAccessibilitySize ? 2.0 : 1.35))
        return Text(pre) + Text(mid).font(.custom(YMFont.golosName(.bold), fixedSize: hl)) + Text(post)
    }

    private func favProduct(_ id: Int) -> Binding<Bool> {
        Binding(get: { favProducts.contains(id) }, set: { on in
            // Гостю — вход: раньше сердечко загоралось, запрос получал 401 и
            // молча гасло обратно, без объяснения.
            guard session.isLoggedIn else { showAuth = true; return }
            guard !favBusyProducts.contains(id) else { return }
            favBusyProducts.insert(id)
            if on { favProducts.insert(id) } else { favProducts.remove(id) }
            Task {
                await toggleProductFav(id, on: on)
                await MainActor.run { _ = favBusyProducts.remove(id) }
            }
        })
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        suggestTask?.cancel()
        let query = trimmed
        guard query.count >= 2 else { searchedKey = ""; serverSuggest = []; serverTargets = [:]; clearResults(); return }
        searchedKey = query
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            await loadSuggest(query)
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            await runSearch(query)
        }
    }

    private func runSearch(_ query: String) async {
        searchSeq &+= 1
        let mySeq = searchSeq
        loading = true
        searchFailed = false
        var params: [String: String] = ["q": query, "facets": "1"]
        if let cid = session.cityId { params["city_id"] = String(cid) }   // глобально по городу
        let cat: Int? = categoryId
        if let c = cat { params["category_id"] = String(c) }
        do {
            let r: SearchSmartResult = try await API.shared.get("api/v1/search/smart", query: params)
            // Ответ пришёл, а запрос уже сменили (набрали букву, стёрли поле):
            // отмена не успела оборвать запрос, и результаты прежнего запроса
            // ложились под новый текст. Новый поиск сам выставит свои.
            if Task.isCancelled || query != trimmed || cat != categoryId { return }
            shops = r.shops ?? []; products = r.products ?? []
            correctedQuery = r.corrected
            // Фасеты берём только из ответа БЕЗ категории: с категорией сервер вернул бы
            // чипы одной выбранной категории, и переключиться было бы некуда.
            // Нет поля (старый сервер) — ряда нет.
            if cat == nil { facets = r.facets }
        } catch {
            // Отмена (набрали следующую букву) — не «ничего не найдено».
            // Но и вечную крутилку не оставляем: ушли с экрана посреди поиска —
            // при возврате индикатор висел до следующей буквы.
            if Task.isCancelled || error is CancellationError { if mySeq == searchSeq { loading = false }; return }
            // Сбой запроса, который уже сменили, не рисуем поверх нового (он сам покажет итог).
            if query != trimmed || cat != categoryId { return }
            shops = []; products = []; correctedQuery = nil; searchFailed = true
        }
        loading = false
    }

    /// Подсказки к набранному тексту. Ошибка/нет связи — подсказок сервера просто нет.
    private func loadSuggest(_ query: String) async {
        var params: [String: String] = ["q": query]
        if let cid = session.cityId { params["city_id"] = String(cid) }
        guard let r: SearchSuggestReply = try? await API.shared.get("api/v1/search/suggest", query: params) else { return }
        if Task.isCancelled || query != trimmed { return }
        serverSuggest = r.suggestions
        serverTargets = r.targets
    }

    /// Круг Д (catalog №5): «Недавно смотрели» — свежие цены; удалённый товар (404) уходит из списка.
    private func refreshRecent() async {
        await RecentStore.refreshStale()
        await MainActor.run { recent = RecentStore.load() }
    }

    /// «Популярное» при пустом поле: q не передаём — сервер отдаёт только списки запросов.
    private func loadPopular() async {
        // Круг Ц: то же для города — не чаще раза в 60 с (если список уже есть).
        let gateOk = await FavReloadGate.shouldLoadPopular(city: session.cityId)
        if !serverPopular.isEmpty, !gateOk { return }
        var params: [String: String] = [:]
        if let cid = session.cityId { params["city_id"] = String(cid) }
        guard let r: SearchSuggestReply = try? await API.shared.get("api/v1/search/suggest", query: params) else { return }
        if Task.isCancelled { return }
        serverPopular = r.popular
        await FavReloadGate.markLoaded(screen: "popular")
    }

    private func recordHistory() {
        let query = trimmed
        guard query.count >= 2 else { return }
        SearchHistoryStore.add(query)
        history = SearchHistoryStore.load()
        scheduleSearch()
    }

    /// Открыли найденное — запрос в историю (как Android), без повторного поиска.
    private func rememberQuery() {
        let query = trimmed
        guard query.count >= 2 else { return }
        SearchHistoryStore.add(query)
        history = SearchHistoryStore.load()
    }

    private func clearResults() {
        shops = []; products = []; loading = false; searchFailed = false
        facets = nil; categoryId = nil
    }

    private func loadFavIds() async {
        // Гость: сердечки прошлого аккаунта не показываем.
        guard session.isLoggedIn else { favProducts = []; favShops = []; return }
        // Круг Ц: не чаще раза в 60 с, если избранное не менялось.
        guard await FavReloadGate.shouldLoadFavs(screen: "discover") else { return }
        let favVer = await MainActor.run { OrgFavIds.shared.version }   // перф №7: до запроса
        // Два независимых запроса — параллельно.
        async let idsReq: [Int]? = try? await API.shared.list("api/v1/product-favorites/ids")
        async let favsReq: [Shop]? = try? await API.shared.list("api/v1/favorites")
        let (idsRes, favsRes) = await (idsReq, favsReq)
        if idsRes != nil || favsRes != nil { await FavReloadGate.markLoaded(screen: "discover") }
        if let ids = idsRes {
            favProducts = Set(ids)
        }
        if let favs = favsRes {
            favShops = Set(favs.map { $0.id })
            let serverIds = favs.map { $0.id }
            await MainActor.run { OrgFavIds.shared.replace(with: serverIds, ifVersion: favVer) }   // перф №7
        }
    }

    private func toggleProductFav(_ id: Int, on: Bool) async {
        do {
            if on { try await API.shared.postVoid("api/v1/product-favorites/\(id)") }
            else  { try await API.shared.deleteVoid("api/v1/product-favorites/\(id)") }
            await FavReloadGate.productChanged()   // Круг Ц
        } catch {
            // откат при ошибке + причина словами
            await MainActor.run {
                if on { favProducts.remove(id) } else { favProducts.insert(id) }
                favError = error.userMessage
            }
        }
    }
}

/// Пилюли-чипы истории (перенос строк).
private struct FlowChips: View {
    let items: [String]
    var icon: String = "clock.arrow.circlepath"
    var onTap: (String) -> Void
    var body: some View {
        // ScrollView горизонтально — простой и предсказуемый layout под Dynamic Type.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: YMSpace.sm) {
                ForEach(items, id: \.self) { term in
                    Button { onTap(term) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: icon).font(.system(size: 11))
                            Text(term).font(.custom(YMFont.golosName(.semibold), fixedSize: 13)).lineLimit(1)
                        }
                        .foregroundStyle(YMColor.text)
                        .padding(.horizontal, 13).padding(.vertical, 8)
                        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous)
                            .strokeBorder(YMColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - КАТЕГОРИИ
// ─────────────────────────────────────────────────────────────────────────────

private enum CatTab: String, CaseIterable, Hashable {
    case shops, services, food
    var title: String { self == .shops ? "Магазины" : self == .services ? "Услуги" : "Еда" }
    /// type-параметр сервера org-categories/with-counts.
    var apiType: String { self == .shops ? "store" : self == .services ? "service" : "restaurant" }
}

private struct CategoriesSection: View {
    /// true — экран открыт переходом внутри чужого стека (из Поиска): свой
    /// NavigationStack не создаём (вложенный стек ломает переходы), шапка с «Назад».
    var embedded = false
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var tab: CatTab = .shops
    @State private var cats: [OrgCategory] = []
    @State private var loading = true
    // Листинг организаций выбранной категории (orgType + заголовок).
    @State private var route: DiscoverRoute?

    /// Переход с корня таба. Тап по вкладке снимает стек, но SwiftUI не всегда
    /// сбрасывает navigationDestination(isPresented:) — route оставался «висеть»,
    /// и тап по найденному ничего не открывал. Сначала сбрасываем, потом идём.
    private func go(_ r: DiscoverRoute) {
        if route == nil { route = r; return }
        route = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { route = r }
    }

    var body: some View {
        if embedded {
            screen
        } else {
            NavigationStack { screen }
        }
    }

    private var screen: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        if embedded {
                            Button { Haptics.light(); dismiss() } label: {
                                Image(systemName: "chevron.left")
                                    .ymIcon(17, weight: .semibold)
                                    .foregroundStyle(YMColor.text)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Назад")
                        }
                        Text("Категории")
                            .font(.custom(YMFont.golosName(.heavy), fixedSize: 28)).tracking(-0.6)
                            .foregroundStyle(YMColor.text)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .padding(.horizontal, embedded ? YMSpace.sm : YMSpace.xl)
                    .padding(.top, YMSpace.sm).padding(.bottom, YMSpace.md)

                    YMSegmented(options: CatTab.allCases, selection: $tab) { $0.title }
                        .padding(.horizontal, YMSpace.xl)
                        .padding(.bottom, YMSpace.lg)

                    if loading {
                        grid(count: 6) { SkeletonBox(radius: 18).frame(height: 104) }
                    } else if cats.isEmpty {
                        // П-28.15б: у ресторанов рубрик нет — сервер всегда отдаёт [],
                        // и «пока пусто» под «Едой» вводило в заблуждение. Вместо
                        // пустоты — переход ко всем ресторанам города.
                        if tab == .food { allRestaurantsCard } else { emptyState }
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: YMSpace.md),
                                            GridItem(.flexible(), spacing: YMSpace.md)],
                                  spacing: YMSpace.md) {
                            ForEach(Array(cats.enumerated()), id: \.element.id) { idx, cat in
                                CategoryTile(category: cat, tone: idx, tab: tab) {
                                    Haptics.selection()
                                    // id категории — в листинг: раньше открывался весь
                                    // раздел под названием категории (как Android — с фильтром).
                                    go(.listing(orgType: tab.apiType,
                                                title: cat.name ?? tab.title,
                                                categoryId: cat.id))
                                }
                            }
                        }
                        .padding(.horizontal, YMSpace.xl)
                    }
                }
                .padding(.bottom, YMSpace.xxxl)
            }
            .background(YMColor.bg.ignoresSafeArea())
            .navigationBarHidden(true)
            .navigationDestination(isPresented: Binding(
                get: { route != nil }, set: { if !$0 { route = nil } }
            )) {
                switch route {
                case .listing(let type, let title, let categoryId):
                    ListingView(orgType: type, title: title, cityId: session.cityId, categoryId: categoryId)
                default:
                    EmptyView()
                }
            }
            // Возврат из листинга не перезагружает плитки (скелетон и мигание);
            // пусто (сбой, «Еда») — перечитываем.
            .task {
                guard cats.isEmpty else { return }
                await load()
            }
            .onChange(of: tab) { _ in Task { await load() } }
            // Сменили город — плитки и счётчики другого города.
            .onChange(of: session.cityId) { _ in Task { await load() } }
    }

    /// «Еда»: рубрик у ресторанов нет — одна карточка «Все рестораны».
    private var allRestaurantsCard: some View {
        Button {
            Haptics.selection()
            go(.listing(orgType: "restaurant", title: "Рестораны", categoryId: nil))
        } label: {
            HStack(spacing: YMSpace.md) {
                Text("🍽️").font(.system(size: 26)).accessibilityHidden(true)
                Text("Все рестораны")
                    .font(YMFont.headline)
                    .foregroundStyle(YMColor.text)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(YMColor.muted)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(YMColor.hairline, lineWidth: 1))
        }
        .buttonStyle(CardPressStyle())
        .accessibilityLabel("Все рестораны")
        .padding(.horizontal, YMSpace.xl)
    }

    @ViewBuilder private func grid<Content: View>(count: Int, @ViewBuilder _ cell: @escaping () -> Content) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: YMSpace.md),
                            GridItem(.flexible(), spacing: YMSpace.md)], spacing: YMSpace.md) {
            ForEach(0..<count, id: \.self) { _ in cell() }
        }
        .padding(.horizontal, YMSpace.xl)
    }

    private var emptyState: some View {
        VStack(spacing: YMSpace.sm) {
            Text("Категорий пока нет").font(YMFont.title3).foregroundStyle(YMColor.text)
            Text("В этом разделе для вашего города пока пусто.")
                .font(YMFont.callout).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xxxl).padding(.top, 50)
    }

    private func load() async {
        loading = true
        let forTab = tab
        var q: [String: String] = ["type": forTab.apiType]
        if let cid = session.cityId { q["city_id"] = String(cid) }
        let list: [OrgCategory] = (try? await API.shared.list("api/v1/org-categories/with-counts", query: q)) ?? []
        // «Магазины» → сразу «Услуги»: опоздавший ответ по магазинам ложился под
        // вкладку «Услуги», и плитка открывала листинг не того раздела.
        guard forTab == tab else { return }
        cats = list
        loading = false
    }
}

/// Плитка категории 104pt: эмодзи/иконка, название, счётчик.
private struct CategoryTile: View {
    let category: OrgCategory
    var tone: Int = 0
    /// Раздел плитки: слово счётчика своё — у «Еды» и «Услуг» было «12 магазинов».
    fileprivate var tab: CatTab = .shops
    var onTap: () -> Void = {}

    // Счётчик «128 магазинов» с корректным склонением.
    private var countLine: String? {
        guard let n = category.count, n > 0 else { return nil }
        return "\(n) \(plural(n))"
    }
    private func plural(_ n: Int) -> String {
        let m10 = n % 10, m100 = n % 100
        let forms: (String, String, String)
        switch tab {
        case .shops:    forms = ("магазин", "магазина", "магазинов")
        case .services: forms = ("организация", "организации", "организаций")
        case .food:     forms = ("заведение", "заведения", "заведений")
        }
        if m10 == 1 && m100 != 11 { return forms.0 }
        if (2...4).contains(m10) && !(12...14).contains(m100) { return forms.1 }
        return forms.2
    }

    var body: some View {
        Button(action: { Haptics.light(); onTap() }) {
            VStack(alignment: .leading, spacing: 0) {
                Text(category.icon?.isEmpty == false ? category.icon! : "🏷️")
                    .font(.system(size: 26))
                Spacer(minLength: 6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(category.name ?? "—")
                        .font(.custom(YMFont.golosName(.heavy), fixedSize: 15))
                        .foregroundStyle(YMColor.text).lineLimit(1)
                    if let c = countLine {
                        Text(c).font(.custom(YMFont.golosName(.regular), fixedSize: 11.5)).foregroundStyle(YMColor.muted).lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 104)
            .padding(14)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(YMColor.hairline, lineWidth: 1))
        }
        .buttonStyle(CardPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel([category.name, countLine].compactMap { $0 }.joined(separator: ", "))
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - ИЗБРАННОЕ
// ─────────────────────────────────────────────────────────────────────────────

private enum FavTab: String, CaseIterable, Hashable {
    case orgs, products
    var title: String { self == .orgs ? "Организации" : "Товары" }
}

private struct FavoritesSection: View {
    @State private var tab: FavTab = .orgs
    @State private var shops: [Shop] = []
    @State private var products: [Product] = []
    @State private var loading = true
    /// Текст ошибки. Раньше обе загрузки шли через `try?`, и ЛЮБОЙ сбой —
    /// истёкшая сессия, нет сети, 500 — превращался в пустой список: человек с
    /// непустым избранным видел «здесь пока пусто» и шёл искать поломку.
    /// У каждой вкладки своя ошибка: сбой /product-favorites не прячет загруженные заведения (и наоборот).
    @State private var errShops: String?
    @State private var errProducts: String?
    @State private var reloadKey = 0
    @State private var favShops: Set<Int> = []
    @State private var favProducts: Set<Int> = []
    /// Запрос ♥ ещё идёт — повторный тап по этой карточке игнорируем (как на Главной).
    @State private var favBusyShops: Set<Int> = []
    @State private var favBusyProducts: Set<Int> = []
    /// ♥ не сохранилось — причина коротким сообщением (раньше откат был молча).
    @State private var favError: String?
    @State private var route: DiscoverRoute?
    /// Гость нажал «Войти» на экране избранного.
    @State private var showAuth = false

    /// Переход как на Главной и в Поиске (go): стек профиля сняли без вызова
    /// сеттера — route «висел», и тап по карточке избранного ничего не открывал.
    private func go(_ r: DiscoverRoute) {
        if route == nil { route = r; return }
        route = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { route = r }
    }

    /// СВОЕГО NavigationStack здесь НЕТ, и это принципиально.
    ///
    /// «Избранное» перестало быть нижней вкладкой и открывается из профиля —
    /// то есть ВНУТРИ NavigationStack профиля (ProfileView.profileDestination).
    /// Стек внутри стека SwiftUI не прощает: экран открывался и тут же
    /// схлопывался обратно, а после нескольких попыток навигация ломалась
    /// совсем — белый экран с жёлтым треугольником вместо содержимого.
    ///
    /// Поэтому секция — обычное содержимое, как AddressesView и остальные
    /// разделы профиля: заголовок в навбаре, переходы уходят в стек родителя.
    /// Соседние секции (Поиск) остаются вкладками и свой стек сохраняют.
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Количество прямо на сегменте: пустые «Организации» больше
                // нельзя принять за пустое избранное целиком, когда товары есть.
                YMSegmented(options: FavTab.allCases, selection: $tab) { t in
                    let n = (t == .orgs) ? shops.count : products.count
                    return n > 0 ? "\(t.title)  \(n)" : t.title
                }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.bottom, YMSpace.lg)

                if !Session.shared.isLoggedIn {
                    // Гость видел ровно то же «здесь пока пусто», что и человек
                    // с пустым избранным. Избранное лежит на сервере и привязано
                    // к аккаунту — причину надо назвать прямо.
                    notice(icon: "♥", title: "Войдите в аккаунт",
                           text: "Избранное хранится в вашем аккаунте, а не на телефоне.")
                    // Гость из профиля попадал сюда в тупик: «Войдите» без кнопки.
                    // Вход — шторкой, после него остаёмся здесь и грузим избранное.
                    Button("Войти") { Haptics.light(); showAuth = true }
                        .buttonStyle(YMPrimaryButtonStyle())
                        .frame(maxWidth: 240)
                        .frame(maxWidth: .infinity)
                        .padding(.top, YMSpace.lg)
                } else if loading {
                    VStack(spacing: YMSpace.lg) {
                        ForEach(0..<3, id: \.self) { _ in SkeletonBox(radius: 20).frame(height: 178) }
                    }
                    .padding(.horizontal, YMSpace.xl)
                } else if let e = (tab == .orgs ? errShops : errProducts) {
                    VStack(spacing: YMSpace.sm) {
                        Text(e).font(YMFont.callout).foregroundStyle(YMColor.muted)
                            .multilineTextAlignment(.center)
                        Button("Повторить") { reloadKey += 1 }
                            .font(YMFont.styled(.callout, .bold))
                            .foregroundStyle(YMColor.accent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, YMSpace.xxxl).padding(.top, 40)
                } else if tab == .orgs {
                    if shops.isEmpty { empty("Нет избранных организаций") }
                    else {
                        LazyVStack(spacing: YMSpace.lg) {
                            ForEach(Array(shops.enumerated()), id: \.element.id) { idx, s in
                                FavOrgCard(shop: s, tone: idx, isFav: favShop(s.id)) { go(.shop(s)) }
                            }
                        }
                        .padding(.horizontal, YMSpace.xl)
                    }
                } else {
                    if products.isEmpty { empty("Нет избранных товаров") }
                    else {
                        LazyVStack(spacing: YMSpace.lg) {
                            ForEach(Array(products.enumerated()), id: \.element.id) { idx, p in
                                FavProductCard(product: p, tone: idx, isFav: favProduct(p.id)) { go(.product(p.id)) }
                            }
                        }
                        .padding(.horizontal, YMSpace.xl)
                    }
                }
            }
            .padding(.bottom, YMSpace.xxxl)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Избранное")
        .navigationBarTitleDisplayMode(.inline)
        // ОДИН destination на экран (см. DiscoverRoute). Привязывается к
        // стеку профиля — своего у секции больше нет.
        .navigationDestination(isPresented: Binding(
            get: { route != nil }, set: { if !$0 { route = nil } }
        )) {
            switch route {
            case .shop(let s):     OrgView(shop: s)
            case .product(let id): ProductView(id: id)
            default:               EmptyView()
            }
        }
        .task(id: reloadKey) { await load() }
        .errorToast($favError)
        // Вход гостя: после него перечитываем избранное (reloadKey).
        .sheet(isPresented: $showAuth) {
            NavigationStack {
                AuthView(onAuthed: { showAuth = false; reloadKey += 1 })
            }
            .environmentObject(Session.shared)
        }
        // Гашение отложенного перехода при смене вкладки. YMSegmented пишет
        // selection внутри withAnimation, поэтому сбрасываем маршрут здесь,
        // а не в теле — иначе переключение сегмента и перестройка перехода
        // попадают в одну транзакцию и тап по сегменту теряется.
        .onChange(of: tab) { _ in route = nil }
    }

    private func empty(_ title: String) -> some View {
        VStack(spacing: YMSpace.sm) {
            Text("💔").font(.system(size: 44))
            Text(title).font(YMFont.title3).foregroundStyle(YMColor.text)
            Text("Добавляйте организации и товары тапом по ♥.")
                .font(YMFont.callout).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xxxl).padding(.top, 40)
    }

    private func favShop(_ id: Int) -> Binding<Bool> {
        Binding(get: { favShops.contains(id) }, set: { on in
            guard !favBusyShops.contains(id) else { return }
            favBusyShops.insert(id)
            if on { favShops.insert(id) } else { favShops.remove(id) }
            Task {
                await toggleShopFav(id, on: on)
                await MainActor.run { _ = favBusyShops.remove(id) }
            }
        })
    }
    private func favProduct(_ id: Int) -> Binding<Bool> {
        Binding(get: { favProducts.contains(id) }, set: { on in
            guard !favBusyProducts.contains(id) else { return }
            favBusyProducts.insert(id)
            if on { favProducts.insert(id) } else { favProducts.remove(id) }
            Task {
                await toggleProductFav(id, on: on)
                await MainActor.run { _ = favBusyProducts.remove(id) }
            }
        })
    }

    private func load() async {
        // Скелетоны — только когда показывать нечего. `.task` перезапускается
        // при каждом возврате на вкладку, и loading = true прятал весь список
        // целиком — со стороны это выглядело так, будто переключение
        // «Организации ⇄ Товары» не сработало.
        guard Session.shared.isLoggedIn else { loading = false; return }
        if shops.isEmpty && products.isEmpty { loading = true }
        // try? здесь больше нет: сбой должен быть виден, а не выглядеть как
        // пустое избранное. Оба запроса — параллельно, ошибка — у своей вкладки.
        // Отмена (ушли на карточку, «Повторить» во время загрузки) — не ошибка:
        // раньше список стирался и показывалось английское
        // «The operation couldn't be completed (Swift.CancellationError…)».
        let favVer = await MainActor.run { OrgFavIds.shared.version }   // перф №7: до запроса
        async let sReq: Result<[Shop], Error> = Self.favResult { try await API.shared.list("api/v1/favorites") }
        async let pReq: Result<[Product], Error> = Self.favResult { try await API.shared.list("api/v1/product-favorites") }
        let (rs, rp) = await (sReq, pReq)
        if case .failure(let e) = rs, e is CancellationError { return }   // следующий запуск .task загрузит заново
        if case .failure(let e) = rp, e is CancellationError { return }
        switch rs {
        case .success(let v):
            shops = v; errShops = nil
            let serverIds = v.map { $0.id }
            await MainActor.run { OrgFavIds.shared.replace(with: serverIds, ifVersion: favVer) }   // перф №7
        case .failure(let e): shops = []; errShops = "Не удалось загрузить избранные заведения: \(e.localizedDescription)"
        }
        switch rp {
        case .success(let v): products = v; errProducts = nil
        case .failure(let e): products = []; errProducts = "Не удалось загрузить избранные товары: \(e.localizedDescription)"
        }
        favShops = Set(shops.map { $0.id })
        favProducts = Set(products.map { $0.id })
        loading = false
    }

    /// Запрос избранного → Result (ошибка не прерывает соседний запрос).
    private static func favResult<T>(_ f: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await f()) } catch { return .failure(error) }
    }

    /// Простое сообщение по центру: иконка, заголовок, пояснение.
    private func notice(icon: String, title: String, text: String) -> some View {
        VStack(spacing: YMSpace.sm) {
            Text(icon).font(.system(size: 44)).foregroundStyle(YMColor.accent)
            Text(title).font(YMFont.title3).foregroundStyle(YMColor.text)
            Text(text).font(YMFont.callout).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xxxl).padding(.top, 40)
    }
    private func toggleShopFav(_ id: Int, on: Bool) async {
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
    }
    private func toggleProductFav(_ id: Int, on: Bool) async {
        do {
            if on { try await API.shared.postVoid("api/v1/product-favorites/\(id)") }
            else  { try await API.shared.deleteVoid("api/v1/product-favorites/\(id)") }
            await FavReloadGate.productChanged()   // Круг Ц
        } catch {
            await MainActor.run {
                if on { favProducts.remove(id) } else { favProducts.insert(id) }
                favError = error.userMessage
            }
        }
    }
}

/// Карточка избранной организации: фото 120pt, ♥ (золото), бейдж статуса, ★.
private struct FavOrgCard: View {
    let shop: Shop
    var tone: Int = 0
    @Binding var isFav: Bool
    var onTap: () -> Void = {}

    /// Пауза приёма (сервер А719, поля paused / pause_until / pause_reason): заведение
    /// остаётся в избранном; вместо «Закрыто» — «На паузе» и срок строкой ниже.
    private var isPaused: Bool { ShopPause.isPaused(shop.paused) }
    private var isOpen: Bool { (shop.isOpen ?? true) && !isPaused }

    private var favSubtitle: String? {
        if let c = shop.category, !c.isEmpty { return c }
        // Паритет с Android: сначала тип словами, затем адрес.
        if let t = orgTypeLabel(shop.type) { return t }
        if let a = shop.address, !a.isEmpty { return a }
        return nil
    }
    private var favTime: String? {
        if let t = shop.deliveryTime, !t.isEmpty { return t }
        guard let m = shop.avgCookTime, m > 0 else { return nil }
        return "\(m)–\(m + 10) мин"
    }

    var body: some View {
        Button(action: { Haptics.light(); onTap() }) {
            VStack(alignment: .leading, spacing: 0) {
                PhotoPlaceholder(url: API.imageURL(shop.cover ?? shop.banner ?? shop.logo),
                                 label: "ОБЛОЖКА", radius: 0, tone: tone, maxPixel: 1000)
                    .frame(height: 120).frame(maxWidth: .infinity).clipped()
                    .opacity(isOpen ? 1 : 0.55)   // закрытую приглушаем
                    .overlay(alignment: .topLeading) {
                        StatusPill(text: isPaused ? "На паузе" : shop.statusLabel(open: isOpen),
                                   kind: isOpen ? .open : .cancel, solid: true).padding(11)
                    }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(shop.name ?? "—")
                            .ymFont(16, weight: .heavy)
                            .foregroundStyle(YMColor.text).lineLimit(1)
                        Spacer(minLength: 8)
                        if let r = shop.rating, r > 0 {
                            HStack(spacing: 4) {
                                Text("★").foregroundStyle(YMColor.accent)
                                Text(RatingFmt.one(r)).foregroundStyle(YMColor.text)
                            }
                            .font(.system(size: 13.5, weight: .bold))
                        }
                    }
                    // Паритет с Android: category и delivery_time /favorites не отдаёт —
                    // строка была пустой. Берём адрес и avg_cook_time «25–35 мин».
                    HStack(spacing: 6) {
                        if let cat = favSubtitle {
                            Text(cat).ymFont(13, weight: .regular).foregroundStyle(YMColor.muted).lineLimit(1)
                        }
                        if let t = favTime {
                            Circle().fill(YMColor.muted).frame(width: 3, height: 3)
                            Text(t).ymFont(13, weight: .regular).foregroundStyle(YMColor.muted)
                        }
                    }
                    if isPaused {
                        Text(ShopPause.title(statusText: nil, until: shop.pauseUntil, untilTs: shop.pauseUntilTs))
                            .ymFont(12.5, weight: .regular).foregroundStyle(YMColor.statusCancel).lineLimit(2)
                        if let r = ShopPause.reason(shop.pauseReason) {
                            Text(r).ymFont(12.5, weight: .regular).foregroundStyle(YMColor.muted).lineLimit(2)
                        }
                    }
                }
                .padding(.horizontal, 15).padding(.top, 12).padding(.bottom, 14)
                .opacity(isOpen ? 1 : 0.55)   // текст закрытой организации тоже тусклый
            }
            // Область нажатия — ровно карточка, ни точкой больше.
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(CardPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(shop.name ?? "Организация"), \(isPaused ? "на паузе" : (isOpen ? "открыто" : "закрыто"))")
        .ymCard(radius: 20)
        // ♥ — СНАРУЖИ кнопки карточки. Внутри label это была кнопка в кнопке:
        // тап по сердечку срабатывал и на внешней кнопке, открывая карточку.
        .overlay(alignment: .topTrailing) {
            HeartButton(isFav: $isFav, size: 34, favColor: YMColor.statusCancel).padding(11)
        }
    }
}

/// Карточка избранного товара: фото 120pt, ♥, цена золотом.
private struct FavProductCard: View {
    let product: Product
    var tone: Int = 0
    @Binding var isFav: Bool
    var onTap: () -> Void = {}

    /// Цена за 100 г / 100 мл (nil — цена как раньше).
    private var per100: UnitPriceDisplay? { UnitPrice.of(product) }

    /// Старая цена: при показе за 100 г — тоже за 100 г, иначе как раньше.
    private var per100OldText: String? {
        if let d = per100 { return d.old }
        if let old = product.oldPriceAny, old > (product.price ?? 0) { return Money.format(Money.parse(old)) }
        return nil
    }

    var body: some View {
        Button(action: { Haptics.light(); onTap() }) {
            VStack(alignment: .leading, spacing: 0) {
                PhotoPlaceholder(url: API.imageURL(product.photo), label: "ФОТО", radius: 0, tone: tone, fit: true, maxPixel: 600, emptyNote: PhotoPlaceholder.noProductPhoto)
                    .frame(height: 120).frame(maxWidth: .infinity).clipped()
                VStack(alignment: .leading, spacing: 4) {
                    Text(product.name ?? "—")
                        .ymFont(16, weight: .heavy)
                        .foregroundStyle(YMColor.text).lineLimit(1)
                    // П-22.3: заведение товара (поле необязательное).
                    if let sn = product.shopName?.trimmingCharacters(in: .whitespaces), !sn.isEmpty {
                        Text(sn)
                            .ymFont(12.5, weight: .regular)
                            .foregroundStyle(YMColor.muted).lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        Text(per100?.main ?? Money.format(Money.parse(product.price)))
                            .ymFont(14, weight: .heavy)
                            .foregroundStyle(YMColor.accent)
                        if let oldText = per100OldText {
                            Text(oldText)
                                .ymFont(12, weight: .regular)
                                .strikethrough()
                                .foregroundStyle(YMColor.muted)
                        }
                    }
                    if let sub = per100?.sub {
                        Text(sub).ymFont(11, weight: .regular).foregroundStyle(YMColor.muted).lineLimit(1)
                    }
                    if let w = product.wholesaleLabel {
                        Text(w).ymFont(11, weight: .regular).foregroundStyle(YMColor.muted).lineLimit(1)
                    }
                    // Круг И (П-97): избранное отдаёт stopped / out_of_stock — помечаем, что позиции сейчас нет.
                    if product.stopped == true || product.outOfStock == true {
                        Text("Нет в наличии").ymFont(12, weight: .semibold).foregroundStyle(YMColor.statusCancel).lineLimit(1)
                    }
                }
                .padding(.horizontal, 15).padding(.top, 12).padding(.bottom, 14)
            }
            // Область нажатия — ровно карточка, ни точкой больше.
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(CardPressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(a11yLabel)
        .ymCard(radius: 20)
        // ♥ — СНАРУЖИ кнопки карточки (см. FavOrgCard).
        .overlay(alignment: .topTrailing) {
            HeartButton(isFav: $isFav, size: 34, favColor: YMColor.statusCancel).padding(11)
        }
    }

    /// VoiceOver: название, заведение и цена (как у плитки товара в заведении).
    private var a11yLabel: String {
        var parts: [String] = [product.name ?? "Товар"]
        if let sn = product.shopName?.trimmingCharacters(in: .whitespaces), !sn.isEmpty { parts.append(sn) }
        if let d = per100 {
            parts.append(d.main)
            if let sub = d.sub { parts.append(sub) }
        } else {
            parts.append(Money.format(Money.parse(product.price)))
        }
        return parts.joined(separator: ", ")
    }
}
