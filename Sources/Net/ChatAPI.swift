import Foundation

// Клиент ручек «Чат города» (/api/v1/chat*, А5459). Разбор конверта v1 и CityError — из CityAPI.
// Курсор берётся ТОЛЬКО из history / updates, не из ответов своих POST.

extension CityError {
    /// Запрос не дошёл (нет сети / таймаут): CityAPI.call отдаёт такую ошибку без кода и статуса.
    /// Отправку в этом случае повторяем ТЕМ ЖЕ client_id.
    var isNetworkFailure: Bool { status == 0 && code.isEmpty && !needsLogin }
    var isSlowOrRate: Bool { code == "slow_mode" || code == "rate_limited" }
    var isMuted: Bool { code == "muted" }

    /// details.retry_after (секунды): число или строка.
    var retryAfter: Int {
        let n = JSONLenient.int(details["retry_after"]) ?? 0
        return max(0, min(n, 3600))
    }

    /// details.until — ISO-строка.
    var mutedUntil: String? { CityJSON.optStr(details["until"]) }
}

enum ChatAPI {
    private static func cityQuery(_ cityId: Int?) -> [String: String] {
        if let c = cityId, c > 0 { return ["city_id": String(c)] }
        return [:]
    }

    private static func cityBody(_ cityId: Int?) -> [String: Any] {
        if let c = cityId, c > 0 { return ["city_id": c] }
        return [:]
    }

    static func overview(cityId: Int?) async throws -> ChatOverview {
        let r = try await CityAPI.call("GET", "api/v1/chat", query: cityQuery(cityId))
        return ChatOverview(json: r.data)
    }

    static func history(roomId: Int, cityId: Int?, beforeId: Int, limit: Int = 30) async throws -> ChatHistory {
        var q = cityQuery(cityId)
        q["limit"] = String(max(1, min(50, limit)))
        if beforeId > 0 { q["before_id"] = String(beforeId) }
        let r = try await CityAPI.call("GET", "api/v1/chat/rooms/\(roomId)/messages", query: q)
        return ChatHistory(json: r.data)
    }

    static func updates(roomId: Int, cityId: Int?, cursor: Int) async throws -> ChatUpdates {
        var q = cityQuery(cityId)
        q["cursor"] = String(max(0, cursor))
        let r = try await CityAPI.call("GET", "api/v1/chat/rooms/\(roomId)/updates", query: q)
        return ChatUpdates(json: r.data)
    }

    /// 201 (создано) и 200 (повтор того же client_id) — одинаково: возвращаем сообщение.
    static func send(roomId: Int, cityId: Int?, text: String, replyToId: Int?, clientId: String) async throws -> CityChatMessage {
        var b = cityBody(cityId)
        b["text"] = text
        b["client_id"] = clientId
        if let r = replyToId, r > 0 { b["reply_to_id"] = r }
        let r = try await CityAPI.call("POST", "api/v1/chat/rooms/\(roomId)/messages", body: b)
        return try message(r)
    }

    static func edit(id: Int, text: String) async throws -> CityChatMessage {
        let r = try await CityAPI.call("PATCH", "api/v1/chat/messages/\(id)", body: ["text": text])
        return try message(r)
    }

    static func delete(id: Int) async throws -> CityChatMessage {
        let r = try await CityAPI.call("DELETE", "api/v1/chat/messages/\(id)")
        return try message(r)
    }

    static func react(id: Int, emoji: String, on: Bool) async throws -> CityChatMessage {
        let r = try await CityAPI.call("POST", "api/v1/chat/messages/\(id)/react", body: ["emoji": emoji, "on": on])
        return try message(r)
    }

    static func report(id: Int, reason: String, comment: String) async throws {
        var b: [String: Any] = ["reason": reason]
        let c = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { b["comment"] = String(c.prefix(300)) } else { b["comment"] = NSNull() }
        _ = try await CityAPI.call("POST", "api/v1/chat/messages/\(id)/report", body: b)
    }

    static func markRead(roomId: Int, cityId: Int?, lastId: Int) async throws -> Int {
        var b = cityBody(cityId)
        b["last_id"] = lastId
        let r = try await CityAPI.call("POST", "api/v1/chat/rooms/\(roomId)/read", body: b)
        return CityJSON.int(r.data["unread"])
    }

    static func acceptRules(version: Int) async throws {
        _ = try await CityAPI.call("POST", "api/v1/chat/rules/accept", body: ["version": version])
    }

    static func block(userId: Int, on: Bool) async throws {
        _ = try await CityAPI.call("POST", "api/v1/chat/users/\(userId)/block", body: ["on": on])
    }

    private static func message(_ r: CityResponse) throws -> CityChatMessage {
        guard let d = CityJSON.dict(r.data["message"]) else { throw CityError(message: "Не удалось выполнить действие") }
        return CityChatMessage(json: d)
    }
}
