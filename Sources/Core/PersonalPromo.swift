import SwiftUI

/*
  Волна 2 маркетинга (п.1): личные одноразовые промокоды (CART-/BACK-/BDAY-…).
  GET api/v1/profile/promo-codes -> {items:[{code, title, type, value, min_order, expires_at, origin}]}.
  Всё необязательное: старый сервер ручки не знает (404) — чипов просто нет.
  Деньги и проценты — Decimal (строкой "10.00" или числом), неизвестный type — просто без суммы.
  Клиент декодирует с convertFromSnakeCase: CodingKeys не нужны (min_order -> minOrder).
  Пуш с data.promo_code: код запоминаем (PendingPromoCode) и подставляем при оформлении.
*/
struct PersonalPromoCode: Codable, Hashable, Identifiable {
    @LenientText var code: String?
    @LenientText var title: String?
    /// percent | fixed | free_delivery | другое (неизвестное — без суммы в подписи).
    @LenientText var type: String?
    @LenientDecimal var value: Decimal?
    @LenientDecimal var minOrder: Decimal?
    /// ISO 8601 с зоной.
    @LenientText var expiresAt: String?
    /// cart | back | bday | другое.
    @LenientText var origin: String?

    var id: String { code ?? "" }
}

enum PersonalPromoLogic {
    /// Чистим код: пробелы по краям, верхний регистр, только буквы/цифры/дефис/подчёркивание, до 40 знаков.
    static func clean(_ raw: Any?) -> String? {
        guard let s = raw as? String else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if t.isEmpty || t.count > 40 { return nil }
        let ok = t.unicodeScalars.allSatisfy { u in
            (u.value >= 48 && u.value <= 57) || (u.value >= 65 && u.value <= 90) || u.value == 45 || u.value == 95
        }
        return ok ? t : nil
    }

    /// Только пригодные: код непустой, срок не вышел, без повторов, не больше пяти.
    static func visible(_ list: [PersonalPromoCode], now: Date = Date()) -> [PersonalPromoCode] {
        var seen = Set<String>()
        var out: [PersonalPromoCode] = []
        for c in list {
            guard let code = clean(c.code), !seen.contains(code) else { continue }
            if let until = CityJSON.date(c.expiresAt), until < now { continue }
            seen.insert(code)
            out.append(c)
            if out.count >= 5 { break }
        }
        return out
    }

    /// «−10%», «−150 ₽», «бесплатная доставка»; неизвестный вид или нет значения — nil.
    static func discountText(_ c: PersonalPromoCode) -> String? {
        switch c.type ?? "" {
        case "percent":
            guard let v = c.value, v > 0 else { return nil }
            return "−\(ReviewRewardText.pointsText(v))%"
        case "fixed":
            guard let v = c.value, v > 0 else { return nil }
            return "−" + Money.format(v)
        case "free_delivery":
            return "бесплатная доставка"
        default:
            return nil
        }
    }

    private static let untilFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "dd.MM"
        return f
    }()

    /// «до 12.12»; нет даты — пусто.
    static func untilText(_ iso: String?) -> String {
        guard let d = CityJSON.date(iso) else { return "" }
        return "до \(untilFormatter.string(from: d))"
    }

    /// «CART-7K3MQ9XD −10% до 12.12».
    static func chipText(_ c: PersonalPromoCode) -> String {
        var parts: [String] = [clean(c.code) ?? ""]
        if let d = discountText(c) { parts.append(d) }
        let u = untilText(c.expiresAt)
        if !u.isEmpty { parts.append(u) }
        return parts.joined(separator: " ")
    }
}

enum PersonalPromoAPI {
    /// Личные коды вошедшего; гостю, при сбое и на старом сервере — пусто.
    static func fetch() async -> [PersonalPromoCode] {
        guard Session.shared.isLoggedIn else { return [] }
        let list: [PersonalPromoCode] = (try? await API.shared.list("api/v1/profile/promo-codes")) ?? []
        return PersonalPromoLogic.visible(list)
    }
}

/// Код из пуша (data.promo_code): помним до оформления, но не дольше недели.
enum PendingPromoCode {
    private static let codeKey = "ym.pendingPromoCode"
    private static let atKey = "ym.pendingPromoCode.at"
    private static let ttl: TimeInterval = 7 * 24 * 3600

    static func remember(from userInfo: [AnyHashable: Any]) {
        guard let c = PersonalPromoLogic.clean(userInfo["promo_code"]) else { return }
        let d = UserDefaults.standard
        d.set(c, forKey: codeKey)
        d.set(Date().timeIntervalSince1970, forKey: atKey)
    }

    /// Забрать код (и забыть). Старше недели — nil.
    static func take() -> String? {
        let d = UserDefaults.standard
        guard let c = d.string(forKey: codeKey), !c.isEmpty else { return nil }
        let at = d.double(forKey: atKey)
        d.removeObject(forKey: codeKey)
        d.removeObject(forKey: atKey)
        if at > 0, Date().timeIntervalSince1970 - at > ttl { return nil }
        return c
    }
}

/// Ряд чипов личных кодов под полем промокода. Пусто / гость — ничего не рисуем и места не занимаем.
struct PersonalPromoChips: View {
    /// Уже применённый код (его чип прячем).
    let applied: String?
    let busy: Bool
    let onPick: (String) -> Void

    @State private var codes: [PersonalPromoCode] = []

    /// Код уже применён — поле заблокировано до «Убрать», чипы не нужны.
    private var shown: [PersonalPromoCode] {
        if !(applied ?? "").isEmpty { return [] }
        return codes
    }

    var body: some View {
        VStack(spacing: 0) {
            if shown.isEmpty {
                Color.clear.frame(height: 0)
            } else {
                chips
            }
        }
        .task { await load() }
    }

    private func load() async {
        let list = await PersonalPromoAPI.fetch()
        if Task.isCancelled { return }
        codes = list
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(shown) { c in
                    chip(c)
                }
            }
        }
    }

    private func chip(_ c: PersonalPromoCode) -> some View {
        Button {
            if let code = PersonalPromoLogic.clean(c.code) { Haptics.light(); onPick(code) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "ticket.fill").font(.system(size: 12))
                Text(PersonalPromoLogic.chipText(c)).font(YMFont.caption)
            }
            .foregroundStyle(YMColor.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(YMColor.accent.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel("Промокод \(PersonalPromoLogic.chipText(c))")
        .accessibilityHint("Применить")
    }
}
