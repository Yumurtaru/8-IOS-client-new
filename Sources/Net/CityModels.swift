import Foundation

// «Мой город» (лента, А5453) и «Найти в городе сейчас» (А5454): модели ответов v1.
//
// Разбор — JSONSerialization («как CourierModels»): не зависит от стратегии декодера, терпим к типам
// (числа и флаги могут прийти строкой), новое поле не ломает ничего, отсутствующее — значение по умолчанию.
// Деньги — только Decimal из строки "0.00"; количества товара — Double (бывают дробными, кг).

enum CityJSON {
    static func dict(_ v: Any?) -> [String: Any]? { v as? [String: Any] }

    static func array(_ v: Any?) -> [[String: Any]] {
        guard let list = v as? [Any] else { return [] }
        var out: [[String: Any]] = []
        for x in list {
            if let d = x as? [String: Any] { out.append(d) }
        }
        return out
    }

    /// Непустая строка или nil (null, пусто, число → строка).
    static func optStr(_ v: Any?) -> String? {
        guard let x = v else { return nil }
        if x is NSNull { return nil }
        let s = JSONLenient.str(x)
        return s.isEmpty ? nil : s
    }

    static func str(_ v: Any?) -> String { optStr(v) ?? "" }

    static func int(_ v: Any?) -> Int { JSONLenient.int(v) ?? 0 }

    static func optInt(_ v: Any?) -> Int? {
        guard let x = v else { return nil }
        if x is NSNull { return nil }
        return JSONLenient.int(x)
    }

    static func bool(_ v: Any?) -> Bool { JSONLenient.bool(v) ?? false }

    /// Деньги: строка "0.00" без потери точности (Decimal(string:)), запасной путь — число.
    static func decimal(_ v: Any?) -> Decimal? {
        guard let x = v else { return nil }
        if x is NSNull { return nil }
        if let s = x as? String {
            let t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            if let d = Decimal(string: t), !d.isNaN { return d }
            return nil
        }
        if let n = x as? NSNumber {
            if let d = Decimal(string: n.stringValue), !d.isNaN { return d }
        }
        return nil
    }

    /// Количество / координата (дробные допустимы); не деньги.
    static func double(_ v: Any?) -> Double? {
        guard let x = v else { return nil }
        if x is NSNull { return nil }
        if let n = x as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = x as? String {
            let t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            if let d = Double(t), d.isFinite { return d }
        }
        return nil
    }

    private static let isoPlain: ISO8601DateFormatter = ISO8601DateFormatter()
    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func date(_ s: String?) -> Date? {
        guard let t = s, !t.isEmpty else { return nil }
        if let d = isoPlain.date(from: t) { return d }
        return isoFrac.date(from: t)
    }

    /// «16:40» из ISO-строки как есть (местное время магазина); не разобралось — по часам телефона.
    static func clock(_ iso: String?) -> String {
        guard let t = iso, t.count >= 16 else { return "" }
        let chars = Array(t)
        if chars.count >= 16, chars[10] == "T", chars[13] == ":" {
            return String(chars[11..<16])
        }
        guard let d = date(t) else { return "" }
        return clockFormatter.string(from: d)
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "HH:mm"
        return f
    }()
    /// Пояс — autoupdatingCurrent: смена часового пояса телефона подхватывается без пересоздания форматтера.
    private static let localClockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.timeZone = TimeZone.autoupdatingCurrent
        f.dateFormat = "HH:mm"
        return f
    }()

    /// «16:40» по часам телефона: сервер отдаёт время в своём поясе (Москва), человек ждёт своё местное.
    /// Не разобралось как дата — запасной путь clock().
    static func localClock(_ iso: String?) -> String {
        guard let d = date(iso) else { return clock(iso) }
        return localClockFormatter.string(from: d)
    }

    /// «5 мин назад», «2 ч назад», «вчера», иначе «01.12.2026».
    static func ago(_ iso: String?) -> String {
        guard let d = date(iso) else { return "" }
        let sec = Int(Date().timeIntervalSince(d))
        if sec < 60 { return "только что" }
        if sec < 3600 { return "\(sec / 60) мин назад" }
        // Круг Х: «вчера» — по календарному дню, а не по 24–48 часам (в 00:30 запись 22:00 — уже «вчера»).
        let cal = Calendar.current
        if cal.isDateInToday(d) { return "\(sec / 3600) ч назад" }
        if cal.isDateInYesterday(d) { return "вчера" }
        return agoDateFormatter.string(from: d)
    }

    /// Один общий формат даты: создавать DateFormatter на каждую карточку при прокрутке дорого.
    private static let agoDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "dd.MM.yyyy"
        return f
    }()

    /// «12», «0,5», «1,25» — без «.0» у целых.
    static func qtyText(_ q: Double) -> String {
        if q == q.rounded() && abs(q) < 1e15 { return String(Int(q)) }
        return qtyFormatter.string(from: NSNumber(value: q)) ?? String(q)
    }

    private static let qtyFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.minimumFractionDigits = 0
        f.maximumFractionDigits = 3
        return f
    }()
}

// MARK: - Лента

struct FeedAuthor: Hashable {
    var type = "user"
    var id = 0
    var name = ""
    var avatarUrl: String?
    var shopSlug: String?
    var isMe = false
    var badge: String?

    init() {}
    init(json d: [String: Any]) {
        type = CityJSON.str(d["type"]).isEmpty ? "user" : CityJSON.str(d["type"])
        id = CityJSON.int(d["id"])
        name = CityJSON.str(d["name"])
        avatarUrl = CityJSON.optStr(d["avatar_url"])
        shopSlug = CityJSON.optStr(d["shop_slug"])
        isMe = CityJSON.bool(d["is_me"])
        badge = CityJSON.optStr(d["badge"])
    }
    var isCity: Bool { type == "city" }
    var isShop: Bool { type == "shop" }
}

struct FeedPhoto: Hashable, Identifiable {
    var id = 0
    var thumb: String?
    var card: String?
    var full: String?
    var w: Int?
    var h: Int?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        thumb = CityJSON.optStr(d["thumb"])
        card = CityJSON.optStr(d["card"])
        full = CityJSON.optStr(d["full"])
        w = CityJSON.optInt(d["w"])
        h = CityJSON.optInt(d["h"])
    }
}

struct FeedPollOption: Hashable, Identifiable {
    var id = 0
    var text = ""
    var votes = 0
    var percent = 0

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        text = CityJSON.str(d["text"])
        votes = CityJSON.int(d["votes"])
        percent = min(100, max(0, CityJSON.int(d["percent"])))
    }
}

struct FeedPoll: Hashable {
    var question = ""
    var options: [FeedPollOption] = []
    var totalVotes = 0
    var myVote: Int?
    var closesAt: String?
    var closed = false
    var resultsVisible = false

    init(json d: [String: Any]) {
        question = CityJSON.str(d["question"])
        options = CityJSON.array(d["options"]).map { FeedPollOption(json: $0) }
        totalVotes = CityJSON.int(d["total_votes"])
        myVote = CityJSON.optInt(d["my_vote"])
        closesAt = CityJSON.optStr(d["closes_at"])
        closed = CityJSON.bool(d["closed"])
        resultsVisible = CityJSON.bool(d["results_visible"])
    }
}

struct FeedPost: Identifiable, Equatable {
    var id = 0
    var cityId = 0
    var author = FeedAuthor()
    var topic = ""
    var topicLabel = ""
    var text = ""
    var photos: [FeedPhoto] = []
    var createdAt: String?
    var editedAt: String?
    var likesCount = 0
    var commentsCount = 0
    var liked = false
    var status = "published"
    var rejectReason: String?
    var canEdit = false
    var canDelete = false
    var shareUrl: String?
    var pinned = false
    var poll: FeedPoll?
    /// А5457: место на карте и отключение. Старый сервер — ключей нет, nil.
    var place: FeedPlace?
    var outage: FeedOutage?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        cityId = CityJSON.int(d["city_id"])
        if let a = CityJSON.dict(d["author"]) { author = FeedAuthor(json: a) }
        topic = CityJSON.str(d["topic"])
        topicLabel = CityJSON.str(d["topic_label"])
        text = CityJSON.str(d["text"])
        photos = CityJSON.array(d["photos"]).map { FeedPhoto(json: $0) }
        createdAt = CityJSON.optStr(d["created_at"])
        editedAt = CityJSON.optStr(d["edited_at"])
        likesCount = CityJSON.int(d["likes_count"])
        commentsCount = CityJSON.int(d["comments_count"])
        liked = CityJSON.bool(d["liked"])
        let st = CityJSON.str(d["status"])
        status = st.isEmpty ? "published" : st
        rejectReason = CityJSON.optStr(d["reject_reason"])
        canEdit = CityJSON.bool(d["can_edit"])
        canDelete = CityJSON.bool(d["can_delete"])
        shareUrl = CityJSON.optStr(d["share_url"])
        pinned = CityJSON.bool(d["pinned"])
        if let p = CityJSON.dict(d["poll"]) { poll = FeedPoll(json: p) }
        if let p = CityJSON.dict(d["place"]) { place = FeedPlace(json: p) }
        if let o = CityJSON.dict(d["outage"]) { outage = FeedOutage(json: o) }
    }

    var isPublished: Bool { status == "published" }
}

struct FeedComment: Identifiable {
    var id = 0
    var postId = 0
    var parentId: Int?
    var author = FeedAuthor()
    var text = ""
    var createdAt: String?
    var status = "published"
    var canDelete = false
    var repliesCount = 0
    /// Круг И: причина, по которой модератор скрыл/отклонил комментарий (только автору; старый сервер — nil).
    var rejectReason: String?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        postId = CityJSON.int(d["post_id"])
        parentId = CityJSON.optInt(d["parent_id"])
        if let a = CityJSON.dict(d["author"]) { author = FeedAuthor(json: a) }
        text = CityJSON.str(d["text"])
        createdAt = CityJSON.optStr(d["created_at"])
        let st = CityJSON.str(d["status"])
        status = st.isEmpty ? "published" : st
        canDelete = CityJSON.bool(d["can_delete"])
        repliesCount = CityJSON.int(d["replies_count"])
        rejectReason = CityJSON.optStr(d["reject_reason"])
    }
}

struct FeedTopic: Hashable, Identifiable {
    var code: String
    var label: String
    var id: String { code }
}

struct FeedMeta: Equatable {
    var topics: [FeedTopic] = []
    var rulesVersion = 1
    var rulesAccepted = false
    var canPost = true
    var cannotPostReason: String?

    init() {}
    init(json d: [String: Any]) {
        for t in CityJSON.array(d["topics"]) {
            let c = CityJSON.str(t["code"])
            if !c.isEmpty { topics.append(FeedTopic(code: c, label: CityJSON.str(t["label"]))) }
        }
        rulesVersion = max(1, CityJSON.int(d["rules_version"]))
        rulesAccepted = CityJSON.bool(d["rules_accepted"])
        // Нет ключа (старый сервер) — не запрещаем писать: решит сервер.
        canPost = d["can_post"] == nil ? true : CityJSON.bool(d["can_post"])
        cannotPostReason = CityJSON.optStr(d["cannot_post_reason"])
    }
}

struct FeedRules {
    var version = 1
    var title = ""
    var text = ""
}

// MARK: - Найти в городе

struct CityProductCard: Hashable {
    var id = 0
    var name = ""
    var photo: String?
    var unit = "шт"
    var barcode: String?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        name = CityJSON.str(d["name"])
        photo = CityJSON.optStr(d["photo"])
        let u = CityJSON.str(d["unit"])
        unit = u.isEmpty ? "шт" : u
        barcode = CityJSON.optStr(d["barcode"])
    }
}

struct CityShopCard: Hashable {
    var id = 0
    var slug = ""
    var name = ""
    var logo: String?
    var address = ""
    var lat: Double?
    var lng: Double?
    var openNow = true
    var openUntil: String?
    var opensAt: String?
    var phone: String?
    /// П-91: на сколько часов держится бронь (1–24). Нет поля (старый сервер) — nil.
    var reserveHours: Int?
    /// П-94: частное жильё — адрес без дома, точка примерная (без «Как дойти»). Нет ключа — false.
    var addressApprox = false

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        slug = CityJSON.str(d["slug"])
        name = CityJSON.str(d["name"])
        logo = CityJSON.optStr(d["logo"])
        address = CityJSON.str(d["address"])
        addressApprox = CityJSON.bool(d["address_approx"])
        lat = CityJSON.double(d["lat"])
        lng = CityJSON.double(d["lng"])
        openNow = d["open_now"] == nil ? true : CityJSON.bool(d["open_now"])
        openUntil = CityJSON.optStr(d["open_until"])
        opensAt = CityJSON.optStr(d["opens_at"])
        phone = CityJSON.optStr(d["phone"])
        if let h = CityJSON.optInt(d["reserve_hours"]), h >= 1, h <= 24 { reserveHours = h }
    }
}

/// П-91: подсказка поиска {text, kind, type}; kind: product / category. Старый сервер — только text.
struct CityFindSuggestion: Identifiable, Hashable {
    var text = ""
    var kind = ""
    var id: String { text }

    init(text: String, kind: String) {
        self.text = text
        self.kind = kind
    }

    init?(json d: [String: Any]) {
        let t = CityJSON.str(d["text"])
        if t.isEmpty { return nil }
        text = t
        var k = CityJSON.str(d["kind"])
        if k.isEmpty { k = CityJSON.str(d["type"]) }
        kind = k
    }

    var symbol: String {
        switch kind {
        case "category": return "square.grid.2x2"
        case "product", "dish": return "bag"
        default: return "magnifyingglass"
        }
    }
}

/// П-91: «Часто ищут» — запрос города за 7 суток.
struct CityFindPopular: Identifiable, Hashable {
    var text = ""
    var count = 0
    var id: String { text }

    init?(json d: [String: Any]) {
        let t = CityJSON.str(d["text"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count < 2 { return nil }
        text = t
        count = CityJSON.int(d["count"])
    }
}

struct CityFindItem: Identifiable {
    var product: CityProductCard
    var shop: CityShopCard
    var price: Decimal?
    var oldPrice: Decimal?
    var availability = "usually"
    var qty: Double?
    var stockAt: String?
    var distanceM: Int?
    var canReserve = false
    var canDeliver = false
    /// П-91: дробное количество (кг, л) по данным сервера. Нет поля — nil: считаем по единице (запасной путь).
    var qtyFractional: Bool?
    /// П-91: потолок одной брони от сервера (строка «3» / «1.25»). Нет поля / usually — nil: считаем формулой.
    var reserveMax: Double?
    /// Цена за 100 г / 100 мл (только показ). Нет ключа — nil, цена как раньше.
    var pricePer100: Decimal?
    var priceOldPer100: Decimal?
    var per100Label: String?

    var id: String { "\(shop.id)-\(product.id)" }

    init(json d: [String: Any]) {
        product = CityProductCard(json: CityJSON.dict(d["product"]) ?? [:])
        shop = CityShopCard(json: CityJSON.dict(d["shop"]) ?? [:])
        price = CityJSON.decimal(d["price"])
        oldPrice = CityJSON.decimal(d["old_price"])
        let a = CityJSON.str(d["availability"])
        availability = a.isEmpty ? "usually" : a
        qty = CityJSON.double(d["qty"])
        stockAt = CityJSON.optStr(d["stock_at"])
        distanceM = CityJSON.optInt(d["distance_m"])
        canReserve = CityJSON.bool(d["can_reserve"])
        canDeliver = CityJSON.bool(d["can_deliver"])
        if d["qty_fractional"] != nil { qtyFractional = CityJSON.bool(d["qty_fractional"]) }
        if let m = CityJSON.double(d["reserve_max"]), m > 0 { reserveMax = m }
        if let v = CityJSON.decimal(d["price_per100"]), v > 0 { pricePer100 = v }
        if let v = CityJSON.decimal(d["price_old_per100"]), v > 0 { priceOldPer100 = v }
        per100Label = CityJSON.optStr(d["per100_label"])
    }
}

struct CityReservation: Identifiable {
    var id = 0
    var number: String?
    var shop: CityShopCard
    var product: CityProductCard
    var qty: Double = 1
    var price: Decimal?
    var total: Decimal?
    var holdUntil: String?
    /// П-91: «ЧЧ:ММ» по часам города магазина. Нет поля — nil (берём время из hold_until).
    var holdUntilHm: String?
    var status = "reserved"
    var pickupCode = ""

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        number = CityJSON.optStr(d["number"])
        shop = CityShopCard(json: CityJSON.dict(d["shop"]) ?? [:])
        product = CityProductCard(json: CityJSON.dict(d["product"]) ?? [:])
        qty = CityJSON.double(d["qty"]) ?? 1
        price = CityJSON.decimal(d["price"])
        total = CityJSON.decimal(d["total"])
        holdUntil = CityJSON.optStr(d["hold_until"])
        holdUntilHm = CityJSON.optStr(d["hold_until_hm"])
        let s = CityJSON.str(d["status"])
        status = s.isEmpty ? "reserved" : s
        pickupCode = CityJSON.str(d["pickup_code"])
    }

    /// «ЧЧ:ММ» срока брони: сначала hold_until_hm сервера, иначе время из hold_until.
    var holdClock: String {
        if let h = holdUntilHm, h.count == 5, h.dropFirst(2).hasPrefix(":") { return h }
        return CityJSON.localClock(holdUntil)
    }

    var statusLabel: String {
        switch status {
        case "issued": return "Выдано"
        case "cancelled": return "Отменено"
        case "expired": return "Истекла"
        default: return "Забронировано"
        }
    }
}
