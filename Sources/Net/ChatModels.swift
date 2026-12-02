import Foundation

// «Чат города» (А5459): модели ответов /api/v1/chat*. Разбор — толерантный (число или строка),
// все новые поля с дефолтом: старый сервер / неполный ответ приложение не роняют.
// Даты — ISO-строки как есть (форматирует CityJSON.clock / date).

struct ChatAuthor: Hashable {
    var id: Int?
    var name = ""
    var avatar: String?
    /// П-90: превью 200 px (author.avatar_thumb); nil — старый сервер или файла нет, берём avatar.
    var avatarThumb: String?
    /// "admin" | "city" | nil
    var badge: String?

    init() {}
    init(json d: [String: Any]) {
        id = CityJSON.optInt(d["id"])
        name = CityJSON.str(d["name"])
        avatar = CityJSON.optStr(d["avatar"])
        avatarThumb = CityJSON.optStr(d["avatar_thumb"])
        badge = CityJSON.optStr(d["badge"])
    }

    /// Подпись бейджа: «Модератор» для admin, «Город» для city.
    var badgeLabel: String? {
        switch badge {
        case "admin": return "Модератор"
        case "city": return "Город"
        default: return nil
        }
    }
}

struct ChatReplyRef: Hashable {
    var id = 0
    var authorName = ""
    var text: String?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        authorName = CityJSON.str(d["author_name"])
        text = CityJSON.optStr(d["text"])
    }
}

struct ChatReaction: Hashable {
    var emoji = ""
    var count = 0
    var mine = false

    /// Для оптимистичного обновления реакции на экране (до ответа сервера).
    init(emoji: String, count: Int, mine: Bool) {
        self.emoji = emoji
        self.count = count
        self.mine = mine
    }

    init(json d: [String: Any]) {
        emoji = CityJSON.str(d["emoji"])
        count = CityJSON.int(d["count"])
        mine = CityJSON.bool(d["mine"])
    }
}

/// П-90: упомянутый житель в сообщении ({"id":7,"name":"Анна К."}).
struct CityChatMention: Hashable {
    var id = 0
    var name = ""

    init(id: Int, name: String) {
        self.id = id
        self.name = name
    }

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        name = CityJSON.str(d["name"])
    }
}

/// П-90: житель из подсказки «@» (members) и из списка скрытых (blocked): id, имя, аватар.
struct CityChatPerson: Identifiable, Hashable {
    var id = 0
    var name = ""
    var avatar: String?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        name = CityJSON.str(d["name"])
        avatar = CityJSON.optStr(d["avatar"])
    }

    var author: ChatAuthor {
        var a = ChatAuthor()
        a.id = id
        a.name = name
        a.avatar = avatar
        return a
    }
}

struct CityChatMessage: Identifiable, Hashable {
    var id = 0
    var roomId = 0
    var seq = 0
    var author = ChatAuthor()
    /// nil у deleted / hidden — убрать у себя.
    var text: String?
    var replyTo: ChatReplyRef?
    var reactions: [ChatReaction] = []
    /// published | pending | deleted | hidden
    var status = "published"
    var statusText: String?
    var createdAt = ""
    var editedAt: String?
    var mine = false
    var canEdit = false
    var canDelete = false
    /// П-90: client_id у своих (точная склейка с «Отправляется…»); nil — чужое или старый сервер.
    var clientId: String?
    /// П-90: упомянутые жители и «упомянули меня» (подсветка).
    var mentions: [CityChatMention] = []
    var mentionsMe = false
    /// П-90: до какого момента можно править (ISO); nil — нет поля / править нельзя.
    var editUntil: String?
    /// П-90: текст своего скрытого / отклонённого сообщения — «Изменить и отправить снова».
    var draftText: String?
    /// П-92: подсказка автору, почему не прошло проверку («Перепишите мягче…»); nil — нет поля.
    var statusHint: String?
    /// Подпись серой плашки своего скрытого: текст сервера, а если его нет (фоновая проверка ИИ
    /// прислала только hidden + draft_text) — «Не прошло проверку».
    var rejectedLabel: String {
        let s = (statusText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Не прошло проверку" : s
    }
    /// Считаются один раз при разборе (пузырь не форматирует дату при каждой перерисовке):
    /// «16:40» / «01.12 16:40» и ключ дня «2026-12-01» для разделителей дат.
    var timeLabel = ""
    var dayKey = ""

    init() {}
    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        roomId = CityJSON.int(d["room_id"])
        seq = CityJSON.int(d["seq"])
        if let a = CityJSON.dict(d["author"]) { author = ChatAuthor(json: a) }
        text = CityJSON.optStr(d["text"])
        if let r = CityJSON.dict(d["reply_to"]) { replyTo = ChatReplyRef(json: r) }
        reactions = CityJSON.array(d["reactions"]).map { ChatReaction(json: $0) }.filter { !$0.emoji.isEmpty }
        let st = CityJSON.str(d["status"])
        status = st.isEmpty ? "published" : st
        statusText = CityJSON.optStr(d["status_text"])
        createdAt = CityJSON.str(d["created_at"])
        editedAt = CityJSON.optStr(d["edited_at"])
        mine = CityJSON.bool(d["mine"])
        canEdit = CityJSON.bool(d["can_edit"])
        canDelete = CityJSON.bool(d["can_delete"])
        if let c = CityJSON.optStr(d["client_id"]), !c.isEmpty { clientId = c }
        mentions = CityJSON.array(d["mentions"]).map { CityChatMention(json: $0) }.filter { $0.id > 0 && !$0.name.isEmpty }
        mentionsMe = CityJSON.bool(d["mentions_me"])
        editUntil = CityJSON.optStr(d["edit_until"])
        if let t = CityJSON.optStr(d["draft_text"]), !t.isEmpty { draftText = t }
        if let h = CityJSON.optStr(d["status_hint"]), !h.isEmpty { statusHint = h }
        timeLabel = ChatTime.stamp(createdAt)
        dayKey = ChatTime.dayKey(createdAt)
    }

    var isPending: Bool { status == "pending" }
    /// Сообщение надо убрать у себя: удалено, скрыто или текста нет.
    var isGone: Bool { !isRejectedMine && (status == "deleted" || status == "hidden" || text == nil) }
    /// Своё сообщение, не прошедшее проверку / скрытое: показываем серой плашкой со status_text.
    /// Решение сайта (П-92): ИИ проверяет в фоне и присылает своё hidden с draft_text — без status_text
    /// оно не должно исчезать молча, поэтому плашка и при одном draft_text.
    var isRejectedMine: Bool {
        mine && status == "hidden" && (!(statusText ?? "").isEmpty || !(draftText ?? "").isEmpty)
    }
}

struct ChatLastMessage: Hashable {
    var id = 0
    var authorName = ""
    var text = ""
    var createdAt = ""

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        authorName = CityJSON.str(d["author_name"])
        text = CityJSON.str(d["text"])
        createdAt = CityJSON.str(d["created_at"])
    }
}

struct ChatRoom: Identifiable, Hashable {
    var id = 0
    var slug = ""
    var title = ""
    var description: String?
    var icon = "💬"
    var readOnly = false
    var slowModeSec = 0
    var sort = 0
    var unread = 0
    var online = 0
    var lastMessage: ChatLastMessage?
    var pinned: CityChatMessage?
    var canWrite = true
    /// П-90: сколько секунд осталось до следующего сообщения (медленный режим), 0 — нет / старый сервер.
    var slowModeLeftSec = 0
    /// П-90: "all" | "mentions" | "none"; по умолчанию "mentions".
    var notifyLevel = "mentions"
    /// П-93: беззвучный режим от сервера (ISO или nil / навсегда). notifyMuteKnown — ключи пришли
    /// (новый сервер); нет ключей — старый сервер, работает локальная запись (CityChatMuteStore).
    var notifyMuteUntil: String?
    var notifyMuteForever = false
    var notifyMuteKnown = false

    init() {}
    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        slug = CityJSON.str(d["slug"])
        title = CityJSON.str(d["title"])
        description = CityJSON.optStr(d["description"])
        let ic = CityJSON.str(d["icon"])
        icon = ic.isEmpty ? "💬" : ic
        readOnly = CityJSON.bool(d["read_only"])
        slowModeSec = CityJSON.int(d["slow_mode_sec"])
        sort = CityJSON.int(d["sort"])
        unread = CityJSON.int(d["unread"])
        online = CityJSON.int(d["online"])
        if let l = CityJSON.dict(d["last_message"]) { lastMessage = ChatLastMessage(json: l) }
        if let p = CityJSON.dict(d["pinned"]) { pinned = CityChatMessage(json: p) }
        canWrite = JSONLenient.bool(d["can_write"]) ?? true
        slowModeLeftSec = max(0, CityJSON.int(d["slow_mode_left_sec"]))
        if let n = CityJSON.optStr(d["notify_level"]), ChatRoom.notifyLevels.contains(n) { notifyLevel = n }
        notifyMuteKnown = d["notify_mute_until"] != nil || d["notify_mute_forever"] != nil
        notifyMuteUntil = CityJSON.optStr(d["notify_mute_until"])
        notifyMuteForever = CityJSON.bool(d["notify_mute_forever"])
    }

    static let notifyLevels = ["all", "mentions", "none"]
}

struct ChatMe: Hashable {
    var canWrite = true
    var reason: String?
    var code: String?
    var mutedUntil: String?
    var isAdmin = false

    init() {}
    init(json d: [String: Any]) {
        canWrite = JSONLenient.bool(d["can_write"]) ?? true
        reason = CityJSON.optStr(d["reason"])
        code = CityJSON.optStr(d["code"])
        mutedUntil = CityJSON.optStr(d["muted_until"])
        isAdmin = CityJSON.bool(d["is_admin"])
    }
}

struct ChatLimits: Hashable {
    var textMax = 1000
    var editWindowSec = 300
    var reactions: [String] = []
    /// П-90: максимум строк (было зашито 15), правок на сообщение и реакций на жителя в сообщении.
    /// 0 у правок / реакций — сервер не прислал, клиент не ограничивает.
    var maxLines = 15
    var editsMax = 0
    var reactionsPerUserMax = 0
    /// Жителям видны сообщения только за последние N дней (limits.visible_days, число или строка).
    /// 0 — без ограничения (старый сервер поля не шлёт).
    var visibleDays = 0

    init() {}
    init(json d: [String: Any]) {
        let t = CityJSON.int(d["text_max"])
        textMax = t > 0 ? t : 1000
        let ml = CityJSON.int(d["max_lines"])
        if ml > 0 { maxLines = ml }
        editsMax = max(0, CityJSON.int(d["edits_max"]))
        reactionsPerUserMax = max(0, CityJSON.int(d["reactions_per_user_max"]))
        visibleDays = max(0, CityJSON.int(d["visible_days"]))
        editWindowSec = CityJSON.int(d["edit_window_sec"])
        if let list = d["reactions"] as? [Any] {
            reactions = list.compactMap { CityJSON.optStr($0) }
        }
    }
}

struct ChatOverview {
    var cityId = 0
    var rulesVersion = 1
    var rulesText = ""
    var rulesAccepted = false
    var me = ChatMe()
    var limits = ChatLimits()
    var activePollMs = 3000
    var backgroundPollMs = 30000
    /// Канал мгновенной доставки (realtime.channel, напр. "chat:3"); nil — старый сервер или выключено.
    var realtimeChannel: String?
    /// Страховочный опрос при живом сокете (poll.realtime_ms); 0 — не передан.
    var realtimePollMs = 0
    var rooms: [ChatRoom] = []
    /// П-90: непрочитанное по всем комнатам (unread_total); 0 — нет поля.
    var unreadTotal = 0
    /// П-93: непрочитанное без беззвучных комнат (unread_total_audible, для значка); nil — старый сервер.
    var unreadTotalAudible: Int?

    init() {}
    init(json d: [String: Any]) {
        cityId = CityJSON.int(d["city_id"])
        unreadTotal = max(0, CityJSON.int(d["unread_total"]))
        if let a = CityJSON.optInt(d["unread_total_audible"]) { unreadTotalAudible = max(0, a) }
        if let r = CityJSON.dict(d["rules"]) {
            rulesVersion = max(1, CityJSON.int(r["version"]))
            rulesText = CityJSON.str(r["text"])
            rulesAccepted = CityJSON.bool(r["accepted"])
        }
        if let m = CityJSON.dict(d["me"]) { me = ChatMe(json: m) }
        if let l = CityJSON.dict(d["limits"]) { limits = ChatLimits(json: l) }
        if let p = CityJSON.dict(d["poll"]) {
            let a = CityJSON.int(p["active_ms"])
            if a > 0 { activePollMs = a }
            let b = CityJSON.int(p["background_ms"])
            if b > 0 { backgroundPollMs = b }
            let rt = CityJSON.int(p["realtime_ms"])
            if rt > 0 { realtimePollMs = rt }
        }
        if let rtd = CityJSON.dict(d["realtime"]), let ch = CityJSON.optStr(rtd["channel"]), !ch.isEmpty {
            realtimeChannel = ch
        }
        rooms = CityJSON.array(d["rooms"]).map { ChatRoom(json: $0) }.filter { $0.id > 0 }
    }
}

struct ChatHistory {
    var messages: [CityChatMessage] = []
    var hasMore = false
    var cursor = 0
    var lastReadId = 0
    /// П-90: режим after_id — есть ещё новее страницы (has_more_after); без поля — false.
    var hasMoreAfter = false
    /// Сервер знает after_id (новый сервер шлёт has_more_after всегда; старый — нет поля).
    var afterMode = false

    init(json d: [String: Any]) {
        messages = CityJSON.array(d["messages"]).map { CityChatMessage(json: $0) }.filter { $0.id > 0 }
        hasMoreAfter = CityJSON.bool(d["has_more_after"])
        afterMode = d["has_more_after"] != nil && !(d["has_more_after"] is NSNull)
        hasMore = CityJSON.bool(d["has_more"])
        cursor = CityJSON.int(d["cursor"])
        lastReadId = CityJSON.int(d["last_read_id"])
    }
}

struct ChatUpdates {
    var messages: [CityChatMessage] = []
    var cursor = 0
    var online = 0
    var pollMs = 0
    var unreadTotal = 0
    /// П-90: упёрлись в 200 строк — повторить сразу.
    var hasMore = false
    /// П-90: состояние комнаты (закреп, режим, право писать); nil — старый сервер.
    var room: CityChatRoomState?

    init(json d: [String: Any]) {
        messages = CityJSON.array(d["messages"]).map { CityChatMessage(json: $0) }.filter { $0.id > 0 }
        cursor = CityJSON.int(d["cursor"])
        online = CityJSON.int(d["online"])
        pollMs = CityJSON.int(d["poll_ms"])
        unreadTotal = CityJSON.int(d["unread_total"])
        hasMore = CityJSON.bool(d["has_more"])
        if let r = CityJSON.dict(d["room"]) { room = CityChatRoomState(json: r) }
    }
}

/// П-90: updates.room — то, что меняется в комнате без перезахода. Поле нет в ответе — nil (не трогаем).
struct CityChatRoomState: Equatable {
    /// pinnedKnown: ключ pinned_message_id пришёл (null внутри — закрепа нет).
    var pinnedKnown = false
    var pinnedMessageId: Int?
    var readOnly: Bool?
    var slowModeSec: Int?
    var slowModeLeftSec = 0
    var canWrite: Bool?
    var mutedUntil: String?
    var mutedKnown = false
    /// П-93: беззвучный режим комнаты (не путать с mutedUntil — это бан модератора).
    var notifyMuteKnown = false
    var notifyMuteUntil: String?
    var notifyMuteForever = false

    init(json d: [String: Any]) {
        pinnedKnown = d["pinned_message_id"] != nil
        if let p = CityJSON.optInt(d["pinned_message_id"]), p > 0 { pinnedMessageId = p }
        readOnly = JSONLenient.bool(d["read_only"])
        slowModeSec = CityJSON.optInt(d["slow_mode_sec"])
        slowModeLeftSec = max(0, CityJSON.int(d["slow_mode_left_sec"]))
        canWrite = JSONLenient.bool(d["can_write"])
        mutedKnown = d["muted_until"] != nil
        mutedUntil = CityJSON.optStr(d["muted_until"])
        notifyMuteKnown = d["notify_mute_until"] != nil || d["notify_mute_forever"] != nil
        notifyMuteUntil = CityJSON.optStr(d["notify_mute_until"])
        notifyMuteForever = CityJSON.bool(d["notify_mute_forever"])
    }
}

/// П-93: ответ POST rooms/{id}/notify с mute. serverMode — сервер знает беззвучный режим (ключи есть в ответе);
/// нет ключей — старый сервер, клиент идёт запасным путём (CityChatMuteSync).
struct CityChatMuteReply {
    var serverMode = false
    var until: String?
    var forever = false
    var level: String?

    init(json d: [String: Any]) {
        serverMode = d["notify_mute_until"] != nil || d["notify_mute_forever"] != nil
        until = CityJSON.optStr(d["notify_mute_until"])
        forever = CityJSON.bool(d["notify_mute_forever"])
        if let l = CityJSON.optStr(d["level"]), ChatRoom.notifyLevels.contains(l) { level = l }
    }
}

/// П-90: ответ поиска по комнате.
struct CityChatSearchPage {
    var messages: [CityChatMessage] = []
    var hasMore = false

    init(json d: [String: Any]) {
        messages = CityJSON.array(d["messages"]).map { CityChatMessage(json: $0) }.filter { $0.id > 0 }
        hasMore = CityJSON.bool(d["has_more"])
    }
}

/// Причины жалобы (коды — как на сервере).
struct ChatReportReason: Identifiable, Hashable {
    let code: String
    let label: String
    var id: String { code }

    static let all: [ChatReportReason] = [
        ChatReportReason(code: "insult", label: "Оскорбление"),
        ChatReportReason(code: "profanity", label: "Мат"),
        ChatReportReason(code: "spam", label: "Спам"),
        ChatReportReason(code: "fraud", label: "Мошенничество"),
        ChatReportReason(code: "personal", label: "Личные данные"),
        ChatReportReason(code: "other", label: "Другое"),
    ]
}

// MARK: - Чистая логика (без сети и экрана)

enum ChatLogic {
    /// Слить пришедшие сообщения в список по id: новое заменяет старое, удалённые / скрытые /
    /// без текста — убираются. Результат отсортирован по id (по возрастанию).
    static func upsert(_ list: [CityChatMessage], _ incoming: [CityChatMessage]) -> [CityChatMessage] {
        // Быстрый путь: все пришедшие новее последнего в списке, без дублей и удалённых — просто дописать.
        if !incoming.isEmpty {
            let lastId = list.last?.id ?? 0
            if incoming.allSatisfy({ $0.id > lastId && !$0.isGone }) && Set(incoming.map { $0.id }).count == incoming.count {
                var out = list
                out.append(contentsOf: incoming.sorted { $0.id < $1.id })
                return out
            }
        }
        var byId: [Int: CityChatMessage] = [:]
        for m in list { byId[m.id] = m }
        for m in incoming {
            // Защита по seq: более старую версию поверх загруженной не кладём.
            if let old = byId[m.id], old.seq > 0, m.seq > 0, m.seq < old.seq { continue }
            if m.isGone { byId[m.id] = nil } else { byId[m.id] = m }
        }
        return byId.values.sorted { $0.id < $1.id }
    }

    /// Сообщение из updates НЕ вставляем в список: есть ещё история (hasMore), оно старше самого
    /// раннего загруженного и в списке его нет (реакция/правка старого сообщения поднимает seq).
    static func isStaleOutsideWindow(_ list: [CityChatMessage], _ m: CityChatMessage, hasMore: Bool) -> Bool {
        guard hasMore, let first = list.first?.id else { return false }
        return m.id < first && !list.contains(where: { $0.id == m.id })
    }

    /// upsert для сообщений из updates: старые вне окна пропускаются (см. isStaleOutsideWindow).
    static func upsertLive(_ list: [CityChatMessage], _ incoming: [CityChatMessage], hasMore: Bool) -> [CityChatMessage] {
        let kept = incoming.filter { !isStaleOutsideWindow(list, $0, hasMore: hasMore) }
        return upsert(list, kept)
    }

    /// Текст как после серверной CityFeed::cleanText: CRLF/CR в LF, без управляющих (кроме \t и \n),
    /// "[ \t]+\n" в "\n", "\n{3,}" в "\n\n", trim. Для сравнения своих сообщений с эхом из updates.
    static func normalizeText(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var scalars = String.UnicodeScalarView()
        for u in t.unicodeScalars {
            let v = u.value
            if v <= 0x08 || v == 0x0B || v == 0x0C || (v >= 0x0E && v <= 0x1F) || v == 0x7F { continue }
            scalars.append(u)
        }
        t = String(scalars)
        t = t.replacingOccurrences(of: "[ \\t]+\\n", with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Длина как у сервера (mb_strlen): в кодовых точках Unicode, а не в графемах.
    static func textLength(_ s: String) -> Int { s.unicodeScalars.count }

    /// Id первого чужого сообщения после last_read_id — перед ним рисуется «Новые сообщения».
    static func firstNewId(_ list: [CityChatMessage], lastReadId: Int) -> Int? {
        guard lastReadId > 0 else { return nil }
        return list.first(where: { $0.id > lastReadId && !$0.mine && !$0.isRejectedMine })?.id
    }

    /// Показывать счётчик символов: от 70 % лимита.
    static func showCounter(count: Int, max: Int) -> Bool {
        max > 0 && count * 10 >= max * 7
    }

    /// Реакции после нажатия на экране (до ответа сервера): +1 / -1, пустая — убирается.
    static func toggled(_ list: [ChatReaction], emoji: String, on: Bool) -> [ChatReaction] {
        var out = list
        if let i = out.firstIndex(where: { $0.emoji == emoji }) {
            out[i].mine = on
            out[i].count = max(0, out[i].count + (on ? 1 : -1))
            if out[i].count == 0 { out.remove(at: i) }
        } else if on {
            out.append(ChatReaction(emoji: emoji, count: 1, mine: true))
        }
        return out
    }

    /// Минимальный id (для before_id); 0 — список пуст.
    static func minId(_ list: [CityChatMessage]) -> Int { list.first?.id ?? 0 }

    /// Сообщение старше N×24 ч (по created_at)? days <= 0 — ограничения нет; дата не разобралась — не старое
    /// (лучше показать лишнее, чем потерять сообщение из-за формата).
    static func isAged(_ m: CityChatMessage, days: Int, now: Date = Date()) -> Bool {
        guard days > 0, let d = CityJSON.date(m.createdAt) else { return false }
        return now.timeIntervalSince(d) > Double(days) * 86_400
    }

    /// Убрать из списка сообщения старше N дней (сервер их жителям больше не отдаёт), кроме закреплённого keepId.
    static func dropAged(_ list: [CityChatMessage], days: Int, keepId: Int?, now: Date = Date()) -> [CityChatMessage] {
        guard days > 0 else { return list }
        return list.filter { $0.id == keepId || !isAged($0, days: days, now: now) }
    }

    /// «дня» после 1, 21, 31…; иначе «дней» (родительный падеж после «старше»).
    static func daysGenitive(_ n: Int) -> String {
        (n % 10 == 1 && n % 100 != 11) ? "дня" : "дней"
    }

    /// Подпись вверху истории: «Сообщения старше 3 дней скрываются». days <= 0 — nil (ограничения нет).
    static func ageLimitNote(days: Int) -> String? {
        guard days > 0 else { return nil }
        return "Сообщения старше \(days) \(daysGenitive(days)) скрываются"
    }

    /// П-90: эхо m из updates — это моё неподтверждённое сообщение o? Есть client_id у сообщения —
    /// сравниваем ТОЛЬКО его (точная склейка); нет (старый сервер / старое сообщение) — запасной путь по тексту.
    static func isEcho(_ m: CityChatMessage, of o: ChatOutgoing) -> Bool {
        if let c = m.clientId, !c.isEmpty { return c == o.clientId }
        return normalizeText(m.text ?? "") == normalizeText(o.text)
    }

    /// П-90: можно ли ещё править. Есть edit_until от сервера — по нему (с запасом 2 с на сеть), иначе по окну
    /// от created_at (запасной путь, как раньше). Дата не разобралась — доверяем can_edit.
    static func canEdit(_ m: CityChatMessage, windowSec: Int, now: Date = Date()) -> Bool {
        guard m.canEdit else { return false }
        if let u = m.editUntil, let d = CityJSON.date(u) { return now.timeIntervalSince(d) < -2 }
        guard windowSec > 0, let d = CityJSON.date(m.createdAt) else { return true }
        return now.timeIntervalSince(d) < Double(windowSec - 10)
    }

    /// Подсказка «@» в конце черновика: текст после последней «@», если она стоит в начале слова,
    /// без перевода строки, не длиннее 30 знаков и не больше одного пробела (имя вида «Анна К.»). Иначе nil.
    static func mentionQuery(_ draft: String) -> String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at != draft.startIndex {
            let prev = draft[draft.index(before: at)]
            if !prev.isWhitespace { return nil }
        }
        let tail = String(draft[draft.index(after: at)...])
        if tail.contains("\n") || tail.count > 30 { return nil }
        if tail.filter({ $0 == " " }).count > 1 { return nil }
        return tail
    }

    /// Подставить выбранного жителя вместо «@запрос» в конце черновика: «…@Анна К. ».
    static func insertMention(_ draft: String, name: String) -> String {
        guard let at = draft.lastIndex(of: "@") else { return draft }
        return "\(String(draft[..<at]))@\(name) "
    }

    /// Упоминания, которые реально остались в тексте (стёр «@Имя» — id не шлём), не больше 5, без повторов.
    static func activeMentions(_ picked: [CityChatMention], in text: String) -> [CityChatMention] {
        var out: [CityChatMention] = []
        for p in picked where text.contains("@\(p.name)") && !out.contains(where: { $0.id == p.id }) {
            out.append(p)
            if out.count >= 5 { break }
        }
        return out
    }
}

/// Markdown-лайт правил: **жирный**, строки «- » — список.
enum ChatMarkdown {
    static func lines(_ text: String) -> [AttributedString] {
        var out: [AttributedString] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            var line = raw
            var bullet = false
            if line.hasPrefix("- ") { line = String(line.dropFirst(2)); bullet = true }
            var a = AttributedString()
            if bullet { a.append(AttributedString("• ")) }
            let parts = line.components(separatedBy: "**")
            for (i, p) in parts.enumerated() {
                if p.isEmpty { continue }
                var seg = AttributedString(p)
                if i % 2 == 1 { seg.inlinePresentationIntent = .stronglyEmphasized }
                a.append(seg)
            }
            out.append(a)
        }
        return out
    }
}
