import Foundation

struct RecentProduct: Codable, Identifiable, Hashable {
    // price — Decimal; старые записи на диске (Double-число) читает LenientDecimal.
    let id: Int; let name: String; let photo: String?; @LenientDecimal var price: Decimal?
    let shopId: Int?; let shopName: String?
    /// Круг Д (catalog №5): город, где смотрели, и когда записана цена (секунды с 1970). Нет — старая запись.
    var cityId: Int? = nil
    var savedAt: Double? = nil
}

/// Хранилище «недавно смотрели» (локально, до 12 товаров).
enum RecentStore {
    private static let key = "recently_viewed"
    /// Город приложения сейчас (0 — не выбран).
    private static var currentCity: Int { UserDefaults.standard.integer(forKey: "cityId") }
    /// Цена записи считается «свежей» шесть часов; старше — не показываем как текущую.
    private static let priceTTL: TimeInterval = 6 * 3600

    /// Всё, что на диске (без отбора по городу).
    private static func loadAll() -> [RecentProduct] {
        guard let d = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([LossyElement<RecentProduct>].self, from: d) else { return [] }
        // 25-BI-2: одна битая запись не стирает весь список «недавно смотрели».
        return list.compactMap { $0.value }
    }
    private static func saveAll(_ list: [RecentProduct]) {
        if let d = try? JSONEncoder().encode(list) { UserDefaults.standard.set(d, forKey: key) }
    }
    /// Только товары текущего города (записи без города — прежние — показываем).
    static func load() -> [RecentProduct] {
        let c = currentCity
        return loadAll().filter { c == 0 || $0.cityId == nil || $0.cityId == c }
    }
    static func add(_ p: RecentProduct) {
        var item = p
        let c = currentCity
        item.cityId = c == 0 ? nil : c
        item.savedAt = Date().timeIntervalSince1970
        var list = loadAll().filter { $0.id != p.id }
        list.insert(item, at: 0)
        saveAll(Array(list.prefix(12)))
    }
    /// Товара больше нет (404 при открытии) — убираем из списка.
    static func remove(_ id: Int) {
        let list = loadAll()
        let kept = list.filter { $0.id != id }
        if kept.count != list.count { saveAll(kept) }
    }
    /// Цену показываем, только если её записали недавно (иначе это не «текущая» цена).
    static func priceIsFresh(_ r: RecentProduct) -> Bool {
        guard let t = r.savedAt else { return false }
        return Date().timeIntervalSince1970 - t < priceTTL
    }
    /// Фоновое обновление: у записей со старой ценой берём свежую карточку; 404 — запись убираем.
    /// Ошибки сети ничего не меняют. Не больше 12 запросов (длина списка), по одному.
    static func refreshStale() async {
        let stale = load().filter { !priceIsFresh($0) }
        for r in stale {
            if Task.isCancelled { return }
            do {
                let d: ProductDetail = try await API.shared.get("api/v1/products/\(r.id)")
                var list = loadAll()
                guard let i = list.firstIndex(where: { $0.id == r.id }) else { continue }
                var upd = RecentProduct(id: d.id, name: d.name ?? r.name,
                                        photo: d.photos?.first?.pathWebp ?? r.photo,
                                        price: d.price, shopId: d.shopId ?? r.shopId,
                                        shopName: d.shopName ?? r.shopName)
                upd.cityId = list[i].cityId
                upd.savedAt = Date().timeIntervalSince1970
                list[i] = upd
                saveAll(list)
            } catch {
                if (error as? APIError)?.rejectStatus == 404 { remove(r.id) }
            }
        }
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}
