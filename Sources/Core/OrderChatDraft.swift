import Foundation

/// Круг Д (order_chat №8): черновик сообщения в чате заказа переживает «Назад» / «Закрыть» шторки.
/// Хранится на диске по пользователю и заказу сутки; очищается после отправки (пустой текст),
/// при явном выходе и при входе другого человека.
enum OrderChatDraft {
    private static let storeKey = "order_chat_drafts_v1"
    private static let ttl: TimeInterval = 24 * 3600
    private struct Entry: Codable { var text: String; var at: Double }

    private static var uid: Int { UserDefaults.standard.integer(forKey: "auth_last_user_id") }
    private static func slot(_ orderId: Int) -> String { "\(uid)-\(orderId)" }

    private static func readAll() -> [String: Entry] {
        guard let d = UserDefaults.standard.data(forKey: storeKey),
              let m = try? JSONDecoder().decode([String: Entry].self, from: d) else { return [:] }
        return m
    }
    private static func writeAll(_ m: [String: Entry]) {
        if m.isEmpty { UserDefaults.standard.removeObject(forKey: storeKey); return }
        if let d = try? JSONEncoder().encode(m) { UserDefaults.standard.set(d, forKey: storeKey) }
    }

    /// Сохранённый текст или "" (нет, устарел, другой пользователь).
    static func load(_ orderId: Int) -> String {
        guard uid > 0, let e = readAll()[slot(orderId)] else { return "" }
        if Date().timeIntervalSince1970 - e.at > ttl { return "" }
        return e.text
    }

    /// Пустой текст — черновик снят. Просроченные чужие записи заодно выбрасываются.
    static func save(_ orderId: Int, _ text: String) {
        guard uid > 0 else { return }
        let now = Date().timeIntervalSince1970
        var m = readAll().filter { now - $0.value.at <= ttl }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            m[slot(orderId)] = nil
        } else {
            m[slot(orderId)] = Entry(text: text, at: now)
        }
        writeAll(m)
    }

    // Круг Ф: тот же механизм для переписок с заведением и по объявлению (ключ — «тип-thread_id»).
    static func load(thread: String) -> String {
        guard uid > 0, let e = readAll()["\(uid)-\(thread)"] else { return "" }
        if Date().timeIntervalSince1970 - e.at > ttl { return "" }
        return e.text
    }

    static func save(thread: String, _ text: String) {
        guard uid > 0 else { return }
        let now = Date().timeIntervalSince1970
        var m = readAll().filter { now - $0.value.at <= ttl }
        let k = "\(uid)-\(thread)"
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            m[k] = nil
        } else {
            m[k] = Entry(text: text, at: now)
        }
        writeAll(m)
    }

    static func clearAll() { UserDefaults.standard.removeObject(forKey: storeKey) }
}
