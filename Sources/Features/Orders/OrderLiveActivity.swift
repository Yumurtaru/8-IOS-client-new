import Foundation
#if canImport(ActivityKit)
import ActivityKit
#endif

//  Live Activity «Статус заказа» (экран блокировки и Dynamic Island, iOS 16.1+).
//  Интерфейс рисует расширение YumurtaWidgets (Extensions/Widgets). Пока
//  расширения в сборке нет, Activity.request бросает ошибку — мы её молча
//  глотаем: приложение работает как раньше.
//
//  Когда обновляется:
//   - оформление заказа (доставка / самовывоз, не предзаказ) — start;
//   - открытие приложения и загрузка списка заказов — refreshAll;
//   - push order_status / order_changed: в фоне только если у push есть
//     content-available (UIBackgroundModes: remote-notification уже включён),
//     на экране — по .ymOrderPushed;
//   - done / cancelled — завершение активности.
//
//  Серверный push-to-update (APNs liveactivity) включён: сервер принимает токен
//  (POST /api/v1/push/live-activity, ответ сайта на П-71) и шлёт обновления статуса.

enum OrderLiveActivity {
    /// Отправлять push-токен активности на сервер: POST /api/v1/push/live-activity {order_id, token} (П-71).
    static let serverPushEnabled = true
    static let tokenPath = "api/v1/push/live-activity"

    // MARK: - Вход для остального приложения

    /// После успешного создания заказа. Всё, что не доставка/самовывоз, молча пропускаем.
    static func startAfterCheckout(result: OrderCreateResult, shopName: String?, deliveryType: String, isService: Bool) {
        guard !isService, result.preorderAt == nil, let id = result.resolvedId, id > 0 else { return }
        let type = result.deliveryType ?? deliveryType
        guard type == "delivery" || type == "pickup" else { return }
        let number = result.dailyNumber ?? id
        guard #available(iOS 16.1, *) else { return }
        #if canImport(ActivityKit)
        OrderActivityController.start(orderId: id, number: "№\(number)",
                                      shopName: shopName ?? "Заказ", isPickup: type == "pickup",
                                      eta: result.etaMax ?? result.etaMin)
        #endif
    }

    /// Обновить все идущие активности по свежим данным сервера. Зовём при
    /// открытии приложения / загрузке списка заказов.
    static func refreshAll() {
        guard #available(iOS 16.1, *) else { return }
        #if canImport(ActivityKit)
        OrderActivityController.refreshAll()
        #endif
    }

    /// Обновить активность одного заказа (push, возврат на экран заказа).
    static func refresh(orderId: Int) async {
        guard #available(iOS 16.1, *) else { return }
        #if canImport(ActivityKit)
        await OrderActivityController.refresh(orderId: orderId)
        #endif
    }

    /// Выход из аккаунта: активности чужого заказа не оставляем.
    static func endAll() {
        guard #available(iOS 16.1, *) else { return }
        #if canImport(ActivityKit)
        OrderActivityController.endAll()
        #endif
    }

    /// id заказа из push order_status / order_changed; иначе nil.
    static func orderId(fromPush userInfo: [AnyHashable: Any]) -> Int? {
        let type = (userInfo["type"] as? String) ?? ""
        guard type == "order_status" || type == "order_changed" else { return nil }
        if let i = userInfo["order_id"] as? Int, i > 0 { return i }
        if let s = userInfo["order_id"] as? String, let i = Int(s), i > 0 { return i }
        return nil
    }

    // MARK: - Сопоставление статуса сервера и шага шкалы

    static func step(for status: String?) -> OrderStep {
        switch OrderFlow.normalize(status) {
        case "cancelled":            return .cancelled
        case "done":                 return .done
        case "in_delivery":          return .onWay
        // «ready» сервер (Notify::orderStep) отдаёт как «preparing»: так шкала не прыгает между push и списком.
        case "preparing", "ready":   return .preparing
        default:                     return .placed
        }
    }

    /// Подпись шага, если сервер не прислал status_title: готовый заказ — «Готов…», а не «Готовится».
    static func fallbackTitle(status: String?, step: OrderStep, isPickup: Bool) -> String {
        if OrderFlow.normalize(status) == "ready" {
            return isPickup ? "Готов — можно забирать" : "Готов, ждёт курьера"
        }
        return step.title(isPickup: isPickup)
    }

    static func isFinished(_ status: String?) -> Bool {
        !OrderFlow.isActive(status)
    }

    /// Тело запроса токена активности (ключи уйдут snake_case: order_id).
    struct TokenBody: Encodable {
        let orderId: Int
        let token: String
    }

    /// true — сервер принял токен (или отправка выключена). false — сбой сети: токен нужно досылать.
    @discardableResult
    static func sendToken(orderId: Int, token: String) async -> Bool {
        await sendTokenDetailed(orderId: orderId, token: token).done
    }

    /// done — повтор не нужен; accepted — сервер реально принял токен (Круг Ц: тогда он сам шлёт обновления активности).
    static func sendTokenDetailed(orderId: Int, token: String) async -> (done: Bool, accepted: Bool) {
        guard serverPushEnabled else { return (true, false) }
        do {
            try await API.shared.postVoid(tokenPath, body: TokenBody(orderId: orderId, token: token))
            return (true, true)
        } catch {
            // Явный отказ сервера (404, 422…) — повтор не поможет, не досылаем. Нет ответа (сеть, таймаут, 5xx) — досылаем.
            if let e = error as? APIError {
                if let c = e.rejectStatus, c < 500 { return (true, false) }
                if case .http(let c) = e, c < 500 { return (true, false) }
            }
            return (false, false)
        }
    }

    /// Круг Ц: сервер принял push-токен этой активности — состояние (шаг, текст, ETA, курьер) он присылает
    /// сам через APNs liveactivity; фоновому push перечитывать заказ ради активности не нужно.
    static func serverDrives(orderId: Int) -> Bool {
        guard serverPushEnabled, #available(iOS 16.1, *) else { return false }
        #if canImport(ActivityKit)
        return OrderActivityController.isServerDriven(orderId)
        #else
        return false
        #endif
    }
}

#if canImport(ActivityKit)
@available(iOS 16.1, *)
enum OrderActivityController {
    private static let lock = NSLock()
    private static var observedTokens = Set<String>()
    private static var observingPush = false
    /// Токены, которые сервер ещё не принял (сбой сети): orderId -> hex. Досылаются при обновлении активности (под lock).
    private static var pendingTokens = [Int: String]()
    /// Заказы, чья активность обновляется прямо сейчас, и время последнего обновления (под lock).
    private static var refreshing = Set<Int>()
    private static var lastRefresh = [Int: Date]()
    /// Пуш пришёл, пока этот заказ уже обновлялся — после текущего прохода нужен ещё один.
    private static var refreshAgain = Set<Int>()

    // MARK: Запуск

    static func start(orderId: Int, number: String, shopName: String, isPickup: Bool, eta: Int?) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        observePushNotifications()
        if find(orderId) != nil { Task { await refresh(orderId: orderId) }; return }
        let state = OrderActivityAttributes.ContentState(
            step: .placed, statusText: OrderStep.placed.title(isPickup: isPickup),
            etaMinutes: eta, etaAt: etaAt(eta))
        let attrs = OrderActivityAttributes(orderId: orderId, orderNumber: number, shopName: shopName, isPickup: isPickup)
        let pushType: PushType? = OrderLiveActivity.serverPushEnabled ? .token : nil
        do {
            let activity: Activity<OrderActivityAttributes>
            if #available(iOS 16.2, *) {
                activity = try Activity<OrderActivityAttributes>.request(
                    attributes: attrs, content: ActivityContent(state: state, staleDate: staleDate(eta: eta)), pushType: pushType)
            } else {
                activity = try Activity<OrderActivityAttributes>.request(
                    attributes: attrs, contentState: state, pushType: pushType)
            }
            observeToken(activity)
        } catch {
            // Расширения нет / активности выключены / лимит — молчим.
        }
    }

    // MARK: Обновление

    static func refreshAll() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let ids = liveActivities().map { $0.attributes.orderId }
        guard !ids.isEmpty else { return }
        observePushNotifications()
        // Массовое обновление (возврат из фона, загрузка заказов) — не чаще раза в 12 с на заказ.
        for id in ids { Task { await refresh(orderId: id, throttle: true) } }
    }

    /// Захват слота обновления (синхронно: NSLock нельзя держать в async-контексте).
    /// Один заказ не обновляется параллельно; с throttle — ещё и не чаще раза в 12 с.
    private static func claimRefresh(_ orderId: Int, throttle: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if refreshing.contains(orderId) {
            // Круг Ц: второй проход склеится с запросом экрана заказа через OrderFetchHub (после invalidate).
            if !throttle { refreshAgain.insert(orderId) }
            return false
        }
        if throttle, let t = lastRefresh[orderId], Date().timeIntervalSince(t) < 12 { return false }
        refreshing.insert(orderId)
        lastRefresh[orderId] = Date()
        return true
    }

    /// true — за время обновления пришёл пуш по этому заказу: нужен ещё один проход.
    @discardableResult
    private static func releaseRefresh(_ orderId: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        refreshing.remove(orderId)
        return refreshAgain.remove(orderId) != nil
    }

    /// Пуш-обновления (throttle: false) идут всегда, кроме случая «этот заказ уже обновляется».
    static func refresh(orderId: Int, throttle: Bool = false, fresh: Bool = false) async {
        guard find(orderId) != nil, claimRefresh(orderId, throttle: throttle) else { return }
        await refreshClaimed(orderId, fresh: fresh)
        // Пуш о смене статуса мог прийти, когда GET текущего прохода уже ушёл, — ещё один проход
        // (Круг Ц: fresh — мимо кэша общего слоя, иначе получили бы тот же устаревший ответ).
        if releaseRefresh(orderId), !Task.isCancelled { await refresh(orderId: orderId, throttle: false, fresh: true) }
    }

    private static func refreshClaimed(_ orderId: Int, fresh: Bool) async {
        guard let activity = find(orderId) else { return }
        observeToken(activity)
        await flushPendingToken(orderId)
        // Круг Ц: заказ и трек — через общий слой: ответ экрана заказа / push / WebSocket (моложе 2 с) берём готовым.
        guard let o: OrderDetail = await OrderFetchHub.order(orderId, fresh: fresh) else { return }
        let isPickup = activity.attributes.isPickup
        let step = OrderLiveActivity.step(for: o.status)
        var eta: Int?
        var courier: String?
        if step != .done && step != .cancelled {
            let t: TrackData? = await OrderFetchHub.track(orderId, fresh: fresh)
            eta = t?.etaMinutes
            let name = t?.courier?.name?.trimmingCharacters(in: .whitespaces) ?? ""
            courier = name.isEmpty ? nil : name
        }
        let title = (o.statusTitle ?? "").trimmingCharacters(in: .whitespaces)
        let state = OrderActivityAttributes.ContentState(
            step: step, statusText: title.isEmpty ? OrderLiveActivity.fallbackTitle(status: o.status, step: step, isPickup: isPickup) : title,
            etaMinutes: eta, etaAt: etaAt(eta), courierName: courier)
        if OrderLiveActivity.isFinished(o.status) {
            await finish(activity, state)
        } else {
            await apply(activity, state)
        }
    }

    static func endAll() {
        for a in Activity<OrderActivityAttributes>.activities {
            let state = a.contentState
            Task { await finish(a, state, immediately: true) }
        }
    }

    // MARK: Внутреннее

    private static func find(_ orderId: Int) -> Activity<OrderActivityAttributes>? {
        liveActivities().first { $0.attributes.orderId == orderId }
    }

    /// Только живые активности: `activities` включает и завершённые (.ended/.dismissed) —
    /// по ним шли лишние GET orders/track и продлевался показ.
    private static func liveActivities() -> [Activity<OrderActivityAttributes>] {
        Activity<OrderActivityAttributes>.activities.filter { a in
            if a.activityState == .active { return true }
            if #available(iOS 16.2, *) { return a.activityState == .stale }
            return false
        }
    }

    /// Когда данные считать устаревшими: ETA + 30 мин, не позже чем через 2 часа.
    private static func staleDate(eta: Int?) -> Date {
        let minutes = min(120, max(eta ?? 60, 0) + 30)
        return Date().addingTimeInterval(TimeInterval(minutes * 60))
    }

    private static func etaAt(_ minutes: Int?) -> Int? {
        guard let m = minutes, m > 0 else { return nil }
        return Int(Date().timeIntervalSince1970) + m * 60
    }

    private static func apply(_ a: Activity<OrderActivityAttributes>, _ state: OrderActivityAttributes.ContentState) async {
        if #available(iOS 16.2, *) {
            await a.update(ActivityContent(state: state, staleDate: staleDate(eta: state.etaMinutes)))
        } else {
            await a.update(using: state)
        }
    }

    private static func finish(_ a: Activity<OrderActivityAttributes>, _ state: OrderActivityAttributes.ContentState,
                               immediately: Bool = false) async {
        let policy: ActivityUIDismissalPolicy = immediately ? .immediate : .after(Date().addingTimeInterval(30 * 60))
        if #available(iOS 16.2, *) {
            await a.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: policy)
        } else {
            await a.end(using: state, dismissalPolicy: policy)
        }
    }

    /// Push-токен активности — на сервер (флаг serverPushEnabled).
    private static func observeToken(_ a: Activity<OrderActivityAttributes>) {
        guard OrderLiveActivity.serverPushEnabled else { return }
        lock.lock()
        let fresh = observedTokens.insert(a.id).inserted
        lock.unlock()
        guard fresh else { return }
        let orderId = a.attributes.orderId
        Task {
            for await data in a.pushTokenUpdates {
                let hex = data.map { String(format: "%02x", $0) }.joined()
                await deliverToken(orderId: orderId, hex: hex)
            }
        }
    }

    /// Отправка токена: при сбое запоминаем пару и досылаем при следующем обновлении активности.
    private static func deliverToken(orderId: Int, hex: String) async {
        let r = await OrderLiveActivity.sendTokenDetailed(orderId: orderId, token: hex)
        recordTokenResult(orderId: orderId, hex: hex, ok: r.done, accepted: r.accepted)
    }

    /// Синхронно (NSLock нельзя держать в async-контексте).
    private static func recordTokenResult(orderId: Int, hex: String, ok: Bool, accepted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if ok { if pendingTokens[orderId] == hex { pendingTokens[orderId] = nil } } else { pendingTokens[orderId] = hex }
        if accepted { serverDriven.insert(orderId) }
    }

    /// Круг Ц: заказ, чей push-токен активности принят сервером (под lock).
    private static var serverDriven = Set<Int>()
    static func isServerDriven(_ orderId: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return serverDriven.contains(orderId) && find(orderId) != nil
    }

    private static func pendingToken(_ orderId: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return pendingTokens[orderId]
    }

    private static func flushPendingToken(_ orderId: Int) async {
        guard let hex = pendingToken(orderId) else { return }
        await deliverToken(orderId: orderId, hex: hex)
    }

    /// Push о заказе, пока приложение открыто (AppDelegate постит .ymOrderPushed).
    private static func observePushNotifications() {
        lock.lock()
        let already = observingPush
        observingPush = true
        lock.unlock()
        guard !already else { return }
        NotificationCenter.default.addObserver(forName: .ymOrderPushed, object: nil, queue: nil) { n in
            guard let id = n.object as? Int else { return }
            Task { await refresh(orderId: id) }
        }
    }
}
#endif
