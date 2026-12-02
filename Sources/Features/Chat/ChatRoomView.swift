import SwiftUI
import UIKit
import Combine

// «Чат города» (А5459): комната — пузыри, ответы, реакции, закреп, «Новые сообщения», композер.
// Опрос updates — .task(id: active): отменяется при уходе с экрана и когда приложение не на переднем плане.
// Пузырь и поле ввода — в CityChatBubbleViews.swift: поле смотрит на composer, лента не перерисовывается на каждую букву.

/// iOS 17+: лента сама открывается снизу (без прыжка). На iOS 16 — прокрутка вручную, пока список невидим.
private struct CityChatBottomAnchor: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            let a: UnitPoint? = enabled ? .bottom : nil
            content.defaultScrollAnchor(a)
        } else {
            content
        }
    }
}

struct ChatRoomView: View {
    @StateObject private var model: ChatRoomModel
    /// onChange по сети, а не onReceive: тот срабатывает при появлении и при каждом пересчёте body
    /// и сбрасывал бы backoff опроса при падающем сервере.
    @ObservedObject private var net = NetworkMonitor.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    /// «Повторить» после ошибки — перезапуск задачи экрана (загрузка + опрос), а не отдельный Task.
    @State private var runId = 0
    /// Первая прокрутка к низу / «Новым» / сообщению из push уже сделана (на iOS 16 до неё список невидим).
    @State private var scrolled = false
    @State private var highlightId: Int?
    @State private var highlightToken = 0
    @State private var hint: String?
    @State private var hintToken = 0
    /// Растёт при «Ответить» / «Изменить» — поле ввода берёт фокус.
    @State private var focusTick = 0
    /// Житель, чьи сообщения только что скрыли: плашка с кнопкой «Вернуть».
    @State private var blockedId: Int?
    /// Непрочитанные при входе (уменьшаются по мере чтения).
    @State private var entryUnread: Int
    @State private var didInitialFocus = false
    /// П-90: результат поиска, к которому перейти после закрытия окна поиска.
    @State private var pendingJumpId: Int?
    /// П-90: в «Скрытых жителях» кого-то вернули — после закрытия окна перечитать ленту.
    @State private var blockedDirty = false

    private let initialFocus: Int?

    init(roomId: Int, room: ChatRoom? = nil, overview: ChatOverview? = nil, cityId: Int? = nil, focusMessageId: Int? = nil,
         overviewFetchedAt: Date? = nil) {
        _model = StateObject(wrappedValue: ChatRoomModel(roomId: roomId, room: room, overview: overview,
                                                         cityId: cityId, focusMessageId: focusMessageId,
                                                         overviewFetchedAt: overviewFetchedAt))
        initialFocus = (focusMessageId ?? 0) > 0 ? focusMessageId : nil
        let unread = room?.unread ?? overview?.rooms.first(where: { $0.id == roomId })?.unread ?? 0
        _entryUnread = State(initialValue: unread)
    }

    private var active: Bool { scenePhase == .active }

    var body: some View {
        VStack(spacing: 0) {
            if model.fatal == nil, let p = model.room.pinned { pinnedBar(p) }
            blockedBar
            content
                .overlay(alignment: .top) { hintView }
            composerSection
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle(model.room.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { titleView }
            ToolbarItem(placement: .navigationBarTrailing) { roomMenu }
        }
        .task(id: "\(active)|\(runId)") { await run() }
        .onAppear { screenAppeared() }
        .onDisappear { screenDisappeared() }
        .onReceive(NotificationCenter.default.publisher(for: .ymChatPushed)) { note in handlePush(note) }
        .onReceive(NotificationCenter.default.publisher(for: .ymChatPollNow)) { note in handlePollNow(note) }
        .onReceive(NotificationCenter.default.publisher(for: .ymChatRestoreText)) { note in handleRestoreText(note) }
        .onReceive(Session.shared.$accountEpoch.dropFirst()) { _ in accountChanged() }
        .sheet(item: $model.sheet, onDismiss: { sheetDismissed() }) { s in
            sheetContent(s)
        }
        .errorToast($model.toast)
        .confirmationDialog("Удалить сообщение?",
                            isPresented: Binding(get: { model.deleteTarget != nil },
                                                 set: { if !$0 { model.deleteTarget = nil } }),
                            titleVisibility: .visible, presenting: model.deleteTarget) { m in
            // presenting: isPresented опускается раньше действия кнопки — цель берём из замыкания (ловушка п.23).
            Button("Удалить", role: .destructive) { confirmDelete(m) }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Скрыть сообщения жителя?",
                            isPresented: Binding(get: { model.blockTarget != nil },
                                                 set: { if !$0 { model.blockTarget = nil } }),
                            titleVisibility: .visible, presenting: model.blockTarget) { m in
            Button("Скрыть", role: .destructive) { confirmBlock(m) }
            Button("Отмена", role: .cancel) {}
        } message: { _ in
            Text("Вы больше не увидите его сообщения в чате и ленте «Мой город».")
        }
    }

    /// Любое окно закрыто: правила — ждущие сообщения вернуть в поле; поиск — перейти к выбранному; скрытые — перечитать ленту.
    private func sheetDismissed() {
        model.rulesDismissed()
        if let id = pendingJumpId {
            pendingJumpId = nil
            Task { await showFocus(id, scroll: true, direct: true) }
        }
        if blockedDirty {
            blockedDirty = false
            model.blockedListChanged()
        }
    }

    private func screenAppeared() {
        ChatLive.setLive(roomId: model.roomId, cityId: model.cityId)
        // Поле ввода смотрит на composer напрямую — модель комнаты (и лента) больше не будится набором текста.
        model.forwardComposerChanges = false
        model.visible = true
    }

    private func screenDisappeared() {
        model.visible = false
        if ChatLive.roomId == model.roomId { ChatLive.roomId = nil }
        model.flushRead()
    }

    /// Push по открытой комнате: [room, city, mid]. Чужая комната / чужой город (комнаты без города общие) — игнор.
    /// Старый формат (просто id сообщения) тоже принимаем.
    private func handlePush(_ note: Notification) {
        var id = 0
        if let d = note.object as? [String: Int] {
            guard (d["room"] ?? 0) == model.roomId else { return }
            let c = d["city"] ?? 0
            if c > 0, let mine = model.cityId, mine > 0, mine != c { return }
            id = d["mid"] ?? 0
        } else if let i = note.object as? Int {
            id = i
        }
        guard id > 0 else { return }
        // Push: сообщения нет в загруженном — идём вниз (оно новее), а не стоим на месте.
        Task { await showFocus(id, scroll: true, fromPush: true) }
    }

    /// Круг Л: push по этой открытой комнате — один опрос сразу, не ждём паузу цикла.
    private func handlePollNow(_ note: Notification) {
        guard model.visible, let d = note.object as? [String: Int], (d["room"] ?? 0) == model.roomId else { return }
        let c = d["city"] ?? 0
        if c > 0, let mine = model.cityId, mine > 0, mine != c { return }
        Task { await model.pollOnce() }
    }

    /// Неотправленное из закрывшейся модели этой же комнаты: дописываем к полю ввода открытого экрана.
    private func handleRestoreText(_ note: Notification) {
        guard model.visible, let d = note.object as? [String: Any],
              let room = d["room"] as? Int, room == model.roomId,
              let text = d["text"] as? String else { return }
        let c = (d["city"] as? Int) ?? 0
        if c > 0, let mine = model.cityId, mine > 0, mine != c { return }
        model.restoreText(text)
    }

    /// Вышли / вошли другим человеком, пока экран жив: прежнее состояние сброшено — грузим заново
    /// (после «Войти» на «нужен вход» это и есть автоповтор). Откладываем на такт: Published отдаёт значение до записи.
    private func accountChanged() {
        DispatchQueue.main.async { applyAccountChange() }
    }

    private func applyAccountChange() {
        guard model.syncAccount() else { return }
        resetViewState()
        runId += 1
    }

    private func resetViewState() {
        scrolled = false
        highlightId = nil
        hint = nil
        blockedId = nil
        entryUnread = 0
        didInitialFocus = true
    }

    private func run() async {
        guard active else { return }
        if model.syncAccount() { resetViewState() }
        if !model.started { await model.start() } else { await model.reloadOverview() }
        await initialFocusHighlight()
        await model.pollLoop()
    }

    /// Открыли из push / уведомления: подсветить сообщение (или сказать, что оно слишком старое).
    private func initialFocusHighlight() async {
        guard let f = initialFocus, !didInitialFocus, model.started, model.fatal == nil else { return }
        didInitialFocus = true
        await showFocus(f, scroll: false)
    }

    private func confirmDelete(_ m: CityChatMessage) {
        model.deleteMessage(m)
        model.deleteTarget = nil
    }

    private func confirmBlock(_ m: CityChatMessage) {
        blockedId = m.author.id
        model.blockAuthor(m)
        model.blockTarget = nil
    }

    private func restoreBlocked() {
        if let id = blockedId { model.unblock(userId: id) }
        blockedId = nil
    }

    // MARK: Подсказки и подсветка

    private func showHint(_ text: String) {
        hintToken += 1
        let tk = hintToken
        withAnimation(.easeOut(duration: 0.2)) { hint = text }
        // VoiceOver: плашка исчезает за 1,6 с и сама не читается — объявляем вслух.
        UIAccessibility.post(notification: .announcement, argument: text)
        let t: Task<Void, Never> = Task {
            do { try await Task.sleep(nanoseconds: 1_600_000_000) } catch { return }
            if hintToken == tk { withAnimation(.easeOut(duration: 0.2)) { hint = nil } }
        }
        _ = t
    }

    private func setHighlight(_ id: Int) {
        highlightToken += 1
        let tk = highlightToken
        highlightId = id
        let t: Task<Void, Never> = Task {
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            if highlightToken == tk { highlightId = nil }
        }
        _ = t
    }

    /// Перейти к сообщению (цитата, закреп, push) и подсветить; нет в истории — подсказка.
    private func showFocus(_ id: Int, scroll: Bool, fromPush: Bool = false, direct: Bool = false) async {
        guard id > 0 else { return }
        if scroll { await model.focus(id, bottomIfMissing: fromPush, direct: direct) }
        // Push мог прийти раньше опроса: сообщение новее загруженного — подтягиваем, а не ругаемся.
        if id > (model.messages.last?.id ?? 0) {
            await model.pollOnce()
            // Подтянулось — докрутить к нему (первый focus ушёл вниз, сообщения ещё не было).
            if scroll, model.messages.contains(where: { $0.id == id }) { await model.focus(id) }
        }
        if model.messages.contains(where: { $0.id == id }) {
            setHighlight(id)
        } else {
            showHint(missingHint(id))
        }
    }

    /// Почему к сообщению не перешли: старше загруженной истории (а она ещё есть) или его больше нет
    /// (скрыто / удалено / старше N дней — история загружена до границы, has_more = false).
    private func missingHint(_ id: Int) -> String {
        if model.hasMore && id < (model.messages.first?.id ?? 0) { return "Сообщение далеко в истории" }
        return "Сообщение больше недоступно"
    }

    /// «1 новое», «2 новых», «5 новых», «21 новое».
    private func newWord(_ n: Int) -> String {
        (n % 10 == 1 && n % 100 != 11) ? "новое" : "новых"
    }

    private func focusAction(_ id: Int) {
        Task { await showFocus(id, scroll: true) }
    }

    /// Фокус в поле — только если модель действительно начала ответ / правку (писать можно, окно правки не вышло).
    private func replyAction(_ m: CityChatMessage) {
        if model.startReply(m) { focusTick += 1 }
    }

    /// «Изменить и отправить снова» у своего скрытого сообщения: текст — в поле, фокус в поле.
    private func reuseAction(_ m: CityChatMessage) {
        if model.reuseRejected(m) { focusTick += 1 }
    }

    private func editAction(_ m: CityChatMessage) {
        if model.startEdit(m) { focusTick += 1 }
    }

    /// Писать можно: нет блокирующей плашки вместо поля (rules_not_accepted блоком не считается).
    private var canCompose: Bool { model.fatal == nil && model.composerBlockText == nil }

    @ViewBuilder
    private var hintView: some View {
        if let h = hint {
            Text(h)
                .font(YMFont.caption).foregroundStyle(Color.white)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Color.black.opacity(0.75), in: Capsule())
                .padding(.top, 8)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }

    // MARK: Шапка

    private var titleView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(model.room.title).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(1)
                // П-93: беззвучная комната — 🔕 рядом с названием.
                if model.muteState.isOn {
                    Image(systemName: "bell.slash.fill").font(.system(size: 11)).foregroundStyle(YMColor.muted)
                        .accessibilityLabel(model.muteLabel ?? "Без звука")
                }
            }
            if model.offline {
                Text("Нет связи, обновляем…").font(YMFont.caption).foregroundStyle(YMColor.muted)
            } else {
                Text("сейчас в чате: \(model.online)").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
        }
        // Шапка не должна распирать панель навигации на крупных размерах шрифта.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private func pinnedBar(_ p: CityChatMessage) -> some View {
        Button { focusAction(p.id) } label: {
            HStack(spacing: 8) {
                Image(systemName: "pin.fill").font(.system(size: 12)).foregroundStyle(YMColor.accent)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Закреплено").font(YMFont.caption2).foregroundStyle(YMColor.accent)
                    Text(p.text ?? "").font(YMFont.caption).foregroundStyle(YMColor.text).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, YMSpace.xl).padding(.vertical, 8)
            .background(YMColor.surface)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var blockedBar: some View {
        if blockedId != nil {
            HStack(spacing: 8) {
                Image(systemName: "eye.slash").font(.system(size: 13)).foregroundStyle(YMColor.muted)
                Text("Сообщения жителя скрыты").font(YMFont.caption).foregroundStyle(YMColor.text).lineLimit(1)
                Spacer(minLength: 0)
                Button("Вернуть") { restoreBlocked() }
                    .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                Button { blockedId = nil } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(YMColor.muted)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Закрыть")
            }
            .padding(.horizontal, YMSpace.xl).padding(.vertical, 8)
            .background(YMColor.surface)
        }
    }

    @ViewBuilder
    private func sheetContent(_ s: ChatRoomSheet) -> some View {
        switch s {
        case .rules:
            ChatRulesSheet(text: model.overview?.rulesText ?? "", accepted: model.overview?.rulesAccepted ?? false,
                           onAccept: { await model.rulesAccepted() },
                           onClose: { model.sheet = nil })
        case .report(let mid):
            ChatReportSheet(messageId: mid,
                            onSend: { reason, comment in await model.submitReport(messageId: mid, reason: reason, comment: comment) },
                            onClose: { model.sheet = nil })
        case .search:
            CityChatSearchSheet(roomId: model.roomId, cityId: model.cityId,
                                onPick: { id in pendingJumpId = id; model.sheet = nil },
                                onClose: { model.sheet = nil })
        case .blocked:
            CityChatBlockedSheet(onChanged: { blockedDirty = true }, onClose: { model.sheet = nil })
        }
    }

    // MARK: Меню комнаты (П-90)

    @ViewBuilder
    private var roomMenu: some View {
        if model.fatal == nil && model.overview != nil {
            Menu {
                muteSection
                Section("Уведомления комнаты") {
                    ForEach(ChatRoom.notifyLevels, id: \.self) { level in
                        notifyItem(level)
                    }
                }
                Button { model.sheet = .search } label: { Label("Поиск по комнате", systemImage: "magnifyingglass") }
                Button { model.sheet = .blocked } label: { Label("Скрытые жители", systemImage: "eye.slash") }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("Меню комнаты")
        }
    }

    /// П-93: как в Telegram — звук включён: «Без звука на 1 час / 1 день / навсегда»; беззвучно: подпись срока и «Включить звук».
    @ViewBuilder
    private var muteSection: some View {
        if let label = model.muteLabel {
            Section(label) {
                Button { model.setMute(.off) } label: { Label(CityChatMuteChoice.off.title, systemImage: "bell") }
                    .disabled(model.muteBusy)
            }
        } else {
            Section("Звук") {
                ForEach(CityChatMuteChoice.muteChoices, id: \.self) { c in
                    Button { model.setMute(c) } label: { Label(c.title, systemImage: "bell.slash") }
                        .disabled(model.muteBusy)
                }
            }
        }
    }

    @ViewBuilder
    private func notifyItem(_ level: String) -> some View {
        Button { model.setNotifyLevel(level) } label: {
            if model.room.notifyLevel == level {
                Label(ChatRoomModel.notifyTitle(level), systemImage: "checkmark")
            } else {
                Text(ChatRoomModel.notifyTitle(level))
            }
        }
    }

    /// «К первому непрочитанному»: непрочитанные старше загруженной страницы (вход в комнату с долгим отсутствием).
    @ViewBuilder
    private var firstUnreadButton: some View {
        if model.showFirstUnread && listVisible {
            Button { Haptics.light(); model.jumpToFirstUnread() } label: {
                Text("К первому непрочитанному")
                    .font(YMFont.subhead).foregroundStyle(YMPalette.goldInk)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(YMUi.accentFill, in: Capsule())
                    .shadow(color: Color.black.opacity(0.15), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .padding(.top, YMSpace.sm)
        }
    }

    // MARK: Список

    /// Строки ленты: разделители дат, «Новые сообщения», серии (имя/аватар только у первого в серии).
    /// Время и ключ дня уже посчитаны при разборе (timeLabel / dayKey) — здесь только сравнение строк.
    private var rows: [CityChatRow] {
        var out: [CityChatRow] = []
        if model.hasMore {
            out.append(.older)
        } else if !model.messages.isEmpty, let note = ChatLogic.ageLimitNote(days: model.limits.visibleDays) {
            out.append(.ageLimit(note))
        }
        var prev: CityChatMessage?
        var prevDay = ""
        var forceFirst = true
        let dividerId = model.dividerId
        for m in model.messages {
            if !m.dayKey.isEmpty && m.dayKey != prevDay {
                out.append(.date(key: m.dayKey, label: CityChatDates.label(m.dayKey)))
                prevDay = m.dayKey
                forceFirst = true
            }
            if let d = dividerId, d == m.id {
                out.append(.divider)
                forceFirst = true
            }
            var first = true
            if !forceFirst, let p = prev { first = !CityChatDates.continuesSeries(p, m) }
            let info = CityChatBubbleInfo(isFirst: first, canEdit: model.canEditNow(m), highlighted: highlightId == m.id, canReply: canCompose,
                                          canReact: model.canReact)
            out.append(.msg(m, info))
            prev = m
            forceFirst = false
        }
        for o in model.outbox { out.append(.out(o)) }
        return out
    }

    @ViewBuilder
    private var content: some View {
        if let f = model.fatal {
            fatalView(f)
        } else if model.loading && model.messages.isEmpty {
            VStack(spacing: YMSpace.md) {
                ForEach([-1, -2, -3], id: \.self) { _ in
                    SkeletonBox(radius: YMRadius.card).frame(height: 56)
                }
                Spacer(minLength: 0)
            }
            .padding(YMSpace.xl)
        } else if let e = model.error, model.messages.isEmpty {
            ErrorRetryView(message: e) { runId += 1 }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            messagesScroll
        }
    }

    /// Комнаты нет / раздел выключен / нужен вход: поле ввода и закреп скрыты. Не вошли — «Войти», иначе «Назад».
    @ViewBuilder
    private func fatalView(_ message: String) -> some View {
        VStack(spacing: YMSpace.md) {
            Text("😕").ymFont(44)
            Text(message)
                .font(YMFont.body).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
            if !Session.shared.isLoggedIn {
                NavigationLink { AuthView() } label: { fatalButtonLabel("Войти") }
                    .buttonStyle(.plain)
                Button { retryFatal() } label: { fatalButtonLabel("Повторить") }
                    .buttonStyle(.plain)
            } else {
                Button { dismiss() } label: { fatalButtonLabel("Назад") }
                    .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(YMSpace.xl)
    }

    private func fatalButtonLabel(_ title: String) -> some View {
        Text(title)
            .font(YMFont.headline).foregroundStyle(YMColor.accent)
            .padding(.horizontal, YMSpace.xl)
            .frame(minHeight: 44)
            .overlay(
                RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                    .strokeBorder(YMColor.accent.opacity(0.55), lineWidth: 1)
            )
    }

    /// «Повторить» под лентой: история уже есть — только перечитать overview; иначе перезапуск загрузки.
    private func retryOverview() {
        if model.started {
            Task { await model.reloadOverview(force: true) }
        } else {
            runId += 1
        }
    }

    private func retryFatal() {
        model.fatal = nil
        runId += 1
    }

    /// iOS 17+ открывает ленту снизу сама, но только если не надо идти к «Новым» / сообщению из push.
    private var anchorsBottomNatively: Bool {
        if #available(iOS 17.0, *) {
            return model.dividerId == nil && initialFocus == nil
        }
        return false
    }

    private var listVisible: Bool { scrolled || anchorsBottomNatively }

    private func firstTarget() -> (String, UnitPoint) {
        if let f = initialFocus, model.messages.contains(where: { $0.id == f }) { return ("m\(f)", .center) }
        if let d = model.dividerId { return ("m\(d)", .top) }
        return ("bottom", .bottom)
    }

    /// Первый показ: сразу к цели (низ / «Новые» / сообщение) без задержки и повтор после раскладки.
    private func firstScroll(_ proxy: ScrollViewProxy) {
        guard !scrolled else { return }
        let target = firstTarget()
        // Якорь "bottom" не на экране при входе к «Новым»/сообщению: не считаем ленту внизу (onAppear якоря вернёт true).
        if target.0 != "bottom" { model.atBottom = false }
        proxy.scrollTo(target.0, anchor: target.1)
        DispatchQueue.main.async {
            proxy.scrollTo(target.0, anchor: target.1)
            model.markListShown()
            scrolled = true
        }
    }

    private func bottomAppeared() {
        model.atBottom = true
        model.newBelow = 0
        if listVisible { model.noteVisible() }
        model.noteActivity()
    }

    private func bottomDisappeared() {
        model.atBottom = false
        model.noteActivity()
    }

    private func handleScroll(_ req: ChatScroll?, _ proxy: ScrollViewProxy) {
        guard let r = req else { return }
        model.markListShown()
        scrolled = true
        if r.animated {
            withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(r.id, anchor: r.anchor) }
        } else {
            proxy.scrollTo(r.id, anchor: r.anchor)
        }
    }

    private var messagesScroll: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if model.messages.isEmpty && model.outbox.isEmpty {
                        emptyState
                    }
                    ForEach(rows) { row in
                        rowView(row)
                    }
                    Color.clear.frame(height: 1)
                        .id("bottom")
                        .onAppear { bottomAppeared() }
                        .onDisappear { bottomDisappeared() }
                }
                .padding(.horizontal, YMSpace.lg)
                .padding(.vertical, YMSpace.sm)
            }
            .modifier(CityChatBottomAnchor(enabled: anchorsBottomNatively))
            .opacity(listVisible ? 1 : 0)
            .scrollDismissesKeyboard(.interactively)
            .onAppear { firstScroll(proxy) }
            .onChange(of: model.scrollTo) { req in handleScroll(req, proxy) }
            .onChange(of: net.online) { on in
                if on { model.networkBack() }   // сеть вернулась: сбросить backoff опроса и обновить сразу
            }
            .onChange(of: model.messages.last?.id) { _ in model.noteVisible() }
            .onChange(of: model.room.unread) { u in
                if u < entryUnread { entryUnread = max(0, u) }
            }
            .overlay(alignment: .bottomTrailing) { newButton }
            .overlay(alignment: .top) { firstUnreadButton }
        }
    }

    /// Кнопка «вниз»: всегда, пока лента не внизу. Число = непрочитанные при входе + новые, пришедшие пока листали.
    @ViewBuilder
    private var newButton: some View {
        if !model.atBottom && listVisible {
            let count = entryUnread + model.newBelow
            Button { Haptics.light(); model.scrollToBottom() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.down").font(.system(size: 14, weight: .semibold))
                    if count > 0 {
                        Text("\(count)").font(YMFont.subhead)
                    }
                }
                .foregroundStyle(YMPalette.goldInk)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(YMUi.accentFill, in: Capsule())
                .shadow(color: Color.black.opacity(0.15), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .padding(YMSpace.lg)
            .accessibilityLabel(count > 0 ? "К последним сообщениям, \(count) \(newWord(count))" : "К последним сообщениям")
        }
    }

    private var emptyState: some View {
        VStack(spacing: YMSpace.sm) {
            Text(model.room.icon).ymFont(44)
            Text("Пока тишина").font(YMFont.headline).foregroundStyle(YMColor.text)
            Text(emptySubtitle).font(YMFont.caption).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    /// «Напишите первым» — только тому, кто может писать.
    private var emptySubtitle: String {
        if model.room.readOnly && !model.isAdmin { return "Здесь публикуются только объявления" }
        if !model.me.canWrite && model.me.code != "rules_not_accepted" {
            let r = model.me.reason ?? ""
            return r.isEmpty ? "Писать в чат сейчас нельзя" : r
        }
        return "Напишите первым — жители города увидят"
    }

    @ViewBuilder
    private func rowView(_ row: CityChatRow) -> some View {
        switch row {
        case .older:
            olderRow
        case .ageLimit(let note):
            ageLimitRow(note)
        case .divider:
            dividerView
        case .date(_, let label):
            CityChatDateChip(label: label)
        case .msg(let m, let info):
            messageRow(m, info)
        case .out(let o):
            ChatOutgoingBubble(item: o, model: model)
        }
    }

    @ViewBuilder
    private func messageRow(_ m: CityChatMessage, _ info: CityChatBubbleInfo) -> some View {
        if m.isRejectedMine {
            CityChatRejectedBubble(message: m, model: model, onReuse: reuseAction)
        } else {
            CityChatBubble(message: m, info: info, reactionChoices: model.canReact ? model.limits.reactions : [], model: model,
                           onFocus: focusAction, onReply: replyAction, onEdit: editAction, onHint: showHint)
                .equatable()
        }
    }

    /// Вверху ленты: крутилка подгрузки или, если история не загрузилась, «Повторить».
    @ViewBuilder
    private var olderRow: some View {
        Group {
            if model.olderFailed {
                HStack(spacing: 10) {
                    Text("Не удалось загрузить историю").font(YMFont.caption).foregroundStyle(YMColor.muted)
                    Button("Повторить") { model.retryOlder() }
                        .font(YMFont.caption).foregroundStyle(YMColor.accent)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 8)
            }
        }
        .onAppear { model.olderRowVisible = true; loadOlderIfAllowed() }
        .onDisappear { model.olderRowVisible = false }
    }

    /// Граница видимости: старше N дней сервер жителям не отдаёт — объясняем, почему лента дальше не листается.
    private func ageLimitRow(_ note: String) -> some View {
        Text(note)
            .font(YMFont.caption).foregroundStyle(YMColor.muted)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
    }

    private func loadOlderIfAllowed() {
        guard model.olderEnabled, !model.olderFailed else { return }
        Task { await model.loadOlder() }
    }

    private var dividerView: some View {
        HStack(spacing: 8) {
            Rectangle().fill(YMColor.accent.opacity(0.4)).frame(height: 1)
            Text("Новые сообщения").font(YMFont.caption2).foregroundStyle(YMColor.accent)
            Rectangle().fill(YMColor.accent.opacity(0.4)).frame(height: 1)
        }
        .padding(.vertical, 6)
    }

    // MARK: Композер

    @ViewBuilder
    private var composerSection: some View {
        if model.fatal != nil {
            EmptyView()
        } else if model.overview == nil && !model.loading && model.overviewFailed {
            // Обзор не пришёл (ошибка сети): не вечное «Загрузка…», а повтор. Только после настоящей неудачи
            // запроса: вход из кэша без overview не должен мигать ошибкой, пока запрос ещё идёт.
            HStack(spacing: 10) {
                Text("Не удалось загрузить чат").font(YMFont.body).foregroundStyle(YMColor.muted)
                Button("Повторить") { retryOverview() }
                    .font(YMFont.body).foregroundStyle(YMColor.accent)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, YMSpace.xl).padding(.vertical, 14)
            .background(YMColor.surface)
        } else if let block = model.composerBlockText {
            Text(block)
                .font(YMFont.body).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, YMSpace.xl).padding(.vertical, 14)
                .background(YMColor.surface)
        } else {
            CityChatComposerView(composer: model.composer, model: model,
                                 textMax: model.limits.textMax,
                                 slowModeSec: model.isAdmin ? 0 : model.room.slowModeSec,
                                 focusRequest: focusTick)
        }
    }
}

// MARK: - Своё сообщение, не прошедшее проверку

private struct CityChatRejectedBubble: View {
    let message: CityChatMessage
    let model: ChatRoomModel
    /// П-90: «Изменить и отправить снова» (есть draft_text).
    let onReuse: (CityChatMessage) -> Void

    private var hasDraft: Bool { !(message.draftText ?? "").isEmpty }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 4) {
                grayBubble
                if let hint = message.statusHint, !hint.isEmpty {
                    Text(hint).font(YMFont.caption).foregroundStyle(YMColor.muted)
                        .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                }
                if hasDraft { reuseButton }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 8)
    }

    private var grayBubble: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
            Text(message.rejectedLabel)
                .font(YMFont.callout).italic().foregroundStyle(YMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(YMColor.muted.opacity(0.15), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu {
            if hasDraft {
                Button { onReuse(message) } label: { Label("Исправить и отправить", systemImage: "pencil") }
            }
            Button(role: .destructive) { model.dropLocal(message) } label: {
                Label("Удалить у себя", systemImage: "trash")
            }
        }
    }

    private var reuseButton: some View {
        Button { onReuse(message) } label: {
            Text("Исправить и отправить")
                .font(YMFont.caption).foregroundStyle(YMColor.accent)
                .frame(minHeight: 32)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Свои, ещё не подтверждённые

private struct ChatOutgoingBubble: View {
    let item: ChatOutgoing
    let model: ChatRoomModel

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Spacer(minLength: 48)
            VStack(alignment: .trailing, spacing: 3) {
                VStack(alignment: .leading, spacing: 4) {
                    if let a = item.replyAuthor { Text("Ответ на \(a)").font(YMFont.caption2).foregroundStyle(YMPalette.goldInk.opacity(0.75)) }
                    Text(item.text).font(YMFont.body).foregroundStyle(YMPalette.goldInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(YMUi.accentFill.opacity(0.65), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                stateLine
            }
            .frame(maxWidth: 560, alignment: .trailing)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 8)
    }

    @ViewBuilder
    private var stateLine: some View {
        switch item.state {
        case .sending:
            Text("Отправляется…").font(YMFont.caption2).foregroundStyle(YMColor.muted)
        case .waitingRules:
            Text("Ждёт принятия правил").font(YMFont.caption2).foregroundStyle(YMColor.muted)
        case .failed:
            HStack(spacing: 10) {
                Text("Не отправлено").font(YMFont.caption2).foregroundStyle(Color.red)
                Button("Повторить") { model.retry(item.clientId) }
                    .font(YMFont.caption2).foregroundStyle(YMColor.accent)
                Button("Убрать") { model.discard(item.clientId) }
                    .font(YMFont.caption2).foregroundStyle(YMColor.muted)
            }
        }
    }
}
