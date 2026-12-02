import Foundation

/// П-92: тексты отказов оформления по машинным кодам (min_order, items_unavailable).
/// Сумма и остатки приходят строками «1000.00» (деньги — только Decimal).
enum CheckoutReject {
    /// «Добавьте ещё на N ₽ — минимальный заказ M ₽». nil — сервер сумму не назвал (старый сервер):
    /// остаётся его текст.
    static func minOrderText(minOrder: Decimal?, cartTotal: Decimal) -> String? {
        guard let m = minOrder, m > 0 else { return nil }
        let missing = m - cartTotal
        if missing > 0 {
            return "Добавьте ещё на \(Money.format(missing)) — минимальный заказ \(Money.format(m))"
        }
        return "Минимальный заказ \(Money.format(m)) — с учётом скидок и баллов сумма меньше"
    }

    /// «Осталось N» (остаток точно известен) или «Нет в наличии».
    static func stockText(_ left: Decimal?) -> String {
        guard let q = left else { return "Нет в наличии — уберите или замените позицию" }
        if q <= 0 { return "Нет в наличии" }
        let t = NSDecimalNumber(decimal: q).stringValue.replacingOccurrences(of: ".", with: ",")
        return "Осталось \(t)"
    }
}
