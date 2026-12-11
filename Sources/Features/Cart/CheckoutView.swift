import SwiftUI

//
//  CheckoutView.swift — экран оформления (screen: checkout). Дизайн 1:1 с CheckoutPhone.dc.html.
//
//  ПУБЛИЧНАЯ INIT-СИГНАТУРА (для централизованной навигации):
//    CheckoutView(onSuccess: (OrderCreateResult) -> Void, onBack: () -> Void)
//      onSuccess — заказ создан; родитель пушит SuccessView(order:).
//      onBack    — «‹ Оформление» назад к корзине.
//
//  API — реальные методы старого клиента (контракт НЕ меняется):
//    POST api/v1/delivery/quote            -> DeliveryQuote   (расчёт доставки по адресу)
//    GET  api/v1/profile/addresses         -> [Address]       (сохранённые адреса)
//    GET  api/address/suggest?q=…          -> [AddrSuggest]   (Dadata-прокси, токен на сервере)
//    POST api/v1/profile/addresses         -> {id, lat, lng}  (создание адреса — AddressFormView)
//    PUT  api/v1/profile/addresses/{id}    -> правка адреса, «Сделать основным» (is_default)
//    GET  api/v1/shops/{slug}              -> ShopDetail      (сервисный сбор)
//    POST api/v1/orders                    -> OrderCreateResult (создание заказа)
//
//  Зона доставки определяется на сервере СКРЫТО по координатам адреса. Клиент видит только
//  результат: DeliveryQuote.available == false → адрес вне зоны, «Оформить заказ» блокируется.
//  Деньги — только Decimal через Money.format(Money.parse(...)). Токены — YM*.
//
//  Паритет с Android (9 Android-client-new): выбор сохранённых адресов радио-строкой,
//  «＋ Добавить новый адрес», форма без города (город из Session.cityName), Dadata-подсказки
//  строго по выбранному городу, блокировка CTA при outOfZone/noAddress, оплата «Наличные/Картой».
//

// ── Тело создания заказа (контракт как в старом клиенте, snake_case) ──
// AT-3: Codable — тело хранится в корзине (Cart.pendingOrder) и при неизвестном
// исходе уходит повторно ровно тем же.
private struct OrderItemBody: Codable {
    let productId: Int; let qty: Double; let modifiers: [Int]?
    /// К-56 К3: комментарий к блюду (≤ 200). nil — в JSON не попадает; у старых
    /// сохранённых тел (PendingOrder) поля нет — читается как nil.
    var comment: String? = nil
    /// П-83: правило замены по позиции (similar | call | remove); nil — поля нет, действует substitution_default.
    var substitution: String? = nil
    enum CodingKeys: String, CodingKey { case productId = "product_id", qty, modifiers, comment, substitution }
}
/// Адрес доставки — ОБЪЕКТОМ, 1:1 с AddressReq Android-клиента.
///
/// Раньше сюда уходила готовая строка. Сервер кладёт значение в
/// orders.address_json как есть, а панель продавца и приложение курьера читают
/// из него поля (city/street/house/apartment): из строки они получали
/// undefined, и адрес доставки у продавца и курьера был ПУСТОЙ. Плюс сервер не
/// находил в адресе координаты и никогда не считал время в пути (eta_minutes).
private struct OrderAddressBody: Codable {
    let label: String?
    let city: String?
    let street: String?
    let house: String?
    let apartment: String?
    let entrance: String?
    let floor: String?
    let intercom: String?
    let lat: Double?
    let lng: Double?
}
private struct OrderBody: Codable {
    let shopId: Int; let items: [OrderItemBody]; let deliveryType: String
    let paymentType: String; let address: OrderAddressBody?; let comment: String?
    let deliveryPrice: Double?
    let lat: Double?; let lng: Double?
    /// Тумблер «оплатить баллами»: сервер сам спишет min(баланс, потолок).
    /// Сумму на клиенте не считаем — источник правды один.
    let spendPointsAll: Bool
    /// Ключ идемпотентности (один на экран оформления): если ответ на создание
    /// заказа потерялся по таймауту, повторное нажатие вернёт уже созданный
    /// заказ, а не создаст второй.
    let idempotencyKey: String
    /// Номер стола для «За столик» и промокод (аддитивно; сервер принимает оба,
    /// Android их уже шлёт). Nil-поля в JSON не попадают.
    let tableNumber: String?
    let promoCode: String?
    /// Предзаказ у закрытого заведения: "YYYY-MM-DD HH:MM" по Москве (ОТВЕТЫ-САЙТА п. 7 к П-24).
    let preorderAt: String?
    /// «Нужна сдача с …» при оплате наличными — как на сайте (checkout.js
    /// change_from). Сервер принимает поле (api_v1.php, payment_note), а
    /// приложение его не слало. nil — в JSON не попадает.
    var changeFrom: String? = nil
    /// А113: сумма товаров, которую видел человек («1234.00»): до скидок, с
    /// добавками, без доставки и чаевых — то же число, что subtotal пересчёта
    /// корзины на сервере. Разошлась с ценами магазина — 409 price_changed, заказ
    /// не создан. nil (сумма не сверена с сервером) — в JSON не попадает, как раньше.
    /// В отпечаток повтора сервер её не включает: старое тело в PendingOrder
    /// без поля читается, повтор тем же ключом допустим.
    var expectedSubtotal: String? = nil
    /// П-72 п.4: «Если товара нет» — "similar" | "call" | "remove". nil — не шлём.
    var substitutionDefault: String? = nil
    /// П-83: чаевые курьеру строкой с двумя знаками («150.00»); nil — без чаевых (поля нет).
    var tip: String? = nil
    /// П-83 пп. 7, 9: «оставить у двери» (только true) и получатель (имя ≤100, телефон +7XXXXXXXXXX). nil — поля нет.
    var leaveAtDoor: Bool? = nil
    var recipientName: String? = nil
    var recipientPhone: String? = nil
    /// checkout №1 (П-92): итог, который видел человек («1234.00»). Сервер с П-92 сверяет
    /// его со своим итогом и при расхождении отвечает 409 total_changed (заказ не создан);
    /// старый сервер поле игнорирует. nil — в JSON не попадает; в отпечаток повтора не входит.
    var expectedTotal: String? = nil
    enum CodingKeys: String, CodingKey {
        case shopId = "shop_id", items, deliveryType = "delivery_type", paymentType = "payment_type",
             address, comment, deliveryPrice = "delivery_price", lat, lng,
             spendPointsAll = "spend_points_all", idempotencyKey = "idempotency_key",
             tableNumber = "table_number", promoCode = "promo_code", preorderAt = "preorder_at",
             changeFrom = "change_from", expectedSubtotal = "expected_subtotal",
             substitutionDefault = "substitution_default", tip,
             leaveAtDoor = "leave_at_door", recipientName = "recipient_name", recipientPhone = "recipient_phone",
             expectedTotal = "expected_total"
    }
}
/// Ответ POST api/v1/promo/check.
private struct PromoCheckResult: Decodable {
    @LenientDecimal var discount: Decimal?
    let type: String?
    // Ключи без CodingKeys: декодер API сам переводит free_delivery → freeDelivery.
    let freeDelivery: Bool?
    /// Код-условие АКЦИИ: сервер отвечает discount 0 и promotion: true
    /// (api_v1.php, promo/check) — скидку считает движок акций при пересчёте.
    let promotion: Bool?
}
// Тело расчёта доставки (совпадает со старым клиентом).
// `address` нужен заведениям БЕЗ зон доставки: у них цена одна на весь город,
// и сервер по городу из адреса решает, возят ли туда. Координат у такого адреса
// может не быть вовсе. Поле опциональное — для заведений с зонами запрос тот же.
private struct QuoteAddressBody: Encodable {
    let value: String?
    let city: String?
    let street: String?
    let house: String?
}
private struct QuoteBody: Encodable { let shopId: Int; let lat: Double; let lng: Double; let subtotal: Decimal
    var address: QuoteAddressBody? = nil
    enum CodingKeys: String, CodingKey { case shopId = "shop_id", lat, lng, subtotal, address }
    /// Провод прежний: subtotal JSON-числом (Decimal → Double от суммы в копейках).
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(shopId, forKey: .shopId)
        try c.encode(lat, forKey: .lat)
        try c.encode(lng, forKey: .lng)
        try c.encode(Money.wireNumber(subtotal), forKey: .subtotal)
        try c.encodeIfPresent(address, forKey: .address)
    }
}

// Способ получения (в макете 3 сегмента; delivery/pickup + за столик = dine_in).
private enum Fulfillment: String, CaseIterable, Hashable {
    case delivery, pickup, dineIn
    var apiValue: String { self == .dineIn ? "dine_in" : rawValue }
    var title: String {
        switch self {
        case .delivery: return "Доставка"
        case .pickup:   return "Самовывоз"
        case .dineIn:   return "За столик"
        }
    }
}

// Способ оплаты при получении: «Наличные» или «Картой» курьеру/на месте.
// Онлайн-оплаты на экране оформления нет — ни редиректа на ЮKassa, ни
// подтверждения платежа, поэтому и значения соответствующие. Так же на Android.
private enum Payment: String, CaseIterable, Hashable {
    // sbp — «СБП по QR-коду» при получении, как на сайте (checkout.js PAY_LABEL).
    // Сервер его принимает (api_v1.php), а заведение, включившее только СБП,
    // раньше было не оформить: экран давал наличные/карту, сервер отказывал.
    case cash, card, sbp
    // Значения из белого списка сервера: cash | card_courier | sbp | online_card
    // (routes/api_v1.php). Всё прочее сервер молча заменяет на "cash" — и раньше
    // "online" именно так и превращалось в наличные: человек выбирал «Картой»,
    // а курьер приезжал за наличными.
    var apiValue: String {
        switch self {
        case .cash: return "cash"
        case .card: return "card_courier"
        case .sbp:  return "sbp"
        }
    }
    var title: String {
        switch self {
        case .cash: return "Наличные"
        case .card: return "Картой"
        case .sbp:  return "СБП"
        }
    }
}

struct CheckoutView: View {
    var onSuccess: (OrderCreateResult) -> Void = { _ in }
    var onBack: () -> Void = {}
    /// AT-3: исход оформления неизвестен — «Проверить мои заказы».
    var onOpenOrders: () -> Void = {}
    /// П-112: заведение заблокировано для посетителя — корзина очищена, уходим на главную.
    var onShopBlocked: () -> Void = {}
    /// П-72 п.3: оформление общего заказа (владелец) — то же тело, но на
    /// api/v1/group-carts/{code}/checkout. nil — обычный заказ.
    var groupCode: String? = nil

    @ObservedObject private var cart = Cart.shared
    /// Сессия: истекла посреди оформления — раньше оставалась только надпись
    /// «Сессия истекла, войдите снова» без кнопки входа; вошёл другой человек
    /// при открытом оформлении — на экране оставались адреса прежнего.
    @ObservedObject private var session = Session.shared
    @State private var showAuth = false
    /// П-106: checkout_start — один раз за открытие экрана оформления (а не на каждый onAppear).
    @State private var checkoutStartSent = false
    /// Промокод, применённый до выхода из аккаунта: после входа проверяем его заново.
    @State private var reapplyCode: String?
    /// Выбранный до выхода адрес: тот же человек вошёл снова — выбираем его же
    /// (у другого человека такого id нет, ему — адрес по умолчанию).
    @State private var reselectAddressId: Int?

    @State private var fulfillment: Fulfillment = .delivery
    @State private var payment: Payment = .cash
    @State private var addresses: [Address] = []
    /// Список адресов не загрузился (сеть/сервер).
    @State private var addressesError: String?
    @State private var selectedAddress: Address?
    @State private var shop: ShopDetail?
    /// Карточка заведения не загрузилась: сбор, способы и «открыто» неизвестны —
    /// раньше оформление шло на значениях по умолчанию (итог без сбора).
    @State private var shopLoadError: String?
    @State private var quote: DeliveryQuote?
    /// Сумма товаров, по которой считан quote (после скидок и баллов).
    @State private var quotedGoods: Decimal?
    @State private var comment = ""
    /// «Когда»: как можно скорее (false) или ко времени (true), как на сайте.
    /// У закрытого заведения — только ко времени (предзаказ).
    @State private var byTime = false
    /// Выбранное время: "YYYY-MM-DD HH:MM" по Москве или nil.
    @State private var preorderAt: String?
    /// Время из черновика на диске: подставляем только когда карточка заведения загружена и
    /// слот ещё в будущем и в графике (вчерашнее «Ко времени 19:00» не должно висеть мёртвым).
    @State private var draftByTime: Bool?
    @State private var draftPreorderAt: String?
    @State private var placing = false
    @Environment(\.scenePhase) private var scenePhase
    /// Возврат сети: загрузки, оборвавшиеся без связи (условия заведения, адреса, доставка), повторяем сами.
    @ObservedObject private var net = NetworkMonitor.shared
    /// Когда приложение ушло в фон (для перепроверки условий после долгого перерыва).
    @State private var backgroundedAt: Date?
    @State private var errorText: String?
    /// AT-3: «Изменить заказ» при неизвестном исходе — только после предупреждения.
    @State private var askAbandon = false
    /// П-112: ответ 403 shop_blocked — сообщение «Заведение недоступно», потом очистка корзины.
    @State private var shopBlockedAlert = false
    /// AT-2: «Цены обновились: было X, стало Y» — над кнопкой.
    @State private var priceNote: String?
    /// AT-2: сверяем цены строк с магазином — итог ещё может смениться.
    @State private var pricesChecking = false
    /// Состав, по которому уже сверяли (без зацикливания при остаточной разнице).
    @State private var pricesCheckedFor: String?
    /// Номер последней сверки: флаг снимает только своя (старая не гасит новую).
    @State private var pricesToken = 0
    /// Почему не посчиталась доставка (обрыв связи, 5xx). Раньше ошибка
    /// проглатывалась: кнопка «Оформить заказ» просто становилась серой и
    /// молчала — человек жал в неё и не понимал, что происходит.
    @State private var quoteError: String?

    // Движок акций и баллов: сервер считает ВСЁ (автоматические акции, подарки,
    // бесплатную доставку, потолок списания баллов и начисление). Клиент только
    // показывает результат. Раньше приложение об этом не знало вовсе: акция
    // применялась молча при создании заказа, и человек до последнего экрана
    // видел цену без скидки, а баллами заплатить было нельзя.
    @State private var promo: PromoPreview?
    @State private var spendPoints = LoyaltyPrefs.spendDefault   // К-57: настройка «По умолчанию списывать баллы»
    @State private var promoTask: Task<Void, Never>?
    /// Пересчёт акций/баллов ещё идёт. Пока он не вернулся, итог на кнопке — от
    /// прежнего состояния: сняли «Оплатить баллами» — кнопка ещё показывала сумму
    /// со списанием, а сервер брал полную. Кнопку держим до ответа.
    @State private var promoPending = false
    /// А113: состав корзины («ключ×кол-во»), по которому посчитан promo. Сумма
    /// товаров уходит в заказ как expected_subtotal, только если совпадает с текущим.
    @State private var promoFor: String?
    @State private var showAddAddress = false
    /// П-92 / решение владельца №2: адрес в форме правки (та же форма, что в профиле).
    @State private var editingAddress: Address?
    /// «Сделать основным» не прошло — коротко под списком адресов.
    @State private var addressActionError: String?
    // «За столик»: номер стола уходит в заказ (раньше не отправлялся вовсе).
    @State private var tableNumber = ""
    // Промокод: проверка через api/v1/promo/check, код уходит в заказ.
    @State private var promoInput = ""
    @State private var appliedCode: String?
    @State private var codeDiscount: Decimal = 0
    @State private var codeFree = false
    @State private var codeMsg: String?
    @State private var checkingCode = false
    /// Сумма товаров, от которой посчитана скидка кода. Сервер считает скидку в заказе от
    /// СВОЕЙ суммы (promo.subtotal); пришла другая — перепроверяем код (паритет с Android).
    @State private var codeBase: Decimal?
    /// «Сдача с» (только для наличных) — уходит в заказ как change_from.
    @State private var changeFrom = ""
    /// К-56 К3: комментарии к блюдам по ключу строки корзины.
    @State private var dishComments: [String: String] = [:]
    /// П-83: правило замены по позициям (ключ строки корзины -> similar|call|remove) и чаевые курьеру.
    @State private var itemSubst: [String: String] = [:]
    @State private var tipChoice = "0"
    @State private var tipCustom = ""
    // П-83 пп. 7, 9: «оставить у двери» и получатель (только доставка).
    @State private var leaveAtDoor = false
    @State private var recipientName = ""
    @State private var recipientPhone = ""
    /// Поле ввода в фокусе (клавиатура открыта): тогда нижняя панель сжимается
    /// до «Готово», чтобы не закрывать поле над клавиатурой.
    /// stab №6: телефон и имя получателя, своя сумма чаевых и комментарий к блюду (по
    /// ключу строки) — тоже здесь (раньше над phonePad/decimalPad висела вся панель).
    /// Не private: поля живут в CheckoutDoor/CheckoutExtras и получают $field.
    enum Field: Hashable { case table, promo, comment, change, recipientName, recipientPhone, tip, dish(String) }
    @FocusState private var field: Field?
    /// checkout №3: номер последнего расчёта доставки — опоздавший ответ прежнего не кладём.
    @State private var quoteToken = 0
    /// checkout №4: пометки под позициями по сверке строк (ключ строки → «Осталось 2 порции»…).
    @State private var lineIssues: [String: String] = [:]
    /// checkout №10: тик раз в минуту, пока нужно время — слоты предзаказа пересчитываются.
    @State private var minuteTick = 0
    /// stab: тумблер «Оплатить баллами» был включён до выхода по 401 — после входа включаем снова.
    @State private var reapplySpend = false
    /// Дополнение П-92: 422 bad_table — «Стол не найден» прямо под полем стола.
    @State private var tableError: String?
    /// checkout №1: после 409 total_changed — какой итог отправили и какой назвал сервер.
    /// Пересчёт итог не сдвинул — шлём итог сервера (как Android CheckoutTotal.expected + totalAck).
    @State private var totalAckSent: String?
    @State private var totalAckServer: String?
    /// Редизайн, этап 10 (ТЗ 5.9): новый вид оформления. false — прежний вид без изменений.
    @AppStorage(YMFlags.newOrderLookKey) private var newOrderLook = true

    // Город из настроек — клиент его НЕ вводит (шапка «Ваш город»).
    private var cityName: String { Session.shared.cityName ?? "" }

    /// П-92 №3: новый адрес — в городе заведения, а не шапки (корзина могла остаться из
    /// другого города). Город заведения: карточка (city_name, если сервер пришлёт), иначе
    /// город единого тарифа из расчёта доставки, иначе — город шапки, как раньше.
    private var addressFormCity: String {
        if let c = shop?.cityName?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        // Запасной: город, в котором клали товары в корзину (Cart, решение владельца №1).
        if let c = cart.cityName?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        if quote?.flat == true, let c = quote?.city?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { return c }
        return cityName
    }
    /// id этого города для подписи места и карты; другой город без id — nil (форма проверит сама).
    private var addressFormCityId: Int? {
        let c = addressFormCity
        if !cityName.isEmpty, c.caseInsensitiveCompare(cityName) == .orderedSame { return Session.shared.cityId }
        if let n = shop?.cityName?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty,
           n.caseInsensitiveCompare(c) == .orderedSame { return shop?.cityId }
        if let n = cart.cityName?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty,
           n.caseInsensitiveCompare(c) == .orderedSame { return cart.cityId }
        return nil
    }
    /// Заведение не в городе шапки — говорим прямо, куда возможна доставка.
    private var shopCityHint: String? {
        let c = addressFormCity
        guard !c.isEmpty, !cityName.isEmpty, c.caseInsensitiveCompare(cityName) != .orderedSame else { return nil }
        return "Заведение в городе \(c) — доставка только туда"
    }
    /// Без точки адрес годится, только если у заведения нет зон (единый тариф по городу).
    private var addressPointRule: AddressPointRule { shopNoZones ? .optional : .required }

    // MARK: - Деньги (всё Decimal)

    /// AT-2: сумма товаров — по серверу. Предпросмотр акций считает её по
    /// ТЕКУЩИМ ценам магазина (routes/promotions.php → cartRecompute), а корзина
    /// хранит цену с момента добавления, иногда сутками: кнопка показывала одну
    /// сумму, а заказ создавался на другую. Нет ответа предпросмотра — как раньше.
    private var serverGoods: Decimal? {
        if let s = promo?.subtotal, s > 0 { return s }
        return nil
    }
    private var subtotal: Decimal { serverGoods ?? cart.total }

    /// Состав корзины без цен: «ключ строки × количество».
    private var cartSig: String { cart.lines.map { "\($0.key)x\($0.qty)" }.joined(separator: ";") }

    /// А113: expected_subtotal для POST /api/v1/orders — сумма товаров по серверу
    /// (cartRecompute: (цена + добавки) × кол-во, округление по строке, до скидок,
    /// без доставки и чаевых — так же считает создание заказа). Только свежий
    /// пересчёт ровно этого состава; пересчёта нет, он идёт или в корзине есть
    /// недоступные строки (их сумма не учитывает) — поле не шлём.
    private var expectedSubtotalWire: String? {
        guard !promoPending, let p = promo, promoFor == cartSig, p.cartHasIssues != true,
              let s = p.subtotal, s > 0 else { return nil }
        return Money.wire(s)
    }

    /// checkout №1 (П-92): expected_total — итог на кнопке («1234.00»). Шлём только когда он
    /// посчитан по свежему ответу сервера (тот же признак, что у expected_subtotal) и доставка
    /// посчитана от текущей суммы: иначе локальная оценка дала бы ложный total_changed.
    private var expectedTotalWire: String? {
        guard expectedSubtotalWire != nil, !quoteStale, !quoteMissing else { return nil }
        let shown = Money.wire(grandTotal)
        // Защита от зацикливания: после total_changed пересчёт итог не сдвинул (расчёт приложения
        // стабильно расходится с сервером) — шлём итог сервера, его человек видел в «было X, стало Y».
        // Иначе каждое «Оформить» получало бы тот же отказ.
        if let sent = totalAckSent, let server = totalAckServer, shown == sent { return server }
        return shown
    }

    // Стоимость доставки — ТОЛЬКО из серверного расчёта по адресу. До адреса / при
    // недоступности / для самовывоза-и-стола → 0.
    private var deliveryCost: Decimal {
        guard fulfillment == .delivery, let q = quote, q.available else { return 0 }
        return Money.parse(q.deliveryPrice ?? 0)
    }
    private var serviceFee: Decimal { Fees.service(subtotal: serverGoods ?? cart.total, shop: shop) }

    // Итоги: если сервер посчитал акции — используем ЕГО числа, иначе прежний
    // локальный расчёт (старый сервер, обрыв связи — оформление не блокируем).
    // А719: сервер обнуляет доставку при Plus и промокоде на бесплатную доставку (delivery_free_by) —
    // как заказ; итог на экране считаем так же.
    private var freeBy: String? { DeliveryFree.by(promo?.deliveryFreeBy) }
    private var freeDelivery: Bool { promo?.freeDelivery == true || (appliedCode != nil && codeFree) || freeBy != nil }
    private var effectiveDelivery: Decimal { freeDelivery ? 0 : deliveryCost }
    private var promoDiscount: Decimal { Money.parse(promo?.discount ?? 0) }
    private var pointsSpent: Decimal { Money.parse(promo?.pointsSpent ?? 0) }
    private var pointsEarned: Decimal { Money.parse(promo?.pointsEarned ?? 0) }
    private var pointsMax: Decimal { Money.parse(promo?.pointsSpendMax ?? 0) }
    /// Скидка промокода (не больше суммы товаров — как на сервере).
    private var codeOff: Decimal { appliedCode == nil ? 0 : min(codeDiscount, subtotal) }
    /// П-83: чаевые курьеру — только доставка в товарном заведении.
    private var tipShown: Bool { fulfillment == .delivery && shop?.mode != "service" }
    private var tipParsed: Decimal? { TipLogic.amount(choice: tipChoice, custom: tipCustom) }
    private var tipInvalid: Bool { tipShown && tipParsed == nil }
    private var tipAmount: Decimal { tipShown ? (tipParsed ?? 0) : 0 }
    private var recipientInvalid: Bool { tipShown && !DoorLogic.phoneValid(recipientPhone) }
    private var grandTotal: Decimal {
        // Круг Ч: суммарная скидка акции и кода не больше суммы товаров — как на сервере (discountAll).
        let discountAll = Swift.min(Swift.max(0, promoDiscount + codeOff), Swift.max(0, subtotal))
        return max(0, subtotal + effectiveDelivery + serviceFee + tipAmount - discountAll - pointsSpent)
    }

    /// Волна 2: тап по чипу личного кода.
    private func pickPersonalCode(_ code: String) {
        guard appliedCode == nil, !checkingCode else { return }
        promoInput = code
        Task { await applyCode(code) }
    }

    /// Волна 2: код из пуша (data.promo_code) — подставить и применить, если поле пустое.
    private func applyPendingPromo() {
        guard appliedCode == nil, promoInput.isEmpty, let c = PendingPromoCode.take() else { return }
        promoInput = c
        Task { await applyCode(c) }
    }

    /// Проверить/применить промокод. silent — перепроверка после изменения корзины.
    private func applyCode(_ raw: String, silent: Bool = false) async {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, let sid = cart.shopId else { return }
        let asked = await MainActor.run { () -> Decimal in
            checkingCode = true; if !silent { codeMsg = nil }
            return subtotal
        }
        do {
            let r: PromoCheckResult = try await API.shared.post(
                "api/v1/promo/check", body: PromoCheckBody(code: code, subtotal: asked, shopId: sid))
            await MainActor.run {
                checkingCode = false
                // Тихая перепроверка, а код за это время убрали («Убрать») или
                // сменили — ответ по старому коду не должен вернуть его в заказ.
                if silent && appliedCode != code { return }
                codeBase = asked
                let d = r.discount ?? 0
                // Код-условие акции (promotion: true, скидка 0): код оставляем —
                // он уходит в предпросмотр и в заказ, скидку считает движок акций.
                // Раньше такой код снимался как «не даёт скидки», и акция по
                // промокоду в приложении не срабатывала (на сайте — срабатывала).
                let isPromotion = r.promotion == true || r.type == "promotion"
                if isPromotion && d <= 0 && r.freeDelivery != true {
                    appliedCode = code; codeDiscount = 0; codeFree = false
                    codeMsg = "Промокод принят — скидка появится в итогах, если выполнены условия акции"
                } else if d > 0 || r.freeDelivery == true {
                    appliedCode = code; codeDiscount = d; codeFree = r.freeDelivery == true
                    codeMsg = r.freeDelivery == true ? "Промокод применён: бесплатная доставка" : "Промокод применён: −" + Money.format(d)
                } else {
                    appliedCode = nil; codeDiscount = 0; codeFree = false
                    codeMsg = "Промокод не даёт скидки на этот заказ"
                }
                refreshPromo()
            }
        } catch {
            await MainActor.run {
                checkingCode = false
                if silent && appliedCode != code { return }
                // Тихая перепроверка не дошла (нет сети, таймаут, 5xx) — код не
                // снимаем: раньше скидка пропадала из-за обрыва связи. Сервер всё
                // равно проверит код при оформлении.
                if silent, error is CancellationError { return }
                // 429 и 401 о самом коде ничего не говорят — тоже не снимаем (как Android).
                let api = error as? APIError
                var authLost = false
                if case .unauthorized? = api { authLost = true }
                if case .guestNeedsLogin? = api { authLost = true }
                if silent, api?.isRetryable == true || api?.rejectStatus == 429 || authLost {
                    // Скидка осталась прежней, но не подтверждена — честно говорим об этом.
                    codeMsg = "Промокод проверим при оформлении"
                    return
                }
                appliedCode = nil; codeDiscount = 0; codeFree = false
                codeMsg = (error as? LocalizedError)?.errorDescription ?? "Промокод не подошёл"
                refreshPromo()
            }
        }
    }

    /// Пересчёт акций на сервере. Дебаунс 350 мс: зовётся на каждое изменение
    /// корзины, способа получения, адреса и тумблера баллов.
    private func refreshPromo() {
        promoTask?.cancel()
        guard let sid = cart.shopId, !cart.isEmpty else { promo = nil; promoPending = false; return }
        promoPending = true
        let sig = cartSig
        let body = PromoPreviewRequest(
            shopId: sid,
            items: cart.lines.map { PromoCartItem(productId: $0.productId, qty: $0.qty, modifiers: $0.modifierIds) },
            deliveryType: fulfillment.apiValue,
            deliveryPrice: NSDecimalNumber(decimal: deliveryCost).doubleValue,
            promoCode: appliedCode,
            spendPoints: 0,
            spendPointsAll: spendPoints
        )
        promoTask = Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            let r: PromoPreview? = try? await API.shared.post("api/v1/cart/promo-preview", body: body)
            // Отменённый запрос (его сменил следующий пересчёт) через try? даёт nil —
            // раньше это гасило тумблер «Оплатить баллами» и мигало карточкой акции.
            if Task.isCancelled { return }
            await MainActor.run {
                promo = r
                promoFor = r == nil ? nil : sig
                promoPending = false
                reconcilePrices(r)
                // Списывать нечего — тумблер сам гаснет. checkout №7: только по пришедшему
                // предпросмотру — обрыв связи (r == nil) настройку человека не выключает (как Android, К-57).
                if let r, (r.pointsSpendMax ?? 0) <= 0 { spendPoints = false }
                // Скидка/баллы изменили оплачиваемую сумму — пересчитываем доставку:
                // «бесплатно от» и минимум считаются от неё (как на сервере).
                if fulfillment == .delivery, quote != nil, let qg = quotedGoods, abs(qg - goodsForQuote) >= Decimal(sign: .plus, exponent: -2, significand: 1) {
                    Task { await quoteDelivery() }
                }
            }
        }
    }

    // MARK: - Блокировка CTA (паритет с Android: outOfZone / noAddress / belowMin)

    // Адрес вне зоны доставки: сервер вернул quote.available == false.
    private var outOfZone: Bool {
        fulfillment == .delivery && quote != nil && quote?.available == false
    }
    /// У заведения нет ни одной зоны доставки → цена единая по его городу, и
    /// координаты адреса не нужны: определять по ним нечего. Раньше их требовали
    /// всегда, и в малом городе доставку было не оформить вовсе — подсказки
    /// адресов часто не знают ни улицы, ни дома. Карточка ещё не пришла
    /// (`deliveryZones == nil`) → считаем, что зоны есть: безопасный откат.
    private var shopNoZones: Bool { shop?.deliveryZones?.isEmpty == true }
    // Для доставки обязателен выбранный адрес. Координаты — только там, где по
    // ним определяется зона; у заведения без зон адреса строкой достаточно.
    private var noAddress: Bool {
        guard fulfillment == .delivery else { return false }
        if selectedAddress == nil { return true }
        if shopNoZones { return false }
        return selectedAddress?.hasGeo != true
    }
    // Минимальная сумма не набрана.
    private var belowMin: Bool {
        fulfillment == .delivery && quote?.belowMin == true
    }
    // Доставка ещё не посчитана (быстрое нажатие или сбой расчёта): раньше
    // заказ уходил с «Доставка: уточняется» и итогом без доставки, а сервер
    // добавлял цену зоны — человек платил больше, чем подтвердил.
    private var quoteMissing: Bool {
        fulfillment == .delivery && !noAddress && quote == nil
    }
    /// checkout №3 (паритет с Android quoteStale): доставка посчитана от другой оплачиваемой
    /// суммы (применили промокод, баллы, акцию) — новый расчёт ещё идёт. «Бесплатно от 1000»
    /// по старой сумме, а сервер считает от новой и берёт доставку сверх показанного.
    private var quoteStale: Bool {
        guard fulfillment == .delivery, quote != nil, quoteError == nil else { return false }
        guard let qg = quotedGoods else { return true }
        return abs(qg - goodsForQuote) >= Decimal(sign: .plus, exponent: -2, significand: 1)
    }
    /// Способы получения, которые заведение реально принимает. Сервер отдаёт
    /// их в карточке (`fulfillment`), а раньше экран всегда рисовал все три и
    /// отказ приходил на последнем шаге: «Способ „Доставка“ сейчас недоступен».
    private var allowedFulfillment: [Fulfillment] {
        guard let list = shop?.fulfillment, !list.isEmpty else { return Fulfillment.allCases }
        let allowed = Fulfillment.allCases.filter { list.contains($0.apiValue) }
        return allowed.isEmpty ? Fulfillment.allCases : allowed
    }
    /// Способы оплаты, которые принимает заведение (аналогично).
    /// СБП — только если заведение явно включило "sbp" (как Android; решение
    /// владельца по СБП ещё не принято). Способы не настроены — прежняя пара.
    private var allowedPayments: [Payment] {
        let fallback: [Payment] = [.cash, .card]
        guard let list = shop?.paymentMethods, !list.isEmpty else { return fallback }
        let allowed = Payment.allCases.filter { list.contains($0.apiValue) }
        return allowed.isEmpty ? fallback : allowed
    }
    /// П-27.1: заведение настроило способы получения и выключило все
    /// (delivery_methods_configured = true, список пуст) — сервер такой заказ
    /// не примет никаким способом. Нет поля (старый сервер) — false, как раньше.
    /// Услуги (mode == "service") не блокируем: у них fulfillment собран из
    /// типов услуг, а не из способов получения, и пустой список ничего не значит.
    private var fulfillmentNone: Bool {
        shop?.mode != "service"
            && shop?.deliveryMethodsConfigured == true && (shop?.fulfillment ?? []).isEmpty
    }
    /// П-27.1: то же для оплаты при получении (онлайн-оплаты на экране нет).
    private var paymentNone: Bool {
        shop?.paymentMethodsConfigured == true && (shop?.paymentMethods ?? []).isEmpty
    }
    /// П-27.1: заведение требует номер стола для заказа в зале, а он пуст.
    /// Так же проверяет сайт при оформлении; без поля — как раньше, не обязателен.
    private var tableMissing: Bool {
        fulfillment == .dineIn && shop?.dineInTableRequired == true
            && tableNumber.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Заведение закрыто прямо сейчас (считает сервер — часы работы заданы его
    /// временем, а не временем телефона).
    private var shopClosed: Bool { shop?.isOpen == false && !shopPaused }

    /// Пауза приёма (сервер А719): заведение видно, но заказ — в т.ч. предзаказ — сервер
    /// отклоняет (409 paused). is_open при этом false, но предзаказ не предлагаем.
    private var shopPaused: Bool { ShopPause.isPaused(shop?.paused) }

    /// Нужно ли время: закрыто (предзаказ) или выбрано «Ко времени».
    private var needTime: Bool { shopClosed || byTime }
    /// Дни и время — по графику заведения.
    private var preorderDays: [PreorderDay] {
        _ = minuteTick   // checkout №10: пересчёт по минутному тику, а не только при перерисовке
        return needTime ? PreorderSlots.build(shop?.statusSchedule, tz: ShopTime.zone(shop?.timezone)) : []
    }
    /// Выбранное время ещё есть в графике (день мог смениться, пока экран открыт).
    private var preorderValid: Bool {
        guard let p = preorderAt else { return false }
        return PreorderSlots.contains(preorderDays, p)
    }

    private func loadShop(_ slug: String) async {
        do {
            let loaded: ShopDetail = try await API.shared.get("api/v1/shops/\(slug)", fresh: true)
            // Пока грузили, корзина перешла к другому заведению — чужие условия не кладём.
            await MainActor.run { if cart.shopSlug == slug { shop = loaded; shopLoadError = nil; applyDraftTime() } }
        } catch is CancellationError {
        } catch {
            await MainActor.run {
                if (error as? APIError)?.isShopBlocked == true {
                    // Пока грузили, корзина перешла к другому заведению — чужую корзину не трогаем.
                    if cart.shopSlug == slug { shopBlockedHit() }
                    return
                }
                shopLoadError = (error as? LocalizedError)?.errorDescription ?? "Не удалось загрузить условия заведения"
            }
        }
    }

    private var ctaEnabled: Bool {
        // Заведение закрыто — заказ уходит предзаказом (preorder_at); без
        // выбранного времени сервер откажет, поэтому кнопка ждёт выбора.
        !placing && !tipInvalid && !recipientInvalid && !cart.isEmpty && !shopPaused && !outOfZone && !noAddress && !belowMin && !quoteMissing
            && !quoteStale
            && (!needTime || preorderValid)
            && (cart.shopSlug == nil || shop != nil) && !promoPending
            && !fulfillmentNone && !paymentNone && !tableMissing
            && !pricesChecking && !checkingCode
            // Прошлая отправка ещё в пути (экран закрыли во время отправки и открыли заново):
            // ждём её ответа, иначе правки на новом экране молча терялись.
            && !inFlightElsewhere
    }

    private var inFlightElsewhere: Bool {
        guard let po = cart.pendingOrder else { return false }
        return !po.unknown
    }

    /// Почему «Оформить заказ» сейчас серая — коротко, прямо у кнопки. Причины
    /// были выше по экрану (а часть — нигде), у самой кнопки была тишина, и
    /// человек считал, что «кнопка не работает». Порядок — как в ctaEnabled.
    /// Короткие переходные состояния (загрузка карточки, пересчёт акций) не
    /// пишем, чтобы строка не мигала.
    private var ctaHint: String? {
        if ctaEnabled || placing || cart.isEmpty { return nil }
        if cart.shopSlug != nil && shop == nil {
            return shopLoadError == nil ? nil : "Не удалось загрузить условия заведения — нажмите на сообщение вверху"
        }
        if shopPaused { return ShopPause.title(statusText: shop?.statusText, until: shop?.pauseUntil, untilTs: shop?.pauseUntilTs) }
        // П-27.1: причины из настроек заведения (сервер отказал бы на последнем
        // шаге) — первыми: иначе под кнопкой стояла бы подсказка про адрес.
        if fulfillmentNone { return "Заведение сейчас не принимает заказы через приложение" }
        if paymentNone { return "Заведение сейчас не принимает оплату через приложение" }
        if tableMissing { return "Укажите номер стола" }
        if noAddress {
            return selectedAddress == nil ? "Выберите или добавьте адрес доставки" : "Уточните точку адреса на карте"
        }
        if outOfZone { return "Доставка по этому адресу недоступна" }
        if belowMin {
            let minSum = Money.format(Money.parse(quote?.minOrder ?? 0))
            return "Минимальная сумма заказа: " + minSum
        }
        if quoteMissing {
            return quoteError == nil ? "Считаем стоимость доставки…" : "Не удалось рассчитать доставку — нажмите на строку с ошибкой выше"
        }
        if quoteStale { return "Пересчитываем стоимость доставки…" }
        if needTime && !preorderValid {
            if preorderDays.isEmpty { return "В ближайшие 7 дней заведение не работает" }
            return shopClosed ? "Заведение закрыто — выберите время предзаказа выше" : "Выберите время выше"
        }
        return nil
    }

    var body: some View { AnyView(rootScreenBody) }

    // Стирание типа корня (как в ProfileView, 4847301): глубокий тип View переполнял стек.
    @ViewBuilder private var rootScreenBody: some View {
        ZStack {
            (newOrderLook ? YMUi.screenBg : YMColor.bg).ignoresSafeArea()
            // AT-3: исход оформления неизвестен (обрыв связи, таймаут, 5xx,
            // выгрузка приложения). Раньше форма оставалась редактируемой, а
            // повтор тем же ключом возвращал СТАРЫЙ заказ — новые адрес, оплата и
            // время молча терялись. Теперь вместо формы — что именно ушло,
            // «Повторить» (тот же ключ и то же тело), «Проверить мои заказы» и
            // «Изменить заказ» с предупреждением.
            if let po = cart.pendingOrder, po.unknown {
                pendingPanel(po)
            } else {
                VStack(spacing: 0) {
                    if newOrderLook {
                        headerV2
                        scrollContentV2
                    } else {
                        header
                        scrollContent
                    }
                    bottomCTA
                }
            }
        }
        .navigationBarHidden(true)
        .background(
            Color.clear.alert("Заведение недоступно", isPresented: $shopBlockedAlert) {
                Button("На главную") { finishShopBlocked() }
            }
        )
        .alert("Изменить заказ?", isPresented: $askAbandon) {
            Button("Всё равно изменить", role: .destructive) {
                cart.abandonPendingOrder()
                errorText = nil
            }
            Button("Мои заказы") { onOpenOrders() }
            Button("Отмена", role: .cancel) { }
        } message: {
            Text("Прежний заказ мог уже создаться — сначала проверьте «Мои заказы». Если изменить заказ и оформить его снова, может получиться второй заказ.")
        }
        .sheet(isPresented: $showAddAddress, onDismiss: { Task { await loadAddresses() } }) {
            // Общая форма адреса (профиль и оформление): город заведения, точка, «основной».
            AddressFormView(mode: .create, cityName: addressFormCity, cityId: addressFormCityId,
                            cityHint: shopCityHint, pointRule: addressPointRule) { newAddr in
                addressSaved(newAddr, created: true)
            }
        }
        .sheet(item: $editingAddress, onDismiss: { Task { await loadAddresses() } }) { a in
            AddressFormView(mode: .edit(a), cityName: addressFormCity, cityId: addressFormCityId,
                            cityHint: nil, pointRule: addressPointRule) { upd in
                addressSaved(upd, created: false)
            }
        }
        .task { await initialLoad() }
        // checkout №2: долгий фон (часы) — перечитываем условия. Раньше обработчик висел на
        // header старого вида, а новый (headerV2) его не имел — не срабатывало никогда.
        .onChange(of: scenePhase) { phase in
            if phase == .background { backgroundedAt = Date() }
            else if phase == .active { refreshAfterLongBackground() }
        }
        .onChange(of: net.online) { on in
            if on { reloadAfterReconnect() }
        }
        // checkout №10: пока нужно время — раз в минуту пересчитываем слоты, протухшее время снимаем.
        .task(id: needTime) { await preorderTicker() }
        // checkout №6 / stab №2–3: черновик полей — на диск при каждом изменении.
        .onChange(of: draftSnapshot) { s in saveDraft(s) }
        .onChange(of: fulfillment) { _ in errorText = nil; Task { await quoteDelivery() }; refreshPromo() }
        // Корзина перешла к другому заведению, пока оформление было открыто во
        // вкладке «Корзина» (ушли в каталог, «Очистить и начать новую»): раньше
        // здесь оставались сбор, способы получения, «открыто» и цена доставки
        // прежнего заведения.
        .onChange(of: cart.shopId) { _ in reloadForShop() }
        .onChange(of: session.token) { _ in resetForAccount() }
        // AT-3: неотвеченное оформление старше суток снимаем (корзина скажет, что проверить).
        .onAppear { cart.expireStalePending(); restoreDraft(); Track.checkoutStarted(items: cart.lines.count); sendCheckoutStartOnce() }
        // Один параметр в onChange: двухпараметрический вариант — iOS 17, цель 16.0.
        .onChange(of: cart.lines.count) { _ in refreshPromo() }
        .onChange(of: cart.total) { _ in
            refreshPromo()
            // Скидка кода считается от суммы корзины — перепроверяем тихо.
            if let c = appliedCode { Task { await applyCode(c, silent: true) } }
        }
        .onChange(of: spendPoints) { _ in refreshPromo() }
        // Сумма товаров по серверу (предпросмотр, сверка цен) сменилась — скидка кода и
        // минимум заказа по коду считаются от неё: перепроверяем, иначе итог расходился
        // с заказом, а 409 promo_min_order приходил только на последнем шаге.
        .onChange(of: serverGoods) { _ in
            if let c = appliedCode, let base = codeBase, base != subtotal {
                Task { await applyCode(c, silent: true) }
            }
        }
        // AT-2: состав корзины сменился (без учёта цен) — пометка прошлой сверки к нему не относится.
        .onChange(of: cart.lines.map { "\($0.key)x\($0.qty)" }.joined(separator: ";")) { comp in
            if let done = pricesCheckedFor, done != comp { priceNote = nil; pricesCheckedFor = nil }
            // Пометки «осталось N порций» относились к прежнему составу — их даст следующая сверка.
            if !lineIssues.isEmpty { lineIssues = [:] }
        }
        .onChange(of: selectedAddress?.id) { _ in refreshPromo() }
    }

    // MARK: - Header «‹ Оформление»

    private var header: some View {
        HStack(spacing: YMSpace.md) {
            Button(action: { Haptics.light(); onBack() }) {
                Image(systemName: "chevron.left")
                    .accessibilityLabel("Назад")
                    .ymIcon(18, weight: .semibold)
                    .foregroundStyle(YMColor.text)
                    .frame(width: 38, height: 38)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(YMColor.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
            // Пока заказ создаётся, назад нельзя: вернулся в корзину, поменял её, а
            // пришедший ответ очищал уже новую корзину и показывал «Заказ оформлен»
            // со старым составом.
            .disabled(placing)
            Text("Оформление")
                .ymFont(20, weight: .heavy)
                .foregroundStyle(YMColor.text)
            Spacer()
        }
        .padding(.horizontal, YMSpace.xl)
        .padding(.top, YMSpace.xs)
        .padding(.bottom, YMSpace.md)
        // Долгий фон (часы): перепроверка условий — обработчик scenePhase на rootScreenBody
        // (checkout №2), чтобы работал и в новом виде, и на панели «исход неизвестен».
    }

    /// Возврат после фона дольше 10 минут: заново условия заведения, доставка, код и сверка цен.
    private func refreshAfterLongBackground() {
        guard let since = backgroundedAt else { return }
        backgroundedAt = nil
        guard Date().timeIntervalSince(since) > 600, !placing, !cart.isEmpty else { return }
        pricesCheckedFor = nil
        Task { await reloadAfterLongBackground() }
        refreshPromo()
    }

    /// Сеть вернулась: перезапускаем только то, что осталось с ошибкой (карточка заведения, адреса, расчёт доставки).
    private func reloadAfterReconnect() {
        guard !placing, !cart.isEmpty else { return }
        let needShop: Bool = shop == nil && shopLoadError != nil
        let needAddresses: Bool = addresses.isEmpty && addressesError != nil
        let needQuote: Bool = quoteError != nil
        guard needShop || needAddresses || needQuote else { return }
        let slug: String? = cart.shopSlug
        Task { @MainActor in
            if needShop, let slug = slug {
                await loadShop(slug)
                applyShopMethods()
            }
            if needAddresses { await loadAddresses(andQuote: false) }
            await quoteDelivery()
        }
    }

    private func reloadAfterLongBackground() async {
        if let slug = cart.shopSlug { await loadShop(slug) }
        await quoteDelivery()
        if let c = appliedCode { await applyCode(c, silent: true) }
    }

    /// checkout №8 / stab №9: открытие экрана. Адреса и карточка заведения — параллельно
    /// (раньше цепочкой), доставка — один раз после обоих (раньше дважды подряд), акции —
    /// сразу: зависят только от корзины, а после расчёта доставки quoteDelivery пересчитает их сам.
    private func initialLoad() async {
        refreshPromo()
        let slug = cart.shopSlug
        async let addrs: Void = loadAddresses(andQuote: false)
        async let card: Void = loadShopIfAny(slug)
        await addrs
        await card
        // Если заведение не принимает выбранный по умолчанию способ (доставка/наличные) —
        // сразу переключаемся на доступный, а не ведём человека к отказу сервера.
        if slug != nil { await MainActor.run { applyShopMethods() } }
        // После карточки: только тогда известно, есть ли у заведения зоны (адрес без
        // координат у заведения без зон тоже считается).
        await quoteDelivery()
        await MainActor.run { applyPendingPromo() }
    }

    private func loadShopIfAny(_ slug: String?) async {
        guard let slug else { return }
        await loadShop(slug)
    }

    /// Способ получения и оплаты — из тех, что принимает заведение.
    private func applyShopMethods() {
        let fs = allowedFulfillment
        if !fs.contains(fulfillment), let first = fs.first { fulfillment = first }
        let ps = allowedPayments
        if !ps.contains(payment), let first = ps.first { payment = first }
    }

    /// checkout №10 (паритет с Android): пока нужно время, раз в минуту пересчитываем слоты;
    /// выбранного времени больше нет в графике — снимаем выбор (кнопка скажет «Выберите время»).
    private func preorderTicker() async {
        guard needTime else { return }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if Task.isCancelled { return }
            await MainActor.run {
                minuteTick &+= 1
                if let p = preorderAt, !PreorderSlots.contains(preorderDays, p) { preorderAt = nil }
            }
        }
    }

    // MARK: - Scroll content

    private var scrollContent: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                storeBanner
                    .padding(.bottom, YMSpace.md)

                if shop == nil, let e = shopLoadError, let slug = cart.shopSlug {
                    Button {
                        Task {
                            await loadShop(slug)
                            await MainActor.run {
                                let fs = allowedFulfillment
                                if !fs.contains(fulfillment), let first = fs.first { fulfillment = first }
                                let ps = allowedPayments
                                if !ps.contains(payment), let first = ps.first { payment = first }
                            }
                            await quoteDelivery()
                        }
                    } label: {
                        Text("Не удалось загрузить условия заведения: \(e). Нажмите, чтобы повторить")
                            .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.bottom, YMSpace.sm)
                }


                SectionKicker("Способ получения").padding(.top, YMSpace.xs).padding(.bottom, YMSpace.sm)
                YMSegmented(options: allowedFulfillment, selection: $fulfillment) { $0.title }

                if fulfillment == .dineIn {
                    tableField.padding(.top, YMSpace.md)
                }
                // Паритет с Android и сайтом: при самовывозе — где забирать.
                if fulfillment == .pickup {
                    pickupCard.padding(.top, YMSpace.md)
                }
                // «Когда» — как на сайте: как можно скорее или ко времени (день и
                // время в часы работы). Закрыто — только ко времени (предзаказ).
                if shopPaused {
                    ShopPauseBanner(title: ShopPause.title(statusText: shop?.statusText, until: shop?.pauseUntil, untilTs: shop?.pauseUntilTs),
                                    reason: ShopPause.reason(shop?.pauseReason))
                        .padding(.top, YMSpace.md)
                } else if shop != nil {
                    whenSection.padding(.top, YMSpace.md)
                }
                if fulfillment == .delivery {
                    addressSelector.padding(.top, YMSpace.md)
                    if quoteMissing {
                        Button {
                            Task { await quoteDelivery() }
                        } label: {
                            Text(quoteError == nil
                                 ? "Считаем стоимость доставки… Нажмите, чтобы повторить"
                                 : "Не удалось рассчитать доставку: \(quoteError!). Нажмите, чтобы повторить")
                                .font(YMFont.caption)
                                .foregroundStyle(quoteError == nil ? YMColor.muted : YMColor.statusCancel)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, YMSpace.sm)
                    }
                    if outOfZone {
                        Text(quote?.reason?.isEmpty == false ? quote!.reason! : "Доставка по этому адресу недоступна")
                            .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, YMSpace.sm)
                    }
                    // Адрес выбран, но без координат, а зона считается по ним: кнопка
                    // была серой без единого слова — человек не понимал, что не так.
                    // Только после карточки заведения: без неё неизвестно, есть ли зоны.
                    if selectedAddress != nil && noAddress && (shop != nil || cart.shopSlug == nil) {
                        Text("У этого адреса нет точки на карте — зону доставки не определить. Нажмите «…» у адреса → «Изменить» и уточните точку на карте.")
                            .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, YMSpace.sm)
                    }
                }

                SectionKicker("Ваш заказ").padding(.top, YMSpace.lg).padding(.bottom, YMSpace.md)
                VStack(spacing: YMSpace.md) {
                    ForEach(cart.lines) { line in
                        VStack(alignment: .leading, spacing: YMSpace.xs) {
                            CheckoutRow(line: line, lines: cart.lines)
                            lineIssueNote(line.key)
                            DishCommentField(text: Binding(
                                get: { dishComments[line.key] ?? "" },
                                set: { dishComments[line.key] = $0 }
                            ), lineKey: line.key, focus: $field, shopMode: shop?.mode, itemType: line.itemType)
                            if shop?.mode != "service" {
                                ItemSubstitutionMenu(value: Binding(
                                    get: { itemSubst[line.key] },
                                    set: { itemSubst[line.key] = $0 }
                                ))
                            }
                        }
                    }
                    // O1: подсказки опта — только по свежему пересчёту ровно этого состава.
                    if !promoPending, promoFor == cartSig, let hs = promo?.wholesaleHints, !hs.isEmpty {
                        WholesaleHintsView(hints: hs)
                    }
                }

                // П-72 п.4: что делать, если товара не окажется (услуги — без замен).
                if shop?.mode != "service" {
                    SectionKicker("Если товара нет").padding(.top, YMSpace.lg).padding(.bottom, YMSpace.sm)
                    SubstitutionPickerBlock()
                    if fulfillment == .delivery {
                        SectionKicker("Чаевые курьеру").padding(.top, YMSpace.lg).padding(.bottom, YMSpace.sm)
                        TipPickerBlock(choice: $tipChoice, custom: $tipCustom, invalid: tipInvalid, focus: $field)
                        DoorRecipientBlock(leave: $leaveAtDoor, name: $recipientName, phone: $recipientPhone,
                                           phoneInvalid: recipientInvalid, focus: $field)
                            .padding(.top, YMSpace.sm)
                    }
                }

                SectionKicker("Оплата").padding(.top, YMSpace.lg).padding(.bottom, YMSpace.sm)
                YMSegmented(options: allowedPayments, selection: $payment) { $0.title }
                // Как на сайте: при СБП — как будет проходить оплата; при
                // наличных — «Сдача с» (cart.php / checkout.js).
                if payment == .sbp {
                    Text("После подтверждения заказа продавец пришлёт QR-код для оплаты по СБП.")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, YMSpace.sm)
                }
                if payment == .cash {
                    changeField.padding(.top, YMSpace.md)
                }

                commentField.padding(.top, YMSpace.lg)

                promoCodeField.padding(.top, YMSpace.md)

                promoCard

                totalsCard.padding(.top, YMSpace.lg)
                PromoHintCardsView(hints: freshPromoHints, newLook: false).padding(.top, YMSpace.md)

                // Ошибка оформления теперь над кнопкой (bottomCTA): в самом низу
                // прокрутки её не было видно — нажал «Оформить», и ничего.
                Color.clear.frame(height: YMSpace.lg)
            }
            .ymReadableWidth()
            .padding(.horizontal, YMSpace.xl)
        }
        // Клавиатура убирается жестом прокрутки (как в корзине).
        .scrollDismissesKeyboard(.interactively)
    }

    private var storeBanner: some View {
        HStack(spacing: YMSpace.md) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous).fill(YMColor.surface2)
                Text(monogram).ymFont(17, weight: .heavy).foregroundStyle(YMColor.accent)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(cart.shopName ?? "Магазин").ymFont(14.5, weight: .bold).foregroundStyle(YMColor.text)
                // cart.count — число штук, а не позиций: одна позиция ×3 читалась
                // как «3 поз.». Слово то же, что в корзине.
                Text("В заказе \(cart.count) \(ruItemsWord(cart.count))").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(YMColor.hairline, lineWidth: 1))
    }

    private var monogram: String {
        let s = (cart.shopName ?? "").trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? "•" : String(s.prefix(1)).uppercased()
    }

    // MARK: - Выбор сохранённого адреса (радио-строки) + «＋ Добавить новый адрес»

    private var addressSelectorContent: some View {
        VStack(spacing: YMSpace.xs) {
            if addresses.isEmpty, let e = addressesError {
                // Сбой сети — не «нет адресов»: иначе человек заводил адрес заново.
                Button { Task { await loadAddresses() } } label: {
                    Text("Не удалось загрузить адреса: \(e). Нажмите, чтобы повторить")
                        .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 10)
                }
                .buttonStyle(.plain)
            } else if addresses.isEmpty {
                Text("Нет сохранённых адресов")
                    .font(YMFont.subhead).foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 10)
            } else {
                ForEach(addresses) { a in
                    addressLine(a)
                }
            }
            if let e = addressActionError {
                Text(e)
                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 2)
            }
            // П-92 №3: корзина из заведения другого города — новый адрес только там.
            if let h = shopCityHint {
                Text(h)
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 2)
            }

            // ＋ Добавить новый адрес. П-25 №6: сервер хранит не больше 50 —
            // на пределе кнопку не показываем, а говорим почему.
            if addresses.count >= 50 {
                Text("Сохранено 50 адресов — это максимум. Удалите ненужный в профиле, чтобы добавить новый.")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 8)
            } else {
                Button(action: { Haptics.light(); showAddAddress = true }) {
                    HStack(spacing: YMSpace.sm) {
                        Text("＋").ymFont(17, weight: .bold).foregroundStyle(YMColor.accent)
                        Text("Добавить новый адрес")
                            .ymFont(14, weight: .semibold).foregroundStyle(YMColor.accent)
                        Spacer()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 12)
                }
                .buttonStyle(.plain)
            }

            // ETA доставки / минимум — только для выбранного адреса.
            // Ко времени / предзаказ: «30–45 мин» сбивало — заказ привезут к
            // выбранному времени, а не через столько минут.
            if !needTime, let q = quote, q.available, let tmin = q.timeMin, let tmax = q.timeMax, tmax > 0 {
                // «0–30» у зоны = «до 30 мин», равные границы — «~30 мин» (как на Android).
                Text(Self.etaText(tmin, tmax))
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 2)
            }
            if let hint = freeDeliveryHint {
                Text(hint)
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 2)
            }
            if belowMin, let q = quote {
                Text("Минимальная сумма заказа: \(Money.format(Money.parse(q.minOrder ?? 0)))")
                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 2)
            }
        }
    }

    private var addressSelector: some View {
        addressSelectorContent
            .padding(YMSpace.xs)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(YMColor.hairline, lineWidth: 1))
    }

    /// «30–45 мин»; нижняя граница 0 — «до 30 мин»; равные границы — «~30 мин».
    static func etaText(_ lo: Int, _ hi: Int) -> String {
        if lo <= 0 { return "до \(hi) мин" }
        if lo >= hi { return "~\(hi) мин" }
        return "\(lo)–\(hi) мин"
    }

    /// Строка адреса: выбор (радио) + меню «…» — «Изменить», «Сделать основным»
    /// (решение владельца №2). Меню — рядом с кнопкой выбора, а не внутри неё.
    private func addressLine(_ a: Address) -> some View {
        let isSel = selectedAddress?.id == a.id
        return HStack(spacing: 0) {
            Button(action: { Haptics.light(); selectAddress(a) }) {
                addressRow(a)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSel ? .isSelected : [])
            addressMenu(a)
        }
        .background(isSel ? YMColor.surface2 : Color.clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func addressRow(_ a: Address) -> some View {
        let isSel = selectedAddress?.id == a.id
        return HStack(spacing: YMSpace.md) {
            // radio-индикатор
            ZStack {
                Circle().strokeBorder(isSel ? YMColor.accent : YMColor.hairline, lineWidth: 2)
                if isSel { Circle().fill(YMColor.accent).frame(width: 10, height: 10) }
            }
            .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(a.label?.isEmpty == false ? a.label! : "Адрес")
                        .ymFont(15, weight: .semibold).foregroundStyle(YMColor.text)
                    if a.isDefaultBool {
                        Text("Основной").ymFont(11, weight: .bold).foregroundStyle(YMColor.accent)
                    }
                }
                Text(a.display.isEmpty ? "Адрес без деталей" : a.display)
                    .font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 10).padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func addressMenu(_ a: Address) -> some View {
        let title: String = a.label?.isEmpty == false ? (a.label ?? "Адрес") : "Адрес"
        return Menu {
            Button { editingAddress = a } label: { Label("Изменить", systemImage: "pencil") }
            if !a.isDefaultBool {
                Button { makeDefaultAddress(a) } label: { Label("Сделать основным", systemImage: "star") }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(YMColor.muted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Действия с адресом «\(title)»")
    }

    private func makeDefaultAddress(_ a: Address) {
        Haptics.light()
        addressActionError = nil
        let job: Task<Void, Never> = Task { @MainActor in
            do {
                try await AddressAPI.makeDefault(a.id)
                await loadAddresses(andQuote: false)
            } catch {
                addressActionError = (error as? LocalizedError)?.errorDescription ?? "Не удалось сделать адрес основным"
            }
        }
        _ = job
    }

    /// Форма адреса сохранила (создала или поправила) адрес: выбираем его и считаем
    /// доставку заново — точка могла смениться.
    private func addressSaved(_ a: Address, created: Bool) {
        addressActionError = nil
        if created || selectedAddress?.id == a.id {
            selectedAddress = a
            AddressCheckoutMemo.pick(a.id)
            quote = nil; quotedGoods = nil; quoteError = nil
            errorText = nil
            let job: Task<Void, Never> = Task { @MainActor in await loadAddresses(selectAfter: a) }
            _ = job
        } else {
            let job: Task<Void, Never> = Task { @MainActor in await loadAddresses(andQuote: false) }
            _ = job
        }
    }

    private var tableField: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: YMSpace.sm) {
                Image(systemName: "number").font(.system(size: 15))
                    .foregroundStyle(tableError == nil ? YMColor.muted : YMColor.statusCancel)
                // П-27.1: заведение требует номер стола — так и пишем в поле.
                TextField(shop?.dineInTableRequired == true ? "Номер стола (обязательно)" : "Номер стола", text: $tableNumber)
                    .focused($field, equals: .table)
                    .ymFont(13.5)
                    .foregroundStyle(YMColor.text)
                    .tint(YMColor.accent)
                    // Черновик пишет onChange(draftSnapshot); правка номера снимает «Стол не найден».
                    .onChange(of: tableNumber) { _ in if tableError != nil { tableError = nil } }
                    // П-25 №6: table_number сервер хранит до 20 знаков.
                    .ymMaxLength($tableNumber, 20)
            }
            .modifier(CheckoutFieldBox(v2: newOrderLook))
            // 422 bad_table: сервер не нашёл стол — подсказка у самого поля, введённое не стираем.
            if let te = tableError {
                Text(te).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Самовывоз: «Заберёте заказ в заведении» и адрес заведения (как Android).
    private var pickupCard: some View {
        HStack(alignment: .top, spacing: YMSpace.sm) {
            Image(systemName: "bag").font(.system(size: 15)).foregroundStyle(YMColor.muted)
            VStack(alignment: .leading, spacing: 2) {
                Text("Заберёте заказ в заведении")
                    .ymFont(13.5).foregroundStyle(YMColor.text)
                if let a = pickupAddress {
                    Text(a).font(YMFont.caption).foregroundStyle(YMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // П-27.1: пояснение продавца к самовывозу («вход со двора»…).
                if let c = shop?.pickupComment?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
                    Text(c).font(YMFont.caption).foregroundStyle(YMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(YMColor.hairline, lineWidth: 1))
    }

    private var pickupAddress: String? {
        // П-27.1: у самовывоза бывает свой адрес (точка выдачи); нет — адрес заведения.
        let own = (shop?.pickupAddress ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty { return own }
        let a = (shop?.address ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return a.isEmpty ? nil : a
    }

    /// «Сдача с» — необязательное поле для наличных (сервер хранит до 100 знаков).
    /// Только ASCII-цифры, не больше 7 (как на Android); арабские и прочие цифры не пропускаем.
    private static func asciiDigits7(_ s: String) -> String {
        String(s.unicodeScalars.filter { $0.value >= 48 && $0.value <= 57 }.prefix(7))
    }

    /// Мягкая подсказка: купюра меньше суммы заказа — заказ всё равно можно оформить.
    private var changeTooSmall: Bool {
        guard let v = Decimal(string: changeDigits), !changeDigits.isEmpty else { return false }
        return v < grandTotal
    }

    private var changeField: some View {
        VStack(alignment: .leading, spacing: 4) {
            changeFieldRow
            if changeTooSmall {
                Text("Меньше суммы заказа — курьер не сможет дать сдачу")
                    .ymFont(12).foregroundStyle(YMColor.muted)
            }
        }
    }

    private var changeFieldRow: some View {
        HStack(spacing: YMSpace.sm) {
            Image(systemName: "banknote").font(.system(size: 15)).foregroundStyle(YMColor.muted)
            TextField("Сдача с (сумма купюры, необязательно)", text: $changeFrom)
                .focused($field, equals: .change)
                .keyboardType(.numberPad)
                .ymFont(13.5)
                .foregroundStyle(YMColor.text)
                .tint(YMColor.accent)
                .onChange(of: changeFrom) { v in
                    let f = Self.asciiDigits7(v)
                    if f != v { changeFrom = f }
                }
        }
        .modifier(CheckoutFieldBox(v2: newOrderLook))
    }

    private var promoCodeField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: YMSpace.sm) {
                Image(systemName: "ticket").font(.system(size: 15)).foregroundStyle(YMColor.muted)
                TextField("Промокод", text: $promoInput)
                    .focused($field, equals: .promo)
                    .ymFont(13.5)
                    .foregroundStyle(YMColor.text)
                    .tint(YMColor.accent)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    // Применённый код правился в поле, а в заказ уходил прежний:
                    // на экране один код, в заказе другой. Сменить — через «Убрать».
                    .disabled(appliedCode != nil)
                    .submitLabel(.done)
                    .onSubmit {
                        if appliedCode == nil, !checkingCode, !promoInput.trimmingCharacters(in: .whitespaces).isEmpty {
                            Task { await applyCode(promoInput) }
                        }
                    }
                if appliedCode != nil {
                    Button("Убрать") {
                        appliedCode = nil; codeDiscount = 0; codeFree = false; codeMsg = nil; promoInput = ""
                        refreshPromo()
                    }
                    .ymFont(13.5, weight: .semibold)
                    .foregroundStyle(YMColor.muted)
                } else {
                    Button(checkingCode ? "…" : "Применить") {
                        Task { await applyCode(promoInput) }
                    }
                    .ymFont(13.5, weight: .semibold)
                    .foregroundStyle(YMColor.accent)
                    .disabled(checkingCode || promoInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .modifier(CheckoutFieldBox(v2: newOrderLook))
            if let m = codeMsg {
                Text(m).font(YMFont.caption)
                    .foregroundStyle(appliedCode != nil ? YMColor.accent : YMColor.statusCancel)
            }
            // Волна 2: личные коды (CART-/BACK-/BDAY-) чипами — тап применяет.
            PersonalPromoChips(applied: appliedCode, busy: checkingCode) { code in pickPersonalCode(code) }
        }
        // Промокод в черновик пишет onChange(draftSnapshot) на корне экрана.
    }

    private var commentField: some View {
        HStack(spacing: YMSpace.sm) {
            Image(systemName: "square.and.pencil").font(.system(size: 15)).foregroundStyle(YMColor.muted)
            TextField("Комментарий к заказу…", text: $comment, axis: .vertical)
                .focused($field, equals: .comment)
                .ymFont(13.5)
                .foregroundStyle(YMColor.text)
                .tint(YMColor.accent)
                // Комментарий в черновик (на диск) пишет onChange(draftSnapshot) на корне экрана.
                // П-25 №6: comment заказа сервер молча режет до 490 знаков.
                .ymMaxLength($comment, 490)
        }
        .modifier(CheckoutFieldBox(v2: newOrderLook, dashedOld: true))
    }

    // Акции, подарки и списание баллов — то, что посчитал сервер.
    // Карточки нет, если движок ничего не нашёл: экран остаётся прежним (и на
    // старом сервере без ручки предпросмотра — тоже).
    private var promoCard: some View { promoCardView(withPoints: true) }

    /// promo_hints — только по свежему пересчёту ровно этого состава (как подсказки опта).
    private var freshPromoHints: [PromoHint] {
        if !promoPending, promoFor == cartSig { return promo?.promoHints ?? [] }
        return []
    }

    /// withPoints == false — новый вид: переключатель баллов вынесен в карточку «Бонусы».
    @ViewBuilder
    private func promoCardView(withPoints: Bool) -> some View {
        let applied = promo?.applied ?? []
        let gifts = promo?.gifts ?? []
        if !applied.isEmpty || !gifts.isEmpty || (withPoints && pointsMax > 0) {
            VStack(alignment: .leading, spacing: 9) {
                if !applied.isEmpty {
                    Text("Акции").font(YMFont.headline).foregroundStyle(YMColor.text)
                    ForEach(applied) { a in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(a.name).ymFont(13.5).foregroundStyle(YMColor.text)
                                if let d = a.description, !d.isEmpty {
                                    Text(d).font(YMFont.caption).foregroundStyle(YMColor.muted)
                                }
                            }
                            Spacer(minLength: 8)
                            Text(promoBadge(a))
                                .ymFont(13.5, weight: .semibold)
                                .foregroundStyle(YMColor.accent)
                        }
                    }
                }
                if !gifts.isEmpty {
                    Text("Подарки").font(YMFont.headline).foregroundStyle(YMColor.text)
                    ForEach(gifts) { g in
                        HStack {
                            Text((g.name ?? "Подарок") + ((g.qty ?? 1) > 1 ? " ×\(fmtQty(g.qty ?? 1))" : ""))
                                .ymFont(13.5).foregroundStyle(YMColor.text)
                            Spacer()
                            Text("бесплатно").ymFont(13.5, weight: .semibold).foregroundStyle(YMColor.accent)
                        }
                    }
                }
                if withPoints && pointsMax > 0 {
                    Toggle(isOn: $spendPoints) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Оплатить баллами").ymFont(13.5).foregroundStyle(YMColor.text)
                            Text(spendPoints && pointsSpent > 0
                                 ? "Списываем \(Money.format(pointsSpent))"
                                 : "Доступно до \(Money.format(pointsMax))")
                                .font(YMFont.caption).foregroundStyle(YMColor.muted)
                        }
                    }
                    .tint(YMColor.accent)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(newOrderLook ? YMForm.cardPadding : YMSpace.lg)
            .background(newOrderLook ? YMUi.card : YMColor.surface,
                        in: RoundedRectangle(cornerRadius: newOrderLook ? YMForm.cardRadius : 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(newOrderLook ? Color.clear : YMColor.hairline, lineWidth: 1))
            .padding(.top, newOrderLook ? 0 : YMSpace.lg)
        }
    }

    private func promoBadge(_ a: AppliedPromo) -> String {
        if let d = a.discount, d > 0 { return "−" + Money.format(Money.parse(d)) }
        if a.freeDelivery == true { return "доставка бесплатно" }
        if let p = a.points, p > 0 {
            let v = Money.parse(p)
            return "+\(Money.formatPlain(v)) \(Money.pointsWord(v))"
        }
        return ""
    }

    // Итоги: Товары / Доставка / Сервисный сбор / Скидка / Баллы.
    private var totalsCard: some View {
        VStack(spacing: 9) {
            totalRow("Товары (\(cart.count))", Money.format(subtotal))
            if fulfillment == .delivery {
                totalRow("Доставка", deliveryLabel)
            }
            if serviceFee > 0 {
                totalRow("Сервисный сбор", Money.format(serviceFee))
            }
            if tipAmount > 0 {
                totalRow("Чаевые курьеру", Money.format(tipAmount))
            }
            if promoDiscount - (promo?.loyaltyDiscountValue ?? 0) > 0 {
                totalRow("Скидка по акции", "−" + Money.format(promoDiscount - (promo?.loyaltyDiscountValue ?? 0)), accent: true)
            }
            LoyaltySummaryRows(promo: promo)   // К-57: скидка по программе (уже в итоге) и «Вернётся баллами ≈»
            if codeOff > 0 {
                totalRow("Промокод", "−" + Money.format(codeOff), accent: true)
            }
            if pointsSpent > 0 {
                totalRow("Оплачено баллами", "−" + Money.format(pointsSpent), accent: true)
            }
            if pointsEarned > 0 {
                totalRow("Вернётся баллами", Money.format(pointsEarned), accent: true)
            }
        }
        .padding(YMSpace.lg)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(YMColor.hairline, lineWidth: 1))
    }

    private var deliveryLabel: String {
        // А719: «Бесплатно — Plus» / «Бесплатно по промокоду» — если сервер сказал, чем.
        if freeDelivery { return DeliveryFree.label(freeBy) ?? "бесплатно" }
        guard let q = quote else { return "уточняется" }
        if !q.available { return "недоступна" }
        return deliveryCost <= 0 ? "бесплатно" : Money.format(deliveryCost)
    }

    private func totalRow(_ label: String, _ value: String, accent: Bool = false) -> some View {
        HStack {
            Text(label).ymFont(13.5).foregroundStyle(accent ? YMColor.accent : YMColor.muted)
            Spacer()
            Text(value).ymFont(13.5, weight: .semibold)
                .foregroundStyle(accent ? YMColor.accent : YMColor.muted)
                .ymNumeric(value)
        }
    }

    // MARK: - Bottom CTA «Оформить заказ · СУММА»

    private static let whenOptions: [Bool] = [false, true]
    private static func whenTitle(_ byTime: Bool) -> String {
        byTime ? "Ко времени" : "Как можно скорее"
    }

    private var whenTitle: String {
        switch fulfillment {
        case .delivery: return "Когда доставить"
        case .dineIn: return "Когда придёте"
        default: return "Когда приготовить"
        }
    }

    private var whenSection: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            SectionKicker(whenTitle)
            if !shopClosed {
                YMSegmented(options: Self.whenOptions, selection: $byTime, title: Self.whenTitle)
            }
            if needTime {
                PreorderPickerView(statusText: shop?.statusText, days: preorderDays,
                                   selection: $preorderAt, closed: shopClosed)
            }
        }
    }

    private var ctaTitle: String {
        let sum = Money.format(grandTotal)
        if shopClosed { return "Оформить предзаказ · " + sum }
        return "Оформить заказ · " + sum
    }

    private var bottomCTA: some View {
        VStack(spacing: YMSpace.md) {
            // Клавиатура открыта — вместо панели «Итого / Оформить» узкая
            // полоса «Готово»: высокая панель поднималась над клавиатурой и
            // закрывала поле (комментарий, промокод, стол), а у многострочного
            // комментария нет клавиши, которая убирает клавиатуру.
            if field != nil {
                keyboardDoneRow
            } else if newOrderLook {
                ctaContentV2
            } else {
                ctaContent
            }
        }
        // Шторка входа — на нижней панели, а не на корне экрана: там уже висит
        // шторка нового адреса, а две .sheet на одной вьюхе SwiftUI путает.
        .sheet(isPresented: $showAuth) {
            NavigationStack {
                AuthView(onAuthed: { showAuth = false })
            }
            .environmentObject(Session.shared)
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.top, field == nil ? YMSpace.lg : YMSpace.sm)
        .padding(.bottom, field == nil ? YMSpace.xxl : YMSpace.sm)
        .background(
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(alignment: .top) { YMColor.hairline.frame(height: 1) }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    private var keyboardDoneRow: some View {
        HStack {
            Spacer()
            Button("Готово") { field = nil }
                .ymFont(15, weight: .semibold)
                .foregroundStyle(YMColor.accent)
        }
    }

    @ViewBuilder private var ctaContent: some View {
        HStack {
            Text("Итого").ymFont(13.5).foregroundStyle(YMColor.muted)
            Spacer()
            Text(Money.format(grandTotal)).ymFont(22, weight: .heavy).foregroundStyle(YMColor.text)
                .ymNumeric(grandTotal)
        }
        // AT-2: заметно, прямо над кнопкой — до нажатия «Оформить».
        if let n = priceNote {
            Text(n).ymFont(13.5, weight: .semibold).foregroundStyle(YMColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, YMSpace.md).padding(.vertical, YMSpace.sm)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(YMColor.accent.opacity(0.6), lineWidth: 1))
        }
        if let e = errorText {
            Text(e).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                // Круг Х: ошибка оформления объявляется VoiceOver (появление и смена текста).
                .onAppear { A11yAnnounce.post(e) }
                .onChange(of: errorText) { new in if let new { A11yAnnounce.post(new) } }
        }
        if !session.isLoggedIn && !placing {
            // Сессия истекла (или вышли из аккаунта в профиле), а оформление
            // открыто: войти отсюда, корзина и введённое остаются.
            Button(action: { Haptics.light(); showAuth = true }) {
                Text("Войти, чтобы оформить заказ")
            }
            .buttonStyle(YMPrimaryButtonStyle())
        } else {
            Button(action: placeOrder) {
                HStack(spacing: YMSpace.sm) {
                    if placing { ProgressView().tint(YMColor.onAccent) }
                    Text(placing ? "Оформляем…" : ctaTitle)
                }
            }
            .buttonStyle(YMPrimaryButtonStyle())
            .disabled(!ctaEnabled)
        }
        // Причина серой кнопки — прямо под ней (см. ctaHint).
        if session.isLoggedIn, errorText == nil, let hint = ctaHint {
            Text(hint).font(YMFont.caption).foregroundStyle(YMColor.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Новый вид (редизайн, этап 10; ТЗ 5.9). Только компоновка: данные и обработчики — прежние.

    private var headerV2: some View {
        HStack(spacing: YMSpace.md) {
            Button(action: { Haptics.light(); onBack() }) {
                Image(systemName: "chevron.left")
                    .accessibilityLabel("Назад")
                    .ymIcon(18, weight: .semibold)
                    .foregroundStyle(YMUi.text)
                    .frame(width: YMForm.closeButton, height: YMForm.closeButton)
                    .background(YMUi.card, in: Circle())
                    .contentShape(Circle().inset(by: -4))   // зона нажатия 44 pt
            }
            .buttonStyle(.plain)
            // Пока заказ создаётся, назад нельзя (как в прежнем виде).
            .disabled(placing)
            YMSegmented(options: allowedFulfillment, selection: $fulfillment) { $0.title }
                .background(YMUi.segmentBg, in: Capsule())
        }
        .padding(.horizontal, YMForm.screenPadding)
        .padding(.top, YMSpace.xs)
        .padding(.bottom, YMSpace.md)
    }

    /// Пояснения под адресом: пересчёт доставки, вне зоны, нет точки на карте.
    @ViewBuilder private var deliveryNotesV2: some View {
        if quoteMissing {
            Button {
                Task { await quoteDelivery() }
            } label: {
                Text(quoteError == nil
                     ? "Считаем стоимость доставки… Нажмите, чтобы повторить"
                     : "Не удалось рассчитать доставку: \(quoteError!). Нажмите, чтобы повторить")
                    .font(YMFont.caption)
                    .foregroundStyle(quoteError == nil ? YMColor.muted : YMColor.statusCancel)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        if outOfZone {
            Text(quote?.reason?.isEmpty == false ? quote!.reason! : "Доставка по этому адресу недоступна")
                .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if selectedAddress != nil && noAddress && (shop != nil || cart.shopSlug == nil) {
            Text("У этого адреса нет точки на карте — зону доставки не определить. Нажмите «…» у адреса → «Изменить» и уточните точку на карте.")
                .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var placeLinesV2: [String] {
        var out: [String] = ["В заказе \(cart.count) \(ruItemsWord(cart.count))"]
        if fulfillment == .pickup {
            if let a = pickupAddress { out.append(a) }
            if let c = shop?.pickupComment?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty { out.append(c) }
        }
        return out
    }

    private var sumBeforeV2: [CheckoutV2Row] {
        var r: [CheckoutV2Row] = [CheckoutV2Row(label: "Товары (\(cart.count))", value: Money.format(subtotal))]
        if fulfillment == .delivery { r.append(CheckoutV2Row(label: "Доставка", value: deliveryLabel)) }
        if serviceFee > 0 { r.append(CheckoutV2Row(label: "Сервисный сбор", value: Money.format(serviceFee))) }
        if tipAmount > 0 { r.append(CheckoutV2Row(label: "Чаевые курьеру", value: Money.format(tipAmount))) }
        let promoOnly = promoDiscount - (promo?.loyaltyDiscountValue ?? 0)
        if promoOnly > 0 {
            r.append(CheckoutV2Row(label: "Скидка по акции", value: "−" + Money.format(promoOnly), accent: true))
        }
        return r
    }

    private var sumAfterV2: [CheckoutV2Row] {
        var r: [CheckoutV2Row] = []
        if codeOff > 0 { r.append(CheckoutV2Row(label: "Промокод", value: "−" + Money.format(codeOff), accent: true)) }
        if pointsSpent > 0 { r.append(CheckoutV2Row(label: "Оплачено баллами", value: "−" + Money.format(pointsSpent), accent: true)) }
        if pointsEarned > 0 { r.append(CheckoutV2Row(label: "Вернётся баллами", value: Money.format(pointsEarned), accent: true)) }
        return r
    }

    private var scrollContentV2: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: YMForm.cardGap) {
                if shop == nil, let e = shopLoadError, let slug = cart.shopSlug {
                    Button {
                        Task {
                            await loadShop(slug)
                            await MainActor.run {
                                let fs = allowedFulfillment
                                if !fs.contains(fulfillment), let first = fs.first { fulfillment = first }
                                let ps = allowedPayments
                                if !ps.contains(payment), let first = ps.first { payment = first }
                            }
                            await quoteDelivery()
                        }
                    } label: {
                        Text("Не удалось загрузить условия заведения: \(e). Нажмите, чтобы повторить")
                            .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                // 1. Откуда / Куда (самовывоз — «Заберу здесь»; за столик — номер стола)
                CheckoutV2Card {
                    CheckoutV2PlaceRow(kicker: fulfillment == .pickup ? "Заберу здесь" : "Откуда",
                                       name: cart.shopName ?? "Магазин",
                                       lines: placeLinesV2,
                                       icon: fulfillment == .pickup ? "bag" : "storefront")
                    if fulfillment == .dineIn {
                        tableField
                    }
                    if fulfillment == .delivery {
                        Divider()
                        Text("Куда").ymText(YMText.caption).foregroundStyle(YMUi.textSecondary)
                        addressSelectorContent
                        deliveryNotesV2
                    }
                }

                // 2. Когда (пауза приёма — баннер, как раньше)
                if shopPaused {
                    ShopPauseBanner(title: ShopPause.title(statusText: shop?.statusText, until: shop?.pauseUntil, untilTs: shop?.pauseUntilTs),
                                    reason: ShopPause.reason(shop?.pauseReason))
                } else if shop != nil {
                    CheckoutV2WhenCard(title: whenTitle,
                                       closed: shopClosed,
                                       statusText: shop?.statusText,
                                       etaMax: (fulfillment == .delivery && quote?.available == true) ? quote?.timeMax : nil,
                                       days: allPreorderDaysV2,
                                       selectionValid: preorderValid,
                                       byTime: $byTime,
                                       preorderAt: $preorderAt)
                }

                // 3. Оплата (+ «Сдача с» для наличных, пояснение СБП)
                CheckoutV2PaymentCard(options: allowedPayments, selection: $payment, title: { $0.title }) {
                    if payment == .sbp {
                        Text("После подтверждения заказа продавец пришлёт QR-код для оплаты по СБП.")
                            .font(YMFont.caption).foregroundStyle(YMColor.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if payment == .cash {
                        changeField
                    }
                }

                // 4. Бонусы (тот же spendPoints; расчёт — сервер)
                if pointsMax > 0 {
                    CheckoutV2BonusCard(spend: $spendPoints,
                                        availableText: Money.format(pointsMax),
                                        spentText: (spendPoints && pointsSpent > 0) ? Money.format(pointsSpent) : nil)
                }

                // Состав заказа: позиции, комментарии к блюдам, подсказки опта
                CheckoutV2Card(title: "Ваш заказ") {
                    ForEach(cart.lines) { line in
                        VStack(alignment: .leading, spacing: YMSpace.xs) {
                            CheckoutRow(line: line, lines: cart.lines)
                            lineIssueNote(line.key)
                            DishCommentField(text: Binding(
                                get: { dishComments[line.key] ?? "" },
                                set: { dishComments[line.key] = $0 }
                            ), lineKey: line.key, focus: $field, shopMode: shop?.mode, itemType: line.itemType)
                            if shop?.mode != "service" {
                                ItemSubstitutionMenu(value: Binding(
                                    get: { itemSubst[line.key] },
                                    set: { itemSubst[line.key] = $0 }
                                ))
                            }
                        }
                    }
                    if !promoPending, promoFor == cartSig, let hs = promo?.wholesaleHints, !hs.isEmpty {
                        WholesaleHintsView(hints: hs)
                    }
                }

                // П-72 п.4: что делать, если товара не окажется (услуги — без замен).
                if shop?.mode != "service" {
                    SubstitutionPickerBlock()
                    if fulfillment == .delivery {
                        TipPickerBlock(choice: $tipChoice, custom: $tipCustom, invalid: tipInvalid, focus: $field)
                        DoorRecipientBlock(leave: $leaveAtDoor, name: $recipientName, phone: $recipientPhone,
                                           phoneInvalid: recipientInvalid, focus: $field)
                    }
                }

                CheckoutV2Card {
                    commentField
                }

                // Акции и подарки сервера (переключатель баллов — в «Бонусах»)
                promoCardView(withPoints: false)

                // 5. Сумма заказа + промокод
                CheckoutV2SumCard(before: sumBeforeV2, after: sumAfterV2, total: grandTotal) {
                    LoyaltySummaryRows(promo: promo)
                } promo: {
                    promoCodeField
                }
                PromoHintCardsView(hints: freshPromoHints, newLook: true)

                Color.clear.frame(height: YMSpace.lg)
            }
            .ymReadableWidth()
            .padding(.horizontal, YMForm.screenPadding)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    /// Дни для листа «Ко времени» в новом виде: независимо от needTime (preorderDays при byTime=false пуст).
    private var allPreorderDaysV2: [PreorderDay] {
        _ = minuteTick   // checkout №10: слоты листа — тоже по минутному тику
        return PreorderSlots.build(shop?.statusSchedule, tz: ShopTime.zone(shop?.timezone))
    }

    private var ctaTitleV2: String {
        let sum = Money.format(grandTotal)
        if shopClosed { return "Оформить предзаказ · " + sum }
        // checkout №9: онлайн-оплаты заказа нет (картой/СБП — при получении), «Оплатить»
        // обещало форму оплаты сейчас. Для всех способов — «Оформить заказ» (как старый вид).
        return "Оформить заказ · " + sum
    }

    @ViewBuilder private var ctaContentV2: some View {
        if let n = priceNote {
            Text(n).ymFont(13.5, weight: .semibold).foregroundStyle(YMColor.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, YMSpace.md).padding(.vertical, YMSpace.sm)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(YMColor.accent.opacity(0.6), lineWidth: 1))
        }
        if let e = errorText {
            Text(e).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !session.isLoggedIn && !placing {
            Button(action: { Haptics.light(); showAuth = true }) {
                Text("Войти, чтобы оформить заказ")
            }
            .buttonStyle(YMPrimaryButtonStyle())
        } else {
            Button(action: placeOrder) {
                if placing {
                    ProgressView().tint(YMColor.onAccent)
                } else {
                    Text(ctaTitleV2).ymNumeric(grandTotal)
                }
            }
            .buttonStyle(YMPrimaryButtonStyle())
            .disabled(!ctaEnabled)
            .accessibilityLabel(placing ? "Оформляем заказ" : ctaTitleV2)
        }
        // Причина серой кнопки — текстом под ней.
        if session.isLoggedIn, errorText == nil, let hint = ctaHint {
            Text(hint).font(YMFont.caption).foregroundStyle(YMColor.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Загрузка / расчёт

    // Загрузка списка адресов. selectAfter — если задан, выбрать именно его (после создания).
    /// andQuote: false — расчёт доставки сделает вызывающий (открытие экрана: один раз после карточки).
    private func loadAddresses(selectAfter: Address? = nil, andQuote: Bool = true) async {
        do {
            let list: [Address] = try await API.shared.list("api/v1/profile/addresses")
            await MainActor.run {
                addresses = list
                addressesError = nil
                if let want = selectAfter,
                   let match = list.first(where: { $0.id == want.id }) ?? list.max(by: { $0.id < $1.id }) {
                    selectedAddress = match
                } else if let cur = selectedAddress, let fresh = list.first(where: { $0.id == cur.id }) {
                    // Адрес поправили (здесь или в профиле): берём свежую версию; точка
                    // сменилась — прежняя цена доставки к нему не относится.
                    if fresh.lat != cur.lat || fresh.lng != cur.lng { quote = nil; quotedGoods = nil; quoteError = nil }
                    selectedAddress = fresh
                } else {
                    // Решение владельца №3: выбранный в этом запуске (пережил возврат в корзину),
                    // иначе адрес последнего заказа, иначе основной. Выбранный удалён — так же.
                    if selectedAddress != nil { quote = nil; quotedGoods = nil; quoteError = nil }
                    selectedAddress = AddressCheckoutMemo.preferred(in: list)
                        ?? list.first(where: { $0.isDefaultBool }) ?? list.first
                }
            }
            if andQuote { await quoteDelivery() }
        } catch is CancellationError {
        } catch {
            // Список не пришёл: показываем причину и «повторить», а не «Нет
            // сохранённых адресов». Уже загруженный список не трогаем.
            await MainActor.run { addressesError = error.localizedDescription }
        }
    }

    private func selectAddress(_ a: Address) {
        selectedAddress = a
        AddressCheckoutMemo.pick(a.id)   // выбор переживает возврат в корзину
        // Цена доставки прежнего адреса не должна висеть для нового: раньше,
        // пока считался новый адрес, можно было оформить заказ по старой цене,
        // а сервер брал цену своей зоны.
        quote = nil; quotedGoods = nil; quoteError = nil
        errorText = nil   // «Выберите адрес доставки» и прочее от прошлой попытки
        Task { await quoteDelivery() }
    }

    // Серверный расчёт доставки по координатам адреса. shop_id — из корзины.
    private func quoteDelivery() async {
        // checkout №3: каждый новый расчёт отменяет прошлый — ответ прежнего (по старой сумме
        // или адресу), пришедший позже, на экран не кладём.
        let token = await MainActor.run { () -> Int in
            quoteToken &+= 1
            return quoteToken
        }
        guard fulfillment == .delivery,
              let a = selectedAddress,
              let sid = cart.shopId else {
            await MainActor.run { quote = nil; quoteError = nil }
            return
        }
        // Без зон расчёт нужен ТЕМ ЖЕ порядком, даже без координат: иначе экран
        // показал бы доставку нулевой, а сервер добавил бы к заказу единый
        // тариф — человек заплатил бы больше, чем видел.
        let noZones = await MainActor.run { shopNoZones }
        guard a.hasGeo || noZones else {
            await MainActor.run { quote = nil; quoteError = nil }
            return
        }
        let la = a.lat ?? 0
        let lo = a.lng ?? 0
        let goods = await MainActor.run { goodsForQuote }
        await MainActor.run { quoteError = nil }
        do {
            let q: DeliveryQuote = try await API.shared.post(
                "api/v1/delivery/quote",
                body: QuoteBody(
                    shopId: sid, lat: la, lng: lo, subtotal: goods,
                    address: QuoteAddressBody(
                        value: a.display, city: a.city, street: a.street, house: a.house
                    )
                )
            )
            // Пока считали, могли выбрать другой адрес или самовывоз: опоздавший
            // ответ клал цену и зону прежнего адреса на новый.
            // И заведение корзины то же: ответ по прежнему заведению (корзину
            // сменили, пока шёл расчёт) мог прийти последним и лечь на новое.
            let current = await MainActor.run { quoteToken == token && selectedAddress?.id == a.id && fulfillment == .delivery && cart.shopId == sid }
            guard current else { return }
            // Пересчёт акций — ПОСЛЕ расчёта доставки: движок должен видеть её цену
            // (иначе акция «бесплатная доставка от N» не сработает).
            await MainActor.run { quote = q; quotedGoods = goods; quoteError = nil; refreshPromo() }
        } catch is CancellationError {
            // Экран ушёл (смена вкладки) — это не ошибка. Раньше под адресом
            // появлялось английское «The operation couldn’t be completed…».
        } catch {
            let current = await MainActor.run { quoteToken == token && selectedAddress?.id == a.id && fulfillment == .delivery && cart.shopId == sid }
            guard current else { return }
            await MainActor.run {
                quote = nil
                quoteError = error.localizedDescription
            }
        }
    }

    /// «Сдача с» — только цифры (вставка из буфера могла принести пробелы и «₽»).
    private var changeDigits: String { Self.asciiDigits7(changeFrom) }

    /// Как на сайте (checkout.js): «Добавьте на N ₽ до бесплатной доставки»,
    /// когда доставка платная, а у зоны/тарифа есть порог free_from (он в расчёте
    /// доставки). Сравниваем с оплачиваемой суммой товаров — так считает сервер.
    private var freeDeliveryHint: String? {
        guard fulfillment == .delivery, !freeDelivery, let q = quote, q.available else { return nil }
        let price = Money.parse(q.deliveryPrice ?? 0)
        let from = Money.parse(q.freeFrom ?? 0)
        let goods = quotedGoods ?? goodsForQuote
        guard price > 0, from > 0, goods < from else { return nil }
        return "Добавьте на " + Money.format(from - goods) + " до бесплатной доставки"
    }

    /// Что клиент платит за товары: корзина минус скидка и баллы (не меньше 0).
    private var goodsForQuote: Decimal {
        // AT-2: от той же суммы товаров, что и итог (серверной, если она есть):
        // «бесплатно от» и минимум сервер считает по своим ценам.
        // Круг Ч: скидка акции+кода ограничена суммой товаров (как на сервере).
        let discountAll = Swift.min(Swift.max(0, promoDiscount + codeOff), Swift.max(0, subtotal))
        let paid = subtotal - discountAll - pointsSpent
        return Wholesale.round2(max(0, paid))
    }

    /// Адрес доставки объектом — его читают и панель продавца, и курьер.
    private func addressBody() -> OrderAddressBody? {
        guard let a = selectedAddress else { return nil }
        func clean(_ v: String?) -> String? {
            guard let v, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return v
        }
        return OrderAddressBody(
            label: clean(a.label) ?? "Адрес",
            city: clean(a.city), street: clean(a.street), house: clean(a.house),
            apartment: clean(a.apartment), entrance: clean(a.entrance),
            floor: clean(a.floor), intercom: clean(a.intercom),
            lat: a.lat, lng: a.lng
        )
    }

    // Полный адрес одной строкой — для экрана (в заказ уходит объект выше).
    private func composedAddress() -> String? {
        guard let a = selectedAddress else { return nil }
        var parts: [String] = []
        if let c = a.city, !c.isEmpty { parts.append(c) }
        if let st = a.street, !st.isEmpty {
            var line = st
            if let h = a.house, !h.isEmpty { line += ", д. \(h)" }
            parts.append(line)
        }
        if let ap = a.apartment, !ap.isEmpty { parts.append("кв. \(ap)") }
        if let en = a.entrance, !en.isEmpty { parts.append("подъезд \(en)") }
        if let fl = a.floor, !fl.isEmpty { parts.append("этаж \(fl)") }
        if let ic = a.intercom, !ic.isEmpty { parts.append("домофон \(ic)") }
        let s = parts.joined(separator: ", ")
        return s.isEmpty ? a.display : s
    }

    // MARK: - Создание заказа

    /// Часть оплаты баллами — списание: сначала Face ID / Touch ID / код-пароль (отмена — ничего не списываем).
    private func placeOrder() {
        // checkout №10: кнопка выглядела активной (экран не перерисовался), а нажатие молча
        // ничего не делало — теперь называем причину над кнопкой.
        guard ctaEnabled else { explainDisabledTap(); return }
        guard spendPoints, pointsSpent > 0, PayConfirm.isRequired else {
            performPlaceOrder()
            return
        }
        Task {
            let ok = await PayConfirm.confirm(reason: "Подтвердите оплату части заказа баллами")
            if ok { performPlaceOrder() }
        }
    }

    /// Нажатие при неактивной кнопке: причина текстом (ctaHint), а не тишина.
    private func explainDisabledTap() {
        if placing || cart.isEmpty { return }
        errorText = ctaHint ?? "Подождите — пересчитываем заказ"
    }

    private func performPlaceOrder() {
        guard ctaEnabled else { explainDisabledTap(); return }
        guard let shopId = cart.shopId, !cart.isEmpty else { return }
        if fulfillment == .delivery {
            if selectedAddress == nil { errorText = "Выберите адрес доставки"; return }
            if let q = quote, !q.available { errorText = q.reason ?? "Доставка по этому адресу недоступна"; return }
            if let q = quote, q.belowMin == true {
                errorText = "Минимальная сумма заказа: \(Money.format(Money.parse(q.minOrder ?? 0)))"; return
            }
        }
        Haptics.medium()

        let items = cart.lines.map {
            OrderItemBody(productId: $0.productId, qty: $0.qty,
                          modifiers: $0.modifierIds.isEmpty ? nil : $0.modifierIds,
                          comment: dishCommentWire($0.key),
                          substitution: shop?.mode != "service" ? ItemSubstitution.wire(itemSubst[$0.key]) : nil)
        }
        let dp = fulfillment == .delivery ? NSDecimalNumber(decimal: deliveryCost).doubleValue : nil
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = OrderBody(
            shopId: shopId, items: items,
            deliveryType: fulfillment.apiValue,
            paymentType: payment.apiValue,   // "cash" | "card_courier" («Картой» — курьеру/на месте)
            address: fulfillment == .delivery ? addressBody() : nil,
            comment: trimmed.isEmpty ? nil : trimmed,
            deliveryPrice: dp,
            lat: fulfillment == .delivery ? selectedAddress?.lat : nil,
            lng: fulfillment == .delivery ? selectedAddress?.lng : nil,
            // checkout №7 (как Android): без пришедшего предпросмотра баллы не списываем — иначе
            // сервер списал бы их мимо Face ID (проверка в placeOrder смотрит на pointsSpent > 0).
            spendPointsAll: spendPoints && pointsSpent > 0,
            // Ключ живёт в корзине, а не в экране: после таймаута человек
            // возвращался в корзину и снова в оформление — новый экран слал
            // новый ключ, и создавался второй заказ.
            idempotencyKey: cart.checkoutKey,
            tableNumber: fulfillment == .dineIn && !tableNumber.trimmingCharacters(in: .whitespaces).isEmpty
                ? String(tableNumber.trimmingCharacters(in: .whitespaces).prefix(20)) : nil,
            promoCode: appliedCode,
            preorderAt: needTime ? preorderAt : nil,
            // Только для наличных и только непустое — как сайт (change_from || null).
            changeFrom: payment == .cash && !changeDigits.isEmpty ? changeDigits : nil,
            expectedSubtotal: expectedSubtotalWire,
            substitutionDefault: shop?.mode != "service" ? SubstitutionPickerBlock.current : nil,
            tip: tipShown ? TipLogic.wire(tipAmount) : nil,
            leaveAtDoor: (tipShown && leaveAtDoor) ? true : nil,
            recipientName: tipShown ? DoorLogic.nameWire(recipientName) : nil,
            recipientPhone: tipShown ? DoorLogic.phoneWire(recipientPhone) : nil,
            expectedTotal: expectedTotalWire
        )
        // П-72 п.3: повтор неотвеченного оформления общего заказа уйдёт на тот же адрес.
        if let gc = groupCode { GroupCheckoutMemo.set(gc, for: body.idempotencyKey) }

        // AT-3: тело и ключ — в корзину (на диск) ДО запроса; что ушло — для
        // экрана «исход неизвестен».
        guard let data = try? JSONEncoder().encode(body) else { errorText = "Не удалось подготовить заказ"; return }
        var summary: [String] = ["Получение: " + fulfillment.title]
        if fulfillment == .delivery, let a = composedAddress() { summary.append("Адрес: " + a) }
        let t = tableNumber.trimmingCharacters(in: .whitespaces)
        if fulfillment == .dineIn && !t.isEmpty { summary.append("Стол: " + String(t.prefix(20))) }
        if needTime, let p = preorderAt { summary.append("Ко времени: " + SuccessView.preorderText(p)) } else { summary.append("Как можно скорее") }
        let changeText = (payment == .cash && !changeDigits.isEmpty) ? ", сдача с \(Money.format(Money.parse(changeDigits)))" : ""
        summary.append("Оплата: " + payment.title + changeText)
        if let c = appliedCode { summary.append("Промокод: " + c) }
        if spendPoints && pointsSpent > 0 { summary.append("Часть оплатить баллами") }
        if tipShown, tipAmount > 0 { summary.append("Чаевые курьеру: " + Money.format(tipAmount)) }
        if tipShown { summary.append(contentsOf: DoorLogic.summary(leave: leaveAtDoor, name: recipientName, phone: recipientPhone)) }
        if !trimmed.isEmpty { summary.append("Комментарий: " + trimmed) }
        // Круг Т: как Android — выбор «Если товара нет» в сводке «исход неизвестен».
        if let sub = body.substitutionDefault { summary.append(Self.substitutionSummary(sub)) }
        cart.beginOrder(PendingOrder(
            body: data, key: body.idempotencyKey, lines: cart.lines, shopName: cart.shopName,
            summary: summary, shownTotal: Money.format(grandTotal),
            unknown: false, at: Date().timeIntervalSince1970,
            isService: shop.map { $0.mode == "service" }
        ))
        send(body, retry: false)
    }

    private static func substitutionSummary(_ v: String) -> String {
        let t: String
        switch v {
        case "similar": t = "заменить похожим"
        case "call": t = "позвонить"
        default: t = "убрать из заказа"
        }
        return "Если товара нет: \(t)"
    }

    /// checkout №4: «Осталось 2 порции» / «Нет в наличии…» под позицией (по последней сверке строк).
    @ViewBuilder
    private func lineIssueNote(_ lineKey: String) -> some View {
        if let t = lineIssues[lineKey] {
            Text(t).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Комментарий к блюду для тела заказа: обрезан до 200, пусто — nil.
    private func dishCommentWire(_ lineKey: String) -> String? {
        let t = (dishComments[lineKey] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(DishCommentField.maxLength))
    }

    /// Повтор неотвеченного оформления: то же тело, тот же ключ.
    private func retryPending() {
        guard !placing, let po = cart.pendingOrder else { return }
        guard session.isLoggedIn else { showAuth = true; return }
        guard let body = try? JSONDecoder().decode(OrderBody.self, from: po.body) else {
            errorText = "Не удалось повторить — проверьте «Мои заказы»"
            return
        }
        Haptics.medium()
        send(body, retry: true)
    }

    /// Признак услуги для Live Activity: у повтора — из записи неотвеченного оформления (карточка
    /// могла ещё не загрузиться); записи прежней версии и нет карточки — не знаем, активность не запускаем.
    private func serviceFlagForSend(retry: Bool) -> Bool {
        if retry, let known = cart.pendingOrder?.isService { return known }
        if let s = shop { return s.mode == "service" }
        return retry
    }

    /// Live Activity на ответ: новый заказ — всегда; duplicate — только при свежей записи (до 15 мин) этого ключа.
    private func shouldStartLiveActivity(result: OrderCreateResult, key: String) -> Bool {
        guard result.duplicate == true else { return true }
        guard let po = cart.pendingOrder, po.key == key else { return false }
        let age = Date().timeIntervalSince1970 - po.at
        return age >= 0 && age <= 15 * 60
    }

    /// Отправка заказа. Task не привязан к экрану: ответ доходит и после ухода.
    private func send(_ body: OrderBody, retry: Bool) {
        placing = true; errorText = nil
        let key = body.idempotencyKey
        let gcode = groupCode ?? GroupCheckoutMemo.code(for: key)
        let apiPath = gcode.map { "api/v1/group-carts/\($0)/checkout" } ?? "api/v1/orders"
        // stab №4: заблокировал телефон сразу после «Оформить» — iOS даёт дослать запрос.
        let bg = CheckoutBgTask(name: "order")
        // Решение владельца №3: адрес успешного заказа с доставкой — выбор по умолчанию в следующий раз.
        let usedAddressId: Int? = body.deliveryType == "delivery" ? selectedAddress?.id : nil
        let isServiceOrder: Bool = serviceFlagForSend(retry: retry)
        Task {
            do {
                let r: OrderCreateResult = try await API.shared.post(apiPath, body: body)
                await MainActor.run {
                    bg.end()
                    if let u = usedAddressId { AddressCheckoutMemo.rememberUsed(u) }
                    GroupCheckoutMemo.clear(key)
                    totalAckSent = nil; totalAckServer = nil
                    Haptics.success()
                    Track.orderCreated(id: r.resolvedId ?? 0)
                    // Первый оформленный заказ: самое понятное место спросить про уведомления (.denied не переспрашиваем).
                    Push.shared.requestAuthorization()
                    // Статус заказа на экране блокировки (Live Activity); без расширения — пустой ход.
                    // Повтор («уже оформлен») — только если запись неотвеченного заказа свежая (до 15 мин): иначе заказ
                    // могли уже доставить или отменить, и активность «Оформлен» повисла бы без обновлений.
                    if shouldStartLiveActivity(result: r, key: key) {
                        OrderLiveActivity.startAfterCheckout(result: r, shopName: cart.shopName,
                                                             deliveryType: body.deliveryType, isService: isServiceOrder)
                    }
                    // Корзину чистим, только если это ответ на СВОЮ запись (ключ совпал).
                    if cart.pendingOrder?.key == key {
                        CheckoutDraft.clear()
                        cart.clear()          // снимает и запись неотвеченного оформления
                    }
                    placing = false
                    // AT-3: и дубль — на экран успеха с номером: там пометка «уже был
                    // оформлен по прошлому нажатию». Алерт здесь терялся: пустая корзина
                    // снимала экран оформления (CartFlow), и человек видел пустую корзину.
                    onSuccess(r)
                }
            } catch {
                await MainActor.run {
                    bg.end()
                    Haptics.error()
                    // Общий заказ: 409 busy — первое оформление ещё держит замок и может создать заказ.
                    let groupBusy: Bool = gcode != nil && (error as? APIError)?.rejectStatus == 409
                        && (error as? APIError)?.errorCode == "busy"
                    let keep = groupBusy || Self.outcomeUnknown(error) || (retry && Self.beforeDupCheck(error))
                    if keep { cart.markOrderUnknown(key: key) } else { cart.dropPendingOrder(key: key); GroupCheckoutMemo.clear(key) }
                    errorText = groupBusy ? "Заказ ещё оформляется — подождите и нажмите «Повторить»" : error.localizedDescription
                    placing = false
                    let api = error as? APIError
                    if api?.isShopBlocked == true {
                        // П-112: заведение недоступно — без повторов, сообщение и очистка корзины.
                        shopBlockedHit()
                    } else if groupBusy {
                        // Исход неизвестен: перечитываем «Мои заказы» сами не нужно — повтор тем же ключом даст duplicate.
                    } else if api?.isOrderPriceChanged == true {
                        // А113: цены в магазине изменились — заказ НЕ создан (сервер
                        // проверяет сумму до записи). Текст сервера уже на экране;
                        // перечитываем пересчёт и цены строк заново, корзина
                        // обновится, итог и новая сумма уйдут при следующем нажатии.
                        // Ключ не трогаем: сервер его не занял.
                        pricesCheckedFor = nil
                        refreshPromo()
                    } else if api?.rejectStatus == 409 && api?.errorCode == ShopPause.errCode {
                        // 409 paused (сервер А719): заведение поставило приём на паузу, пока
                        // человек оформлял. Текст сервера («…не принимает заказы до 18:30») уже
                        // на экране, корзину не трогаем; карточка перечитывается — плашка
                        // и блок «Оформить».
                        if let slug = cart.shopSlug { Task { await loadShop(slug) } }
                    } else if api?.idempotencyCode == "idempotency_key_reused" {
                        // А113: тем же ключом уже оформлен заказ с другим составом.
                        // Текст сервера показан; следующий «Оформить» — с новым ключом,
                        // иначе каждое нажатие получало бы тот же отказ.
                        cart.renewCheckoutKey(ifCurrent: key)
                    } else {
                        // П-92 и checkout №1, №4, №5: новые коды и отказы без кода.
                        handleOrderReject(api, sentTotal: body.expectedTotal)
                    }
                }
            }
        }
    }

    /// П-112: показать «Заведение недоступно»; черновик и корзина чистятся по кнопке (пустая корзина закрыла бы экран раньше).
    private func shopBlockedHit() {
        errorText = nil
        shopBlockedAlert = true
    }

    /// П-112: корзина этого заведения и черновик заказа удаляются, возврат на главную.
    private func finishShopBlocked() {
        // Общий заказ живёт на отдельной корзине группы — личную не трогаем.
        // Круг Ч: черновик оформления этого заведения стираем и для общего заказа (как Android);
        // ключ группы (GroupCheckoutMemo) уже снят в catch. Временную корзину группы вернёт GroupCartView.restoreCartIfNeeded.
        CheckoutDraft.clear()
        if groupCode == nil {
            cart.clear()
        }
        onShopBlocked()
    }

    /// Отказ оформления, который не разобран выше (price_changed, paused, idempotency_key_reused).
    /// Текст сервера уже в errorText; здесь — что перечитать, чтобы повтор не дал тот же отказ.
    private func handleOrderReject(_ api: APIError?, sentTotal: String?) {
        guard let api else { return }
        let status = api.rejectStatus ?? 0
        let code = api.errorCode
        if status == 409 && code == "total_changed" {
            // checkout №1 (П-92): итог сервера разошёлся с показанным (акция кончилась, сменился
            // тариф доставки или сбор) — заказ НЕ создан. Как price_changed, плюс заново карточка
            // (сбор), доставка и код; новый итог уйдёт следующим нажатием.
            // Запоминаем пару «отправили / сервер» (expectedTotalWire — защита от зацикливания).
            let serverRaw = (api.rejectDetails?["total"] ?? "").trimmingCharacters(in: .whitespaces)
            if let sent = sentTotal, let was = Decimal(string: sent), let now = Decimal(string: serverRaw) {
                totalAckSent = sent
                totalAckServer = Money.wire(now)
                errorText = "Итог изменился: было \(Money.format(was)), стало \(Money.format(now)) — проверьте"
            }
            pricesCheckedFor = nil
            Task { await reloadAfterLongBackground() }
            refreshPromo()
        } else if code == "bad_table" {
            // П-92 (422 bad_table): такого стола нет. Номер не стираем — подсказка у поля и фокус в нём.
            let t = "Стол не найден — проверьте номер стола"
            errorText = t
            tableError = t
            if fulfillment == .dineIn { field = .table }
        } else if code == "min_order" {
            // П-92: меньше минимальной суммы (422 до скидок, 409 после скидок и баллов) — «Добавьте ещё на N ₽».
            errorText = CheckoutReject.minOrderText(minOrder: api.minOrderDetail, cartTotal: cart.total) ?? errorText
            pricesCheckedFor = nil
            refreshPromo()
        } else if code == "out_of_zone" {
            // П-92: адрес вне зоны. Адрес не стираем: пересчёт покажет «вне зоны», выбор — за человеком.
            errorText = "Адрес вне зоны доставки — выберите другой адрес или самовывоз"
            Task { await quoteDelivery() }
        } else if code == "address_required" {
            errorText = "Выберите адрес доставки"
            if addresses.isEmpty { showAddAddress = true }
        } else if code == "payment_unavailable" || code == "method_unavailable" {
            // П-92: способ оплаты / получения закрыли, пока экран был открыт — перечитываем карточку
            // и снимаем выбор, который заведение больше не принимает.
            let isPay = code == "payment_unavailable"
            errorText = isPay ? "Этот способ оплаты сейчас недоступен — выберите другой"
                              : "Этот способ получения сейчас недоступен — выберите другой"
            if let slug = cart.shopSlug { Task { await reloadMethods(slug, payment: isPay) } }
        } else if code == "preorder_invalid" {
            // П-92: выбранное время не подходит — снимаем его, кнопка попросит выбрать другое.
            preorderAt = nil
            errorText = "Это время недоступно — выберите другое"
            if let slug = cart.shopSlug { Task { await loadShop(slug) } }
        } else if status == 409 && (code == "items_unavailable" || (code == nil && api.idempotencyCode == nil)) {
            // checkout №4: «Часть товаров закончилась» (сейчас без кода, П-92 — items_unavailable).
            // Перезапускаем пересчёт и сверку строк: под позициями появится, что закончилось
            // («Осталось 2 порции», «Нет в наличии»), а не тот же отказ по кругу.
            // П-92: product_ids / stock_left из details — «Осталось N» под этими позициями сразу.
            if code == "items_unavailable" { markUnavailable(api) }
            pricesCheckedFor = nil
            refreshPromo()
        } else if status == 409 && code == "mods_changed" {
            // Круг И (П-97 №7): добавки позиции изменились. Текст сервера уже на экране;
            // перечитываем корзину и пересчёт — в корзине появится «Убрать добавку».
            // Сервер шлёт одиночный product_id (не product_ids): название — из строки корзины, если в details его нет.
            var nm = (api.rejectDetails?["product_name"] ?? api.rejectDetails?["productName"] ?? "").trimmingCharacters(in: .whitespaces)
            if nm.isEmpty, let pid = Int(api.rejectDetails?["product_id"] ?? ""),
               let line = cart.lines.first(where: { $0.productId == pid }) {
                nm = line.name.trimmingCharacters(in: .whitespaces)
            }
            if !nm.isEmpty { errorText = "Состав позиции «\(nm)» изменился — часть добавок недоступна. Обновите корзину" }
            pricesCheckedFor = nil
            refreshPromo()
        } else if code == "shop_closed" || (status == 422 && code == nil) {
            // checkout №5: заведение закрылось, пока экран был открыт (422 «…оформите предзаказ»;
            // П-92 — shop_closed). Перечитываем карточку — экран сам переходит в предзаказ
            // («Оформить предзаказ», выбор времени).
            if let slug = cart.shopSlug { Task { await loadShop(slug) } }
        }
    }

    /// П-92: перечитать карточку заведения и сменить выбор, который оно больше не принимает.
    private func reloadMethods(_ slug: String, payment isPay: Bool) async {
        let rejectedPayment = payment
        let rejectedFulfillment = fulfillment
        await loadShop(slug)
        await MainActor.run {
            applyShopMethods()
            // Сервер мог отказать, хотя карточка ещё показывает способ: меняем, только если выбор всё ещё прежний.
            if isPay {
                if payment == rejectedPayment, let other = allowedPayments.first(where: { $0 != rejectedPayment }) { payment = other }
            } else if fulfillment == rejectedFulfillment, let other = allowedFulfillment.first(where: { $0 != rejectedFulfillment }) {
                fulfillment = other
            }
        }
    }

    /// П-92: items_unavailable — «Осталось N» / «Нет в наличии» под позициями из details.product_ids.
    private func markUnavailable(_ api: APIError) {
        let ids = Set(api.productIdsDetail)
        guard !ids.isEmpty else { return }
        let left = api.stockLeftDetail
        var issues: [String: String] = [:]
        for line in cart.lines where ids.contains(line.productId) {
            issues[line.key] = CheckoutReject.stockText(left[line.productId])
        }
        if !issues.isEmpty { lineIssues = issues }
    }

    /// AT-3: исход неизвестен — сервер мог создать заказ, но ответ не дошёл.
    fileprivate static func outcomeUnknown(_ e: Error) -> Bool {
        guard let a = e as? APIError else { return true }
        return a.isUnknownOutcome
    }
    /// Повтор неотвеченного: отказ, который сервер даёт ДО поиска заказа по ключу,
    /// ничего не говорит о прошлом заказе — запись не снимаем. Это вход (401),
    /// лимит запросов (429), «Магазин недоступен» (422, api_v1.php — проверка
    /// магазина стоит раньше поиска дубля) и повтор, который вовсе не ушёл (нет сети).
    fileprivate static func beforeDupCheck(_ e: Error) -> Bool {
        guard let a = e as? APIError else { return false }
        switch a {
        case .unauthorized, .guestNeedsLogin, .notConnected: return true
        case .rejected(let status, let message, _):
            // А719: машинный код shop_unavailable; текст — запасной путь для старого сервера.
            return status == 429 || (status == 422 && (a.errorCode == "shop_unavailable" || message == "Магазин недоступен"))
        default: return false
        }
    }

    // MARK: - AT-2: сверка цен строк с магазином

    /// Сумма предпросмотра разошлась с корзиной — цены в магазине поменялись.
    /// Перечитываем строки (POST /api/cart/validate: цена каждой строки по базе) и
    /// обновляем цены корзины; человеку — пометка «было / стало» над кнопкой.
    /// Один раз на состав корзины (без зацикливания при остаточной разнице).
    private func reconcilePrices(_ p: PromoPreview?) {
        guard let srv = p?.subtotal, srv > 0, cart.pendingOrder == nil, !cart.isEmpty,
              let sid = cart.shopId else { return }
        let local = cart.total
        let server = srv
        // Суммы равны, но сервер видит проблему в составе (не выбрана обязательная добавка,
        // добавки сняты) - сверку всё равно делаем, чтобы назвать причину до оформления.
        guard local != server || p?.cartHasIssues == true else { return }
        let sent = cart.lines
        let sig = sent.map { "\($0.key)x\($0.qty)" }.joined(separator: ";")
        guard pricesCheckedFor != sig else { return }
        pricesCheckedFor = sig
        pricesToken += 1
        let token = pricesToken
        pricesChecking = true
        priceNote = nil
        let body = CartValidateBody(shopId: sid, items: sent.map {
            PromoCartItem(productId: $0.productId, qty: $0.qty, modifiers: $0.modifierIds)
        })
        Task {
            let v: CartValidateResult? = try? await API.shared.post("api/cart/validate", body: body)
            await MainActor.run {
                // Флаг снимает только последняя сверка: старая не гасит идущую новую.
                if pricesToken == token { pricesChecking = false }
                // Корзину за это время поменяли — сверим по следующему пересчёту.
                guard cart.lines.map({ "\($0.key)x\($0.qty)" }).joined(separator: ";") == sig else {
                    pricesCheckedFor = nil
                    return
                }
                var prices: [String: ServerLinePrice] = [:]
                var gone: [String] = []
                var cut: [String] = []
                var need: [String] = []
                // checkout №4 (паритет с Android portions_left): пометка под самой позицией.
                var issues: [String: String] = [:]
                // Круг Д (catalog №2): удалённый продавцом товар сервер в ответ не кладёт — называем его сами.
                var layered = false
                if let allRows = v?.items { layered = CartModsDrop.layered(allRows) }
                for (i, line) in sent.enumerated() {
                    guard let row = v?.items?.first(where: { $0.row == i && $0.productId == line.productId }) else {
                        if layered {
                            gone.append(line.name)
                            issues[line.key] = "Товар больше не продаётся — уберите из заказа в корзине"
                        }
                        continue
                    }
                    if let t = CheckoutLineIssue.text(available: row.available, portionsLeft: row.portionsLeft, deleted: row.deleted) {
                        issues[line.key] = t
                    }
                    if row.available != true { gone.append(line.name); continue }
                    // Группа добавок стала обязательной: сервер такой заказ не примет.
                    if let mm = row.modsMissing, !mm.isEmpty { need.append("«\(mm)» для «\(line.name)»") }
                    // Набор добавок сервер урезал — цену такой строки не подменяем.
                    let mods = Set((row.modifiers ?? []).compactMap { $0.id })
                    guard mods == Set(line.modifierIds) else {
                        cut.append(line.name)
                        // Круг Д (catalog №1): называем добавку и куда идти (в корзине — «Убрать добавку»).
                        if let dn = CartModsDrop.note(line: line, row: row), case .modsGone(let msg, _, _, _) = dn {
                            issues[line.key] = "\(msg) — откройте корзину и нажмите «Убрать добавку»"
                        }
                        continue
                    }
                    guard let lp = row.linePrice else { continue }
                    prices[line.key] = ServerLinePrice(unit: lp, retail: row.retailLinePrice, wholesale: row.wholesale)
                }
                let changed = v != nil && cart.applyPrices(prices)
                let now = cart.total
                if v != nil { lineIssues = issues }
                // Причину называем точно: недоступная позиция или урезанные добавки —
                // это не «цены изменились».
                var parts: [String] = []
                if changed && now != local {
                    parts.append("Цены обновились: было \(Money.format(local)), стало \(Money.format(now))")
                }
                if !gone.isEmpty { parts.append("Часть товаров недоступна: " + gone.joined(separator: ", ")) }
                if !cut.isEmpty { parts.append("Часть добавок недоступна: " + cut.joined(separator: ", ")) }
                if !need.isEmpty { parts.append("Выберите добавку: " + need.joined(separator: ", ") + ". Откройте товар и добавьте его заново.") }
                if parts.isEmpty && local == server { return }
                if parts.isEmpty {
                    parts.append("Сумма товаров по данным магазина — \(Money.format(server)) (в корзине \(Money.format(local))). Итог посчитан по данным магазина.")
                }
                priceNote = parts.joined(separator: "\n")
            }
        }
    }

    // MARK: - AT-3: исход неизвестен

    private func pendingPanel(_ po: PendingOrder) -> some View {
        VStack(spacing: 0) {
            header
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: YMSpace.md) {
                    VStack(alignment: .leading, spacing: YMSpace.xs) {
                        Text(placing ? "Отправляем заказ повторно…" : "Не знаем, оформился ли заказ")
                            .font(YMFont.headline).foregroundStyle(YMColor.text)
                        Text("Ответ сервера не дошёл — заказ мог создаться. «Повторить» отправит тот же заказ: если он уже есть, сервер вернёт его, а второй не создаст. Пока исход неизвестен, изменить адрес, оплату, время, промокод или состав нельзя.")
                            .font(YMFont.caption).foregroundStyle(YMColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        if let e = errorText, !placing {
                            Text(e).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(YMSpace.lg)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(YMColor.statusCancel.opacity(0.55), lineWidth: 1))

                    VStack(alignment: .leading, spacing: YMSpace.xs) {
                        Text("Что отправлено" + (po.shopName.map { " · " + $0 } ?? ""))
                            .font(YMFont.headline).foregroundStyle(YMColor.text)
                        ForEach(po.lines) { l in
                            HStack(alignment: .top) {
                                Text("\(fmtQty(l.qty, l.unit)) · \(l.name)")
                                    .ymFont(13.5).foregroundStyle(YMColor.text)
                                Spacer(minLength: 8)
                                Text(Money.format(Wholesale.lineTotal(l, in: po.lines)))
                                    .ymFont(13.5, weight: .semibold).foregroundStyle(YMColor.text)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                        }
                        ForEach(Array(po.summary.enumerated()), id: \.offset) { _, line in
                            Text(line).font(YMFont.caption).foregroundStyle(YMColor.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !po.shownTotal.isEmpty {
                            Text("Итого на экране было: " + po.shownTotal)
                                .ymFont(13.5, weight: .semibold).foregroundStyle(YMColor.text)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(YMSpace.lg)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(YMColor.hairline, lineWidth: 1))

                    Button(action: retryPending) {
                        HStack(spacing: YMSpace.sm) {
                            if placing { ProgressView().tint(YMColor.onAccent) }
                            Text(placing ? "Отправляем…" : "Повторить")
                        }
                    }
                    .buttonStyle(YMPrimaryButtonStyle())
                    .disabled(placing)

                    Button(action: { Haptics.light(); onOpenOrders() }) {
                        Text("Проверить мои заказы")
                            .ymFont(15, weight: .semibold).foregroundStyle(YMColor.text)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(YMColor.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(placing)

                    Button(action: { askAbandon = true }) {
                        Text("Изменить заказ")
                            .ymFont(14, weight: .semibold).foregroundStyle(YMColor.statusCancel)
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.plain)
                    .disabled(placing)
                }
                .padding(.horizontal, YMSpace.xl)
                .padding(.bottom, YMSpace.xl)
            }
        }
        // Шторка входа: «Повторить» без входа (сессия истекла) ведёт сюда.
        .sheet(isPresented: $showAuth) {
            NavigationStack {
                AuthView(onAuthed: { showAuth = false })
            }
            .environmentObject(Session.shared)
        }
    }
}

// MARK: - Смена заведения / аккаунта, черновик полей

extension CheckoutView {
    /// Заведение в корзине сменилось: условия прежнего (сбор, способы, «открыто»,
    /// зона и цена доставки, акции) больше не действуют — грузим заново.
    fileprivate func reloadForShop() {
        shop = nil; shopLoadError = nil
        quote = nil; quotedGoods = nil; quoteError = nil
        promo = nil; spendPoints = false; errorText = nil
        tableNumber = ""; tableError = nil
        totalAckSent = nil; totalAckServer = nil   // итог сервера прежнего заведения к новому не относится
        // Комментарий («подъезд 3», «без лука») и комментарии к блюдам относились к
        // прежнему заведению — в заказ нового не переносим (паритет с Android).
        comment = ""; dishComments = [:]; itemSubst = [:]
        guard let slug = cart.shopSlug, session.isLoggedIn else { return }
        // Промокод прежнего заведения мог не действовать в новом — перепроверяем
        // тихо по новому shopId (не подошёл — applyCode сам его уберёт).
        if let c = appliedCode { Task { await applyCode(c, silent: true) } }
        Task {
            await loadShop(slug)
            await MainActor.run {
                let fs = allowedFulfillment
                if !fs.contains(fulfillment), let first = fs.first { fulfillment = first }
                let ps = allowedPayments
                if !ps.contains(payment), let first = ps.first { payment = first }
            }
            await quoteDelivery()
            await MainActor.run { refreshPromo() }
        }
    }

    /// Вход/выход при открытом оформлении. Адреса, выбранный адрес, баллы и
    /// расчёты принадлежат человеку — убираем их и после входа грузим заново:
    /// раньше вошедший следом видел (и мог выбрать) адреса прежнего.
    fileprivate func resetForAccount() {
        if appliedCode != nil { reapplyCode = appliedCode }
        if let id = selectedAddress?.id { reselectAddressId = id }
        // stab: «Оплатить баллами» был включён — после повторного входа включаем снова
        // (раньше гас, и человек оформлял без баллов, хотя включал их; Android держит).
        if spendPoints { reapplySpend = true }
        addresses = []; addressesError = nil; selectedAddress = nil
        quote = nil; quotedGoods = nil; quoteError = nil
        promo = nil; spendPoints = false; promoPending = false; promoTask?.cancel()
        appliedCode = nil; codeDiscount = 0; codeFree = false; codeMsg = nil
        guard session.isLoggedIn else { return }
        errorText = nil
        let code = reapplyCode
        reapplyCode = nil
        let keep = reselectAddressId
        reselectAddressId = nil
        if reapplySpend { spendPoints = true; reapplySpend = false }
        Task {
            await loadAddresses()
            if let keep {
                await MainActor.run {
                    if let a = addresses.first(where: { $0.id == keep }) { selectAddress(a) }
                }
            }
            let needShop = await MainActor.run { shop == nil ? cart.shopSlug : nil }
            if let slug = needShop { await loadShop(slug) }
            if let c = code { await applyCode(c) }
            await MainActor.run { refreshPromo() }
        }
    }

    /// Ушли в корзину поправить количество и вернулись (или iOS выгрузила приложение в
    /// фоне) — комментарий, стол, промокод, комментарии к блюдам, оплата, время, чаевые и
    /// получатель раньше пропадали: экран создаётся заново, черновик жил только в памяти.
    private func sendCheckoutStartOnce() {
        guard !checkoutStartSent else { return }
        checkoutStartSent = true
        Visits.checkoutStart(shopId: cart.shopId)
    }

    fileprivate func restoreDraft() {
        let d = CheckoutDraft.state
        guard let sid = d.shopId, sid == cart.shopId else { return }
        if comment.isEmpty { comment = d.comment ?? "" }
        if tableNumber.isEmpty { tableNumber = d.table ?? "" }
        if dishComments.isEmpty, let dc = d.dishComments {
            // Только для строк, которые есть в корзине сейчас.
            let keys = Set(cart.lines.map { $0.key })
            dishComments = dc.filter { keys.contains($0.key) }
        }
        if let raw = d.payment, let p = Payment.allCases.first(where: { $0.rawValue == raw }) { payment = p }
        draftByTime = d.byTime
        draftPreorderAt = d.preorderAt
        applyDraftTime()
        if let t = d.tipChoice { tipChoice = t }
        if tipCustom.isEmpty { tipCustom = d.tipCustom ?? "" }
        if let l = d.leaveAtDoor { leaveAtDoor = l }
        if recipientName.isEmpty { recipientName = d.recipientName ?? "" }
        if recipientPhone.isEmpty { recipientPhone = d.recipientPhone ?? "" }
        if appliedCode == nil, promoInput.isEmpty, let c = d.promo, !c.isEmpty {
            promoInput = c
            Task { await applyCode(c) }
        }
    }

    /// Время из черновика: после загрузки карточки; не подошло по графику или уже прошло — «Как можно скорее».
    fileprivate func applyDraftTime() {
        guard shop != nil, draftByTime != nil || draftPreorderAt != nil else { return }
        let b: Bool = draftByTime ?? false
        let p: String? = draftPreorderAt
        draftByTime = nil
        draftPreorderAt = nil
        guard preorderAt == nil, let p = p, b || shopClosed,
              PreorderSlots.contains(allPreorderDaysV2, p) else { return }
        byTime = b
        preorderAt = p
    }

    /// checkout №6 / stab №2–3: то, что сейчас на экране, — для черновика на диске.
    /// Одно сравнение вместо onChange на каждое поле.
    fileprivate var draftSnapshot: CheckoutDraftState {
        var s = CheckoutDraftState()
        s.shopId = cart.shopId
        s.comment = comment
        s.table = tableNumber
        s.promo = appliedCode
        s.dishComments = dishComments.filter { !$0.value.isEmpty }
        s.payment = payment.rawValue
        // Время из черновика ещё ждёт карточку заведения — не затираем его на диске пустым.
        s.byTime = draftByTime ?? byTime
        s.preorderAt = draftPreorderAt ?? preorderAt
        s.tipChoice = tipChoice
        s.tipCustom = tipCustom
        s.leaveAtDoor = leaveAtDoor
        s.recipientName = recipientName
        s.recipientPhone = recipientPhone
        return s
    }

    /// Пустая корзина (заказ оформлен, корзину очистили) — не пишем: черновик уже стёрт
    /// (CheckoutDraft.clear), и данные прошлого заказа не должны лечь на диск снова.
    fileprivate func saveDraft(_ s: CheckoutDraftState) {
        guard s.shopId != nil, !cart.isEmpty else { return }
        CheckoutDraft.state = s
    }
}

/// Черновик полей оформления на диске (checkout №6, stab №2–3). Все поля необязательные:
/// черновик прежней версии без нового поля читается, а не теряется целиком.
struct CheckoutDraftState: Codable, Equatable {
    var uid: Int?
    var shopId: Int?
    var comment: String?
    var table: String?
    var promo: String?
    /// Комментарии к блюдам по ключу строки корзины (К-56 К3).
    var dishComments: [String: String]?
    var payment: String?
    var byTime: Bool?
    var preorderAt: String?
    var tipChoice: String?
    var tipCustom: String?
    var leaveAtDoor: Bool?
    var recipientName: String?
    var recipientPhone: String?
    var savedAt: Double?
}

/// Черновик полей оформления. Раньше — только в памяти: iOS выгружала приложение в фоне,
/// и комментарий «подъезд 3, домофон 45» пропадал, заказ уходил без него (Android хранит
/// на диске). Теперь — UserDefaults, с id вошедшего: привязан к заведению корзины;
/// стирается после заказа, при выходе из аккаунта и при входе другого человека
/// (AuthLastUser.switchTo, Session.signOut, Cart — через clear()). Старше 3 суток не подставляем.
/// Прежний доступ (shopId/comment/table/promo) сохранён — им пользуется корзина.
enum CheckoutDraft {
    private static let storeKey = "checkout_draft_v1"
    private static let maxAge: Double = 3 * 24 * 3600
    private static var loaded: CheckoutDraftState?

    private static var currentUid: Int { UserDefaults.standard.integer(forKey: AuthLastUser.key) }

    static var state: CheckoutDraftState {
        get {
            if let s = loaded { return s }
            let s = read()
            loaded = s
            return s
        }
        set {
            var v = newValue
            v.uid = currentUid
            v.savedAt = Date().timeIntervalSince1970
            loaded = v
            if let data = try? JSONEncoder().encode(v) {
                UserDefaults.standard.set(data, forKey: storeKey)
            }
        }
    }

    private static func read() -> CheckoutDraftState {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let s = try? JSONDecoder().decode(CheckoutDraftState.self, from: data) else { return CheckoutDraftState() }
        // Черновик другого вошедшего или слишком старый — не подставляем.
        let me = currentUid
        if let u = s.uid, u != 0, me != 0, u != me { return CheckoutDraftState() }
        if let at = s.savedAt, Date().timeIntervalSince1970 - at > maxAge { return CheckoutDraftState() }
        return s
    }

    static var shopId: Int? {
        get { state.shopId }
        set {
            // Другое заведение («Очистить и начать новую» — Cart.clear черновик не стирает):
            // промокод, чаевые, оплата, время, стол и получатель прежнего не переносятся.
            if newValue != state.shopId {
                var fresh = CheckoutDraftState()
                fresh.shopId = newValue
                state = fresh
            }
        }
    }
    static var comment: String {
        get { state.comment ?? "" }
        set { state.comment = newValue }
    }
    static var table: String {
        get { state.table ?? "" }
        set { state.table = newValue }
    }
    static var promo: String? {
        get { state.promo }
        set { state.promo = newValue }
    }
    static func clear() {
        loaded = CheckoutDraftState()
        UserDefaults.standard.removeObject(forKey: storeKey)
    }
}

// Форма нового адреса и правки — общая с профилем: Features/Address/AddressFormView.swift.

// MARK: - Строка товара (read-only, без степпера — как в макете checkout)

private struct CheckoutRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let line: CartLine
    let lines: [CartLine]
    // Как Cart.total и сервер: каждая строка округляется до копейки отдельно,
    // иначе строка могла разойтись с итогом на 1 копейку (72,46 против 72,47).
    // O1: цена единицы — по формуле опта (qtyTotal по всем строкам товара).
    private var lineTotal: Decimal { Wholesale.lineTotal(line, in: lines) }

    var body: some View {
        HStack(spacing: YMSpace.md) {
            PhotoPlaceholder(url: API.thumbURL(line.photoThumb, line.photo), label: "ФОТО", radius: 14, tone: line.productId, fit: true, emptyNote: PhotoPlaceholder.noProductPhoto)
                .frame(width: 56, height: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.name).ymFont(14.5, weight: .bold).foregroundStyle(YMColor.text).lineLimit(dynamicTypeSize >= .xxLarge ? 3 : 1)
                let sub = subtitle
                if !sub.isEmpty {
                    Text(sub).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(dynamicTypeSize >= .xxLarge ? 2 : 1)
                }
                WholesaleBadge(line: line, lines: lines)
            }
            Spacer(minLength: YMSpace.sm)
            Text(quantityLabel).ymFont(13, weight: .bold).foregroundStyle(YMColor.muted)
            Text(Money.format(lineTotal)).ymFont(14.5, weight: .heavy).foregroundStyle(YMColor.text).fixedSize()
        }
    }

    private var subtitle: String {
        if !line.modsLabel.isEmpty { return line.modsLabel }
        if let u = line.unit, !u.isEmpty { return u }
        return ""
    }
    private var quantityLabel: String {
        line.isFractional ? fmtQty(line.qty, line.unit) : "× \(Int(line.qty.rounded()))"
    }
}

// MARK: - Предзаказ у закрытого заведения

/// День предзаказа: дата "YYYY-MM-DD", подпись и слоты "HH:MM".
struct PreorderDay: Identifiable, Hashable {
    let date: String
    let label: String
    let slots: [String]
    var id: String { date }
}

/// Слоты предзаказа по графику заведения. Сервер (ОТВЕТЫ-САЙТА п. 7 к П-24):
/// preorder_at = "YYYY-MM-DD HH:MM" по Москве, окно — до «сейчас + 7 суток»,
/// время сверяется с графиком (границы включительно), графика нет — часы не
/// проверяются. Слоты — как на сайте (/api/checkout/slots): шаг 30 минут от
/// времени открытия, слот целиком в часах работы, не раньше чем через 20 минут
/// от «сейчас»; время — стенные часы города заведения (П-68: `timezone` карточки,
/// preorder_at сервер читает в том же поясе; нет поля — Москва) независимо от
/// пояса телефона. Тот же выбор —
/// «Ко времени» у открытого заведения. Паритет с Android (Preorder.kt).
enum PreorderSlots {
    static let step = 30
    static let lead = 20
    static let dayCount = 7
    private static let weekdays: [String] = ["Вс", "Пн", "Вт", "Ср", "Чт", "Пт", "Сб"]
    private static let months: [String] = ["янв", "фев", "мар", "апр", "мая", "июн",
                                           "июл", "авг", "сен", "окт", "ноя", "дек"]

    /// "HH:MM[:SS]" → минуты от полуночи; мусор → nil.
    static func minutes(_ raw: String?) -> Int? {
        guard let s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        let parts = s.split(separator: ":")
        guard parts.count >= 2, let h = Int(parts[0]), let m = Int(parts[1]) else { return nil }
        guard (0...24).contains(h), (0...59).contains(m) else { return nil }
        return h * 60 + m
    }

    /// Отрезок работы: [start, end) в минутах этого дня, сетка слотов от base.
    struct Shift { let start: Int; let end: Int; let base: Int }

    /// Смены в день недели dow (0 = Вс … 6 = Сб). «Ночная» смена (18:00–02:00)
    /// даёт этому дню отрезок до полуночи, следующему — хвост. Графика нет совсем —
    /// весь день; день без часов — открыт.
    static func shifts(_ schedule: [ScheduleDay]?, dow: Int) -> [Shift] {
        var byDow: [Int: ScheduleDay] = [:]
        for d in schedule ?? [] {
            let k: Int = (((d.dow ?? 0) % 7) + 7) % 7
            byDow[k] = d
        }
        var anyHours = false
        for d in byDow.values where d.isClosed == true || minutes(d.open) != nil { anyHours = true }
        if !anyHours { return [Shift(start: 0, end: 1440, base: 0)] }
        var out: [Shift] = []
        if let p = byDow[(dow + 6) % 7], p.isClosed != true,
           let o = minutes(p.open), let c = minutes(p.close), c <= o, c > 0 {
            out.append(Shift(start: 0, end: c, base: o % step))
        }
        if let t = byDow[dow], t.isClosed != true {
            if let o = minutes(t.open), let c = minutes(t.close) {
                if c > o {
                    out.append(Shift(start: o, end: c, base: o))
                } else {
                    out.append(Shift(start: o, end: 1440 + c, base: o))   // через полночь
                }
            } else {
                out.append(Shift(start: 0, end: 1440, base: 0))          // день без часов — открыт
            }
        }
        return out
    }

    /// tz — пояс заведения: ShopTime.zone(detail.timezone).
    static func build(_ schedule: [ScheduleDay]?, tz: TimeZone = ShopTime.moscow,
                      now: Date = Date()) -> [PreorderDay] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let hm = cal.dateComponents([.hour, .minute], from: now)
        let nowMin: Int = (hm.hour ?? 0) * 60 + (hm.minute ?? 0)
        let earliest: Int = nowMin + lead
        var result: [PreorderDay] = []
        for d in 0..<dayCount {
            guard let day = cal.date(byAdding: .day, value: d, to: now) else { continue }
            let dc = cal.dateComponents([.year, .month, .day, .weekday], from: day)
            let dow: Int = (dc.weekday ?? 1) - 1               // Calendar: 1 = Вс
            let from: Int = d == 0 ? earliest : 0
            var mins = Set<Int>()
            for sh in shifts(schedule, dow: dow) {
                // Первый слот сетки смены — не раньше начала и не раньше «from».
                var t: Int = max(sh.start, from)
                let r: Int = (((t - sh.base) % step) + step) % step
                if r != 0 { t += step - r }
                while t + step <= sh.end && t < 1440 {
                    mins.insert(t)
                    t += step
                }
            }
            var slots: [String] = []
            for m in mins.sorted() { slots.append(String(format: "%02d:%02d", m / 60, m % 60)) }
            if slots.isEmpty { continue }
            let y: Int = dc.year ?? 0
            let mo: Int = dc.month ?? 1
            let dm: Int = dc.day ?? 1
            let label: String
            switch d {
            case 0: label = "Сегодня"
            case 1: label = "Завтра"
            default: label = weekdays[dow] + ", " + String(dm) + " " + months[max(0, min(11, mo - 1))]
            }
            result.append(PreorderDay(date: String(format: "%04d-%02d-%02d", y, mo, dm), label: label, slots: slots))
        }
        return result
    }

    /// "YYYY-MM-DD HH:MM" — то, что уходит в preorder_at.
    static func value(_ date: String, _ time: String) -> String { date + " " + time }

    static func contains(_ days: [PreorderDay], _ v: String) -> Bool {
        for d in days {
            for t in d.slots where value(d.date, t) == v { return true }
        }
        return false
    }
}

/// Выбор дня и времени предзаказа.
private struct PreorderPickerView: View {
    let statusText: String?
    let days: [PreorderDay]
    @Binding var selection: String?
    /// true — заведение закрыто: заголовок «Предзаказ» и причина.
    var closed: Bool = true

    private var currentDay: PreorderDay? {
        let selDate: String? = selection.map { String($0.prefix(10)) }
        if let d = days.first(where: { $0.date == selDate }) { return d }
        return days.first
    }

    private var intro: String {
        let st = (statusText ?? "").trimmingCharacters(in: .whitespaces)
        let head = st.isEmpty ? "Заведение сейчас закрыто" : st
        return head + ". Выберите день и время — в часы работы заведения."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            if closed {
                Text("Предзаказ").font(YMFont.headline).foregroundStyle(YMColor.text)
                Text(intro).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Выберите день и время — в часы работы заведения.")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            if days.isEmpty {
                Text("В ближайшие 7 дней свободного времени нет — заведение не работает.")
                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let day = currentDay {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: YMSpace.sm) {
                        ForEach(days) { d in
                            PreorderChip(title: d.label, selected: d.date == day.date) {
                                // Другой день — ставим его ближайшее время.
                                if d.date != day.date, let first = d.slots.first {
                                    selection = PreorderSlots.value(d.date, first)
                                }
                            }
                        }
                    }
                }
                FlexibleWrap(spacing: YMSpace.sm) {
                    ForEach(day.slots, id: \.self) { t in
                        PreorderChip(title: t, selected: selection == PreorderSlots.value(day.date, t)) {
                            selection = PreorderSlots.value(day.date, t)
                        }
                    }
                }
                if selection == nil {
                    Text("Выберите время, чтобы оформить заказ.")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
        }
        .padding(YMSpace.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(YMColor.hairline, lineWidth: 1))
    }
}

private struct PreorderChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button {
            Haptics.selection()
            action()
        } label: {
            Text(title)
                .font(.custom(YMFont.golosName(selected ? .semibold : .regular), fixedSize: 13.5))
                .foregroundStyle(selected ? YMColor.onAccent : YMColor.text)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(selected ? YMColor.accent : YMColor.surface2,
                            in: RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// O1: пометка «оптовая цена» и зачёркнутая розничная цена единицы (общая для корзины и оформления).
struct WholesaleBadge: View {
    let line: CartLine
    let lines: [CartLine]
    var body: some View {
        if Wholesale.isWholesale(line, in: lines) {
            HStack(spacing: 6) {
                Text(Wholesale.optLabel)
                    .ymFont(11.5, weight: .bold)
                    .foregroundStyle(YMColor.accent)
                let r = Wholesale.retailUnit(line)
                if r > Wholesale.lineUnit(line, in: lines) {
                    Text(Money.format(r))
                        .ymFont(11.5)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .strikethrough()
                        .foregroundStyle(YMColor.muted)
                }
            }
            .lineLimit(1)
        }
    }
}

/// O1: подсказка сервера «Добавьте ещё 1 кг — будет по 37 ₽/кг» с кнопкой (только near == true).
struct WholesaleHintsView: View {
    let hints: [WholesaleHint]
    @ObservedObject private var cart = Cart.shared

    private func addQty(_ h: WholesaleHint) -> Double {
        let pid = h.productId ?? 0
        let step = cart.lines.first(where: { $0.productId == pid && $0.modifierIds.isEmpty })?.step
            ?? cart.lines.first(where: { $0.productId == pid })?.step ?? 1
        return Wholesale.roundUp(h.addQty ?? 0, step: step)
    }

    /// Единица подсказки: от сервера, иначе из строки корзины (как на Android).
    private func unitOf(_ h: WholesaleHint) -> String? {
        if let u = h.unit?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty { return u }
        let pid = h.productId ?? 0
        return cart.lines.first(where: { $0.productId == pid && $0.modifierIds.isEmpty })?.unit
            ?? cart.lines.first(where: { $0.productId == pid })?.unit
    }

    var body: some View {
        let shown = hints.filter { h in h.near == true && h.productId != nil && cart.lines.contains(where: { l in l.productId == h.productId }) }
        if !shown.isEmpty {
            VStack(spacing: YMSpace.sm) {
                ForEach(shown) { h in
                    let add = addQty(h)
                    if add > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(Wholesale.hintText(add: add, price: h.price ?? 0, saving: h.saving ?? 0, unit: unitOf(h)))
                                .font(YMFont.caption).foregroundStyle(YMColor.text)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                Haptics.light()
                                _ = cart.addWholesale(productId: h.productId ?? 0, qty: add)
                            } label: {
                                Text(Wholesale.addButtonText(add: add, unit: unitOf(h)))
                                    .ymFont(13.5, weight: .bold)
                                    .foregroundStyle(YMColor.accent)
                            }
                            .buttonStyle(.plain)
                            .disabled(cart.pendingOrder != nil)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(YMSpace.md)
                        .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
            }
        }
    }
}
