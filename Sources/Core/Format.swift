import Foundation

// ВАЖНО: канон денег в новом клиенте — `Money` из DesignSystem.swift (Decimal).
// Старый Double-форматтер сохранён как `MoneyLegacy`, чтобы не было redeclaration
// с DesignSystem.Money. Новый UI использует Money.parse/Money.format (Decimal).
enum MoneyLegacy {
    static func rub(_ v: Double?) -> String {
        let d = v ?? 0
        let s = d.truncatingRemainder(dividingBy: 1) == 0 && abs(d) < 1e15 ? String(Int(d)) : String(format: "%.0f", d)
        return s + " ₽"
    }
}

enum DateFmt {
    /// Сервер отдаёт «2026-09-10 14:03:00» БЕЗ смещения, своим временем
    /// (Europe/Moscow). Без явного пояса строка разбиралась в поясе телефона, и
    /// одно и то же время в карточке заказа и в чате по этому же заказу
    /// показывалось по-разному: чат пояс задаёт, а этот форматтер — нет.
    private static let iso: DateFormatter = {
        // en_US_POSIX: разбор фиксированного формата не зависит от настройки
        // «24-часовой формат» на телефоне (Apple QA1480).
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Moscow") ?? .current
        return f
    }()
    /// Серверная дата → Date. Пусто / «0000-00-00…» → nil; «T» вместо пробела допустим;
    /// ISO с поясом («…Z», «+03:00») разбирается по своему поясу, а не как МСК.
    private static func parse(_ raw: String?) -> Date? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 10,
              !t.hasPrefix("0000") else { return nil }
        if t.count > 19, t.contains("T"), t.hasSuffix("Z") || t.dropFirst(19).contains("+") || t.dropFirst(19).contains("-") {
            if let d = isoZoned.date(from: t) { return d }
            if let d = isoZonedFrac.date(from: t) { return d }
        }
        return iso.date(from: t.replacingOccurrences(of: "T", with: " "))
            ?? iso.date(from: String(t.replacingOccurrences(of: "T", with: " ").prefix(19)))
    }
    private static let isoZoned = ISO8601DateFormatter()
    private static let isoZonedFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    static func short(_ s: String?) -> String {
        // Дата без времени («2026-11-09») раньше показывалась как есть, латиницей
        // ISO; теперь — «09.11.2026».
        guard let s = s, let date = parse(s) else { return (s?.hasPrefix("0000") ?? false) ? "" : (day(s) ?? s ?? "") }
        // Дата другого года — с годом: «Действует до 14 окт., 00:00» у подарочной
        // карты на следующий год и старые операции читались как этогодние.
        if !isThisYear(date) { return shortYearOut.string(from: date) }
        return shortOut.string(from: date)
    }
    private static func isThisYear(_ date: Date) -> Bool {
        let cal = Calendar.current
        return cal.component(.year, from: date) == cal.component(.year, from: Date())
    }
    /// «2026-11-09» (или начало «2026-11-09 14:03:00») → «09.11.2026».
    /// Только дата, без пересчёта поясов. Пустое и неожиданное → nil.
    static func day(_ s: String?) -> String? {
        guard let s, s.count >= 10, !s.hasPrefix("0000") else { return nil }
        let p = s.prefix(10).split(separator: "-")
        guard p.count == 3, p[0].count == 4, p[1].count == 2, p[2].count == 2,
              p.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
        return "\(p[2]).\(p[1]).\(p[0])"
    }
    /// Для списков (последнее сообщение): сегодня — «14:05», вчера — «вчера»,
    /// раньше — «9 окт.». Одно время «14:05» у переписки месячной давности
    /// читалось как сегодняшнее.
    static func listTime(_ s: String?) -> String {
        guard let s = s, let date = parse(s) else { return "" }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return timeOut.string(from: date) }
        if cal.isDateInYesterday(date) { return "вчера" }
        // Переписка прошлого года — с годом («9 окт. 2025»), иначе как свежая.
        if !isThisYear(date) { return dayYearOut.string(from: date) }
        return dayOut.string(from: date)
    }
    private static let dayOut: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "ru_RU"); f.dateFormat = "d MMM"
        f.timeZone = .autoupdatingCurrent; return f
    }()
    private static let dayYearOut: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "ru_RU"); f.dateFormat = "d MMM yyyy"
        f.timeZone = .autoupdatingCurrent; return f
    }()
    static func time(_ s: String?) -> String {
        guard let s = s, let date = parse(s) else { return "" }
        return timeOut.string(from: date)
    }
    // Один раз на приложение (вызываются из строк списков при каждой перерисовке).
    // Пояс — текущий телефона, как и раньше у форматтера по умолчанию.
    private static let shortOut: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "ru_RU"); f.dateFormat = "d MMM, HH:mm"
        f.timeZone = .autoupdatingCurrent; return f
    }()
    private static let shortYearOut: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "ru_RU"); f.dateFormat = "d MMM yyyy, HH:mm"
        f.timeZone = .autoupdatingCurrent; return f
    }()
    private static let timeOut: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm"
        f.timeZone = .autoupdatingCurrent; return f
    }()
    private static let orderWhenOut: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "dd.MM, HH:mm"
        f.timeZone = .autoupdatingCurrent; return f
    }()
    private static let orderWhenYearOut: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "dd.MM.yyyy, HH:mm"
        f.timeZone = .autoupdatingCurrent; return f
    }()

    /// Дата заказа в списке: строка сервера (МСК) → пояс телефона, «03.07, 16:00»; другой год —
    /// «03.07.2025, 16:00». Не разобралось — nil (вызывающий покажет как раньше).
    static func orderWhen(_ s: String?) -> String? {
        guard let raw = s?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
              let date = iso.date(from: raw.replacingOccurrences(of: "T", with: " ")) else { return nil }
        return isThisYear(date) ? orderWhenOut.string(from: date) : orderWhenYearOut.string(from: date)
    }

    /// Предзаказ: «2026-10-15 19:30:00» (время Москвы) → «15 окт, 19:30».
    /// Время заведения, без пересчёта в пояс телефона — как его выбирали при
    /// оформлении. Пусто/null/нулевая дата — nil (заказ не ко времени).
    static func preorder(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespaces), t.count >= 16 else { return nil }
        if t.hasPrefix("0000") { return nil }
        let s = t.replacingOccurrences(of: "T", with: " ")
        let p = s.prefix(10).split(separator: "-")
        guard p.count == 3, let m = Int(p[1]), let d = Int(p[2]), m >= 1, m <= 12 else { return t }
        let hm = String(s.dropFirst(11).prefix(5))
        guard hm.count == 5 else { return t }
        return "\(d) \(preorderMonths[m - 1]), \(hm)"
    }
    private static let preorderMonths: [String] = ["янв", "фев", "мар", "апр", "мая", "июн",
                                                   "июл", "авг", "сен", "окт", "ноя", "дек"]
}

enum OrderStatus {
    /// Подпись состояния. `shopType` — shop | cafe | service: коды состояний
    /// одинаковые у всех, а слова разные. Кафе готовит, магазин собирает,
    /// салон работает; «Готовится» для записи в барбершоп читается как ошибка.
    /// Параметр со значением по умолчанию — старые вызовы продолжают работать.
    /// `title` — подпись сервера (status_title): нужна для кодов, которых нет в
    /// словаре ниже — раньше человек видел их латиницей.
    /// `deliveryType` — delivery | pickup | dine_in (А107): у самовывоза и «в зале»
    /// «Выдаётся» / «Выдан», как у сервера. Не передан — прежние слова.
    static func label(_ s: String?, shopType: String? = nil, title: String? = nil,
                      deliveryType: String? = nil) -> String {
        // А64: бронь жилья — свои слова (как status_title сервера); «Доставлен»
        // у завершённого проживания читался как ошибка.
        if shopType == "lodging", let l = lodgingLabel(s) { return l }
        if isHandover(shopType: shopType, deliveryType: deliveryType), let h = handoverLabel(s) { return h }
        switch s {
        case "new", "pending": return "Новый"
        // А109: запись на услугу «подтверждена», а не «принят» (как status_title сервера).
        case "accepted": return shopType == "service" ? "Подтверждена" : "Принят"
        case "preparing", "cooking":
            switch shopType {
            case "cafe":    return "Готовится"
            case "service": return "В работе"
            case "shop":    return "Собирается"
            default:        return "Готовится"
            }
        case "ready", "cooked":
            switch shopType {
            case "service": return "Выполнена"
            case "shop":    return "Собран"
            default:        return "Готов"
            }
        // Канон сервера — in_delivery (routes/api_v1.php, orderStatusTitles).
        // "delivering" оставляем для совместимости со старыми ответами; без
        // in_delivery экран показывал человеку сырой код статуса.
        case "in_delivery", "delivering": return "В пути"
        case "done", "delivered", "completed":
            return shopType == "service" ? "Завершена" : "Выполнен"
        case "cancelled", "canceled", "rejected": return shopType == "service" ? "Отменена" : "Отменён"
        default:
            if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
            return s ?? "—"
        }
    }

    /// А107: самовывоз и заказ «в зале» не везут — сервер подписывает их
    /// «Выдаётся» / «Выдан» вместо «В пути» / «Доставлен» (orderStatusTitles в
    /// routes/api_v1.php). Бронь жилья и запись на услугу — со своими словами.
    /// Нет типа организации (старый сервер) — как у сервера: правило действует.
    static func isHandover(shopType: String?, deliveryType: String?) -> Bool {
        let sh = (shopType ?? "").lowercased()
        let dt = (deliveryType ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return sh != "lodging" && sh != "service" && (dt == "pickup" || dt == "dine_in")
    }

    /// А107: подписи самовывоза / «в зале» для кодов доставки; прочие — nil.
    static func handoverLabel(_ s: String?) -> String? {
        switch s {
        case "in_delivery", "delivering": return "Выдаётся"
        case "done", "delivered", "completed": return "Выдан"
        default: return nil
        }
    }

    /// А64: подписи брони жилья (new → accepted → done; cancelled), как на сервере.
    /// Прочие коды — nil: дальше общий словарь.
    static func lodgingLabel(_ s: String?) -> String? {
        switch s {
        case "new":       return "Бронь создана"
        case "accepted":  return "Подтверждена"
        case "done":      return "Завершена"
        case "cancelled": return "Отменена"
        default:          return nil
        }
    }

    /// А115 (П-60 №8): подпись по статусу самой брони (`stay.status` карточки
    /// заказа). Мгновенная бронь уже confirmed, хотя заказ ещё new. pending и
    /// незнакомые коды — nil: тогда подпись по статусу заказа, как раньше.
    static func stayLabel(_ s: String?) -> String? {
        switch (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "confirmed":            return "Подтверждена"
        case "checked_in":           return "Заселены"
        case "checked_out":          return "Выехали"
        case "cancelled", "canceled": return "Отменена"
        case "no_show":              return "Незаезд"
        default:                     return nil
        }
    }
}

/// Непустые строки через разделитель: `joinedNonEmpty([a, b], separator: " · ")`.
/// Отдельная функция вместо цепочки `[a, b].compactMap { $0 }.filter { … }`:
/// на Xcode 26 такие цепочки упирались в лимит проверки типов и роняли сборку
/// («unable to type-check this expression in reasonable time», сборка 74).
func joinedNonEmpty(_ parts: [String?], separator: String) -> String {
    var out: [String] = []
    for p in parts {
        guard let s = p, !s.isEmpty else { continue }
        out.append(s)
    }
    return out.joined(separator: separator)
}

/// «товар / товара / товаров» для счётчиков корзины (как на плашке StickyCartBar):
/// одна корзина на все заведения, и «блюда» у магазина или аптеки — неверно.
func ruItemsWord(_ count: Int) -> String {
    let n = abs(count) % 100, n1 = n % 10
    if n > 10 && n < 20 { return "товаров" }
    if n1 > 1 && n1 < 5 { return "товара" }
    if n1 == 1 { return "товар" }
    return "товаров"
}

/// Рейтинг для показа: одна цифра после запятой («4,8»), как принято в русской раскладке.
enum RatingFmt {
    static func one(_ v: Double) -> String {
        String(format: "%.1f", v).replacingOccurrences(of: ".", with: ",")
    }
    /// Рейтинг в моделях с @LenientDecimal (OrderedAgainShop.rating) — Codemagic №10: Decimal в one(Double).
    static func one(_ v: Decimal) -> String {
        one(NSDecimalNumber(decimal: v).doubleValue)
    }
}

/// Расстояние: «350 м», «1,2 км», «15 км». Нет значения, ноль, минус, NaN — nil (строку не рисуем:
/// раньше `Int(0.4.rounded())` давал «≈ 0 км»).
enum DistanceFmt {
    static func km(_ v: Double?) -> String? {
        guard let v, v.isFinite, v > 0 else { return nil }
        let k = min(v, 1_000_000)
        if k < 1 {
            let m = Int((k * 1000 / 10).rounded()) * 10
            return m <= 0 ? "10 м" : (m >= 1000 ? "1 км" : "\(m) м")
        }
        if k < 10 {
            let t = (k * 10).rounded() / 10
            if t == t.rounded() { return "\(Int(t)) км" }
            return String(format: "%.1f", t).replacingOccurrences(of: ".", with: ",") + " км"
        }
        return "\(Int(k.rounded())) км"
    }
}
