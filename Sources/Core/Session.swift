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
            if wasLoggedIn { Push.shared.unregisterSilently() }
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
                })
        }
    }
    private var unlockObservers: [NSObjectProtocol] = []

    /// Только «пустое» состояние: явный выход стирает и Keychain, поэтому
    /// вышедший аккаунт отсюда не вернётся.
    /// Явный выход в этом запуске: токен из связки ключей не возвращаем, даже
    /// если запоздалое обновление токена успело его туда записать.
    private var signedOutExplicitly = false
    private func restoreIfLocked() {
        guard !signedOutExplicitly else { return }
        TokenStore.prepareInstall()
        if token == nil, let t = TokenStore.access, !t.isEmpty { token = t }
        if cityId == nil {
            let c = UserDefaults.standard.integer(forKey: "cityId")
            if c != 0 { cityId = c; cityName = cityName ?? UserDefaults.standard.string(forKey: "cityName") }
        }
    }
    /// refresh — токен продления (30 дней): API тихо обновляет access при 401 (security-аудит).
    func signIn(_ token: String, refresh: String? = nil) {
        signedOutExplicitly = false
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
    func signOut(clearLocalData: Bool = false) {
        signedOutExplicitly = true
        let wasLoggedIn = token != nil
        if clearLocalData { PendingOrderPush.clear() }
        OfflineCache.shared.clearAll()   // списки и профиль прежнего аккаунта не должны пережить выход
        accountEpoch += 1
        token = nil
        TokenStore.clear()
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
            // «Чат города»: кэш комнат и черновики в UserDefaults. Подписка кэша на выход
            // появляется только при первом открытии чата — без него черновики достались бы следующему.
            CityChatCache.shared.clear()
            CityChatMuteStore.shared.resetMemory()   // П-93: беззвучные комнаты — только память; диск по uid (401 → вход того же человека)
            CityComposeDraftStore.clear()   // черновик записи «Мой город» — свой файл, не в кэше: стираем явно
            // Выбранный в этом запуске адрес оформления — только память; последний использованный
            // на диске привязан к uid (401 → вход того же человека получит его снова).
            AddressCheckoutMemo.clearMemory()
            // Виджеты и Live Activity заказа прежнего аккаунта: раньше чистились только
            // вкладкой «Заказы» (создаётся лениво) — без её открытия оставались на экране блокировки.
            Task { @MainActor in OrderWidgetBridge.clear() }
            // Уведомления и значок прежнего аккаунта («заказ готов», текст переписки) — при ЛЮБОМ
            // выходе вошедшего, в том числе по 401: иначе следующий вошедший читал бы их на экране
            // блокировки. Гостевой 401 сюда не попадает (wasLoggedIn = false).
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
            Task { @MainActor in AppDelegate.clearBadge() }
        }
        if wasLoggedIn && clearLocalData {
            CityChatMuteStore.clearAll()   // П-93: явный выход / удаление аккаунта — беззвучные комнаты и с диска
            AddressCheckoutMemo.clear()    // явный выход / удаление аккаунта — последний адрес и с диска
            GroupCartMemory.forget()       // последний общий заказ (по uid; 401 того же человека его не стирает)
            Task { @MainActor in
                Cart.shared.clear()
                // AT-7: неотвеченную бронь жилья прежнего аккаунта не повторяем.
                LodgingPendingStore.clearAll()
                SearchHistoryStore.clear()
                CityFindHistory.clear()
                RecentStore.clear()
                // Комментарий к заказу и номер стола прежнего человека (черновик
                // оформления) не должны подставиться следующему.
                CheckoutDraft.clear()
            }
        }
    }
}
