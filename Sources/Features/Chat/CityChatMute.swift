import Foundation

// П-93: беззвучный режим комнаты «Чата города» — «Без звука на 1 час / на 1 день / навсегда», «Включить звук».
// Отдельно от уровня уведомлений (все / упоминания / не уведомлять), как в Telegram.
// Новый сервер: POST rooms/{id}/notify {mute} → notify_mute_until / notify_mute_forever, время считает сервер.
// Старый сервер (mute не знает → 422): запасной путь — level "none" + локальная запись {комната, город, срок, прежний уровень};
// срок вышел — приложение само возвращает прежний уровень (CityChatMuteSync.restoreDue).
// Беззвучная комната не показывает баннер и не звучит, когда приложение открыто (AppDelegate.willPresent),
// упоминания тоже. Push в фоне гасит только сервер (П-93 п.3).

/// Пункт меню. rawValue — значение поля mute для сервера.
enum CityChatMuteChoice: String, CaseIterable {
    case hour = "1h"
    case day = "1d"
    case forever = "forever"
    case off = "off"

    var title: String {
        switch self {
        case .hour: return "Без звука на 1 час"
        case .day: return "Без звука на 1 день"
        case .forever: return "Без звука навсегда"
        case .off: return "Включить звук"
        }
    }

    /// Что сказать после успеха.
    var doneText: String {
        switch self {
        case .hour: return "Без звука на 1 час"
        case .day: return "Без звука на 1 день"
        case .forever: return "Без звука"
        case .off: return "Звук включён"
        }
    }

    /// Срок по часам телефона (только запасной путь); nil — навсегда / выключить.
    func until(from now: Date) -> Date? {
        switch self {
        case .hour: return now.addingTimeInterval(3600)
        case .day: return now.addingTimeInterval(86400)
        case .forever, .off: return nil
        }
    }

    static let muteChoices: [CityChatMuteChoice] = [.hour, .day, .forever]
}

/// Беззвучный режим комнаты сейчас.
enum CityChatMuteState: Equatable {
    case off
    case until(Date)
    case forever

    var isOn: Bool { self != .off }
}

/// Запись о беззвучной комнате. until == nil — навсегда. prevLevel — уровень до беззвучного (запасной путь);
/// у снимка серверного состояния он пустой.
struct CityChatMuteEntry: Codable, Equatable {
    var roomId: Int
    var cityId: Int
    var until: Date?
    var prevLevel: String
    var createdAt: Date

    var key: String { CityChatMuteEntry.key(roomId: roomId, cityId: cityId) }

    static func key(roomId: Int, cityId: Int) -> String { "\(roomId)|\(max(0, cityId))" }

    func isActive(now: Date) -> Bool {
        guard let u = until else { return true }
        return u > now
    }
}

// MARK: - Чистая логика (без сети и экрана)

enum CityChatMuteLogic {
    /// Итог: сервер (если знает) ИЛИ локальная запись. «Навсегда» важнее срока; из двух сроков — более поздний.
    static func state(serverKnown: Bool, serverForever: Bool, serverUntil: String?,
                      local: CityChatMuteEntry?, now: Date = Date()) -> CityChatMuteState {
        var best: Date?
        if serverKnown {
            if serverForever { return .forever }
            if let d = CityJSON.date(serverUntil), d > now { best = d }
        }
        if let e = local, e.isActive(now: now) {
            guard let u = e.until else { return .forever }
            if let b = best { best = max(b, u) } else { best = u }
        }
        if let b = best { return .until(b) }
        return .off
    }

    /// «Без звука до 18:40» / «Без звука до завтра 18:40» / «Без звука до 03.12 18:40» / «Без звука»; выключен — nil.
    static func label(_ s: CityChatMuteState, now: Date = Date(), calendar: Calendar = .current) -> String? {
        switch s {
        case .off:
            return nil
        case .forever:
            return "Без звука"
        case .until(let d):
            let t = timeFormatter.string(from: d)
            if calendar.isDate(d, inSameDayAs: now) { return "Без звука до \(t)" }
            if let next = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(d, inSameDayAs: next) {
                return "Без звука до завтра \(t)"
            }
            return "Без звука до \(dayFormatter.string(from: d)) \(t)"
        }
    }

    /// Какой уровень вернуть (запасной путь): из записи, иначе текущий. «Включить звук» не оставляет "none" —
    /// иначе звук так и не включится; по истечении срока возвращаем ровно прежний (был "none" — останется "none").
    static func restoreLevel(prev: String?, current: String, forUnmute: Bool) -> String {
        let p = prev ?? current
        let level = ChatRoom.notifyLevels.contains(p) ? p : "mentions"
        if forUnmute && level == "none" { return "mentions" }
        return level
    }

    // DateFormatter дорогой — по одному на всё приложение (форматирование потокобезопасно).
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "dd.MM"
        return f
    }()
}

// MARK: - Хранилище (UserDefaults, по пользователю)

/// Беззвучные комнаты на этом телефоне: записи запасного пути и снимок серверного состояния из обзора
/// (willPresent решает без сети и не с главного потока — поэтому под замком). Ключ — по вошедшему пользователю;
/// любой выход (и явный) забывает только память (resetMemory), удаление аккаунта стирает и его записи на диске (clear(uid:)).
final class CityChatMuteStore: @unchecked Sendable {
    static let shared = CityChatMuteStore()
    static let keyPrefix = "ym.chat.mute."

    private struct Snapshot: Codable {
        var local: [CityChatMuteEntry] = []
        var server: [CityChatMuteEntry] = []
    }

    private let lock = NSLock()
    private var owner = -1
    private var snap = Snapshot()

    private init() {}

    private static func storeKey(_ uid: Int) -> String { "\(keyPrefix)\(uid)" }

    /// Под замком: записи того, кто сейчас вошёл (сменился — перечитать с диска).
    private func loadIfNeeded() {
        let uid = UserDefaults.standard.integer(forKey: AuthLastUser.key)
        guard uid != owner else { return }
        let ud = UserDefaults.standard
        owner = uid
        snap = Snapshot()
        // Владелец неизвестен (0: гость, сразу после явного выхода) — только память, диск не читаем и не пишем.
        // Раньше записи «без владельца» (ключ …0, например обзор, пришедший после выхода) переносились
        // к следующему вошедшему — им мог оказаться другой человек. Ключ …0 прежних версий убираем.
        guard uid > 0 else {
            ud.removeObject(forKey: CityChatMuteStore.storeKey(0))
            return
        }
        if let data = ud.data(forKey: CityChatMuteStore.storeKey(uid)),
           let s = try? JSONDecoder().decode(Snapshot.self, from: data) {
            snap = s
        }
    }

    /// Под замком.
    private func persist() {
        guard owner > 0, let data = try? JSONEncoder().encode(snap) else { return }
        UserDefaults.standard.set(data, forKey: CityChatMuteStore.storeKey(owner))
    }

    /// Беззвучна ли комната сейчас (push в открытом приложении). cityId 0 — город неизвестен: любая запись комнаты.
    func isMuted(roomId: Int, cityId: Int, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        let match: (CityChatMuteEntry) -> Bool = { e in
            e.roomId == roomId && (cityId <= 0 || e.cityId <= 0 || e.cityId == cityId) && e.isActive(now: now)
        }
        return snap.local.contains(where: match) || snap.server.contains(where: match)
    }

    func localEntry(roomId: Int, cityId: Int) -> CityChatMuteEntry? {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        let k = CityChatMuteEntry.key(roomId: roomId, cityId: cityId)
        return snap.local.first(where: { $0.key == k })
    }

    func setLocal(_ e: CityChatMuteEntry) {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        let k = e.key
        snap.local.removeAll { $0.key == k }
        snap.local.append(e)
        persist()
    }

    /// onlyIfCreatedAt — снять, только если это та же запись (пока шёл запрос, человек мог поставить новое «без звука»).
    func removeLocal(roomId: Int, cityId: Int, onlyIfCreatedAt: Date? = nil) {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        let k = CityChatMuteEntry.key(roomId: roomId, cityId: cityId)
        let before = snap.local.count
        snap.local.removeAll { $0.key == k && (onlyIfCreatedAt == nil || $0.createdAt == onlyIfCreatedAt) }
        if snap.local.count != before { persist() }
    }

    /// Истёкшие записи запасного пути — им вернуть прежний уровень.
    func expiredLocal(now: Date = Date()) -> [CityChatMuteEntry] {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        return snap.local.filter { !$0.isActive(now: now) }
    }

    /// Состояние комнаты для экрана: сервер (поля комнаты) + локальная запись.
    func state(room: ChatRoom, cityId: Int, now: Date = Date()) -> CityChatMuteState {
        CityChatMuteLogic.state(serverKnown: room.notifyMuteKnown, serverForever: room.notifyMuteForever,
                                serverUntil: room.notifyMuteUntil,
                                local: localEntry(roomId: room.id, cityId: cityId), now: now)
    }

    /// Свежий обзор ПРЯМО С СЕРВЕРА (не из памяти экрана: там уровень мог устареть): снимок серверного состояния
    /// (для push без сети) и чистка записей запасного пути, которые сняли в другом месте (сайт / второй телефон
    /// вернул уровень). Минута после записи — запас на гонку с POST.
    func applyOverview(_ o: ChatOverview, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        var changed = false
        for r in o.rooms {
            if r.notifyMuteKnown,
               applyServerLocked(roomId: r.id, cityId: o.cityId, forever: r.notifyMuteForever, until: r.notifyMuteUntil, now: now) {
                changed = true
            }
            let k = CityChatMuteEntry.key(roomId: r.id, cityId: o.cityId)
            if r.notifyLevel != "none", let i = snap.local.firstIndex(where: { $0.key == k }),
               now.timeIntervalSince(snap.local[i].createdAt) > 60 {
                snap.local.remove(at: i)
                changed = true
            }
        }
        if changed { persist() }
    }

    /// Серверное состояние одной комнаты (ответ на mute, updates.room).
    func applyServer(roomId: Int, cityId: Int, forever: Bool, until: String?, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        if applyServerLocked(roomId: roomId, cityId: cityId, forever: forever, until: until, now: now) { persist() }
    }

    /// Под замком. true — снимок изменился.
    private func applyServerLocked(roomId: Int, cityId: Int, forever: Bool, until: String?, now: Date) -> Bool {
        let k = CityChatMuteEntry.key(roomId: roomId, cityId: cityId)
        let old = snap.server.first(where: { $0.key == k })
        var new: CityChatMuteEntry?
        if forever {
            new = CityChatMuteEntry(roomId: roomId, cityId: max(0, cityId), until: nil, prevLevel: "",
                                    createdAt: old?.createdAt ?? now)
        } else if let d = CityJSON.date(until), d > now {
            new = CityChatMuteEntry(roomId: roomId, cityId: max(0, cityId), until: d, prevLevel: "",
                                    createdAt: old?.createdAt ?? now)
        }
        if old == new { return false }
        snap.server.removeAll { $0.key == k }
        if let n = new { snap.server.append(n) }
        return true
    }

    /// Любой выход (в том числе по 401): забыть только память. Записи на диске лежат по id пользователя —
    /// другой вошедший их не увидит, а тот же человек после повторного входа не потеряет прежний уровень.
    func resetMemory() {
        lock.lock()
        snap = Snapshot()
        owner = -1
        lock.unlock()
    }

    /// Удаление аккаунта: записи этого человека с телефона и из памяти; записи других аккаунтов телефона остаются.
    /// uid неизвестен (0) — чьи записи, не понять: стираем все.
    static func clear(uid: Int) {
        guard uid > 0 else { clearAll(); return }
        UserDefaults.standard.removeObject(forKey: storeKey(uid))
        shared.resetMemory()
    }

    /// Записи всех пользователей с телефона и из памяти.
    static func clearAll() {
        let ud = UserDefaults.standard
        for k in ud.dictionaryRepresentation().keys where k.hasPrefix(keyPrefix) {
            ud.removeObject(forKey: k)
        }
        let s = shared
        s.lock.lock()
        s.snap = Snapshot()
        s.owner = -1
        s.lock.unlock()
    }
}

// MARK: - Сеть: включить / выключить, вернуть уровень по сроку

/// Результат «без звука» / «включить звук» — экрану комнаты и списку комнат.
struct CityChatMuteOutcome {
    var ok = false
    var error: String?
    var toast = ""
    /// Новый уровень (запасной путь / возврат прежнего); nil — не менялся.
    var level: String?
    var serverMode = false
    var serverUntil: String?
    var serverForever = false
}

extension ChatRoom {
    /// Применить результат к комнате (экран и обзор).
    mutating func applyMute(_ o: CityChatMuteOutcome) {
        guard o.ok else { return }
        if let l = o.level, ChatRoom.notifyLevels.contains(l) { notifyLevel = l }
        if o.serverMode {
            notifyMuteKnown = true
            notifyMuteUntil = o.serverUntil
            notifyMuteForever = o.serverForever
        }
    }
}

@MainActor
enum CityChatMuteSync {
    private static var restoring = false

    /// Включить / выключить беззвучный режим. cityKey — город для локальной записи (как у кэша комнаты).
    static func apply(_ choice: CityChatMuteChoice, roomId: Int, cityId: Int?, cityKey: Int,
                      currentLevel: String) async -> CityChatMuteOutcome {
        let store = CityChatMuteStore.shared
        let local = store.localEntry(roomId: roomId, cityId: cityKey)
        do {
            let r = try await ChatAPI.setNotifyMute(roomId: roomId, cityId: cityId, mute: choice.rawValue)
            // Ответ без новых ключей — сервер беззвучного режима не знает: запасной путь.
            guard r.serverMode else {
                return await fallback(choice, roomId: roomId, cityId: cityId, cityKey: cityKey,
                                      currentLevel: currentLevel, local: local)
            }
            var out = CityChatMuteOutcome()
            out.serverMode = true
            out.serverUntil = r.until
            out.serverForever = r.forever
            out.level = r.level
            store.applyServer(roomId: roomId, cityId: cityKey, forever: r.forever, until: r.until)
            // Сервер обновился, пока комната молчала запасным путём: уровень "none" ставили мы — вернуть прежний.
            if let e = local {
                let back = CityChatMuteLogic.restoreLevel(prev: e.prevLevel, current: currentLevel, forUnmute: false)
                if let got = try? await ChatAPI.setNotify(roomId: roomId, cityId: cityId, level: back) { out.level = got }
                store.removeLocal(roomId: roomId, cityId: cityKey, onlyIfCreatedAt: e.createdAt)
            }
            out.ok = true
            out.toast = choice.doneText
            return out
        } catch let e as CityError where e.status == 422 {
            return await fallback(choice, roomId: roomId, cityId: cityId, cityKey: cityKey,
                                  currentLevel: currentLevel, local: local)
        } catch {
            var out = CityChatMuteOutcome()
            out.error = CityAPI.message(error)
            return out
        }
    }

    /// Старый сервер: беззвучно = level "none" (+ локальный срок), «Включить звук» = прежний уровень.
    private static func fallback(_ choice: CityChatMuteChoice, roomId: Int, cityId: Int?, cityKey: Int,
                                 currentLevel: String, local: CityChatMuteEntry?) async -> CityChatMuteOutcome {
        let store = CityChatMuteStore.shared
        var out = CityChatMuteOutcome()
        do {
            if choice == .off {
                let back = CityChatMuteLogic.restoreLevel(prev: local?.prevLevel, current: currentLevel, forUnmute: true)
                out.level = try await ChatAPI.setNotify(roomId: roomId, cityId: cityId, level: back)
                store.removeLocal(roomId: roomId, cityId: cityKey)
            } else {
                // Уже беззвучно (меняют срок) — прежний уровень остаётся тем, что был до первого «без звука».
                let prev = CityChatMuteLogic.restoreLevel(prev: local?.prevLevel, current: currentLevel, forUnmute: false)
                out.level = try await ChatAPI.setNotify(roomId: roomId, cityId: cityId, level: "none")
                let now = Date()
                store.setLocal(CityChatMuteEntry(roomId: roomId, cityId: max(0, cityKey), until: choice.until(from: now),
                                                 prevLevel: prev, createdAt: now))
            }
            out.ok = true
            out.toast = choice.doneText
        } catch {
            out.error = CityAPI.message(error)
        }
        return out
    }

    /// Срок «без звука» вышел (запасной путь): вернуть прежний уровень на сервере и снять запись.
    /// true — что-то вернули (экрану перечитать обзор). Нет сети — запись остаётся до следующего раза.
    @discardableResult
    static func restoreDue() async -> Bool {
        guard !restoring, Session.shared.isLoggedIn else { return false }
        let due = CityChatMuteStore.shared.expiredLocal()
        guard !due.isEmpty else { return false }
        restoring = true
        defer { restoring = false }
        let epoch = Session.shared.accountEpoch
        var any = false
        for e in due {
            let level = CityChatMuteLogic.restoreLevel(prev: e.prevLevel, current: "mentions", forUnmute: false)
            do {
                _ = try await ChatAPI.setNotify(roomId: e.roomId, cityId: e.cityId > 0 ? e.cityId : nil, level: level)
            } catch let err as CityError where !err.isNetworkFailure && err.status < 500 && !err.needsLogin {
                // Комнаты нет / запрос не принят — повтор не поможет: запись снимаем.
            } catch {
                continue
            }
            // За время запроса сменился аккаунт — записи уже чужие.
            guard epoch == Session.shared.accountEpoch else { return any }
            let store = CityChatMuteStore.shared
            // Пока шёл возврат уровня, человек снова выбрал «без звука» (новая запись): её не трогаем, а "none",
            // который наш запрос мог перебить, ставим обратно.
            if let cur = store.localEntry(roomId: e.roomId, cityId: e.cityId), cur.createdAt != e.createdAt {
                if cur.isActive(now: Date()) {
                    _ = try? await ChatAPI.setNotify(roomId: e.roomId, cityId: e.cityId > 0 ? e.cityId : nil, level: "none")
                }
                any = true
                continue
            }
            store.removeLocal(roomId: e.roomId, cityId: e.cityId, onlyIfCreatedAt: e.createdAt)
            any = true
        }
        return any
    }
}
