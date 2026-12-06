import Foundation
import UIKit

final class Push {
    static let shared = Push()
    /// FCM-токен: пишет Firebase-делегат, читают задачи регистрации — доступ под замком.
    private var _fcmToken: String?
    var fcmToken: String? {
        get { keyLock.lock(); defer { keyLock.unlock() }; return _fcmToken }
        set { keyLock.lock(); defer { keyLock.unlock() }; _fcmToken = newValue }
    }
    /// Ключ связки, которая отправляется прямо сейчас: второй вызов с тем же ключом
    /// не шлёт повторный POST push/register (проверка и запись раньше были неатомарны).
    private var _inFlightKey: String?
    /// Последняя успешно отправленная связка токен + город + вход: повторять нечего.
    private var _lastRegisteredKey: String?
    private let keyLock = NSLock()
    /// Доступ под замком: register зовут и из AppDelegate, и из Session, и из задач.
    private var lastRegisteredKey: String? {
        get { keyLock.lock(); defer { keyLock.unlock() }; return _lastRegisteredKey }
        set { keyLock.lock(); defer { keyLock.unlock() }; _lastRegisteredKey = newValue }
    }

    /// Круг Т: идущая отвязка (push/unregister). Регистрация нового входа ждёт её завершения,
    /// иначе запоздавший unregister гасил токен уже нового аккаунта (ловушка №10).
    private var _unbindTask: Task<Void, Never>?
    private func currentUnbind() -> Task<Void, Never>? {
        keyLock.lock(); defer { keyLock.unlock() }
        return _unbindTask
    }
    /// Круг Т: прочитать прежнюю отвязку и записать новую под ОДНИМ замком — две одновременные отвязки
    /// встают цепочкой, а не обе за одной и той же прежней (тогда регистрация ждала бы только последнюю).
    private func chainUnbind(_ make: (Task<Void, Never>?) -> Task<Void, Never>) {
        keyLock.lock(); defer { keyLock.unlock() }
        _unbindTask = make(_unbindTask)
    }

    /// false — эта связка уже отправлена или отправляется; true — помечена «летит».
    private func beginRegister(_ key: String) -> Bool {
        keyLock.lock(); defer { keyLock.unlock() }
        if key == _lastRegisteredKey || key == _inFlightKey { return false }
        _inFlightKey = key
        return true
    }
    private func endRegister(_ key: String) {
        keyLock.lock(); defer { keyLock.unlock() }
        if _inFlightKey == key { _inFlightKey = nil }
    }

    /// Запросить разрешение на уведомления (вызывать после входа / в настройках).
    func requestAuthorization() {
        AppDelegate.askPushAuth()
    }

    /// Отправить токен на бэкенд (если вошли и токен получен).
    /// Вместе с токеном уходит выбранный город: по нему приходят уведомления
    /// о новых заведениях в городе клиента.
    func registerIfPossible() async {
        guard fcmToken != nil, TokenStore.access != nil else { return }
        // Круг Т: дождаться отвязки прежнего выхода (потолок — таймаут запроса 15 с), потом регистрировать.
        if let u = currentUnbind() { await u.value }
        // Токен и вход перечитываем после ожидания: за это время они могли смениться.
        guard let token = fcmToken, TokenStore.access != nil else { return }
        let city = Session.shared.cityId
        let regKey = "\(token)|\(city ?? 0)|\(TokenStore.access ?? "")"
        // Проверка «уже отправлено / уже летит» и пометка «летит» — одним куском под замком.
        // (замок — в синхронных помощниках: NSLock.lock() из async-функции — предупреждение/ошибка).
        if !beginRegister(regKey) { return }
        defer { endRegister(regKey) }
        // А105: id установки — только когда файлы открыты (не до первой разблокировки):
        // иначе InstallInfo не прочитает id и поле просто не уйдёт.
        let unlocked = await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
        let devId = InstallInfo.loadDeviceId(protectedDataAvailable: unlocked)
        do {
        try await API.shared.postVoid(
            "api/v1/push/register",
            body: PushBody(token: token, platform: "ios", cityId: (city ?? 0) > 0 ? city : nil,
                           // А105: версия, сборка, id установки, модель и ОС — статистика на сайте.
                           appVersion: InstallInfo.appVersion, appBuild: InstallInfo.appBuild,
                           deviceId: devId, deviceModel: InstallInfo.deviceModel,
                           osVersion: InstallInfo.osVersion))
            lastRegisteredKey = regKey
        } catch {
            // Не отправилось — в следующий раз попробуем снова.
        }
    }

    /// П-28.6: сессия истекла (продление отказано) — гасим push-токен этого
    /// телефона на сервере, иначе уведомления прежнего входа шли бы сюда и дальше.
    /// POST api/v1/push/unregister {token} — без Authorization (сессии уже нет),
    /// ответ не ждём и не разбираем. Следующий вход снова регистрирует токен
    /// (Session.signIn → registerIfPossible), как и раньше. Старый сервер
    /// ответит 404 — это ничего не ломает.
    func unregisterSilently() {
        lastRegisteredKey = nil
        guard let token = fcmToken, !token.isEmpty else { return }
        send(unregister: token)
    }

    // ── Отложенная отвязка после явного выхода ────────────────────────────────
    // Выход без сети (или приложение уснуло до ответа): токен оставался за прежним
    // аккаунтом, и его уведомления система показывала на экране блокировки (фильтр
    // isForeign работает только на переднем плане). Запоминаем токен и досылаем
    // отвязку при каждом возврате в приложение, пока сервер не ответит 2xx.
    // Только пока никто не вошёл; вход сбрасывает отложенную отвязку.
    private static let pendingUnbindKey = "push_unbind_pending"

    func markPendingUnbind() {
        guard let t = fcmToken, !t.isEmpty else { return }
        UserDefaults.standard.set(t, forKey: Self.pendingUnbindKey)
    }

    func clearPendingUnbind() {
        UserDefaults.standard.removeObject(forKey: Self.pendingUnbindKey)
    }

    func retryPendingUnbind() {
        guard TokenStore.access == nil,
              let t = UserDefaults.standard.string(forKey: Self.pendingUnbindKey), !t.isEmpty else { return }
        send(unregister: t)
    }

    private func send(unregister token: String) {
        guard let url = URL(string: API.base + "/api/v1/push/unregister"),
              let body = try? JSONSerialization.data(withJSONObject: ["token": token]) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 15
        let key = Self.pendingUnbindKey
        // Круг Т: отвязка — одна Task, её ждёт registerIfPossible; вторая отвязка ждёт первую.
        chainUnbind { previous in Task { [weak self] in
            if let p = previous { await p.value }
            // Отдельная сессия без cookie: заголовка входа и чужих cookie здесь быть не должно.
            let s = URLSession(configuration: .ephemeral)
            var code = 0
            if let (_, resp) = try? await s.data(for: req) { code = (resp as? HTTPURLResponse)?.statusCode ?? 0 }
            s.finishTasksAndInvalidate()
            // Сервер принял (2xx; старый сервер — 404, ручки нет: тоже больше не повторяем) — отвязка выполнена.
            if (200..<300).contains(code) || code == 404,
               UserDefaults.standard.string(forKey: key) == token {
                UserDefaults.standard.removeObject(forKey: key)
            }
            // Круг Т: пока шла отвязка, человек уже вошёл — регистрацию надо повторить заново
            // (как Android Push.kt:676-690): мог успеть уйти register, который unregister погасил бы.
            if TokenStore.access != nil, let me = self {
                me.lastRegisteredKey = nil
                // Отдельной Task: registerIfPossible ждёт эту отвязку, ждать саму себя нельзя.
                Task { await me.registerIfPossible() }
            }
        } }
    }
}
