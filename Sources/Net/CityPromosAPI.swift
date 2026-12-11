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
    /// Волна 2: расстояние до заведения в метрах (distance_m); nil — координат не слали / старый сервер.
    var distanceM: Int?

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
        // distance_m — у элемента (запасом — у заведения); мусор / отрицательное — nil.
        distanceM = CityPromoDistance.meters(d["distance_m"] ?? s["distance_m"])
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

/// Волна 2: «850 м», «1,2 км» (чистые функции; паритет с Android).
enum CityPromoDistance {
    /// Метры из JSON (число или строка); отрицательное и мусор — nil.
    static func meters(_ raw: Any?) -> Int? {
        guard let d = CityJSON.double(raw), d >= 0, d < 100_000_000 else { return nil }
        return Int(d.rounded())
    }

    /// До километра — «850 м» (с округлением до 10 м), дальше — «1,2 км», от 10 км — «12 км».
    static func text(_ m: Int?) -> String? {
        guard let m = m, m >= 0 else { return nil }
        if m < 1000 {
            let r = max(10, ((m + 5) / 10) * 10)
            return r >= 1000 ? "1 км" : "\(r) м"
        }
        if m >= 10_000 { return "\((m + 500) / 1000) км" }
        let tenths = (m + 50) / 100
        let whole = tenths / 10
        let frac = tenths % 10
        return frac == 0 ? "\(whole) км" : "\(whole),\(frac) км"
    }

    /// Координата для запроса и ключа кэша: до 3 знаков (~100 м) — точный адрес серверу не нужен.
    static func coord(_ v: Double) -> String { String(format: "%.3f", v) }
}

/// Волна 2: координаты адреса доставки (по умолчанию / первого с точкой) — для «Акций рядом».
/// Гостю и без точки — nil. Один запрос адресов за запуск; координаты запоминаем в памяти.
enum DeliveryGeo {
    private static let lock = NSLock()
    private static var cached: (lat: Double, lng: Double)?
    private static var asked = false

    static var current: (lat: Double, lng: Double)? {
        lock.lock(); defer { lock.unlock() }
        return cached
    }

    static func remember(lat: Double, lng: Double) {
        guard lat.isFinite, lng.isFinite, !(lat == 0 && lng == 0) else { return }
        lock.lock(); cached = (lat, lng); lock.unlock()
    }

    /// Известные координаты; если их ещё нет и человек вошёл — один раз читаем адреса.
    static func resolve() async -> (lat: Double, lng: Double)? {
        if let c = current { return c }
        guard Session.shared.isLoggedIn else { return nil }
        if !claimAsk() { return current }
        let list: [Address] = (try? await API.shared.list("api/v1/profile/addresses")) ?? []
        let pick = list.first { $0.isDefaultBool && $0.hasGeo } ?? list.first { $0.hasGeo }
        if let a = pick, let la = a.lat, let lo = a.lng { remember(lat: la, lng: lo) }
        return current
    }

    /// Первый вызов за сессию — true (запрос адресов делаем один раз). Замок — только в синхронной функции.
    private static func claimAsk() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if asked { return false }
        asked = true
        return true
    }

    /// Вход/выход: координаты прежнего человека не держим.
    static func reset() {
        lock.lock(); cached = nil; asked = false; lock.unlock()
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
    static func fetch(cityId: Int?, limit: Int = 12, lat: Double? = nil, lng: Double? = nil) async -> [CityPromoItem]? {
        if await CityPromosETagStore.shared.missing { return nil }
        var q: [String: String] = ["limit": String(limit)]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        // Волна 2: координаты адреса доставки — сервер отсортирует по близости и вернёт distance_m.
        var geoKey = ""
        if let la = lat, let lo = lng, la.isFinite, lo.isFinite, !(la == 0 && lo == 0) {
            q["lat"] = CityPromoDistance.coord(la)
            q["lng"] = CityPromoDistance.coord(lo)
            geoKey = "\(q["lat"] ?? ""),\(q["lng"] ?? "")"
        }
        guard var comps = URLComponents(string: API.base + "/api/v1/city-promos") else { return nil }
        comps.queryItems = q.keys.sorted().map { URLQueryItem(name: $0, value: q[$0]) }
        guard let url = comps.url else { return nil }
        let key = "\(cityId ?? 0)|\(limit)|\(geoKey)"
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
