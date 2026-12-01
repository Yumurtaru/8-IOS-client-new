import SwiftUI

// «Чат города» (А5459): список комнат. Вход: Главная → «Чат города»; Профиль → «Чат города».
// Только для вошедших (гостю — предложение войти). Перезапрос — раз в ~2 минуты и при возврате на экран.

private enum ChatRoomsSheet: Identifiable {
    case login
    case rules

    var id: String {
        switch self {
        case .login: return "login"
        case .rules: return "rules"
        }
    }
}

struct ChatRoomsView: View {
    @ObservedObject private var session = Session.shared
    @ObservedObject private var features = FeaturesStore.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var overview: ChatOverview?
    @State private var loading = true
    @State private var error: String?
    @State private var openRoom: ChatRoom?
    @State private var sheet: ChatRoomsSheet?
    /// Когда overview получен с сервера (из кэша — .distantPast): комната считает «устарел» от этого момента.
    @State private var overviewFetchedAt = Date.distantPast
    /// П-93: итог «без звука» из долгого нажатия на комнату.
    @State private var toast: String?
    @State private var muteBusy = false
    /// Меняется раз в 15 с, пока есть беззвучные комнаты: экран пересчитывает «до 18:40» и серые счётчики.
    @State private var muteClock = Date()

    /// Прошлый overview из кэша в памяти — список комнат виден сразу, свежий подтянется в фоне.
    init() {
        let cached = CityChatCache.shared.overview(for: Session.shared.cityId, maxAge: 3600)
        _overview = State(initialValue: cached)
        _loading = State(initialValue: cached == nil)
    }

    private var taskKey: String { "\(session.isLoggedIn)|\(scenePhase == .active)|\(session.accountEpoch)" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: YMSpace.md) {
                if !session.isLoggedIn {
                    guestState
                } else if !features.current.cityChat && !loading {
                    unavailable
                } else {
                    listContent
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Чат города")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if overview != nil {
                    Button { sheet = .rules } label: { Image(systemName: "info.circle") }
                        .accessibilityLabel("Правила чата")
                }
            }
        }
        .refreshable { await load(silent: true) }
        .task(id: taskKey) { await run() }
        .onAppear { syncUnreadFromCache() }
        .onChange(of: session.accountEpoch) { _ in forgetAccount() }
        .sheet(item: $sheet) { s in sheetContent(s) }
        .errorToast($toast)
        .navigationDestination(isPresented: Binding(
            get: { openRoom != nil },
            set: { if !$0 { openRoom = nil } }
        )) {
            if let r = openRoom {
                ChatRoomView(roomId: r.id, room: r, overview: overview, cityId: overview?.cityId ?? session.cityId,
                             overviewFetchedAt: overviewFetchedAt)
            }
        }
    }

    // MARK: Загрузка

    private func run() async {
        guard session.isLoggedIn, scenePhase == .active else { return }
        // Флаги раздела и список комнат — параллельно (раньше шли друг за другом).
        async let flags: Void = features.refresh()
        await load(silent: overview != nil)
        await flags
        guard features.current.cityChat else { loading = false; return }
        // П-93: открыли список — истёкшие «без звука» запасного пути вернуть сразу.
        if await CityChatMuteSync.restoreDue() { await load(silent: true) }
        // Мгновенная доставка: событие любой комнаты города → перезапрос списка с дебаунсом (~1 с, не чаще раза в 3 с).
        let wake = CityChatListWake()
        var rt: Task<Void, Never>?
        defer { rt?.cancel() }
        var waitedMs = 0
        var muteMs = 0
        while !Task.isCancelled {
            if rt == nil, let ch = overview?.realtimeChannel, !ch.isEmpty {
                rt = startRealtime(channel: ch, wake: wake)
            }
            do { try await Task.sleep(nanoseconds: 250 * 1_000_000) } catch { return }
            waitedMs += 250
            muteMs += 250
            // Таймер беззвучного: раз в 15 с проверить сроки (подпись «до 18:40» и возврат уровня).
            if muteMs >= 15_000 {
                muteMs = 0
                if await CityChatMuteSync.restoreDue() {
                    await load(silent: true)
                } else if overview?.rooms.contains(where: { muteState($0).isOn }) == true {
                    muteClock = Date()   // срок мог выйти — перерисовать подписи и счётчики
                }
            }
            if wake.shouldLoad() {
                waitedMs = 0
                wake.markLoaded()
                await load(silent: true)
            } else if waitedMs >= 120_000 {
                waitedMs = 0
                wake.markLoaded()
                await load(silent: true)
            }
        }
    }

    private func startRealtime(channel: String, wake: CityChatListWake) -> Task<Void, Never> {
        return CityChatRealtime.start(
            channel: channel,
            onLive: { live in if live { wake.noteEvent() } },
            onEvent: { _ in wake.noteEvent() })
    }

    private func load(silent: Bool) async {
        if !silent { loading = true }
        let epoch = session.accountEpoch   // поздний ответ прежнего аккаунта не должен лечь в кэш и на экран
        do {
            let o = try await ChatAPI.overview(cityId: session.cityId)
            guard epoch == session.accountEpoch else { return }   // loading уже принадлежит новой загрузке
            overview = o
            overviewFetchedAt = Date()
            CityChatCache.shared.putOverview(o, fromServer: true)
            error = nil
        } catch is CancellationError {
            return
        } catch {
            if !silent || overview == nil { self.error = CityAPI.message(error) }
        }
        loading = false
    }

    /// Вышли / вошли другим человеком: список комнат, правила и «свои» флаги прежнего аккаунта не показываем.
    private func forgetAccount() {
        overview = nil
        overviewFetchedAt = Date.distantPast
        error = nil
        loading = true
        sheet = nil
        toast = nil
        muteBusy = false
    }

    /// Вернулись из комнаты: счётчики непрочитанного там уже обновились (markRead) — берём их из кэша.
    private func syncUnreadFromCache() {
        guard var o = overview,
              let c = CityChatCache.shared.overview(for: o.cityId > 0 ? o.cityId : session.cityId, maxAge: 3600) else { return }
        var changed = false
        for i in o.rooms.indices {
            guard let r = c.rooms.first(where: { $0.id == o.rooms[i].id }) else { continue }
            if r.unread != o.rooms[i].unread {
                o.rooms[i].unread = r.unread
                changed = true
            }
            // П-93: уровень и беззвучный режим, изменённые в комнате, — тоже из кэша (иначе список держал бы старые).
            if r.notifyLevel != o.rooms[i].notifyLevel || r.notifyMuteKnown != o.rooms[i].notifyMuteKnown
                || r.notifyMuteUntil != o.rooms[i].notifyMuteUntil || r.notifyMuteForever != o.rooms[i].notifyMuteForever {
                o.rooms[i].notifyLevel = r.notifyLevel
                o.rooms[i].notifyMuteKnown = r.notifyMuteKnown
                o.rooms[i].notifyMuteUntil = r.notifyMuteUntil
                o.rooms[i].notifyMuteForever = r.notifyMuteForever
                changed = true
            }
        }
        if changed { overview = o }
    }

    // MARK: Состояния

    private var guestState: some View {
        VStack(spacing: YMSpace.md) {
            Text("💬").ymFont(44)
            Text("Чат города").font(YMFont.headline).foregroundStyle(YMColor.text)
            Text("Войдите, чтобы читать и писать соседям")
                .font(YMFont.body).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
            Button { sheet = .login } label: { Text("Войти") }
                .buttonStyle(YMPrimaryButtonStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.top, YMSpace.xxl)
    }

    private var unavailable: some View {
        VStack(spacing: YMSpace.md) {
            Text("💬").ymFont(44)
            Text("Чат города сейчас недоступен").font(YMFont.headline).foregroundStyle(YMColor.text)
            Text("Загляните позже").font(YMFont.body).foregroundStyle(YMColor.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, YMSpace.xxl)
    }

    @ViewBuilder
    private var listContent: some View {
        if loading && overview == nil {
            ForEach([-1, -2, -3], id: \.self) { _ in
                SkeletonBox(radius: YMRadius.card).frame(height: 84)
            }
        } else if let e = error, overview == nil {
            ErrorRetryView(message: e) { Task { await load(silent: false) } }
                .frame(maxWidth: .infinity)
                .padding(.top, YMSpace.xxl)
        } else if let o = overview {
            if o.rooms.isEmpty {
                Text("Комнат пока нет").font(YMFont.body).foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity).padding(.top, YMSpace.xxl)
            }
            let total = unreadTotalAudible(o)
            if total > 0 {
                Text("Непрочитанных: \(unreadTotalText(total))")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            ForEach(o.rooms) { r in
                Button { Haptics.light(); openRoom = r } label: { roomCard(r) }
                    .buttonStyle(.plain)
                    .contextMenu { muteMenu(r) }
            }
        }
    }

    private func unreadTotalText(_ n: Int) -> String {
        n >= 999 ? "999+" : String(n)
    }

    // MARK: П-93: беззвучные комнаты

    private var muteCityKey: Int { (overview?.cityId ?? 0) > 0 ? (overview?.cityId ?? 0) : (session.cityId ?? 0) }

    private func muteState(_ r: ChatRoom) -> CityChatMuteState {
        CityChatMuteStore.shared.state(room: r, cityId: muteCityKey, now: max(muteClock, Date()))
    }

    /// Как Telegram: беззвучные комнаты в общий счётчик не входят. Считаем сами — сумма unread НЕбеззвучных комнат
    /// (не вычитанием из unread_total: сайт может уже исключать беззвучные, а счётчики комнат после чтения
    /// берутся из кэша). Сервер прислал unread_total_audible — берём его; комнаты с тех пор могли прочитать,
    /// поэтому не больше своей суммы.
    private func unreadTotalAudible(_ o: ChatOverview) -> Int {
        let sum = o.rooms.filter { !muteState($0).isOn }.reduce(0) { $0 + max(0, $1.unread) }
        let local = min(sum, 999)
        if let server = o.unreadTotalAudible { return min(server, local) }
        return local
    }

    /// Долгое нажатие на комнату: «Без звука на 1 час / 1 день / навсегда» или «Включить звук».
    @ViewBuilder
    private func muteMenu(_ r: ChatRoom) -> some View {
        if muteState(r).isOn {
            Button { setMute(.off, room: r) } label: { Label(CityChatMuteChoice.off.title, systemImage: "bell") }
        } else {
            ForEach(CityChatMuteChoice.muteChoices, id: \.self) { c in
                Button { setMute(c, room: r) } label: { Label(c.title, systemImage: "bell.slash") }
            }
        }
    }

    private func setMute(_ choice: CityChatMuteChoice, room r: ChatRoom) {
        guard !muteBusy else { return }
        muteBusy = true
        let epoch = session.accountEpoch
        let cid = overview?.cityId ?? session.cityId
        let key = muteCityKey
        let t: Task<Void, Never> = Task {
            let out = await CityChatMuteSync.apply(choice, roomId: r.id, cityId: cid, cityKey: key, currentLevel: r.notifyLevel)
            muteBusy = false
            guard epoch == session.accountEpoch else { return }
            applyMuteOutcome(out, roomId: r.id)
        }
        _ = t
    }

    private func applyMuteOutcome(_ out: CityChatMuteOutcome, roomId: Int) {
        guard out.ok else {
            toast = out.error ?? "Не удалось выполнить действие"
            return
        }
        if var o = overview, let i = o.rooms.firstIndex(where: { $0.id == roomId }) {
            o.rooms[i].applyMute(out)
            overview = o
            CityChatCache.shared.putOverview(o)
        }
        muteClock = Date()
        toast = out.toast
    }

    private func roomCard(_ r: ChatRoom) -> some View {
        let mute = muteState(r)
        return HStack(alignment: .top, spacing: 12) {
            Text(r.icon).ymFont(30).frame(width: 40)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(r.title).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(1)
                    if r.readOnly {
                        Text("Только объявления").font(YMFont.caption2).foregroundStyle(YMColor.muted)
                    }
                }
                if let d = r.description {
                    Text(d).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                if let l = r.lastMessage {
                    Text("\(l.authorName): \(l.text)").font(YMFont.caption).foregroundStyle(YMColor.text).lineLimit(1)
                }
                Text("сейчас в чате: \(r.online)").font(YMFont.caption2).foregroundStyle(YMColor.muted)
                if let ml = CityChatMuteLogic.label(mute, now: max(muteClock, Date())) {
                    Text(ml).font(YMFont.caption2).foregroundStyle(YMColor.muted)
                }
            }
            Spacer(minLength: 0)
            if mute.isOn {
                // П-93: 🔕 беззвучная комната.
                Image(systemName: "bell.slash.fill").font(.system(size: 12)).foregroundStyle(YMColor.muted)
                    .accessibilityLabel("Без звука")
            } else if r.notifyLevel == "none" {
                Image(systemName: "bell.slash").font(.system(size: 12)).foregroundStyle(YMColor.muted)
                    .accessibilityLabel("Уведомления выключены")
            }
            if r.unread > 0 {
                unreadBadge(r.unread, muted: mute.isOn)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 18)
        .contentShape(Rectangle())
    }

    /// Счётчик непрочитанного: у беззвучной комнаты серый (как в Telegram), у обычной — акцентный.
    @ViewBuilder
    private func unreadBadge(_ n: Int, muted: Bool) -> some View {
        let text = n >= 999 ? "999+" : "\(n)"
        if muted {
            Text(text)
                .font(YMFont.caption2).foregroundStyle(YMColor.text)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(YMColor.muted.opacity(0.25), in: Capsule())
        } else {
            Text(text)
                .font(YMFont.caption2).foregroundStyle(YMPalette.goldInk)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(YMUi.accentFill, in: Capsule())
        }
    }

    @ViewBuilder
    private func sheetContent(_ s: ChatRoomsSheet) -> some View {
        switch s {
        case .login:
            NavigationStack {
                AuthView(onAuthed: { sheet = nil })
            }
            .environmentObject(Session.shared)
        case .rules:
            ChatRulesSheet(text: overview?.rulesText ?? "", accepted: overview?.rulesAccepted ?? true,
                           onAccept: { await acceptRules() },
                           onClose: { sheet = nil })
        }
    }

    private func acceptRules() async {
        guard let v = overview?.rulesVersion else { return }
        do {
            try await ChatAPI.acceptRules(version: v)
            overview?.rulesAccepted = true
            if overview?.me.code == "rules_not_accepted" {
                overview?.me.canWrite = true
                overview?.me.code = nil
                overview?.me.reason = nil
            }
            if let o = overview { CityChatCache.shared.putOverview(o) }
            sheet = nil
        } catch {
            // Не вышло — окно остаётся открытым, можно нажать «Принимаю» ещё раз.
            Haptics.error()
        }
    }
}

/// Дебаунс обновления списка комнат по событиям сокета (только главный поток).
@MainActor
final class CityChatListWake {
    private var pendingSince: Date?
    private var lastLoad = Date.distantPast

    func noteEvent() {
        if pendingSince == nil { pendingSince = Date() }
    }

    /// Есть событие старше 1 с и прошлая загрузка была не позже, чем 3 с назад.
    func shouldLoad() -> Bool {
        guard let s = pendingSince else { return false }
        let now = Date()
        return now.timeIntervalSince(s) >= 1.0 && now.timeIntervalSince(lastLoad) >= 3.0
    }

    func markLoaded() {
        pendingSince = nil
        lastLoad = Date()
    }
}
