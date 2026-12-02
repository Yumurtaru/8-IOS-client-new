import Foundation

// Круг Н (П-103): чат покупателя с заведением до заказа — /api/v1/shops/{id|slug}/threads, /api/v1/shop-threads*.
// Образец — чат объявлений (AdChatModels.swift). Разбор — JSONSerialization через CityAPI.call
// (терпимо к типам, новое поле не ломает, нет поля — значение по умолчанию).
// Ручек ещё нет на сервере (404 у /unread) или раздел выключен (503) — функция тихо скрывается (ShopChatFeature).

/// Доступность чата с заведениями и значок непрочитанных (Профиль → «Сообщения заведениям»).
@MainActor
final class ShopChatFeature: ObservableObject {
    static let shared = ShopChatFeature()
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

    /// GET /shop-threads/unread. Гость — 0. 404/503 — функция скрывается; сеть — прежнее значение.
    func refreshUnread() async {
        guard Session.shared.isLoggedIn else { unread = 0; return }
        // Раздел скрыт (404/503) — перепроверяем не чаще раза в минуту: 503 бывает временным.
        guard available || Date().timeIntervalSince(unavailableAt) > 60, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let r = try await CityAPI.call("GET", "api/v1/shop-threads/unread")
            // module_on == false — модуль выключен на площадке: пункт скрываем. Нет поля — как раньше.
            if JSONLenient.bool(r.data["module_on"]) == false {
                markUnavailable()
                return
            }
            unread = max(0, CityJSON.int(r.data["unread"]))
            if !available { available = true }
        } catch is CancellationError {
        } catch {
            if let e = error as? CityError, e.status == 404 || e.status == 503 { markUnavailable() }
        }
    }
}

struct ShopThread: Identifiable, Hashable {
    var id = 0
    var shopId = 0
    var shopName = ""
    var shopSlug = ""
    var shopLogo: String?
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
        if let s = CityJSON.dict(d["shop"]) {
            shopId = CityJSON.int(s["id"])
            shopName = CityJSON.str(s["name"])
            shopSlug = CityJSON.str(s["slug"])
            shopLogo = CityJSON.optStr(s["logo_thumb"]) ?? CityJSON.optStr(s["logo"])
        }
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

    /// Заголовок переписки: название заведения (shop.name, иначе peer.name).
    var title: String {
        if !shopName.isEmpty { return shopName }
        if !peerName.isEmpty { return peerName }
        return "Заведение"
    }
}

struct ShopChatMessage: Identifiable, Hashable {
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
        // mine — главный признак; нет поля (маловероятно) — по from == "buyer" (мы покупатель).
        if d["mine"] != nil {
            mine = CityJSON.bool(d["mine"])
        } else {
            mine = CityJSON.str(d["from"]) == "buyer"
        }
        text = CityJSON.str(d["text"])
        clientId = CityJSON.optStr(d["client_id"])
        read = CityJSON.bool(d["read"])
        createdAt = CityJSON.optStr(d["created_at"])
    }
}

struct ShopThreadsPage {
    var items: [ShopThread] = []
    var page = 1
    var pages = 1
    var unreadTotal = 0
}

struct ShopChatHistory {
    var thread: ShopThread?
    var items: [ShopChatMessage] = []
    var hasMore = false
}

struct ShopChatSendResult {
    var message: ShopChatMessage?
    var thread: ShopThread?
}

enum ShopChatText {
    /// Причина закрытия переписки (подписи едины с Android).
    static func closedText(_ reason: String?) -> String {
        switch reason ?? "" {
        case "shop_unavailable": return "Заведение недоступно"
        case "shop_chat_off": return "Заведение не принимает сообщения"
        case "user_unavailable": return "Переписка недоступна"
        case "blocked_by_me": return "Вы заблокировали это заведение"
        case "blocked": return "Заведение ограничило переписку"
        default: return "Писать в этот диалог нельзя"
        }
    }

    static let reportReasons: [(String, String)] = [
        ("spam", "Спам"), ("fraud", "Мошенничество"), ("abuse", "Оскорбления"), ("other", "Другое"),
    ]
}

enum ShopChatAPI {
    /// Вызов с единым правилом «503 — раздел выключен → скрыть».
    private static func call(_ method: String, _ path: String, query: [String: String] = [:],
                             body: [String: Any]? = nil) async throws -> CityResponse {
        do {
            return try await CityAPI.call(method, path, query: query, body: body)
        } catch let e as CityError {
            if e.status == 503 { await MainActor.run { ShopChatFeature.shared.markUnavailable() } }
            throw e
        }
    }

    static func message(_ error: Error) -> String {
        CityAPI.message(error)
    }

    /// POST /shops/{id}/threads → диалог (создан или уже был).
    static func openThread(shopId: Int) async throws -> ShopThread {
        let r = try await call("POST", "api/v1/shops/\(shopId)/threads", body: [:])
        guard let t = CityJSON.dict(r.data["thread"]) else { throw CityError(message: "Не удалось открыть диалог") }
        return ShopThread(json: t)
    }

    static func threads(page: Int) async throws -> ShopThreadsPage {
        let q: [String: String] = ["page": String(Swift.max(1, page)), "per_page": "30"]
        let r = try await call("GET", "api/v1/shop-threads", query: q)
        var out = ShopThreadsPage()
        out.items = CityJSON.array(r.data["items"]).map { ShopThread(json: $0) }.filter { $0.id > 0 }
        out.page = Swift.max(1, CityJSON.int(r.data["page"]))
        out.pages = Swift.max(1, CityJSON.int(r.data["pages"]))
        out.unreadTotal = CityJSON.int(r.data["unread_total"])
        return out
    }

    static func history(threadId: Int, beforeId: Int = 0, afterId: Int = 0) async throws -> ShopChatHistory {
        var q: [String: String] = ["limit": "50"]
        if afterId > 0 { q["after_id"] = String(afterId) } else if beforeId > 0 { q["before_id"] = String(beforeId) }
        let r = try await call("GET", "api/v1/shop-threads/\(threadId)/messages", query: q)
        var out = ShopChatHistory()
        if let t = CityJSON.dict(r.data["thread"]) { out.thread = ShopThread(json: t) }
        out.items = CityJSON.array(r.data["items"]).map { ShopChatMessage(json: $0) }.filter { $0.id > 0 }
        out.hasMore = CityJSON.bool(r.data["has_more"])
        return out
    }

    /// Повтор с тем же clientId возвращает то же сообщение (created=false).
    static func send(threadId: Int, text: String, clientId: String) async throws -> ShopChatSendResult {
        let r = try await call("POST", "api/v1/shop-threads/\(threadId)/messages",
                               body: ["text": text, "client_id": clientId])
        var out = ShopChatSendResult()
        if let m = CityJSON.dict(r.data["message"]) { out.message = ShopChatMessage(json: m) }
        if let t = CityJSON.dict(r.data["thread"]) { out.thread = ShopThread(json: t) }
        return out
    }

    static func markRead(threadId: Int) async throws {
        _ = try await call("POST", "api/v1/shop-threads/\(threadId)/read", body: [:])
    }

    /// Возвращает новое blocked_by_me / can_write.
    static func block(threadId: Int, on: Bool) async throws -> (blockedByMe: Bool, canWrite: Bool) {
        let r = try await call("POST", "api/v1/shop-threads/\(threadId)/block", body: ["on": on])
        return (CityJSON.bool(r.data["blocked_by_me"]), CityJSON.bool(r.data["can_write"]))
    }

    static func report(threadId: Int, reason: String) async throws {
        _ = try await call("POST", "api/v1/shop-threads/\(threadId)/report", body: ["reason": reason])
    }
}
