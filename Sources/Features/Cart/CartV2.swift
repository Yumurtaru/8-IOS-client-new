import SwiftUI

//
//  CartV2.swift — новый вид корзины (редизайн, этап 9, ТЗ 5.8).
//  Только разметка: данные и действия приходят снаружи (CartView владеет логикой —
//  общий заказ, проверки, комментарий, итог). Включается флагом YMFlags.newOrderLookKey.
//

/// Лист поверх корзины: один `.sheet(item:)` (два `.sheet` на одной вью не работают).
enum CartV2Sheet: Identifiable {
    case product(Int)
    var id: String {
        switch self { case .product(let i): return "product-\(i)" }
    }
}

/// Меню заведения, уже загруженное экраном заведения (запоминается в памяти, новых запросов нет).
@MainActor
enum CartV2Menu {
    private static var bySlug: [String: [Product]] = [:]
    /// Круг Ц: порядок обращения к заведениям (последнее — в конце), чтобы держать не больше 3.
    private static var order: [String] = []
    private static var memoryObserver: NSObjectProtocol?

    /// Круг Ц: очистка при нехватке памяти и при выходе из аккаунта; заведение из корзины остаётся (кроме выхода).
    static func clear(keepCartShop: Bool = false) {
        let keep = keepCartShop ? Cart.shared.shopSlug : nil
        bySlug = bySlug.filter { $0.key == keep }
        order = order.filter { $0 == keep }
    }

    private static func installObserverIfNeeded() {
        guard memoryObserver == nil else { return }
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in CartV2Menu.clear(keepCartShop: true) }
        }
    }

    /// restart — загрузка меню с первой страницы: прежний список заменяется целиком (товары
    /// выключенного раздела сервер в меню не отдаёт — так они уходят и из подсказок).
    static func remember(slug: String, items: [Product], restart: Bool = false) {
        guard !slug.isEmpty, !items.isEmpty else { return }
        var cur = restart ? [] : (bySlug[slug] ?? [])
        // Свежая загрузка меню ЗАМЕНЯЕТ запомненные позиции: раньше оставалась первая версия,
        // и товар, который с тех пор закончился, всё ещё предлагался в «Добавьте к заказу».
        var pos: [Int: Int] = [:]
        for (i, p) in cur.enumerated() { pos[p.id] = i }
        for p in items {
            if let i = pos[p.id] { cur[i] = p } else { pos[p.id] = cur.count; cur.append(p) }
        }
        bySlug[slug] = cur
        installObserverIfNeeded()
        order.removeAll { $0 == slug }
        order.append(slug)
        // Круг Ц: не больше 3 последних заведений + заведение из корзины (его не вытесняем).
        let cartSlug = Cart.shared.shopSlug
        while order.count > 3, let victim = order.first(where: { $0 != cartSlug }) {
            order.removeAll { $0 == victim }
            bySlug[victim] = nil
        }
    }

    /// Недорогие товары заведения, которых нет в корзине (до 10 штук). Остановленные
    /// не предлагаем; выключенный раздел отсеивает remember(restart:) (паритет с Android).
    static func suggestions(slug: String?, excluding inCart: Set<Int>) -> [Product] {
        guard let slug, let all = bySlug[slug] else { return [] }
        let ok = all.filter { !inCart.contains($0.id) && $0.stopped != true && Money.dec($0.price) > 0 }
        let sorted = ok.sorted { Money.dec($0.price) < Money.dec($1.price) }
        return Array(sorted.prefix(10))
    }
}

// MARK: - Шапка

struct CartV2Header: View {
    var showGroup: Bool
    var groupBusy: Bool
    var onBack: () -> Void
    var onGroup: () -> Void

    var body: some View {
        ZStack {
            Text("Корзина")
                .ymText(YMText.sectionTitle)
                .foregroundStyle(YMUi.text)
            HStack {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .accessibilityLabel("Назад")
                        .ymIcon(16, weight: .semibold)
                        .foregroundStyle(YMUi.text)
                        .frame(width: YMForm.closeButton, height: YMForm.closeButton)
                        .background(YMUi.card, in: Circle())
                        .contentShape(Circle().inset(by: -4))   // зона нажатия 44 pt
                }
                .buttonStyle(.plain)
                Spacer()
                if showGroup {
                    Button(action: onGroup) {
                        Text(groupBusy ? "…" : "Общий заказ")
                            .ymText(YMText.cardTitle)
                            .foregroundStyle(YMColor.accent)
                            .padding(.horizontal, 12).frame(height: YMForm.closeButton)
                            .background(YMUi.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(groupBusy)
                }
            }
        }
        .padding(.horizontal, YMForm.screenPadding)
        .padding(.top, 4)
        .padding(.bottom, YMForm.cardGap)
    }
}

// MARK: - Карточка заведения

struct CartV2Shop: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let name: String
    let count: Int
    var onMenu: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(YMUi.photoBg)
                Text(String(name.prefix(1)).uppercased())
                    .ymText(YMText.sectionTitle)
                    .foregroundStyle(YMColor.accent)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).ymText(YMText.cardTitle).foregroundStyle(YMUi.text).lineLimit(dynamicTypeSize >= .xxLarge ? 3 : 1)
                Text("В корзине \(count) \(ruItemsWord(count))")
                    .ymText(YMText.caption).foregroundStyle(YMUi.textSecondary)
            }
            Spacer()
            Button(action: onMenu) {
                Text("Меню").ymText(YMText.cardTitle).foregroundStyle(YMColor.accent)
            }
            .buttonStyle(.plain)
        }
        .padding(YMForm.cardPadding)
        .background(YMUi.card, in: RoundedRectangle(cornerRadius: YMForm.cardRadius, style: .continuous))
    }
}

// MARK: - Строка товара

struct CartV2Line: View {
    @Environment(\.colorScheme) private var scheme
    let line: CartLine
    let lineTotal: Decimal
    let lines: [CartLine]
    let locked: Bool
    var onDec: () -> Void
    var onInc: () -> Void
    /// Сверка с магазином (cart/validate): nil — всё в порядке или ещё не сверяли.
    var note: CartV2StockNote? = nil
    /// false — «+» погашен: больше, чем есть у магазина, не набрать.
    var plusEnabled: Bool = true
    var onRemove: () -> Void = {}
    var onKeep: (Double) -> Void = { _ in }
    /// Круг Д: «Убрать добавку» (продавец убрал добавку строки).
    var onDropMods: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            mainRow
            if let n = note {
                CartV2StockNoteRow(note: n, line: line, locked: locked, onRemove: onRemove, onKeep: onKeep, onDropMods: onDropMods)
            }
        }
        .padding(YMForm.cardPadding)
    }

    private var mainRow: some View {
        HStack(spacing: 12) {
            Color.clear
                .frame(width: 60, height: 60)
                .background(YMUi.photoBg)
                .overlay {
                    PhotoPlaceholder(url: API.thumbURL(line.photoThumb, line.photo), label: "ФОТО", radius: 0, tone: line.productId, fit: true, emptyNote: PhotoPlaceholder.noProductPhoto)
                        .padding(4)
                        .blendMode(scheme == .dark ? .normal : .multiply)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(line.name).ymText(YMText.cardTitle).foregroundStyle(YMUi.text).lineLimit(2)
                if !line.modsLabel.isEmpty {
                    Text(line.modsLabel).ymText(YMText.caption).foregroundStyle(YMUi.textSecondary).lineLimit(2)
                } else if let u = line.unit, !u.isEmpty {
                    Text(fmtQty(line.qty, u)).ymText(YMText.caption).foregroundStyle(YMUi.textSecondary)
                }
                WholesaleBadge(line: line, lines: lines)
                Text(Money.format(lineTotal))
                    .ymText(YMText.cardPrice)
                    .foregroundStyle(YMUi.text)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .accessibilityLabel("Сумма \(Money.format(lineTotal))")
            }
            Spacer(minLength: 6)
            QtyStepper(qtyText: line.isFractional ? fmtQty(line.qty) : "\(Int(line.qty.rounded()))",
                       plusEnabled: plusEnabled,
                       itemName: line.name, isLast: line.qty - line.step <= 0,
                       onMinus: onDec, onPlus: onInc)
                .fixedSize()
                .disabled(locked)
                .opacity(locked ? 0.45 : 1)
        }
    }
}

// MARK: - Сверка корзины с магазином (cart №3)

/// Что показать под строкой после POST api/cart/validate.
enum CartV2StockNote: Equatable {
    /// Позиции нет совсем (стоп-лист, снята, остаток 0) — «Нет в наличии» и «Убрать».
    case gone
    /// Есть меньше, чем в строке: остаток `left`, по шагу строки можно оставить `keep`.
    case short(left: Double, keep: Double)
    /// Круг Д: товар удалён продавцом (сервер не вернул строку) — «Товар больше не продаётся» и «Убрать».
    case removed
    /// Круг Д: продавец убрал добавку (message — «Добавка «Сыр» больше недоступна»). «Убрать добавку»
    /// пересобирает строку с keepIds / keepLabel и ценой сервера.
    case modsGone(message: String, keepIds: [Int], keepLabel: String, price: ServerLinePrice?)
}

/// Круг Д (catalog №1-2): что сервер сделал со строками корзины, чего клиент сам не видит.
enum CartModsDrop {
    /// Ответ cart/validate разложен по номеру строки: если строки запроса в нём нет, товар удалён
    /// (cartRecompute его пропускает). Пустой items при непустой корзине — тоже «все пропали».
    static func layered(_ rows: [CartValidateLine]) -> Bool {
        rows.allSatisfy { $0.row != nil }
    }

    /// Строка доступна, но сервер оставил только часть добавок (удалена/выключена/на стопе/отвязана).
    static func note(line: CartLine, row: CartValidateLine) -> CartV2StockNote? {
        let have = Set(line.modifierIds)
        let serverMods: [CartValidateMod] = row.modifiers ?? []
        let kept = Set(serverMods.compactMap { $0.id })
        guard !have.isEmpty, kept != have, kept.isSubset(of: have) else { return nil }
        let keepIds = line.modifierIds.filter { kept.contains($0) }
        let lostIds = line.modifierIds.filter { !kept.contains($0) }
        // Имена оставленных — от сервера; пропавшие = прежние имена из подписи строки минус оставленные
        // (порядок modifierIds с порядком подписи не связан, по индексу нельзя).
        let keepNames: [String] = serverMods.compactMap { m in
            guard let id = m.id, kept.contains(id), let n = m.name, !n.isEmpty else { return nil }
            return n
        }
        let keepLabel = keepNames.joined(separator: ", ")
        let oldNames: [String] = line.modsLabel.isEmpty ? [] : line.modsLabel.components(separatedBy: ", ")
        var rest = oldNames
        for n in keepNames { if let i = rest.firstIndex(of: n) { rest.remove(at: i) } }
        let unique = Set(oldNames).count == oldNames.count
        let lost: [String] = (unique && keepNames.count == keepIds.count && rest.count == lostIds.count)
            ? rest.map { "«\($0)»" } : []
        var message = "Часть добавок больше недоступна"
        if lost.count == lostIds.count, lost.count == 1 {
            message = "Добавка \(lost[0]) больше недоступна"
        } else if lost.count == lostIds.count, lost.count > 1 {
            message = "Добавки \(lost.joined(separator: ", ")) больше недоступны"
        }
        var price: ServerLinePrice? = nil
        if let lp = row.linePrice {
            price = ServerLinePrice(unit: lp, retail: row.retailLinePrice, wholesale: row.wholesale)
        }
        return .modsGone(message: message, keepIds: keepIds, keepLabel: keepLabel, price: price)
    }
}

/// Подпись «Нет в наличии / Осталось N» и кнопка «Убрать / Оставить N» под строкой корзины
/// (новый и старый вид корзины).
struct CartV2StockNoteRow: View {
    let note: CartV2StockNote
    let line: CartLine
    let locked: Bool
    var onRemove: () -> Void
    var onKeep: (Double) -> Void
    var onDropMods: () -> Void = {}

    private var text: String {
        switch note {
        case .gone: return "Нет в наличии"
        case .short(let left, _): return "Осталось \(fmtQty(left, line.unit))"
        case .removed: return "Товар удалён"
        case .modsGone(let message, _, _, _): return message
        }
    }
    private var buttonText: String {
        switch note {
        case .gone: return "Убрать"
        case .short(_, let keep): return "Оставить \(fmtQty(keep, line.unit))"
        case .removed: return "Убрать"
        case .modsGone: return "Убрать добавку"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .ymIcon(14, weight: .semibold)
                .foregroundStyle(YMColor.statusCancel)
                .accessibilityHidden(true)
            Text(text)
                .ymText(YMText.caption)
                .foregroundStyle(YMColor.statusCancel)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            Button(action: { act() }) {
                Text(buttonText)
                    .ymText(YMText.cardTitle)
                    .foregroundStyle(YMColor.accent)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .background(YMUi.stepperBg, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(locked)
            .opacity(locked ? 0.45 : 1)
            .accessibilityLabel("\(buttonText), \(line.name)")
        }
    }

    private func act() {
        Haptics.light()
        switch note {
        case .gone: onRemove()
        case .short(_, let keep): onKeep(keep)
        case .removed: onRemove()
        case .modsGone: onDropMods()
        }
    }
}

/// Карточка заведения для корзины: сама ShopDetail + единый тариф доставки (has_zones,
/// delivery_flat — их нет в ShopDetail). Один и тот же ответ GET api/v1/shops/{slug}.
struct CartV2ShopInfo: Decodable {
    let shop: ShopDetail
    let hasZones: Bool?
    let flat: CartV2FlatTariff?

    private enum Keys: String, CodingKey { case hasZones, deliveryFlat }

    init(from decoder: Decoder) throws {
        // Тот же объект целиком — как ShopDetail (через singleValueContainer, тем же декодером).
        shop = try decoder.singleValueContainer().decode(ShopDetail.self)
        let c = try decoder.container(keyedBy: Keys.self)
        hasZones = (try? c.decodeIfPresent(LenientBool.self, forKey: .hasZones))?.wrappedValue
        flat = try? c.decodeIfPresent(CartV2FlatTariff.self, forKey: .deliveryFlat)
    }
}

/// Единый тариф по городу (delivery_flat): работает, когда у заведения нет зон.
struct CartV2FlatTariff: Decodable {
    @LenientDecimal var price: Decimal?
    @LenientDecimal var freeFrom: Decimal?
    @LenientDecimal var minOrder: Decimal?
}

// MARK: - Итоги

struct CartV2Totals: View {
    let count: Int
    let total: Decimal
    let fee: Decimal
    /// cart №8: «До минимального заказа ещё N ₽» / «До бесплатной доставки ещё N ₽» (единый тариф).
    var hints: [String] = []

    var body: some View {
        VStack(spacing: 9) {
            row("Товары (\(count))", Money.format(total), strong: true)
            row("Доставка", "рассчитается при оформлении", strong: false)
            if fee > 0 { row("Сервисный сбор", Money.format(fee), strong: false) }
            ForEach(hints, id: \.self) { h in
                Text(h)
                    .ymText(YMText.caption)
                    .foregroundStyle(YMColor.accent)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(YMForm.cardPadding)
        .background(YMUi.card, in: RoundedRectangle(cornerRadius: YMForm.cardRadius, style: .continuous))
    }

    private func row(_ label: String, _ value: String, strong: Bool) -> some View {
        HStack {
            Text(label).ymText(YMText.description).foregroundStyle(YMUi.textSecondary)
            Spacer()
            Text(value).ymText(YMText.cardPrice)
                .foregroundStyle(strong ? YMUi.text : YMUi.textSecondary)
                .ymNumeric(value)
        }
    }
}

// MARK: - «Добавьте к заказу»

struct CartV2Suggestions: View {
    let items: [Product]
    let busyId: Int?
    var onOpen: (Product) -> Void
    var onPlus: (Product) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Добавьте к заказу")
                .ymText(YMText.sectionTitle).foregroundStyle(YMUi.text)
                .padding(.horizontal, YMForm.screenPadding)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: YMForm.cardGap) {
                    ForEach(items) { p in
                        CartV2SuggestTile(product: p, busy: busyId == p.id,
                                          onOpen: { onOpen(p) }, onPlus: { onPlus(p) })
                    }
                }
                .padding(.horizontal, YMForm.screenPadding)
            }
        }
    }
}

private struct CartV2SuggestTile: View {
    @Environment(\.colorScheme) private var scheme
    let product: Product
    let busy: Bool
    var onOpen: () -> Void
    var onPlus: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .background(YMUi.photoBg)
                        .overlay {
                            PhotoPlaceholder(url: API.thumbURL(product.imageThumb, product.photo), label: "ФОТО",
                                             radius: 0, tone: product.id, fit: true, emptyNote: PhotoPlaceholder.noProductPhoto)
                                .padding(8)
                                .blendMode(scheme == .dark ? .normal : .multiply)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Text(product.name ?? "—")
                        .ymText(YMText.cardTitle).foregroundStyle(YMUi.text)
                        .lineLimit(2).multilineTextAlignment(.leading)
                        .padding(.horizontal, 4).padding(.top, 8)
                    Spacer(minLength: 6)
                }
            }
            .buttonStyle(.plain)
            HStack(spacing: 6) {
                Text(Money.format(Money.dec(product.price)))
                    .ymText(YMText.cardPrice).foregroundStyle(YMUi.text)
                    .lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                Button(action: onPlus) {
                    Group {
                        if busy { ProgressView().controlSize(.small) }
                        else { Image(systemName: "plus").ymIcon(14, weight: .semibold) }
                    }
                    .foregroundStyle(YMColor.onAccent)
                    .frame(width: 32, height: 32)
                    .background(YMUi.accentFill, in: Circle())
                    .contentShape(Circle().inset(by: -6))   // зона нажатия 44 pt
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Добавить в корзину, \(product.name ?? "товар")")
            }
            .padding(.horizontal, 4).padding(.top, 4)
        }
        .padding(8)
        .frame(width: 140, alignment: .topLeading).frame(minHeight: 220, alignment: .topLeading)
        .background(YMUi.card, in: RoundedRectangle(cornerRadius: YMForm.cardRadius, style: .continuous))
    }
}

// MARK: - Нижняя панель и пустая корзина

struct CartV2PayBar: View {
    let title: String
    var action: () -> Void

    var body: some View {
        Button(action: action) { Text(title) }
            .buttonStyle(YMPrimaryButtonStyle())
            .padding(.horizontal, YMForm.screenPadding)
            .padding(.vertical, 10)
            .background(
                YMUi.screenBg
                    .overlay(alignment: .top) { YMUi.disabledBg.frame(height: 1) }
                    .ignoresSafeArea(edges: .bottom)
            )
    }
}

struct CartV2Empty: View {
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "bag").ymIcon(48, weight: .light).foregroundStyle(YMColor.accent)
            Text("Корзина пуста").ymText(YMText.screenTitle).foregroundStyle(YMUi.text)
                .multilineTextAlignment(.center)
            Text("Загляните в каталог — выберите\nблюда любимого заведения")
                .ymText(YMText.body).foregroundStyle(YMUi.textSecondary)
                .multilineTextAlignment(.center)
            Button(action: onClose) { Text("На главную") }
                .buttonStyle(YMPrimaryButtonStyle())
                .frame(maxWidth: 240)
                .padding(.top, 6)
        }
        .padding(.horizontal, 32)
    }
}
