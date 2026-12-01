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

    /// П-90: details.hint при 422 ai_rejected («Перепишите мягче — и отправьте ещё раз.»).
    var aiHint: String? { CityJSON.optStr(details["hint"]) }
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

    /// afterId > 0 (П-90): сообщения ПОСЛЕ id по возрастанию + has_more_after; has_more тогда — «есть старше».
    /// Старый сервер параметр игнорирует и отдаёт последнюю страницу — вызывающий это проверяет по id.
    static func history(roomId: Int, cityId: Int?, beforeId: Int, limit: Int = 50, afterId: Int = 0) async throws -> ChatHistory {
        var q = cityQuery(cityId)
        q["limit"] = String(max(1, min(50, limit)))
        if afterId > 0 {
            q["after_id"] = String(afterId)
        } else if beforeId > 0 {
            q["before_id"] = String(beforeId)
        }
        let r = try await CityAPI.call("GET", "api/v1/chat/rooms/\(roomId)/messages", query: q)
        return ChatHistory(json: r.data)
    }

    /// background (П-90): bg=1 — фоновый опрос, присутствие «в чате» не обновляется.
    static func updates(roomId: Int, cityId: Int?, cursor: Int, background: Bool = false) async throws -> ChatUpdates {
        var q = cityQuery(cityId)
        q["cursor"] = String(max(0, cursor))
        if background { q["bg"] = "1" }
        let r = try await CityAPI.call("GET", "api/v1/chat/rooms/\(roomId)/updates", query: q)
        return ChatUpdates(json: r.data)
    }

    /// Жители комнаты для подсказки «@» (до 20, по началу имени).
    static func members(roomId: Int, cityId: Int?, query: String) async throws -> [CityChatPerson] {
        var q = cityQuery(cityId)
        if !query.isEmpty { q["q"] = query }
        let r = try await CityAPI.call("GET", "api/v1/chat/rooms/\(roomId)/members", query: q)
        return CityJSON.array(r.data["members"]).map { CityChatPerson(json: $0) }.filter { $0.id > 0 }
    }

    /// Уровень уведомлений комнаты: "all" | "mentions" | "none". Возвращает level, который принял сервер.
    static func setNotify(roomId: Int, cityId: Int?, level: String) async throws -> String {
        var b = cityBody(cityId)
        b["level"] = level
        let r = try await CityAPI.call("POST", "api/v1/chat/rooms/\(roomId)/notify", body: b)
        let got = CityJSON.str(r.data["level"])
        return ChatRoom.notifyLevels.contains(got) ? got : level
    }

    /// П-93: беззвучный режим комнаты — mute "1h" | "1d" | "forever" | "off" (время считает сервер, level не меняется).
    /// Старый сервер mute не знает и без level отвечает 422 — тогда вызывающий идёт запасным путём (CityChatMuteSync).
    static func setNotifyMute(roomId: Int, cityId: Int?, mute: String) async throws -> CityChatMuteReply {
        var b = cityBody(cityId)
        b["mute"] = mute
        let r = try await CityAPI.call("POST", "api/v1/chat/rooms/\(roomId)/notify", body: b)
        return CityChatMuteReply(json: r.data)
    }

    /// Скрытые мной жители.
    static func blocked() async throws -> [CityChatPerson] {
        let r = try await CityAPI.call("GET", "api/v1/chat/blocked")
        return CityJSON.array(r.data["users"]).map { CityChatPerson(json: $0) }.filter { $0.id > 0 }
    }

    /// Поиск по комнате (q 2-64 знака, новые сверху, 30 на страницу); дальше — beforeId = самый старый из результата.
    static func search(roomId: Int, cityId: Int?, query: String, beforeId: Int) async throws -> CityChatSearchPage {
        var q = cityQuery(cityId)
        q["q"] = query
        if beforeId > 0 { q["before_id"] = String(beforeId) }
        let r = try await CityAPI.call("GET", "api/v1/chat/rooms/\(roomId)/search", query: q)
        return CityChatSearchPage(json: r.data)
    }

    /// 201 (создано) и 200 (повтор того же client_id) — одинаково: возвращаем сообщение.
    /// mentionIds (П-90): до 5 упомянутых; пусто — поле не шлём.
    static func send(roomId: Int, cityId: Int?, text: String, replyToId: Int?, clientId: String,
                     mentionIds: [Int] = []) async throws -> CityChatMessage {
        var b = cityBody(cityId)
        b["text"] = text
        b["client_id"] = clientId
        if let r = replyToId, r > 0 { b["reply_to_id"] = r }
        if !mentionIds.isEmpty { b["mention_ids"] = Array(mentionIds.prefix(5)) }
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
        if !c.isEmpty { b["comment"] = String(c.prefix(200)) } else { b["comment"] = NSNull() }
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
