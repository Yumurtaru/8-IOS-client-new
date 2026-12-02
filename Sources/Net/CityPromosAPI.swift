import Foundation

// Круг Н: «Акции в городе» на Главной — лёгкая ручка GET /api/v1/city-promos?city_id=&limit=12 (гость можно).
// data = {items:[{shop:{id, slug, name, logo, logo_thumb, type}, promo:{id, title, until, until_ts}}], updated_at}.
// ETag / If-None-Match (304 — прежний список). 404 / не JSON (старый сервер) / любой сбой — nil:
// вызывающий идёт запасным путём через city-map (слой promos).

/// Одна карточка блока «Акции в городе» (общая для новой ручки и запасного пути).
struct CityPromoItem: Identifiable, Hashable {
    var shopId = 0
    var slug = ""
    var name = ""
    var logo: String?
    var title = ""
    /// ISO со смещением; nil — бессрочная.
    var until: String?

    var id: String { slug.isEmpty ? "id\(shopId)" : slug }

    init() {}

    init?(json d: [String: Any]) {
        guard let s = CityJSON.dict(d["shop"]), let p = CityJSON.dict(d["promo"]) else { return nil }
        shopId = CityJSON.int(s["id"])
        slug = CityJSON.str(s["slug"])
        name = CityJSON.str(s["name"])
        logo = CityJSON.optStr(s["logo_thumb"]) ?? CityJSON.optStr(s["logo"])
        title = CityJSON.str(p["title"])
        until = CityJSON.optStr(p["until"])
        if slug.isEmpty || title.isEmpty { return nil }
    }

    /// Запасной путь: заведение со слоя promos карты.
    init?(mapShop s: CityMapShop) {
        guard let p = s.promo, !s.slug.isEmpty else { return nil }
        shopId = s.id
        slug = s.slug
        name = s.name
        logo = s.logoForPin
        title = p.title
        until = p.until
    }
}

private actor CityPromosETagStore {
    static let shared = CityPromosETagStore()
    private var map: [String: (etag: String, items: [CityPromoItem])] = [:]

    /// Старый сервер (404 / не JSON): до перезапуска приложения ручку больше не спрашиваем.
    private(set) var missing = false

    func markMissing() { missing = true }

    func get(_ k: String) -> (etag: String, items: [CityPromoItem])? { map[k] }

    func set(_ k: String, etag: String?, items: [CityPromoItem]) {
        if let e = etag, !e.isEmpty { map[k] = (e, items) } else { map[k] = nil }
    }
}

enum CityPromosAPI {
    /// Свой сеанс без URLCache: ответ 304 нужен нам самим.
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return URLSession(configuration: cfg)
    }()

    /// Список акций в порядке сервера. nil — ручки нет / ответ не тот / сбой (идти запасным путём).
    /// Пустой список — сервер ответил, что акций нет.
    static func fetch(cityId: Int?, limit: Int = 12) async -> [CityPromoItem]? {
        if await CityPromosETagStore.shared.missing { return nil }
        var q: [String: String] = ["limit": String(limit)]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        guard var comps = URLComponents(string: API.base + "/api/v1/city-promos") else { return nil }
        comps.queryItems = q.keys.sorted().map { URLQueryItem(name: $0, value: q[$0]) }
        guard let url = comps.url else { return nil }
        let key = "\(cityId ?? 0)|\(limit)"
        let prior = await CityPromosETagStore.shared.get(key)

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let t = TokenStore.access, !t.isEmpty { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        if let e = prior?.etag, !e.isEmpty { req.setValue(e, forHTTPHeaderField: "If-None-Match") }
        API.stampClient(&req)

        let data: Data
        let http: HTTPURLResponse
        do {
            let (d, resp) = try await session.data(for: req)
            guard let h = resp as? HTTPURLResponse else { return nil }
            data = d
            http = h
        } catch {
            return nil
        }
        if http.statusCode == 304 { return prior?.items }
        if http.statusCode == 404 { await CityPromosETagStore.shared.markMissing(); return nil }
        guard http.statusCode == 200 else { return nil }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            await CityPromosETagStore.shared.markMissing()   // 200, но не JSON (HTML старого сервера)
            return nil
        }
        guard let d = CityJSON.dict(root["data"]), d["items"] is [Any] else { return nil }
        if let s = root["success"], JSONLenient.bool(s) == false { return nil }
        let items = CityJSON.array(d["items"]).compactMap { CityPromoItem(json: $0) }
        await CityPromosETagStore.shared.set(key, etag: http.value(forHTTPHeaderField: "ETag"), items: items)
        return items
    }
}
