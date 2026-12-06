//
//  AdChatViews.swift — «Сообщения по объявлениям» и переписка с автором (круг И)
//
//  Вход: карточка объявления «Написать автору»; Профиль → «Сообщения по объявлениям»; «Объявления» → значок конверта.
//  Переписка: опрос раз в ~5 с, пока экран открыт и приложение активно; отправка с client_id (повтор после
//  обрыва — с тем же ключом, сервер вернёт то же сообщение); «закрытая» переписка — только чтение.
//

import SwiftUI

extension Notification.Name {
    /// Push type=ad_message: открытая переписка перечитывается сразу (object — thread_id, Int).
    static let ymAdChatPushed = Notification.Name("ym.adChatPushed")
}

/// Какая переписка сейчас на экране (push по ней не кладёт второй экран).
enum AdChatLive {
    static var openThreadId: Int?
}

// MARK: - Список диалогов

@MainActor
final class AdThreadsModel: ObservableObject {
    @Published var items: [AdThread] = []
    @Published var loading = true
    @Published var loadingMore = false
    @Published var error: String?
    @Published var role = "all"
    private var page = 1
    private var pages = 1
    private var gen = 0

    func reload() async {
        gen &+= 1
        let my = gen
        do {
            let r = try await AdChatAPI.threads(role: role, page: 1)
            guard my == gen else { return }
            items = r.items
            page = r.page
            pages = r.pages
            error = nil
        } catch is CancellationError {
        } catch {
            guard my == gen else { return }
            self.error = AdChatAPI.message(error)
        }
        if my == gen { loading = false }
        await AdChatFeature.shared.refreshUnread()
    }

    func setRole(_ r: String) async {
        guard r != role else { return }
        role = r
        items = []
        loading = true
        await reload()
    }

    func loadMoreIfNeeded(_ t: AdThread) async {
        guard t.id == items.last?.id, page < pages, !loadingMore, !loading else { return }
        loadingMore = true
        defer { loadingMore = false }
        let my = gen
        do {
            let r = try await AdChatAPI.threads(role: role, page: page + 1)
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

struct AdThreadsListView: View {
    @StateObject private var vm = AdThreadsModel()
    @ObservedObject private var session = Session.shared
    @ObservedObject private var feature = AdChatFeature.shared
    @Environment(\.scenePhase) private var scenePhase

    private let roles: [(String, String)] = [("all", "Все"), ("buyer", "Я покупаю"), ("seller", "Я продаю")]

    var body: some View {
        VStack(spacing: 0) {
            if session.isLoggedIn && feature.available {
                Picker("Показать", selection: Binding(get: { vm.role }, set: { r in Task { await vm.setRole(r) } })) {
                    ForEach(roles, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, YMSpace.xl)
                .padding(.vertical, YMSpace.sm)
            }
            content
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Сообщения по объявлениям")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(session.isLoggedIn)|\(scenePhase == .active)") {
            guard session.isLoggedIn, scenePhase == .active else { return }
            await vm.reload()
        }
    }

    @ViewBuilder private var content: some View {
        if !session.isLoggedIn {
            stateText("Войдите, чтобы увидеть сообщения по объявлениям")
        } else if !feature.available {
            stateText("Сообщения по объявлениям сейчас недоступны")
        } else if vm.loading {
            ProgressView().tint(YMColor.accent).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let e = vm.error, vm.items.isEmpty {
            ErrorRetryView(message: e) { Task { vm.loading = true; await vm.reload() } }
        } else if vm.items.isEmpty {
            stateText("Нажмите «Написать автору» в объявлении — и переписка появится здесь.")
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
                        AdChatRoomView(threadId: t.id, initial: t)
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

    private func row(_ t: AdThread) -> some View {
        HStack(alignment: .top, spacing: YMSpace.md) {
            ZStack {
                Rectangle().fill(YMColor.surface2)
                if let u = API.imageURL(t.adPhoto) {
                    CachedAsyncImage(url: u, maxPixel: 200) { phase in
                        if let img = phase.image { img.resizable().aspectRatio(contentMode: .fill) }
                        else { Image(systemName: "photo").foregroundStyle(YMColor.muted) }
                    }
                } else {
                    Image(systemName: "photo").foregroundStyle(YMColor.muted)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(t.peerTitle).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(DateFmt.listTime(t.lastAt ?? t.createdAt)).font(YMFont.caption2).foregroundStyle(YMColor.muted)
                }
                Text(t.adTitle).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(1)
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

    private func preview(_ t: AdThread) -> String {
        guard let s = t.lastText, !s.isEmpty else {
            return t.closed ? AdChatText.closedText(t.closedReason) : "Сообщений пока нет"
        }
        return t.lastMine ? "Вы: \(s)" : s
    }
}

// MARK: - Переписка

struct AdPending: Identifiable, Equatable {
    let clientId: String
    let text: String
    var failed = false
    var note: String?
    var id: String { clientId }
}

@MainActor
final class AdChatRoomModel: ObservableObject {
    let threadId: Int
    @Published var thread: AdThread?
    @Published var messages: [AdChatMessage] = []
    @Published var pending: [AdPending] = []
    @Published var loading = true
    @Published var error: String?
    @Published var hasMore = false
    @Published var loadingOlder = false
    @Published var toast: String?
    /// Круг Ф: черновик хранится на диске по thread_id (и по пользователю) сутки.
    @Published var input = "" {
        didSet { OrderChatDraft.save(thread: draftKey, input); pace.activity() }
    }
    private var draftKey: String { "ad-\(threadId)" }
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

    init(threadId: Int, initial: AdThread?) {
        self.threadId = threadId
        self.thread = initial
        self.input = OrderChatDraft.load(thread: "ad-\(threadId)")
        // Круг Х: недоставленные прошлых заходов (очередь на диске) — пузырями «Не отправлено · Повторить», тот же clientId.
        self.pending = ThreadOutbox.load("ad-\(threadId)").map {
            AdPending(clientId: $0.clientId, text: $0.text, failed: true, note: "Не отправлено")
        }
    }

    /// Круг Х: черновик — только то, что набрано в поле. Недоставленные живут в ThreadOutbox
    /// (со своим clientId) и в черновик не склеиваются.
    func stashDraft() {
        OrderChatDraft.save(thread: draftKey, input)
    }

    var canWrite: Bool { thread?.canWrite ?? true }

    /// Сообщения сервера + ещё не доставленные — в порядке показа.
    private func merge(_ items: [AdChatMessage]) {
        guard !items.isEmpty else { return }
        var byId: [Int: AdChatMessage] = [:]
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
            let h = try await AdChatAPI.history(threadId: threadId)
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
            self.error = AdChatAPI.message(error)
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
        // Круг Л: push/событие пришло во время идущего опроса — после него опрашиваем ещё раз.
        // Плановый тик цикла экрана (requeue: false) при идущем опросе просто пропускается.
        if polling { if requeue { pollAgain = true }; return }
        polling = true
        defer { polling = false }
        // Круг Л: первая загрузка не удалась — опрос повторяет её, чат не замерзает.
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
                let h = try await AdChatAPI.history(threadId: threadId, afterId: after)
                if let t = h.thread { thread = t }
                merge(h.items)
                let top = h.items.map { $0.id }.max() ?? after
                if top > syncedUpTo { syncedUpTo = top }
                if !h.hasMore || top <= after { break }
                after = top
            }
            // Мои непрочитанные — перечитываем последнюю страницу, чтобы обновить «прочитано».
            if messages.contains(where: { $0.mine && !$0.read }) {
                let h = try await AdChatAPI.history(threadId: threadId)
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
            let h = try await AdChatAPI.history(threadId: threadId, beforeId: first)
            merge(h.items)
            hasMore = h.hasMore
        } catch is CancellationError {
        } catch {
            toast = AdChatAPI.message(error)
        }
    }

    private func markReadIfNeeded() async {
        let incoming = messages.contains { !$0.mine && !$0.read }
        guard incoming || (thread?.unread ?? 0) > 0, !readBusy else { return }
        readBusy = true
        defer { readBusy = false }
        do {
            try await AdChatAPI.markRead(threadId: threadId)
            for i in messages.indices where !messages[i].mine { messages[i].read = true }
            thread?.unread = 0
            await AdChatFeature.shared.refreshUnread()
        } catch {
            // Повторим при следующем опросе.
        }
    }

    // MARK: Отправка

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, canWrite else { return }
        if text.count > 2000 { toast = "Сообщение не длиннее 2000 знаков"; return }
        let p = AdPending(clientId: UUID().uuidString.lowercased(), text: text)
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
                let note = "Не отправлено: \(AdChatText.closedText(thread?.closedReason))"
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
            input = input.isEmpty ? back : back + "\n" + input
        }
    }

    private func setPending(_ cid: String, failed: Bool, note: String?) {
        guard let i = pending.firstIndex(where: { $0.clientId == cid }) else { return }
        pending[i].failed = failed
        pending[i].note = note
    }

    private func deliver(_ p: AdPending) async -> Outcome {
        let cid = p.clientId
        setPending(cid, failed: false, note: nil)
        do {
            let r = try await AdChatAPI.send(threadId: threadId, text: p.text, clientId: cid)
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
            setPending(cid, failed: true, note: AdChatAPI.message(error))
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
            setPending(cid, failed: true, note: "Не отправлено: \(AdChatText.closedText(reason))")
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
            let r = try await AdChatAPI.block(threadId: threadId, on: on)
            thread?.blockedByMe = r.blockedByMe
            thread?.canWrite = r.canWrite
            if r.blockedByMe {
                thread?.closedReason = "blocked_by_me"
            } else if thread?.closedReason == "blocked_by_me" {
                thread?.closedReason = nil
            }
            toast = r.blockedByMe ? "Пользователь заблокирован" : "Пользователь разблокирован"
            await poll()
        } catch is CancellationError {
        } catch {
            toast = AdChatAPI.message(error)
        }
    }

    func report(_ reason: String) async {
        do {
            try await AdChatAPI.report(threadId: threadId, reason: reason)
            toast = "Жалоба отправлена, спасибо"
        } catch is CancellationError {
        } catch {
            toast = AdChatAPI.message(error)
        }
    }
}

struct AdChatRoomView: View {
    @StateObject private var vm: AdChatRoomModel
    @ObservedObject private var session = Session.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var showReport = false
    @State private var showBlockConfirm = false
    @State private var showAd = false
    @FocusState private var inputFocused: Bool

    init(threadId: Int, initial: AdThread?) {
        _vm = StateObject(wrappedValue: AdChatRoomModel(threadId: threadId, initial: initial))
    }

    var body: some View {
        VStack(spacing: 0) {
            adStrip
            messagesArea
            bottomBar
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle(vm.thread?.peerTitle ?? "Сообщения")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .navigationBarTrailing) { menu } }
        .onAppear { AdChatLive.openThreadId = vm.threadId }
        .onDisappear {
            if AdChatLive.openThreadId == vm.threadId { AdChatLive.openThreadId = nil }
            vm.stashDraft()
            Task { await AdChatFeature.shared.refreshUnread() }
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
        .onReceive(NotificationCenter.default.publisher(for: .ymAdChatPushed)) { n in
            if (n.object as? Int) == vm.threadId { vm.noteActivity(); Task { await vm.poll() } }
        }
        .navigationDestination(isPresented: $showAd) {
            if let id = vm.thread?.adId, id > 0 { AdDetailView(adId: id) }
        }
        .confirmationDialog("Пожаловаться", isPresented: $showReport, titleVisibility: .visible) {
            ForEach(AdChatText.reportReasons, id: \.0) { value, label in
                Button(label) { Task { await vm.report(value) } }
            }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Заблокировать собеседника?", isPresented: $showBlockConfirm) {
            Button("Заблокировать", role: .destructive) { Task { await vm.toggleBlock() } }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Он больше не сможет вам писать, в том числе по другим вашим объявлениям.")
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

    private var menu: some View {
        Menu {
            if let t = vm.thread, !t.adIsGone {
                Button { showAd = true } label: { Label("Открыть объявление", systemImage: "doc.text") }
            }
            if let t = vm.thread {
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

    // MARK: Шапка с объявлением

    @ViewBuilder private var adStrip: some View {
        if let t = vm.thread, !t.adTitle.isEmpty {
            Button { if !t.adIsGone { showAd = true } } label: {
                HStack(spacing: YMSpace.md) {
                    ZStack {
                        Rectangle().fill(YMColor.surface2)
                        if let u = API.imageURL(t.adPhoto) {
                            CachedAsyncImage(url: u, maxPixel: 120) { phase in
                                if let img = phase.image { img.resizable().aspectRatio(contentMode: .fill) }
                                else { Image(systemName: "photo").foregroundStyle(YMColor.muted) }
                            }
                        } else {
                            Image(systemName: "photo").foregroundStyle(YMColor.muted)
                        }
                    }
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(t.adTitle).font(YMFont.callout).foregroundStyle(YMColor.text).lineLimit(1)
                        if let p = t.adPrice { Text(p).font(YMFont.caption).foregroundStyle(YMColor.muted) }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, YMSpace.xl)
                .padding(.vertical, YMSpace.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(YMColor.surface)
            }
            .buttonStyle(.plain)
        }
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

    private func bubble(_ m: AdChatMessage) -> some View {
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

    private func stamp(_ m: AdChatMessage) -> String {
        let when = DateFmt.short(m.createdAt)
        if m.mine { return m.read ? "\(when) · прочитано" : when }
        return when
    }

    private func pendingBubble(_ p: AdPending) -> some View {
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
            Text(AdChatText.closedText(vm.thread?.closedReason))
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

// MARK: - Круг Ц: адаптивный ритм опроса переписки

/// 5 с после активности (своё/чужое сообщение, ввод, push, возврат), затем плавно до 30 с;
/// при ошибках — экспоненциальная пауза 10/20/40/60 с; любая активность или успех сбрасывает на 5 с.
struct ChatPollPace {
    private(set) var lastActivity = Date()
    private(set) var failures = 0

    mutating func activity() { lastActivity = Date(); failures = 0 }
    mutating func succeeded() { failures = 0 }
    mutating func failed() { failures = Swift.min(failures + 1, 4) }

    var delay: TimeInterval {
        if failures > 0 { return Swift.min(5.0 * pow(2.0, Double(failures)), 60.0) }
        let idle = Date().timeIntervalSince(lastActivity)
        if idle <= 30 { return 5 }
        return Swift.min(30.0, 5.0 + (idle - 30) / 6.0)
    }
}
