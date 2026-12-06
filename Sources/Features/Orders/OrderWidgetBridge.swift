import Foundation
#if canImport(WidgetKit)
import WidgetKit
#endif
#if canImport(ActivityKit)
import ActivityKit
#endif

//  Данные для виджетов рабочего стола (расширение YumurtaWidgets). Пишем снимок
//  в App Group через YumurtaWidgetStore; без расширения запись никому не видна.

/// Общий запрос первой страницы заказов для Главной («Повторить заказ») и виджетов:
/// пока он идёт — второй вызов ждёт тот же; ответ 10 секунд считается свежим.
/// Раньше на холодном старте и при каждом возврате в приложение уходило по 2 одинаковых GET.
/// Экран «Заказы» им не пользуется: ему нужен всегда свежий список и текст ошибки.
@MainActor
enum OrdersFirstPageShared {
    private static var inFlight: Task<Page<Order>?, Never>?
    /// Токен, с которым ушёл идущий запрос: после выхода и входа другим аккаунтом к нему не присоединяемся.
    private static var inFlightToken: String?
    private static var cachedPage: Page<Order>?
    private static var cachedAt: Date?
    private static var cachedToken: String?

    /// fresh: true — мимо кэша и идущего запроса (push о смене статуса: ответ,
    /// запрошенный раньше, мог ещё нести старый статус).
    static func load(fresh: Bool = false) async -> Page<Order>? {
        let token = TokenStore.access
        if !fresh, let p = cachedPage, let at = cachedAt, cachedToken == token, Date().timeIntervalSince(at) < 10 { return p }
        if !fresh, let t = inFlight, inFlightToken == token { return await t.value }
        let t = Task { () -> Page<Order>? in
            let p: Page<Order>? = try? await API.shared.page("api/v1/orders")
            return p
        }
        inFlight = t
        inFlightToken = token
        let result = await t.value
        // Кэш пишет и inFlight снимает только текущий запрос: обычный запрос A, начатый до
        // push, мог вернуться ПОСЛЕ fresh-запроса B и затереть свежий статус старым на 10 с.
        if inFlight == t {
            inFlight = nil; inFlightToken = nil
            if let r = result { cachedPage = r; cachedAt = Date(); cachedToken = token }
        }
        return result
    }

    /// Экран «Заказы» уже получил первую страницу — кладём её в общий кэш (10 с),
    /// чтобы syncOnActive / Главная не слали второй такой же GET.
    static func store(_ page: Page<Order>, token: String?) {
        cachedPage = page; cachedAt = Date(); cachedToken = token
    }
}

/// Круг Ц: время последнего события по заказу (push, WebSocket) — потокобезопасно, зовётся из AppDelegate.
enum OrderFetchInvalidation {
    private static let lock = NSLock()
    private static var at = [Int: Date]()

    /// Пришло событие о смене заказа: кэш и идущие запросы, начатые ДО него, больше не отдаём.
    /// Время пишем всегда: две смены статуса подряд (оплата → авто-приём) не должны отдать первый статус из кэша;
    /// цена — иногда один лишний GET, когда одна смена пришла и push, и WebSocket.
    static func invalidate(_ id: Int) {
        lock.lock()
        defer { lock.unlock() }
        at[id] = Date()
    }

    static func since(_ id: Int) -> Date {
        lock.lock()
        defer { lock.unlock() }
        return at[id] ?? .distantPast
    }
}

/// Круг Ц: общий слой запросов заказа и трека. Одна смена статуса будила экран заказа, Live Activity,
/// WebSocket и push — каждый слал свой GET. Теперь запрос того же заказа, пока он идёт, делится;
/// ответ моложе 2 с переиспользуется — но только если запрос начат ПОСЛЕ последнего события
/// (OrderFetchInvalidation). fresh: true (после действия: отмена, оплата) — мимо кэша.
@MainActor
enum OrderFetchHub {
    private static var orderTask = [Int: (task: Task<OrderDetail?, Never>, start: Date)]()
    private static var trackTask = [Int: (task: Task<TrackData?, Never>, start: Date)]()
    private static var orderCache = [Int: (value: OrderDetail, start: Date, token: String?)]()
    private static var trackCache = [Int: (value: TrackData, start: Date, token: String?)]()
    private static let ttl: TimeInterval = 2

    /// Событие по заказу (push / WebSocket): запросы, начатые раньше, устарели.
    nonisolated static func invalidate(_ id: Int) { OrderFetchInvalidation.invalidate(id) }

    static func order(_ id: Int, fresh: Bool = false) async -> OrderDetail? {
        let token = TokenStore.access
        let inv = OrderFetchInvalidation.since(id)
        if !fresh {
            if let c = orderCache[id], c.token == token, c.start >= inv, Date().timeIntervalSince(c.start) < ttl { return c.value }
            if let t = orderTask[id], t.start >= inv { return await t.task.value }
        }
        let t = Task { () -> OrderDetail? in
            let o: OrderDetail? = try? await API.shared.get("api/v1/orders/\(id)")
            return o
        }
        let start = Date()
        orderTask[id] = (t, start)
        let r = await t.value
        if let cur = orderTask[id], cur.task == t {
            orderTask[id] = nil
            if let r { orderCache[id] = (r, start, token) }
        }
        return r
    }

    static func track(_ id: Int, fresh: Bool = false) async -> TrackData? {
        let token = TokenStore.access
        let inv = OrderFetchInvalidation.since(id)
        if !fresh {
            if let c = trackCache[id], c.token == token, c.start >= inv, Date().timeIntervalSince(c.start) < ttl { return c.value }
            if let t = trackTask[id], t.start >= inv { return await t.task.value }
        }
        let t = Task { () -> TrackData? in
            let d: TrackData? = try? await API.shared.get("api/v1/orders/\(id)/track")
            return d
        }
        let start = Date()
        trackTask[id] = (t, start)
        let r = await t.value
        if let cur = trackTask[id], cur.task == t {
            trackTask[id] = nil
            if let r { trackCache[id] = (r, start, token) }
        }
        return r
    }
}

enum OrderWidgetBridge {
    /// Круг Ц: есть ли у человека виджеты Yumurta (any) и виджет баллов (bonus), и активная Live Activity.
    /// Ошибка WidgetKit — считаем, что виджеты есть (лучше лишний запрос, чем устаревший виджет).
    private static func widgetPresence() async -> (any: Bool, bonus: Bool) {
        #if canImport(WidgetKit)
        return await withCheckedContinuation { (cont: CheckedContinuation<(any: Bool, bonus: Bool), Never>) in
            WidgetCenter.shared.getCurrentConfigurations { result in
                switch result {
                case .success(let list):
                    cont.resume(returning: (!list.isEmpty, list.contains { $0.kind.hasSuffix("bonuses") }))
                case .failure:
                    cont.resume(returning: (true, true))
                }
            }
        }
        #else
        return (false, false)
        #endif
    }

    private static func hasLiveActivity() -> Bool {
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) { return !Activity<OrderActivityAttributes>.activities.isEmpty }
        #endif
        return false
    }

    private static var lastBonusFetch: Date?
    private static let bonusLock = NSLock()
    private static var bonusInFlight = false
    /// Возврат в приложение: обновляем виджеты и Live Activity не чаще раза в минуту
    /// (шторка уведомлений, Face ID, переключение приложений дают .active много раз подряд).
    private static var lastActiveSync: Date?

    /// Список заказов загружен: самый свежий незавершённый — «Активный заказ»,
    /// самый свежий вообще — для «Повторить заказ».
    static func update(orders: [Order]) {
        let active = orders.first { OrderFlow.isActive($0.status) }
        let last = orders.first
        YumurtaWidgetStore.update { s in
            s.lastOrderId = last?.id
            s.lastShopName = last?.shopName
            if let a = active {
                s.orderId = a.id
                s.orderNumber = "№\(a.dailyNumber ?? a.id)"
                s.shopName = a.shopName
                let title = (a.statusTitle ?? "").trimmingCharacters(in: .whitespaces)
                let step = OrderLiveActivity.step(for: a.status)
                s.statusText = title.isEmpty ? OrderLiveActivity.fallbackTitle(status: a.status, step: step, isPickup: a.deliveryType == "pickup") : title
                s.step = step.rawValue
            } else {
                s.orderId = nil
                s.orderNumber = nil
                s.shopName = nil
                s.statusText = nil
                s.step = nil
                s.etaMinutes = nil
            }
        }
    }

    /// Приложение стало активным: виджеты и Live Activity берут свежие данные.
    /// Не вошли в аккаунт — ничего не делаем.
    static func syncOnActive() async {
        guard Session.shared.isLoggedIn else { return }
        if let t = lastActiveSync, Date().timeIntervalSince(t) < 60 { return }
        lastActiveSync = Date()
        OrderLiveActivity.refreshAll()
        // Круг Ц: ни виджетов, ни Live Activity — снимок никто не покажет, запросы не шлём (как Android WidgetSync.refreshIfNeeded).
        let presence = await widgetPresence()
        let live = hasLiveActivity()
        guard presence.any || live else { return }
        let epoch = Session.shared.accountEpoch   // Круг У: после await проверяем, что аккаунт не сменился
        if let first = await OrdersFirstPageShared.load() {
            guard Session.shared.isLoggedIn, Session.shared.accountEpoch == epoch else { return }
            update(orders: first.items.filter { $0.isAppointment != true })
        }
        if presence.bonus { await refreshBonuses() }
    }

    /// Фоновый push о заказе (order_status / order_changed с content-available): снимок
    /// виджета «Активный заказ» перечитываем сразу. Раньше push трогал только Live Activity,
    /// и виджет показывал «Курьер в пути» до следующего открытия приложения.
    /// update(orders:) пишет снимок и сам зовёт WidgetCenter.reloadAllTimelines (если изменилось);
    /// заказ завершён — он больше не «активный», и блок виджета снимается.
    static func refreshFromPush() async {
        guard Session.shared.isLoggedIn else { return }
        // Круг Ц: нет виджетов — снимок никому не нужен (Live Activity его не читает), GET /orders не шлём.
        let presence = await widgetPresence()
        guard presence.any else { return }
        let epoch = Session.shared.accountEpoch
        guard let first = await OrdersFirstPageShared.load(fresh: true) else { return }
        // Пока шёл запрос, человек мог выйти или войти другим аккаунтом (accountEpoch растёт
        // при каждом входе и выходе) — заказ прежнего в виджет не пишем. Токен не сравниваем:
        // его плановое обновление (401 → refresh) — тот же человек.
        guard Session.shared.isLoggedIn, Session.shared.accountEpoch == epoch else { return }
        update(orders: first.items.filter { $0.isAppointment != true })
    }

    /// Синхронно (NSLock нельзя держать в async-контексте). true — флаг выставлен/снят, false — уже занят.
    private static func setBonusInFlight(_ on: Bool) -> Bool {
        bonusLock.lock()
        defer { bonusLock.unlock() }
        if on && bonusInFlight { return false }
        bonusInFlight = on
        return true
    }

    /// Баланс баллов для виджета «Бонусы»: сумма по заведениям, как в «Бонусах»
    /// профиля. Не чаще раза в 10 минут.
    static func refreshBonuses(force: Bool = false) async {
        if !force, let t = lastBonusFetch, Date().timeIntervalSince(t) < 600 { return }
        // Уже идёт такой же запрос (load() и syncOnActive зовут одновременно) — второй не шлём.
        guard setBonusInFlight(true) else { return }
        defer { _ = setBonusInFlight(false) }
        let epoch = Session.shared.accountEpoch
        guard let list: [BonusShopBalance] = try? await API.shared.list("api/v1/profile/bonuses") else { return }
        // Круг У: сменили аккаунт, пока шёл запрос — чужие баллы в виджет не пишем и свежесть не отмечаем.
        guard Session.shared.isLoggedIn, Session.shared.accountEpoch == epoch else { return }
        lastBonusFetch = Date()
        var total: Decimal = 0
        for b in list { total += Money.dec(b.balance) }
        let text = Money.format(total)
        YumurtaWidgetStore.update { $0.bonusText = text }
    }

    /// Выход из аккаунта: виджеты и экран блокировки очищаем.
    /// endLiveActivities: false — выход по 401 / смена входа: Live Activity заказа в пути оставляем
    /// (тот же человек войдёт снова). Завершают её явный выход (Session.signOut) и вход
    /// другого человека (AuthLastUser.switchTo).
    static func clear(endLiveActivities: Bool = true) {
        lastBonusFetch = nil
        lastActiveSync = nil
        YumurtaWidgetStore.clear()
        if endLiveActivities { OrderLiveActivity.endAll() }
    }
}
