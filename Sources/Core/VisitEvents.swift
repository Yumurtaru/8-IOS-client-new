import Foundation
import SwiftUI
import UIKit

/// Круг Р (П-106): счётчик посещений — отправка событий покупателя.
/// POST api/v1/events: shop_view / product_view (с duration_ms при уходе с экрана, показ >= 1 с,
/// приложение на переднем плане), add_to_cart, checkout_start. order_placed НЕ шлём — заказ сервер берёт сам.
/// Очередь лежит на диске (Application Support/visit_events.json, переживает перезапуск), пачки до 50,
/// event_id (uuid) делает повтор безопасным, отправка — из фонового Task не чаще раза в ~30 с и при уходе
/// в фон (beginBackgroundTask). Сбой — молча; 429 — отложить; 404 (старый сервер) — до следующего запуска
/// больше не шлём. Контракт и ограничения — ОТВЕТЫ-САЙТА.md «ответ на П-106». Отдельной настройки
/// аналитики в приложении нет; личного в событиях нет (идентификатор установки — тот же device_id, что
/// уже уходит в app-version и push; сервер хранит только его HMAC).

// MARK: - Событие

struct VisitEvent: Codable, Sendable {
    var eventId: String
    var type: String
    var shopId: Int?
    var shopSlug: String?
    var productId: Int?
    var ts: Int
    var source: String?
    var durationMs: Int?
    var searchQuery: String?
    var campaign: String?
    var qty: Double?

    enum CodingKeys: String, CodingKey {
        case eventId = "event_id", type
        case shopId = "shop_id", shopSlug = "shop_slug", productId = "product_id"
        case ts, source
        case durationMs = "duration_ms", searchQuery = "search_query", campaign, qty
    }

    init(type: String, shopId: Int? = nil, shopSlug: String? = nil, productId: Int? = nil, ts: Int,
         source: String? = nil, durationMs: Int? = nil, searchQuery: String? = nil,
         campaign: String? = nil, qty: Double? = nil) {
        self.eventId = UUID().uuidString.lowercased()
        self.type = type
        self.shopId = shopId; self.shopSlug = shopSlug; self.productId = productId
        self.ts = ts; self.source = source; self.durationMs = durationMs
        self.searchQuery = searchQuery; self.campaign = campaign; self.qty = qty
    }

    /// Толерантное чтение файла очереди: числа могут быть строками, лишние/пропавшие необязательные поля не ломают.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eventId = try c.decode(String.self, forKey: .eventId)
        type = try c.decode(String.self, forKey: .type)
        shopId = VisitEvent.int(c, .shopId)
        shopSlug = try? c.decodeIfPresent(String.self, forKey: .shopSlug)
        productId = VisitEvent.int(c, .productId)
        ts = VisitEvent.int(c, .ts) ?? Int(Date().timeIntervalSince1970)
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        durationMs = VisitEvent.int(c, .durationMs)
        searchQuery = try? c.decodeIfPresent(String.self, forKey: .searchQuery)
        campaign = try? c.decodeIfPresent(String.self, forKey: .campaign)
        if let d = try? c.decodeIfPresent(Double.self, forKey: .qty) { qty = d }
        else if let s = try? c.decodeIfPresent(String.self, forKey: .qty), let d = Double(s) { qty = d }
        else { qty = nil }
    }

    private static func int(_ c: KeyedDecodingContainer<CodingKeys>, _ k: CodingKeys) -> Int? {
        if let i = try? c.decodeIfPresent(Int.self, forKey: k) { return i }
        if let d = try? c.decodeIfPresent(Double.self, forKey: k) { return Int(d) }
        if let s = try? c.decodeIfPresent(String.self, forKey: k), let i = Int(s.trimmingCharacters(in: .whitespaces)) { return i }
        return nil
    }
}

/// Элемент массива, который не разобрался, пропускаем, а не теряем весь файл.
private struct LossyVisitEvent: Decodable {
    let value: VisitEvent?
    init(from decoder: Decoder) throws { value = try? VisitEvent(from: decoder) }
}

private struct VisitBatchBody: Encodable {
    let events: [VisitEvent]
    let deviceId: String?
    let appVersion: String?
    let osVersion: String?
    let deviceModel: String?
    enum CodingKeys: String, CodingKey {
        case events, deviceId = "device_id", appVersion = "app_version", osVersion = "os_version", deviceModel = "device_model"
    }
}

// MARK: - Очередь на диске и отправка

actor VisitEvents {
    static let shared = VisitEvents()

    private static let maxQueue = 500
    private static let maxAge: TimeInterval = 3 * 24 * 3600
    private static let batchSize = 50
    private static let interval: TimeInterval = 30

    private var queue: [VisitEvent] = []
    private var loaded = false
    /// 404 с сервера (раздела ещё нет) — до следующего запуска не шлём.
    private var disabled = false
    private var retryAt = Date.distantPast
    private var failures = 0
    private var flushing = false
    private var lastFlush = Date.distantPast
    private var timerOn = false

    private static var fileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("visit_events.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let f = Self.fileURL, let d = try? Data(contentsOf: f),
              let items = try? JSONDecoder().decode([LossyVisitEvent].self, from: d) else { return }
        queue = items.compactMap { $0.value }
        trim()
    }

    private func trim() {
        let minTs = Int(Date().timeIntervalSince1970 - Self.maxAge)
        queue.removeAll { $0.ts < minTs }
        if queue.count > Self.maxQueue { queue.removeFirst(queue.count - Self.maxQueue) }
    }

    private func persist() {
        guard let f = Self.fileURL else { return }
        if queue.isEmpty { try? FileManager.default.removeItem(at: f); return }
        guard let data = try? JSONEncoder().encode(queue) else { return }
        do {
            try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return }
        var u = f
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? u.setResourceValues(rv)
    }

    func add(_ e: VisitEvent) {
        loadIfNeeded()
        if disabled { return }
        queue.append(e)
        trim()
        persist()
        scheduleFlush()
    }

    /// Круг Т: выход/смена аккаунта — события прежнего человека не должны уйти от имени следующего
    /// (сервер берёт uid из токена в момент отправки). Очередь сбрасываем.
    func reset() {
        loadIfNeeded()
        queue.removeAll()
        persist()
    }

    /// Запуск/возврат на передний план: дослать то, что осталось с прошлого раза.
    func kick() {
        loadIfNeeded()
        if !queue.isEmpty { scheduleFlush() }
    }

    private func scheduleFlush() {
        guard !timerOn, !disabled else { return }
        timerOn = true
        let wait = max(retryAt.timeIntervalSinceNow, Self.interval - Date().timeIntervalSince(lastFlush), 2)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            await self?.timerFired()
        }
    }

    private func timerFired() async {
        timerOn = false
        await flush(force: false)
    }

    /// force — уход в фон: не ждём интервала (но 429/бэкофф уважаем).
    func flush(force: Bool) async {
        loadIfNeeded()
        guard !disabled, !flushing, !queue.isEmpty else { return }
        if Date() < retryAt { scheduleFlush(); return }
        if !force, Date().timeIntervalSince(lastFlush) < Self.interval - 1 { scheduleFlush(); return }
        flushing = true
        defer { flushing = false }
        lastFlush = Date()
        while !queue.isEmpty, !disabled {
            let batch = Array(queue.prefix(Self.batchSize))
            let outcome = await send(batch)
            switch outcome {
            case .done:
                let ids = Set(batch.map { $0.eventId })
                queue.removeAll { ids.contains($0.eventId) }
                failures = 0
                persist()
            case .disable:
                disabled = true
                return
            case .later(let seconds):
                retryAt = Date().addingTimeInterval(seconds)
                if !queue.isEmpty { scheduleFlush() }
                return
            }
        }
    }

    private enum Outcome { case done, disable, later(TimeInterval) }

    private func send(_ batch: [VisitEvent]) async -> Outcome {
        let body = VisitBatchBody(events: batch, deviceId: InstallInfo.deviceId, appVersion: InstallInfo.appVersion,
                                  osVersion: InstallInfo.osVersion, deviceModel: InstallInfo.deviceModel)
        guard let json = try? JSONEncoder().encode(body) else { return .done }
        var headers: [String: String] = [:]
        if let d = InstallInfo.deviceId { headers["X-Device-Id"] = d }
        do {
            let res = try await API.shared.raw("POST", "api/v1/events", json: json, headers: headers)
            let s = res.status
            if (200..<300).contains(s) { return .done }
            if s == 404 || s == 405 || s == 501 { return .disable }
            if s == 429 { return .later(120) }
            // Остальные 4xx (кроме 408/401/403): пачка неисправна, повтор не поможет — выбрасываем.
            if (400..<500).contains(s), s != 408, s != 401, s != 403 { return .done }
            return backoff()
        } catch is CancellationError {
            return .later(15)
        } catch {
            return backoff()
        }
    }

    private func backoff() -> Outcome {
        failures += 1
        let n = Double(min(failures, 6))
        return .later(min(30 * pow(2, n - 1), 900))
    }
}

// MARK: - Фасад для экранов

/// Источник захода вместе с переходом (NavCoordinator, маршруты экранов).
struct VisitFrom {
    var source: String = "other"
    var campaign: String? = nil
}

enum Visits {
    /// Откуда пришёл посетитель (значения source сервера; неизвестное сервер сводит к other).
    static let knownSources: Set<String> = ["home", "search", "menu", "map", "feed", "push", "link", "promo", "qr", "other"]

    struct Origin: Sendable {
        var source: String
        var searchQuery: String?
        var campaign: String?
    }

    /// Источник и кампания, привязанные к конкретному переходу (ссылка, push, Spotlight...).
    /// Раньше кампанию «помнили 60 секунд» глобально, и её мог получить случайный экран.
    static func linkFrom(_ url: URL) -> VisitFrom {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ names: [String]) -> String? {
            for n in names {
                if let v = items.first(where: { $0.name.lowercased() == n })?.value, !v.isEmpty { return v }
            }
            return nil
        }
        // Как на сайте (visits.js): source — из src или utm_medium, campaign — из utm_campaign, запасной utm_source.
        let camp = sanitizeCampaign(value(["utm_campaign", "utm_source"]))
        let medium = (value(["src", "utm_medium"]) ?? "").lowercased()
        let qr = medium == "qr" || url.path.lowercased().hasPrefix("/qr") || items.contains { $0.name.lowercased() == "qr" }
        var src = "link"
        if qr { src = "qr" }
        else if knownSources.contains(medium), medium != "other" { src = medium }
        return VisitFrom(source: src, campaign: camp)
    }

    /// campaign сервера: до 40 знаков [A-Za-z0-9_.-].
    static func sanitizeCampaign(_ s: String?) -> String? {
        guard let s = s else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        let ok = s.unicodeScalars.filter { (c: Unicode.Scalar) -> Bool in allowed.contains(c) }
        var r = ""
        r.unicodeScalars.append(contentsOf: ok.prefix(40))
        return r.isEmpty ? nil : r
    }

    /// Запрос поиска: до 100 знаков, пустое — nil.
    static func cleanQuery(_ q: String?) -> String? {
        let t = (q ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(100))
    }

    /// Происхождение захода на момент открытия экрана.
    static func origin(source: String, searchQuery: String?, campaign: String?) -> Origin {
        let src = knownSources.contains(source) ? source : "other"
        return Origin(source: src, searchQuery: src == "search" ? cleanQuery(searchQuery) : nil,
                      campaign: sanitizeCampaign(campaign))
    }

    private static func now() -> Int { Int(Date().timeIntervalSince1970) }

    private static func push(_ e: VisitEvent) {
        Task.detached(priority: .utility) { await VisitEvents.shared.add(e) }
    }

    /// Экран заведения был открыт >= 1 с: startedAt — момент показа, durationMs — сколько пробыли.
    static func shopView(slug: String, startedAt: Date, durationMs: Int, origin: Origin) {
        guard !slug.isEmpty else { return }
        push(VisitEvent(type: "shop_view", shopSlug: slug, ts: Int(startedAt.timeIntervalSince1970),
                        source: origin.source, durationMs: min(max(durationMs, 0), 3_600_000),
                        searchQuery: origin.searchQuery, campaign: origin.campaign))
    }

    static func productView(id: Int, startedAt: Date, durationMs: Int, origin: Origin) {
        guard id > 0 else { return }
        push(VisitEvent(type: "product_view", productId: id, ts: Int(startedAt.timeIntervalSince1970),
                        source: origin.source, durationMs: min(max(durationMs, 0), 3_600_000),
                        searchQuery: origin.searchQuery, campaign: origin.campaign))
    }

    static func addToCart(productId: Int, shopId: Int?, qty: Double) {
        guard productId > 0 else { return }
        push(VisitEvent(type: "add_to_cart", shopId: shopId, productId: productId, ts: now(), qty: qty > 0 ? qty : 1))
    }

    static func checkoutStart(shopId: Int?) {
        guard let s = shopId, s > 0 else { return }
        push(VisitEvent(type: "checkout_start", shopId: s, ts: now()))
    }

    /// Старт приложения / возврат на передний план: дослать хвост очереди.
    static func foreground() {
        Task.detached(priority: .utility) { await VisitEvents.shared.kick() }
    }

    /// Уход в фон: дослать очередь, пока iOS даёт фоновое время.
    @MainActor
    static func backgrounded() {
        let bg = CheckoutBgTask(name: "visit-events")
        Task {
            // Последнее событие экрана добавляется в очередь отдельной задачей: даём ему успеть до досылки.
            try? await Task.sleep(nanoseconds: 300_000_000)
            await VisitEvents.shared.flush(force: true)
            bg.end()
        }
    }
}

// MARK: - Модификатор экрана

/// Копит видимое время ОДНОГО захода на экран за всю его жизнь (заведение -> товар -> назад не режет заход).
/// Событие уходит одно: при закрытии экрана (deinit) или уходе приложения в фон.
final class VisitSession: ObservableObject {
    private var firstShown: Date?
    private var resumedAt: Date?
    private var accumulated: TimeInterval = 0
    private var target: VisitViewTracker.Target?
    private var origin: Visits.Origin?

    func resume(target: VisitViewTracker.Target?, source: String, searchQuery: String?, campaign: String?) {
        guard resumedAt == nil, let t = target else { return }
        let now = Date()
        resumedAt = now
        if firstShown == nil { firstShown = now }
        self.target = t
        if origin == nil { origin = Visits.origin(source: source, searchQuery: searchQuery, campaign: campaign) }
    }

    func pause() {
        guard let r = resumedAt else { return }
        accumulated += Date().timeIntervalSince(r)
        resumedAt = nil
    }

    /// Отправить накопленное (если >= 1 с) и обнулить: следующий показ начнёт новый заход.
    func flush() {
        pause()
        defer { firstShown = nil; accumulated = 0 }
        guard let s = firstShown, let t = target, let o = origin else { return }
        let ms = Int(accumulated * 1000)
        guard ms >= 1000 else { return }
        switch t {
        case .shop(let slug): Visits.shopView(slug: slug, startedAt: s, durationMs: ms, origin: o)
        case .product(let id): Visits.productView(id: id, startedAt: s, durationMs: ms, origin: o)
        }
    }

    deinit { flush() }
}

/// Считает показ экрана: не меньше 1 с, только пока приложение на переднем плане. nil-цель — экран не считаем
/// (услуга, нет slug).
struct VisitViewTracker: ViewModifier {
    enum Target { case shop(slug: String), product(id: Int) }

    let target: Target?
    let source: String
    let searchQuery: String?
    let campaign: String?

    init(target: Target?, source: String, searchQuery: String?, campaign: String? = nil) {
        self.target = target
        self.source = source
        self.searchQuery = searchQuery
        self.campaign = campaign
    }

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var session = VisitSession()
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .onAppear { visible = true; begin() }
            .onDisappear { visible = false; session.pause() }
            .onChange(of: scenePhase) { phase in
                if phase == .active { begin() }
                else if phase == .background { session.flush() }
                else { session.pause() }
            }
    }

    private func begin() {
        guard visible, scenePhase == .active else { return }
        session.resume(target: target, source: source, searchQuery: searchQuery, campaign: campaign)
    }
}
