import Foundation

// «Чат города» (А5459): модели ответов /api/v1/chat*. Разбор — толерантный (число или строка),
// все новые поля с дефолтом: старый сервер / неполный ответ приложение не роняют.
// Даты — ISO-строки как есть (форматирует CityJSON.clock / date).

struct ChatAuthor: Hashable {
    var id: Int?
    var name = ""
    var avatar: String?
    /// "admin" | "city" | nil
    var badge: String?

    init() {}
    init(json d: [String: Any]) {
        id = CityJSON.optInt(d["id"])
        name = CityJSON.str(d["name"])
        avatar = CityJSON.optStr(d["avatar"])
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
        timeLabel = ChatTime.stamp(createdAt)
        dayKey = ChatTime.dayKey(createdAt)
    }

    var isPending: Bool { status == "pending" }
    /// Сообщение надо убрать у себя: удалено, скрыто или текста нет.
    var isGone: Bool { !isRejectedMine && (status == "deleted" || status == "hidden" || text == nil) }
    /// Своё сообщение, не прошедшее проверку / скрытое: показываем серой плашкой со status_text.
    var isRejectedMine: Bool { mine && status == "hidden" && !(statusText ?? "").isEmpty }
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
    }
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

    init() {}
    init(json d: [String: Any]) {
        let t = CityJSON.int(d["text_max"])
        textMax = t > 0 ? t : 1000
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

    init() {}
    init(json d: [String: Any]) {
        cityId = CityJSON.int(d["city_id"])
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

    init(json d: [String: Any]) {
        messages = CityJSON.array(d["messages"]).map { CityChatMessage(json: $0) }.filter { $0.id > 0 }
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

    init(json d: [String: Any]) {
        messages = CityJSON.array(d["messages"]).map { CityChatMessage(json: $0) }.filter { $0.id > 0 }
        cursor = CityJSON.int(d["cursor"])
        online = CityJSON.int(d["online"])
        pollMs = CityJSON.int(d["poll_ms"])
        unreadTotal = CityJSON.int(d["unread_total"])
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
