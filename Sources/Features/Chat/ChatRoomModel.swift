import SwiftUI

// «Чат города» (А5459): состояние одной комнаты — история, опрос updates, отправка, правки, чтение.
// Сеть — ChatAPI; чистая логика (upsert, разделитель «Новые») — ChatLogic в Net/ChatModels.swift.

extension Notification.Name {
    /// Push chat_reply, когда эта комната уже открыта: объект — id сообщения.
    static let ymChatPushed = Notification.Name("ym.chatPushed")
}

/// Какая комната сейчас на экране (push по ней не кладёт второй экран).
/// Читается из willPresent / обработчика тапа (не только с главного потока), поэтому под замком.
enum ChatLive {
    private static let lock = NSLock()
    private static var current: Int?
    static var roomId: Int? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}

/// Своё сообщение, ещё не подтверждённое сервером.
struct ChatOutgoing: Identifiable, Hashable {
    enum Phase: Hashable { case sending, failed, waitingRules }
    let clientId: String
    var text: String
    var replyToId: Int?
    var replyAuthor: String?
    var state: Phase = .sending
    var id: String { clientId }
}

/// Просьба прокрутить: token нужен, чтобы тот же id можно было запросить снова.
struct ChatScroll: Equatable {
    var id: String
    var anchor: UnitPoint
    var animated: Bool
    var token: Int
}

enum ChatRoomSheet: Identifiable {
    case rules
    case report(Int)

    var id: String {
        switch self {
        case .rules: return "rules"
        case .report(let mid): return "report\(mid)"
        }
    }
}

@MainActor
final class ChatRoomModel: ObservableObject {
    let roomId: Int
    private(set) var cityId: Int?

    @Published var room: ChatRoom
    @Published var overview: ChatOverview?
    @Published var messages: [CityChatMessage] = []
    @Published var outbox: [ChatOutgoing] = []
    @Published var hasMore = false
    @Published var loading = true
    @Published var loadingOlder = false
    @Published var error: String?
    @Published var fatal: String?
    @Published var online = 0
    @Published var dividerId: Int?
    @Published var draft = ""
    @Published var replyTo: CityChatMessage?
    @Published var editing: CityChatMessage?
    @Published var cooldown = 0
    @Published var toast: String?
    @Published var sheet: ChatRoomSheet?
    @Published var scrollTo: ChatScroll?
    @Published var newBelow = 0
    @Published var atBottom = true
    @Published var olderEnabled = false
    @Published var deleteTarget: CityChatMessage?
    @Published var blockTarget: CityChatMessage?

    private(set) var started = false
    private var cursor = 0
    private var pollMs = 3000
    private var polling = false
    private var lastReadSent = 0
    private var readTask: Task<Void, Never>?
    private var cooldownTask: Task<Void, Never>?
    private var scrollToken = 0
    private var overviewAt = Date()
    private let focusId: Int?
    private var focusDone = false

    init(roomId: Int, room: ChatRoom?, overview: ChatOverview?, cityId: Int?, focusMessageId: Int?) {
        self.roomId = roomId
        var r = room ?? ChatRoom()
        if room == nil { r.id = roomId; r.title = "Чат" }
        self.room = r
        self.overview = overview
        self.cityId = (overview?.cityId ?? 0) > 0 ? overview?.cityId : cityId
        self.online = r.online
        self.focusId = (focusMessageId ?? 0) > 0 ? focusMessageId : nil
        if let o = overview { pollMs = o.activePollMs }
    }

    // MARK: Производные

    var me: ChatMe { overview?.me ?? ChatMe() }
    var limits: ChatLimits { overview?.limits ?? ChatLimits() }
    var isAdmin: Bool { me.isAdmin }

    /// Что показать вместо поля ввода (nil — поле доступно).
    var composerBlockText: String? {
        guard overview != nil else { return "Загрузка…" }
        if room.readOnly && !isAdmin { return "Только объявления" }
        // rules_not_accepted — не запрет: отправка откроет окно правил (как на Android).
        if !me.canWrite && me.code != "rules_not_accepted" {
            let r = me.reason ?? ""
            return r.isEmpty ? "Писать в чат сейчас нельзя" : r
        }
        return nil
    }

    func fromAuthor(_ id: Int?) -> Bool {
        guard let i = id else { return false }
        return messages.contains(where: { $0.author.id == i })
    }

    // MARK: Загрузка

    private func apply(_ o: ChatOverview) {
        overview = o
        if o.cityId > 0 { cityId = o.cityId }
        if o.activePollMs > 0 && pollMs < 1500 { pollMs = o.activePollMs }
        if let r = o.rooms.first(where: { $0.id == roomId }) {
            room = r
            online = r.online
        }
        overviewAt = Date()
    }

    /// Первая загрузка: правила/лимиты (если не переданы), затем история.
    func start() async {
        loading = true
        error = nil
        do {
            if overview == nil {
                apply(try await ChatAPI.overview(cityId: cityId))
            } else if let o = overview {
                apply(o)
            }
            let h = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0)
            messages = ChatLogic.upsert([], h.messages)
            cursor = h.cursor
            hasMore = h.hasMore
            lastReadSent = h.lastReadId
            dividerId = ChatLogic.firstNewId(messages, lastReadId: h.lastReadId)
            started = true
            loading = false
            await initialScroll()
        } catch is CancellationError {
            return
        } catch let e as CityError {
            loading = false
            if e.isFeatureDisabled || e.code == "room_not_found" || e.needsLogin { fatal = e.message } else { error = e.message }
        } catch {
            loading = false
            self.error = CityAPI.message(error)
        }
    }

    private func initialScroll() async {
        if let f = focusId, !focusDone {
            focusDone = true
            await focus(f)
        } else if let d = dividerId {
            requestScroll("m\(d)", anchor: .top, animated: false, delay: 0.15)
        } else {
            requestScroll("bottom", anchor: .bottom, animated: false, delay: 0.15)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.olderEnabled = true }
    }

    func requestScroll(_ id: String, anchor: UnitPoint, animated: Bool, delay: Double = 0.05) {
        scrollToken += 1
        let req = ChatScroll(id: id, anchor: anchor, animated: animated, token: scrollToken)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.scrollTo = req }
    }

    func scrollToBottom(animated: Bool = true) {
        requestScroll("bottom", anchor: .bottom, animated: animated)
    }

    func loadOlder() async {
        guard started, hasMore, !loadingOlder, let first = messages.first?.id else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            let h = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: first)
            // Курсор из страниц истории НЕ берём — только из первой загрузки и updates.
            messages = ChatLogic.upsert(messages, h.messages)
            hasMore = h.hasMore
            requestScroll("m\(first)", anchor: .top, animated: false, delay: 0.02)
        } catch is CancellationError {
            return
        } catch {
            toast = CityAPI.message(error)
        }
    }

    /// Прокрутить к сообщению; если оно старше загруженного — подгрузить несколько страниц.
    func focus(_ id: Int) async {
        var n = 0
        while id > 0 && !messages.contains(where: { $0.id == id }) && hasMore && n < 6 && (messages.first?.id ?? 0) > id {
            await loadOlder()
            n += 1
        }
        if messages.contains(where: { $0.id == id }) {
            requestScroll("m\(id)", anchor: .center, animated: true, delay: 0.1)
        } else {
            requestScroll("bottom", anchor: .bottom, animated: false, delay: 0.1)
        }
    }

    func reloadOverview() async {
        guard let o = try? await ChatAPI.overview(cityId: cityId) else { return }
        apply(o)
    }

    // MARK: Опрос

    /// Живёт, пока задача экрана не отменена (уход с экрана / приложение не на переднем плане).
    func pollLoop() async {
        guard started else { return }
        // fatal (раздел выключен / комнаты нет / нужен вход) — опрос останавливаем: «Повторить» перезапустит.
        while !Task.isCancelled && fatal == nil {
            if Date().timeIntervalSince(overviewAt) > 120 { await reloadOverview() }
            await pollOnce()
            let ms = UInt64(max(1500, pollMs))
            do { try await Task.sleep(nanoseconds: ms * 1_000_000) } catch { return }
        }
    }

    func pollOnce() async {
        guard started, !polling else { return }
        polling = true
        defer { polling = false }
        do {
            let u = try await ChatAPI.updates(roomId: roomId, cityId: cityId, cursor: cursor)
            cursor = max(cursor, u.cursor)
            if u.pollMs > 0 { pollMs = u.pollMs }
            online = u.online
            merge(u.messages)
        } catch is CancellationError {
            return
        } catch let e as CityError {
            if e.isFeatureDisabled || e.code == "room_not_found" || e.needsLogin { fatal = e.message }
        } catch {
            // Сеть мигнула — следующий круг опроса повторит с тем же курсором.
        }
    }

    private func merge(_ incoming: [CityChatMessage]) {
        guard !incoming.isEmpty else { return }
        let was = atBottom
        let oldIds = Set(messages.map { $0.id })
        let before = messages
        let more = hasMore
        messages = ChatLogic.upsertLive(before, incoming, hasMore: more)
        let fresh = incoming.filter {
            !oldIds.contains($0.id) && !$0.isGone && !$0.mine
                && !ChatLogic.isStaleOutsideWindow(before, $0, hasMore: more)
        }
        if was {
            if !fresh.isEmpty { scrollToBottom() }
        } else if !fresh.isEmpty {
            newBelow += fresh.count
        }
        if let p = room.pinned, let upd = incoming.first(where: { $0.id == p.id }) {
            if upd.isGone { room.pinned = nil } else { room.pinned = upd }
        }
    }

    /// «Удалить у себя» для своего не прошедшего проверку сообщения: локально, без запроса.
    func dropLocal(_ m: CityChatMessage) {
        messages.removeAll { $0.id == m.id }
    }

    // MARK: Чтение

    /// Последнее сообщение видно: через ~1 с отметить прочитанным, только если last_id вырос.
    func noteVisible() {
        guard started, atBottom, let last = messages.last(where: { !$0.isRejectedMine })?.id, last > lastReadSent else { return }
        readTask?.cancel()
        readTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            await self?.sendRead(last)
        }
    }

    private func sendRead(_ last: Int) async {
        guard atBottom, last > lastReadSent else { return }
        if let unread = try? await ChatAPI.markRead(roomId: roomId, cityId: cityId, lastId: last) {
            lastReadSent = last
            room.unread = unread
        }
    }

    // MARK: Отправка

    func send() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, cooldown == 0, ChatLogic.textLength(t) <= limits.textMax else { return }
        if let e = editing {
            commitEdit(e, text: t)
            return
        }
        var o = ChatOutgoing(clientId: UUID().uuidString, text: t, replyToId: replyTo?.id, replyAuthor: replyTo?.author.name)
        draft = ""
        replyTo = nil
        if let ov = overview, !ov.rulesAccepted {
            o.state = .waitingRules
            outbox.append(o)
            sheet = .rules
        } else {
            outbox.append(o)
            let cid = o.clientId
            Task { await deliver(cid) }
        }
        scrollToBottom()
    }

    func retry(_ clientId: String) {
        setState(clientId, .sending)
        Task { await deliver(clientId) }
    }

    func discard(_ clientId: String) {
        guard let o = outbox.first(where: { $0.clientId == clientId }) else { return }
        outbox.removeAll { $0.clientId == clientId }
        if draft.isEmpty { draft = o.text }
    }

    private func setState(_ clientId: String, _ s: ChatOutgoing.Phase) {
        if let i = outbox.firstIndex(where: { $0.clientId == clientId }) { outbox[i].state = s }
    }

    /// Отправка с ТЕМ ЖЕ client_id при любом повторе (обрыв сети, правила приняты).
    private func deliver(_ clientId: String) async {
        guard let o = outbox.first(where: { $0.clientId == clientId }) else { return }
        do {
            let m = try await ChatAPI.send(roomId: roomId, cityId: cityId, text: o.text, replyToId: o.replyToId, clientId: clientId)
            outbox.removeAll { $0.clientId == clientId }
            messages = ChatLogic.upsert(messages, [m])
            scrollToBottom()
        } catch let e as CityError {
            handleSendError(e, clientId: clientId, text: o.text)
        } catch {
            setState(clientId, .failed)
        }
    }

    private func handleSendError(_ e: CityError, clientId: String, text: String) {
        // Нет сети / таймаут / 5xx (сообщение могло создаться) — «Повторить» тем же client_id: сервер вернёт то же.
        if e.isNetworkFailure || e.status >= 500 {
            setState(clientId, .failed)
            return
        }
        if e.isRulesNotAccepted {
            overview?.rulesAccepted = false
            setState(clientId, .waitingRules)
            sheet = .rules
            return
        }
        // Остальные отказы — сообщение не создано: вернуть текст в поле, показать причину сервера.
        outbox.removeAll { $0.clientId == clientId }
        if draft.isEmpty { draft = text }
        toast = e.message
        if e.isSlowOrRate { startCooldown(max(1, e.retryAfter)) }
        if e.isMuted { Task { await reloadOverview() } }
    }

    func rulesAccepted() async {
        guard let v = overview?.rulesVersion else { return }
        do {
            try await ChatAPI.acceptRules(version: v)
            overview?.rulesAccepted = true
            if overview?.me.code == "rules_not_accepted" {
                overview?.me.canWrite = true
                overview?.me.code = nil
                overview?.me.reason = nil
            }
            sheet = nil
            let waiting = outbox.filter { $0.state == .waitingRules }.map { $0.clientId }
            for cid in waiting { setState(cid, .sending) }
            for cid in waiting { await deliver(cid) }
        } catch is CancellationError {
            return
        } catch {
            toast = CityAPI.message(error)
            // 422 «Правила обновились» — перечитать правила (текст и версию) в открытом окне.
            if let e = error as? CityError, e.code == "validation" { await reloadOverview() }
        }
    }

    /// Окно правил закрыли без «Принимаю»: ждущие сообщения возвращаем в поле.
    func rulesDismissed() {
        let waiting = outbox.filter { $0.state == .waitingRules }
        for o in waiting { discard(o.clientId) }
    }

    func startCooldown(_ seconds: Int) {
        cooldownTask?.cancel()
        cooldown = seconds
        cooldownTask = Task { [weak self] in
            while true {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let s = self else { return }
                if s.cooldown <= 1 { s.cooldown = 0; return }
                s.cooldown -= 1
            }
        }
    }

    // MARK: Правка, удаление, реакции

    func startEdit(_ m: CityChatMessage) {
        editing = m
        replyTo = nil
        draft = m.text ?? ""
    }

    func cancelEdit() {
        editing = nil
        draft = ""
    }

    private func commitEdit(_ m: CityChatMessage, text: String) {
        Task {
            do {
                let upd = try await ChatAPI.edit(id: m.id, text: text)
                messages = ChatLogic.upsert(messages, [upd])
                editing = nil
                draft = ""
            } catch let e as CityError {
                toast = e.message
                if e.code == "edit_window_closed" { cancelEdit() }
            } catch {
                toast = CityAPI.message(error)
            }
        }
    }

    func startReply(_ m: CityChatMessage) {
        editing = nil
        replyTo = m
    }

    func deleteMessage(_ m: CityChatMessage) {
        Task {
            do {
                let upd = try await ChatAPI.delete(id: m.id)
                messages = ChatLogic.upsert(messages, [upd])
            } catch {
                toast = CityAPI.message(error)
            }
        }
    }

    func toggleReaction(_ m: CityChatMessage, emoji: String) {
        let on = !(m.reactions.first(where: { $0.emoji == emoji })?.mine ?? false)
        Task {
            do {
                let upd = try await ChatAPI.react(id: m.id, emoji: emoji, on: on)
                messages = ChatLogic.upsert(messages, [upd])
            } catch {
                toast = CityAPI.message(error)
            }
        }
    }

    func blockAuthor(_ m: CityChatMessage) {
        guard let uid = m.author.id else { return }
        Task {
            do {
                try await ChatAPI.block(userId: uid, on: true)
                messages.removeAll { $0.author.id == uid }
                toast = "Сообщения жителя скрыты"
            } catch {
                toast = CityAPI.message(error)
            }
        }
    }

    func submitReport(messageId: Int, reason: String, comment: String) async -> Bool {
        do {
            try await ChatAPI.report(id: messageId, reason: reason, comment: comment)
            toast = "Жалоба отправлена. Спасибо, мы проверим"
            return true
        } catch {
            toast = CityAPI.message(error)
            return false
        }
    }
}

enum ChatTime {
    /// «16:40» сегодня, иначе «01.12 16:40».
    static func stamp(_ iso: String) -> String {
        let clock = CityJSON.clock(iso)
        guard let d = CityJSON.date(iso) else { return clock }
        if Calendar.current.isDateInToday(d) { return clock }
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "dd.MM"
        return "\(f.string(from: d)) \(clock)"
    }
}
