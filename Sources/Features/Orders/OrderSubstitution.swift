import SwiftUI

//
//  OrderSubstitution.swift — замены товаров при сборке (П-72 п.4).
//
//  Контракт (ОТВЕТЫ-САЙТА «ответ на П-72 п.4»), декодер клиента — convertFromSnakeCase:
//   • GET api/v1/orders/{id}: substitution_default, substitution_deadline_at,
//     substitution_timeout_min, items[].substitution, items[].comment,
//     items[].substitute {product_id, name, photo, qty:"2.000", price:"60.00", sum:"120.00",
//     status: pending|accepted|declined|auto, outcome: replaced|removed|null, deadline_at,
//     needs_call, original:{name, qty, price}}, substitutions[] (+ item_id);
//   • POST api/v1/orders/{id}/items/{item_id}/substitute {accept: bool} →
//     {item_id, substitute, total, refund_due, items, substitution_deadline_at};
//     404, 409 already_decided, 422 (would_empty).
//  Все поля необязательные: старый сервер их не знает, число-строка и число читаются одинаково.
//

/// Строка, которую сервер иногда шлёт числом (substitution_default на сайте — целое).
/// Число/булево превращаем в текст, чтобы поле не роняло разбор всего заказа.
@propertyWrapper
struct LenientText: Codable, Hashable {
    var wrappedValue: String?
    init(wrappedValue: String?) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { wrappedValue = nil }
        else if let s = try? c.decode(String.self) { wrappedValue = s }
        else if let i = try? c.decode(Int.self) { wrappedValue = String(i) }
        else if let d = try? c.decode(Double.self) { wrappedValue = String(d) }
        else if let b = try? c.decode(Bool.self) { wrappedValue = b ? "1" : "0" }
        else { wrappedValue = nil }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode(_ type: LenientText.Type, forKey key: Key) throws -> LenientText {
        (try? decodeIfPresent(type, forKey: key)) ?? LenientText(wrappedValue: nil)
    }
}

/// Вложенный объект, который не должен ронять весь заказ: не тот тип (PHP `[]` вместо
/// null) или битое содержимое дают nil.
@propertyWrapper
struct LenientObject<T: Codable>: Codable {
    var wrappedValue: T?
    init(wrappedValue: T?) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        wrappedValue = try? T(from: decoder)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}

/// Список вложенных объектов: битый элемент пропускается, не-массив даёт nil.
@propertyWrapper
struct LenientList<T: Codable>: Codable {
    var wrappedValue: [T]?
    init(wrappedValue: [T]?) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        if let arr = try? [LossyElement<T>](from: decoder) { wrappedValue = arr.compactMap { $0.value } }
        else { wrappedValue = nil }
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode<T>(_ type: LenientObject<T>.Type, forKey key: Key) throws -> LenientObject<T> {
        (try? decodeIfPresent(type, forKey: key)) ?? LenientObject(wrappedValue: nil)
    }
    func decode<T>(_ type: LenientList<T>.Type, forKey key: Key) throws -> LenientList<T> {
        (try? decodeIfPresent(type, forKey: key)) ?? LenientList(wrappedValue: nil)
    }
}

/// Исходная строка, которую заменяют.
struct OrderSubstituteOriginal: Codable, Hashable {
    @LenientText var name: String?
    @LenientDecimal var qty: Decimal?
    @LenientDecimal var price: Decimal?
}

/// Замена, предложенная магазином (или принятая / автозамена).
struct OrderSubstitute: Codable, Identifiable {
    @LenientInt var itemId: Int?
    @LenientInt var productId: Int?
    @LenientText var name: String?
    @LenientText var photo: String?
    @LenientDecimal var qty: Decimal?
    @LenientDecimal var price: Decimal?
    @LenientDecimal var sum: Decimal?
    /// pending | accepted | declined | auto
    @LenientText var status: String?
    /// replaced | removed | nil
    @LenientText var outcome: String?
    @LenientText var deadlineAt: String?
    @LenientBool var needsCall: Bool?
    @LenientObject var original: OrderSubstituteOriginal?
    /// П-77 п.4: сколько вернёт продавец по этой замене (null - ещё не решено / замена старого образца).
    @LenientDecimal var refundDue: Decimal?

    var id: Int { itemId ?? ((productId ?? 0) &* 31) }
    var isPending: Bool { status == "pending" }
    var isRemoved: Bool { outcome == "removed" }
    var isReplaced: Bool { outcome == "replaced" || status == "accepted" || status == "auto" }

    /// Дедлайн ответа: "YYYY-MM-DD HH:MM:SS" по Москве или ISO-8601 со смещением.
    var deadline: Date? { OrderSubstitute.parseDate(deadlineAt) }

    static func parseDate(_ s: String?) -> Date? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if let d = isoPlain.date(from: s) { return d }
        if let d = isoFrac.date(from: s) { return d }
        if let d = moscowSec.date(from: s) { return d }
        return moscowMin.date(from: s)
    }

    // Дедлайн читается каждую секунду таймера у каждой карточки замены:
    // форматтеры создаём один раз, а не на каждый вызов.
    private static let isoPlain = ISO8601DateFormatter()
    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static func moscow(_ fmt: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Europe/Moscow") ?? .current
        f.dateFormat = fmt
        return f
    }
    private static let moscowSec = moscow("yyyy-MM-dd HH:mm:ss")
    private static let moscowMin = moscow("yyyy-MM-dd HH:mm")
}

/// Ответ POST …/items/{item_id}/substitute.
struct SubstituteReply: Decodable {
    @LenientInt var itemId: Int?
    @LenientDecimal var total: Decimal?
    @LenientDecimal var refundDue: Decimal?
    @LenientText var substitutionDeadlineAt: String?
}

enum OrderSubstitutionAPI {
    /// Ответ клиента. Bool уходит настоящим JSON-true/false (postJSON), а не строкой.
    static func answer(orderId: Int, itemId: Int, accept: Bool) async throws -> SubstituteReply {
        try await API.shared.postJSON("api/v1/orders/\(orderId)/items/\(itemId)/substitute", json: ["accept": accept])
    }
}

/// Сдвиг часов телефона относительно сервера по заголовку HTTP `Date`: дедлайн замены —
/// время сервера, и спешащие на минуту часы гасили «Принять / Отказаться» раньше срока,
/// а отстающие давали 409 после него. Меряем лёгким HEAD-запросом, раз в 10 минут,
/// только пока на экране есть замена с таймером. Не получилось — сдвиг 0, как раньше.
enum OrderSubClock {
    /// serverNow − deviceNow, секунды.
    private(set) static var offset: TimeInterval = 0
    private static var syncedAt: Date?
    private static var inFlight = false

    /// Время сервера для момента `deviceDate` телефона.
    static func serverDate(_ deviceDate: Date) -> Date { deviceDate.addingTimeInterval(offset) }

    @MainActor
    static func syncIfNeeded() async {
        if inFlight { return }
        if let t = syncedAt, abs(Date().timeIntervalSince(t)) < 600 { return }
        guard let url = URL(string: API.base + "/robots.txt") else { return }
        inFlight = true
        defer { inFlight = false }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.httpMethod = "HEAD"
        let t0 = Date()
        guard let r = try? await URLSession.shared.data(for: req),
              let h = r.1 as? HTTPURLResponse,
              let raw = h.value(forHTTPHeaderField: "Date"),
              let server = httpDate.date(from: raw) else { return }
        let t1 = Date()
        let rtt = t1.timeIntervalSince(t0)
        // Медленный ответ (> 5 с) — точность хуже самой поправки, не берём.
        guard rtt >= 0, rtt < 5 else { return }
        // Date — с точностью до секунды (доли отброшены): +0,5 с; момент ответа — середина запроса.
        let off = server.addingTimeInterval(0.5).timeIntervalSince(t0.addingTimeInterval(rtt / 2))
        // До 2 с — шум сети и округления, часы считаем верными.
        offset = abs(off) < 2 ? 0 : off
        syncedAt = t1
    }

    /// RFC 7231: «Tue, 01 Dec 2026 10:15:30 GMT».
    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()
}

/// Оставшееся время до дедлайна: «4 мин 12 с».
enum SubstituteTimer {
    static func text(until deadline: Date, now: Date) -> String? {
        let left = Int(deadline.timeIntervalSince(now).rounded(.up))
        guard left > 0 else { return nil }
        return left >= 60 ? "\(left / 60) мин \(left % 60) с" : "\(left) с"
    }
}

/// Карточки замен в заказе: «Нет в наличии: …», таймер, «Принять» / «Отказаться»;
/// принятые и автозамены — строкой «Замена: было …». onChanged — перечитать заказ.
struct OrderSubstitutionsSection: View {
    let order: OrderDetail
    let orderId: Int
    var onChanged: () async -> Void

    @State private var busyItem: Int?
    @State private var errorText: String?
    @State private var refundNote: [Int: Decimal] = [:]
    /// Замены, по которым уже перечитали заказ при истечении срока (id|дедлайн) — один раз на замену.
    @State private var expiredAsked: Set<String> = []

    /// Все замены заказа: общий список или из строк (что есть, то и берём).
    private var all: [OrderSubstitute] {
        var out: [OrderSubstitute] = order.substitutions ?? []
        for it in order.items ?? [] {
            guard var s = it.substitute else { continue }
            if s.itemId == nil { s.itemId = it.lineId }
            if !out.contains(where: { $0.itemId == s.itemId && $0.productId == s.productId }) { out.append(s) }
        }
        return out
    }

    /// Возвраты по заменам: из данных заказа (переживают перезаход) + локальные из ответа POST
    /// (локальные важнее по тому же item_id) - без дублей.
    private var refunds: [Int: Decimal] {
        var out: [Int: Decimal] = [:]
        // Ключ - id позиции заказа; запись без itemId не берём (иначе дубль с локальной).
        for s in all { if let k = s.itemId, let d = s.refundDue, d > 0 { out[k] = d } }
        for (k, v) in refundNote { out[k] = v }
        return out
    }

    var body: some View {
        let list = all.filter { $0.isPending || ($0.needsCall == true && !$0.isReplaced && !$0.isRemoved) }
        let refunds = self.refunds
        if !list.isEmpty || errorText != nil || !refunds.isEmpty {
            // Таймер тикает раз в секунду только пока есть что подтверждать.
            // Остался только «Разницу вернёт продавец» - ежесекундный тик не нужен.
            TimelineView(.periodic(from: .now, by: list.isEmpty ? 3600 : 1)) { ctx in
                // Время сервера (поправка по заголовку Date), а не часов телефона.
                let now = OrderSubClock.serverDate(ctx.date)
                let expiredKey = expiredKeys(list, now: now)
                VStack(spacing: YMSpace.md) {
                    ForEach(list) { s in card(s, now: now) }
                    // «Разницу вернёт продавец» живёт в общем блоке: после ответа заказ
                    // перечитывается, карточка замены пропадает, а надпись остаётся.
                    // Одна надпись с суммой по всем заменам (как на Android).
                    let refundTotal = refunds.values.reduce(Decimal(0), +)
                    if refundTotal > 0 {
                        Text("Разницу \(Money.format(refundTotal)) вернёт продавец")
                            .font(YMFont.callout).foregroundStyle(YMColor.statusDone)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let e = errorText {
                        Text(e).font(YMFont.callout).foregroundStyle(YMColor.statusCancel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                // Срок ответа вышел — сразу перечитываем заказ (как Android onExpired), а не
                // ждём опроса раз в 24 с с серыми кнопками и «Время вышло».
                .onAppear { expiredNow(expiredKey) }
                .onChange(of: expiredKey) { k in expiredNow(k) }
            }
            // Сверка часов — только когда есть замена с таймером.
            .task(id: list.isEmpty) { if !list.isEmpty { await OrderSubClock.syncIfNeeded() } }
        }
    }

    /// Ключ истёкших замен: «id|дедлайн» через «;». Пусто — истёкших нет.
    private func expiredKeys(_ list: [OrderSubstitute], now: Date) -> String {
        list.filter { $0.isPending && expired($0, now: now) }
            .map { "\($0.id)|\($0.deadlineAt ?? order.substitutionDeadlineAt ?? "")" }
            .joined(separator: ";")
    }

    /// Новая истёкшая замена — один раз перечитать заказ.
    private func expiredNow(_ key: String) {
        guard !key.isEmpty, !expiredAsked.contains(key) else { return }
        expiredAsked.insert(key)
        Task { await onChanged() }
    }

    /// Дедлайн замены; нет своего — общий срок заказа (substitution_deadline_at), как Android.
    private func deadline(_ s: OrderSubstitute) -> Date? {
        s.deadline ?? OrderSubstitute.parseDate(order.substitutionDeadlineAt)
    }

    private func card(_ s: OrderSubstitute, now: Date) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Нет в наличии: \(s.original?.name ?? "товар")")
                .font(YMFont.headline).foregroundStyle(YMColor.text)
            if s.needsCall == true {
                Text("Продавец позвонит вам").font(YMFont.callout).foregroundStyle(YMColor.accent)
            }
            if s.isPending, !s.isRemoved, let name = s.name, !name.isEmpty {
                Text("Замена: \(name)\(qtyText(s.qty)) — \(Money.format(s.sum ?? ((s.price ?? 0) * (s.qty ?? 1))))")
                    .font(YMFont.body).foregroundStyle(YMColor.text)
                if let d = deadline(s) {
                    if let left = SubstituteTimer.text(until: d, now: now) {
                        Text("Ответьте за \(left)").font(YMFont.caption).foregroundStyle(YMColor.muted)
                    } else {
                        Text("Время на ответ вышло — применим ваш выбор «Если товара нет»")
                            .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    }
                }
                HStack(spacing: YMSpace.md) {
                    Button("Принять") { answer(s, accept: true) }
                        .buttonStyle(YMPrimaryButtonStyle())
                    Button("Отказаться") { answer(s, accept: false) }
                        .buttonStyle(YMSecondaryButtonStyle())
                }
                .disabled(busyItem != nil || expired(s, now: now))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.lg)
        .ymCard(radius: YMRadius.card)
    }

    /// Дедлайн ответа прошёл: решение применит сервер («Если товара нет»), кнопки гасим.
    private func expired(_ s: OrderSubstitute, now: Date) -> Bool {
        guard let d = deadline(s) else { return false }
        return SubstituteTimer.text(until: d, now: now) == nil
    }

    /// Круг Ч: пустое количество — без « × 1» (раньше подставлялась единица).
    private func qtyText(_ q: Decimal?) -> String {
        guard let q else { return "" }
        return " × " + "\(q)".replacingOccurrences(of: ".", with: ",")
    }

    private func answer(_ s: OrderSubstitute, accept: Bool) {
        guard let item = s.itemId, busyItem == nil else { return }
        busyItem = item; errorText = nil
        Task {
            do {
                let r = try await OrderSubstitutionAPI.answer(orderId: orderId, itemId: item, accept: accept)
                await MainActor.run {
                    if let due = r.refundDue, due > 0 { refundNote[item] = due }
                    busyItem = nil
                }
                await onChanged()
            } catch {
                let already = (error as? APIError)?.errorCode == "already_decided"
                await MainActor.run {
                    busyItem = nil
                    // 409: ответ уже есть (например, сработал таймер) — просто перечитываем заказ.
                    errorText = already ? "Выбор уже принят — обновляем заказ"
                        : ((error as? LocalizedError)?.errorDescription ?? "Не удалось отправить ответ")
                }
                await onChanged()
            }
        }
    }
}

/// Строки под позицией состава: комментарий к блюду и «Замена: было …» (принятая / автозамена).
struct OrderItemExtras: View {
    let item: OrderItem

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let c = item.comment, !c.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("Комментарий: \(c)").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            if let s = item.substitute {
                if s.isRemoved {
                    Text("Убрано из заказа: \(s.original?.name ?? "товар") — нет в наличии")
                        .font(YMFont.caption).foregroundStyle(YMColor.accent)
                } else if !s.isPending, s.isReplaced {
                    Text("Замена: было \(s.original?.name ?? "товар")")
                        .font(YMFont.caption).foregroundStyle(YMColor.accent)
                }
            }
        }
    }
}
