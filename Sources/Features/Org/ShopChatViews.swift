//
//  ShopChatViews.swift — чат покупателя с заведением до заказа (круг Н, П-103)
//
//  Вход: карточка заведения — кнопка «Написать» (при chat_enabled); Профиль → «Сообщения заведениям».
//  Переписка: опрос раз в ~5 с, пока экран открыт и приложение активно; отправка с client_id (повтор после
//  обрыва — с тем же ключом, сервер вернёт то же сообщение); «закрытая» переписка — только чтение.
//  Механика — как у чата объявлений (AdChatViews.swift): очередь отправки по порядку, poll(requeue:), первая загрузка
//  повторяется опросом.
//

import SwiftUI

extension Notification.Name {
    /// Push type=shop_message: открытая переписка перечитывается сразу (object — thread_id, Int).
    static let ymShopChatPushed = Notification.Name("ym.shopChatPushed")
}

/// Какая переписка с заведением сейчас на экране (push по ней не кладёт второй экран).
enum ShopChatLive {
    static var openThreadId: Int?
}

// MARK: - Кнопка «Написать» в карточке заведения

/// Строка контактов карточки при chat_enabled: «Написать» (главная) и маленькая иконка «Позвонить».
struct ShopChatContactRow: View {
    let shopId: Int
    let telURL: URL?
    let phoneShown: String?
    /// Круг Т: если задан — переписку открывает экран заведения (один navigationDestination на стек), своего перехода нет.
    var onOpenRoom: ((ShopThread) -> Void)? = nil

    @ObservedObject private var session = Session.shared
    @State private var busy = false
    @State private var showAuth = false
    @State private var showRoom = false
    @State private var roomThread: ShopThread?
    @State private var errorText: String?

    var body: some View {
        HStack(spacing: 10) {
            Button { Haptics.light(); open(afterAuth: false) } label: { writeLabel }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("Написать в заведение")
        }
        .padding(14)
        .modifier(ShopRoomDestination(enabled: onOpenRoom == nil, isPresented: $showRoom, thread: roomThread))
        .sheet(isPresented: $showAuth) {
            AuthView { showAuth = false; open(afterAuth: true) }
                .environmentObject(Session.shared)
        }
        .alert("Написать", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(errorText ?? "")
        }
    }

    private var writeLabel: some View {
        HStack(spacing: 8) {
            if busy {
                ProgressView().tint(YMColor.onAccent)
            } else {
                Image(systemName: "bubble.left.fill").ymIcon(15, weight: .semibold)
            }
            Text("Написать").ymFont(14.5, weight: .bold)
        }
        .foregroundStyle(YMColor.onAccent)
        .frame(maxWidth: .infinity)
        .frame(minHeight: 44)
        .background(YMColor.accent, in: Capsule())
        .contentShape(Capsule())
    }

    /// Гость — вход, после входа сразу в переписку (afterAuth: вход только что состоялся).
    private func open(afterAuth: Bool) {
        guard !busy else { return }
        if !afterAuth && !session.isLoggedIn { showAuth = true; return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let t = try await ShopChatAPI.openThread(shopId: shopId)
                if let open = onOpenRoom { open(t) } else { roomThread = t; showRoom = true }
            } catch is CancellationError {
            } catch {
                errorText = ShopChatAPI.message(error)
            }
        }
    }
}

/// Круг Т: собственный переход в переписку подключается, только если снаружи не передан onOpenRoom.
struct ShopRoomDestination: ViewModifier {
    let enabled: Bool
    @Binding var isPresented: Bool
    let thread: ShopThread?

    @ViewBuilder func body(content: Content) -> some View {
        if enabled {
            content.navigationDestination(isPresented: $isPresented) {
                if let t = thread { ShopChatRoomView(threadId: t.id, initial: t) }
            }
        } else {
            content
        }
    }
}

// MARK: - Список диалогов

@MainActor
final class ShopThreadsModel: ObservableObject {
    @Published var items: [ShopThread] = []
    @Published var loading = true
    @Published var loadingMore = false
    @Published var error: String?
    private var page = 1
    private var pages = 1
    private var gen = 0

    func reload() async {
        gen &+= 1
        let my = gen
        do {
            let r = try await ShopChatAPI.threads(page: 1)
            guard my == gen else { return }
            items = r.items
            page = r.page
            pages = r.pages
            error = nil
        } catch is CancellationError {
        } catch {
            guard my == gen else { return }
            self.error = ShopChatAPI.message(error)
        }
        if my == gen { loading = false }
        await ShopChatFeature.shared.refreshUnread()
    }

    func loadMoreIfNeeded(_ t: ShopThread) async {
        guard t.id == items.last?.id, page < pages, !loadingMore, !loading else { return }
        loadingMore = true
        defer { loadingMore = false }
        let my = gen
        do {
            let r = try await ShopChatAPI.threads(page: page + 1)
            guard my == gen else { return }
            let known = Set(items.map { $0.id })
            items.append(contentsOf: r.items.filter { !known.contains($0.id) })
            page = r.page
            pages = r.pages
        } catch {
            // Подгрузка не удалась — список остаётся как был; повтор при следующей прокрутке.
        }
    }
}

struct ShopThreadsListView: View {
    @StateObject private var vm = ShopThreadsModel()
    @ObservedObject private var session = Session.shared
    @ObservedObject private var feature = ShopChatFeature.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Сообщения заведениям")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(session.isLoggedIn)|\(scenePhase == .active)") {
            guard session.isLoggedIn, scenePhase == .active else { return }
            await vm.reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .ymShopChatPushed)) { _ in
            Task { await vm.reload() }
        }
    }

    @ViewBuilder private var content: some View {
        if !session.isLoggedIn {
            stateText("Войдите, чтобы увидеть сообщения заведениям")
        } else if !feature.available {
            stateText("Сообщения заведениям сейчас недоступны")
        } else if vm.loading {
            ProgressView().tint(YMColor.accent).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let e = vm.error, vm.items.isEmpty {
            ErrorRetryView(message: e) { Task { vm.loading = true; await vm.reload() } }
        } else if vm.items.isEmpty {
            stateText("Нажмите «Написать» на карточке заведения — и переписка появится здесь.")
        } else {
            list
        }
    }

    private func stateText(_ s: String) -> some View {
        Text(s)
            .font(YMFont.body).foregroundStyle(YMColor.muted)
            .multilineTextAlignment(.center)
            .padding(YMSpace.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: YMSpace.sm) {
                ForEach(vm.items) { t in
                    NavigationLink {
                        ShopChatRoomView(threadId: t.id, initial: t)
                    } label: {
                        row(t)
                    }
                    .buttonStyle(.plain)
                    .onAppear { Task { await vm.loadMoreIfNeeded(t) } }
                }
                if vm.loadingMore { ProgressView().padding(YMSpace.md) }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
        }
        .refreshable { await vm.reload() }
    }

    private func row(_ t: ShopThread) -> some View {
        HStack(alignment: .top, spacing: YMSpace.md) {
            LogoBadge(url: API.imageURL(t.shopLogo), letter: String(t.title.prefix(1)).uppercased(), size: 48)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(t.title).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(DateFmt.listTime(t.lastAt ?? t.createdAt)).font(YMFont.caption2).foregroundStyle(YMColor.muted)
                }
                HStack(alignment: .center, spacing: 6) {
                    Text(preview(t))
                        .font(YMFont.callout)
                        .foregroundStyle(t.unread > 0 ? YMColor.text : YMColor.muted)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if t.unread > 0 {
                        Text("\(t.unread)")
                            .font(YMFont.caption2).foregroundStyle(YMColor.onAccent)
                            .frame(minWidth: 20, minHeight: 20)
                            .padding(.horizontal, 5)
                            .background(YMColor.accent, in: Capsule())
                    }
                }
            }
        }
        .padding(YMSpace.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
        .contentShape(Rectangle())
    }

    private func preview(_ t: ShopThread) -> String {
        guard let s = t.lastText, !s.isEmpty else {
            return t.closed ? ShopChatText.closedText(t.closedReason) : "Сообщений пока нет"
        }
        return t.lastMine ? "Вы: \(s)" : s
    }
}

// MARK: - Переписка

struct ShopPending: Identifiable, Equatable {
    let clientId: String
    let text: String
    var failed = false
    var note: String?
    var id: String { clientId }
}

@MainActor
final class ShopChatRoomModel: ObservableObject {
    let threadId: Int
    @Published var thread: ShopThread?
    @Published var messages: [ShopChatMessage] = []
    @Published var pending: [ShopPending] = []
    @Published var loading = true
    @Published var error: String?
    @Published var hasMore = false
    @Published var loadingOlder = false
    @Published var toast: String?
    /// Круг Ф: черновик хранится на диске по thread_id (и по пользователю) сутки.
    @Published var input = "" {
        didSet { OrderChatDraft.save(thread: draftKey, input); pace.activity() }
    }
    private var draftKey: String { "shop-\(threadId)" }
    @Published var blockBusy = false
    @Published private(set) var scrollTick = 0

    private var started = false
    private var polling = false
    /// Круг Ц: ритм опроса (см. ChatPollPace).
    private var pace = ChatPollPace()
    private var pollAgain = false
    private var readBusy = false
    private var pumping = false
    /// Последний id, полученный историей/опросом (ответ отправки не в счёт): опрос идёт от него,
    /// иначе сообщение собеседника, пришедшее до нашей отправки, пропадёт.
    private var syncedUpTo = 0

    init(threadId: Int, initial: ShopThread?) {
        self.threadId = threadId
        self.thread = initial
        self.input = OrderChatDraft.load(thread: "shop-\(threadId)")
        // Круг Х: недоставленные прошлых заходов (очередь на диске) — пузырями «Не отправлено · Повторить», тот же clientId.
        self.pending = ThreadOutbox.load("shop-\(threadId)").map {
            ShopPending(clientId: $0.clientId, text: $0.text, failed: true, note: "Не отправлено")
        }
    }

    /// Круг Х: черновик — только то, что набрано в поле. Недоставленные живут в ThreadOutbox
    /// (со своим clientId) и в черновик не склеиваются.
    func stashDraft() {
        OrderChatDraft.save(thread: draftKey, input)
    }

    var canWrite: Bool { thread?.canWrite ?? true }

    /// Сообщения сервера + ещё не доставленные — в порядке показа.
    private func merge(_ items: [ShopChatMessage]) {
        guard !items.isEmpty else { return }
        var byId: [Int: ShopChatMessage] = [:]
        for m in messages { byId[m.id] = m }
        var grew = false
        for m in items {
            if byId[m.id] == nil { grew = true }
            byId[m.id] = m
        }
        messages = byId.values.sorted { $0.id < $1.id }
        // Свои сообщения, дошедшие до сервера, больше не «отправляются».
        let sent = Set(items.compactMap { $0.mine ? $0.clientId : nil })
        if !sent.isEmpty {
            pending.removeAll { sent.contains($0.clientId) }
            // Круг Х: сервер уже принял (ответ потерялся) — запись очереди на диске не нужна.
            ThreadOutbox.remove(draftKey, clientIds: sent)
        }
        if grew { scrollTick &+= 1 }
    }

    func start() async {
        if started { await poll(); return }
        do {
            let h = try await ShopChatAPI.history(threadId: threadId)
            started = true
            if let t = h.thread { thread = t }
            messages = []
            merge(h.items)
            syncedUpTo = h.items.map { $0.id }.max() ?? 0
            hasMore = h.hasMore
            error = nil
            scrollTick &+= 1
            await markReadIfNeeded()
        } catch is CancellationError {
        } catch {
            self.error = ShopChatAPI.message(error)
        }
        loading = false
    }

    func reload() async {
        loading = true
        started = false
        await start()
    }

    func noteActivity() { pace.activity() }

    /// Круг Ц: ждём до следующего планового опроса; ритм пересматривается каждую секунду (ввод/push сокращают паузу).
    func waitNextPoll() async {
        let began = Date()
        while !Task.isCancelled, Date().timeIntervalSince(began) < pace.delay {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// Новые сообщения (after_id). Пока есть мои непрочитанные — перечитываем последнюю страницу, чтобы обновить «прочитано».
    func poll(requeue: Bool = true) async {
        // Push/событие пришло во время идущего опроса — после него опрашиваем ещё раз.
        // Плановый тик цикла экрана (requeue: false) при идущем опросе просто пропускается.
        if polling { if requeue { pollAgain = true }; return }
        polling = true
        defer { polling = false }
        // Первая загрузка не удалась — опрос повторяет её, чат не замерзает.
        if !started {
            await start()
            return
        }
        repeat {
            pollAgain = false
            await pollOnceBody()
        } while pollAgain && !Task.isCancelled
    }

    private func pollOnceBody() async {
        let topBefore = messages.last?.id
        do {
            var after = syncedUpTo
            var rounds = 0
            while rounds < 5 {
                rounds += 1
                let h = try await ShopChatAPI.history(threadId: threadId, afterId: after)
                if let t = h.thread { thread = t }
                merge(h.items)
                let top = h.items.map { $0.id }.max() ?? after
                if top > syncedUpTo { syncedUpTo = top }
                if !h.hasMore || top <= after { break }
                after = top
            }
            // Мои непрочитанные — перечитываем последнюю страницу, чтобы обновить «прочитано».
            if messages.contains(where: { $0.mine && !$0.read }) {
                let h = try await ShopChatAPI.history(threadId: threadId)
                if let t = h.thread { thread = t }
                merge(h.items)
                // Круг Т (city №5): сервер отмечает прочитанным всё разом — старые свои (выше первой страницы)
                // тоже прочитаны; иначе условие выше не гаснет и опрос лишний раз дёргает сервер каждые 5 с.
                if let topRead = h.items.filter({ $0.mine && $0.read }).map({ $0.id }).max() {
                    for i in messages.indices where messages[i].mine && !messages[i].read && messages[i].id <= topRead {
                        messages[i].read = true
                    }
                }
            }
            await markReadIfNeeded()
            if messages.last?.id != topBefore { pace.activity() } else { pace.succeeded() }
        } catch {
            // Опрос тихий: сеть вернётся — подхватим. Круг Ц: на ошибке пауза растёт (до 60 с).
            pace.failed()
        }
    }

    func loadOlder() async {
        guard hasMore, !loadingOlder, let first = messages.first?.id else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            let h = try await ShopChatAPI.history(threadId: threadId, beforeId: first)
            merge(h.items)
            hasMore = h.hasMore
        } catch is CancellationError {
        } catch {
            toast = ShopChatAPI.message(error)
        }
    }

    private func markReadIfNeeded() async {
        let incoming = messages.contains { !$0.mine && !$0.read }
        guard incoming || (thread?.unread ?? 0) > 0, !readBusy else { return }
        readBusy = true
        defer { readBusy = false }
        do {
            try await ShopChatAPI.markRead(threadId: threadId)
            for i in messages.indices where !messages[i].mine { messages[i].read = true }
            thread?.unread = 0
            await ShopChatFeature.shared.refreshUnread()
        } catch {
            // Повторим при следующем опросе.
        }
    }

    // MARK: Отправка

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canWrite else { return }
        if text.count > 2000 { toast = "Сообщение не длиннее 2000 знаков"; return }
        let p = ShopPending(clientId: UUID().uuidString.lowercased(), text: text)
        // Круг Х: сначала на диск (с clientId), потом очищаем поле и идём в сеть.
        ThreadOutbox.add(draftKey, clientId: p.clientId, text: text)
        input = ""
        // Старые неотправленные встают в очередь раньше нового (как «Повторить»).
        for i in pending.indices where pending[i].failed {
            pending[i].failed = false
            pending[i].note = nil
        }
        pending.append(p)
        scrollTick &+= 1
        Task { @MainActor in await self.pump() }
    }

    /// Круг Х: «Убрать» — недоставленное снимается из ленты и из очереди на диске.
    func discard(_ clientId: String) {
        pending.removeAll { $0.clientId == clientId && $0.failed }
        ThreadOutbox.remove(draftKey, clientId: clientId)
    }

    /// «Повторить»: все не доставленные (в прежнем порядке) снова встают в очередь, ключи те же.
    func retry(_ clientId: String) {
        for i in pending.indices where pending[i].failed {
            pending[i].failed = false
            pending[i].note = nil
        }
        Task { @MainActor in await self.pump() }
    }

    private enum Outcome { case sent, rejected, stop, closed }

    /// Последовательная очередь: следующее сообщение уходит только после ответа на предыдущее.
    /// Сетевой сбой останавливает очередь — остальные помечаются «не отправлено» и ждут «Повторить» (порядок сохраняется).
    private func pump() async {
        guard !pumping else { return }
        pumping = true
        defer { pumping = false }
        var rejected: [String] = []
        while let p = pending.first(where: { !$0.failed }) {
            let o = await deliver(p)
            if o == .rejected { rejected.append(p.text) }
            if o == .closed {
                // Переписка закрыта: остальные сообщения очереди тоже не уйдут — остаются в ленте с причиной.
                let note = "Не отправлено: \(ShopChatText.closedText(thread?.closedReason))"
                for i in pending.indices where !pending[i].failed {
                    pending[i].failed = true
                    pending[i].note = note
                }
                break
            }
            if o == .stop {
                for i in pending.indices where !pending[i].failed {
                    pending[i].failed = true
                    pending[i].note = "Не отправлено"
                }
                break
            }
        }
        if !rejected.isEmpty {
            let back = rejected.joined(separator: "\n")
            input = input.isEmpty ? back : "\(back)\n\(input)"
        }
    }

    private func setPending(_ cid: String, failed: Bool, note: String?) {
        guard let i = pending.firstIndex(where: { $0.clientId == cid }) else { return }
        pending[i].failed = failed
        pending[i].note = note
    }

    private func deliver(_ p: ShopPending) async -> Outcome {
        let cid = p.clientId
        setPending(cid, failed: false, note: nil)
        do {
            let r = try await ShopChatAPI.send(threadId: threadId, text: p.text, clientId: cid)
            pending.removeAll { $0.clientId == cid }
            ThreadOutbox.remove(draftKey, clientId: cid)
            if let m = r.message { merge([m]) }
            if let t = r.thread { thread = t }
            return .sent
        } catch is CancellationError {
            setPending(cid, failed: true, note: nil)
            return .stop
        } catch {
            return failed(cid, error: error)
        }
    }

    private func failed(_ cid: String, error: Error) -> Outcome {
        guard let e = error as? CityError else {
            setPending(cid, failed: true, note: ShopChatAPI.message(error))
            return .stop
        }
        // Нет связи, 5xx, лимит частоты — остаётся в чате с кнопкой «повторить» (тот же client_id).
        if e.isNetworkFailure || e.status >= 500 || e.status == 0 || e.code == "rate_limited" {
            setPending(cid, failed: true, note: e.message)
            return .stop
        }
        // Остальное (ссылки, мат, закрыто, блок) — сообщение не ушло: текст вернётся в поле (pump), причина — тостом.
        toast = e.message
        if e.code == "thread_closed" || e.code == "blocked" || e.code == "blocked_by_me" {
            let reason = CityJSON.optStr(e.details["closed_reason"]) ?? e.code
            thread?.canWrite = false
            thread?.closedReason = reason
            thread?.closed = e.code == "thread_closed"
            setPending(cid, failed: true, note: "Не отправлено: \(ShopChatText.closedText(reason))")
            Task { @MainActor in await self.poll() }
            return .closed
        }
        pending.removeAll { $0.clientId == cid }
        ThreadOutbox.remove(draftKey, clientId: cid)   // Круг Х: окончательный отказ — сообщение не создано
        return .rejected
    }

    // MARK: Блок и жалоба

    func toggleBlock() async {
        guard let t = thread, !blockBusy else { return }
        blockBusy = true
        defer { blockBusy = false }
        let on = !t.blockedByMe
        do {
            let r = try await ShopChatAPI.block(threadId: threadId, on: on)
            thread?.blockedByMe = r.blockedByMe
            thread?.canWrite = r.canWrite
            if r.blockedByMe {
                thread?.closedReason = "blocked_by_me"
            } else if thread?.closedReason == "blocked_by_me" {
                thread?.closedReason = nil
            }
            toast = r.blockedByMe ? "Заведение заблокировано" : "Заведение разблокировано"
            await poll()
        } catch is CancellationError {
        } catch {
            toast = ShopChatAPI.message(error)
        }
    }

    func report(_ reason: String) async {
        do {
            try await ShopChatAPI.report(threadId: threadId, reason: reason)
            toast = "Жалоба отправлена, спасибо"
        } catch is CancellationError {
        } catch {
            toast = ShopChatAPI.message(error)
        }
    }
}

struct ShopChatRoomView: View {
    @StateObject private var vm: ShopChatRoomModel
    @ObservedObject private var session = Session.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var showReport = false
    @State private var showBlockConfirm = false
    @State private var showShop = false
    @FocusState private var inputFocused: Bool

    init(threadId: Int, initial: ShopThread?) {
        _vm = StateObject(wrappedValue: ShopChatRoomModel(threadId: threadId, initial: initial))
    }

    var body: some View {
        VStack(spacing: 0) {
            messagesArea
            bottomBar
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle(vm.thread?.title ?? "Сообщения")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { titleView }
            ToolbarItem(placement: .navigationBarTrailing) { menu }
        }
        .onAppear { ShopChatLive.openThreadId = vm.threadId }
        .onDisappear {
            if ShopChatLive.openThreadId == vm.threadId { ShopChatLive.openThreadId = nil }
            vm.stashDraft()
            Task { await ShopChatFeature.shared.refreshUnread() }
        }
        .task(id: "\(scenePhase == .active)|\(session.isLoggedIn)") {
            guard scenePhase == .active, session.isLoggedIn else { return }
            await vm.start()
            vm.noteActivity()   // Круг Ц: возврат на экран/в приложение — снова 5 с
            while !Task.isCancelled {
                await vm.waitNextPoll()
                if Task.isCancelled { break }
                await vm.poll(requeue: false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .ymShopChatPushed)) { n in
            if (n.object as? Int) == vm.threadId { vm.noteActivity(); Task { await vm.poll() } }
        }
        .navigationDestination(isPresented: $showShop) {
            if let slug = vm.thread?.shopSlug, !slug.isEmpty { OrgView(shopSlug: slug) }
        }
        .confirmationDialog("Пожаловаться", isPresented: $showReport, titleVisibility: .visible) {
            ForEach(ShopChatText.reportReasons, id: \.0) { value, label in
                Button(label) { Task { await vm.report(value) } }
            }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Заблокировать заведение?", isPresented: $showBlockConfirm) {
            Button("Заблокировать", role: .destructive) { Task { await vm.toggleBlock() } }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Вы не сможете переписываться с заведением, пока не разблокируете его.")
        }
        .overlay(alignment: .bottom) {
            if let t = vm.toast {
                Text(t)
                    .font(YMFont.caption).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(YMColor.text.opacity(0.9), in: Capsule())
                    .padding(.bottom, 80)
                    .task(id: t) {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        if !Task.isCancelled { vm.toast = nil }
                    }
            }
        }
    }

    /// Заголовок — название заведения; нажатие открывает карточку заведения.
    @ViewBuilder private var titleView: some View {
        let name = vm.thread?.title ?? "Сообщения"
        let slug = vm.thread?.shopSlug ?? ""
        if slug.isEmpty {
            Text(name).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(1)
        } else {
            Button { showShop = true } label: {
                Text(name).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Открыть карточку заведения")
        }
    }

    private var menu: some View {
        Menu {
            if let t = vm.thread, !t.closed {
                if t.blockedByMe {
                    Button { Task { await vm.toggleBlock() } } label: { Label("Разблокировать", systemImage: "hand.raised.slash") }
                } else {
                    Button(role: .destructive) { showBlockConfirm = true } label: { Label("Заблокировать", systemImage: "hand.raised") }
                }
            }
            Button { showReport = true } label: { Label("Пожаловаться", systemImage: "flag") }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Ещё")
    }

    // MARK: Сообщения

    @ViewBuilder private var messagesArea: some View {
        if vm.loading && vm.messages.isEmpty {
            ProgressView().tint(YMColor.accent).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let e = vm.error, vm.messages.isEmpty, vm.thread == nil || vm.pending.isEmpty {
            ErrorRetryView(message: e) { Task { await vm.reload() } }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: YMSpace.sm) {
                        if vm.hasMore {
                            Button { Task { await vm.loadOlder() } } label: {
                                if vm.loadingOlder { ProgressView() }
                                else { Text("Показать ранее").font(YMFont.callout).foregroundStyle(YMColor.accent) }
                            }
                            .padding(.vertical, YMSpace.sm)
                        }
                        if vm.messages.isEmpty && vm.pending.isEmpty {
                            Text("Сообщений пока нет. Напишите первым.")
                                .font(YMFont.callout).foregroundStyle(YMColor.muted)
                                .padding(.top, YMSpace.xxl)
                        }
                        ForEach(vm.messages) { m in bubble(m) }
                        ForEach(vm.pending) { p in pendingBubble(p) }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.vertical, YMSpace.md)
                }
                .onChange(of: vm.scrollTick) { _ in
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private func bubble(_ m: ShopChatMessage) -> some View {
        HStack {
            if m.mine { Spacer(minLength: 48) }
            VStack(alignment: m.mine ? .trailing : .leading, spacing: 2) {
                Text(m.text)
                    .font(YMFont.body)
                    .foregroundStyle(m.mine ? YMColor.onAccent : YMColor.text)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(m.mine ? YMColor.accent : YMColor.surface2,
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                Text(stamp(m)).font(YMFont.caption2).foregroundStyle(YMColor.muted)
            }
            if !m.mine { Spacer(minLength: 48) }
        }
    }

    private func stamp(_ m: ShopChatMessage) -> String {
        let when = DateFmt.short(m.createdAt)
        if m.mine { return m.read ? "\(when) · прочитано" : when }
        return when
    }

    private func pendingBubble(_ p: ShopPending) -> some View {
        HStack {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 2) {
                Text(p.text)
                    .font(YMFont.body).foregroundStyle(YMColor.onAccent)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(YMColor.accent.opacity(p.failed ? 0.45 : 0.7),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                if p.failed && !vm.canWrite {
                    Text(p.note ?? "Не отправлено")
                        .font(YMFont.caption2).foregroundStyle(YMColor.statusCancel)
                        .multilineTextAlignment(.trailing)
                } else if p.failed {
                    HStack(spacing: 12) {
                        Button { vm.discard(p.clientId) } label: {
                            Text("Убрать").font(YMFont.caption2).foregroundStyle(YMColor.muted)
                        }
                        Button { vm.retry(p.clientId) } label: {
                            Text(p.note.map { "\($0). Повторить" } ?? "Не отправлено. Повторить")
                                .font(YMFont.caption2).foregroundStyle(YMColor.statusCancel)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                } else {
                    Text("Отправляется…").font(YMFont.caption2).foregroundStyle(YMColor.muted)
                }
            }
        }
    }

    // MARK: Ввод

    @ViewBuilder private var bottomBar: some View {
        if vm.thread != nil && !vm.canWrite {
            Text(ShopChatText.closedText(vm.thread?.closedReason))
                .font(YMFont.callout).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(YMSpace.md)
                .background(YMColor.surface)
        } else if vm.error == nil || !vm.messages.isEmpty || vm.thread != nil {
            composer
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: YMSpace.sm) {
            TextField("Сообщение", text: $vm.input, axis: .vertical)
                .lineLimit(1...5)
                .focused($inputFocused)
                .font(YMFont.body).foregroundStyle(YMColor.text)
                .padding(.horizontal, YMSpace.md).padding(.vertical, 10)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Button { vm.send() } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(canSend ? YMColor.accent : YMColor.muted)
            }
            .disabled(!canSend)
            .accessibilityLabel("Отправить")
        }
        .padding(.horizontal, YMSpace.md)
        .padding(.vertical, YMSpace.sm)
        .background(YMColor.surface)
    }

    private var canSend: Bool {
        !vm.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
