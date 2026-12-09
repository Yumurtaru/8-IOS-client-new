import SwiftUI

// «Мой город» (А5453): лента (Все / Подписки / Популярное), «Мои посты» и экран поста с комментариями.
// Вход: Главная → карточка «Мой город»; Профиль → «Мой город», «Мои посты»; push city_feed.

struct CityFeedView: View {
    /// true — «Мои посты» (GET api/v1/feed/my): без вкладок и тем.
    var mineOnly = false

    @StateObject private var actions = CityActions()
    @ObservedObject private var session = Session.shared
    @ObservedObject private var features = FeaturesStore.shared

    @State private var items: [FeedPost] = []
    @State private var nextCursor: String?
    @State private var loading = true
    @State private var loadingMore = false
    @State private var error: String?
    @State private var disabled = false
    @State private var tab = "all"
    @State private var topic = ""
    @State private var gen = 0
    /// Круг Ф: один маршрут на экран (пост или «Заблокированные авторы») — один navigationDestination.
    private enum FeedRoute: Hashable { case post(Int), blocked }
    @State private var route: FeedRoute?
    @State private var deleteTarget: FeedPost?
    /// Ключ и время последней успешной загрузки: «Назад» с экрана поста не должен сбрасывать ленту.
    @State private var loadedKey = ""
    @State private var loadedAt: Date?
    /// Догрузка следующей страницы не удалась — внизу «Повторить».
    @State private var moreFailed = false
    /// scopeKey, для которого заполнен items (пусто — ещё не грузили).
    @State private var shownScope = ""
    /// Тихое обновление не удалось, а на экране записи с диска: «Сохранённые записи от HH:mm».
    @State private var staleNote: String?
    /// П-91: сколько новых записей появилось, пока лента открыта (GET /feed?since_id → new_count).
    @State private var newCount = 0
    @State private var newCapped = false

    private static let tabs: [FeedTopic] = [
        FeedTopic(code: "all", label: "Все"),
        FeedTopic(code: "following", label: "Подписки"),
        FeedTopic(code: "popular", label: "Популярное"),
    ]

    private var reloadKey: String {
        "\(tab)|\(topic)|\(session.isLoggedIn)|\(session.cityId ?? 0)|\(session.accountEpoch)"
    }

    /// Чья это лента: аккаунт (вход/выход) и город. При смене показанные записи сбрасываем.
    private var scopeKey: String { "\(session.accountEpoch)|\(session.cityId ?? 0)" }

    var body: some View {
        ScrollViewReader { proxy in
            feedScroll(proxy)
        }
    }

    private func feedScroll(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: YMSpace.md) {
                if !mineOnly { CityFeedTiles() }
                if disabled {
                    unavailable
                } else {
                    if !mineOnly { controls }
                    if let n = staleNote {
                        Text(n).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    }
                    listContent
                }
            }
            .id("feedTop")
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationBarHidden(false)
        .navigationTitle(mineOnly ? "Мои посты" : "Мой город")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if features.current.cityMap && !disabled && !mineOnly {
                    NavigationLink {
                        CityMapView()
                    } label: {
                        Image(systemName: "map")
                    }
                    .accessibilityLabel("На карте")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if !disabled && !mineOnly && session.isLoggedIn {
                    Menu {
                        Button { route = .blocked } label: { Label("Заблокированные авторы", systemImage: "nosign") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Ещё")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if !disabled {
                    Button { actions.openCompose(editing: nil) } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("Написать")
                }
            }
        }
        .overlay(alignment: .top) { newEntriesBanner(proxy) }
        .refreshable { await load(reset: true) }
        .task(id: reloadKey) { await loadIfNeeded() }
        .task(id: pollKey) { await pollNewEntries() }
        .task(id: session.accountEpoch) { await actions.loadFollowing() }
        .onAppear { bindActions() }
        // Круг Ц: колбэки захватывают копию экрана (цикл удержания) — при уходе обнуляем.
        .onDisappear { unbindActions() }
        .cityActions(actions)
        .navigationDestination(isPresented: Binding(
            get: { route != nil },
            set: { if !$0 { route = nil } }
        )) {
            routeDestination
        }
        .confirmationDialog("Удалить запись?",
                            isPresented: Binding(get: { deleteTarget != nil },
                                                 set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible, presenting: deleteTarget) { p in
            Button("Удалить", role: .destructive) { confirmDelete(p) }
            Button("Отмена", role: .cancel) {}
        }
    }

    @ViewBuilder private var routeDestination: some View {
        switch route {
        case .post(let id):
            CityPostScreen(postId: id, initial: items.first(where: { $0.id == id }),
                           onUpdate: { replace($0) },
                           onDeleted: { removePost($0) },
                           onBlocked: { removeAuthor($0) })
        case .blocked:
            CityBlockedView(onUnblocked: { Task { await load(reset: true) } })
        case nil:
            EmptyView()
        }
    }

    // MARK: Новые записи (П-91)

    private var pollKey: String {
        let t = loadedAt.map { String(Int($0.timeIntervalSince1970)) } ?? ""
        return "\(reloadKey)|\(t)"
    }

    @ViewBuilder private func newEntriesBanner(_ proxy: ScrollViewProxy) -> some View {
        if newCount > 0 && !disabled {
            Button { showNewEntries(proxy) } label: {
                Text(newEntriesTitle)
                    .font(YMFont.subhead)
                    .foregroundStyle(YMPalette.goldInk)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(YMUi.accentFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
            .accessibilityLabel(newEntriesTitle)
        }
    }

    private var newEntriesTitle: String {
        let n = newCapped ? "\(newCount)+" : "\(newCount)"
        return "Новые записи ↑ \(n)"
    }

    private func showNewEntries(_ proxy: ScrollViewProxy) {
        newCount = 0
        newCapped = false
        withAnimation { proxy.scrollTo("feedTop", anchor: .top) }
        Task { await load(reset: true) }
    }

    /// Раз в минуту, пока лента на экране: сколько записей новее самой свежей из показанных.
    /// Старый сервер поля new_count не присылает — плашки нет, лента как раньше.
    private func pollNewEntries() async {
        guard !mineOnly, tab != "popular" else { return }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if Task.isCancelled { return }
            guard !loading, !disabled, let sinceId = items.filter({ !$0.pinned }).map({ $0.id }).max() else { continue }
            let key = reloadKey
            let r = await CityAPI.feedNewCount(cityId: session.cityId, tab: tab, topic: topic, sinceId: sinceId)
            if Task.isCancelled || key != reloadKey { return }
            if let r = r {
                newCount = r.count
                newCapped = r.capped
            }
        }
    }

    // MARK: Вкладки и темы

    private var controls: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            HStack(spacing: 8) {
                ForEach(CityFeedView.tabs) { t in
                    chip(t.label, selected: tab == t.code) { selectTab(t.code) }
                }
            }
            if !actions.meta.topics.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        chip("Все темы", selected: topic.isEmpty) { setTopic("") }
                        ForEach(actions.meta.topics) { t in
                            chip(t.label, selected: topic == t.code) { setTopic(t.code) }
                        }
                    }
                }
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
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func selectTab(_ code: String) {
        if code == "following" && !session.isLoggedIn {
            actions.sheet = .login
            return
        }
        if tab == code { return }
        resetList()
        tab = code
    }

    private func setTopic(_ code: String) {
        if topic == code { return }
        resetList()
        topic = code
    }

    /// Смена вкладки/темы: старые посты другой вкладки не показываем (без сети они остались бы на экране).
    private func resetList() {
        gen += 1
        items = []
        nextCursor = nil
        error = nil
        moreFailed = false
        loadingMore = false   // старая догрузка отброшена по gen и сама флаг не снимет
        loading = true
        staleNote = nil
    }

    // MARK: Список

    @ViewBuilder private var listContent: some View {
        if loading && items.isEmpty {
            ForEach([-1, -2, -3], id: \.self) { _ in  // отрицательные id: в Lazy-стеке не совпадут с id постов (иначе вместо постов №1–3 оставались заглушки)
                SkeletonBox(radius: YMRadius.card).frame(height: 150)
            }
        } else if let e = error, items.isEmpty {
            ErrorRetryView(message: e) { Task { await load(reset: true) } }
                .frame(maxWidth: .infinity)
                .padding(.top, YMSpace.xxl)
        } else if items.isEmpty {
            emptyState
        } else {
            ForEach(items) { p in
                CityPostCard(post: p, actions: actions, following: actions.followingShops.contains(p.author.id),
                             onOpen: { route = .post(p.id) },
                             apply: { replace($0) }, onDelete: { deleteTarget = $0 })
                    .equatable()
                    .onAppear { if items.suffix(5).contains(where: { $0.id == p.id }) { loadMore() } }
            }
            // Сторож: лента из кэша долистана до конца, пока шёл ответ, — onAppear карточек уже прошёл.
            // id по курсору заставляет сторожа появиться заново, когда пришла следующая страница.
            if nextCursor != nil && !loadingMore && !moreFailed {
                Color.clear.frame(height: 1)
                    .onAppear { loadMore() }
                    .id(feedEndId)
            }
            if loadingMore {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, YMSpace.lg)
            } else if moreFailed {
                Button { retryMore() } label: {
                    Text("Не удалось загрузить · Повторить")
                        .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var feedEndId: String {
        let cur = nextCursor ?? ""
        return "feedEnd-\(cur)"
    }

    private var emptyState: some View {
        VStack(spacing: YMSpace.md) {
            Text("🏙️").ymFont(44)
            Text(emptyTitle)
                .font(YMFont.headline).foregroundStyle(YMColor.text)
                .multilineTextAlignment(.center)
            if tab == "following" && !mineOnly {
                Text("Подпишитесь на заведения, чтобы видеть их новости здесь")
                    .font(YMFont.body).foregroundStyle(YMColor.muted)
                    .multilineTextAlignment(.center)
            } else {
                Button { actions.openCompose(editing: nil) } label: { Text("Написать") }
                    .buttonStyle(YMPrimaryButtonStyle())
                    .padding(.horizontal, YMSpace.xxxl)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, YMSpace.xxxl)
    }

    private var emptyTitle: String {
        if mineOnly { return "Вы пока ничего не публиковали" }
        if tab == "following" { return "В подписках пока пусто" }
        return "Расскажите, что происходит в городе"
    }

    private var unavailable: some View {
        VStack(spacing: YMSpace.md) {
            Text("🏙️").ymFont(44)
            // Круг М: над лентой теперь плитки «Найти товар / Карта / Чат» — недоступна только сама лента.
            Text("Новости города временно недоступны")
                .font(YMFont.headline).foregroundStyle(YMColor.text)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    // MARK: Загрузка

    /// Появление экрана: грузим, только если список пуст, сменился ключ или данные старше 5 минут.
    private func loadIfNeeded() async {
        // Другой аккаунт или город: лайки, «Удалить» и «На проверке» прежнего человека не показываем даже миг.
        if !shownScope.isEmpty && shownScope != scopeKey {
            resetList()
            actions.meta = FeedMeta()
            actions.followingShops = []
        }
        shownScope = scopeKey
        if loadedKey == reloadKey, !items.isEmpty, let t = loadedAt, Date().timeIntervalSince(t) < 300 { return }
        await load(reset: true)
    }

    /// Первая страница из локального кэша — лента видна сразу, пока идёт запрос.
    private func showCachedFirstPage() {
        guard !mineOnly, items.isEmpty,
              let c = CityAPI.feedCached(cityId: session.cityId, tab: tab, topic: topic), !c.items.isEmpty else { return }
        actions.applyMeta(c.meta)
        items = CityFeedView.pinnedFirst(c.items)
        loading = false
    }

    private func load(reset: Bool) async {
        let keyAtStart = reloadKey
        if reset {
            gen += 1
            error = nil
            moreFailed = false
            loadingMore = false
            nextCursor = nil
            showCachedFirstPage()
            loading = items.isEmpty
        }
        let myGen = gen
        let cursor: String? = reset ? nil : nextCursor
        do {
            let page: CityAPI.FeedPage
            if mineOnly {
                page = try await CityAPI.myPosts(cursor: cursor)
            } else {
                page = try await CityAPI.feed(cityId: session.cityId, tab: tab, topic: topic, cursor: cursor)
            }
            guard myGen == gen else { return }
            actions.applyMeta(page.meta)
            if reset {
                items = CityFeedView.pinnedFirst(page.items)
            } else {
                var seen = Set<Int>()
                for p in items { seen.insert(p.id) }
                for p in page.items where !seen.contains(p.id) {
                    seen.insert(p.id)
                    items.append(p)
                }
            }
            // Тот же курсор при догрузке — конец (иначе сторож грузит бесконечно).
            if !reset, let n = page.nextCursor, n == cursor {
                nextCursor = nil
            } else {
                nextCursor = page.nextCursor
            }
            error = nil
            moreFailed = false
            if reset { loadedKey = keyAtStart; loadedAt = Date(); staleNote = nil; newCount = 0; newCapped = false }
        } catch is CancellationError {
            // Обновление прервано — оставляем прежнее.
        } catch {
            guard myGen == gen else { return }
            if let c = error as? CityError, c.isFeatureDisabled { disabled = true }
            if let c = error as? CityError, c.needsLogin, tab == "following" {
                tab = "all"
                actions.sheet = .login
                return
            }
            self.error = CityAPI.message(error)
            // Список уже на экране: ошибку не прячем — внизу «Повторить» или короткое сообщение.
            if !items.isEmpty {
                if reset, loadedKey != keyAtStart, let at = cachedFeedTime() {
                    // На экране снимок с диска (в этом запуске лента ещё не грузилась) — говорим, от какого он времени.
                    staleNote = "Сохранённые записи от \(CityFeedView.clockText(at))"
                } else if reset {
                    actions.toast = CityAPI.message(error)
                } else {
                    moreFailed = true
                }
            }
        }
        if myGen == gen { loading = false; loadingMore = false }
    }

    /// Время снимка первой страницы на диске (ключ как в CityAPI.feedCacheKey).
    private func cachedFeedTime() -> Date? {
        if mineOnly { return nil }
        let who = session.isLoggedIn ? "u" : "g"
        let key = "cityfeed|\(who)|\(session.cityId ?? 0)|\(tab)|\(topic)"
        return OfflineCache.shared.readKeyed(key: key)?.at
    }

    private static func clockText(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }

    /// Закреплённые — сверху (приходят на первой странице вкладки «Все»).
    private static func pinnedFirst(_ list: [FeedPost]) -> [FeedPost] {
        var seen = Set<Int>()
        var pinned: [FeedPost] = []
        var rest: [FeedPost] = []
        for p in list where !seen.contains(p.id) {
            seen.insert(p.id)
            if p.pinned { pinned.append(p) } else { rest.append(p) }
        }
        return pinned + rest
    }

    private func loadMore() {
        guard nextCursor != nil, !loadingMore, !loading, !moreFailed else { return }
        loadingMore = true
        Task { await load(reset: false) }
    }

    private func retryMore() {
        moreFailed = false
        loadMore()
    }

    // MARK: Правки списка

    private func replace(_ p: FeedPost) {
        if let i = items.firstIndex(where: { $0.id == p.id }) { items[i] = p }
    }

    private func removePost(_ id: Int) {
        items.removeAll { $0.id == id }
    }

    private func removeAuthor(_ a: FeedAuthor) {
        items.removeAll { $0.author.type == a.type && $0.author.id == a.id }
    }

    private func bindActions() {
        actions.onPostSaved = { p in
            if let i = items.firstIndex(where: { $0.id == p.id }) {
                items[i] = p
            } else if fitsCurrentList(p) {
                items.insert(p, at: 0)
            }
        }
        actions.onBlocked = { a in removeAuthor(a) }
        actions.currentPost = { id in items.first(where: { $0.id == id }) }
    }

    /// Круг Ц: разрываем цикл actions -> колбэк -> копия экрана -> actions.
    private func unbindActions() {
        actions.onPostSaved = nil
        actions.onBlocked = nil
        actions.currentPost = nil
    }

    /// Новая запись попадает в ленту, только если подходит открытой вкладке и теме.
    private func fitsCurrentList(_ p: FeedPost) -> Bool {
        if mineOnly { return true }
        if tab != "all" { return false }
        return topic.isEmpty || topic == p.topic
    }

    private func confirmDelete(_ p: FeedPost) {
        deleteTarget = nil
        Task {
            do {
                try await CityAPI.deletePost(p.id)
                removePost(p.id)
            } catch {
                actions.handle(error)
            }
        }
    }
}

// MARK: - Пост и комментарии

struct CityPostScreen: View {
    let postId: Int
    var initial: FeedPost? = nil
    var onUpdate: ((FeedPost) -> Void)? = nil
    var onDeleted: ((Int) -> Void)? = nil
    var onBlocked: ((FeedAuthor) -> Void)? = nil

    @StateObject private var actions = CityActions()
    @ObservedObject private var session = Session.shared
    @Environment(\.dismiss) private var dismiss

    @State private var post: FeedPost?
    @State private var comments: [FeedComment] = []
    @State private var commentsNext: String?
    @State private var replies: [Int: [FeedComment]] = [:]
    /// Курсор следующей страницы ответов по родителю.
    @State private var repliesNext: [Int: String] = [:]
    @State private var loadedAt: Date?
    @State private var loading = true
    @State private var error: String?
    @State private var draft = ""
    @State private var replyTo: FeedComment?
    @State private var sending = false
    /// П-91: client_id попытки отправки комментария (тот же при повторе).
    @State private var commentCid = ""
    @State private var commentFp = ""
    @State private var askDeletePost = false
    @State private var deleteComment: FeedComment?
    /// Комментарии не загрузились (пост при этом уже показан из ленты).
    @State private var commentsFailed = false
    /// Свои новые комментарии верхнего уровня, пока не догружены все страницы (сервер отдаёт по возрастанию id —
    /// в конец списка они бы попали раньше чужих промежуточных).
    @State private var ownComments: [FeedComment] = []
    @State private var scrollTarget: Int?
    /// Аккаунт, под которым загружен пост: смена (вход/выход) — перезагрузка.
    @State private var shownEpoch: Int?
    @FocusState private var inputFocused: Bool

    var body: some View {
        ScrollView {
            ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: YMSpace.md) {
                if let p = post {
                    CityPostCard(post: p, actions: actions,
                                 following: actions.followingShops.contains(p.author.id), detailed: true, onOpen: nil,
                                 apply: { setPost($0) }, onDelete: { _ in askDeletePost = true })
                    commentsBlock(p)
                } else if let e = error {
                    ErrorRetryView(message: e) { Task { await load() } }
                        .frame(maxWidth: .infinity)
                        .padding(.top, YMSpace.xxl)
                } else {
                    SkeletonBox(radius: YMRadius.card).frame(height: 200)
                }
            }
            .onChange(of: scrollTarget) { v in
                guard let v = v else { return }
                withAnimation { proxy.scrollTo("comment-\(v)", anchor: .center) }
                scrollTarget = nil
            }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .scrollDismissesKeyboard(.interactively)
        .background(YMColor.bg.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if let p = post, p.isPublished { composer }
        }
        .navigationBarHidden(false)
        .navigationTitle("Запись")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: session.accountEpoch) { await loadForAccount() }
        .task(id: session.accountEpoch) { await actions.loadFollowing() }
        .onAppear {
            if post == nil { post = initial }
            actions.currentPost = { id in
                if let p = post, p.id == id { return p }
                return nil
            }
            actions.onPostSaved = { p in setPost(p) }
            actions.onBlocked = { a in
                onBlocked?(a)
                if let p = post, p.author.type == a.type, p.author.id == a.id {
                    dismiss()
                } else {
                    comments.removeAll { $0.author.type == a.type && $0.author.id == a.id }
                    for key in Array(replies.keys) {
                        replies[key]?.removeAll { $0.author.type == a.type && $0.author.id == a.id }
                    }
                }
            }
        }
        // Круг Ц: разрыв цикла удержания (колбэки захватывают копию экрана).
        .onDisappear {
            actions.currentPost = nil
            actions.onPostSaved = nil
            actions.onBlocked = nil
        }
        .cityActions(actions)
        .confirmationDialog("Удалить запись?", isPresented: $askDeletePost, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { doDeletePost() }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Удалить комментарий?",
                            isPresented: Binding(get: { deleteComment != nil },
                                                 set: { if !$0 { deleteComment = nil } }),
                            titleVisibility: .visible, presenting: deleteComment) { c in
            Button("Удалить", role: .destructive) { doDeleteComment(c) }
            Button("Отмена", role: .cancel) {}
        } message: { c in
            // Круг Ф: у комментария с ответами они удалятся вместе с ним.
            if c.parentId == nil && c.repliesCount > 0 { Text("Ответы тоже удалятся") }
        }
    }

    private func setPost(_ p: FeedPost) {
        post = p
        onUpdate?(p)
    }

    // MARK: Комментарии

    @ViewBuilder private func commentsBlock(_ p: FeedPost) -> some View {
        Text("Комментарии")
            .font(YMFont.title3).foregroundStyle(YMColor.text)
            .padding(.top, YMSpace.sm)
        if comments.isEmpty && ownComments.isEmpty {
            if loading {
                SkeletonBox(radius: 16).frame(height: 64)
            } else if commentsFailed {
                Button { Task { await load() } } label: {
                    Text("Не удалось загрузить · Повторить")
                        .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
            } else {
                Text(p.isPublished ? "Комментариев пока нет. Напишите первым" : "Комментарии откроются после проверки")
                    .font(YMFont.body).foregroundStyle(YMColor.muted)
            }
        }
        ForEach(topLevel) { c in
            commentThread(c)
        }
        if commentsNext != nil {
            Button { loadMoreComments() } label: { Text("Показать ещё") }
                .buttonStyle(YMSecondaryButtonStyle())
        }
        // Свои, пока не показаны все страницы: после кнопки, чтобы не вклиниваться в чужие.
        ForEach(ownComments) { c in
            commentThread(c)
        }
    }

    @ViewBuilder private func commentThread(_ c: FeedComment) -> some View {
        commentRow(c, reply: false).id("comment-\(c.id)")
        ForEach(replies[c.id] ?? []) { r in
            commentRow(r, reply: true).padding(.leading, 28).id("comment-\(r.id)")
        }
        if let more = repliesMoreTitle(c) {
            Button { loadReplies(c) } label: {
                Text(more)
                    .font(YMFont.subhead).foregroundStyle(YMColor.accent)
            }
            .padding(.leading, 28)
        }
    }

    /// Подпись кнопки ответов: первые («Показать ответы») или следующие («Показать ещё ответы»); nil — кнопка не нужна.
    private func repliesMoreTitle(_ c: FeedComment) -> String? {
        if replies[c.id] == nil {
            return c.repliesCount > 0 ? "Показать ответы (\(c.repliesCount))" : nil
        }
        return repliesNext[c.id] != nil ? "Показать ещё ответы" : nil
    }

    private var topLevel: [FeedComment] {
        comments.filter { $0.parentId == nil }
    }

    private func commentRow(_ c: FeedComment, reply: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            CityAvatar(author: c.author, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(c.author.name).font(YMFont.subhead).foregroundStyle(YMColor.text).lineLimit(1)
                    if let b = c.author.badge, !b.isEmpty {
                        Text(b).ymText(YMText.badge).foregroundStyle(YMColor.muted)
                    }
                    Text(CityJSON.ago(c.createdAt)).font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                Text(c.text).font(YMFont.body).foregroundStyle(YMColor.text)
                    .opacity(isHiddenOwn(c) ? 0.55 : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if c.status == "pending" {
                    Text("На проверке").font(YMFont.caption).foregroundStyle(YMColor.statusPending)
                }
                // Круг Г: сервер отдаёт автору и отклонённый (rejected), и скрытый (hidden) комментарий —
                // остальные его не видят; без пометки он выглядел опубликованным.
                if isHiddenOwn(c) {
                    Text(hiddenOwnLabel(c)).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                }
                if !reply && c.status == "published" {
                    Button { startReply(c) } label: {
                        Text("Ответить").font(YMFont.caption).foregroundStyle(YMColor.muted)
                    }
                    .buttonStyle(.plain)
                }
            }
            commentMenu(c)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 16)
    }

    /// Свой комментарий, который сервер не опубликовал (rejected / hidden).
    private func isHiddenOwn(_ c: FeedComment) -> Bool {
        !["published", "approved", "pending"].contains(c.status)
    }

    private func hiddenOwnLabel(_ c: FeedComment) -> String {
        let reasonText = c.rejectReason ?? ""
        let why = reasonText.isEmpty ? "" : ". Причина: \(reasonText)"
        switch c.status {
        case "rejected": return "Не опубликован: отклонён модератором\(why)"
        case "hidden":   return "Не опубликован: скрыт модератором\(why)"
        default:         return "Не опубликован"
        }
    }

    private func commentMenu(_ c: FeedComment) -> some View {
        Menu {
            if c.canDelete {
                Button(role: .destructive) { deleteComment = c } label: { Label("Удалить", systemImage: "trash") }
            }
            if !c.author.isMe {
                Button { actions.askReport(post: false, id: c.id) } label: {
                    Label("Пожаловаться", systemImage: "exclamationmark.bubble")
                }
                if !c.author.isCity {
                    Button(role: .destructive) { actions.askBlock(c.author) } label: {
                        Label("Заблокировать автора", systemImage: "hand.raised")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(YMColor.muted)
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Ещё")
    }

    // MARK: Ввод

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let r = replyTo {
                HStack {
                    Text("Ответ: \(r.author.name)").font(YMFont.caption).foregroundStyle(YMColor.muted)
                    Spacer(minLength: 0)
                    Button { replyTo = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(YMColor.muted)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Отменить ответ")
                }
            }
            HStack(spacing: 10) {
                TextField("Написать комментарий", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .font(YMFont.body)
                    .focused($inputFocused)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .onChange(of: draft) { v in
                        // Сервер считает mb_strlen (кодовые точки), не графемы.
                        if v.unicodeScalars.count > 1000 { draft = YMScalarCut.cut(v, 1000) }
                    }
                Button { sendComment() } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(YMPalette.goldInk)
                        .frame(width: 42, height: 42)
                        .background(canSend ? YMUi.accentFill : YMUi.disabledBg, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Отправить")
            }
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.vertical, YMSpace.sm)
        .background(YMColor.bg)
    }

    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { !trimmedDraft.isEmpty && !sending }

    private func startReply(_ c: FeedComment) {
        replyTo = c
        inputFocused = true
    }

    private func sendComment() {
        let t = trimmedDraft
        guard !t.isEmpty, !sending else { return }
        actions.requireRules { doSend(t) }
    }

    private func doSend(_ text: String) {
        guard !sending else { return }
        sending = true
        let parent = replyTo
        let startedAt = Date()
        // П-91: тот же client_id при повторе той же отправки — сервер отдаст прежний комментарий, а не дубль.
        let fp = "\(text)|\(parent?.id ?? 0)"
        if commentCid.isEmpty || commentFp != fp {
            commentCid = UUID().uuidString
            commentFp = fp
        }
        let cid = commentCid
        Task {
            do {
                let c = try await CityAPI.addComment(postId: postId, text: text, parentId: parent?.id, clientId: cid)
                applyNewComment(c, parent: parent)
            } catch {
                if let c = await recoverSentComment(error, text: text, parent: parent, since: startedAt) {
                    // Ответ потерялся, а комментарий уже на сервере — не даём отправить дубль.
                    applyNewComment(c, parent: parent)
                } else {
                    actions.handle(error, retry: { doSend(text) })
                }
            }
            sending = false
        }
    }

    /// После обрыва/таймаута/429/5xx: перечитываем комментарии (до 3 страниц) и ищем свой с тем же текстом,
    /// созданный после начала отправки (запасной путь: у сервера с П-91 повтор по client_id и так не даёт дубль).
    private func recoverSentComment(_ error: Error, text: String, parent: FeedComment?, since: Date) async -> FeedComment? {
        let ce = error as? CityError
        if ce?.needsLogin == true || ce?.isRulesNotAccepted == true { return nil }
        let st = ce?.status ?? 0
        guard st == 0 || st == 429 || st >= 500 else { return nil }
        var cursor: String?
        for _ in 0..<3 {
            guard let r = try? await CityAPI.comments(postId: postId, cursor: cursor, parentId: parent?.id) else { return nil }
            for c in r.items where c.author.isMe && c.text.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                if let d = CityJSON.date(c.createdAt), d.timeIntervalSince(since) > -60 { return c }
            }
            guard let n = r.next, n != cursor else { return nil }
            cursor = n
        }
        return nil
    }

    private func applyNewComment(_ c: FeedComment, parent: FeedComment?) {
        // Сервер считает в счётчиках только опубликованные (на проверке — не считаются).
        let counted = c.status == "published"
        if let pr = parent {
            if replies[pr.id] != nil {
                var list = replies[pr.id] ?? []
                if !list.contains(where: { $0.id == c.id }) { list.append(c) }
                replies[pr.id] = list
            }
            if counted {
                if let i = comments.firstIndex(where: { $0.id == pr.id }) {
                    comments[i].repliesCount += 1
                } else if let j = ownComments.firstIndex(where: { $0.id == pr.id }) {
                    ownComments[j].repliesCount += 1
                }
            }
            // Ответы родителя ещё не загружены: подтягиваем, чтобы свой ответ был на месте.
            if replies[pr.id] == nil,
               let par = comments.first(where: { $0.id == pr.id }) ?? ownComments.first(where: { $0.id == pr.id }) {
                loadReplies(par)
            }
        } else if comments.contains(where: { $0.id == c.id }) || ownComments.contains(where: { $0.id == c.id }) {
            scrollTarget = c.id
        } else if commentsNext == nil {
            comments.append(c)
            scrollTarget = c.id
        } else {
            // Не все страницы загружены: свой — отдельно, ниже «Показать ещё».
            ownComments.append(c)
            scrollTarget = c.id
        }
        if counted, var p = post {
            p.commentsCount += 1
            setPost(p)
        }
        draft = ""
        replyTo = nil
        commentCid = ""
        commentFp = ""
        inputFocused = false
        Haptics.success()
    }

    // MARK: Загрузка

    /// Возврат на экран (например, с карты или из просмотра фото) не перезагружает пост: только если данные старше минуты.
    private func loadIfStale() async {
        if let t = loadedAt, post != nil, Date().timeIntervalSince(t) < 60 { return }
        await load()
    }

    /// Первый показ — как раньше (не чаще раза в минуту); смена аккаунта (вошёл гость / вышел) — сразу заново:
    /// права, «Удалить», лайки и «На проверке» зависят от человека.
    private func loadForAccount() async {
        let e = session.accountEpoch
        if let s = shownEpoch, s != e {
            actions.meta = FeedMeta()
            actions.followingShops = []
            comments = []
            ownComments = []
            replies = [:]
            repliesNext = [:]
            // Персональное (лайк, «Удалить», «На проверке») прежнего человека не показываем до ответа сервера;
            // если загрузка упадёт — будет экран ошибки с «Повторить», а не старые данные.
            post = nil
            commentsFailed = false
            loading = true
            shownEpoch = e
            await load()
            return
        }
        shownEpoch = e
        await loadIfStale()
    }

    private func load() async {
        error = nil
        commentsFailed = false
        do {
            let d = try await CityAPI.post(postId)
            actions.applyMeta(d.meta)
            if let p = d.post {
                post = p
                onUpdate?(p)
            }
            comments = d.comments
            commentsNext = d.nextCursor
            ownComments = []
            replies = [:]
            repliesNext = [:]
            loadedAt = Date()
        } catch is CancellationError {
            // Обновление прервано.
        } catch {
            if let c = error as? CityError, c.status == 404 {
                // Запись удалена: убираем её из ленты и закрываем экран.
                onDeleted?(postId)
                dismiss()
            } else if post == nil {
                self.error = CityAPI.message(error)
            } else {
                // Пост уже показан (из ленты), а комментарии не пришли — вместо «пока нет» кнопка «Повторить».
                commentsFailed = true
                if !comments.isEmpty { actions.toast = "Не удалось обновить комментарии" }
            }
        }
        loading = false
    }

    private func loadMoreComments() {
        guard let cur = commentsNext else { return }
        Task {
            do {
                let r = try await CityAPI.comments(postId: postId, cursor: cur, parentId: nil)
                var seen = Set<Int>()
                for c in comments { seen.insert(c.id) }
                for c in r.items where !seen.contains(c.id) { comments.append(c); seen.insert(c.id) }
                commentsNext = r.next
                // Все страницы пришли — свои комментарии встают в общий список (если сервер сам их не вернул).
                if r.next == nil && !ownComments.isEmpty {
                    for c in ownComments where !seen.contains(c.id) { comments.append(c) }
                    ownComments = []
                }
            } catch {
                actions.handle(error)
            }
        }
    }

    private func loadReplies(_ c: FeedComment) {
        // Уже есть первая страница — тянем следующую по курсору, иначе первую.
        let cursor: String? = replies[c.id] != nil ? repliesNext[c.id] : nil
        if replies[c.id] != nil && cursor == nil { return }
        Task {
            do {
                let r = try await CityAPI.comments(postId: postId, cursor: cursor, parentId: c.id)
                var list = replies[c.id] ?? []
                var seen = Set<Int>()
                for x in list { seen.insert(x.id) }
                for x in r.items where !seen.contains(x.id) { list.append(x) }
                replies[c.id] = list
                repliesNext[c.id] = r.next
            } catch {
                actions.handle(error)
            }
        }
    }

    private func doDeletePost() {
        Task {
            do {
                try await CityAPI.deletePost(postId)
                onDeleted?(postId)
                dismiss()
            } catch {
                actions.handle(error)
            }
        }
    }

    private func doDeleteComment(_ c: FeedComment) {
        deleteComment = nil
        Task {
            do {
                try await CityAPI.deleteComment(c.id)
                // Счётчик: минус опубликованный комментарий и (для верхнего уровня) все его опубликованные ответы.
                var minus = 0
                if c.status == "published" {
                    minus = 1
                    if c.parentId == nil { minus += c.repliesCount }
                }
                comments.removeAll { $0.id == c.id }
                ownComments.removeAll { $0.id == c.id }
                replies[c.id] = nil
                repliesNext[c.id] = nil
                for key in Array(replies.keys) {
                    replies[key]?.removeAll { $0.id == c.id }
                }
                if let parent = c.parentId, c.status == "published" {
                    if let i = comments.firstIndex(where: { $0.id == parent }) {
                        comments[i].repliesCount = max(0, comments[i].repliesCount - 1)
                    } else if let j = ownComments.firstIndex(where: { $0.id == parent }) {
                        ownComments[j].repliesCount = max(0, ownComments[j].repliesCount - 1)
                    }
                }
                if minus > 0, var p = post {
                    p.commentsCount = max(0, p.commentsCount - minus)
                    setPost(p)
                }
            } catch {
                actions.handle(error)
            }
        }
    }
}
