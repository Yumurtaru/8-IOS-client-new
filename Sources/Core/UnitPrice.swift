import Foundation

/*
  Цена «за 100 г / 100 мл» — ТОЛЬКО показ покупателю. Сервер сам считает и присылает
  price_per100 / price_old_per100 / per100_label; корзина, оформление, вес и опт
  остаются за кг/л. Нет price_per100 (старый сервер, штучный товар) — of(...) даёт nil,
  экран рисует цену как раньше. Только Foundation: файл проверяем тестами без SwiftUI.
 */
struct UnitPriceDisplay: Equatable {
    /// «56 ₽ / 100 г» — крупно.
    let main: String
    /// Обычная цена «560 ₽/кг» — мелко; nil, если единицы нет.
    let sub: String?
    /// Старая цена за 100 г «70 ₽ / 100 г»; nil — скидки нет.
    let old: String?
}

enum UnitPrice {
    static func of(per100: Decimal?, oldPer100: Decimal?, label: String?,
                   price: Decimal?, unit: String?) -> UnitPriceDisplay? {
        guard let p = per100, p > 0 else { return nil }
        let lbl = (label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "\u{00A0}")   // «100 г» не рвётся при переносе
        if lbl.isEmpty { return nil }
        var u = (unit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while u.hasSuffix(".") { u.removeLast() }
        let main = "\(Money.format(p))\u{00A0}/ \(lbl)"
        var sub: String? = nil
        if !u.isEmpty { sub = "\(Money.format(price ?? 0))/\(u)" }
        var old: String? = nil
        if let o = oldPer100, o > 0, o > p { old = "\(Money.format(o))\u{00A0}/ \(lbl)" }
        return UnitPriceDisplay(main: main, sub: sub, old: old)
    }

    static func of(_ p: Product) -> UnitPriceDisplay? {
        of(per100: p.pricePer100, oldPer100: p.priceOldPer100, label: p.per100Label, price: p.price, unit: p.unit)
    }

    static func of(_ d: ProductDetail) -> UnitPriceDisplay? {
        of(per100: d.pricePer100, oldPer100: d.priceOldPer100, label: d.per100Label, price: d.price, unit: d.unit)
    }

    static func of(_ c: CatalogItem) -> UnitPriceDisplay? {
        of(per100: c.pricePer100, oldPer100: c.priceOldPer100, label: c.per100Label, price: c.price, unit: c.unit)
    }

    static func of(_ it: CityFindItem) -> UnitPriceDisplay? {
        of(per100: it.pricePer100, oldPer100: it.priceOldPer100, label: it.per100Label, price: it.price, unit: it.product.unit)
    }
}
