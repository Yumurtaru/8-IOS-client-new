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

    init(data d: [String: Any]) {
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

enum CityMapAPI {
    static let defaultStyle = "https://tiles.openfreemap.org/styles/liberty"
    static let darkStyle = "https://tiles.openfreemap.org/styles/dark"

    /// layers — список слоёв сервера через запятую (shops, promos, queue, feed, outages); nil — все.
    /// Выбор места (пикер) просит только «outages»: ему нужен центр города, а не 1900 заведений.
    static func fetch(cityId: Int?, layers: String? = nil) async throws -> CityMapData {
        var q: [String: String] = [:]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        if let l = layers, !l.isEmpty { q["layers"] = l }
        let r = try await CityAPI.call("GET", "api/v1/city-map", query: q)
        if layers == nil { CityMapCache.save(cityId: cityId, data: r.data) }
        return CityMapData(data: r.data)
    }

    /// Адрес стиля: нет / пусто / не http(s) — стиль по умолчанию (для тёмной темы — тёмный стиль OpenFreeMap).
    /// Сервер всегда присылает стиль (при пустой настройке — liberty): если он равен стилю по умолчанию,
    /// в тёмной теме берём тёмный; чужой стиль используем как есть.
    static func styleURL(_ raw: String?, dark: Bool = false) -> URL {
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
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM, HH:mm"
        return f.string(from: d)
    }

    /// «Отключение: вода · до 5 дек, 14:30».
    static func outageLine(kind: String, to: String?) -> String {
        let base = "Отключение: \(outageKind(kind))"
        let t = dateTime(to)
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
        if meters < 1000 { return "\(Int((meters / 10).rounded()) * 10) м" }
        let km = (meters / 100).rounded() / 10
        let s = String(format: "%.1f", km).replacingOccurrences(of: ".", with: ",")
        return "\(s) км"
    }

    /// Пешком ≈ 80 м/мин.
    static func walkMinutes(_ meters: Double) -> Int {
        max(1, Int((meters / 80).rounded()))
    }
}
