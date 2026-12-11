import UIKit
import UserNotifications

// AppDelegate premium-клиента. Push регистрируется напрямую через APNs (без Firebase):
// device-токен уходит на POST /api/v1/push/register (Core/Push.swift), platform: "ios".
// Обработка уведомлений (тап → заказ/чат, foreground-баннер, бейдж) — здесь.
// Примечание: для реальной доставки нужен канал (FCM или прямой APNs на сервере) —
// это конфигурируется отдельно; на устройстве всё готово.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // AppMetrica (падения и события): без ключа в Info.plist ничего не запускает.
        Metrica.activate()
        // Кнопки «Оценить» / «Повторить» в push о доставленном заказе (Orders/OrderNotificationActions.swift).
        OrderNotificationCategories.register()
        // Фон таб-бара — системный материал (blur), тонкая золотая линия сверху. Один раз на запуск.
        let tabAppearance = UITabBarAppearance()
        tabAppearance.configureWithDefaultBackground()
        UITabBar.appearance().scrollEdgeAppearance = tabAppearance
        UITabBar.appearance().standardAppearance = tabAppearance
        // Haptics.prepare() на запуске убран: будил Taptic Engine до первого экрана;
        // генераторы готовятся сами при первом отклике.
        // Общий URLCache.shared (был 50/200 МБ) оставлен стандартным: картинки идут через
        // ImagePipeline со своим кэшем (CachedAsyncImage), AsyncImage в приложении не используется,
        // API-запросы кэш не трогают (.reloadIgnoringLocalCacheData, urlCache = nil).
        // Сбрасываем бейдж на иконке при запуске.
        Self.clearBadge()
        // При запуске окно разрешения не показываем: только обновляем токен, если право уже есть.
        // Сам запрос — после входа (Session.signIn) и после первого оформленного заказа.
        registerIfAuthorized()
        // Холодный старт по тапу на уведомление: разбираем payload и маршрутизируем.
        // Запуск в фоне фоновым push (content-available) — тапа не было: экран не открываем
        // (иначе человек, открыв приложение с иконки, попадал не туда).
        // Настоящий тап по уведомлению придёт и в didReceive.
        if application.applicationState != .background,
           let remote = launchOptions?[.remoteNotification] as? [AnyHashable: Any] {
            handleNotification(remote)
        }
        return true
    }

    /// Быстрые действия иконки: на холодном старте пункт приходит в options, на запущенном
    /// приложении — в QuickActionSceneDelegate.
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        if let item = options.shortcutItem { QuickActions.handle(item) }
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = QuickActionSceneDelegate.self
        return config
    }

    /// Бейдж иконки в ноль. setBadgeCount — под проверкой версии (как у продавца, сборка проходила).
    static func clearBadge() {
        if #available(iOS 17.0, *) {
            UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
        } else {
            UIApplication.shared.applicationIconBadgeNumber = 0
        }
    }

    /// Разрешение уже есть — только регистрируемся в APNs (токен обновляется), окно не показываем.
    func registerIfAuthorized() { Self.registerIfAuthorizedNow() }

    /// Без экземпляра: зовётся и при возврате в приложение (Круг Л) — разрешение могли включить в Настройках iPhone,
    /// токен мог смениться; didRegister… отправит его на сервер (повтор той же связки отсекается в Push).
    static func registerIfAuthorizedNow() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
            default:
                break
            }
        }
    }

    /// Запрос разрешения: окно только при .notDetermined; при .denied не спрашиваем повторно.
    func requestPushAuth() { Self.askPushAuth() }

    /// Без экземпляра: при @UIApplicationDelegateAdaptor `UIApplication.shared.delegate as? AppDelegate` — nil.
    static func askPushAuth() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
            case .notDetermined:
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    guard granted else { return }
                    DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
                }
            default:
                break
            }
        }
    }

    // APNs-токен → hex-строка → на бэкенд.
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Push.shared.fcmToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await Push.shared.registerIfPossible() }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Тихо игнорируем: push не критичен для работы приложения.
    }

    // Показ уведомления, когда приложение открыто (баннер + звук).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // П-24 №6 (А62): push прежнего аккаунта на этом телефоне не показываем.
        let info = notification.request.content.userInfo
        if Self.isForeign(info) { completionHandler([]); return }
        // Волна 2: личный промокод из пуша (data.promo_code) — запомнить для оформления.
        PendingPromoCode.remember(from: info)
        // Волна 4313: открытые деталь заказа / чат по нему перечитываются сразу,
        // а не ждут своего опроса.
        if let id = Self.buyerOrderId(info) {
            OrderFetchInvalidation.invalidate(id)   // Круг Ц: кэш общего слоя до этого события устарел
            NotificationCenter.default.post(name: .ymOrderPushed, object: id)
        }
        // А79: открытые карточка и список посылок перечитываются сразу.
        if let id = Self.parcelId(info) { NotificationCenter.default.post(name: .ymParcelPushed, object: id) }
        // А97: решение по заявке курьера — открытый экран «Стать курьером» и профиль перечитают /pool/me.
        // А98: и блокировка / разблокировка (event block|unblock). Баннер — текст сервера.
        if (info["type"] as? String) == "pool_account" { NotificationCenter.default.post(name: .ymCourierPushed, object: nil) }
        // А102: ответ поддержки — открытые «Мои обращения» и переписка перечитаются сразу.
        if (info["type"] as? String) == "support" { NotificationCenter.default.post(name: .ymSupportPushed, object: Self.ticketId(info)) }
        if (info["type"] as? String) == "gift" { NotificationCenter.default.post(name: .ymGiftPushed, object: Self.intValue(info["gift_id"])) }
        // Круг Г: решение по возврату — открытый экран «Возвраты» перечитывается сразу.
        if (info["type"] as? String) == "return" { NotificationCenter.default.post(name: .ymReturnPushed, object: nil) }
        // П-95: ответ по запросу 152-ФЗ — открытый экран «Мои данные» перечитывается.
        if ((info["type"] as? String) ?? "").hasPrefix("pd_request") { NotificationCenter.default.post(name: .ymPDPushed, object: nil) }
        // Квитанция кассы (store_purchase) = заказ с кассы/киоска выдан: виджет «Активный заказ»
        // перечитываем, чтобы он не висел на «Готов — можно забирать» (push done для кассы не шлётся).
        if (info["type"] as? String) == "store_purchase" { Task { await OrderWidgetBridge.refreshFromPush() } }
        // П-72 п.3: открытый экран общего заказа перечитывается сразу.
        Self.postGroupCart(info)
        // Сообщение чата по заказу, который открыт на экране: баннер не нужен, чат уже перечитан выше.
        if (info["type"] as? String) == "order_chat", let id = Self.buyerOrderId(info),
           id == VisibleChat.orderId {
            completionHandler([])
            return
        }
        // Круг Л: push по открытой комнате (даже беззвучной) будит её опрос сразу, баннер ниже может быть заглушён.
        if (info["type"] as? String) == "chat_reply", let rid = Self.intValue(info["room_id"]), rid > 0,
           ChatLive.isLive(roomId: rid, cityId: Self.intValue(info["city_id"]) ?? 0) {
            let wake: [String: Int] = ["room": rid, "city": Self.intValue(info["city_id"]) ?? 0]
            NotificationCenter.default.post(name: .ymChatPollNow, object: wake)
        }
        // «Чат города»: комната открыта на экране — баннер не нужен, сообщение придёт опросом.
        if (info["type"] as? String) == "chat_reply", let rid = Self.intValue(info["room_id"]),
           rid > 0, ChatLive.isLive(roomId: rid, cityId: Self.intValue(info["city_id"]) ?? 0) {
            completionHandler([])
            return
        }
        // П-93: беззвучная комната (сервер или локальная запись, срок не вышел) — ни баннера, ни звука, упоминания тоже.
        if (info["type"] as? String) == "chat_reply", let rid = Self.intValue(info["room_id"]), rid > 0,
           CityChatMuteStore.shared.isMuted(roomId: rid, cityId: Self.intValue(info["city_id"]) ?? 0) {
            completionHandler([])
            return
        }
        // Круг И: сообщение в чате объявлений — открытая переписка перечитывается, значок обновляется;
        // эта переписка на экране — баннер не нужен.
        if (info["type"] as? String) == "ad_message", let tid = Self.intValue(info["thread_id"]), tid > 0 {
            NotificationCenter.default.post(name: .ymAdChatPushed, object: tid)
            Task { @MainActor in await AdChatFeature.shared.refreshUnread() }
            if AdChatLive.openThreadId == tid {
                completionHandler([])
                return
            }
        }
        // Круг Н: сообщение заведения (type=shop_message, thread_id) — открытая переписка перечитывается, значок обновляется;
        // эта переписка на экране — баннер не нужен. Push продавцу (_aud=seller) покупателю не показываем.
        if (info["type"] as? String) == "shop_message" {
            if (info["_aud"] as? String) == "seller" || (info["aud"] as? String) == "seller" {
                completionHandler([])
                return
            }
            let sid = Self.intValue(info["thread_id"]) ?? 0
            NotificationCenter.default.post(name: .ymShopChatPushed, object: sid)
            Task { @MainActor in await ShopChatFeature.shared.refreshUnread() }
            if sid > 0, ShopChatLive.openThreadId == sid {
                completionHandler([])
                return
            }
        }
        completionHandler([.banner, .sound])
    }

    /// П-24 №6 (А62): у всех push сервера в data есть user_id получателя. Есть и
    /// не равен вошедшему — уведомление чужое (токен остался от прежнего
    /// аккаунта). Нет user_id (старый сервер) или никто не вошёл — как раньше.
    private static func isForeign(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let uid = intValue(userInfo["user_id"]), uid > 0 else { return false }
        let me = UserDefaults.standard.integer(forKey: AuthLastUser.key)
        // Волна 4313: никто не вошёл. Явный выход забывает id (me == 0) — push
        // прежнего аккаунта (отвязка токена не дошла без сети) раньше показывался
        // следующему человеку баннером. Сессия кончилась сама (401) — id помним,
        // и свои push человек видит, как раньше.
        if !Session.shared.isLoggedIn { return me == 0 || me != uid }
        return me > 0 && me != uid
    }

    // Тап по уведомлению (приложение в фоне/закрыто) → переход к заказу/чату.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        // Нажата кнопка push («Оценить» / «Повторить») — открываем заказ.
        if OrderNotificationCategories.handle(response, foreign: Self.isForeign(info)) { completionHandler(); return }
        handleNotification(info)
        completionHandler()
    }

    // Тихий/фоновый data-push (обновление статуса) — просто подтверждаем.
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        // order_status / order_changed с content-available: обновляем Live Activity заказа.
        if let id = OrderLiveActivity.orderId(fromPush: userInfo), !Self.isForeign(userInfo) {
            OrderFetchInvalidation.invalidate(id)   // Круг Ц
            // Система даёт ~30 с: refresh (2 GET с повторами) может не уложиться — гонка с таймером 25 с.
            let once = FetchCompletionOnce(completionHandler)
            Task {
                await withTaskGroup(of: UIBackgroundFetchResult.self) { group in
                    group.addTask {
                        // Вместе с Live Activity — снимок виджета «Активный заказ» (как Android по push).
                        // Круг Ц: сервер принял push-токен активности и сам шлёт ей состояние (LiveActivityPush) —
                        // заказ и трек ради неё не перечитываем; остаётся снимок виджета.
                        let serverDrives = OrderLiveActivity.serverDrives(orderId: id)
                        async let widget: Void = OrderWidgetBridge.refreshFromPush()
                        if !serverDrives { await OrderLiveActivity.refresh(orderId: id) }
                        await widget
                        return .newData
                    }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 25_000_000_000)
                        return .failed
                    }
                    if let first = await group.next() { once.call(first) }
                    group.cancelAll()
                }
                once.call(.failed)
            }
            return
        }
        // store_purchase (квитанция кассы, если сервер разбудит приложение): снимок виджета — заново.
        if (userInfo["type"] as? String) == "store_purchase", !Self.isForeign(userInfo) {
            let once = FetchCompletionOnce(completionHandler)
            Task {
                await OrderWidgetBridge.refreshFromPush()
                once.call(.newData)
            }
            return
        }
        completionHandler(.newData)
    }

    // MARK: - Маршрутизация из payload уведомления
    // Сервер кладёт в data: type ("order_chat" | "order_status" | …) и order_id (строкой).
    // Чат по заказу → NavCoordinator.openChat; иначе с order_id → таб «Заказы» + деталь.
    /// Последний разобранный push и когда. При запуске тапом по уведомлению iOS
    /// отдаёт его дважды: в launchOptions и в didReceive. Переход выполнялся два
    /// раза — дважды перечитывался список заказов, дважды закрывались окна.
    private var lastHandled: (key: String, at: Date)?

    private func handleNotification(_ userInfo: [AnyHashable: Any]) {
        // П-24 №6: чужой push (прежний аккаунт) — просто открываем приложение,
        // без перехода к чужому заказу или чату.
        if Self.isForeign(userInfo) { return }
        // Волна 2: личный промокод из пуша (data.promo_code) — запомнить для оформления.
        PendingPromoCode.remember(from: userInfo)
        // Текст уведомления тоже в ключе: два разных сообщения чата по одному
        // заказу за 5 с раньше склеивались в одно. Дубль одного push совпадает.
        let alert = (userInfo["aps"] as? [String: Any])?["alert"]
        let alertDict = alert as? [String: Any]
        let alertTitle = (alertDict?["title"] as? String) ?? ""
        let alertBody = (alertDict?["body"] as? String) ?? (alert as? String) ?? ""
        let dedupKey = ["type", "order_id", "status", "product_id", "slug", "screen", "ad_id", "booking_id", "ticket_id", "title", "body", "call_id", "event", "code", "item_id"]
            .map { k -> String in "\(k)=" + (userInfo[k].map { v in "\(v)" } ?? "") }.joined(separator: "&")
            + "&aps_title=" + alertTitle + "&aps_body=" + alertBody
        if let last = lastHandled, last.key == dedupKey, Date().timeIntervalSince(last.at) < 5 { return }
        lastHandled = (dedupKey, Date())
        DispatchQueue.main.async {
            let opened = Self.openNotification(userInfo)
            // Волна 4313: push без экрана (бронь стола, рассылка, тест) — раньше
            // тап просто открывал приложение; теперь ведём в ленту «Уведомления»
            // в профиле. Push продавцу и гостя это не касается.
            let type = (userInfo["type"] as? String) ?? ""
            // А104: «Вы выиграли в розыгрыше» (type=giveaway, giveaway_id; core/Giveaway.php) —
            // своего экрана нет, текст — в ленте (запись giveaway_win): ведём в неё и после
            // истёкшей сессии (профиль попросит войти и откроет ленту — consumePushIntent).
            let giveaway = type == "giveaway"
            if !opened, Session.shared.isLoggedIn || giveaway, !Self.isSellerSide(type, userInfo) {
                NavCoordinator.shared.revealForPush(closeAll: true) {
                    DeepLinkRouter.shared.requestedTab = 0
                    NavCoordinator.shared.profileOpen = true
                    ProfilePushIntent.open(.notifications)
                }
            }
            // Открытые деталь / чат этого заказа перечитываются сразу.
            if let id = Self.buyerOrderId(userInfo) {
                OrderFetchInvalidation.invalidate(id)
                NotificationCenter.default.post(name: .ymOrderPushed, object: id)
            }
            if let id = Self.parcelId(userInfo) { NotificationCenter.default.post(name: .ymParcelPushed, object: id) }
            if (userInfo["type"] as? String) == "support" { NotificationCenter.default.post(name: .ymSupportPushed, object: Self.ticketId(userInfo)) }
            if (userInfo["type"] as? String) == "gift" { NotificationCenter.default.post(name: .ymGiftPushed, object: Self.intValue(userInfo["gift_id"])) }
            if (userInfo["type"] as? String) == "return" { NotificationCenter.default.post(name: .ymReturnPushed, object: nil) }
            if (userInfo["type"] as? String) == "ad_message", let tid = Self.intValue(userInfo["thread_id"]) {
                NotificationCenter.default.post(name: .ymAdChatPushed, object: tid)
            }
            if (userInfo["type"] as? String) == "shop_message", let tid = Self.intValue(userInfo["thread_id"]) {
                NotificationCenter.default.post(name: .ymShopChatPushed, object: tid)
            }
            if ((userInfo["type"] as? String) ?? "").hasPrefix("pd_request") { NotificationCenter.default.post(name: .ymPDPushed, object: nil) }
            Self.postGroupCart(userInfo)
            Self.clearBadge()
        }
    }

    /// П-72 п.3: push type=group_cart (code, event) → экран общего заказа перечитается.
    private static func postGroupCart(_ userInfo: [AnyHashable: Any]) {
        guard (userInfo["type"] as? String) == "group_cart",
              let raw = userInfo["code"] as? String, let code = GroupCartAPI.clean(raw) else { return }
        NotificationCenter.default.post(name: .ymGroupCartPushed, object: [code, (userInfo["event"] as? String) ?? ""])
    }

    /// Волна 4313: id заказа покупателя из push (не продавца) — для .ymOrderPushed.
    private static func buyerOrderId(_ userInfo: [AnyHashable: Any]) -> Int? {
        let type = (userInfo["type"] as? String) ?? ""
        if isSellerSide(type, userInfo) { return nil }
        guard let id = intValue(userInfo["order_id"]), id > 0 else { return nil }
        return id
    }

    /// А102: номер обращения из push ответа поддержки (type=support, ticket_id строкой).
    static func ticketId(_ userInfo: [AnyHashable: Any]) -> Int? {
        guard (userInfo["type"] as? String) == "support",
              let id = intValue(userInfo["ticket_id"]), id > 0 else { return nil }
        return id
    }

    /// А79: id посылки из push pool_parcel (call_id строкой) — карточка «Посылка №…».
    private static func parcelId(_ userInfo: [AnyHashable: Any]) -> Int? {
        guard (userInfo["type"] as? String) == "pool_parcel",
              let id = intValue(userInfo["call_id"]), id > 0 else { return nil }
        return id
    }

    /// Волна 4313: переход по данным уведомления — общий для push и строки ленты
    /// «Уведомления» (data_json, см. AppNotification.notifPayload), чтобы строка
    /// вела туда же, куда push. Только на главном потоке. false — вести некуда.
    /// fromProfile = true — строка ленты «Уведомления»: она уже в шторке профиля, поэтому
    /// разделы профиля (кошелёк, покупка, брони, посылка…) открываются сразу поверх ленты,
    /// без закрытия и повторного открытия профиля.
    @discardableResult
    static func openNotification(_ userInfo: [AnyHashable: Any], fromProfile: Bool = false) -> Bool {
        guard let go = notificationAction(userInfo, fromProfile: fromProfile) else { return false }
        go()
        return true
    }

    /// Есть ли у уведомления экран для перехода (стрелка у строки ленты).
    static func canOpenNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        notificationAction(userInfo, fromProfile: true) != nil
    }

    /// Раздел профиля по уведомлению. Push — закрыть окна поверх вкладок и открыть профиль;
    /// строка ленты (она в профиле) — сразу раздел (его откроет ProfileView по ProfilePushIntent).
    private static func profileScreen(_ screen: ProfilePushIntent.Screen, fromProfile: Bool) -> () -> Void {
        if fromProfile { return { ProfilePushIntent.open(screen) } }
        return {
            let nav = NavCoordinator.shared
            nav.revealForPush(closeAll: true) {
                DeepLinkRouter.shared.requestedTab = 0
                nav.profileOpen = true
                ProfilePushIntent.open(screen)
            }
        }
    }

    /// Волна 4313: push ПРОДАВЦУ. Сервер шлёт их на все устройства владельца,
    /// и если он вошёл тем же аккаунтом в это приложение, тап открывал заказ
    /// покупателя по чужому order_id — «Заказ не найден». Чат продавцу сервер
    /// шлёт с shop_id, покупателю — без него (routes/api_v1.php, seller.php).
    private static let sellerTypes: Set<String> = [
        "new_order", "order_cancelled", "new_return", "order_returned",
        "pos_failed", "pos_rejected", "pos_dropped",
        "audit", "org_document", "product_hidden", "shop_published", "shop_publish_returned",
        // Остальные типы продавца (core/Push.php SELLER_TYPES и Notify::sellerEvent): тот же
        // сценарий — владелец без токена приложения продавца получает их здесь.
        "pos_cancel", "pool_call", "subscription_failed", "approval_offline_override",
        "support_message", "new_review", "table_review", "lodging_booking_new",
        "lodging_booking_cancelled", "lodging_long_request", "crpt", "edo", "vetis",
        "webhook_disabled", "purchase_autoorder", "handover_rejected",
        // Круг Г: «клиент не получил баллы лояльности» — уведомление продавцу, в покупателе не открываем.
        "loyalty_missed",
        // Круг Т: ещё типы core/Push.php SELLER_TYPES (замена товара, кошелёк, статус организации).
        "order_substitution_answer", "wallet_blocked", "wallet_low", "shop_status"
    ]
    private static func isSellerSide(_ type: String, _ userInfo: [AnyHashable: Any]) -> Bool {
        // Круг Т: «Бронь отменена» ГОСТЮ приходит с тем же типом lodging_booking_cancelled, но screen=trips
        // и без shop_id (Lodging::notifyGuest) — это «Мои поездки», не push продавцу (как Android Push.kt:160).
        if type.hasPrefix("lodging_booking"), (userInfo["screen"] as? String) == "trips", userInfo["shop_id"] == nil { return false }
        // Круг Т: сервер помечает адресата сам (_aud=seller|admin) — такой push не покупательский (courier не трогаем: pool_account ведёт в «Стать курьером»),
        // даже если тип добавили на сервере позже списка ниже.
        // Сервер пока вырезает _aud до отправки; заявка П-107 — новое поле aud. Читаем оба.
        if let aud = (userInfo["aud"] as? String) ?? (userInfo["_aud"] as? String), aud == "seller" || aud == "admin" { return true }
        // П-107: сервер явно пометил push покупателю — он наш, что бы ни было в списках ниже.
        if (userInfo["aud"] as? String) == "buyer" { return false }
        // Пополнение кошелька продавца приходит с shop_id (Notify.php, screen=wallet), покупателю — без него.
        if type == "wallet_topup" { return userInfo["shop_id"] != nil }
        if sellerTypes.contains(type) { return true }
        // Крупная операция на кассе и брони жилья владельцу — тоже продавцу:
        // иначе тап уводил бы владельца в ленту покупателя.
        if (userInfo["kind"] as? String) == "approval" { return true }
        if (userInfo["screen"] as? String) == "lodging_bookings" { return true }
        // Чат и бронь стола продавцу приходят с shop_id, покупателю — без него.
        if type == "order_chat" || type == "reservation" || type == "return" { return userInfo["shop_id"] != nil }
        // Круг Н: shop_message — продавцу с _aud=seller, покупателю (и старый сервер без _aud) — переписка.
        if type == "shop_message" { return (userInfo["_aud"] as? String) == "seller" || (userInfo["aud"] as? String) == "seller" }
        return false
    }

    /// Что сделать по данным уведомления; nil — просто открыть приложение.
    private static func notificationAction(_ userInfo: [AnyHashable: Any], fromProfile: Bool = false) -> (() -> Void)? {
        let type = (userInfo["type"] as? String) ?? ""
        let orderId = intValue(userInfo["order_id"])
        // П-21.1: «цена снизилась / снова в наличии» — только product_id без type.
        let productId = intValue(userInfo["product_id"])
        // Новое заведение в городе: сервер присылает slug — это ключ экрана
        // организации (OrgView(shopSlug:)). RootTabView покажет её поверх
        // активного таба.
        let orgSlug = (userInfo["slug"] as? String) ?? ""
        // П-21.1: push без type (бронь жилья, объявление) — переход по ключам.
        // Новые ключи order_status (shop_id, shop_type, status_title,
        // is_appointment) на переход не влияют: он по-прежнему по order_id.
        // Неизвестный type без ключей — просто открываем приложение.
        let screen = (userInfo["screen"] as? String) ?? ""
        let adId = intValue(userInfo["ad_id"])
        let nav = NavCoordinator.shared
        // П-24 №5 (А62): shop_reopened несёт slug, как new_shop, — открываем заведение.
        if type == "new_shop" || type == "shop_reopened", !orgSlug.isEmpty {
            return { nav.openOrg(slug: orgSlug, from: VisitFrom(source: "push")) }
        }
        // E1: «Вышла новая версия» (type=app_update, url — страница в магазине):
        // открываем ссылку (только http/https). Нет годной ссылки — обычное уведомление.
        if type == "app_update", let link = safeWebURL(userInfo["url"]) {
            return { UIApplication.shared.open(link) }
        }
        // Push продавцу (владелец вошёл тем же аккаунтом) — заказ не его как
        // покупателя: просто открываем приложение.
        if isSellerSide(type, userInfo) { return nil }
        // П-72 п.3: общий заказ (type=group_cart, code, event joined|locked|ordered|cancelled) —
        // тап открывает экран группы; гостю экран сам предложит войти.
        if type == "group_cart", let raw = userInfo["code"] as? String, let code = GroupCartAPI.clean(raw) {
            return { nav.openGroup(code: code) }
        }
        // А79: посылка (accepted, arrived, picked, delivered, failed, released,
        // expired, cancelled) — карточка посылки в профиле («Мои посылки»).
        // А101: event no_courier_yet («Курьера пока нет» за 30 мин до забора) и любой будущий
        // event — так же: баннер с текстом сервера, тап — карточка; открытая — перечитывается.
        if let pid = parcelId(userInfo) {
            return profileScreen(.parcel(pid), fromProfile: fromProfile)
        }
        // А97: решение по заявке курьера (pool_account + event approve|reject) — сервер шлёт его
        // в клиентское приложение, если приложения курьера нет. Тап — «Профиль → Стать курьером».
        // А98 (П-50 №2): так же event block|unblock — экран перечитает статус («заблокирован» / «вы курьер»).
        // Другие и будущие event — тот же экран: он лишь перечитывает статус, вреда нет (как в А97).
        if type == "pool_account" {
            return profileScreen(.courier, fromProfile: fromProfile)
        }
        // А5453: «Мой город» (type=city_feed, post_id, comment_id?) — комментарий к моему посту, ответ,
        // пост одобрен/отклонён, итоги опроса. Тап — пост; раздел выключен — главная (решает профиль).
        // Круг Т: event=hidden без comment_id — пост автора скрыт модератором: ведём в «Мои посты»
        // (там причина), как Android Push.kt:510. Скрытый комментарий — пост открывается как обычно.
        if type == "city_feed", (userInfo["event"] as? String) == "hidden", userInfo["comment_id"] == nil {
            return profileScreen(.cityMyPosts, fromProfile: fromProfile)
        }
        if type == "city_feed", let pid = intValue(userInfo["post_id"]), pid > 0 {
            return profileScreen(.cityPost(pid), fromProfile: fromProfile)
        }
        // А5456: подарок (type=gift, gift_id) — экран подарка; раздел выключен — главная (решает профиль).
        if type == "gift", let gid = intValue(userInfo["gift_id"]), gid > 0 {
            return profileScreen(.giftOpen(gid), fromProfile: fromProfile)
        }
        // А5459: «Чат города» (type=chat_reply, room_id, city_id, message_id) — ответ на моё сообщение.
        // Тап — комната с прокруткой к сообщению; раздел выключен — главная (решает профиль).
        if type == "chat_reply", let rid = intValue(userInfo["room_id"]), rid > 0 {
            let cid = intValue(userInfo["city_id"]) ?? 0
            let mid = intValue(userInfo["message_id"]) ?? 0
            // Эта комната уже открыта: только прокрутка к сообщению, профиль не открываем.
            if ChatLive.isLive(roomId: rid, cityId: cid) {
                return {
                    // room/city/mid: экран другой комнаты (или другого города) на такой push не реагирует.
                    let info: [String: Int] = ["room": rid, "city": cid, "mid": mid]
                    NotificationCenter.default.post(name: .ymChatPushed, object: info)
                }
            }
            return profileScreen(.chatRoom(rid, cid, mid), fromProfile: fromProfile)
        }
        // Круг И: сообщение в чате объявлений (type=ad_message, thread_id, ad_id) — переписка.
        // Открытая переписка перечитывается по .ymAdChatPushed (handleNotification), второй экран не кладём.
        if type == "ad_message", let tid = intValue(userInfo["thread_id"]), tid > 0 {
            // Эта переписка уже на экране: только перечитать, без перехода.
            if AdChatLive.openThreadId == tid {
                return { NotificationCenter.default.post(name: .ymAdChatPushed, object: tid) }
            }
            return profileScreen(.adThread(tid), fromProfile: fromProfile)
        }
        // Круг Н: сообщение заведения (type=shop_message, thread_id) — переписка; сводный push без thread_id — список.
        // Открытая переписка перечитывается по .ymShopChatPushed (handleNotification), второй экран не кладём.
        if type == "shop_message" {
            let tid = intValue(userInfo["thread_id"]) ?? 0
            if tid > 0, ShopChatLive.openThreadId == tid {
                return { NotificationCenter.default.post(name: .ymShopChatPushed, object: tid) }
            }
            return profileScreen(.shopThread(tid), fromProfile: fromProfile)
        }
        // Круг И: «Вы выиграли в розыгрыше» (type=giveaway) — экран «Розыгрыши» (там «Вы победили — N место»).
        if type == "giveaway" {
            return profileScreen(.giveaways, fromProfile: fromProfile)
        }
        // Круг И: рубрику выключили / включили (type=ad_frozen | ad_unfrozen, ad_id) — «Мои объявления».
        if type == "ad_frozen" || type == "ad_unfrozen" {
            return profileScreen(.myAds, fromProfile: fromProfile)
        }
        // П-84: квитанция о покупке на кассе (store_purchase, order_id) — «Профиль → Покупки → карточка».
        // Гость: профиль предложит вход и после него откроет карточку (pendingPush); чужой push отсеян выше isForeign.
        if type == "store_purchase", let id = orderId, id > 0 {
            return profileScreen(.purchase(id), fromProfile: fromProfile)
        }
        if type == "order_chat", let id = orderId, id > 0 {
            // Открытые корзина/«Жильё» не дали бы показать чат — сначала закрываем.
            return { nav.revealForPush(closeAll: false) { nav.openChat(orderId: id) } }
        }
        // Бронь стола у покупателя (без shop_id; продавцу с shop_id — выше) — «Мои брони».
        if type == "reservation" {
            return profileScreen(.myReservations, fromProfile: fromProfile)
        }
        // Круг Г: решение по возврату (type=return, order_id, return_id) — «Профиль → Возвраты»,
        // а не карточка заказа (в ней о заявке ничего нет). Продавцу тот же type отсеян выше (isSellerSide).
        if type == "return" {
            return profileScreen(.returns, fromProfile: fromProfile)
        }
        // П-95: ответ по запросу 152-ФЗ (type=pd_request / pd_request_done|rejected|extended, id) —
        // «Профиль → Мои данные» (там «Мои запросы»).
        if type.hasPrefix("pd_request") {
            return profileScreen(.myData, fromProfile: fromProfile)
        }
        // Баллы за отзыв (type=review_reward, amount; order_id может быть) — «Бонусы» в профиле, как bonus_expiring.
        // До ветки order_id: иначе тап открыл бы карточку заказа.
        if type == "review_reward" {
            return profileScreen(.bonuses, fromProfile: fromProfile)
        }
        // Волна 2: задание-челлендж («Остался 1 заказ…», «Задание выполнено») — экран «Задания». До ветки order_id.
        if type == "challenge" {
            return profileScreen(.challenges, fromProfile: fromProfile)
        }
        if let id = orderId, id > 0 {
            return {
                // Вышли из аккаунта, а push о заказе пришёл: раньше открывалась
                // деталь заказа без входа — «Сессия истекла» вместо экрана. Ведём
                // на вкладку «Заказы»: там «Войдите в аккаунт» с кнопкой входа.
                // Иначе OrdersView наблюдает pendingOrderDetail и открывает деталь;
                // окна поверх вкладок закрываем, чтобы вкладка не сменилась под ними.
                let logged = Session.shared.isLoggedIn
                nav.revealForPush(closeAll: true) {
                    if logged {
                        nav.pendingOrderDetail = id
                    } else {
                        DeepLinkRouter.shared.requestedTab = 3
                        // Номер не теряем: откроем после входа, если войдёт тот же человек.
                        let uid = intValue(userInfo["user_id"]) ?? UserDefaults.standard.integer(forKey: AuthLastUser.key)
                        PendingOrderPush.remember(id, userId: uid)
                    }
                }
            }
        }
        // А516: сервер добавил type: «цена снизилась» (price_alert) и «снова в наличии»
        // (waitlist) — с тем же product_id; без type (старый сервер) — как раньше.
        if type.isEmpty || type == "price_alert" || type == "waitlist", let pid = productId, pid > 0 {
            // П-21.1: товар подешевел / снова в наличии — карточка товара на Главной.
            return {
                nav.revealForPush(closeAll: true) {
                    DeepLinkRouter.shared.requestedTab = 0
                    nav.pendingProductFrom = VisitFrom(source: "push")
                    nav.pendingProductId = pid
                }
            }
        }
        // А102: ответ поддержки с номером обращения — сразу его переписка (профиль →
        // SupportTicketView). Гость — профиль с «Войти», как у посылок (consumePushIntent).
        if let tid = ticketId(userInfo) {
            return profileScreen(.ticket(tid), fromProfile: fromProfile)
        }
        // П-21.1: кошелёк (screen=wallet) и ответ поддержки (type=support) — оба
        // раздела в профиле (А102: support без ticket_id — «Поддержка», как раньше).
        // Волна 4313: «баллы сгорают» (bonus_expiring, только
        // type) — «Бонусы» тоже в профиле; раньше тап просто открывал приложение.
        if screen == "wallet" || type == "support" || type == "bonus_expiring" {
            // Волна 4313: сразу нужный раздел профиля (его открывает ProfileView).
            let part: ProfilePushIntent.Screen = screen == "wallet" ? .wallet
                : (type == "support" ? .support : .bonuses)
            return profileScreen(part, fromProfile: fromProfile)
        }
        // А516: «Мы скучали» / «Вас давно не было» (type=retention, и для шаблона
        // retention_30; в data только type) — главная. review_request несёт order_id —
        // его выше уже ведёт карточка заказа (форма отзыва).
        // Рассылка (type=campaign) в ленте не хранится — тоже главная.
        if type == "retention" || type == "retention_30" || type == "campaign" || type == "birthday" {
            return { nav.revealForPush(closeAll: true) { DeepLinkRouter.shared.requestedTab = 0 } }
        }
        // Волна 4313: «вы кое-что забыли в корзине» (abandoned_cart, только type) —
        // вкладка «Корзина»; раньше тап просто открывал приложение.
        if type == "abandoned_cart" {
            return { nav.revealForPush(closeAll: true) { DeepLinkRouter.shared.requestedTab = 2 } }
        }
        if screen == "trips" {
            // П-21.1: бронь жилья (screen=trips + booking_id) — раздел «Жильё»,
            // оттуда «Мои поездки».
            // Волна 4313: сразу «Мои поездки» (их открывает LodgingSearchView).
            return {
                nav.revealForPush(closeAll: true) {
                    LodgingPushIntent.openTrips()
                    nav.openLodging()
                }
            }
        }
        if let a = adId, a > 0 {
            // П-21.1: объявление истекает/заблокировано — вкладка «Объявления».
            // Волна 4313: объявление своё — сразу «Мои» (их открывает AdsBoardView).
            return {
                nav.revealForPush(closeAll: true) {
                    DeepLinkRouter.shared.requestedTab = 4
                    AdsPushIntent.openMyAds()
                }
            }
        }
        return nil
    }

    /// E1: ссылка из push — только http/https с хостом; иначе nil.
    private static func safeWebURL(_ v: Any?) -> URL? {
        guard let raw = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty, raw.count <= 2000,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Толерантно достаёт Int из payload (сервер шлёт order_id строкой).
    private static func intValue(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let s = v as? String { return Int(s) }
        return nil
    }
}

/// Номер заказа, чей чат открыт на экране сейчас (nil — никакой / приложение не активно).
/// Читается из willPresent, поэтому под замком, а не @MainActor.
enum VisibleChat {
    private static let lock = NSLock()
    private static var current: Int?
    static var orderId: Int? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}

/// completionHandler фонового push вызывается ровно один раз, из любого потока.
final class FetchCompletionOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UIBackgroundFetchResult) -> Void)?
    init(_ handler: @escaping (UIBackgroundFetchResult) -> Void) { self.handler = handler }
    func call(_ result: UIBackgroundFetchResult) {
        lock.lock()
        let h = handler
        handler = nil
        lock.unlock()
        h?(result)
    }
}

/// Заказ из push, тапнутого без сессии: открываем после входа, но только тому, кому
/// push адресован (user_id из payload или последний вошедший). Другому — забываем.
/// Сбрасывается при использовании, явном выходе и через 24 часа.
enum PendingOrderPush {
    private static var pending: (id: Int, uid: Int, at: Date)?

    static func remember(_ id: Int, userId: Int) { pending = (id, userId, Date()) }
    static func clear() { pending = nil }

    /// Вызывать на главном потоке при смене статуса входа.
    static func consumeIfLoggedIn() {
        guard let p = pending else { return }
        if Date().timeIntervalSince(p.at) > 24 * 3600 { pending = nil; return }
        guard Session.shared.isLoggedIn else { return }
        pending = nil
        let me = UserDefaults.standard.integer(forKey: AuthLastUser.key)
        if p.uid > 0 && me != p.uid { return }
        let id = p.id
        // Дадим экрану входа закрыться.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard Session.shared.isLoggedIn else { return }
            let nav = NavCoordinator.shared
            nav.revealForPush(closeAll: true) { nav.pendingOrderDetail = id }
        }
    }
}
