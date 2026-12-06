import Combine
import Foundation
import SafariServices
import UIKit

/// Связывает Siri/Shortcuts и внешние ссылки (Universal Links / custom scheme) с навигацией.
final class DeepLinkRouter: ObservableObject {
    static let shared = DeepLinkRouter()
    @Published var requestedTab: Int?     // 0 главная, 2 корзина, 3 заказы
    @Published var referralCode: String?  // код из ссылки .../r/КОД
    private init() {}

    /// Разбирает входящую ссылку:
    ///   https://yumurta.ru/r/КОД   / yumurta://r/КОД      — приглашение
    ///   https://yumurta.ru/shop/СЛАГ / yumurta://shop/СЛАГ — организация
    /// true — ссылку узнали и открыли внутри приложения (сторис по false
    /// открывают её в браузере, чтобы «Подробнее» не молчало).
    @discardableResult
    func handle(url: URL) -> Bool {
        let parts = url.pathComponents.filter { $0 != "/" }
        // Веб-ссылка чужого сайта (из сторис, чата, QR) с «/shop/…» или «/r/…» в пути не должна
        // открывать наши экраны: только свой домен (универсальные ссылки приходят только с него).
        let linkScheme = url.scheme?.lowercased() ?? ""
        if linkScheme == "http" || linkScheme == "https" {
            let linkHost = url.host?.lowercased() ?? ""
            if linkHost != "yumurta.ru" && !linkHost.hasSuffix(".yumurta.ru") { return false }
        }
        // Виджеты и Live Activity: yumurta://order/<id>[?repeat=1], yumurta://orders,
        // yumurta://bonuses. Отдельно, чтобы не мешать ссылкам на заведения и коды.
        if url.scheme == "yumurta", let host = url.host, ["order", "orders", "bonuses"].contains(host) {
            return handleOrderWidgetLink(host: host, parts: parts, url: url)
        }
        // Как на Android: yumurta://search[?q=…] (q игнорируется), yumurta://cart,
        // yumurta://parcel — тот же путь, что у быстрых действий иконки (AppRoute).
        if url.scheme?.lowercased() == "yumurta", let host = url.host?.lowercased() {
            switch host {
            case "search": AppRoute.perform(.search); return true
            case "cart": AppRoute.perform(.cart); return true
            case "parcel": AppRoute.perform(.sendParcel); return true
            // Возврат со страницы оплаты ЮKassa (return_url «yumurta://pay/return»): экран
            // кошелька сам закрывает лист Safari и сразу проверяет статус. Раньше ссылка
            // не узнавалась, и лист оставался открытым на странице банка.
            case "pay":
                DispatchQueue.main.async { NotificationCenter.default.post(name: .ymPayReturned, object: nil) }
                return true
            default: break
            }
        }
        // Общий заказ (П-72 п.3): https://yumurta.ru/g/КОД и yumurta://g/КОД.
        var groupRaw: String?
        if url.scheme == "yumurta" {
            if url.host == "g" { groupRaw = parts.first }
        } else if parts.count >= 2, parts[0] == "g",
                  ["yumurta.ru", "www.yumurta.ru"].contains(url.host?.lowercased() ?? "") {
            groupRaw = parts[1]
        }
        if let raw = groupRaw {
            guard let code = GroupCartAPI.clean(raw) else { return false }
            DispatchQueue.main.async { NavCoordinator.shared.openGroup(code: code) }
            return true
        }
        // Круг И: пост «Мой город» — https://yumurta.ru/feed?post=N и yumurta://feed?post=N.
        // Тот же путь, что у push city_feed: профиль → пост (гость пост читает). Без post — не наша ссылка.
        let isFeedLink = url.scheme?.lowercased() == "yumurta" ? url.host?.lowercased() == "feed" : parts.first == "feed"
        if isFeedLink {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let raw = items.first(where: { $0.name == "post" })?.value, let pid = Int(raw), pid > 0 {
                Self.openFeedPost(pid)
                return true
            }
            // Круг Т: без post — сама лента «Мой город» (/feed есть в AASA; ранее уходило в Safari).
            // Только ровно /feed (не /feed/{token}.xml и т. п.) — иначе ссылка не наша.
            if url.scheme?.lowercased() == "yumurta" || parts.count == 1 {
                Self.openFeedRoot()
                return true
            }
        }
        // Организация: тот же экран, что открывается по тапу на уведомление
        // «новое заведение в городе».
        var shopSlug: String?
        if url.host == "shop", let first = parts.first {                       // yumurta://shop/СЛАГ
            shopSlug = first
        } else if let idx = parts.firstIndex(of: "shop"), idx + 1 < parts.count { // https://.../shop/СЛАГ
            shopSlug = parts[idx + 1]
        }
        // Ссылка на товар .../shop/{slug}/product/{pslug} (П-87): id по слагам даёт
        // GET api/v1/products/by-slug — карточка открывается в приложении. Нет id (404, 429,
        // сеть, таймаут 5 с) — страница во встроенном Safari (универсальные ссылки внутри
        // SFSafariViewController не срабатывают, цикла нет). Query и fragment отброшены,
        // pathComponents уже percent-decoded.
        if let slug = shopSlug, let idx = parts.firstIndex(of: "product"), idx >= 1, idx + 1 < parts.count,
           parts[idx - 1] == slug {
            let ps = parts[idx + 1]
            if Self.validSlug(slug), Self.validSlug(ps) {
                Self.openProductLink(shop: slug, product: ps, from: Visits.linkFrom(url))
                return true
            }
        }
        // Слаг идёт прямо в путь запроса к API — пускаем только «правильные»
        // (латиница, цифры, дефис). Ссылка из письма или QR с %3F, %2F или
        // пробелом раньше меняла адрес запроса или роняла приложение.
        // Круг Г: слаг заведения до ~190 знаков (колонка slug) — лимит 200, как на Android.
        if let slug = shopSlug, slug.range(of: "^[A-Za-z0-9_-]{1,200}$", options: .regularExpression) != nil {
            let from = Visits.linkFrom(url)
            DispatchQueue.main.async { NavCoordinator.shared.openOrg(slug: slug, from: from) }
            return true
        }
        if shopSlug != nil { return false }
        var code: String?
        if url.host == "r", let first = parts.first {            // yumurta://r/КОД
            code = first
        } else if let idx = parts.firstIndex(of: "r"), idx + 1 < parts.count { // https://.../r/КОД
            code = parts[idx + 1]
        }
        // Код приглашения потом уходит на сервер — пускаем только буквы, цифры, «-» и «_».
        if let code = code, code.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil {
            let value = code.uppercased()
            DispatchQueue.main.async { self.referralCode = value }
            return true
        }
        return false
    }

    /// Входящая ссылка (onOpenURL / универсальная): не разобрали — для своего домена открываем в браузере,
    /// а не оставляем человека на прежнем экране (`/shop/` без слага, `/g/мусор`, `/r/мусор`).
    func handleIncoming(_ url: URL) {
        if handle(url: url) { return }
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        guard scheme == "https" || scheme == "http", host == "yumurta.ru" || host == "www.yumurta.ru" else { return }
        DispatchQueue.main.async { Self.presentSafari(url) }
    }

    private static func openFeedRoot() {
        DispatchQueue.main.async {
            let nav = NavCoordinator.shared
            nav.revealForPush(closeAll: true) {
                DeepLinkRouter.shared.requestedTab = 0
                nav.profileOpen = true
                ProfilePushIntent.open(.cityFeed)
            }
        }
    }

    private static func openFeedPost(_ id: Int) {
        DispatchQueue.main.async {
            let nav = NavCoordinator.shared
            nav.revealForPush(closeAll: true) {
                DeepLinkRouter.shared.requestedTab = 0
                nav.profileOpen = true
                ProfilePushIntent.open(.cityPost(id))
            }
        }
    }

    /// Слаг из ссылки (уже decoded): не пустой, без «/», не «.» и «..», разумной длины.
    private static func validSlug(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 200 && !s.contains("/") && s != "." && s != ".."
    }

    /// Слаги ссылок товара, которые сейчас резолвятся (только главный поток): повторный тап
    /// или повторная доставка той же ссылки не открывает карточку/браузер дважды.
    private static var productLinkBusy = Set<String>()

    private static func openProductLink(shop: String, product: String, from: VisitFrom) {
        DispatchQueue.main.async {
            let key = "\(shop)/\(product)"
            if productLinkBusy.contains(key) { return }
            productLinkBusy.insert(key)
            Task {
                let id = await fetchProductId(shop: shop, product: product)
                DispatchQueue.main.async {
                    productLinkBusy.remove(key)
                    finishProductLink(id: id, shop: shop, product: product, from: from)
                }
            }
        }
    }

    /// id товара по слагам; nil — не найден / ошибка / дольше 5 с.
    private static func fetchProductId(shop: String, product: String) async -> Int? {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        guard let s = shop.addingPercentEncoding(withAllowedCharacters: allowed),
              let p = product.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        let path = "api/v1/products/by-slug/\(s)/\(p)"
        return await withTaskGroup(of: Int?.self) { group in
            group.addTask {
                let ref: ProductSlugRef? = try? await API.shared.get(path)
                return ref?.id
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return nil
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? nil
        }
    }

    private static func finishProductLink(id: Int?, shop: String, product: String, from: VisitFrom) {
        if let pid = id, pid > 0 {
            let nav = NavCoordinator.shared
            nav.revealForPush(closeAll: true) {
                DeepLinkRouter.shared.requestedTab = 0
                nav.pendingProductFrom = from
                nav.pendingProductId = pid
            }
            return
        }
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        if let s = shop.addingPercentEncoding(withAllowedCharacters: allowed),
           let p = product.addingPercentEncoding(withAllowedCharacters: allowed),
           let web = URL(string: "\(API.base)/shop/\(s)/product/\(p)") {
            presentSafari(web)
        }
    }

    /// Встроенный Safari поверх самого верхнего экрана.
    private static func presentSafari(_ url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "https" || scheme == "http" else { return }
        let vc = SFSafariViewController(url: url)
        vc.preferredControlTintColor = UIColor(YMColor.accent)
        var top = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }?
            .rootViewController
        while let p = top?.presentedViewController { top = p }
        top?.present(vc, animated: true)
    }

    /// Ссылки виджетов: заказ (с повтором или без), список заказов, бонусы.
    private func handleOrderWidgetLink(host: String, parts: [String], url: URL) -> Bool {
        let nav = NavCoordinator.shared
        if host == "bonuses" {
            DispatchQueue.main.async {
                nav.revealForPush(closeAll: true) {
                    DeepLinkRouter.shared.requestedTab = 0
                    nav.profileOpen = true
                    ProfilePushIntent.open(.bonuses)
                }
            }
            return true
        }
        if host == "orders" {
            DispatchQueue.main.async { nav.revealForPush(closeAll: true) { DeepLinkRouter.shared.requestedTab = 3 } }
            return true
        }
        guard let raw = parts.first, let id = Int(raw), id > 0 else { return false }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let again = items.contains { $0.name == "repeat" && $0.value == "1" }
        DispatchQueue.main.async { OrderRepeatIntent.open(id, repeatOrder: again) }
        return true
    }
}

/// Код приглашения гостя из ссылки /r/КОД: хранится до входа (7 дней), потом «Применить код друга …?».
enum ReferralPending {
    private static let codeKey = "ym.referralPending.code"
    private static let atKey = "ym.referralPending.at"
    static func save(_ code: String) {
        UserDefaults.standard.set(code, forKey: codeKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: atKey)
    }
    static func load() -> String? {
        guard let c = UserDefaults.standard.string(forKey: codeKey), !c.isEmpty else { return nil }
        let at = UserDefaults.standard.double(forKey: atKey)
        if at <= 0 || Date().timeIntervalSince1970 - at > 7 * 86400 { clear(); return nil }
        return c
    }
    static func clear() {
        UserDefaults.standard.removeObject(forKey: codeKey)
        UserDefaults.standard.removeObject(forKey: atKey)
    }
}

/// П-87: ответ GET api/v1/products/by-slug/{shop}/{product} (конверт v1, data).
struct ProductSlugRef: Decodable {
    @LenientInt var id: Int?
    @LenientInt var shopId: Int?
    // Клиент декодирует через convertFromSnakeCase: shop_id -> shopId (CodingKeys с «shop_id» дали бы nil).
}
