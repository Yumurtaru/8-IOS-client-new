import Foundation
import Combine

// «Чат города»: кэш в памяти. Комната открывается сразу из кэша, потом один updates с кэш-курсора;
// список комнат показывает прошлый overview, пока грузится свежий. На диск не пишем (только черновики).
// Сбрасывается при выходе из аккаунта (подписка на Session.token) — чужие сообщения следующему не показываем.

final class CityChatCache: @unchecked Sendable {
    static let shared = CityChatCache()

    /// Ключи UserDefaults черновиков — чистятся при выходе вместе с кэшем.
    static let draftPrefix = "ym.chat.draft."
    static let replyPrefix = "ym.chat.reply."
    /// «Не отправлено» / «Ждёт правил» — переживает выгрузку приложения (тоже чистится при выходе).
    static let outboxPrefix = "ym.chat.outbox."

    struct RoomEntry {
        var messages: [CityChatMessage]
        var cursor: Int
        var hasMore: Bool
        var lastReadId: Int
        var room: ChatRoom
        var savedAt: Date
    }

    struct OverviewEntry {
        var overview: ChatOverview
        var savedAt: Date
    }

    /// Сколько последних сообщений держим на комнату.
    static let keepMessages = 80

    private let lock = NSLock()
    private var rooms: [String: RoomEntry] = [:]
    private var overviews: [Int: OverviewEntry] = [:]
    private var lastOverview: OverviewEntry?
    private var bag = Set<AnyCancellable>()

    private init() {
        // Вышли из аккаунта (token стал nil, в том числе по 401) — забыть сообщения в памяти.
        // Черновики и «Не отправлено» на диске стирают явный выход (Session.signOut) и вход
        // другого человека (AuthLastUser.switchTo): после 401 тот же человек войдёт и продолжит.
        Session.shared.$token
            .dropFirst()
            .sink { [weak self] t in
                if t == nil { self?.clearMemory() }
            }
            .store(in: &bag)
    }

    static func roomKey(roomId: Int, cityId: Int) -> String { "\(roomId)|\(cityId)" }

    // MARK: Комнаты

    func room(roomId: Int, cityId: Int, maxAge: TimeInterval) -> RoomEntry? {
        lock.lock(); defer { lock.unlock() }
        guard let e = rooms[CityChatCache.roomKey(roomId: roomId, cityId: cityId)] else { return nil }
        if Date().timeIntervalSince(e.savedAt) > maxAge { return nil }
        return e
    }

    func saveRoom(roomId: Int, cityId: Int, entry: RoomEntry) {
        lock.lock(); defer { lock.unlock() }
        rooms[CityChatCache.roomKey(roomId: roomId, cityId: cityId)] = entry
    }

    // MARK: Overview (список комнат, правила, лимиты)

    func overview(for cityId: Int?, maxAge: TimeInterval) -> ChatOverview? {
        lock.lock(); defer { lock.unlock() }
        var found: OverviewEntry?
        if let c = cityId, c > 0 { found = overviews[c] } else { found = lastOverview }
        guard let e = found else { return nil }
        if Date().timeIntervalSince(e.savedAt) > maxAge { return nil }
        return e.overview
    }

    /// fromServer — обзор только что пришёл с сервера (не копия из памяти экрана с правками).
    func putOverview(_ o: ChatOverview, fromServer: Bool = false) {
        lock.lock()
        let e = OverviewEntry(overview: o, savedAt: Date())
        if o.cityId > 0 { overviews[o.cityId] = e }
        lastOverview = e
        lock.unlock()
        // П-93: снимок беззвучных комнат (для push в открытом приложении) и чистка записей запасного пути —
        // только по свежему ответу сервера: в копии экрана уровень мог устареть и стёр бы живую запись.
        // Вне замка кэша: у хранилища свой.
        if fromServer { CityChatMuteStore.shared.applyOverview(o) }
    }

    /// После markRead: счётчик непрочитанного комнаты в закэшированных overview (список комнат подхватит).
    /// Только overview этого города: комнаты с city_id NULL общие, по roomId одному обновились бы чужие города.
    func updateUnread(roomId: Int, cityId: Int, unread: Int) {
        lock.lock(); defer { lock.unlock() }
        if cityId > 0, var e = overviews[cityId],
           let i = e.overview.rooms.firstIndex(where: { $0.id == roomId }),
           e.overview.rooms[i].unread != unread {
            e.overview.rooms[i].unread = unread
            overviews[cityId] = e
        }
        // lastOverview - копия последнего загруженного: трогаем, только если он этого города.
        if var e = lastOverview, cityId <= 0 || e.overview.cityId == cityId,
           let i = e.overview.rooms.firstIndex(where: { $0.id == roomId }),
           e.overview.rooms[i].unread != unread {
            e.overview.rooms[i].unread = unread
            lastOverview = e
        }
    }

    /// Любой выход: сообщения и обзоры в памяти (диск не трогаем).
    func clearMemory() {
        lock.lock()
        rooms = [:]
        overviews = [:]
        lastOverview = nil
        lock.unlock()
    }

    /// Явный выход / вход другого человека: кэш и черновики прежнего не должны достаться следующему.
    func clear() {
        clearMemory()
        let ud = UserDefaults.standard
        for k in ud.dictionaryRepresentation().keys
        where k.hasPrefix(CityChatCache.draftPrefix) || k.hasPrefix(CityChatCache.replyPrefix)
            || k.hasPrefix(CityChatCache.outboxPrefix) {
            ud.removeObject(forKey: k)
        }
    }
}
