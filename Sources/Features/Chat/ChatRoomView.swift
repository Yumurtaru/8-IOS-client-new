import SwiftUI

// «Чат города» (А5459): комната — пузыри, ответы, реакции, закреп, «Новые сообщения», композер.
// Опрос updates — .task(id: active): отменяется при уходе с экрана и когда приложение не на переднем плане.

private enum ChatRow: Identifiable {
    case older
    case divider
    case msg(CityChatMessage)
    case out(ChatOutgoing)

    var id: String {
        switch self {
        case .older: return "older"
        case .divider: return "divider"
        case .msg(let m): return "m\(m.id)"
        case .out(let o): return "o\(o.clientId)"
        }
    }
}

struct ChatRoomView: View {
    @StateObject private var model: ChatRoomModel
    @Environment(\.scenePhase) private var scenePhase
    /// «Повторить» после ошибки — перезапуск задачи экрана (загрузка + опрос), а не отдельный Task.
    @State private var runId = 0

    init(roomId: Int, room: ChatRoom? = nil, overview: ChatOverview? = nil, cityId: Int? = nil, focusMessageId: Int? = nil) {
        _model = StateObject(wrappedValue: ChatRoomModel(roomId: roomId, room: room, overview: overview,
                                                         cityId: cityId, focusMessageId: focusMessageId))
    }

    private var active: Bool { scenePhase == .active }

    var body: some View {
        VStack(spacing: 0) {
            if let p = model.room.pinned { pinnedBar(p) }
            content
            composer
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle(model.room.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { titleView }
        }
        .task(id: "\(active)|\(runId)") { await run() }
        .onAppear { ChatLive.roomId = model.roomId }
        .onDisappear { if ChatLive.roomId == model.roomId { ChatLive.roomId = nil } }
        .onReceive(NotificationCenter.default.publisher(for: .ymChatPushed)) { note in
            if let id = note.object as? Int { Task { await model.focus(id) } }
        }
        .sheet(item: $model.sheet, onDismiss: { model.rulesDismissed() }) { s in
            sheetContent(s)
        }
        .errorToast($model.toast)
        .confirmationDialog("Удалить сообщение?",
                            isPresented: Binding(get: { model.deleteTarget != nil },
                                                 set: { if !$0 { model.deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { confirmDelete() }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Скрыть сообщения жителя?",
                            isPresented: Binding(get: { model.blockTarget != nil },
                                                 set: { if !$0 { model.blockTarget = nil } }),
                            titleVisibility: .visible) {
            Button("Скрыть", role: .destructive) { confirmBlock() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Вы больше не увидите его сообщения в чате и ленте «Мой город».")
        }
    }

    private func run() async {
        guard active else { return }
        if !model.started { await model.start() } else { await model.reloadOverview() }
        await model.pollLoop()
    }

    private func confirmDelete() {
        if let m = model.deleteTarget { model.deleteMessage(m) }
        model.deleteTarget = nil
    }

    private func confirmBlock() {
        if let m = model.blockTarget { model.blockAuthor(m) }
        model.blockTarget = nil
    }

    // MARK: Шапка

    private var titleView: some View {
        VStack(spacing: 0) {
            Text(model.room.title).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(1)
            Text("сейчас в чате: \(model.online)").font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
    }

    private func pinnedBar(_ p: CityChatMessage) -> some View {
        Button { Task { await model.focus(p.id) } } label: {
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
        }
    }

    // MARK: Список

    private var rows: [ChatRow] {
        var out: [ChatRow] = []
        if model.hasMore { out.append(.older) }
        for m in model.messages {
            if let d = model.dividerId, d == m.id { out.append(.divider) }
            out.append(.msg(m))
        }
        for o in model.outbox { out.append(.out(o)) }
        return out
    }

    @ViewBuilder
    private var content: some View {
        if let f = model.fatal {
            ErrorRetryView(message: f) { model.fatal = nil; runId += 1 }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private var messagesScroll: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if model.messages.isEmpty && model.outbox.isEmpty {
                        emptyState
                    }
                    ForEach(rows) { row in
                        rowView(row)
                    }
                    Color.clear.frame(height: 1)
                        .id("bottom")
                        .onAppear { model.atBottom = true; model.newBelow = 0; model.noteVisible() }
                        .onDisappear { model.atBottom = false }
                }
                .padding(.horizontal, YMSpace.lg)
                .padding(.vertical, YMSpace.sm)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.scrollTo) { req in
                guard let r = req else { return }
                if r.animated {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(r.id, anchor: r.anchor) }
                } else {
                    proxy.scrollTo(r.id, anchor: r.anchor)
                }
            }
            .onChange(of: model.messages.last?.id) { _ in model.noteVisible() }
            .overlay(alignment: .bottomTrailing) { newButton }
        }
    }

    @ViewBuilder
    private var newButton: some View {
        if !model.atBottom && model.newBelow > 0 {
            Button { Haptics.light(); model.scrollToBottom() } label: {
                Text("↓ к новым (\(model.newBelow))")
                    .font(YMFont.subhead)
                    .foregroundStyle(YMPalette.goldInk)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(YMUi.accentFill, in: Capsule())
                    .shadow(color: Color.black.opacity(0.15), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .padding(YMSpace.lg)
        }
    }

    private var emptyState: some View {
        VStack(spacing: YMSpace.sm) {
            Text(model.room.icon).ymFont(44)
            Text("Пока тишина").font(YMFont.headline).foregroundStyle(YMColor.text)
            Text("Напишите первым — жители города увидят").font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    @ViewBuilder
    private func rowView(_ row: ChatRow) -> some View {
        switch row {
        case .older:
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 8)
                .onAppear { loadOlderIfAllowed() }
        case .divider:
            dividerView
        case .msg(let m):
            if m.isRejectedMine {
                CityChatRejectedBubble(message: m, model: model)
            } else {
                ChatBubble(message: m, model: model)
            }
        case .out(let o):
            ChatOutgoingBubble(item: o, model: model)
        }
    }

    private func loadOlderIfAllowed() {
        guard model.olderEnabled else { return }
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
    private var composer: some View {
        if let block = model.composerBlockText {
            Text(block)
                .font(YMFont.body).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, YMSpace.xl).padding(.vertical, 14)
                .background(YMColor.surface)
        } else {
            VStack(spacing: 6) {
                if let r = model.replyTo { contextBar(title: "Ответ на \(r.author.name)", subtitle: r.text ?? "") { model.replyTo = nil } }
                if let e = model.editing { contextBar(title: "Изменение", subtitle: e.text ?? "") { model.cancelEdit() } }
                inputRow
                composerFooter
            }
            .padding(.horizontal, YMSpace.lg).padding(.vertical, 8)
            .background(YMColor.surface)
        }
    }

    private func contextBar(title: String, subtitle: String, onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(YMColor.accent).frame(width: 3)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(YMFont.caption2).foregroundStyle(YMColor.accent)
                Text(subtitle).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { onClose() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(YMColor.muted).font(.system(size: 18))
            }
            .accessibilityLabel("Отмена")
        }
        .frame(height: 36)
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Сообщение", text: $model.draft, axis: .vertical)
                .lineLimit(1...5)
                .font(YMFont.body)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(YMColor.bg, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Button { Haptics.light(); model.send() } label: {
                Image(systemName: model.editing == nil ? "arrow.up.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(canSend ? YMColor.accent : YMColor.muted.opacity(0.5))
            }
            .disabled(!canSend)
            .accessibilityLabel(model.editing == nil ? "Отправить" : "Сохранить")
        }
    }

    private var canSend: Bool {
        let t = model.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && model.cooldown == 0 && ChatLogic.textLength(t) <= model.limits.textMax
    }

    @ViewBuilder
    private var composerFooter: some View {
        let count = ChatLogic.textLength(model.draft)
        let max = model.limits.textMax
        if model.cooldown > 0 {
            Text("Подождите \(model.cooldown) с, чтобы отправить снова")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
                .frame(maxWidth: .infinity, alignment: .trailing)
        } else if ChatLogic.showCounter(count: count, max: max) {
            Text("\(count) / \(max)")
                .font(YMFont.caption)
                .foregroundStyle(count > max ? Color.red : YMColor.muted)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}

// MARK: - Своё сообщение, не прошедшее проверку

private struct CityChatRejectedBubble: View {
    let message: CityChatMessage
    let model: ChatRoomModel

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 48)
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                Text(message.statusText ?? "")
                    .font(YMFont.callout).italic().foregroundStyle(YMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(YMColor.muted.opacity(0.15), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contextMenu {
                Button(role: .destructive) { model.dropLocal(message) } label: {
                    Label("Удалить у себя", systemImage: "trash")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

// MARK: - Пузырь сообщения

private struct ChatBubble: View {
    let message: CityChatMessage
    let model: ChatRoomModel

    private var m: CityChatMessage { message }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if m.mine { Spacer(minLength: 48) }
            VStack(alignment: m.mine ? .trailing : .leading, spacing: 3) {
                if !m.mine { authorLine }
                bubble
                if !m.reactions.isEmpty { reactionsRow }
            }
            if !m.mine { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: m.mine ? .trailing : .leading)
    }

    private var authorLine: some View {
        HStack(spacing: 6) {
            Text(m.author.name).font(YMFont.subhead).foregroundStyle(YMColor.text)
            if let b = m.author.badgeLabel {
                Text(b).font(YMFont.caption2).foregroundStyle(YMPalette.goldInk)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(YMUi.accentFill, in: Capsule())
            }
        }
        .padding(.leading, 4)
    }

    private var textColor: Color { m.mine ? YMPalette.goldInk : YMColor.text }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let r = m.replyTo { quote(r) }
            Text(m.text ?? "")
                .font(YMFont.body).foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
            footer
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(m.mine ? YMUi.accentFill : YMColor.surface,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu { menu }
    }

    private func quote(_ r: ChatReplyRef) -> some View {
        Button { Task { await model.focus(r.id) } } label: {
            HStack(spacing: 6) {
                Rectangle().fill(m.mine ? YMPalette.goldInk.opacity(0.6) : YMColor.accent).frame(width: 2)
                VStack(alignment: .leading, spacing: 0) {
                    Text(r.authorName).font(YMFont.caption2).foregroundStyle(textColor.opacity(0.85))
                    Text(r.text ?? "Сообщение недоступно").font(YMFont.caption).foregroundStyle(textColor.opacity(0.75)).lineLimit(2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if m.isPending { Text(m.statusText ?? "На проверке").font(YMFont.caption2).foregroundStyle(textColor.opacity(0.75)) }
            if m.editedAt != nil { Text("изменено").font(YMFont.caption2).foregroundStyle(textColor.opacity(0.6)) }
            Text(ChatTime.stamp(m.createdAt)).font(YMFont.caption2).foregroundStyle(textColor.opacity(0.6))
        }
    }

    private var reactionsRow: some View {
        HStack(spacing: 4) {
            ForEach(m.reactions, id: \.emoji) { r in
                Button { Haptics.selection(); model.toggleReaction(m, emoji: r.emoji) } label: {
                    Text("\(r.emoji) \(r.count)")
                        .font(YMFont.caption)
                        .foregroundStyle(YMColor.text)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(r.mine ? YMColor.accent.opacity(0.25) : YMColor.surface, in: Capsule())
                        .overlay(Capsule().strokeBorder(r.mine ? YMColor.accent : YMColor.hairline, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        if !m.isPending {
            Button { model.startReply(m) } label: { Label("Ответить", systemImage: "arrowshape.turn.up.left") }
            if !model.limits.reactions.isEmpty {
                Menu {
                    ForEach(model.limits.reactions, id: \.self) { e in
                        Button(e) { model.toggleReaction(m, emoji: e) }
                    }
                } label: { Label("Реакция", systemImage: "face.smiling") }
            }
        }
        if m.canEdit {
            Button { model.startEdit(m) } label: { Label("Изменить", systemImage: "pencil") }
        }
        if m.canDelete {
            Button(role: .destructive) { model.deleteTarget = m } label: { Label("Удалить", systemImage: "trash") }
        }
        if !m.mine && !m.isPending {
            Button { model.sheet = .report(m.id) } label: { Label("Пожаловаться", systemImage: "exclamationmark.bubble") }
            if m.author.id != nil {
                Button(role: .destructive) { model.blockTarget = m } label: { Label("Скрыть сообщения жителя", systemImage: "eye.slash") }
            }
        }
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
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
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
