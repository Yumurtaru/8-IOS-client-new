import Foundation
import Security
import UIKit

/// Токены входа (access + refresh) — в Keychain, а не в UserDefaults.
///
/// UserDefaults — это обычный plist в папке приложения: он попадает в
/// незашифрованные резервные копии iTunes/Finder, и по refresh-токену оттуда
/// можно 30 дней получать новые access-токены. Keychain с доступом
/// «после первой разблокировки, только на этом устройстве» такого не допускает.
///
/// Старые версии приложения писали токены в UserDefaults — при первом чтении
/// они переносятся в Keychain и удаляются оттуда (человеку входить заново не нужно).
enum TokenStore {
    private static let accessKey = "ru.marketplace.client.access_token"
    private static let refreshKey = "ru.marketplace.client.refresh_token"
    private static let legacyAccess = "token"
    private static let legacyRefresh = "refresh_token"

    /// Запасное хранилище в памяти: Keychain не принял запись (редко) — вход живёт до конца запуска,
    /// в UserDefaults (резервные копии) токен НЕ кладём. Следующая удачная запись его убирает.
    private static let memLock = NSLock()
    private static var memory: [String: String] = [:]
    private static func memGet(_ k: String) -> String? { memLock.lock(); defer { memLock.unlock() }; return memory[k] }
    private static func memSet(_ k: String, _ v: String?) { memLock.lock(); defer { memLock.unlock() }; memory[k] = v }

    private static var installChecked = false

    /// Первый запуск после установки: Keychain переживает удаление приложения — после переустановки
    /// вошёл бы прежний человек. Вызывать ДО первого чтения токенов (Session.init), на главном потоке.
    /// Пока данные закрыты (запуск в фоне до первой разблокировки) — не проверяем и метку не ставим.
    static func prepareInstall() {
        if installChecked { return }
        guard Thread.isMainThread, UIApplication.shared.isProtectedDataAvailable else { return }
        installChecked = true
        InstallMark.run(wipe: {
            clear()
            CardSecretStore.clear()
        })
    }

    /// Access-токен (JWT) или nil.
    static var access: String? {
        get { value(accessKey, legacy: legacyAccess) }
        set { store(newValue, key: accessKey, legacy: legacyAccess) }
    }

    /// Refresh-токен (30 дней) или nil.
    static var refresh: String? {
        get { value(refreshKey, legacy: legacyRefresh) }
        set { store(newValue, key: refreshKey, legacy: legacyRefresh) }
    }

    static func clear() {
        memSet(accessKey, nil); memSet(refreshKey, nil)
        store(nil, key: accessKey, legacy: legacyAccess)
        store(nil, key: refreshKey, legacy: legacyRefresh)
    }

    // MARK: - Keychain

    /// Кэш прочитанных из Keychain токенов: access читается на КАЖДЫЙ запрос,
    /// а SecItemCopyMatching — системный вызов. Сброс — в store/clear; nil не кэшируем
    /// (иначе пропустили бы токен, записанный другим путём). Версия защищает от
    /// гонки «чтение началось до записи, а кэш заполнился после».
    private static var cache: [String: String] = [:]
    private static var cacheVersion = 0
    private static func cacheGet(_ k: String) -> (String?, Int) {
        memLock.lock(); defer { memLock.unlock() }
        return (cache[k], cacheVersion)
    }
    private static func cachePut(_ k: String, _ v: String, ifVersion ver: Int) {
        memLock.lock(); defer { memLock.unlock() }
        if cacheVersion == ver { cache[k] = v }
    }
    private static func cacheReset() {
        memLock.lock(); defer { memLock.unlock() }
        cache.removeAll(); cacheVersion += 1
    }

    private static func value(_ key: String, legacy: String) -> String? {
        prepareInstall()
        if let m = memGet(key), !m.isEmpty { return m }
        let (cached, ver) = cacheGet(key)
        if let c = cached, !c.isEmpty { return c }
        if let v = read(key) { cachePut(key, v, ifVersion: ver); return v }
        // Перенос из старой версии: был в UserDefaults — кладём в Keychain.
        if let old = UserDefaults.standard.string(forKey: legacy), !old.isEmpty {
            if write(old, key: key) { UserDefaults.standard.removeObject(forKey: legacy) }
            return old
        }
        return nil
    }

    private static func store(_ value: String?, key: String, legacy: String) {
        cacheReset()
        defer { cacheReset() }
        UserDefaults.standard.removeObject(forKey: legacy)
        if let v = value, !v.isEmpty {
            if write(v, key: key) {
                memSet(key, nil)
            } else {
                // Keychain недоступен (крайне редко) — не теряем вход в этой сессии: держим в памяти.
                memSet(key, v)
            }
        } else {
            memSet(key, nil)
            delete(key)
        }
    }

    private static func baseQuery(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "ru.marketplace.client",
         kSecAttrAccount as String: key]
    }

    private static func read(_ key: String) -> String? {
        var q = baseQuery(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let s = String(data: data, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    @discardableResult
    private static func write(_ value: String, key: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let q = baseQuery(key)
        SecItemDelete(q as CFDictionary)
        var attrs = q
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    private static func delete(_ key: String) {
        SecItemDelete(baseQuery(key) as CFDictionary)
    }
}

/// Метка «приложение уже запускали» (как InstallMark у курьера). Есть признаки прежней версии
/// (ключи UserDefaults, файл номера установки, старые токены в UserDefaults) — это обновление: вход
/// сохраняется, метка ставится. Нет признаков — новая установка: wipe() стирает токены и секрет карты.
enum InstallMark {
    static let key = "client.installed"
    /// Ключи UserDefaults прежних версий (cityId пишется при выборе города, auth_last_user_id — при входе).
    static let priorKeys: Set<String> = ["auth_last_user_id", "cityId", "cityName", "onboarded", "token", "refresh_token"]

    /// true — новая установка: стереть Keychain.
    static func isFreshInstall(marked: Bool, defaultsKeys: [String], deviceFileExists: Bool) -> Bool {
        if marked || deviceFileExists { return false }
        return !defaultsKeys.contains { priorKeys.contains($0) }
    }

    /// Один раз (до первого чтения токенов): новая установка — wipe(), затем метка.
    static func run(defaults: UserDefaults = .standard, deviceFile: URL? = InstallInfo.fileURL, wipe: () -> Void) {
        if defaults.bool(forKey: key) { return }
        let fileExists = deviceFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if isFreshInstall(marked: false, defaultsKeys: Array(defaults.dictionaryRepresentation().keys), deviceFileExists: fileExists) {
            wipe()
        }
        defaults.set(true, forKey: key)
    }
}
