import SwiftUI
import Combine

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

    /// Поле ввода (черновик, ответ, правка, медленный режим) — отдельный объект: набор текста и тик
    /// cooldown не должны перерисовывать ленту. Старые имена (draft, replyTo, editing, cooldown) ниже — прокси.
    let composer = CityChatComposerModel()
    /// Пока true, изменения composer будят и эту модель (старый ChatRoomView читает прокси).
    /// Когда поле ввода смотрит на composer напрямую — поставить false.
    var forwardComposerChanges = true

    @Published var room: ChatRoom
    @Published var overview: ChatOverview?
    @Published var messages: [CityChatMessage] = []
    @Published var outbox: [ChatOutgoing] = []
    @Published var hasMore = false
    @Published var loading = true
    @Published var loadingOlder = false
    @Published var error: String?
    @Published var fatal: String?
    @Published var dividerId: Int?
    @Published var toast: String?
    @Published var sheet: ChatRoomSheet?
    @Published var scrollTo: ChatScroll?
    @Published var olderEnabled = false
    @Published var deleteTarget: CityChatMessage?
    @Published var blockTarget: CityChatMessage?
    /// Две и более неудачи опроса подряд: показать «Нет связи, обновляю…».
    @Published private(set) var offline = false

    // Хранилища счётчиков: присваиваем только при изменении, иначе каждый onAppear будит весь экран.
    @Published private var onlineValue = 0
    @Published private var atBottomValue = true
    @Published private var newBelowValue = 0

    private(set) var started = false
    private var cursor = 0
    private var pollMs = 3000
    private var pollFromServer = false
    private var polling = false
    private var lastReadSent = 0
    private var maxSeen = 0
    private var sendingRead = false
    private var readTask: Task<Void, Never>?
    private var cooldownTask: Task<Void, Never>?
    private var overviewTask: Task<Void, Never>?
    private var scrollToken = 0
    private var overviewAt = Date()
    private let focusId: Int?
    private var focusDone = false
    private let cacheCityKey: Int
    private var bag = Set<AnyCancellable>()

    // Адаптивный опрос.
    private var emptyStreak = 0
    private var errorStreak = 0
    private var retryAfterMs = 0
    private var needFirstDelay = false
    private var wakeRequested = false
    private var lastPollAt = Date.distantPast

    // Мгновенная доставка (Centrifugo): подсказка «есть новое», опрос остаётся страховкой.
    private var rtTask: Task<Void, Never>?
    private var rtLive = false
    private var rtWake = false

    // Защита от повторов и подгрузка истории.
    private var pendingOlderCheck = false
    /// Список уже показан пользователю (не @Published). Пока false, onAppear пузырей — артефакт раскладки
    /// невидимого списка, подгрузку истории по нему не запускаем.
    var listShown = false
    private var reactionBusy = Set<String>()
    private var deleting = Set<Int>()
    private var committingEdit = false

    init(roomId: Int, room: ChatRoom?, overview: ChatOverview?, cityId: Int?, focusMessageId: Int?) {
        self.roomId = roomId
        var r = room ?? ChatRoom()
        if room == nil { r.id = roomId; r.title = "Чат" }
        self.room = r
        self.overview = overview
        let knownCity = (overview?.cityId ?? 0) > 0 ? overview?.cityId : cityId
        self.cityId = knownCity
        self.onlineValue = r.online
        self.focusId = (focusMessageId ?? 0) > 0 ? focusMessageId : nil
        self.cacheCityKey = knownCity ?? Session.shared.cityId ?? 0
        if let o = overview { pollMs = o.activePollMs } else { overviewAt = Date.distantPast }
        composer.configure(roomId: roomId, cityKey: cacheCityKey)
        composer.objectWillChange
            .sink { [weak self] _ in
                guard let self else { return }
                if self.forwardComposerChanges { self.objectWillChange.send() }
            }
            .store(in: &bag)
    }

    // MARK: Производные и прокси

    var me: ChatMe { overview?.me ?? ChatMe() }
    var limits: ChatLimits { overview?.limits ?? ChatLimits() }
    var isAdmin: Bool { me.isAdmin }

    var online: Int { onlineValue }

    var atBottom: Bool {
        get { atBottomValue }
        set { if atBottomValue != newValue { atBottomValue = newValue } }
    }

    var newBelow: Int {
        get { newBelowValue }
        set { if newBelowValue != newValue { newBelowValue = newValue } }
    }

    // Прокси на composer (старые имена, чтобы текущий ChatRoomView собирался).
    var draft: String {
        get { composer.draft }
        set { composer.draft = newValue }
    }
    var replyTo: CityChatMessage? {
        get { composer.replyTo }
        set { composer.replyTo = newValue }
    }
    var editing: CityChatMessage? {
        get { composer.editing }
        set { composer.editing = newValue }
    }
    var cooldown: Int { composer.cooldown }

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

    private var backgroundMs: Int { overview?.backgroundPollMs ?? 30000 }

    /// Страховочный интервал опроса при живом сокете.
    private var realtimeSafetyMs: Int {
        let v = overview?.realtimePollMs ?? 0
        return v > 0 ? v : max(backgroundMs, 20000)
    }

    /// Запустить сокет города (один на открытую комнату). Нет realtime в overview — ничего не делаем.
    private func startRealtime() {
        guard rtTask == nil, let ch = overview?.realtimeChannel, !ch.isEmpty else { return }
        rtTask = CityChatRealtime.start(
            channel: ch,
            onLive: { [weak self] live in self?.realtimeLive(live) },
            onEvent: { [weak self] ev in self?.realtimeEvent(ev) })
    }

    private func stopRealtime() {
        rtTask?.cancel()
        rtTask = nil
        rtLive = false
        rtWake = false
    }

    private func realtimeLive(_ live: Bool) {
        rtLive = live
        // Соединились (или восстановились) — один раз перечитать: могли пропустить события.
        if live { rtWake = true }
    }

    private func realtimeEvent(_ ev: CityChatEvent) {
        guard ev.roomId == roomId else { return }
        // seq — id последнего сообщения комнаты; не больше курсора — уже всё видели.
        if ev.seq > 0 && ev.seq <= cursor { return }
        rtWake = true
    }

    private func setOnline(_ v: Int) {
        if onlineValue != v { onlineValue = v }
    }

    private func setRoom(_ r: ChatRoom) {
        if room != r { room = r }
    }

    private func setUnread(_ unread: Int) {
        if room.unread != unread { room.unread = unread }
        CityChatCache.shared.updateUnread(roomId: roomId, unread: unread)
    }

    // MARK: Кэш комнаты

    private func saveCache() {
        guard started else { return }
        var list = messages
        var more = hasMore
        if list.count > CityChatCache.keepMessages {
            list = Array(list.suffix(CityChatCache.keepMessages))
            more = true
        }
        let e = CityChatCache.RoomEntry(messages: list, cursor: cursor, hasMore: more,
                                        lastReadId: lastReadSent, room: room, savedAt: Date())
        CityChatCache.shared.saveRoom(roomId: roomId, cityId: cacheCityKey, entry: e)
    }

    /// Свежий (до 10 минут) кэш комнаты: показать сразу. Курсор в кэше — только с первой страницы / updates.
    private func restoreFromCache() -> Bool {
        guard !started,
              let e = CityChatCache.shared.room(roomId: roomId, cityId: cacheCityKey, maxAge: 600),
              !e.messages.isEmpty else { return false }
        messages = e.messages
        cursor = e.cursor
        hasMore = e.hasMore
        lastReadSent = e.lastReadId
        room = e.room
        if overview == nil,
           let o = CityChatCache.shared.overview(for: cityId ?? Session.shared.cityId, maxAge: 600) {
            overview = o
            if o.cityId > 0 { cityId = o.cityId }
            if o.activePollMs > 0 { pollMs = o.activePollMs }
        } else if let o = overview {
            apply(o)
        }
        dividerId = nil
        started = true
        loading = false
        return true
    }

    // MARK: Загрузка

    private func apply(_ o: ChatOverview) {
        overview = o
        if o.cityId > 0 && cityId != o.cityId { cityId = o.cityId }
        // Интервал из updates точнее; из overview берём, пока updates ещё не отвечал.
        if !pollFromServer && o.activePollMs > 0 { pollMs = o.activePollMs }
        if let r = o.rooms.first(where: { $0.id == roomId }) {
            setRoom(r)
            setOnline(r.online)
        }
        overviewAt = Date()
        CityChatCache.shared.putOverview(o)
    }

    /// Первая загрузка. Есть свежий кэш — показываем сразу и делаем один updates с кэш-курсора.
    /// Иначе overview (если не передан) и история — параллельно.
    func start() async {
        error = nil
        if restoreFromCache() {
            await finishRestore()
            return
        }
        loading = true
        do {
            let h: ChatHistory
            if let o = overview {
                apply(o)
                h = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0)
            } else if let c = CityChatCache.shared.overview(for: cityId ?? Session.shared.cityId, maxAge: 600) {
                // Правила и лимиты из кэша — сразу; свежие подтянутся в фоне.
                apply(c)
                spawnOverviewRefresh()
                h = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0)
            } else {
                async let ov = ChatAPI.overview(cityId: cityId)
                async let hi = ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0)
                let pair = try await (ov, hi)
                apply(pair.0)
                h = pair.1
            }
            applyFirstPage(h)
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

    private func applyFirstPage(_ h: ChatHistory) {
        messages = ChatLogic.upsert([], h.messages)
        cursor = h.cursor
        if hasMore != h.hasMore { hasMore = h.hasMore }
        lastReadSent = h.lastReadId
        dividerId = ChatLogic.firstNewId(messages, lastReadId: h.lastReadId)
        needFirstDelay = true   // сразу после истории updates не нужен — первый круг с паузой
        started = true
        loading = false
        composer.restoreReply(from: messages)
        saveCache()
    }

    private func finishRestore() async {
        composer.restoreReply(from: messages)
        if overview == nil { spawnOverviewRefresh() }
        await initialScroll()
        // Один updates с кэш-курсора; если накопилось ≥200 — сразу ещё.
        for _ in 0..<5 {
            let o = await pollStep()
            guard case .data(let n) = o, n >= 200 else { break }
        }
        needFirstDelay = true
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
        Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 800_000_000) } catch { return }
            self?.enableOlder()
        }
    }

    /// Снять запрет на подгрузку истории и проверить, не пора ли грузить: верх списка мог быть
    /// на экране уже в момент снятия — onAppear тогда не повторится.
    private func enableOlder() {
        if !olderEnabled { olderEnabled = true }
        guard hasMore, !loadingOlder else { return }
        // olderRowVisible: верхняя строка «старые» на экране (вход к «Новым»/из push, когда цель
        // в начале страницы) — её onAppear уже был до снятия запрета и не повторится.
        if pendingOlderCheck || messages.count < 12 || (listShown && olderRowVisible) {
            pendingOlderCheck = false
            Task { await loadOlder() }
        }
    }

    func requestScroll(_ id: String, anchor: UnitPoint, animated: Bool, delay: Double = 0.05) {
        scrollToken += 1
        let req = ChatScroll(id: id, anchor: anchor, animated: animated, token: scrollToken)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.scrollTo = req }
    }

    /// Список стал видим. pendingOlderCheck не сбрасываем: до показа его не ставят (guard listShown
    /// в loadOlderIfNeeded), а после — он нужен, иначе подгрузка при входе к «Новым» терялась.
    func markListShown() {
        if !listShown { listShown = true }
    }

    /// Строка «старые» (спиннер вверху ленты) сейчас на экране — ставит вид в onAppear/onDisappear.
    var olderRowVisible = false

    func scrollToBottom(animated: Bool = true) {
        requestScroll("bottom", anchor: .bottom, animated: animated)
    }

    /// Вызывать, когда на экране появилось любое из первых ~8 сообщений: подгрузить историю заранее.
    func loadOlderIfNeeded(visibleId: Int) {
        guard listShown else { return }
        guard started, hasMore, !loadingOlder,
              let idx = messages.firstIndex(where: { $0.id == visibleId }), idx < 8 else { return }
        guard olderEnabled else {
            pendingOlderCheck = true   // проверим сразу после снятия запрета
            return
        }
        Task { await loadOlder() }
    }

    func loadOlder() async {
        guard started, hasMore, !loadingOlder, let first = messages.first?.id else { return }
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            let h = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: first)
            // Курсор из страниц истории НЕ берём — только из первой загрузки и updates.
            messages = ChatLogic.upsert(messages, h.messages)
            if hasMore != h.hasMore { hasMore = h.hasMore }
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

    /// Обновить правила/лимиты. Без force — не чаще раза в 120 с и НЕ ждём ответа (возврат на экран
    /// не должен стоять в очереди за overview). force — дождаться (после mute / обновления правил).
    func reloadOverview(force: Bool = false) async {
        if force {
            await fetchOverview()
        } else if Date().timeIntervalSince(overviewAt) > 120 {
            spawnOverviewRefresh()
        }
    }

    private func spawnOverviewRefresh() {
        guard overviewTask == nil else { return }
        let t: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            await self.fetchOverview()
            self.overviewTask = nil
        }
        overviewTask = t
    }

    private func fetchOverview() async {
        overviewAt = Date()   // и при неудаче: повтор не раньше, чем через 120 с
        guard let o = try? await ChatAPI.overview(cityId: cityId) else { return }
        apply(o)
    }

    // MARK: Опрос

    private enum PollOutcome {
        case data(Int)
        case empty
        case failed
        case skipped
    }

    /// Живёт, пока задача экрана не отменена (уход с экрана / приложение не на переднем плане).
    func pollLoop() async {
        guard started else { return }
        emptyStreak = 0
        startRealtime()
        defer {
            stopRealtime()
            flushRead()
            composer.persistDraftNow()
            saveCache()
        }
        // Сразу после истории updates не нужен — первый круг с паузой.
        if needFirstDelay {
            needFirstDelay = false
            let ok = await sleepMs(max(1500, pollMs))
            if !ok { return }
        }
        var burst = 0
        // fatal (раздел выключен / комнаты нет / нужен вход) — опрос останавливаем: «Повторить» перезапустит.
        while !Task.isCancelled && fatal == nil {
            // И на каждом круге: overview мог прийти позже старта (вход из кэша), а сокет прежнего
            // .task мог закрыться только сейчас. guard rtTask == nil — лишних сокетов не будет.
            startRealtime()
            if Date().timeIntervalSince(overviewAt) > 120 { spawnOverviewRefresh() }
            let outcome = await pollStep()
            var again = false
            switch outcome {
            case .data(let n):
                emptyStreak = 0
                again = n >= 200 && burst < 10   // сервер отдаёт максимум 200 за раз — забрать остальное сразу
            case .empty:
                emptyStreak = min(emptyStreak + 1, 10)
            case .failed, .skipped:
                break
            }
            if again { burst += 1; continue }
            burst = 0
            let ok = await sleepMs(nextDelayMs())
            if !ok { return }
        }
    }

    func pollOnce() async {
        _ = await pollStep()
    }

    private func pollStep() async -> PollOutcome {
        guard started, !polling else { return .skipped }
        polling = true
        lastPollAt = Date()
        defer { polling = false }
        do {
            let u = try await ChatAPI.updates(roomId: roomId, cityId: cityId, cursor: cursor)
            cursor = max(cursor, u.cursor)
            if u.pollMs > 0 { pollMs = u.pollMs; pollFromServer = true }
            setOnline(u.online)
            errorStreak = 0
            if offline { offline = false }
            merge(u.messages)
            return u.messages.isEmpty ? .empty : .data(u.messages.count)
        } catch is CancellationError {
            return .skipped
        } catch let e as CityError {
            if Task.isCancelled { return .skipped }
            if e.isFeatureDisabled || e.code == "room_not_found" || e.needsLogin {
                fatal = e.message
                return .failed
            }
            noteFailure(retryAfter: e.retryAfter)
            return .failed
        } catch {
            // Сеть мигнула — следующий круг опроса повторит с тем же курсором.
            if Task.isCancelled { return .skipped }
            noteFailure(retryAfter: 0)
            return .failed
        }
    }

    private func noteFailure(retryAfter: Int) {
        errorStreak = min(errorStreak + 1, 8)
        if retryAfter > 0 { retryAfterMs = retryAfter * 1000 }
        if errorStreak >= 2 && !offline { offline = true }
    }

    /// Пауза до следующего опроса: ошибки — 3→6→12→30 с с джиттером; тишина — 3→6→10 с (не больше background_ms).
    private func nextDelayMs() -> Int {
        let base = max(1500, pollMs)
        if errorStreak > 0 {
            let steps = [3000, 6000, 12000, 30000]
            let d = Double(steps[min(errorStreak, steps.count) - 1])
            let jittered = Int(d * Double.random(in: 0.8...1.2))
            let ms = max(max(jittered, retryAfterMs), 1500)
            retryAfterMs = 0
            return ms
        }
        if rtLive { return max(base, realtimeSafetyMs) }
        var ms = base
        if emptyStreak == 2 {
            ms = max(base, 6000)
        } else if emptyStreak >= 3 {
            ms = max(base, 10000)
        }
        return min(ms, max(base, backgroundMs))
    }

    /// Сон кусками по 250 мс: noteActivity может его прервать. false — задачу отменили.
    private func sleepMs(_ ms: Int) async -> Bool {
        wakeRequested = false
        var left = ms
        while left > 0 {
            let step = min(rtLive ? 100 : 250, left)
            do { try await Task.sleep(nanoseconds: UInt64(step) * 1_000_000) } catch { return false }
            left -= step
            if wakeRequested && Date().timeIntervalSince(lastPollAt) >= 1.5 { break }
            // Событие сокета: не чаще раза в ~300 мс (пачки событий схлопываются в один опрос).
            if rtWake && Date().timeIntervalSince(lastPollAt) >= 0.3 { rtWake = false; break }
        }
        wakeRequested = false
        return !Task.isCancelled
    }

    /// Человек что-то делает в чате (печатает, листает, отправил): вернуть частый опрос и разбудить долгую паузу.
    func noteActivity() {
        let stretched = emptyStreak > 1
        emptyStreak = 0
        if stretched && errorStreak == 0 { wakeRequested = true }
    }

    /// Свои сообщения, которые уже в очереди «отправляется» с тем же текстом, из опроса прячем:
    /// их покажет ответ на POST (иначе пузырь мелькнёт дважды).
    private func hideOwnEchoes(_ list: [CityChatMessage], known: Set<Int>) -> [CityChatMessage] {
        let sending = outbox.filter { $0.state == .sending }.map { $0.text }
        guard !sending.isEmpty else { return list }
        return list.filter { m in
            if !m.mine || known.contains(m.id) { return true }
            guard let t = m.text else { return true }
            return !sending.contains(t)
        }
    }

    private func merge(_ all: [CityChatMessage]) {
        guard !all.isEmpty else { return }
        let was = atBottom
        let oldIds = Set(messages.map { $0.id })
        let incoming = hideOwnEchoes(all, known: oldIds)
        guard !incoming.isEmpty else { return }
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
            if upd.isGone {
                room.pinned = nil
            } else if room.pinned != upd {
                room.pinned = upd
            }
        }
        saveCache()
    }

    /// «Удалить у себя» для своего не прошедшего проверку сообщения: локально, без запроса.
    func dropLocal(_ m: CityChatMessage) {
        messages.removeAll { $0.id == m.id }
    }

    // MARK: Чтение

    /// Последнее сообщение видно (прежнее имя): отметить прочитанным с дебаунсом.
    func noteVisible() {
        guard started, atBottom, let last = messages.last(where: { !$0.isRejectedMine })?.id else { return }
        noteSeen(id: last)
    }

    /// Сообщение с этим id показано на экране: запомнить максимум и через ~1 с отметить прочитанным.
    func noteSeen(id: Int) {
        guard started, id > maxSeen else { return }
        maxSeen = id
        guard id > lastReadSent else { return }
        readTask?.cancel()
        let t: Task<Void, Never> = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            guard let self else { return }
            await self.sendReadSeen()
        }
        readTask = t
    }

    /// При уходе с экрана: отправить отметку немедленно (если есть что).
    func flushRead() {
        readTask?.cancel()
        readTask = nil
        guard started, maxSeen > lastReadSent else { return }
        Task { await sendReadSeen() }
    }

    private func sendReadSeen() async {
        let target = maxSeen
        guard target > lastReadSent, !sendingRead else { return }
        sendingRead = true
        var ok = false
        if let unread = try? await ChatAPI.markRead(roomId: roomId, cityId: cityId, lastId: target) {
            lastReadSent = max(lastReadSent, target)
            setUnread(unread)
            ok = true
        }
        sendingRead = false
        // Пока шёл запрос, человек мог дочитать дальше — noteSeen тогда молча вышел
        // (sendingRead). Досылаем сразу, иначе счётчик в списке комнат отстаёт до ухода.
        // Только после успеха: при ошибке не крутим запросы по кругу.
        if ok, maxSeen > lastReadSent, !Task.isCancelled { await sendReadSeen() }
    }

    // MARK: Отправка

    func send() {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Проверка cooldown — только для новых сообщений, не для правки.
        let isEdit = editing != nil
        guard !t.isEmpty, isEdit || cooldown == 0, ChatLogic.textLength(t) <= limits.textMax else { return }
        noteActivity()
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
            // Медленный режим: пауза начинается сразу после успешной отправки, а не после отказа сервера.
            if !isAdmin && room.slowModeSec > 0 { startCooldown(room.slowModeSec) }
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
        if e.isMuted { Task { await reloadOverview(force: true) } }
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
            if let o = overview { CityChatCache.shared.putOverview(o) }
            sheet = nil
            let waiting = outbox.filter { $0.state == .waitingRules }.map { $0.clientId }
            for cid in waiting { setState(cid, .sending) }
            for cid in waiting { await deliver(cid) }
        } catch is CancellationError {
            return
        } catch {
            toast = CityAPI.message(error)
            // 422 «Правила обновились» — перечитать правила (текст и версию) в открытом окне.
            if let e = error as? CityError, e.code == "validation" { await reloadOverview(force: true) }
        }
    }

    /// Окно правил закрыли без «Принимаю»: ждущие сообщения возвращаем в поле.
    func rulesDismissed() {
        let waiting = outbox.filter { $0.state == .waitingRules }
        for o in waiting { discard(o.clientId) }
    }

    func startCooldown(_ seconds: Int) {
        cooldownTask?.cancel()
        composer.setCooldown(seconds)
        cooldownTask = Task { [weak self] in
            while true {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let s = self else { return }
                if s.composer.cooldown <= 1 { s.composer.setCooldown(0); return }
                s.composer.setCooldown(s.composer.cooldown - 1)
            }
        }
    }

    // MARK: Правка, удаление, реакции

    /// Можно ли ещё править: сервер разрешил (can_edit) и окно правки (минус 10 с запаса) не вышло.
    func canEditNow(_ m: CityChatMessage) -> Bool {
        guard m.canEdit else { return false }
        let w = limits.editWindowSec
        guard w > 0, let d = CityJSON.date(m.createdAt) else { return true }
        return Date().timeIntervalSince(d) < Double(w - 10)
    }

    func startEdit(_ m: CityChatMessage) {
        // Что было в поле — запомнить, вернуть после правки / отмены.
        if composer.editing == nil { composer.savedDraft = composer.draft }
        composer.editing = m
        composer.replyTo = nil
        composer.draft = m.text ?? ""
    }

    func cancelEdit() {
        finishEdit()
    }

    private func finishEdit() {
        composer.editing = nil
        composer.draft = composer.savedDraft ?? ""
        composer.savedDraft = nil
    }

    private func commitEdit(_ m: CityChatMessage, text: String) {
        guard !committingEdit else { return }
        committingEdit = true
        Task {
            defer { committingEdit = false }
            do {
                let upd = try await ChatAPI.edit(id: m.id, text: text)
                messages = ChatLogic.upsert(messages, [upd])
                finishEdit()
            } catch let e as CityError {
                toast = e.message
                if e.code == "edit_window_closed" { cancelEdit() }
            } catch {
                toast = CityAPI.message(error)
            }
        }
    }

    func startReply(_ m: CityChatMessage) {
        if composer.editing != nil { finishEdit() }
        composer.replyTo = m
    }

    /// Удаление сразу убирает сообщение с экрана; не вышло — возвращает и показывает причину.
    func deleteMessage(_ m: CityChatMessage) {
        let mid = m.id
        guard !deleting.contains(mid) else { return }
        deleting.insert(mid)
        let snapshot = messages.first(where: { $0.id == mid }) ?? m
        messages.removeAll { $0.id == mid }
        Task {
            defer { deleting.remove(mid) }
            do {
                let upd = try await ChatAPI.delete(id: mid)
                messages = ChatLogic.upsert(messages, [upd])
            } catch {
                messages = ChatLogic.upsert(messages, [snapshot])
                toast = CityAPI.message(error)
            }
        }
    }

    /// Реакция меняется на экране сразу; ошибка — откат. Повторный тап, пока запрос идёт, игнорируется.
    func toggleReaction(_ m: CityChatMessage, emoji: String) {
        let mid = m.id
        let key = "\(mid)|\(emoji)"
        guard !reactionBusy.contains(key),
              let idx = messages.firstIndex(where: { $0.id == mid }) else { return }
        reactionBusy.insert(key)
        let before = messages[idx].reactions
        let on = !(before.first(where: { $0.emoji == emoji })?.mine ?? false)
        messages[idx].reactions = ChatLogic.toggled(before, emoji: emoji, on: on)
        Task {
            defer { reactionBusy.remove(key) }
            do {
                let upd = try await ChatAPI.react(id: mid, emoji: emoji, on: on)
                messages = ChatLogic.upsert(messages, [upd])
            } catch {
                if let i = messages.firstIndex(where: { $0.id == mid }) { messages[i].reactions = before }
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

    /// Вернуть сообщения жителя: снять скрытие и перечитать историю (updates старые не пришлёт).
    func unblock(userId: Int) {
        Task {
            do {
                try await ChatAPI.block(userId: userId, on: false)
                await reloadFromServer()
                toast = "Сообщения жителя снова показаны"
            } catch {
                toast = CityAPI.message(error)
            }
        }
    }

    private func reloadFromServer() async {
        guard let h = try? await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0) else { return }
        messages = ChatLogic.upsert([], h.messages)
        cursor = max(cursor, h.cursor)
        if hasMore != h.hasMore { hasMore = h.hasMore }
        saveCache()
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
    // Форматтер создаём один раз: DateFormatter дорог, раньше он рождался на каждый пузырь.
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "dd.MM"
        return f
    }()

    /// «16:40» сегодня, иначе «01.12 16:40».
    static func stamp(_ iso: String) -> String {
        let clock = CityJSON.clock(iso)
        guard let d = CityJSON.date(iso) else { return clock }
        if Calendar.current.isDateInToday(d) { return clock }
        return "\(dayFormatter.string(from: d)) \(clock)"
    }

    /// Ключ дня «2026-12-01» (по часам из самой строки, как и время в пузыре) — для разделителей дат.
    static func dayKey(_ iso: String) -> String {
        let chars = Array(iso)
        if chars.count >= 10, chars[4] == "-", chars[7] == "-" {
            return String(chars[0..<10])
        }
        guard let d = CityJSON.date(iso) else { return "" }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        // С ведущими нулями — как у ветки выше («2026-12-01»), иначе разделители не совпадут.
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
