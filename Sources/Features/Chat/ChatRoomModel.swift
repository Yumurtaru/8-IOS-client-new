import SwiftUI
import Combine

// «Чат города» (А5459): состояние одной комнаты — история, опрос updates, отправка, правки, чтение.
// Сеть — ChatAPI; чистая логика (upsert, разделитель «Новые») — ChatLogic в Net/ChatModels.swift.

extension Notification.Name {
    /// Push chat_reply, когда эта комната уже открыта: объект — [String: Int] с ключами room, city, mid (старый формат — просто id сообщения).
    static let ymChatPushed = Notification.Name("ym.chatPushed")
    /// Круг Л: push chat_reply по открытой комнате (баннер заглушён) — сразу один опрос; объект [String: Int] room, city.
    static let ymChatPollNow = Notification.Name("ym.chatPollNow")
    /// Неотправленный текст закрывающейся модели комнаты → открытому экрану той же комнаты: [String: Any] room, city, text.
    static let ymChatRestoreText = Notification.Name("ym.chatRestoreText")
}

/// Какая комната сейчас на экране (push по ней не кладёт второй экран).
/// Читается из willPresent / обработчика тапа (не только с главного потока), поэтому под замком.
enum ChatLive {
    private static let lock = NSLock()
    private static var current: Int?
    private static var currentCity: Int?
    static var roomId: Int? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        // Другая комната (или выход) — город прежней не оставляем.
        set { lock.lock(); if current != newValue { currentCity = nil }; current = newValue; lock.unlock() }
    }
    /// Город открытой комнаты (комнаты с city_id NULL общие для городов — по одному roomId их не различить).
    static var cityId: Int? {
        get { lock.lock(); defer { lock.unlock() }; return currentCity }
        set { lock.lock(); currentCity = newValue; lock.unlock() }
    }
    static func setLive(roomId: Int, cityId: Int?) {
        lock.lock(); current = roomId; currentCity = cityId; lock.unlock()
    }
    /// Эта комната этого города сейчас на экране? Город неизвестен с любой стороны — сравниваем только комнату.
    static func isLive(roomId: Int, cityId: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard current == roomId else { return false }
        guard cityId > 0, let c = currentCity, c > 0 else { return true }
        return c == cityId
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
    /// П-90: упомянутые жители (уйдут в mention_ids).
    var mentions: [CityChatMention] = []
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
    case search      // П-90: поиск по комнате
    case blocked     // П-90: «Скрытые жители»

    var id: String {
        switch self {
        case .rules: return "rules"
        case .report(let mid): return "report\(mid)"
        case .search: return "search"
        case .blocked: return "blocked"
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
    /// Подгрузка истории не удалась: вверху ленты «Повторить» (retryOlder). Успешный опрос повторяет сам.
    @Published private(set) var olderFailed = false
    /// Overview не загрузился (и в кэше его нет): вместо «Загрузка…» внизу — «Не удалось загрузить чат» + «Повторить».
    @Published private(set) var overviewFailed = false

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
    /// Выход из аккаунта (token стал nil) после создания модели: кэш и черновики больше не пишем —
    /// иначе defer опроса вернёт в кэш и UserDefaults данные прежнего человека следующему.
    private var signedOut = false
    private var readSleeping = false
    private var drainTask: Task<Void, Never>?
    /// Экран держит опрос (между началом и концом pollLoop).
    private var screenOn = false
    /// Эхо своих сообщений, спрятанное, пока шла отправка с тем же текстом (см. hideOwnEchoes).
    private var hiddenEchoes: [CityChatMessage] = []
    /// Эпоха аккаунта (Session.accountEpoch) на момент создания / последнего сброса модели.
    private var epoch = 0
    /// Экран комнаты сейчас показан (onAppear..onDisappear). Не путать с screenOn: опрос гаснет и в фоне.
    var visible = false
    /// Неотправленное из прошлого запуска уже поднято из UserDefaults.
    private var outboxRestored = false
    /// Когда экран ушёл в фон (опрос остановлен, а экран остался): по возврату — «Новые сообщения».
    private var backgroundedAt: Date?
    /// Первый опрос после долгого фона: чужие новые — под разделитель, без автопрокрутки.
    private var resumeFresh = false

    // П-90.
    /// last_read_id при входе (для «К первому непрочитанному»); 0 — не знаем (вход из кэша).
    private var entryLastReadId = 0
    @Published private(set) var firstUnreadUsed = false
    /// Последний updates упёрся в лимит (has_more) — следующий опрос сразу.
    private var updatesHasMore = false
    private var lastCountersAt = Date.distantPast
    private var countersPending = false
    private var lastRoomStateRefreshAt = Date.distantPast
    private var mentionTask: Task<Void, Never>?
    private var jumping = false
    /// Черновик сразу после выбора в подсказке «@»: подсказку по нему не показываем.
    private var suppressMentionFor: String?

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
    /// П-93: идёт запрос «без звука» / «включить звук» (повторный выбор в меню игнорируется).
    @Published private(set) var muteBusy = false
    /// Решение сайта (П-92): реакцию отклонили 403 (запрет писать) — кнопки реакций прячем до снятия запрета.
    @Published private(set) var reactBanned = false
    private var muteRestoreTask: Task<Void, Never>?

    /// overviewFetchedAt — когда переданный overview получен с сервера (из кэша — .distantPast / nil):
    /// от этого считается «устарел» (mute, правила, лимиты), а не от момента входа в комнату.
    init(roomId: Int, room: ChatRoom?, overview: ChatOverview?, cityId: Int?, focusMessageId: Int?,
         overviewFetchedAt: Date? = nil) {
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
        if let o = overview { pollMs = o.activePollMs; overviewAt = overviewFetchedAt ?? Date.distantPast } else { overviewAt = Date.distantPast }
        epoch = Session.shared.accountEpoch
        composer.configure(roomId: roomId, cityKey: cacheCityKey)
        if let o = overview { composer.maxLinesLimit = o.limits.maxLines }
        composer.objectWillChange
            .sink { [weak self] _ in
                guard let self else { return }
                if self.forwardComposerChanges { self.objectWillChange.send() }
            }
            .store(in: &bag)
        Session.shared.$token
            .dropFirst()
            .sink { [weak self] t in
                if t == nil { self?.signedOut = true }
            }
            .store(in: &bag)
        composer.ownerCheck = { [weak self] in self?.ownsSession ?? false }
    }

    /// Аккаунт тот же, что при создании модели, и вход не потерян.
    private var ownsSession: Bool { !signedOut && Session.shared.isLoggedIn && Session.shared.accountEpoch == epoch }

    /// Сменился аккаунт (выход / вход другого) с тех пор, как модель создана или сброшена: чужое состояние
    /// (черновик, «свои» сообщения, правила, курсор) выбрасываем целиком. true — сброс был, экрану перезапустить загрузку.
    @discardableResult
    func syncAccount() -> Bool {
        let cur = Session.shared.accountEpoch
        guard cur != epoch else { return false }
        epoch = cur
        signedOut = !Session.shared.isLoggedIn
        readTask?.cancel(); readTask = nil
        cooldownTask?.cancel(); cooldownTask = nil
        overviewTask?.cancel(); overviewTask = nil
        drainTask?.cancel(); drainTask = nil
        stopRealtime()
        readSleeping = false
        messages = []
        outbox = []
        hiddenEchoes = []
        overview = nil
        hasMore = false
        loading = true
        loadingOlder = false
        error = nil
        fatal = nil
        dividerId = nil
        toast = nil
        sheet = nil
        scrollTo = nil
        olderEnabled = false
        deleteTarget = nil
        blockTarget = nil
        offline = false
        olderFailed = false
        overviewFailed = false
        atBottom = true
        newBelow = 0
        started = false
        cursor = 0
        pollFromServer = false
        polling = false
        lastReadSent = 0
        maxSeen = 0
        sendingRead = false
        focusDone = true
        emptyStreak = 0
        errorStreak = 0
        retryAfterMs = 0
        needFirstDelay = false
        wakeRequested = false
        listShown = false
        pendingOlderCheck = false
        reactionBusy = []
        deleting = []
        committingEdit = false
        outboxRestored = false
        backgroundedAt = nil
        resumeFresh = false
        overviewAt = Date.distantPast
        entryLastReadId = 0
        firstUnreadUsed = false
        updatesHasMore = false
        countersPending = false
        mentionTask?.cancel(); mentionTask = nil
        jumping = false
        muteRestoreTask?.cancel(); muteRestoreTask = nil
        muteBusy = false
        reactBanned = false
        composer.resetForAccount(roomId: roomId, cityKey: cacheCityKey)
        return true
    }

    // MARK: Производные и прокси

    var me: ChatMe { overview?.me ?? ChatMe() }
    var limits: ChatLimits { overview?.limits ?? ChatLimits() }
    var isAdmin: Bool { me.isAdmin }

    /// П-93: беззвучный режим комнаты сейчас (сервер или локальная запись запасного пути).
    var muteState: CityChatMuteState { CityChatMuteStore.shared.state(room: room, cityId: cityId ?? cacheCityKey) }
    /// «Без звука до 18:40» / «Без звука»; nil — звук включён.
    var muteLabel: String? { CityChatMuteLogic.label(muteState) }

    /// Реакции можно ставить: нет бана модератора (me.code muted / muted_until) и сервер не отказал 403.
    /// can_write == false по другим причинам (новый аккаунт, правила) реакции сейчас не запрещает — не прячем.
    var canReact: Bool {
        if isAdmin { return true }
        if reactBanned { return false }
        return !(me.code == "muted" || me.mutedUntil != nil)
    }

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
        guard ev.roomId == roomId else {
            // П-90: другая комната города — пересчитать счётчики (overview), не чаще раза в 10 с.
            countersPending = true
            flushCountersIfDue()
            return
        }
        // seq — id последнего сообщения комнаты; не больше курсора — уже всё видели.
        if ev.seq > 0 && ev.seq <= cursor { return }
        rtWake = true
    }

    /// Отложенный пересчёт счётчиков по событию чужой комнаты: не чаще раза в 10 с (остаток уйдёт на следующем круге).
    private func flushCountersIfDue() {
        guard countersPending, Date().timeIntervalSince(lastCountersAt) >= 10 else { return }
        countersPending = false
        lastCountersAt = Date()
        spawnOverviewRefresh()
    }

    private func setOnline(_ v: Int) {
        if onlineValue != v { onlineValue = v }
    }

    private func setRoom(_ r: ChatRoom) {
        if room != r { room = r }
    }

    private func setUnread(_ unread: Int) {
        if room.unread != unread { room.unread = unread }
        if ownsSession { CityChatCache.shared.updateUnread(roomId: roomId, cityId: cityId ?? cacheCityKey, unread: unread) }
    }

    // MARK: Кэш комнаты

    private func saveCache() {
        guard started, ownsSession else { return }
        // Старше N дней в кэш не кладём (кроме закрепа): при следующем входе их не должно быть видно.
        var list = ChatLogic.dropAged(messages, days: limits.visibleDays, keepId: room.pinned?.id)
        var more = hasMore
        // Круг У: устаревшие убираем и из открытой ленты (как Android saveCache) — иначе ответ/реакция на них дают отказ по кругу.
        if list.count < messages.count {
            messages = list
            hasMore = false
            more = false
        }   // отбросили старые — дальше в прошлое грузить нечего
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
            composer.maxLinesLimit = o.limits.maxLines
            if o.cityId > 0 { cityId = o.cityId }
            if o.activePollMs > 0 { pollMs = o.activePollMs }
        } else if let o = overview {
            apply(o, fresh: false)
        }
        // Кэш мог пролежать до 10 минут: за это время сообщения у границы N дней могли устареть.
        let kept = ChatLogic.dropAged(messages, days: limits.visibleDays, keepId: room.pinned?.id)
        if kept.count < messages.count {
            if kept.isEmpty {
                // Всё устарело — показывать нечего: обычная загрузка истории (кэш-курсор не берём).
                messages = []
                cursor = 0
                hasMore = false
                return false
            }
            messages = kept
            hasMore = false
        }
        dividerId = nil
        started = true
        loading = false
        return true
    }

    // MARK: Загрузка

    /// fresh: false — overview из кэша / переданный экраном: время «получен» не обновляем (иначе mute, правила
    /// и лимиты считались бы свежими ещё 2 минуты) и кэш не перештамповываем.
    private func apply(_ o: ChatOverview, fresh: Bool = true) {
        overview = o
        if overviewFailed { overviewFailed = false }
        if o.cityId > 0 && cityId != o.cityId { cityId = o.cityId }
        // Интервал из updates точнее; из overview берём, пока updates ещё не отвечал.
        if !pollFromServer && o.activePollMs > 0 { pollMs = o.activePollMs }
        composer.maxLinesLimit = o.limits.maxLines
        if let r = o.rooms.first(where: { $0.id == roomId }) {
            setRoom(r)
            setOnline(r.online)
            // П-90: медленный режим уже идёт (вышли и вернулись) — пауза в поле продолжается.
            if fresh { applySlowLeft(r.slowModeLeftSec) }
        }
        if fresh {
            overviewAt = Date()
            if ownsSession { CityChatCache.shared.putOverview(o, fromServer: true) }
            // Свежий обзор: писать снова можно — запрет реакций (после 403) снят.
            if reactBanned && o.me.canWrite { reactBanned = false }
        }
        if ChatLive.roomId == roomId, o.cityId > 0 { ChatLive.cityId = o.cityId }
    }

    /// П-90: сервер говорит, сколько секунд ещё ждать (slow_mode_left_sec): поднять паузу, но не укорачивать нашу.
    private func applySlowLeft(_ left: Int) {
        guard left > 0, !isAdmin, composer.cooldown < left else { return }
        startCooldown(min(left, 3600))
    }

    /// Первая загрузка. Есть свежий кэш — показываем сразу и делаем один updates с кэш-курсора.
    /// Иначе overview (если не передан) и история — параллельно.
    func start() async {
        error = nil
        overviewFailed = false
        restoreOutboxFromStore()
        let ep = epoch
        if restoreFromCache() {
            await finishRestore()
            return
        }
        loading = true
        do {
            let h: ChatHistory
            if let o = overview {
                apply(o, fresh: false)
                h = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0)
            } else if let c = CityChatCache.shared.overview(for: cityId ?? Session.shared.cityId, maxAge: 600) {
                // Правила и лимиты из кэша — сразу; свежие подтянутся в фоне.
                apply(c, fresh: false)
                spawnOverviewRefresh()
                h = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0)
            } else {
                async let ov = ChatAPI.overview(cityId: cityId)
                async let hi = ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0)
                let pair = try await (ov, hi)
                guard ep == epoch else { return }   // за время запроса сменился аккаунт
                apply(pair.0)
                h = pair.1
            }
            guard ep == epoch else { return }
            applyFirstPage(h)
            await initialScroll()
        } catch is CancellationError {
            return
        } catch let e as CityError {
            guard ep == epoch else { return }
            loading = false
            if overview == nil { overviewFailed = true }
            if e.isFeatureDisabled || e.code == "room_not_found" || e.needsLogin { fatal = e.message } else { error = e.message }
        } catch {
            guard ep == epoch else { return }
            loading = false
            if overview == nil { overviewFailed = true }
            self.error = CityAPI.message(error)
        }
    }

    private func applyFirstPage(_ h: ChatHistory) {
        messages = ChatLogic.upsert([], h.messages)
        cursor = h.cursor
        if hasMore != h.hasMore { hasMore = h.hasMore }
        lastReadSent = h.lastReadId
        entryLastReadId = h.lastReadId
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
            guard case .data(let n) = o, n >= 200 || updatesHasMore else { break }
        }
        needFirstDelay = true
    }

    private func initialScroll() async {
        if let f = focusId, !focusDone {
            focusDone = true
            await focus(f, bottomIfMissing: true)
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
        // Task на главном акторе вместо DispatchQueue.main.asyncAfter: безопасно для строгой конкурентности Swift 6.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            self?.scrollTo = req
        }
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
        let ep = epoch
        defer { if ep == epoch { loadingOlder = false } }   // после смены аккаунта флаг уже сброшен syncAccount
        do {
            let h = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: first)
            guard ep == epoch else { return }   // ответ прежнего аккаунта
            // Курсор из страниц истории НЕ берём — только из первой загрузки и updates.
            // Видны только последние N дней: страница пустая или со старыми (за границей) — дальше не грузим,
            // иначе крутилка вверху спрашивала бы сервер снова и снова.
            let page = ChatLogic.dropAged(h.messages, days: limits.visibleDays, keepId: room.pinned?.id)
            let border = page.isEmpty || page.count < h.messages.count
            messages = ChatLogic.upsert(messages, page)
            let more = h.hasMore && !border
            if hasMore != more { hasMore = more }
            if olderFailed { olderFailed = false }
            requestScroll("m\(first)", anchor: .top, animated: false, delay: 0.02)
        } catch is CancellationError {
            return
        } catch {
            guard ep == epoch else { return }
            // Тост — только при первой неудаче: автоповтор после опроса не должен сыпать им каждые 3 с.
            let firstFail = !olderFailed
            olderFailed = true
            if firstFail { toast = CityAPI.message(error) }
        }
    }

    /// «Повторить» у строки «Не удалось загрузить историю».
    func retryOlder() {
        olderFailed = false
        Task { await loadOlder() }
    }

    /// Успешный опрос (связь есть), а вверху всё ещё «Повторить» и строка на экране — грузим сами.
    private func retryOlderAfterPoll() {
        guard olderFailed, olderRowVisible, !loadingOlder else { return }
        Task { await loadOlder() }
    }

    /// Подождать, пока закончится идущая подгрузка истории (до ~5 с).
    private func waitOlderIdle() async {
        var n = 0
        while loadingOlder && n < 100 {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
            n += 1
        }
    }

    /// Прокрутить к сообщению; если оно старше загруженного — подгрузить несколько страниц.
    /// true — сообщение найдено и прокрутка заказана. false — нет (удалено / скрыто / слишком далеко /
    /// история не грузится): остаёмся на месте и не прыгаем вниз; вниз — только если сообщение новее
    /// загруженного (push обогнал опрос) или вход из push (bottomIfMissing).
    @discardableResult
    func focus(_ id: Int, bottomIfMissing: Bool = false, direct: Bool = false) async -> Bool {
        guard id > 0 else { return false }
        await waitOlderIdle()   // идущая подгрузка: loadOlder при ней сразу выходит
        var n = 0
        // Близко — две страницы истории; дальше (П-90) — одним запросом after_id, потом прежний постраничный путь
        // (старый сервер after_id не знает).
        var jumpTried = false
        while !messages.contains(where: { $0.id == id }) && hasMore && n < 6 && (messages.first?.id ?? 0) > id {
            if Task.isCancelled { return false }
            if (direct || n >= 2) && !jumpTried {
                jumpTried = true
                if await loadWindow(afterId: id - 1, mustContain: id) { break }
            }
            await loadOlder()
            await waitOlderIdle()
            if olderFailed { break }
            n += 1
        }
        if messages.contains(where: { $0.id == id }) {
            requestScroll("m\(id)", anchor: .center, animated: true, delay: 0.1)
            return true
        }
        if bottomIfMissing || id > (messages.last?.id ?? 0) {
            requestScroll("bottom", anchor: .bottom, animated: false, delay: 0.1)
        }
        return false
    }

    /// П-90: заменить окно сообщений страницей «после afterId» (одним запросом) и догнать до свежих
    /// (has_more_after) — не больше 8 страниц. mustContain — id, который обязан оказаться в странице (0 — любой).
    /// false — не вышло (старый сервер не знает after_id, сеть, слишком далеко): список не тронут.
    private func loadWindow(afterId: Int, mustContain: Int) async -> Bool {
        guard started, !jumping, afterId > 0 else { return false }
        jumping = true
        let ep = epoch
        defer { jumping = false }
        do {
            let page = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0, afterId: afterId)
            guard ep == epoch else { return false }
            // Старый сервер after_id игнорирует и отдаёт последнюю страницу: id не больше afterId — не наш случай.
            guard page.afterMode, let firstId = page.messages.first?.id, firstId > afterId else { return false }
            var all = page.messages
            var more = page.hasMoreAfter
            var pages = 1
            while more && pages < 8 {
                guard let last = all.last?.id else { break }
                let next = try await ChatAPI.history(roomId: roomId, cityId: cityId, beforeId: 0, afterId: last)
                guard ep == epoch else { return false }
                guard let nf = next.messages.first?.id, nf > last else { break }
                all.append(contentsOf: next.messages)
                more = next.hasMoreAfter
                pages += 1
            }
            if more { return false }   // до свежих не дотянулись — между окном и «сейчас» дыра, не берём
            if mustContain > 0 && !all.contains(where: { $0.id == mustContain }) { return false }
            // Пришедшее опросом, пока шли запросы, и новее страницы — не теряем.
            let tail = all.last?.id ?? 0
            let newer = messages.filter { $0.id > tail }
            messages = ChatLogic.upsert(ChatLogic.upsert([], all), newer)
            if hasMore != page.hasMore { hasMore = page.hasMore }
            if olderFailed { olderFailed = false }
            saveCache()
            return true
        } catch {
            return false
        }
    }

    /// П-90: при входе непрочитанные старше загруженной страницы — показать «К первому непрочитанному».
    var showFirstUnread: Bool {
        !firstUnreadUsed && entryLastReadId > 0 && hasMore && room.unread > 0
            && (messages.first?.id ?? 0) > entryLastReadId
    }

    /// «К первому непрочитанному»: одним запросом after_id = last_read_id; старый сервер — страницами истории.
    func jumpToFirstUnread() {
        guard showFirstUnread else { return }
        let from = entryLastReadId
        firstUnreadUsed = true
        Task {
            await waitOlderIdle()
            let jumped = await loadWindow(afterId: from, mustContain: 0)
            if !jumped {
                var n = 0
                while hasMore && (messages.first?.id ?? 0) > from && n < 6 {
                    await loadOlder()
                    await waitOlderIdle()
                    if olderFailed { break }
                    n += 1
                }
            }
            if let t = messages.first(where: { $0.id > from && !$0.mine && !$0.isRejectedMine }) {
                dividerId = t.id
                requestScroll("m\(t.id)", anchor: .top, animated: false, delay: 0.1)
            }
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
        let ep = epoch
        // Есть что показывать — при неудаче повтор не раньше, чем через 120 с. Нет overview совсем —
        // без паузы (иначе полки «Не удалось загрузить» + «Повторить» молчали бы две минуты).
        if overview != nil {
            overviewAt = Date()
        } else if overviewFailed {
            overviewFailed = false
        }
        let got = try? await ChatAPI.overview(cityId: cityId)
        guard ep == epoch else { return }
        guard let o = got else {
            if overview == nil && !Task.isCancelled { overviewFailed = true }
            return
        }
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
        screenOn = true
        // Вернулись с экрана «в фоне» (опрос стоял, экран остался): долгий фон — чужие новые под разделитель.
        var resumed = false
        if let t = backgroundedAt { resumed = Date().timeIntervalSince(t) >= 10 }
        backgroundedAt = nil
        resumeFresh = resumed
        startRealtime()
        defer {
            screenOn = false
            resumeFresh = false
            stopRealtime()
            flushReadCore()
            composer.persistDraftNow()
            saveCache()
            // Экран закрыт (onDisappear уже отработал): неотправленное - в черновик комнаты.
            // Иначе (перезапуск задачи / фон) это сделает flushRead из onDisappear, если он будет.
            if !visible { parkOutbox() } else { backgroundedAt = Date() }
            // Неотправленное переживёт и выгрузку приложения из памяти в фоне.
            syncOutboxStore()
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
            restoreMuteIfDue()
            let outcome = await pollStep()
            resumeFresh = false
            var again = false
            switch outcome {
            case .data(let n):
                emptyStreak = 0
                // Сервер отдаёт максимум 200 за раз — забрать остальное сразу (has_more; старый сервер — по счёту).
                again = (n >= 200 || updatesHasMore) && burst < 10
                retryOlderAfterPoll()
            case .empty:
                emptyStreak = min(emptyStreak + 1, 10)
                retryOlderAfterPoll()
            case .failed, .skipped:
                break
            }
            if again { burst += 1; continue }
            burst = 0
            let ok = await sleepMs(nextDelayMs())
            if !ok { return }
        }
    }

    /// Один опрос «сейчас». Идёт чужой опрос - ждём его конца (до ~4 с) и делаем свой: ответ того мог выйти
    /// раньше, чем сообщение из push появилось на сервере.
    func pollOnce() async {
        var n = 0
        while polling && n < 40 {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            n += 1
        }
        _ = await pollStep()
    }

    private func pollStep() async -> PollOutcome {
        guard started, !polling else { return .skipped }
        polling = true
        lastPollAt = Date()
        let ep = epoch
        defer { polling = false }
        do {
            // П-90: экран есть, но не виден (поверх другой / фон) — bg=1, присутствие «в чате» не обновляется.
            let u = try await ChatAPI.updates(roomId: roomId, cityId: cityId, cursor: cursor, background: !visible)
            guard ep == epoch else { return .skipped }   // ответ прежнего аккаунта
            cursor = max(cursor, u.cursor)
            if u.pollMs > 0 { pollMs = u.pollMs; pollFromServer = true }
            setOnline(u.online)
            updatesHasMore = u.hasMore
            if let st = u.room { applyRoomState(st) }
            errorStreak = 0
            if offline { offline = false }
            merge(u.messages)
            return u.messages.isEmpty ? .empty : .data(u.messages.count)
        } catch is CancellationError {
            return .skipped
        } catch let e as CityError {
            if Task.isCancelled || ep != epoch { return .skipped }
            if e.isFeatureDisabled || e.code == "room_not_found" || e.needsLogin {
                fatal = e.message
                return .failed
            }
            noteFailure(retryAfter: e.retryAfter)
            return .failed
        } catch {
            // Сеть мигнула — следующий круг опроса повторит с тем же курсором.
            if Task.isCancelled || ep != epoch { return .skipped }
            noteFailure(retryAfter: 0)
            return .failed
        }
    }

    /// П-90: updates.room — закреп, «только объявления», медленный режим, право писать, mute: без перезахода.
    private func applyRoomState(_ s: CityChatRoomState) {
        let wasCanWrite = room.canWrite
        var r = room
        if let ro = s.readOnly { r.readOnly = ro }
        if let sm = s.slowModeSec { r.slowModeSec = sm }
        if let cw = s.canWrite { r.canWrite = cw }
        r.slowModeLeftSec = s.slowModeLeftSec
        // П-93: беззвучный режим, поставленный на другом телефоне / сайте.
        if s.notifyMuteKnown {
            r.notifyMuteKnown = true
            r.notifyMuteUntil = s.notifyMuteUntil
            r.notifyMuteForever = s.notifyMuteForever
            if ownsSession {
                CityChatMuteStore.shared.applyServer(roomId: roomId, cityId: cityId ?? cacheCityKey,
                                                     forever: s.notifyMuteForever, until: s.notifyMuteUntil)
            }
        }
        setRoom(r)
        applySlowLeft(s.slowModeLeftSec)
        if s.pinnedKnown {
            if let pid = s.pinnedMessageId {
                if room.pinned?.id != pid {
                    if let m = messages.first(where: { $0.id == pid && !$0.isGone }) {
                        room.pinned = m
                    } else {
                        refreshOverviewThrottled()   // текст закрепа в загруженном не нашёлся — он есть в overview
                    }
                }
            } else if room.pinned != nil {
                room.pinned = nil
            }
        }
        // Право писать / mute изменились — правила записи живут в overview.me: перечитать (не чаще раза в 10 с).
        let canChanged = s.canWrite != nil && s.canWrite != wasCanWrite
        let muteChanged = s.mutedKnown && CityJSON.date(s.mutedUntil) != CityJSON.date(me.mutedUntil)
        if canChanged || muteChanged { refreshOverviewThrottled() }
    }

    private func refreshOverviewThrottled() {
        guard Date().timeIntervalSince(lastRoomStateRefreshAt) >= 10 else { return }
        lastRoomStateRefreshAt = Date()
        spawnOverviewRefresh()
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
            if countersPending { flushCountersIfDue() }
            if wakeRequested && Date().timeIntervalSince(lastPollAt) >= 1.5 { break }
            // Событие сокета: не чаще раза в ~300 мс (пачки событий схлопываются в один опрос).
            if rtWake && Date().timeIntervalSince(lastPollAt) >= 0.3 { rtWake = false; break }
        }
        wakeRequested = false
        return !Task.isCancelled
    }

    /// Сеть вернулась (NetworkMonitor.online → true): сбросить backoff ошибок и разбудить опрос,
    /// иначе после авиарежима ждали бы паузу до 30 с.
    func networkBack() {
        if errorStreak > 0 { errorStreak = 0 }
        retryAfterMs = 0
        emptyStreak = 0
        wakeRequested = true
    }

    /// Человек что-то делает в чате (печатает, листает, отправил): вернуть частый опрос и разбудить долгую паузу.
    func noteActivity() {
        let stretched = emptyStreak > 1
        emptyStreak = 0
        if stretched && errorStreak == 0 { wakeRequested = true }
    }

    /// Свои сообщения, которые уже в очереди «отправляется» с тем же текстом, из опроса прячем:
    /// их покажет ответ на POST (иначе пузырь мелькнёт дважды).
    /// Спрятанное не теряем (hiddenEchoes): упала отправка, а сервер сообщение принял - эхо вольём обратно
    /// (failOrConfirm / discard / ответ POST). Текст сравниваем как сервер (cleanText).
    private func hideOwnEchoes(_ list: [CityChatMessage], known: Set<Int>) -> [CityChatMessage] {
        // П-90: сравнение по client_id (точно); у сообщения без client_id — по тексту, как раньше (ChatLogic.isEcho).
        let sending = outbox.filter { $0.state == .sending }
        guard !sending.isEmpty else { return list }
        var kept: [CityChatMessage] = []
        for m in list {
            if m.mine, !known.contains(m.id), m.text != nil, sending.contains(where: { ChatLogic.isEcho(m, of: $0) }) {
                if !hiddenEchoes.contains(where: { $0.id == m.id }) { hiddenEchoes.append(m) }
            } else {
                kept.append(m)
            }
        }
        return kept
    }

    /// Спрятанные эхо с этим текстом (кроме sentId - оно уже пришло ответом POST) вернуть в ленту.
    private func flushEchoes(forText text: String, clientId: String? = nil, except sentId: Int? = nil) {
        guard !hiddenEchoes.isEmpty else { return }
        let key = ChatLogic.normalizeText(text)
        var rest: [CityChatMessage] = []
        var back: [CityChatMessage] = []
        for e in hiddenEchoes {
            if let sid = sentId, e.id == sid { continue }
            // П-90: у эха есть client_id и известен наш — точное совпадение; иначе по тексту.
            let same: Bool
            if let c = e.clientId, let mine = clientId { same = (c == mine) } else { same = e.text.map { ChatLogic.normalizeText($0) == key } ?? false }
            if same { back.append(e) } else { rest.append(e) }
        }
        hiddenEchoes = rest
        if !back.isEmpty { messages = ChatLogic.upsert(messages, back) }
    }

    /// Пришло своё новое сообщение с текстом упавшей заглушки - сервер его принял, заглушку гасим.
    private func dropConfirmedStubs(_ list: [CityChatMessage], known: Set<Int>) {
        guard outbox.contains(where: { $0.state == .failed }) else { return }
        for m in list where m.mine && !known.contains(m.id) {
            guard m.text != nil else { continue }
            outbox.removeAll { $0.state == .failed && ChatLogic.isEcho(m, of: $0) }
        }
    }

    private func merge(_ all: [CityChatMessage]) {
        guard !all.isEmpty else { return }
        let was = atBottom
        let oldIds = Set(messages.map { $0.id })
        let incoming = hideOwnEchoes(all, known: oldIds)
        guard !incoming.isEmpty else { return }
        dropConfirmedStubs(incoming, known: oldIds)
        let before = messages
        let more = hasMore
        messages = ChatLogic.upsertLive(before, incoming, hasMore: more)
        let fresh = incoming.filter {
            !oldIds.contains($0.id) && !$0.isGone && !$0.mine
                && !ChatLogic.isStaleOutsideWindow(before, $0, hasMore: more)
        }
        if resumeFresh, let firstNew = fresh.min(by: { $0.id < $1.id }) {
            // Вернулись из фона: разделитель на первое чужое и без автопрокрутки (читатель сам решит, куда).
            resumeFresh = false
            dividerId = firstNew.id
            newBelow += fresh.count
        } else if was {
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
        // Отменяем только СПЯЩУЮ задачу: летящий markRead не трогаем (его отмена теряла отметку).
        if readSleeping { readTask?.cancel() }
        readSleeping = true
        let t: Task<Void, Never> = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            guard let self else { return }
            self.readSleeping = false
            await self.sendReadSeen()
        }
        readTask = t
    }

    /// При уходе с экрана: отправить отметку немедленно (если есть что) и убрать неотправленное в черновик.
    func flushRead() {
        flushReadCore()
        parkOutboxIfLeft()
    }

    private func flushReadCore() {
        if readSleeping { readTask?.cancel() }
        readSleeping = false
        readTask = nil
        guard started, maxSeen > lastReadSent else { return }
        Task { await sendReadSeen() }
    }

    private func sendReadSeen() async {
        let target = maxSeen
        guard target > lastReadSent, !sendingRead else { return }
        sendingRead = true
        let ep = epoch
        var ok = false
        let res = try? await ChatAPI.markRead(roomId: roomId, cityId: cityId, lastId: target)
        // Аккаунт сменился: syncAccount уже сбросил sendingRead/lastReadSent — чужой ответ не применяем.
        guard ep == epoch else { return }
        if let unread = res {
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
        guard !t.isEmpty, isEdit || cooldown == 0, ChatLogic.textLength(t) <= limits.textMax,
              CityChatComposerModel.lineCount(t) <= composer.maxLinesLimit else { return }
        noteActivity()
        if let e = editing {
            commitEdit(e, text: t)
            return
        }
        // П-90: упоминания, которые остались в тексте, уходят как mention_ids (до 5).
        let picked = ChatLogic.activeMentions(composer.pickedMentions, in: t)
        var o = ChatOutgoing(clientId: UUID().uuidString, text: t, replyToId: replyTo?.id, replyAuthor: replyTo?.author.name,
                             mentions: picked)
        draft = ""
        replyTo = nil
        composer.pickedMentions = []
        composer.mentionHits = []
        if let ov = overview, !ov.rulesAccepted {
            o.state = .waitingRules
            outbox.append(o)
            sheet = .rules
        } else if outbox.contains(where: { $0.state == .failed }) {
            // Впереди упавшее: новое не обгоняет его — ждёт «Повторить» (уйдут все по порядку).
            o.state = .failed
            outbox.append(o)
        } else {
            outbox.append(o)
            startDrain()
        }
        syncOutboxStore()
        scrollToBottom()
    }

    /// «Повторить»: все упавшие уходят заново, по порядку (clientId не нужен — очередь общая).
    func retry(_ clientId: String) {
        for i in outbox.indices where outbox[i].state == .failed { outbox[i].state = .sending }
        startDrain()
    }

    func discard(_ clientId: String) {
        guard let o = outbox.first(where: { $0.clientId == clientId }) else { return }
        outbox.removeAll { $0.clientId == clientId }
        flushEchoes(forText: o.text, clientId: o.clientId)
        restoreToComposer(o)
        syncOutboxStore()
    }

    private func setState(_ clientId: String, _ s: ChatOutgoing.Phase) {
        if let i = outbox.firstIndex(where: { $0.clientId == clientId }) { outbox[i].state = s }
    }

    /// Соединить тексты через перевод строки (как joinDraft на Android).
    private static func joinDraft(_ cur: String, _ add: String) -> String {
        if cur.isEmpty { return add }
        if add.isEmpty { return cur }
        return "\(cur)\n\(add)"
    }

    /// Вернуть текст неотправленного в поле: ДОПИСАТЬ к набранному (не терять и не затирать), вернуть ответ.
    /// Идёт правка — в savedDraft (после неё он вернётся в поле).
    /// Текст из другой (закрывающейся) модели той же комнаты: дописать к черновику этого экрана.
    func restoreText(_ text: String) {
        guard !text.isEmpty, ownsSession else { return }
        restoreToComposer(ChatOutgoing(clientId: "restore", text: text, replyToId: nil, replyAuthor: nil))
        composer.persistDraftNow()
    }

    private func restoreToComposer(_ o: ChatOutgoing, dropReply: Bool = false) {
        var reply: CityChatMessage?
        if !dropReply, let rid = o.replyToId { reply = messages.first(where: { $0.id == rid && !$0.isGone }) }
        // П-90: упоминания возвращаются вместе с текстом — иначе «@Имя» без id сервер примет за чужой «@ник».
        for m in o.mentions where !composer.pickedMentions.contains(where: { $0.id == m.id }) {
            composer.pickedMentions.append(m)
        }
        if composer.editing != nil {
            composer.savedDraft = ChatRoomModel.joinDraft(composer.savedDraft ?? "", o.text)
            if composer.savedReply == nil { composer.savedReply = reply }
        } else {
            composer.draft = ChatRoomModel.joinDraft(composer.draft, o.text)
            if composer.replyTo == nil { composer.replyTo = reply }
        }
    }

    /// Ушли с экрана: упавшее и ждущее правил не должно пропасть вместе с экраном — в черновик комнаты.
    private func parkOutbox() {
        let parked = outbox.filter { $0.state == .failed || $0.state == .waitingRules }
        guard !parked.isEmpty else { return }
        outbox.removeAll { $0.state == .failed || $0.state == .waitingRules }
        for o in parked {
            flushEchoes(forText: o.text, clientId: o.clientId)
            if visible {
                restoreToComposer(o)
            } else {
                // Экран уже закрыт (возможно, комнату открыли заново новой моделью со своим черновиком):
                // дописываем к тому, что лежит в UserDefaults, а не затираем его своим.
                // Комната уже открыта другой моделью — её persistDraftNow затёрла бы дописанное в UserDefaults:
                // передаём текст открытому экрану, он допишет к своему полю.
                if ChatLive.isLive(roomId: roomId, cityId: cacheCityKey) {
                    let info: [String: Any] = ["room": roomId, "city": cacheCityKey, "text": o.text]
                    NotificationCenter.default.post(name: .ymChatRestoreText, object: info)
                } else {
                    composer.appendToStoredDraft(o.text)
                }
            }
        }
        if visible { composer.persistDraftNow() }
        syncOutboxStore()
    }

    private func parkOutboxIfLeft() {
        // Не ChatLive: при повторном входе ChatLive уже указывает на НОВУЮ модель той же комнаты,
        // и старая (ещё досылающая POST) не парковала бы упавшее. Смотрим, на экране ли именно эта модель.
        guard !screenOn, !visible else { return }
        parkOutbox()
    }

    // MARK: Неотправленное переживает выгрузку приложения

    private var outboxStoreKey: String { "\(CityChatCache.outboxPrefix)\(roomId).\(cacheCityKey)" }

    /// «Не отправлено» / «Ждёт правил» — в UserDefaults (с clientId: повтор после запуска не создаст дубль на сервере).
    /// Пусто — ключ убираем. Пока прежнее не поднято (outboxRestored), не пишем: не затереть сохранённое.
    private func syncOutboxStore() {
        guard outboxRestored, ownsSession else { return }
        let pending = outbox.filter { $0.state == .failed || $0.state == .waitingRules }
        if pending.isEmpty {
            // Не на экране, а комнату уже держит другая модель — общий ключ принадлежит ей.
            if !visible && ChatLive.isLive(roomId: roomId, cityId: cacheCityKey) { return }
            UserDefaults.standard.removeObject(forKey: outboxStoreKey)
            return
        }
        var arr: [[String: Any]] = []
        for o in pending {
            var d: [String: Any] = ["c": o.clientId, "t": o.text]
            if let r = o.replyToId { d["r"] = r }
            if let a = o.replyAuthor { d["a"] = a }
            if !o.mentions.isEmpty { d["m"] = o.mentions.map { ["i": $0.id, "n": $0.name] as [String: Any] } }
            arr.append(d)
        }
        UserDefaults.standard.set(arr, forKey: outboxStoreKey)
    }

    /// Старт: поднять неотправленное прошлого запуска как «Не отправлено» (Повторить / Убрать).
    private func restoreOutboxFromStore() {
        guard !outboxRestored else { return }
        outboxRestored = true
        guard ownsSession,
              let arr = UserDefaults.standard.array(forKey: outboxStoreKey) as? [[String: Any]] else { return }
        for d in arr {
            guard let c = d["c"] as? String, let t = d["t"] as? String, !t.isEmpty,
                  !outbox.contains(where: { $0.clientId == c }) else { continue }
            var o = ChatOutgoing(clientId: c, text: t, replyToId: d["r"] as? Int, replyAuthor: d["a"] as? String)
            if let ms = d["m"] as? [[String: Any]] {
                o.mentions = ms.compactMap { x in
                    guard let i = x["i"] as? Int, let n = x["n"] as? String, i > 0 else { return nil }
                    return CityChatMention(id: i, name: n)
                }
            }
            o.state = .failed
            outbox.append(o)
        }
    }

    // MARK: Очередь отправки

    private enum SendResult { case sent, failed, rules, rejected }

    private func startDrain() {
        guard drainTask == nil else { return }
        let t: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            await self.drain()
        }
        drainTask = t
    }

    /// Одна последовательная очередь: сервер проверяет текст до 4 с, при параллельных запросах id шли бы
    /// по порядку окончания проверки — «спасибо» обгоняло бы вопрос. Сбой — упавшее и всё за ним «Не отправлено».
    private func drain() async {
        while let next = outbox.first(where: { $0.state == .sending }) {
            if Task.isCancelled { return }   // сброс модели при смене аккаунта
            // Медленный режим: после успешной отправки ждём конца паузы, а не ловим 429 и не возвращаем текст в поле.
            await waitCooldown()
            if Task.isCancelled { return }
            let r = await deliver(next.clientId)
            if r == .failed {
                for i in outbox.indices where outbox[i].state == .sending { outbox[i].state = .failed }
            } else if r == .rules {
                for i in outbox.indices where outbox[i].state == .sending { outbox[i].state = .waitingRules }
            }
        }
        // Между последней проверкой и этим присваиванием нет await — новая отправка не потеряется.
        drainTask = nil
        syncOutboxStore()
        parkOutboxIfLeft()
    }

    /// Ждёт, пока composer.cooldown дойдёт до 0 (не дольше ~5 минут). Отмена задачи — выходим сразу.
    private func waitCooldown() async {
        var n = 0
        while composer.cooldown > 0 && n < 1200 && !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            n += 1
        }
    }

    /// Отправка с ТЕМ ЖЕ client_id при любом повторе (обрыв сети, правила приняты).
    private func deliver(_ clientId: String) async -> SendResult {
        guard let o = outbox.first(where: { $0.clientId == clientId }) else { return .rejected }
        let ep = epoch
        do {
            let m = try await ChatAPI.send(roomId: roomId, cityId: cityId, text: o.text, replyToId: o.replyToId, clientId: clientId,
                                         mentionIds: o.mentions.map { $0.id })
            guard ep == epoch else { return .rejected }   // аккаунт сменился: чужое сообщение в новую ленту не кладём
            outbox.removeAll { $0.clientId == clientId }
            hiddenEchoes.removeAll { $0.id == m.id }
            flushEchoes(forText: o.text, clientId: o.clientId, except: m.id)
            messages = ChatLogic.upsert(messages, [m])
            scrollToBottom()
            // Медленный режим: пауза начинается сразу после успешной отправки, а не после отказа сервера.
            if !isAdmin && room.slowModeSec > 0 { startCooldown(room.slowModeSec) }
            return .sent
        } catch let e as CityError {
            guard ep == epoch else { return .rejected }
            return handleSendError(e, o)
        } catch {
            guard ep == epoch else { return .rejected }
            return failOrConfirm(o)
        }
    }

    /// Не дошло, но эхо сообщения уже пришло опросом (сервер принял) — это успех: эхо в ленту, заглушку убрать.
    private func failOrConfirm(_ o: ChatOutgoing) -> SendResult {
        if hiddenEchoes.contains(where: { ChatLogic.isEcho($0, of: o) }) {
            outbox.removeAll { $0.clientId == o.clientId }
            flushEchoes(forText: o.text, clientId: o.clientId)
            scrollToBottom()
            if !isAdmin && room.slowModeSec > 0 { startCooldown(room.slowModeSec) }
            return .sent
        }
        setState(o.clientId, .failed)
        return .failed
    }

    private func handleSendError(_ e: CityError, _ o: ChatOutgoing) -> SendResult {
        // Нет сети / таймаут / 5xx (сообщение могло создаться) — «Повторить» тем же client_id: сервер вернёт то же.
        if e.isNetworkFailure || e.status >= 500 {
            return failOrConfirm(o)
        }
        if e.isRulesNotAccepted {
            overview?.rulesAccepted = false
            setState(o.clientId, .waitingRules)
            sheet = .rules
            return .rules
        }
        // Остальные отказы — сообщение не создано: вернуть текст (и ответ) в поле, показать причину сервера.
        outbox.removeAll { $0.clientId == o.clientId }
        flushEchoes(forText: o.text, clientId: o.clientId)
        // Круг У: 422 «сообщение, на которое отвечаете, не найдено» — ответ не возвращаем (иначе отказ по кругу), сообщение убираем из ленты.
        let replyGone = e.code == "validation" && o.replyToId != nil && e.message.contains("не найден")
        if replyGone, let rid = o.replyToId { messages.removeAll { $0.id == rid && $0.id != room.pinned?.id } }
        restoreToComposer(o, dropReply: replyGone)
        // П-90: отклонено проверкой — к тексту сервера добавляем подсказку, как переписать.
        if e.code == "ai_rejected", let hint = e.aiHint {
            toast = "\(e.message) \(hint)"
        } else {
            toast = e.message
        }
        if e.isSlowOrRate { startCooldown(max(1, e.retryAfter)) }
        if e.isMuted { Task { await reloadOverview(force: true) } }
        return .rejected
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
            if let o = overview, ownsSession { CityChatCache.shared.putOverview(o) }
            sheet = nil
            // Ждущие уходят общей очередью по порядку (см. drain). Если впереди лежит упавшее —
            // ждущие тоже «Не отправлено»: «Повторить» отправит всех по порядку, без обгона.
            let blocked = outbox.contains { $0.state == .failed }
            for i in outbox.indices where outbox[i].state == .waitingRules { outbox[i].state = blocked ? .failed : .sending }
            if !blocked { startDrain() }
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
        // П-90: срок правки — edit_until от сервера (ChatLogic.canEdit); без него — окно от created_at, как раньше.
        ChatLogic.canEdit(m, windowSec: limits.editWindowSec)
    }

    /// false — править нельзя (писать нельзя / окно правки вышло, тогда toast): экран ничего не меняет.
    @discardableResult
    func startEdit(_ m: CityChatMessage) -> Bool {
        guard composerBlockText == nil, !committingEdit else { return false }   // идёт сохранение прежней правки
        guard canEditNow(m) else {
            toast = "Время на правку вышло"
            return false
        }
        // Что было в поле (и на какое сообщение отвечали) — запомнить, вернуть после правки / отмены.
        if composer.editing == nil {
            composer.savedDraft = composer.draft
            composer.savedReply = composer.replyTo
        }
        composer.editing = m
        composer.replyTo = nil
        composer.draft = m.text ?? ""
        return true
    }

    func cancelEdit() {
        finishEdit()
    }

    private func finishEdit() {
        composer.editing = nil
        composer.draft = composer.savedDraft ?? ""
        composer.savedDraft = nil
        // Ответ, с которым начинали правку (и его ключ в UserDefaults), — вернуть, если сообщение ещё есть.
        if let r = composer.savedReply, messages.contains(where: { $0.id == r.id && !$0.isGone }) {
            composer.replyTo = r
        }
        composer.savedReply = nil
    }

    private func commitEdit(_ m: CityChatMessage, text: String) {
        guard !committingEdit else { return }
        committingEdit = true
        composer.savingEdit = true   // «✕» в плашке правки гасим, пока идёт PATCH
        let ep = epoch
        Task {
            defer {
                if ep == epoch { committingEdit = false; composer.savingEdit = false }
            }
            do {
                let upd = try await ChatAPI.edit(id: m.id, text: text)
                guard ep == epoch else { return }
                messages = ChatLogic.upsert(messages, [upd])
                // Идёт именно эта правка — закрываем; иначе (на случай гонки) не трогаем чужое поле.
                if composer.editing?.id == m.id { finishEdit() }
            } catch let e as CityError {
                guard ep == epoch else { return }
                toast = e.message
                // Круг У: сообщение скрыто/удалено — выйти из правки (вернуть черновик) и убрать его из ленты.
                if e.code == "message_not_found" { messages.removeAll { $0.id == m.id }; saveCache() }
                if e.code == "edit_window_closed" || e.code == "message_not_found", composer.editing?.id == m.id { cancelEdit() }
            } catch {
                guard ep == epoch else { return }
                toast = CityAPI.message(error)
            }
        }
    }

    /// false — писать нельзя (rules_not_accepted не запрет: правила покажутся при отправке).
    @discardableResult
    func startReply(_ m: CityChatMessage) -> Bool {
        guard composerBlockText == nil, !committingEdit else { return false }
        if composer.editing != nil { finishEdit() }
        composer.replyTo = m
        return true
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
        let before = messages[idx].reactions
        let on = !(before.first(where: { $0.emoji == emoji })?.mine ?? false)
        // П-90: больше reactions_per_user_max своих реакций на сообщение сервер не примет — не гоняем запрос.
        let cap = limits.reactionsPerUserMax
        if on, cap > 0, before.filter({ $0.mine }).count >= cap {
            toast = "Можно поставить не больше \(cap) \(Money.ruPlural(cap, "реакции", "реакций", "реакций"))"
            return
        }
        reactionBusy.insert(key)
        messages[idx].reactions = ChatLogic.toggled(before, emoji: emoji, on: on)
        Task {
            defer { reactionBusy.remove(key) }
            do {
                let upd = try await ChatAPI.react(id: mid, emoji: emoji, on: on)
                messages = ChatLogic.upsert(messages, [upd])
            } catch let e as CityError where e.status == 403 {
                // Решение сайта (П-92): житель с запретом писать — реакция 403. Откат, понятный текст,
                // кнопки реакций прячем; обзор перечитать (бан в me — поле ввода тоже закроется).
                if let i = messages.firstIndex(where: { $0.id == mid }) { messages[i].reactions = before }
                if e.isRulesNotAccepted {
                    overview?.rulesAccepted = false
                    sheet = .rules
                } else {
                    reactBanned = true
                    toast = e.isMuted || e.code.isEmpty ? "Вам временно запрещено писать в чат" : e.message
                    refreshOverviewThrottled()
                }
            } catch {
                if let ce = error as? CityError, ce.code == "message_not_found" {
                    // Круг У: сообщение удалено или старше окна — убрать из ленты.
                    messages.removeAll { $0.id == mid }
                    saveCache()
                } else if let i = messages.firstIndex(where: { $0.id == mid }) { messages[i].reactions = before }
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

    // MARK: П-90: упоминания, свои отклонённые, уведомления комнаты

    /// Подпись уровня уведомлений комнаты.
    static func notifyTitle(_ level: String) -> String {
        switch level {
        case "all": return "Все сообщения"
        case "none": return "Не уведомлять"
        default: return "Ответы и упоминания"
        }
    }

    /// Подсказка «@»: вызывать при каждом изменении черновика. Запрос с паузой 250 мс; нет «@запрос» в конце — подсказка прячется.
    func draftChangedForMentions(_ draft: String) {
        guard composer.editing == nil, composerBlockText == nil, draft != suppressMentionFor,
              let q = ChatLogic.mentionQuery(draft) else {
            mentionTask?.cancel()
            mentionTask = nil
            if !composer.mentionHits.isEmpty { composer.mentionHits = [] }
            return
        }
        mentionTask?.cancel()
        let rid = roomId
        let cid = cityId
        let t: Task<Void, Never> = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            let got = try? await ChatAPI.members(roomId: rid, cityId: cid, query: q)
            guard let self, !Task.isCancelled, let list = got else { return }
            // Пока шёл запрос, человек дописал / стёр — ответ устарел.
            guard ChatLogic.mentionQuery(self.composer.draft) == q else { return }
            self.composer.mentionHits = list
        }
        mentionTask = t
    }

    /// Выбрали жителя в подсказке: «@Имя » вместо набранного, id уйдёт в mention_ids.
    func pickMention(_ p: CityChatPerson) {
        let newDraft = ChatLogic.insertMention(composer.draft, name: p.name)
        suppressMentionFor = newDraft
        composer.draft = newDraft
        if !composer.pickedMentions.contains(where: { $0.id == p.id }) {
            composer.pickedMentions.append(CityChatMention(id: p.id, name: p.name))
        }
        composer.mentionHits = []
    }

    /// «Изменить и отправить снова»: draft_text своего скрытого сообщения — в поле ввода, серую плашку убираем.
    /// false — писать сейчас нельзя / текста нет.
    @discardableResult
    func reuseRejected(_ m: CityChatMessage) -> Bool {
        guard let t = m.draftText, !t.isEmpty, composerBlockText == nil, !committingEdit else { return false }
        restoreToComposer(ChatOutgoing(clientId: "restore", text: t, replyToId: nil, replyAuthor: nil, mentions: m.mentions))
        dropLocal(m)
        composer.persistDraftNow()
        return true
    }

    /// Уведомления комнаты: сразу на экране, ошибка — откат.
    func setNotifyLevel(_ level: String) {
        guard ChatRoom.notifyLevels.contains(level), level != room.notifyLevel else { return }
        let before = room.notifyLevel
        room.notifyLevel = level
        let ep = epoch
        Task {
            do {
                let got = try await ChatAPI.setNotify(roomId: roomId, cityId: cityId, level: level)
                guard ep == epoch else { return }
                room.notifyLevel = got
                // П-93: уровень выбран руками — беззвучный запасного пути (он держался на "none") снят.
                if ownsSession { CityChatMuteStore.shared.removeLocal(roomId: roomId, cityId: cityId ?? cacheCityKey) }
                if let i = overview?.rooms.firstIndex(where: { $0.id == roomId }) { overview?.rooms[i].notifyLevel = got }
                if let o = overview, ownsSession { CityChatCache.shared.putOverview(o) }
                toast = "Уведомления: \(ChatRoomModel.notifyTitle(got))"
            } catch {
                guard ep == epoch else { return }
                room.notifyLevel = before
                toast = CityAPI.message(error)
            }
        }
    }

    /// П-93: «Без звука на 1 час / 1 день / навсегда», «Включить звук». Сервер знает mute — его время;
    /// старый сервер — запасной путь (level none + локальный срок). Ошибка — экран как был, текст причины.
    func setMute(_ choice: CityChatMuteChoice) {
        guard !muteBusy, ownsSession else { return }
        muteBusy = true
        let ep = epoch
        let rid = roomId
        let cid = cityId
        let key = cityId ?? cacheCityKey
        let level = room.notifyLevel
        let t: Task<Void, Never> = Task { [weak self] in
            let out = await CityChatMuteSync.apply(choice, roomId: rid, cityId: cid, cityKey: key, currentLevel: level)
            guard let self else { return }
            self.muteBusy = false
            guard ep == self.epoch else { return }
            self.applyMuteOutcome(out)
        }
        _ = t
    }

    private func applyMuteOutcome(_ out: CityChatMuteOutcome) {
        guard out.ok else {
            toast = out.error ?? "Не удалось выполнить действие"
            return
        }
        room.applyMute(out)
        if let i = overview?.rooms.firstIndex(where: { $0.id == roomId }) { overview?.rooms[i].applyMute(out) }
        if let o = overview, ownsSession { CityChatCache.shared.putOverview(o) }
        // Локальная запись живёт вне room — экран перечитать явно (уровень мог не измениться).
        objectWillChange.send()
        toast = out.toast
    }

    /// Срок локального «без звука» вышел — вернуть прежний уровень (в фоне, раз за раз не дублируется).
    private func restoreMuteIfDue() {
        guard muteRestoreTask == nil, ownsSession, !CityChatMuteStore.shared.expiredLocal().isEmpty else { return }
        let t: Task<Void, Never> = Task { [weak self] in
            let any = await CityChatMuteSync.restoreDue()
            guard let self else { return }
            self.muteRestoreTask = nil
            if any {
                self.objectWillChange.send()
                self.spawnOverviewRefresh()
            }
        }
        muteRestoreTask = t
    }

    /// Закрыли «Скрытые жители»: кого-то вернули — перечитать ленту (updates старые сообщения не пришлёт).
    func blockedListChanged() {
        Task { await reloadFromServer() }
    }

    func submitReport(messageId: Int, reason: String, comment: String) async -> Bool {
        do {
            try await ChatAPI.report(id: messageId, reason: reason, comment: comment)
            toast = "Жалоба отправлена. Спасибо, мы проверим"
            return true
        } catch {
            // Круг У: сообщение удалено или старше окна — убрать из ленты и кэша.
            if let ce = error as? CityError, ce.code == "message_not_found" {
                messages.removeAll { $0.id == messageId }
                saveCache()
            }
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
