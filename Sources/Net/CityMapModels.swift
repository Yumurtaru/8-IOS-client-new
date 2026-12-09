import Foundation
import CoreLocation

// «Живая карта города» (А5457): GET /api/v1/city-map → {center, zoom, updated_at, shops, feed, outages}.
// Разбор толерантный: числа могут прийти строками, нет ключа — значение по умолчанию.

struct CityMapQueue: Hashable {
    /// free / normal / busy
    var level = "normal"
    var waitMin: Int?
    var updatedAt: String?

    init(json d: [String: Any]) {
        let l = CityJSON.str(d["level"])
        level = l.isEmpty ? "normal" : l
        waitMin = CityJSON.optInt(d["wait_min"])
        updatedAt = CityJSON.optStr(d["updated_at"])
    }
}

struct CityMapPromo: Hashable {
    var title = ""
    var until: String?

    init(json d: [String: Any]) {
        title = CityJSON.str(d["title"])
        until = CityJSON.optStr(d["until"])
    }
}

enum CityMapGeo {
    static func valid(_ lat: Double?, _ lng: Double?) -> Bool {
        guard let la = lat, let lo = lng else { return false }
        if la < -90 || la > 90 || lo < -180 || lo > 180 { return false }
        if la == 0 && lo == 0 { return false }
        return true
    }
}

struct CityMapShop: Identifiable, Hashable {
    var id = 0
    var slug = ""
    var name = ""
    var kind = "other"
    var logo: String?
    /// П-91: превью логотипа 200 px (абсолютный адрес). Нет поля (старый сервер) — берём logo.
    var logoThumb: String?
    /// П-91: адрес заведения для карточки и «Как дойти». Нет поля — nil.
    var address: String?
    /// П-94: частное жильё — адрес без дома, точка сдвинута (круг вместо метки, без «Как дойти»). Нет ключа — false.
    var addressApprox = false
    var lat = 0.0
    var lng = 0.0
    var openNow = true
    var openUntil: String?
    var opensAt: String?
    var promo: CityMapPromo?
    var queue: CityMapQueue?

    init?(json d: [String: Any]) {
        let la = CityJSON.double(d["lat"])
        let lo = CityJSON.double(d["lng"])
        guard CityMapGeo.valid(la, lo), let a = la, let b = lo else { return nil }
        lat = a
        lng = b
        id = CityJSON.int(d["id"])
        slug = CityJSON.str(d["slug"])
        name = CityJSON.str(d["name"])
        let k = CityJSON.str(d["kind"])
        kind = k.isEmpty ? "other" : k
        logo = CityJSON.optStr(d["logo"])
        logoThumb = CityJSON.optStr(d["logo_thumb"])
        address = CityJSON.optStr(d["address"])
        addressApprox = CityJSON.bool(d["address_approx"])
        openNow = d["open_now"] == nil ? true : CityJSON.bool(d["open_now"])
        openUntil = CityJSON.optStr(d["open_until"])
        opensAt = CityJSON.optStr(d["opens_at"])
        if let p = CityJSON.dict(d["promo"]) {
            let x = CityMapPromo(json: p)
            if !x.title.isEmpty { promo = x }
        }
        if let q = CityJSON.dict(d["queue"]) { queue = CityMapQueue(json: q) }
    }
}

extension CityMapShop {
    /// Что грузить в маркер и карточку: превью, а без него — исходный логотип.
    var logoForPin: String? {
        if let t = logoThumb, !t.isEmpty { return t }
        return logo
    }
}

/// П-91: строка части live (`part=live`): только то, что меняется часто.
struct CityMapLive {
    var id = 0
    var openNow = true
    var openUntil: String?
    var opensAt: String?
    var promo: CityMapPromo?
    var queue: CityMapQueue?

    init?(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        if id <= 0 { return nil }
        openNow = d["open_now"] == nil ? true : CityJSON.bool(d["open_now"])
        openUntil = CityJSON.optStr(d["open_until"])
        opensAt = CityJSON.optStr(d["opens_at"])
        if let p = CityJSON.dict(d["promo"]) {
            let x = CityMapPromo(json: p)
            if !x.title.isEmpty { promo = x }
        }
        if let q = CityJSON.dict(d["queue"]) { queue = CityMapQueue(json: q) }
    }
}

/// П-91: границы города (bbox). Нет — nil.
struct CityMapBBox {
    var minLat = 0.0
    var minLng = 0.0
    var maxLat = 0.0
    var maxLng = 0.0

    init?(json d: [String: Any]) {
        guard let a = CityJSON.double(d["min_lat"]), let b = CityJSON.double(d["min_lng"]),
              let c = CityJSON.double(d["max_lat"]), let e = CityJSON.double(d["max_lng"]),
              a < c, b < e else { return nil }
        minLat = a
        minLng = b
        maxLat = c
        maxLng = e
    }

    func contains(lat: Double, lng: Double) -> Bool {
        lat >= minLat && lat <= maxLat && lng >= minLng && lng <= maxLng
    }
}

struct CityMapFeedPoint: Identifiable, Hashable {
    var postId = 0
    var topic = ""
    var title = ""
    var lat = 0.0
    var lng = 0.0
    var photo: String?
    var createdAt: String?
    var shareUrl: String?
    var id: Int { postId }

    init?(json d: [String: Any]) {
        let la = CityJSON.double(d["lat"])
        let lo = CityJSON.double(d["lng"])
        guard CityMapGeo.valid(la, lo), let a = la, let b = lo else { return nil }
        lat = a
        lng = b
        postId = CityJSON.int(d["post_id"])
        topic = CityJSON.str(d["topic"])
        title = CityJSON.str(d["title"])
        photo = CityJSON.optStr(d["photo"])
        createdAt = CityJSON.optStr(d["created_at"])
        shareUrl = CityJSON.optStr(d["share_url"])
    }
}

struct CityMapOutage: Identifiable, Hashable {
    var postId = 0
    var title = ""
    var lat = 0.0
    var lng = 0.0
    var radiusM = 300
    /// water / power / gas / road / other
    var kind = "other"
    var from: String?
    var to: String?
    var id: Int { postId }

    init?(json d: [String: Any]) {
        let la = CityJSON.double(d["lat"])
        let lo = CityJSON.double(d["lng"])
        guard CityMapGeo.valid(la, lo), let a = la, let b = lo else { return nil }
        lat = a
        lng = b
        postId = CityJSON.int(d["post_id"])
        title = CityJSON.str(d["title"])
        let r = CityJSON.int(d["radius_m"])
        radiusM = r > 0 ? min(r, 20000) : 300
        let k = CityJSON.str(d["kind"])
        kind = k.isEmpty ? "other" : k
        from = CityJSON.optStr(d["from"])
        to = CityJSON.optStr(d["to"])
    }
}

struct CityMapData {
    var centerLat: Double?
    var centerLng: Double?
    var zoom = 12.0
    var updatedAt: String?
    var shops: [CityMapShop] = []
    var feed: [CityMapFeedPoint] = []
    var outages: [CityMapOutage] = []
    /// П-91: радиус города и границы. Нет (старый сервер) — nil, клиент берёт прежние 30 км.
    var radiusKm: Double?
    var bbox: CityMapBBox?

    /// Влить часть live в заведения: меняются только часы, акция и очередь.
    mutating func merge(live: [CityMapLive]) {
        if live.isEmpty { return }
        var map: [Int: CityMapLive] = [:]
        for l in live { map[l.id] = l }
        for i in shops.indices {
            guard let l = map[shops[i].id] else { continue }
            shops[i].openNow = l.openNow
            shops[i].openUntil = l.openUntil
            shops[i].opensAt = l.opensAt
            shops[i].promo = l.promo
            shops[i].queue = l.queue
        }
    }

    init(data d: [String: Any]) {
        if let r = CityJSON.double(d["radius_km"]), r > 0, r <= 1000 { radiusKm = r }
        if let b = CityJSON.dict(d["bbox"]) { bbox = CityMapBBox(json: b) }
        if let c = CityJSON.dict(d["center"]) {
            let la = CityJSON.double(c["lat"])
            let lo = CityJSON.double(c["lng"])
            if CityMapGeo.valid(la, lo) { centerLat = la; centerLng = lo }
        }
        if let z = CityJSON.double(d["zoom"]), z >= 1, z <= 20 { zoom = z }
        updatedAt = CityJSON.optStr(d["updated_at"])
        shops = CityJSON.array(d["shops"]).compactMap { CityMapShop(json: $0) }
        feed = CityJSON.array(d["feed"]).compactMap { CityMapFeedPoint(json: $0) }
        outages = CityJSON.array(d["outages"]).compactMap { CityMapOutage(json: $0) }
    }
}

/// П-91: ETag и последний разобранный ответ /city-map в памяти (по городу и набору слоёв).
/// При 304 отдаём сохранённое; нет записи — спрашиваем без If-None-Match.
private final class CityMapETagStore {
    static let shared = CityMapETagStore()
    private let lock = NSLock()
    private var fullMap: [String: (etag: String, data: CityMapData)] = [:]
    private var liveMap: [String: String] = [:]

    func full(_ k: String) -> (etag: String, data: CityMapData)? {
        lock.lock(); defer { lock.unlock() }
        return fullMap[k]
    }

    func setFull(_ k: String, etag: String?, data: CityMapData) {
        lock.lock(); defer { lock.unlock() }
        if let e = etag, !e.isEmpty { fullMap[k] = (e, data) } else { fullMap[k] = nil }
    }

    func live(_ k: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return liveMap[k]
    }

    func setLive(_ k: String, etag: String?) {
        lock.lock(); defer { lock.unlock() }
        if let e = etag, !e.isEmpty { liveMap[k] = e } else { liveMap[k] = nil }
    }
}

/// Результат part=live: строки заведений, либо (старый сервер не знает part) полный ответ, либо «без изменений».
struct CityMapLiveResult {
    var items: [CityMapLive] = []
    var full: CityMapData?
    var notModified = false
}

/// П-91: ответ geo/search.
struct CityMapGeoFound {
    var found = false
    var lat = 0.0
    var lng = 0.0
    var label: String?
    /// no_address / not_found / unavailable / rate_limited / bad_query / network — почему не нашли.
    var reason: String?
}

enum CityMapAPI {
    static let defaultStyle = "https://tiles.openfreemap.org/styles/liberty"
    static let darkStyle = "https://tiles.openfreemap.org/styles/dark"

    /// Свой сеанс для условных запросов: без кэша URLCache (ответ 304 нужен нам самим, а не системе) и без cookie.
    private static let etagSession: URLSession = {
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

    /// GET /city-map с If-None-Match. nil — любой сбой или статус кроме 200/304: вызывающий идёт обычным путём
    /// (там продление токена, повторы и разбор ошибок).
    private static func conditional(query: [String: String], etag: String?) async -> (status: Int, data: Data, etag: String?)? {
        guard var comps = URLComponents(string: API.base + "/api/v1/city-map") else { return nil }
        comps.queryItems = query.keys.sorted().map { URLQueryItem(name: $0, value: query[$0]) }
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let t = TokenStore.access, !t.isEmpty { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        if let e = etag, !e.isEmpty { req.setValue(e, forHTTPHeaderField: "If-None-Match") }
        API.stampClient(&req)
        do {
            let (data, resp) = try await etagSession.data(for: req)
            guard let h = resp as? HTTPURLResponse else { return nil }
            if h.statusCode != 200 && h.statusCode != 304 { return nil }
            return (h.statusCode, data, h.value(forHTTPHeaderField: "ETag"))
        } catch {
            return nil
        }
    }

    /// layers — список слоёв сервера через запятую (shops, promos, queue, feed, outages, center); nil — все.
    /// Выбор места (пикер) просит только «center»: ему нужен центр города, а не 1900 заведений.
    /// П-91: ETag / If-None-Match — при 304 отдаём прежние данные без разбора и записи на диск.
    static func fetch(cityId: Int?, layers: String? = nil) async throws -> CityMapData {
        var q: [String: String] = [:]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        if let l = layers, !l.isEmpty { q["layers"] = l }
        let key = "\(cityId ?? 0)|\(layers ?? "")"
        let store = CityMapETagStore.shared
        let prior = store.full(key)
        if let r = await conditional(query: q, etag: prior?.etag) {
            if r.status == 304, let p = prior { return p.data }
            if r.status == 200, let resp = try? CityAPI.parse(200, r.data, path: "api/v1/city-map") {
                let d = CityMapData(data: resp.data)
                store.setFull(key, etag: r.etag, data: d)
                if layers == nil { CityMapCache.save(cityId: cityId, data: resp.data) }
                return d
            }
        }
        try Task.checkCancellation()
        store.setFull(key, etag: nil, data: CityMapData(data: [:]))
        let r = try await CityAPI.call("GET", "api/v1/city-map", query: q)
        if layers == nil { CityMapCache.save(cityId: cityId, data: r.data) }
        return CityMapData(data: r.data)
    }

    /// П-91: лёгкое обновление часов, акций и очередей (`part=live`). Старый сервер part не знает и отдаёт
    /// полный ответ — тогда возвращаем его в `full`.
    static func fetchLive(cityId: Int?) async throws -> CityMapLiveResult {
        var q: [String: String] = ["part": "live"]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        let key = String(cityId ?? 0)
        let store = CityMapETagStore.shared
        let prior = store.live(key)
        if let r = await conditional(query: q, etag: prior) {
            if r.status == 304, prior != nil { return CityMapLiveResult(notModified: true) }
            if r.status == 200, let resp = try? CityAPI.parse(200, r.data, path: "api/v1/city-map") {
                let out = liveResult(resp.data)
                store.setLive(key, etag: out.full == nil ? r.etag : nil)
                return out
            }
        }
        try Task.checkCancellation()
        store.setLive(key, etag: nil)
        let r = try await CityAPI.call("GET", "api/v1/city-map", query: q)
        return liveResult(r.data)
    }

    private static func liveResult(_ d: [String: Any]) -> CityMapLiveResult {
        var out = CityMapLiveResult()
        let rows = CityJSON.array(d["shops"])
        // Полный ответ: есть центр или у заведений есть координаты.
        if d["center"] != nil || rows.contains(where: { $0["lat"] != nil }) {
            out.full = CityMapData(data: d)
            return out
        }
        out.items = rows.compactMap { CityMapLive(json: $0) }
        return out
    }

    /// П-91: адрес по точке (GET /geo/reverse). nil — не нашли / сервис недоступен / старый сервер:
    /// вызывающий берёт запасной путь (CLGeocoder).
    static func reverse(lat: Double, lng: Double, cityId: Int?) async -> String? {
        var q = ["lat": String(format: "%.6f", lat), "lng": String(format: "%.6f", lng)]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        guard let r = try? await CityAPI.call("GET", "api/v1/geo/reverse", query: q) else { return nil }
        if !CityJSON.bool(r.data["found"]) { return nil }
        let l = CityJSON.str(r.data["label"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return l.isEmpty ? nil : l
    }

    /// Круг Е (geo №1): адрес под меткой и признак «точка вне города» (422 place_out_of_city).
    /// label nil — не нашли / сервис недоступен; outOfCity — сервер сказал, что точка вне города.
    static func reverseChecked(lat: Double, lng: Double, cityId: Int) async -> (label: String?, outOfCity: Bool) {
        let q = ["lat": String(format: "%.6f", lat), "lng": String(format: "%.6f", lng), "city_id": String(cityId)]
        do {
            let r = try await CityAPI.call("GET", "api/v1/geo/reverse", query: q)
            if !CityJSON.bool(r.data["found"]) { return (nil, false) }
            let l = CityJSON.str(r.data["label"]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (l.isEmpty ? nil : l, false)
        } catch let e as CityError {
            return (nil, e.code == "place_out_of_city")
        } catch {
            return (nil, false)
        }
    }

    /// П-91: поиск адреса (GET /geo/search). Ошибки превращаем в reason, исключений не бросаем.
    static func search(query: String, cityId: Int?) async -> CityMapGeoFound {
        var q = ["q": query]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        var out = CityMapGeoFound()
        do {
            let r = try await CityAPI.call("GET", "api/v1/geo/search", query: q)
            let la = CityJSON.double(r.data["lat"])
            let lo = CityJSON.double(r.data["lng"])
            if CityJSON.bool(r.data["found"]), CityMapGeo.valid(la, lo), let a = la, let b = lo {
                out.found = true
                out.lat = a
                out.lng = b
                out.label = CityJSON.optStr(r.data["label"])
            } else {
                let why = CityJSON.str(r.data["reason"])
                out.reason = why.isEmpty ? "not_found" : why
            }
        } catch let e as CityError {
            if e.isFeatureDisabled { out.reason = "unavailable" }
            else if e.code == "rate_limited" || e.status == 429 { out.reason = "rate_limited" }
            else if e.code == "bad_query" { out.reason = "bad_query" }
            else { out.reason = "network" }
        } catch {
            out.reason = "network"
        }
        return out
    }

    /// Адрес стиля: нет / пусто / не http(s) — стиль по умолчанию (для тёмной темы — тёмный стиль OpenFreeMap).
    /// П-91: в тёмной теме сначала берём city_map_style_dark с сервера; нет — прежняя подмена liberty на dark.
    /// Сервер всегда присылает стиль (при пустой настройке — liberty): если он равен стилю по умолчанию,
    /// в тёмной теме берём тёмный; чужой стиль используем как есть.
    static func styleURL(_ raw: String?, dark: Bool = false, darkRaw: String? = nil) -> URL {
        if dark, let ds = darkRaw?.trimmingCharacters(in: .whitespaces), ds.hasPrefix("http"), let du = URL(string: ds) {
            return du
        }
        if let s = raw?.trimmingCharacters(in: .whitespaces), s.hasPrefix("http"), let u = URL(string: s) {
            var plain = s
            while plain.hasSuffix("/") { plain.removeLast() }
            if dark && plain == defaultStyle, let du = URL(string: darkStyle) { return du }
            return u
        }
        let d = dark ? darkStyle : defaultStyle
        return URL(string: d) ?? URL(fileURLWithPath: "/")
    }
}

/// Последний ответ /city-map на диске (Caches): карта открывается сразу, свежие данные подтягиваются в фоне.
enum CityMapCache {
    private static func fileURL(_ cityId: Int?) -> URL? {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        return dir?.appendingPathComponent("yumurta-citymap-\(cityId ?? 0).json")
    }

    static func save(cityId: Int?, data: [String: Any]) {
        guard let url = fileURL(cityId), JSONSerialization.isValidJSONObject(data),
              let raw = try? JSONSerialization.data(withJSONObject: data) else { return }
        DispatchQueue.global(qos: .utility).async {
            try? raw.write(to: url, options: .atomic)
        }
    }

    static func load(cityId: Int?) -> CityMapData? {
        guard let url = fileURL(cityId), let raw = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return nil }
        let d = CityMapData(data: obj)
        // Пустой ответ без центра как кэш бесполезен.
        if d.centerLat == nil && d.shops.isEmpty && d.feed.isEmpty { return nil }
        return d
    }
}

// MARK: - Место и отключение у поста ленты

struct FeedPlace: Hashable {
    var lat = 0.0
    var lng = 0.0
    var label: String?

    init(lat: Double, lng: Double, label: String?) {
        self.lat = lat
        self.lng = lng
        self.label = label
    }

    init?(json d: [String: Any]) {
        let la = CityJSON.double(d["lat"])
        let lo = CityJSON.double(d["lng"])
        guard CityMapGeo.valid(la, lo), let a = la, let b = lo else { return nil }
        lat = a
        lng = b
        label = CityJSON.optStr(d["label"])
    }

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lng) }
    var caption: String {
        if let l = label, !l.isEmpty { return l }
        return "Место на карте"
    }
}

struct FeedOutage: Hashable {
    var kind = "other"
    var radiusM = 0
    var from: String?
    var to: String?

    init?(json d: [String: Any]) {
        let k = CityJSON.str(d["kind"])
        if k.isEmpty { return nil }
        kind = k
        radiusM = CityJSON.int(d["radius_m"])
        from = CityJSON.optStr(d["from"])
        to = CityJSON.optStr(d["to"])
    }
}

/// Что делать с местом при сохранении поста: не слать ключ / задать / стереть (place: null).
enum FeedPlaceChange {
    case unchanged
    case set(lat: Double, lng: Double, label: String)
    case clear
}

enum CityMapText {
    static func outageKind(_ k: String) -> String {
        switch k {
        case "water": return "вода"
        case "power": return "свет"
        case "gas": return "газ"
        case "road": return "дорога"
        default: return "прочее"
        }
    }

    /// «5 дек, 14:30» из ISO-строки; не разобралось — пусто.
    static func dateTime(_ iso: String?) -> String {
        guard let d = CityJSON.date(iso) else { return "" }
        return dateTimeFormatter.string(from: d)
    }

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM, HH:mm"
        return f
    }()

    /// «Отключение: вода · до 5 дек, 14:30».
    /// Круг Ф: начало в будущем — «Плановое отключение: вода · с … до …».
    static func outageLine(kind: String, from: String? = nil, to: String?) -> String {
        let t = dateTime(to)
        if let fd = CityJSON.date(from), fd > Date() {
            let f = dateTime(from)
            let base = "Плановое отключение: \(outageKind(kind)) · с \(f)"
            if t.isEmpty { return base }
            return "\(base) до \(t)"
        }
        let base = "Отключение: \(outageKind(kind))"
        if t.isEmpty { return base }
        return "\(base) · до \(t)"
    }

    static func hours(openNow: Bool, openUntil: String?, opensAt: String?) -> String {
        if openNow {
            if let u = openUntil, !u.isEmpty { return "Открыто до \(u)" }
            return "Открыто"
        }
        if let a = opensAt, !a.isEmpty { return "Откроется в \(a)" }
        return "Закрыто"
    }

    static func queue(_ q: CityMapQueue) -> String {
        switch q.level {
        case "free": return "Очередь: свободно (по данным кассы)"
        case "busy":
            if let m = q.waitMin, m > 0 { return "Очередь ≈ \(m) мин (по данным кассы)" }
            return "Большая очередь (по данным кассы)"
        default:
            if let m = q.waitMin, m > 0 { return "Очередь ≈ \(m) мин (по данным кассы)" }
            return "Очередь обычная (по данным кассы)"
        }
    }
}

extension CityMapText {
    /// Название вида заведения для поиска и подписей.
    static func kindTitle(_ k: String) -> String {
        switch k {
        case "shop": return "Магазин"
        case "restaurant": return "Ресторан"
        case "pharmacy": return "Аптека"
        case "service": return "Услуги"
        case "lodging": return "Жильё"
        default: return "Заведение"
        }
    }

    /// «350 м» / «1,2 км».
    static func distance(_ meters: Double) -> String {
        // Круг Е (geo №11): сначала округляем до 10 м, и 995–999 м это уже «1 км», а не «1000 м».
        let rounded = (meters / 10).rounded() * 10
        if rounded < 1000 { return "\(Int(rounded)) м" }
        let km = (meters / 100).rounded() / 10
        var s = String(format: "%.1f", km).replacingOccurrences(of: ".", with: ",")
        if s.hasSuffix(",0") { s = String(s.dropLast(2)) }   // «1 км», а не «1,0 км»
        return "\(s) км"
    }

    /// Приблизительная геопозиция: расстояние грубо («~1 км»), без «пешком».
    static func approxDistance(_ meters: Double) -> String {
        "~\(max(1, Int((meters / 1000).rounded()))) км"
    }

    /// Пешком ≈ 80 м/мин.
    static func walkMinutes(_ meters: Double) -> Int {
        max(1, Int((meters / 80).rounded()))
    }
}
