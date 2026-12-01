import Foundation
import Combine

/// Файловый кэш последних ответов GET для работы без сети.
///
/// Что кэшируется (список ниже, только GET и только чтение): главная, список заведений,
/// меню заведения, «Мои заказы» (список), профиль. Оформление заказа, корзина и
/// деньги кэш не используют: такие запросы идут с `fresh: true`.
///
/// Сырой ответ сервера лежит в Caches (система вправе очистить его сама).
/// Ключ — адрес со всеми параметрами плюс признак «вошёл / гость».
/// Чистится при выходе из аккаунта и смене города.
final class OfflineCache: ObservableObject {
    static let shared = OfflineCache()

    /// Время сохранения данных, показанных из кэша прямо сейчас. nil — экран свежий.
    @Published private(set) var staleAt: Date?

    /// Заголовок-пометка «этот запрос кэш не использует» (на сервер не уходит).
    static let freshHeader = "X-YM-Fresh"

    private let queue = DispatchQueue(label: "ru.marketplace.offlinecache")
    private let maxAge: TimeInterval = 14 * 24 * 3600
    private let dir: URL? = {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let d = base.appendingPathComponent("OfflineResponses", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private init() {
        // При запуске: выбрасываем просроченное и держим не больше 300 файлов / 50 МБ.
        let d = dir
        let age = maxAge
        queue.async { Self.trim(dir: d, maxAge: age) }
    }

    private static func trim(dir: URL?, maxAge: TimeInterval) {
        guard let dir = dir else { return }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        var items: [(url: URL, at: Date, size: Int)] = []
        let now = Date()
        for f in files {
            let v = try? f.resourceValues(forKeys: Set(keys))
            let at = v?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(at) >= maxAge { try? fm.removeItem(at: f); continue }
            items.append((f, at, v?.fileSize ?? 0))
        }
        items.sort { $0.at < $1.at }   // старые первыми
        var count = items.count
        var total = items.reduce(0) { $0 + $1.size }
        let maxCount = 300
        let maxBytes = 50 * 1024 * 1024
        var i = 0
        while (count > maxCount || total > maxBytes) && i < items.count {
            try? fm.removeItem(at: items[i].url)
            count -= 1
            total -= items[i].size
            i += 1
        }
    }

    // MARK: - Что можно кэшировать

    /// Путь (без ведущего «/») из белого списка. Только чтение витрины и своих списков.
    static func isCacheable(path: String) -> Bool {
        let p = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let exact: Set<String> = [
            "api/v1/recommendations", "api/v1/popular", "api/v1/banners", "api/v1/cities",
            "api/v1/org-categories/with-counts", "api/v1/categories",
            "api/v1/shops", "api/v1/organizations", "api/v1/orders", "api/v1/profile"
        ]
        if exact.contains(p) { return true }
        // api/v1/shops/{slug}, .../products, .../services
        let parts = p.split(separator: "/").map(String.init)
        if parts.count == 4, parts[0] == "api", parts[1] == "v1", parts[2] == "shops" { return true }
        if parts.count == 5, parts[0] == "api", parts[1] == "v1", parts[2] == "shops",
           parts[4] == "products" || parts[4] == "services" { return true }
        return false
    }

    static func isCacheable(_ req: URLRequest) -> Bool {
        guard (req.httpMethod ?? "GET") == "GET",
              req.value(forHTTPHeaderField: freshHeader) == nil,
              let url = req.url else { return false }
        return isCacheable(path: url.path)
    }

    // MARK: - Чтение и запись

    private func fileURL(_ req: URLRequest) -> URL? {
        guard let dir = dir, let url = req.url else { return nil }
        let auth = req.value(forHTTPHeaderField: "Authorization") == nil ? "g" : "u"
        let key = auth + "|" + url.absoluteString
        return dir.appendingPathComponent(Self.hash(key) + ".json")
    }

    /// FNV-1a 64 бита: стабильный между запусками (hashValue у String другой при каждом).
    private static func hash(_ s: String) -> String {
        var h: UInt64 = 14695981039346656037
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 16)
    }

    /// Поколение кэша: растёт при clearAll(). Запрос, начатый до выхода из аккаунта / смены города,
    /// не должен записать свой ответ уже ПОСЛЕ очистки (иначе чужие данные пережили бы выход).
    private let genLock = NSLock()
    private var gen = 0
    var generation: Int { genLock.lock(); defer { genLock.unlock() }; return gen }

    func store(_ data: Data, for req: URLRequest, generation startedAt: Int? = nil) {
        guard let f = fileURL(req) else { return }
        if let g = startedAt, g != generation { return }
        queue.async { try? data.write(to: f, options: .atomic) }
    }

    /// Битый сохранённый ответ (не разобрался) — удаляем, чтобы не падать на нём каждый раз.
    func remove(for req: URLRequest) {
        guard let f = fileURL(req) else { return }
        queue.async { try? FileManager.default.removeItem(at: f) }
    }

    /// Сохранённый ответ и время сохранения; старше двух недель не отдаём.
    func read(for req: URLRequest) -> (data: Data, at: Date)? {
        guard let f = fileURL(req) else { return nil }
        return readFile(f)
    }

    /// Чтение БЕЗ общей очереди: раньше queue.sync из async-кода держал поток пула,
    /// пока очередь занята записью/обрезкой. Запись атомарная (.atomic) — читатель видит
    /// файл целиком (старый или новый). Пока очистка (clearAll) ещё не дошла до диска,
    /// отдаём «пусто», чтобы данные прежнего аккаунта не пережили выход.
    private func readFile(_ f: URL) -> (data: Data, at: Date)? {
        if isClearing { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
              let at = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(at) < maxAge,
              let data = try? Data(contentsOf: f), !data.isEmpty else { return nil }
        return (data, at)
    }

    /// Счётчик незавершённых очисток (clearAll): >0 — на диске ещё могут лежать старые файлы.
    private var clearing = 0
    private var isClearing: Bool { genLock.lock(); defer { genLock.unlock() }; return clearing > 0 }

    // MARK: - Свои данные раздела по строковому ключу (лента «Мой город», черновик записи)
    // Лежат в той же папке: clearAll() (выход, смена города) и trim() (срок, размер) их тоже чистят.
    // raw()-запросы CityAPI идут мимо perform(), поэтому общий белый список isCacheable для них не работает.

    private func keyedURL(_ key: String) -> URL? {
        guard let dir = dir else { return nil }
        return dir.appendingPathComponent("k" + Self.hash(key) + ".json")
    }

    /// generation — поколение кэша на старте запроса: после выхода/смены города (clearAll) ответ не сохраняем.
    func storeKeyed(_ data: Data, key: String, generation startedAt: Int? = nil) {
        guard let f = keyedURL(key) else { return }
        if let g = startedAt, g != generation { return }
        queue.async { try? data.write(to: f, options: .atomic) }
    }

    func readKeyed(key: String) -> (data: Data, at: Date)? {
        guard let f = keyedURL(key) else { return nil }
        return readFile(f)
    }

    func removeKeyed(key: String) {
        guard let f = keyedURL(key) else { return }
        queue.async { try? FileManager.default.removeItem(at: f) }
    }

    func clearAll() {
        genLock.lock(); gen += 1; clearing += 1; genLock.unlock()
        let d = dir
        queue.async { [weak self] in
            defer { if let s = self { s.genLock.lock(); s.clearing -= 1; s.genLock.unlock() } }
            guard let dir = d,
                  let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
            for f in files { try? FileManager.default.removeItem(at: f) }
        }
        markFresh()
    }

    // MARK: - Пометка «данные из кэша»

    func markStale(_ at: Date) {
        DispatchQueue.main.async { if self.staleAt != at { self.staleAt = at } }
    }
    func markFresh() {
        DispatchQueue.main.async { if self.staleAt != nil { self.staleAt = nil } }
    }

    /// Один форматтер на всё время жизни (создание DateFormatter дорогое); зовут с главного потока.
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "HH:mm"
        return f
    }()
    static func timeText(_ d: Date) -> String {
        timeFormatter.string(from: d)
    }
}
