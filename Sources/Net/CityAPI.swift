import Foundation

// Клиент ручек «Мой город» (/api/v1/feed*) и «Найти в городе» (/api/v1/city-find*).
// Идёт через API.raw: общий разбор конверта теряет error.code и числовые details (details.available).
// Вход, продление токена по 401 и ошибки сети — как у остальных запросов.

/// Ошибка раздела: текст — готов к показу человеку (error.message сервера).
struct CityError: LocalizedError {
    var message: String
    var code: String = ""
    var status: Int = 0
    var details: [String: Any] = [:]
    /// Нужен вход (401 / гость).
    var needsLogin = false

    var errorDescription: String? { message }

    var isRulesNotAccepted: Bool { code == "rules_not_accepted" }
    var isFeatureDisabled: Bool { code == "feature_disabled" }
}

struct CityResponse {
    var status = 200
    var data: [String: Any] = [:]
    var meta: [String: Any] = [:]
}

enum CityAPI {
    /// Любой вызов раздела. query — строки; body — JSON-объект (nil — без тела).
    static func call(_ method: String, _ path: String, query: [String: String] = [:],
                     body: [String: Any]? = nil) async throws -> CityResponse {
        var payload: Data?
        if let b = body {
            payload = try? JSONSerialization.data(withJSONObject: b)
        }
        let result: (status: Int, data: Data)
        do {
            result = try await API.shared.raw(method, path, json: payload, query: query)
        } catch let e as APIError {
            switch e {
            case .guestNeedsLogin, .unauthorized:
                throw CityError(message: "Войдите, чтобы продолжить", code: "auth", status: 401, needsLogin: true)
            default:
                throw CityError(message: e.localizedDescription)
            }
        }
        return try parse(result.status, result.data, path: path)
    }

    static func parse(_ status: Int, _ data: Data, path: String) throws -> CityResponse {
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        var ok = (200..<300).contains(status)
        if let r = root, let s = r["success"] {
            ok = ok && (JSONLenient.bool(s) ?? true)
        }
        if ok {
            var out = CityResponse()
            out.status = status
            if let r = root {
                out.data = CityJSON.dict(r["data"]) ?? [:]
                out.meta = CityJSON.dict(r["meta"]) ?? [:]
            }
            return out
        }
        var err = CityError(message: APIError.httpText(status), status: status)
        if let r = root, let e = CityJSON.dict(r["error"]) {
            let m = CityJSON.str(e["message"])
            if !m.isEmpty { err.message = m }
            let det = CityJSON.dict(e["details"]) ?? [:]
            err.details = det
            // Код: error.code, а если нет — error.details.code.
            let c = CityJSON.str(e["code"])
            err.code = c.isEmpty ? CityJSON.str(det["code"]) : c
        } else if let r = root, let m = CityJSON.optStr(r["error"]) {
            err.message = m
        }
        if status == 401 { err.needsLogin = true; if err.code.isEmpty { err.code = "auth" } }
        if status >= 500 && err.message == APIError.httpText(status) {
            err.message = "Сервер временно недоступен — попробуйте позже"
        }
        if err.isFeatureDisabled {
            if path.hasPrefix("api/v1/gifts") || path.contains("hanging") {
                Task { @MainActor in FeaturesStore.shared.markGiftsDisabled() }
            } else if path.hasPrefix("api/v1/chat") {
                Task { @MainActor in FeaturesStore.shared.markCityChatDisabled() }
            } else if path.hasPrefix("api/v1/city-map") {
                Task { @MainActor in FeaturesStore.shared.markCityMapDisabled() }
            } else {
                let isFind = path.hasPrefix("api/v1/city-find")
                Task { @MainActor in FeaturesStore.shared.markCityDisabled(find: isFind) }
            }
        }
        throw err
    }

    static func message(_ error: Error) -> String {
        if let c = error as? CityError { return c.message }
        return error.userMessage ?? "Не удалось выполнить действие. Попробуйте ещё раз"
    }

    // MARK: Лента

    struct FeedPage {
        var items: [FeedPost] = []
        var nextCursor: String?
        var meta = FeedMeta()
    }

    private static func page(_ r: CityResponse) -> FeedPage {
        var p = FeedPage()
        p.items = CityJSON.array(r.data["items"]).map { FeedPost(json: $0) }.filter { $0.id > 0 }
        p.nextCursor = CityJSON.optStr(r.data["next_cursor"])
        p.meta = FeedMeta(json: r.meta)
        return p
    }

    static func feed(cityId: Int?, tab: String, topic: String, cursor: String?) async throws -> FeedPage {
        var q: [String: String] = ["tab": tab, "limit": "20"]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        if !topic.isEmpty { q["topic"] = topic }
        if let cur = cursor, !cur.isEmpty { q["cursor"] = cur }
        // Ключ и поколение кэша — ДО запроса: ответ, начатый гостем и дошедший после входа,
        // иначе лёг бы в ключ вошедшего (и наоборот).
        let key = feedCacheKey(cityId: cityId, tab: tab, topic: topic)
        let startedGen = OfflineCache.shared.generation
        let r = try await call("GET", "api/v1/feed", query: q)
        // Первая страница — в локальный кэш (чистится при выходе и смене города вместе с OfflineCache).
        if cursor == nil || cursor?.isEmpty == true {
            let obj: [String: Any] = ["data": r.data, "meta": r.meta]
            if let d = try? JSONSerialization.data(withJSONObject: obj) {
                OfflineCache.shared.storeKeyed(d, key: key, generation: startedGen)
            }
        }
        return page(r)
    }

    private static func feedCacheKey(cityId: Int?, tab: String, topic: String) -> String {
        let who = Session.shared.isLoggedIn ? "u" : "g"
        return "cityfeed|\(who)|\(cityId ?? 0)|\(tab)|\(topic)"
    }

    /// Сохранённая первая страница ленты (показываем сразу, пока идёт запрос). nil — кэша нет.
    static func feedCached(cityId: Int?, tab: String, topic: String) -> FeedPage? {
        guard let hit = OfflineCache.shared.readKeyed(key: feedCacheKey(cityId: cityId, tab: tab, topic: topic)),
              let root = (try? JSONSerialization.jsonObject(with: hit.data)) as? [String: Any] else { return nil }
        var r = CityResponse()
        r.data = CityJSON.dict(root["data"]) ?? [:]
        r.meta = CityJSON.dict(root["meta"]) ?? [:]
        return page(r)
    }

    static func myPosts(cursor: String?) async throws -> FeedPage {
        var q: [String: String] = ["limit": "20"]
        if let cur = cursor, !cur.isEmpty { q["cursor"] = cur }
        return page(try await call("GET", "api/v1/feed/my", query: q))
    }

    struct PostDetail {
        var post: FeedPost?
        var comments: [FeedComment] = []
        var nextCursor: String?
        var meta = FeedMeta()
    }

    static func post(_ id: Int) async throws -> PostDetail {
        let r = try await call("GET", "api/v1/feed/posts/\(id)")
        var d = PostDetail()
        if let p = CityJSON.dict(r.data["post"]) { d.post = FeedPost(json: p) }
        d.comments = CityJSON.array(r.data["comments"]).map { FeedComment(json: $0) }
        d.nextCursor = CityJSON.optStr(r.data["comments_next_cursor"])
        d.meta = FeedMeta(json: r.meta)
        return d
    }

    static func comments(postId: Int, cursor: String?, parentId: Int?) async throws -> (items: [FeedComment], next: String?) {
        var q: [String: String] = [:]
        if let c = cursor, !c.isEmpty { q["cursor"] = c }
        if let p = parentId, p > 0 { q["parent_id"] = String(p) }
        let r = try await call("GET", "api/v1/feed/posts/\(postId)/comments", query: q)
        return (CityJSON.array(r.data["items"]).map { FeedComment(json: $0) }, CityJSON.optStr(r.data["next_cursor"]))
    }

    static func rules() async throws -> FeedRules {
        let r = try await call("GET", "api/v1/feed/rules")
        var x = FeedRules()
        x.version = max(1, CityJSON.int(r.data["version"]))
        x.title = CityJSON.str(r.data["title"])
        x.text = CityJSON.str(r.data["text"])
        return x
    }

    static func acceptRules(version: Int) async throws {
        _ = try await call("POST", "api/v1/feed/rules/accept", body: ["version": version])
    }

    static func uploadPhoto(jpeg: Data) async throws -> FeedPhoto {
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"photo\"; filename=\"photo.jpg\"\r\n".utf8))
        body.append(Data("Content-Type: image/jpeg\r\n\r\n".utf8))
        body.append(jpeg)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let result: (status: Int, data: Data)
        do {
            result = try await API.shared.raw("POST", "api/v1/feed/photos", json: body,
                                              headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
                                              upload: true)
        } catch let e as APIError {
            switch e {
            case .guestNeedsLogin, .unauthorized:
                throw CityError(message: "Войдите, чтобы продолжить", code: "auth", status: 401, needsLogin: true)
            default:
                throw CityError(message: e.localizedDescription)
            }
        }
        let r = try parse(result.status, result.data, path: "api/v1/feed/photos")
        guard let p = CityJSON.dict(r.data["photo"]) else { throw CityError(message: "Не удалось загрузить фото") }
        return FeedPhoto(json: p)
    }

    /// П-91: убрать неприкреплённое фото (освобождает лимит 20 в сутки). Любая ошибка (409 attached, 404, сеть,
    /// старый сервер) — молча: фото само удалится сервером по сроку.
    static func deletePhoto(_ id: Int) async {
        guard id > 0 else { return }
        _ = try? await call("DELETE", "api/v1/feed/photos/\(id)")
    }

    /// П-91: сколько записей новее sinceId. nil — сервер не прислал поле (старый) или ошибка: плашку не показываем.
    static func feedNewCount(cityId: Int?, tab: String, topic: String, sinceId: Int) async -> (count: Int, capped: Bool)? {
        guard sinceId > 0 else { return nil }
        var q: [String: String] = ["tab": tab, "limit": "1", "since_id": String(sinceId)]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        if !topic.isEmpty { q["topic"] = topic }
        guard let r = try? await call("GET", "api/v1/feed", query: q), r.data["new_count"] != nil else { return nil }
        let n = max(0, CityJSON.int(r.data["new_count"]))
        return (n, CityJSON.bool(r.data["new_count_capped"]) || n >= 100)
    }

    /// poll: (варианты, срок в днях) — у опроса text — это вопрос.
    static func createPost(text: String, topic: String, cityId: Int?, photoIds: [Int],
                           poll: (options: [String], days: Int)?,
                           place: FeedPlaceChange = .unchanged,
                           clientId: String? = nil) async throws -> FeedPost {
        var b: [String: Any] = ["text": text, "topic": topic, "photo_ids": photoIds]
        if let c = cityId, c > 0 { b["city_id"] = c }
        // П-91: повтор с тем же client_id отдаёт тот же пост (без дубля). Старый сервер лишний ключ игнорирует.
        if let cid = clientId, !cid.isEmpty { b["client_id"] = String(cid.prefix(64)) }
        applyPlace(place, to: &b)
        if let p = poll { b["poll"] = ["options": p.options, "closes_in_days": p.days] as [String: Any] }
        let r = try await call("POST", "api/v1/feed/posts", body: b)
        guard let p = CityJSON.dict(r.data["post"]) else { throw CityError(message: "Не удалось опубликовать") }
        return FeedPost(json: p)
    }

    /// Место: unchanged — ключ `place` не шлём (сервер оставит прежнее); clear — place: null (сервер сотрёт).
    private static func applyPlace(_ change: FeedPlaceChange, to b: inout [String: Any]) {
        switch change {
        case .unchanged:
            break
        case .clear:
            b["place"] = NSNull()
        case .set(let lat, let lng, let label):
            var p: [String: Any] = ["lat": lat, "lng": lng]
            let l = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            if !l.isEmpty { p["label"] = l }
            b["place"] = p
        }
    }

    static func editPost(id: Int, text: String, topic: String, photoIds: [Int],
                         place: FeedPlaceChange = .unchanged) async throws -> FeedPost {
        var b: [String: Any] = ["text": text, "topic": topic, "photo_ids": photoIds]
        applyPlace(place, to: &b)
        let r = try await call("PUT", "api/v1/feed/posts/\(id)", body: b)
        guard let p = CityJSON.dict(r.data["post"]) else { throw CityError(message: "Не удалось сохранить") }
        return FeedPost(json: p)
    }

    static func deletePost(_ id: Int) async throws {
        _ = try await call("DELETE", "api/v1/feed/posts/\(id)")
    }

    /// Возвращает (liked, likes_count).
    static func like(_ id: Int, on: Bool) async throws -> (liked: Bool, count: Int) {
        let r = try await call(on ? "POST" : "DELETE", "api/v1/feed/posts/\(id)/like")
        return (CityJSON.bool(r.data["liked"]), CityJSON.int(r.data["likes_count"]))
    }

    static func vote(postId: Int, optionId: Int) async throws -> FeedPoll {
        let r = try await call("POST", "api/v1/feed/posts/\(postId)/vote", body: ["option_id": optionId])
        guard let p = CityJSON.dict(r.data["poll"]) else { throw CityError(message: "Не удалось проголосовать") }
        return FeedPoll(json: p)
    }

    static func addComment(postId: Int, text: String, parentId: Int?, clientId: String? = nil) async throws -> FeedComment {
        var b: [String: Any] = ["text": text]
        if let p = parentId, p > 0 { b["parent_id"] = p }
        if let cid = clientId, !cid.isEmpty { b["client_id"] = String(cid.prefix(64)) }
        let r = try await call("POST", "api/v1/feed/posts/\(postId)/comments", body: b)
        guard let c = CityJSON.dict(r.data["comment"]) else { throw CityError(message: "Не удалось отправить") }
        return FeedComment(json: c)
    }

    static func deleteComment(_ id: Int) async throws {
        _ = try await call("DELETE", "api/v1/feed/comments/\(id)")
    }

    static func report(post: Bool, id: Int, reason: String, comment: String) async throws {
        var b: [String: Any] = ["reason": reason]
        let c = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty { b["comment"] = String(c.prefix(300)) }
        let path = post ? "api/v1/feed/posts/\(id)/report" : "api/v1/feed/comments/\(id)/report"
        _ = try await call("POST", path, body: b)
    }

    static func block(author: FeedAuthor, on: Bool) async throws {
        var q: [String: String] = [:]
        if author.isShop { q["type"] = "shop" }
        _ = try await call(on ? "POST" : "DELETE", "api/v1/feed/users/\(author.id)/block", query: q)
    }

    static func blocks() async throws -> [FeedAuthor] {
        let r = try await call("GET", "api/v1/feed/blocks")
        return CityJSON.array(r.data["items"]).map { FeedAuthor(json: $0) }
    }

    static func follow(shopId: Int, on: Bool) async throws {
        _ = try await call(on ? "POST" : "DELETE", "api/v1/feed/shops/\(shopId)/follow")
    }

    static func following() async throws -> [FeedAuthor] {
        let r = try await call("GET", "api/v1/feed/following")
        return CityJSON.array(r.data["items"]).map { FeedAuthor(json: $0) }
    }

    // MARK: Найти в городе

    struct FindPage {
        var items: [CityFindItem] = []
        var nextCursor: String?
        /// meta.groups — в скольких магазинах нашлось (0 — сервер не прислал).
        var groups = 0
    }

    static func find(q: String, cityId: Int?, lat: Double?, lng: Double?, sort: String,
                     openNow: Bool, cursor: String?, inStock: Bool = false, reservable: Bool = false) async throws -> FindPage {
        var query: [String: String] = ["q": q, "limit": "20"]
        if let c = cityId, c > 0 { query["city_id"] = String(c) }
        if let la = lat, let lo = lng {
            query["lat"] = String(la)
            query["lng"] = String(lo)
        }
        if !sort.isEmpty { query["sort"] = sort }
        if openNow { query["open_now"] = "1" }
        if inStock { query["in_stock"] = "1" }
        if reservable { query["reservable"] = "1" }
        if let cur = cursor, !cur.isEmpty { query["cursor"] = cur }
        let r = try await call("GET", "api/v1/city-find", query: query)
        var p = FindPage()
        p.items = CityJSON.array(r.data["items"]).map { CityFindItem(json: $0) }.filter { $0.product.id > 0 }
        p.nextCursor = CityJSON.optStr(r.data["next_cursor"])
        p.groups = max(0, CityJSON.int(r.meta["groups"]))
        return p
    }

    /// П-91: подсказки с видом (product / category) для значка.
    static func suggestions(q: String, cityId: Int?) async throws -> [CityFindSuggestion] {
        var query: [String: String] = ["q": q]
        if let c = cityId, c > 0 { query["city_id"] = String(c) }
        let r = try await call("GET", "api/v1/city-find/suggest", query: query)
        return CityJSON.array(r.data["items"]).compactMap { CityFindSuggestion(json: $0) }
    }

    /// П-91: «Часто ищут» (GET /city-find/popular). Старый сервер (404) — ошибка, экран просто не показывает блок.
    static func popular(cityId: Int?) async throws -> [CityFindPopular] {
        var query: [String: String] = ["limit": "8"]
        if let c = cityId, c > 0 { query["city_id"] = String(c) }
        let r = try await call("GET", "api/v1/city-find/popular", query: query)
        return CityJSON.array(r.data["items"]).compactMap { CityFindPopular(json: $0) }
    }

    static func suggest(q: String, cityId: Int?) async throws -> [String] {
        var query: [String: String] = ["q": q]
        if let c = cityId, c > 0 { query["city_id"] = String(c) }
        let r = try await call("GET", "api/v1/city-find/suggest", query: query)
        var out: [String] = []
        for x in CityJSON.array(r.data["items"]) {
            let t = CityJSON.str(x["text"])
            if !t.isEmpty { out.append(t) }
        }
        return out
    }

    static func reserve(shopId: Int, productId: Int, qty: Double, key: String, comment: String = "") async throws -> CityReservation {
        var b: [String: Any] = ["shop_id": shopId, "product_id": productId, "qty": qty, "idempotency_key": key]
        // Круг Т: необязательный комментарий (сервер режет до 200 знаков); пустой не шлём.
        if !comment.isEmpty { b["comment"] = String(comment.prefix(200)) }
        let r = try await call("POST", "api/v1/city-find/reserve", body: b)
        guard let d = CityJSON.dict(r.data["reservation"]) else { throw CityError(message: "Не удалось забронировать") }
        return CityReservation(json: d)
    }

    static func reservations() async throws -> [CityReservation] {
        let r = try await call("GET", "api/v1/city-find/reservations")
        return CityJSON.array(r.data["items"]).map { CityReservation(json: $0) }.filter { $0.id > 0 }
    }

    static func cancelReservation(_ id: Int) async throws -> CityReservation {
        let r = try await call("POST", "api/v1/city-find/reservations/\(id)/cancel", body: [String: Any]())
        guard let d = CityJSON.dict(r.data["reservation"]) else { throw CityError(message: "Не удалось отменить бронь") }
        return CityReservation(json: d)
    }
}
