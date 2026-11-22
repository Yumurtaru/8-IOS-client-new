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
        // Организация: тот же экран, что открывается по тапу на уведомление
        // «новое заведение в городе».
        var shopSlug: String?
        if url.host == "shop", let first = parts.first {                       // yumurta://shop/СЛАГ
            shopSlug = first
        } else if let idx = parts.firstIndex(of: "shop"), idx + 1 < parts.count { // https://.../shop/СЛАГ
            shopSlug = parts[idx + 1]
        }
        // Ссылка на товар .../shop/{slug}/product/{pslug}: в модели Product слага нет, открыть
        // карточку по нему нельзя — показываем страницу во встроенном Safari (универсальные
        // ссылки внутри SFSafariViewController не срабатывают, цикла нет).
        if let slug = shopSlug, let idx = parts.firstIndex(of: "product"), idx >= 1, idx + 1 < parts.count,
           parts[idx - 1] == slug {
            let ps = parts[idx + 1]
            let okRe = "^[A-Za-z0-9_-]{1,120}$"
            if slug.range(of: okRe, options: .regularExpression) != nil,
               ps.range(of: okRe, options: .regularExpression) != nil,
               let web = URL(string: "\(API.base)/shop/\(slug)/product/\(ps)") {
                DispatchQueue.main.async { Self.presentSafari(web) }
                return true
            }
        }
        // Слаг идёт прямо в путь запроса к API — пускаем только «правильные»
        // (латиница, цифры, дефис). Ссылка из письма или QR с %3F, %2F или
        // пробелом раньше меняла адрес запроса или роняла приложение.
        if let slug = shopSlug, slug.range(of: "^[A-Za-z0-9_-]{1,120}$", options: .regularExpression) != nil {
            DispatchQueue.main.async { NavCoordinator.shared.openOrg(slug: slug) }
            return true
        }
        if shopSlug != nil { return false }
        var code: String?
        if url.host == "r", let first = parts.first {            // yumurta://r/КОД
            code = first
        } else if let idx = parts.firstIndex(of: "r"), idx + 1 < parts.count { // https://.../r/КОД
            code = parts[idx + 1]
        }
        if let code = code, !code.isEmpty {
            let value = code.uppercased()
            DispatchQueue.main.async { self.referralCode = value }
            return true
        }
        return false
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
