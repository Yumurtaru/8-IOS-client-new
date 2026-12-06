import Foundation

/// Круг Х (idem Х1/Х2): исходящая очередь переписки с заведением и по объявлению на диске.
/// На каждое сообщение — запись {clientId, text, ts} (сутки, по пользователю и диалогу «shop-<id>» / «ad-<id>»).
/// Пишется ДО отправки, снимается при успехе или окончательном отказе; недоставленное после выхода с экрана
/// возвращается пузырём «Не отправлено · Повторить» с тем же clientId (сервер по нему не создаст дубль).
/// Очищается при выходе / смене аккаунта.
enum ThreadOutbox {
    struct Item: Codable, Equatable {
        let clientId: String
        let text: String
        let ts: Double
    }

    private static let storeKey = "thread_outbox_v1"
    private static let ttl: TimeInterval = 24 * 3600

    private static var uid: Int { UserDefaults.standard.integer(forKey: "auth_last_user_id") }
    private static func slot(_ thread: String) -> String { "\(uid)-\(thread)" }

    private static func readAll() -> [String: [Item]] {
        guard let d = UserDefaults.standard.data(forKey: storeKey),
              let m = try? JSONDecoder().decode([String: [Item]].self, from: d) else { return [:] }
        return m
    }

    private static func writeAll(_ m: [String: [Item]]) {
        if m.isEmpty { UserDefaults.standard.removeObject(forKey: storeKey); return }
        if let d = try? JSONEncoder().encode(m) { UserDefaults.standard.set(d, forKey: storeKey) }
    }

    /// Живые записи диалога в порядке постановки.
    static func load(_ thread: String) -> [Item] {
        guard uid > 0 else { return [] }
        let now = Date().timeIntervalSince1970
        return (readAll()[slot(thread)] ?? []).filter { now - $0.ts <= ttl }
    }

    /// Записать до отправки (повторная запись того же clientId не дублируется).
    static func add(_ thread: String, clientId: String, text: String) {
        guard uid > 0 else { return }
        let now = Date().timeIntervalSince1970
        var m = readAll().mapValues { $0.filter { now - $0.ts <= ttl } }.filter { !$0.value.isEmpty }
        var list = m[slot(thread)] ?? []
        if !list.contains(where: { $0.clientId == clientId }) {
            list.append(Item(clientId: clientId, text: text, ts: now))
        }
        m[slot(thread)] = list
        writeAll(m)
    }

    static func remove(_ thread: String, clientIds: Set<String>) {
        guard uid > 0, !clientIds.isEmpty else { return }
        var m = readAll()
        let k = slot(thread)
        guard let list = m[k] else { return }
        let rest = list.filter { !clientIds.contains($0.clientId) }
        m[k] = rest.isEmpty ? nil : rest
        writeAll(m)
    }

    static func remove(_ thread: String, clientId: String) { remove(thread, clientIds: [clientId]) }

    static func clearAll() { UserDefaults.standard.removeObject(forKey: storeKey) }
}
