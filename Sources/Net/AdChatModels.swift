import Foundation

// Круг И: «Чат объявлений» («Написать автору»), /api/v1/ad-threads*, /api/v1/ads/{id}/threads.
// Разбор — JSONSerialization через CityAPI.call (терпимо к типам, новое поле не ломает, нет поля — значение по умолчанию).
// Раздел выключен на сервере (503) или ручек ещё нет (404 у /unread) — функция тихо скрывается (AdChatFeature).

/// Подпись замороженного объявления (рубрику выключали — срок приостановлен).
enum AdFrozenText {
    static func line(daysLeft: Int?) -> String {
        if let n = daysLeft, n > 0 {
            return "Рубрика временно выключена — срок приостановлен (осталось \(n) дн.)"
        }
        return "Рубрика временно выключена — срок приостановлен"
    }
}

/// Доступность чата объявлений и значок непрочитанных.
@MainActor
final class AdChatFeature: ObservableObject {
    static let shared = AdChatFeature()
    @Published var available = true
    @Published var unread = 0
    private var busy = false
    private var unavailableAt = Date.distantPast
    private init() {}

    func markUnavailable() {
        if available { available = false }
        unread = 0
        unavailableAt = Date()
    }

    /// GET /ad-threads/unread. Гость — 0. 404/503 — функция скрывается; сеть — прежнее значение.
    func refreshUnread() async {
        guard Session.shared.isLoggedIn else { unread = 0; return }
        // Раздел скрыт (404/503) — перепроверяем не чаще раза в минуту: 503 бывает временным.
        guard available || Date().timeIntervalSince(unavailableAt) > 60, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let r = try await CityAPI.call("GET", "api/v1/ad-threads/unread")
            unread = max(0, CityJSON.int(r.data["unread"]))
            // 200 — раздел жив (прежний 503 был временным): кнопка «Написать автору» возвращается.
            if !available { available = true }
        } catch is CancellationError {
        } catch {
            if let e = error as? CityError, e.status == 404 || e.status == 503 { markUnavailable() }
        }
    }
}

struct AdThread: Identifiable, Hashable {
    var id = 0
    var adId = 0
    var adTitle = ""
    var adPrice: String?
    var adPhoto: String?
    var adStatus = ""
    var myRole = "buyer"
    var peerName = ""
    var lastText: String?
    var lastMine = false
    var lastAt: String?
    var unread = 0
    var canWrite = true
    var closed = false
    var closedReason: String?
    var blockedByMe = false
    var createdAt: String?

    init() {}

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        if let ad = CityJSON.dict(d["ad"]) {
            adId = CityJSON.int(ad["id"])
            adTitle = CityJSON.str(ad["title"])
            if let p = CityJSON.decimal(ad["price"]) { adPrice = Money.format(p) }
            adPhoto = CityJSON.optStr(ad["photo_thumb"]) ?? CityJSON.optStr(ad["photo"])
            adStatus = CityJSON.str(ad["status"])
        }
        myRole = CityJSON.str(d["my_role"]) == "seller" ? "seller" : "buyer"
        if let p = CityJSON.dict(d["peer"]) { peerName = CityJSON.str(p["name"]) }
        if let l = CityJSON.dict(d["last_message"]) {
            lastText = CityJSON.optStr(l["text"])
            lastMine = CityJSON.bool(l["mine"])
        }
        lastAt = CityJSON.optStr(d["last_message_at"])
        unread = CityJSON.int(d["unread"])
        let cw = d["can_write"]
        canWrite = cw == nil ? true : CityJSON.bool(cw)
        closed = CityJSON.bool(d["closed"])
        closedReason = CityJSON.optStr(d["closed_reason"])
        blockedByMe = CityJSON.bool(d["blocked_by_me"])
        createdAt = CityJSON.optStr(d["created_at"])
    }

    /// Заголовок переписки: имя собеседника, а если сервер не прислал — роль.
    var peerTitle: String {
        if !peerName.isEmpty { return peerName }
        return myRole == "buyer" ? "Автор объявления" : "Покупатель"
    }

    var adIsGone: Bool { adStatus == "deleted" }
}

struct AdChatMessage: Identifiable, Hashable {
    var id = 0
    var threadId = 0
    var mine = false
    var text = ""
    var clientId: String?
    var read = false
    var createdAt: String?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        threadId = CityJSON.int(d["thread_id"])
        mine = CityJSON.bool(d["mine"])
        text = CityJSON.str(d["text"])
        clientId = CityJSON.optStr(d["client_id"])
        read = CityJSON.bool(d["read"])
        createdAt = CityJSON.optStr(d["created_at"])
    }
}

struct AdThreadsPage {
    var items: [AdThread] = []
    var page = 1
    var pages = 1
    var unreadTotal = 0
}

struct AdChatHistory {
    var thread: AdThread?
    var items: [AdChatMessage] = []
    var hasMore = false
}

struct AdChatSendResult {
    var message: AdChatMessage?
    var thread: AdThread?
}

enum AdChatText {
    /// Причина закрытия переписки (подписи едины с Android).
    static func closedText(_ reason: String?) -> String {
        switch reason ?? "" {
        case "ad_gone": return "Объявление удалено"
        case "ad_inactive": return "Объявление снято с публикации"
        case "user_unavailable": return "Пользователь недоступен"
        case "blocked_by_me": return "Вы заблокировали этого пользователя"
        case "blocked": return "Пользователь ограничил переписку"
        default: return "Писать в этот диалог нельзя"
        }
    }

    static let reportReasons: [(String, String)] = [
        ("spam", "Спам"), ("fraud", "Мошенничество"), ("abuse", "Оскорбления"), ("other", "Другое"),
    ]
}

enum AdChatAPI {
    /// Вызов с единым правилом «503 — раздел выключен → скрыть».
    private static func call(_ method: String, _ path: String, query: [String: String] = [:],
                             body: [String: Any]? = nil) async throws -> CityResponse {
        do {
            return try await CityAPI.call(method, path, query: query, body: body)
        } catch let e as CityError {
            if e.status == 503 { await MainActor.run { AdChatFeature.shared.markUnavailable() } }
            throw e
        }
    }

    static func message(_ error: Error) -> String {
        CityAPI.message(error)
    }

    static func openThread(adId: Int) async throws -> AdThread {
        let r = try await call("POST", "api/v1/ads/\(adId)/threads", body: [:])
        guard let t = CityJSON.dict(r.data["thread"]) else { throw CityError(message: "Не удалось открыть диалог") }
        return AdThread(json: t)
    }

    static func threads(role: String, page: Int) async throws -> AdThreadsPage {
        var q: [String: String] = ["page": String(max(1, page)), "per_page": "30"]
        if role == "buyer" || role == "seller" { q["role"] = role }
        let r = try await call("GET", "api/v1/ad-threads", query: q)
        var out = AdThreadsPage()
        out.items = CityJSON.array(r.data["items"]).map { AdThread(json: $0) }.filter { $0.id > 0 }
        out.page = max(1, CityJSON.int(r.data["page"]))
        out.pages = max(1, CityJSON.int(r.data["pages"]))
        out.unreadTotal = CityJSON.int(r.data["unread_total"])
        return out
    }

    static func history(threadId: Int, beforeId: Int = 0, afterId: Int = 0) async throws -> AdChatHistory {
        var q: [String: String] = ["limit": "50"]
        if afterId > 0 { q["after_id"] = String(afterId) } else if beforeId > 0 { q["before_id"] = String(beforeId) }
        let r = try await call("GET", "api/v1/ad-threads/\(threadId)/messages", query: q)
        var out = AdChatHistory()
        if let t = CityJSON.dict(r.data["thread"]) { out.thread = AdThread(json: t) }
        out.items = CityJSON.array(r.data["items"]).map { AdChatMessage(json: $0) }.filter { $0.id > 0 }
        out.hasMore = CityJSON.bool(r.data["has_more"])
        return out
    }

    /// Повтор с тем же clientId возвращает то же сообщение (created=false).
    static func send(threadId: Int, text: String, clientId: String) async throws -> AdChatSendResult {
        let r = try await call("POST", "api/v1/ad-threads/\(threadId)/messages",
                               body: ["text": text, "client_id": clientId])
        var out = AdChatSendResult()
        if let m = CityJSON.dict(r.data["message"]) { out.message = AdChatMessage(json: m) }
        if let t = CityJSON.dict(r.data["thread"]) { out.thread = AdThread(json: t) }
        return out
    }

    static func markRead(threadId: Int) async throws {
        _ = try await call("POST", "api/v1/ad-threads/\(threadId)/read", body: [:])
    }

    /// Возвращает новое blocked_by_me / can_write.
    static func block(threadId: Int, on: Bool) async throws -> (blockedByMe: Bool, canWrite: Bool) {
        let r = try await call("POST", "api/v1/ad-threads/\(threadId)/block", body: ["on": on])
        return (CityJSON.bool(r.data["blocked_by_me"]), CityJSON.bool(r.data["can_write"]))
    }

    static func report(threadId: Int, reason: String) async throws {
        _ = try await call("POST", "api/v1/ad-threads/\(threadId)/report", body: ["reason": reason])
    }
}
