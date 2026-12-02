import Foundation

/// Круг Е (permissions №4): черновик анкеты «Стать курьером».
///
/// iOS завершает приложение, когда в «Настройках» меняют доступ к камере («Нет доступа к камере» → «Открыть настройки»).
/// Раньше вся анкета жила только в @State, и после возврата человек видел пустую форму без фото. Теперь поля лежат в
/// UserDefaults (ключ по id вошедшего), снимки лица и прав — файлами в Caches с защитой .completeFileProtection.
/// Восстанавливается, если черновику не больше суток. Стирается: заявка отправлена, «Выйти», вход другим аккаунтом.
struct CourierSignupDraftData: Codable, Equatable {
    var fullName = ""
    var cityId = 0
    var cityName = ""
    var carModel = ""
    var carColor = ""
    var carPlate = ""
    var selfEmployed = false
    var consentPd = false
    var consentRules = false
    var noPassengers = false
}

/// Терпимое чтение: синтезированный init(from:) требует КАЖДЫЙ ключ даже у полей со значением по умолчанию —
/// черновик прежней версии (без нового поля или с другим типом значения) не читался бы и анкета пропадала.
/// Недостающее или не того типа поле берёт значение по умолчанию. Формат записи не меняется.
extension CourierSignupDraftData {
    enum CodingKeys: String, CodingKey {
        case fullName, cityId, cityName, carModel, carColor, carPlate
        case selfEmployed, consentPd, consentRules, noPassengers
    }

    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func str(_ k: CodingKeys) -> String { (try? c.decode(String.self, forKey: k)) ?? "" }
        func flag(_ k: CodingKeys) -> Bool { (try? c.decode(Bool.self, forKey: k)) ?? false }
        fullName = str(.fullName)
        cityId = (try? c.decode(Int.self, forKey: .cityId)) ?? 0
        cityName = str(.cityName)
        carModel = str(.carModel); carColor = str(.carColor); carPlate = str(.carPlate)
        selfEmployed = flag(.selfEmployed); consentPd = flag(.consentPd)
        consentRules = flag(.consentRules); noPassengers = flag(.noPassengers)
    }
}

private struct CourierSignupDraftEnvelope: Codable {
    let savedAt: Double
    let data: CourierSignupDraftData
}

enum CourierSignupDraft {
    /// Черновик и снимки старше суток не восстанавливаем (и стираем).
    static let maxAge: TimeInterval = 24 * 3600
    private static let prefix = "buyer.courier_apply_draft."
    private static let kinds: Set<String> = ["photo", "license"]

    /// Id вошедшего: тот же, что запоминает вход (AuthLastUser). 0 — неизвестен, черновик не ведём.
    static var currentUserId: Int { UserDefaults.standard.integer(forKey: "auth_last_user_id") }

    private static func key(userId: Int) -> String { prefix + String(userId) }

    /// Время снимка — в UserDefaults, а не дата файла (даты файлов — «API с обязательной причиной» Apple).
    private static func photoKey(kind: String, userId: Int) -> String { key(userId: userId) + "." + kind }

    private static var root: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CourierSignupDraft", isDirectory: true)
    }

    private static func folder(userId: Int) -> URL? {
        root?.appendingPathComponent(String(userId), isDirectory: true)
    }

    private static func photoURL(kind: String, userId: Int) -> URL? {
        guard kinds.contains(kind) else { return nil }
        return folder(userId: userId)?.appendingPathComponent(kind + ".jpg")
    }

    private static func fresh(_ date: Date?) -> Bool {
        guard let d = date else { return false }
        return abs(Date().timeIntervalSince(d)) <= maxAge
    }

    // MARK: Поля формы

    static func save(_ data: CourierSignupDraftData, userId: Int) {
        guard userId > 0 else { return }
        let env = CourierSignupDraftEnvelope(savedAt: Date().timeIntervalSince1970, data: data)
        guard let raw = try? JSONEncoder().encode(env) else { return }
        UserDefaults.standard.set(raw, forKey: key(userId: userId))
    }

    /// Черновик не старше суток; старый или испорченный — стираем.
    static func load(userId: Int) -> CourierSignupDraftData? {
        guard userId > 0, let raw = UserDefaults.standard.data(forKey: key(userId: userId)) else { return nil }
        guard let env = try? JSONDecoder().decode(CourierSignupDraftEnvelope.self, from: raw),
              fresh(Date(timeIntervalSince1970: env.savedAt)) else {
            UserDefaults.standard.removeObject(forKey: key(userId: userId))
            return nil
        }
        return env.data
    }

    // MARK: Снимки (вызывать не с главного потока)

    /// Готовый JPEG снимка (лицо — "photo", права — "license").
    static func savePhoto(_ data: Data, kind: String, userId: Int) {
        guard userId > 0, let dir = folder(userId: userId), let url = photoURL(kind: kind, userId: userId) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                attributes: [.protectionKey: FileProtectionType.complete])
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: photoKey(kind: kind, userId: userId))
        } catch {
            try? fm.removeItem(at: url)
        }
    }

    /// Снимок не старше суток; старый — стираем.
    static func loadPhoto(kind: String, userId: Int) -> Data? {
        guard userId > 0, let url = photoURL(kind: kind, userId: userId) else { return nil }
        let fm = FileManager.default
        let pk = photoKey(kind: kind, userId: userId)
        guard fm.fileExists(atPath: url.path) else {
            UserDefaults.standard.removeObject(forKey: pk)
            return nil
        }
        let saved = UserDefaults.standard.object(forKey: pk) as? Double
        guard fresh(saved.map { Date(timeIntervalSince1970: $0) }),
              let data = try? Data(contentsOf: url), !data.isEmpty else {
            try? fm.removeItem(at: url)
            UserDefaults.standard.removeObject(forKey: pk)
            return nil
        }
        return data
    }

    // MARK: Стирание

    /// Заявка отправлена — черновик этого человека больше не нужен.
    static func clear(userId: Int) {
        guard userId > 0 else { return }
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: key(userId: userId))
        for kind in kinds { defaults.removeObject(forKey: photoKey(kind: kind, userId: userId)) }
        if let dir = folder(userId: userId) { try? FileManager.default.removeItem(at: dir) }
    }

    /// «Выйти» / «Удалить аккаунт» / вход другого человека — все черновики на телефоне.
    static func clearAll() {
        let defaults = UserDefaults.standard
        for k in defaults.dictionaryRepresentation().keys where k.hasPrefix(prefix) {
            defaults.removeObject(forKey: k)
        }
        if let r = root { try? FileManager.default.removeItem(at: r) }
    }
}
