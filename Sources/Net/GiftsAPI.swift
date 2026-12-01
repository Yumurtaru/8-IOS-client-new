import Foundation

// А5456: «Подарки» и «Подвешенное». Ручки: /api/v1/gifts*, /api/v1/shops/{id}/hanging, /api/v1/hanging/summary.
// Идёт через CityAPI.call: тот же разбор конверта, ошибок и error.code (feature_disabled → раздел прячется).
// Разбор толерантный: количества — число или строка (бывают дробные), новые поля — необязательные.

/// Подарок (GiftClient). code / qr — только получателю и только пока active.
struct GiftItem: Identifiable, Hashable {
    var id = 0
    var status = ""
    var shop = CityShopCard(json: [:])
    var productId = 0
    var productName = ""
    var productPhoto: String?
    var productPhotoThumb: String?
    var qtyTotal: Double = 1
    var qtyLeft: Double = 1
    var greeting: String?
    var giverName: String?
    var recipientPhoneMasked: String?
    var code: String?
    var qr: String?
    var expiresAt: String?
    var createdAt: String?

    init(json d: [String: Any]) {
        id = CityJSON.int(d["id"])
        status = CityJSON.str(d["status"])
        shop = CityShopCard(json: CityJSON.dict(d["shop"]) ?? [:])
        let p = CityJSON.dict(d["product"]) ?? [:]
        productId = CityJSON.int(p["id"])
        productName = CityJSON.str(p["name"])
        productPhoto = CityJSON.optStr(p["photo"])
        productPhotoThumb = CityJSON.optStr(p["image_thumb"])
        qtyTotal = CityJSON.double(d["qty_total"]) ?? 1
        qtyLeft = CityJSON.double(d["qty_left"]) ?? qtyTotal
        greeting = CityJSON.optStr(d["greeting"])
        giverName = CityJSON.optStr(d["giver_name"])
        recipientPhoneMasked = CityJSON.optStr(d["recipient_phone_masked"])
        code = CityJSON.optStr(d["code"])
        qr = CityJSON.optStr(d["qr"])
        expiresAt = CityJSON.optStr(d["expires_at"])
        createdAt = CityJSON.optStr(d["created_at"])
    }

    var isActive: Bool { status == "active" }
    /// Весовой или несколько штук — показываем «Осталось X из Y».
    var showsRemainder: Bool { qtyTotal > 1 || qtyTotal != qtyTotal.rounded() }
}

/// Строка «подвешено» в заведении.
struct HangingLine: Identifiable, Hashable {
    var id = 0
    var name = ""
    var qty: Double = 0
    init(json d: [String: Any]) {
        id = CityJSON.int(d["product_id"])
        name = CityJSON.str(d["product_name"])
        qty = CityJSON.double(d["qty_available"]) ?? 0
    }
}

struct HangingShop: Hashable {
    var items: [HangingLine] = []
    var total: Double = 0
}

/// Заведение в сводке по городу.
struct HangingCityShop: Identifiable, Hashable {
    var id = 0
    var slug = ""
    var name = ""
    var total: Double = 0
    init(json d: [String: Any]) {
        let s = CityJSON.dict(d["shop"]) ?? [:]
        id = CityJSON.int(s["id"])
        slug = CityJSON.str(s["slug"])
        name = CityJSON.str(s["name"])
        total = CityJSON.double(d["total_qty"]) ?? 0
    }
}

struct HangingCity: Hashable {
    var total: Double = 0
    var shops: [HangingCityShop] = []
}

enum GiftsAPI {
    static func list(box: String) async throws -> [GiftItem] {
        let r = try await CityAPI.call("GET", "api/v1/gifts", query: ["box": box])
        return CityJSON.array(r.data["items"]).map { GiftItem(json: $0) }.filter { $0.id > 0 }
    }

    static func one(_ id: Int) async throws -> GiftItem {
        let r = try await CityAPI.call("GET", "api/v1/gifts/\(id)")
        guard let g = CityJSON.dict(r.data["gift"]) else {
            throw CityError(message: "Подарок не найден", code: "not_found", status: 404)
        }
        return GiftItem(json: g)
    }

    static func hanging(shopId: Int) async throws -> HangingShop {
        let r = try await CityAPI.call("GET", "api/v1/shops/\(shopId)/hanging")
        var h = HangingShop()
        h.items = CityJSON.array(r.data["items"]).map { HangingLine(json: $0) }.filter { $0.qty > 0 }
        h.total = CityJSON.double(r.data["total_qty"]) ?? 0
        return h
    }

    static func citySummary(cityId: Int?) async throws -> HangingCity {
        var q: [String: String] = [:]
        if let c = cityId, c > 0 { q["city_id"] = String(c) }
        let r = try await CityAPI.call("GET", "api/v1/hanging/summary", query: q)
        var h = HangingCity()
        h.total = CityJSON.double(r.data["city_total_qty"]) ?? 0
        h.shops = CityJSON.array(r.data["shops"]).map { HangingCityShop(json: $0) }.filter { $0.id > 0 }
        return h
    }
}
