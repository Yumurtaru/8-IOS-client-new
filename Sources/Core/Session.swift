import Foundation
import Combine
import UIKit
import UserNotifications


final class Session: ObservableObject {
    static let shared = Session()
    @Published private(set) var token: String?
    @Published var cityId: Int? {
        didSet {
            UserDefaults.standard.set(cityId ?? 0, forKey: "cityId")
            // Город сменился — сообщаем серверу вместе с push-токеном, иначе
            // уведомления о новых заведениях продолжат приходить по старому
            // городу. Вызов идемпотентен и молча выходит, если вход не сделан.
            guard cityId != oldValue else { return }
            OfflineCache.shared.clearAll()   // кэш витрины прежнего города не показываем
            Task { await Push.shared.registerIfPossible() }
            // Вошедшему — ещё и в профиль (POST profile/city). Молча: ошибка не мешает, локальный выбор остаётся.
            if let id = cityId, id > 0, token != nil {
                Task { try? await API.shared.postVoid("api/v1/profile/city", body: ["city_id": id]) }
            }
        }
    }
    @Published var cityName: String? { didSet { UserDefaults.standard.set(cityName, forKey: "cityName") } }

    var isLoggedIn: Bool { token != nil }
    /// Растёт при каждом входе и выходе: экраны кладут его в ключ загрузки, чтобы данные
    /// прежнего аккаунта (лента «Мой город», лайки, «На проверке») не пережили смену человека.
    @Published private(set) var accountEpoch = 0
    /// Круг Д: вход слетел по 401 — корень показывает «Сессия истекла — войдите снова» (SessionExpiredHost).
    @Published var sessionExpired = false

    private init() {
        TokenStore.prepareInstall()   // новая установка — стереть вход прежней (Keychain переживает удаление)
        token = TokenStore.access
        let c = UserDefaults.standard.integer(forKey: "cityId"); cityId = c == 0 ? nil : c
        cityName = UserDefaults.standard.string(forKey: "cityName")
        // При 401 (истёкший токен) аккуратно выходим из аккаунта.
        // П-28.6: истекла именно сессия вошедшего (не гость) — после выхода
        // гасим push-токен этого телефона на сервере (без ожидания ответа).
        API.shared.onUnauthorized = { [weak self] in
            // 401 на запрос гостя (токена в памяти нет — например, запуск в фоне до первой
            // разблокировки, Keychain ещё закрыт): выходить не из чего. Раньше signOut стирал
            // Keychain и запрещал restoreIfLocked — сохранённый вход терялся.
            guard self?.token != nil else { return }
            let wasLoggedIn = self?.token != nil
            self?.signOut()
            if wasLoggedIn { self?.sessionExpired = true; Push.shared.unregisterSilently() }
        }
        // Запуск в фоне до первой разблокировки после перезагрузки (push, прогрев
        // iOS): Keychain и настройки ещё закрыты, токен читался как nil — и до
        // выгрузки приложения человек выглядел вышедшим, хотя вход сохранён.
        // Перечитываем, когда данные стали доступны / приложение стало активным.
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification,
                     UIApplication.didBecomeActiveNotification] {
            unlockObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.restoreIfLocked()
                    // Отвязка push после явного выхода без сети — досылаем (только пока никто не вошёл).
                    Push.shared.retryPendingUnbind()
                    if name == UIApplication.didBecomeActiveNotification { self?.seedLastUserIfNeeded() }
                })
        }
    }
    private var unlockObservers: [NSObjectProtocol] = []

    /// Вход сделан в старой версии и профиль с тех пор не открывали: id вошедшего (AuthLastUser)
    /// неизвестен. Тогда после выхода по 401 вход другого человека не узнавал смену и оставлял ему
    /// корзину и черновики прежнего. Один запрос профиля (тот же GET api/v1/profile, что во вкладке
    /// «Профиль») — только если вход есть, а id не записан; id известен — запросов нет.
    private var lastUserSeeding = false
    private var lastUserSeedDone = false
    private func seedLastUserIfNeeded() {
        guard token != nil, !lastUserSeeding, !lastUserSeedDone,
              UserDefaults.standard.integer(forKey: AuthLastUser.key) == 0 else { return }
        lastUserSeeding = true
        let epoch = accountEpoch
        Task { @MainActor [weak self] in
            let p: Profile? = try? await API.shared.get("api/v1/profile")
            guard let self else { return }
            self.lastUserSeeding = false
            // Пока шёл запрос, человек мог выйти или войти другим (accountEpoch растёт) — чужой id не пишем.
            guard let p, self.token != nil, self.accountEpoch == epoch else { return }
            self.lastUserSeedDone = true   // ответ получен: в этом запуске больше не спрашиваем
            AuthLastUser.seed(p.id)        // пишет, только если id всё ещё не записан
        }
    }

    /// Только «пустое» состояние: явный выход стирает и Keychain, поэтому
    /// вышедший аккаунт отсюда не вернётся.
    /// Явный выход в этом запуске: токен из связки ключей не возвращаем, даже
    /// если запоздалое обновление токена успело его туда записать.
    private var signedOutExplicitly = false
    private func restoreIfLocked() {
        guard !signedOutExplicitly else { return }
        TokenStore.prepareInstall()
        if token == nil, let t = TokenStore.access, !t.isEmpty {
            token = t
            // Круг Л: вход восстановлен (запуск в фоне до разблокировки) — корневая задача уже отработала
            // с пустым входом, поэтому токен push отправляем сейчас (повтор той же связки отсекается внутри).
            Task { await Push.shared.registerIfPossible() }
        }
        if cityId == nil {
            let c = UserDefaults.standard.integer(forKey: "cityId")
            if c != 0 { cityId = c; cityName = cityName ?? UserDefaults.standard.string(forKey: "cityName") }
        }
    }
    /// refresh — токен продления (30 дней): API тихо обновляет access при 401 (security-аудит).
    func signIn(_ token: String, refresh: String? = nil) {
        signedOutExplicitly = false
        sessionExpired = false
        AppleSignInState.forget()   // П-110: новый вход — Apple id прежнего стираем (AuthView запомнит свой после finish)
        // Вошли — отложенная отвязка push прежнего выхода больше не нужна (иначе отвязала бы нового человека).
        Push.shared.clearPendingUnbind()
        accountEpoch += 1
        self.token = token
        TokenStore.access = token
        if let r = refresh, !r.isEmpty { TokenStore.refresh = r }
        // После входа: спросить разрешение на push (если ещё не спрашивали) и отправить
        // device-токен на бэкенд — токен привязывается к вошедшему пользователю.
        Push.shared.requestAuthorization()
        Task { await Push.shared.registerIfPossible() }
    }
    /// clearLocalData — только для явного выхода и удаления аккаунта. При
    /// истёкшей сессии (401) корзина остаётся: человек просто войдёт снова.
    /// Номер неподтверждённой оплаты Plus убирается при любом выходе: он
    /// привязан к человеку (подписку после оплаты всё равно включит сервер
    /// по уведомлению ЮKassa).
    /// accountDeleted — удаление аккаунта: ещё и записи этого человека, которые явный выход
    /// оставляет на телефоне по uid (беззвучные комнаты «Чата города»).
    func signOut(clearLocalData: Bool = false, accountDeleted: Bool = false) {
        signedOutExplicitly = true
        if clearLocalData { sessionExpired = false }
        let wasLoggedIn = token != nil
        if clearLocalData { PendingOrderPush.clear() }
        Task { @MainActor in CartV2Menu.clear() }   // Круг Ц: меню заведений прежнего аккаунта — из памяти
        OfflineCache.shared.clearAll()   // списки и профиль прежнего аккаунта не должны пережить выход
        accountEpoch += 1
        DeliveryGeo.reset()   // Волна 2: координаты адреса прежнего человека («Акции рядом») не переживают выход
        token = nil
        TokenStore.clear()
        AppleSignInState.forget()   // П-110: Apple user id прежнего входа не переживает выход
        CardSecretStore.clear()   // К-57: секрет одноразового QR карты — из Keychain
        BonusCardCache.code = nil; BonusCardCache.balance = nil
        API.clearCookies()   // cookie прежних версий не должны пережить выход
        // Корзина, история поиска и «недавно смотрели» лежат на телефоне. Раньше
        // следующий вошедший видел всё это от прежнего владельца, а первая правка
        // корзины уходила на сервер «брошенной корзиной» уже от его имени.
        // Только для настоящего выхода: onUnauthorized зовёт signOut и у гостя,
        // и случайный 401 не должен стирать гостю корзину.
        // Номер платежа Плюс привязан к человеку — убираем при любом выходе
        // (и по истёкшей сессии): иначе следующий вошедший активировал бы чужой.
        if wasLoggedIn {
            UserDefaults.standard.removeObject(forKey: "plus_pending_payment_id")
            UserDefaults.standard.removeObject(forKey: "plus_pending_payment_at")
            // Spotlight: заказы, заведения и товары прежнего человека не должны остаться в поиске iPhone.
            SpotlightIndex.clearAll()
            ReviewPrompt.clearAccountData()
            // Круг Т: неотправленные события посещений прежнего человека не уходят от имени следующего.
            Task.detached(priority: .utility) { await VisitEvents.shared.reset() }
            // «Чат города»: сообщения в памяти кэша забывает его подписка на выход. Черновики и
            // неотправленное на диске при 401 остаются (тот же человек войдёт и продолжит):
            // стираются явным выходом ниже, а входом ДРУГОГО — в AuthLastUser.switchTo.
            CityChatMuteStore.shared.resetMemory()   // П-93: беззвучные комнаты — только память; диск по uid (401 → вход того же человека)
            // Черновик записи «Мой город» помечен uid: при 401 остаётся тому же человеку; стирают явный
            // выход (ниже) и вход другого (AuthLastUser.switchTo).
            // Выбранный в этом запуске адрес оформления — только память; последний использованный
            // на диске привязан к uid (401 → вход того же человека получит его снова).
            AddressCheckoutMemo.clearMemory()
            // Виджеты и Live Activity заказа прежнего аккаунта: раньше чистились только
            // вкладкой «Заказы» (создаётся лениво) — без её открытия оставались на экране блокировки.
            // Live Activity заказа в пути при 401 не завершаем: после входа того же человека
            // она бы уже не вернулась. Завершает её явный выход (ниже), а вход другого — AuthLastUser.switchTo.
            if !clearLocalData { Task { @MainActor in OrderWidgetBridge.clear(endLiveActivities: false) } }
            // Уведомления и значок прежнего аккаунта («заказ готов», текст переписки) — при ЛЮБОМ
            // выходе вошедшего, в том числе по 401: иначе следующий вошедший читал бы их на экране
            // блокировки. Гостевой 401 сюда не попадает (wasLoggedIn = false).
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
            Task { @MainActor in AppDelegate.clearBadge() }
        }
        // Явный выход / удаление — даже если токена уже нет: пока «Выйти» ждал ответ auth/logout
        // (до 3 с), мог прийти 401 и onUnauthorized уже вызвал signOut() без очистки. Тогда при
        // условии wasLoggedIn здесь ничего не стиралось, а forget() обнулял id — и вход другого
        // человека (prev == 0) тоже не чистил. Зовут только «Выйти» и «Удалить аккаунт».
        if clearLocalData {
            // Виджеты и Live Activity заказа — с экрана блокировки.
            Task { @MainActor in OrderWidgetBridge.clear() }
            // «Чат города»: черновики, ответы и «Не отправлено» с диска — только явным выходом.
            CityChatCache.shared.clear()
            CityComposeDraftStore.clear()   // черновик записи «Мой город» — свой файл, не в кэше
            CourierSignupDraft.clearAll()   // анкета «Стать курьером»: поля и снимки лица и прав
            // П-93: беззвучные комнаты лежат на диске по uid — другой вошедший их не видит. Явный выход
            // их не стирает: иначе пропал бы прежний уровень, и на старом сервере комната осталась бы
            // «Ничего» навсегда. Стираем только при удалении аккаунта (uid ещё записан: forget — после).
            if accountDeleted {
                CityChatMuteStore.clear(uid: UserDefaults.standard.integer(forKey: AuthLastUser.key))
            }
            AddressCheckoutMemo.clear()    // явный выход / удаление аккаунта — последний адрес и с диска
            GroupCartMemory.forget()       // последний общий заказ (по uid; 401 того же человека его не стирает)
            Task { @MainActor in
                Cart.shared.clear()
                // AT-7: неотвеченную бронь жилья прежнего аккаунта не повторяем.
                LodgingPendingStore.clearAll()
                SearchHistoryStore.clear()
                CityFindHistory.clear()
                RecentStore.clear()
                OrderChatDraft.clearAll()
                ThreadOutbox.clearAll()
                PDExportFile.purge()
                // Комментарий к заказу и номер стола прежнего человека (черновик
                // оформления) не должны подставиться следующему.
                CheckoutDraft.clear()
            }
        }
    }
}
