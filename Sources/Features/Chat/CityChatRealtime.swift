import Foundation

// «Чат города»: мгновенная доставка (сервер: Centrifugo, GET api/v1/realtime/token?channels=chat:N,
// однонаправленный WebSocket, канал chat:<cityId>, один на город). Событие — только подсказка
// «в комнате что-то изменилось» (текста нет): экран сам перечитывает updates / overview.
// Опрос остаётся страховкой. Протокол кадров и backoff — те же, что у заказа (RealtimeLogic).

/// Подсказка из канала: в комнате появилось новое (seq — id последнего сообщения, 0 если не передан).
struct CityChatEvent: Equatable {
    let roomId: Int
    let seq: Int
}

/// Разобранный кадр сервера (только нужное городскому чату).
enum CityChatFrame: Equatable {
    case connected(pingSec: Int)
    case disconnect(terminal: Bool)
    case event(channel: String, event: CityChatEvent)
    case other
}

enum CityChatRealtimeLogic {
    /// Число из JSON толерантно: 5, "5", 5.0.
    static func num(_ v: Any?) -> Int {
        if let n = v as? Int { return n }
        if let d = v as? Double { return d.isFinite ? (Int(exactly: d.rounded(.towardZero)) ?? 0) : 0 }
        if let s = v as? String, let d = Double(s) { return d.isFinite ? (Int(exactly: d.rounded(.towardZero)) ?? 0) : 0 }
        return 0
    }

    /// Кадры одним сообщением: JSON-объекты через перевод строки. Битое и чужие type — пропускаем.
    static func parse(_ text: String) -> [CityChatFrame] {
        var out: [CityChatFrame] = []
        for line in text.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.isEmpty { continue }
            guard let data = l.data(using: .utf8),
                  let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            if let c = o["connect"] as? [String: Any] {
                out.append(.connected(pingSec: num(c["ping"])))
            } else if let d = o["disconnect"] as? [String: Any] {
                out.append(.disconnect(terminal: RealtimeLogic.isTerminal(num(d["code"]))))
            } else if let ch = o["channel"] as? String, let pub = o["pub"] as? [String: Any] {
                if let body = pub["data"] as? [String: Any], (body["type"] as? String) == "chat" {
                    let room = num(body["room_id"])
                    if room > 0 {
                        out.append(.event(channel: ch, event: CityChatEvent(roomId: room, seq: num(body["seq"]))))
                    } else {
                        out.append(.other)
                    }
                } else {
                    out.append(.other)
                }
            } else {
                out.append(.other)
            }
        }
        return out
    }
}

/// Ответ api/v1/realtime/token (всё необязательное — старый сервер не роняет разбор).
private struct CityChatTokenBundle: Decodable {
    var enabled: Bool?
    var uniWsUrl: String?
    var uniToken: String?
}

/// Общие поля сторожа и приёмника.
private final class CityChatSocketBox: @unchecked Sendable {
    var last = Date()
    var pingSec: Double = 25
}

enum CityChatRealtime {
    private static let offRetry: Double = 600
    private enum Outcome { case terminal, wasLive, neverLive }
    private enum Token { case ok(URL, String), off, retry }

    /// Запустить соединение отдельной задачей; отмена задачи закрывает сокет.
    static func start(channel: String,
                      onLive: @escaping @MainActor (Bool) -> Void,
                      onEvent: @escaping @MainActor (CityChatEvent) -> Void) -> Task<Void, Never> {
        let t: Task<Void, Never> = Task {
            await watch(channel: channel, onLive: onLive, onEvent: onEvent)
        }
        return t
    }

    /// Работает, пока задача не отменена (уход с экрана / в фон / выход из аккаунта).
    /// onLive(true) — соединение установлено; onEvent — событие комнаты города. Колбэки — на главном потоке.
    static func watch(channel: String,
                      onLive: @escaping @MainActor (Bool) -> Void,
                      onEvent: @escaping @MainActor (CityChatEvent) -> Void) async {
        guard !channel.isEmpty else { return }
        var attempt = 0
        while !Task.isCancelled {
            let logged = await MainActor.run { Session.shared.isLoggedIn }
            if !logged { break }
            switch await fetchToken(channel) {
            case .off:
                attempt = 0
                if await pause(offRetry) { return }
            case .retry:
                attempt += 1
                if await pause(RealtimeLogic.backoff(attempt, jitter: 0.7 + Double.random(in: 0...0.6))) { return }
            case .ok(let url, let token):
                let r = await runSocket(url: url, token: token, channel: channel, onLive: onLive, onEvent: onEvent)
                await MainActor.run { onLive(false) }
                if Task.isCancelled { return }
                if r == .terminal {
                    attempt = 0
                    if await pause(offRetry) { return }
                } else {
                    attempt = (r == .wasLive) ? 1 : attempt + 1
                    if await pause(RealtimeLogic.backoff(attempt, jitter: 0.7 + Double.random(in: 0...0.6))) { return }
                }
            }
        }
        await MainActor.run { onLive(false) }
    }

    /// Пауза; true — задачу отменили, выходим.
    private static func pause(_ sec: Double) async -> Bool {
        try? await Task.sleep(nanoseconds: UInt64(sec * 1_000_000_000))
        return Task.isCancelled
    }

    private static func fetchToken(_ channel: String) async -> Token {
        do {
            let b: CityChatTokenBundle = try await API.shared.get("api/v1/realtime/token", query: ["channels": channel])
            guard b.enabled == true, let u = b.uniWsUrl, let url = URL(string: u),
                  let t = b.uniToken, !t.isEmpty else { return .off }
            return .ok(url, t)
        } catch let e as APIError {
            if case .unauthorized = e { return .off }
            if case .guestNeedsLogin = e { return .off }
            if let s = e.rejectStatus, [401, 403, 404, 422].contains(s) { return .off }
            return .retry
        } catch {
            return .retry
        }
    }

    private static func runSocket(url: URL, token: String, channel: String,
                                  onLive: @escaping @MainActor (Bool) -> Void,
                                  onEvent: @escaping @MainActor (CityChatEvent) -> Void) async -> Outcome {
        let ws = URLSession.shared.webSocketTask(with: url)
        ws.resume()
        let helloData = try? JSONSerialization.data(withJSONObject: ["token": token, "name": "ios"])
        let hello = helloData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let box = CityChatSocketBox()
        var live = false
        var result: Outcome = .neverLive
        return await withTaskCancellationHandler(operation: { () async -> Outcome in
            do {
                try await ws.send(.string(hello))
                // Ни кадра (даже пинга) дольше двух интервалов — связь мертва: закрываем сокет.
                let watchdog: Task<Void, Never> = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        if Task.isCancelled { return }
                        if Date().timeIntervalSince(box.last) > box.pingSec * 2 + 10 {
                            ws.cancel(with: .goingAway, reason: nil)
                            return
                        }
                    }
                }
                defer { watchdog.cancel() }
                while !Task.isCancelled {
                    let msg = try await ws.receive()
                    box.last = Date()
                    var text = ""
                    switch msg {
                    case .string(let s): text = s
                    case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
                    @unknown default: break
                    }
                    for f in CityChatRealtimeLogic.parse(text) {
                        switch f {
                        case .connected(let p):
                            if p > 0 { box.pingSec = max(5.0, Double(p)) }
                            live = true
                            result = .wasLive
                            await MainActor.run { onLive(true) }
                        case .disconnect(let terminal):
                            ws.cancel(with: .normalClosure, reason: nil)
                            return terminal ? .terminal : (live ? .wasLive : .neverLive)
                        case .event(let ch, let ev):
                            if ch == channel { await MainActor.run { onEvent(ev) } }
                        case .other:
                            break
                        }
                    }
                }
            } catch {
                // обрыв / отмена — выходим с тем, что успели
            }
            ws.cancel(with: .normalClosure, reason: nil)
            return result
        }, onCancel: {
            ws.cancel(with: .goingAway, reason: nil)
        })
    }
}
