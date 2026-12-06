import SwiftUI

// «Мой город»: общие действия ленты (вход, правила, жалоба, блокировка, подписка, лайк, голос)
// и листы поверх экрана. Один `.sheet(item:)` на экран — два листа на одной вью не работают.

enum CitySheet: Identifiable {
    case login
    case rules
    case report(post: Bool, id: Int)
    case compose(FeedPost?)
    case photos([FeedPhoto], Int)

    var id: String {
        switch self {
        case .login: return "login"
        case .rules: return "rules"
        case .report(let post, let rid): return "report-\(post)-\(rid)"
        case .compose(let p): return "compose-\(p?.id ?? 0)"
        case .photos: return "photos"
        }
    }
}

enum CityReport {
    static let reasons: [FeedTopic] = [
        FeedTopic(code: "spam", label: "Спам"),
        FeedTopic(code: "insult", label: "Оскорбление"),
        FeedTopic(code: "fraud", label: "Мошенничество"),
        FeedTopic(code: "illegal", label: "Запрещённое"),
        FeedTopic(code: "other", label: "Другое"),
    ]
}

@MainActor
final class CityActions: ObservableObject {
    @Published var sheet: CitySheet?
    @Published var toast: String?
    @Published var meta = FeedMeta()
    /// Идёт подгрузка тем/правил перед открытием формы.
    @Published var metaLoading = false
    @Published var followingShops: Set<Int> = []
    /// Автор, которого человек собирается заблокировать (окно подтверждения).
    @Published var confirmBlock: FeedAuthor?

    /// Что выполнить после принятия правил.
    var afterRules: (() -> Void)?
    /// Действие, которое запускается, когда лист правил уже закрылся (onDismiss), а не по таймеру.
    var afterSheet: (() -> Void)?

    func sheetDidDismiss() {
        let go = afterSheet
        afterSheet = nil
        afterRules = nil   // лист закрыли смахиванием или кнопкой — отложенное действие не нужно
        go?()
    }
    /// Пост создан или изменён (экран обновляет список).
    var onPostSaved: ((FeedPost) -> Void)?
    /// Автор заблокирован (экран убирает его посты и комментарии).
    var onBlocked: ((FeedAuthor) -> Void)?
    /// Актуальный пост экрана по id: ответ лайка/голоса патчит только свои поля, а не подменяет пост снимком.
    var currentPost: ((Int) -> FeedPost?)?

    var isLoggedIn: Bool { Session.shared.isLoggedIn }

    func applyMeta(_ m: FeedMeta) {
        // Присваиваем только при изменении: иначе каждая загрузка перерисовывала бы все карточки.
        if !m.topics.isEmpty && m != meta { meta = m }
    }

    func requireLogin() -> Bool {
        if Session.shared.isLoggedIn { return true }
        sheet = .login
        return false
    }

    /// Вход → правила (если ещё не приняты) → действие.
    func requireRules(_ then: @escaping () -> Void) {
        guard requireLogin() else { return }
        if !meta.topics.isEmpty && !meta.rulesAccepted {
            afterRules = then
            sheet = .rules
            return
        }
        then()
    }

    /// Ошибка действия: нужен вход / правила — соответствующий лист, иначе короткое сообщение.
    func handle(_ error: Error, retry: (() -> Void)? = nil) {
        if let c = error as? CityError {
            if c.needsLogin { sheet = .login; return }
            if c.isRulesNotAccepted {
                afterRules = retry
                sheet = .rules
                return
            }
            toast = c.message
            return
        }
        if let m = error.userMessage { toast = m }
    }

    // MARK: Лайк

    /// Один запрос на пост: быстрые нажатия не гонятся друг с другом, уходит последнее желание.
    private var likeBusy = Set<Int>()
    private var likeWant: [Int: Bool] = [:]
    private var likeShown: [Int: FeedPost] = [:]

    func toggleLike(_ post: FeedPost, apply: @escaping (FeedPost) -> Void) {
        guard requireLogin() else { return }
        var next = post
        next.liked = !post.liked
        next.likesCount = max(0, post.likesCount + (next.liked ? 1 : -1))
        apply(next)
        Haptics.light()
        likeWant[post.id] = next.liked
        likeShown[post.id] = next
        if likeBusy.contains(post.id) { return }
        likeBusy.insert(post.id)
        Task { await sendLike(base: post, apply: apply) }
    }

    private func sendLike(base: FeedPost, apply: @escaping (FeedPost) -> Void) async {
        let id = base.id
        var confirmed = (liked: base.liked, count: base.likesCount)
        var rounds = 0
        while let want = likeWant[id], want != confirmed.liked, rounds < 6 {
            rounds += 1
            do {
                let r = try await CityAPI.like(id, on: want)
                confirmed = (liked: r.liked, count: r.count)
            } catch {
                // Откат к последнему подтверждённому состоянию (а не к снимку до первого нажатия).
                var back = currentPost?(id) ?? likeShown[id] ?? base
                back.liked = confirmed.liked
                back.likesCount = confirmed.count
                likeWant[id] = nil
                likeShown[id] = nil
                likeBusy.remove(id)
                apply(back)
                handle(error)
                return
            }
        }
        // Патч полей лайка к ТЕКУЩЕМУ посту экрана: голос за опрос за время запроса не откатывается.
        var fin = currentPost?(id) ?? likeShown[id] ?? base
        fin.liked = confirmed.liked
        fin.likesCount = confirmed.count
        likeWant[id] = nil
        likeShown[id] = nil
        likeBusy.remove(id)
        apply(fin)
    }

    // MARK: Голос

    private var votingPosts = Set<Int>()

    func vote(_ post: FeedPost, optionId: Int, apply: @escaping (FeedPost) -> Void) {
        guard requireLogin() else { return }
        guard !votingPosts.contains(post.id), let poll = post.poll, poll.myVote == nil, !poll.closed else { return }
        votingPosts.insert(post.id)
        // Сразу показываем выбор и проценты; сервер потом пришлёт точные числа.
        var shown = post
        shown.poll = CityActions.pollAfterVote(poll, optionId: optionId)
        apply(shown)
        Haptics.light()
        Task {
            do {
                let fresh = try await CityAPI.vote(postId: post.id, optionId: optionId)
                var fin = currentPost?(post.id) ?? shown
                fin.poll = fresh
                apply(fin)
                Haptics.success()
            } catch {
                if let c = error as? CityError, c.code == "already_voted" || c.code == "poll_closed" {
                    // Голос уже учтён (или опрос закрыт): берём актуальный пост с сервера.
                    if let d = try? await CityAPI.post(post.id), let p = d.post {
                        var m = currentPost?(post.id) ?? p
                        m.poll = p.poll
                        apply(m)
                    } else {
                        var m = currentPost?(post.id) ?? post
                        m.poll = post.poll
                        // Круг Ф: опрос закрыт, а перечитать пост не вышло — показываем закрытым.
                        if c.code == "poll_closed" { m.poll?.closed = true }
                        apply(m)
                    }
                } else {
                    var m = currentPost?(post.id) ?? post
                    m.poll = post.poll
                    apply(m)
                }
                handle(error)
            }
            votingPosts.remove(post.id)
        }
    }

    /// Локальный пересчёт опроса после своего голоса (до ответа сервера).
    private static func pollAfterVote(_ poll: FeedPoll, optionId: Int) -> FeedPoll {
        var p = poll
        p.myVote = optionId
        p.totalVotes = poll.totalVotes + 1
        // Круг Ф: итоги были скрыты — проценты не считаем (вышло бы «100 %/0 %»), ждём сервер.
        if !poll.resultsVisible { return p }
        for i in 0..<p.options.count where p.options[i].id == optionId {
            p.options[i].votes += 1
        }
        let total = max(1, p.totalVotes)
        for i in 0..<p.options.count {
            p.options[i].percent = min(100, (p.options[i].votes * 100 + total / 2) / total)
        }
        return p
    }

    // MARK: Подписки и блокировки

    func loadFollowing() async {
        guard Session.shared.isLoggedIn else { followingShops = []; return }
        if let list = try? await CityAPI.following() {
            followingShops = Set(list.filter { $0.isShop }.map { $0.id })
        }
    }

    func toggleFollow(shopId: Int) {
        guard requireLogin() else { return }
        let was = followingShops.contains(shopId)
        if was { followingShops.remove(shopId) } else { followingShops.insert(shopId) }
        Task {
            do {
                try await CityAPI.follow(shopId: shopId, on: !was)
            } catch {
                if was { followingShops.insert(shopId) } else { followingShops.remove(shopId) }
                handle(error)
            }
        }
    }

    func askBlock(_ author: FeedAuthor) {
        guard requireLogin() else { return }
        confirmBlock = author
    }

    func block(_ author: FeedAuthor) async {
        do {
            try await CityAPI.block(author: author, on: true)
            toast = "Автор заблокирован. Его записи скрыты"
            onBlocked?(author)
        } catch {
            handle(error)
        }
    }

    func askReport(post: Bool, id: Int) {
        // Правила — до листа жалобы: иначе 403 в отправке заменил бы лист и ввод потерялся.
        requireRules { [weak self] in self?.sheet = .report(post: post, id: id) }
    }

    func openPhotos(_ photos: [FeedPhoto], start: Int) {
        sheet = .photos(photos, start)
    }

    /// Вошедшему, которому писать нельзя (сервер: can_post = false), показываем причину вместо формы.
    private func cannotPostNotice() -> Bool {
        guard Session.shared.isLoggedIn, !meta.canPost else { return false }
        let why = meta.cannotPostReason ?? ""
        toast = why.isEmpty ? "Сейчас писать в ленту нельзя" : why
        return true
    }

    func openCompose(editing: FeedPost?) {
        if cannotPostNotice() { return }
        if !meta.topics.isEmpty {
            requireRules { [weak self] in self?.sheet = .compose(editing) }
            return
        }
        // Темы и правила ещё не пришли (лента не загрузилась): подгружаем перед открытием формы.
        if metaLoading { return }
        metaLoading = true
        Task { await loadMetaThenCompose(editing) }
    }

    private func loadMetaThenCompose(_ editing: FeedPost?) async {
        defer { metaLoading = false }
        do {
            let page = try await CityAPI.feed(cityId: Session.shared.cityId, tab: "all", topic: "", cursor: nil)
            applyMeta(page.meta)
        } catch {
            toast = "Не удалось загрузить темы. Нажмите «Написать» ещё раз"
            return
        }
        if meta.topics.isEmpty {
            toast = "Темы пока недоступны. Попробуйте позже"
            return
        }
        if cannotPostNotice() { return }
        requireRules { [weak self] in self?.sheet = .compose(editing) }
    }
}

// MARK: - Листы и окна поверх экрана

struct CityActionsHost: ViewModifier {
    @ObservedObject var actions: CityActions

    func body(content: Content) -> some View {
        content
            .sheet(item: $actions.sheet, onDismiss: { actions.sheetDidDismiss() }) { s in
                sheetContent(s)
            }
            .errorToast($actions.toast)
            .confirmationDialog(blockTitle,
                                isPresented: Binding(get: { actions.confirmBlock != nil },
                                                     set: { if !$0 { actions.confirmBlock = nil } }),
                                titleVisibility: .visible, presenting: actions.confirmBlock) { a in
                Button("Заблокировать", role: .destructive) { doBlock(a) }
                Button("Отмена", role: .cancel) {}
            } message: { _ in
                Text("Вы больше не увидите его записи и комментарии. Разблокировать можно в «Мой город» → меню «⋯» → «Заблокированные авторы».")
            }
    }

    private var blockTitle: String {
        if let a = actions.confirmBlock { return "Заблокировать «\(a.name)»?" }
        return "Заблокировать?"
    }

    private func doBlock(_ a: FeedAuthor) {
        actions.confirmBlock = nil
        Task { await actions.block(a) }
    }

    @ViewBuilder
    private func sheetContent(_ s: CitySheet) -> some View {
        switch s {
        case .login:
            NavigationStack {
                AuthView(onAuthed: { actions.sheet = nil })
            }
            .environmentObject(Session.shared)
        case .rules:
            CityRulesSheet(actions: actions)
        case .report(let isPost, let rid):
            CityReportSheet(actions: actions, isPost: isPost, targetId: rid)
        case .compose(let editing):
            CityComposeView(actions: actions, editing: editing)
        case .photos(let list, let start):
            CityPhotoViewer(photos: list, start: start)
        }
    }
}

extension View {
    func cityActions(_ actions: CityActions) -> some View {
        modifier(CityActionsHost(actions: actions))
    }
}

// MARK: - Правила

struct CityRulesSheet: View {
    @ObservedObject var actions: CityActions
    @State private var rules: FeedRules?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YMSpace.md) {
                    if let r = rules {
                        Text(r.title.isEmpty ? "Правила ленты" : r.title)
                            .font(YMFont.title3).foregroundStyle(YMColor.text)
                        rulesText(r.text).font(YMFont.body).foregroundStyle(YMColor.text)
                    } else if let e = error {
                        ErrorRetryView(message: e) { Task { await load() } }
                    } else {
                        Text("Загружаем правила…").font(YMFont.body).foregroundStyle(YMColor.muted)
                    }
                }
                .padding(YMSpace.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(YMColor.bg.ignoresSafeArea())
            .safeAreaInset(edge: .bottom) {
                Button { accept() } label: { Text(busy ? "Сохраняем…" : "Принимаю") }
                    .buttonStyle(YMPrimaryButtonStyle())
                    .disabled(rules == nil || busy)
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.vertical, YMSpace.md)
                    .background(YMColor.bg)
            }
            .navigationTitle("Правила")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { actions.afterRules = nil; actions.sheet = nil }
                }
            }
            .task { await load() }
        }
    }

    /// Правила приходят в Markdown (**жирный**): показываем без звёздочек, переносы строк сохраняем.
    private func rulesText(_ raw: String) -> Text {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let a = try? AttributedString(markdown: raw, options: opts) { return Text(a) }
        return Text(raw)
    }

    private func load() async {
        error = nil
        do { rules = try await CityAPI.rules() } catch { self.error = CityAPI.message(error) }
    }

    private func accept() {
        guard let r = rules, !busy else { return }
        busy = true
        Task {
            do {
                try await CityAPI.acceptRules(version: r.version)
                var m = actions.meta
                m.rulesAccepted = true
                actions.meta = m
                let next = actions.afterRules
                actions.afterRules = nil
                // Следующий лист открываем в onDismiss этого (а не по таймеру).
                actions.afterSheet = next
                actions.sheet = nil
            } catch {
                actions.toast = CityAPI.message(error)
            }
            busy = false
        }
    }
}

// MARK: - Жалоба

struct CityReportSheet: View {
    @ObservedObject var actions: CityActions
    let isPost: Bool
    let targetId: Int
    @State private var reason = ""
    @State private var comment = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YMSpace.md) {
                    Text("Что не так?").font(YMFont.title3).foregroundStyle(YMColor.text)
                    ForEach(CityReport.reasons) { r in
                        reasonRow(code: r.code, label: r.label)
                    }
                    Text("Комментарий (необязательно)").font(YMFont.caption).foregroundStyle(YMColor.muted)
                        .padding(.top, YMSpace.sm)
                    TextField("Что именно нарушает правила", text: $comment, axis: .vertical)
                        .lineLimit(3...5)
                        .font(YMFont.body)
                        .padding(12)
                        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                        .onChange(of: comment) { v in
                            // Сервер считает mb_strlen (кодовые точки), не графемы.
                            if v.unicodeScalars.count > 300 { comment = YMScalarCut.cut(v, 300) }
                        }
                    Button { send() } label: { Text(busy ? "Отправляем…" : "Отправить жалобу") }
                        .buttonStyle(YMPrimaryButtonStyle())
                        .disabled(reason.isEmpty || busy)
                        .padding(.top, YMSpace.md)
                }
                .padding(YMSpace.xl)
            }
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle("Пожаловаться")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { actions.sheet = nil }
                }
            }
        }
    }

    private func reasonRow(code: String, label: String) -> some View {
        Button { reason = code; Haptics.selection() } label: {
            HStack {
                Text(label).font(YMFont.body).foregroundStyle(YMColor.text)
                Spacer(minLength: 0)
                Image(systemName: reason == code ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(reason == code ? YMColor.accent : YMColor.muted)
            }
            .padding(14)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func send() {
        guard !reason.isEmpty, !busy else { return }
        busy = true
        Task {
            do {
                try await CityAPI.report(post: isPost, id: targetId, reason: reason, comment: comment)
                actions.sheet = nil
                actions.toast = "Жалоба отправлена. Спасибо, мы проверим"
            } catch {
                actions.handle(error)
            }
            busy = false
        }
    }
}

// MARK: - Просмотр фото

struct CityPhotoViewer: View {
    let photos: [FeedPhoto]
    let start: Int
    @State private var index = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            TabView(selection: $index) {
                ForEach(Array(photos.enumerated()), id: \.offset) { pair in
                    CachedAsyncImage(url: API.imageURL(pair.element.full ?? pair.element.card), maxPixel: 2000) { phase in
                        if let img = phase.image {
                            img.resizable().scaledToFit()
                        } else if phase.error != nil {
                            VStack(spacing: 8) {
                                Image(systemName: "photo.badge.exclamationmark")
                                    .font(.system(size: 34)).foregroundStyle(Color.white.opacity(0.7))
                                Text("Не удалось загрузить фото")
                                    .font(YMFont.subhead).foregroundStyle(Color.white.opacity(0.7))
                            }
                        } else {
                            ProgressView().tint(.white)
                        }
                    }
                    .tag(pair.offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: photos.count > 1 ? .automatic : .never))
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.white.opacity(0.18), in: Circle())
            }
            .padding(16)
            .accessibilityLabel("Закрыть")
        }
        .onAppear { index = min(max(0, start), max(0, photos.count - 1)) }
    }
}
