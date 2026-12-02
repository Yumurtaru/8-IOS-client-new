import SwiftUI
import UIKit

// «Чат города»: строки ленты, пузырь сообщения и поле ввода — отдельно от ChatRoomView,
// чтобы лента не пересобиралась при наборе текста (поле смотрит на composer, а не на модель комнаты).

// MARK: - Даты и серии

enum CityChatDates {
    private static let months = ["января", "февраля", "марта", "апреля", "мая", "июня",
                                 "июля", "августа", "сентября", "октября", "ноября", "декабря"]

    /// Подпись разделителя по ключу дня «2026-12-01»: «Сегодня», «Вчера», «1 декабря», для другого года — «1 декабря 2025».
    static func label(_ key: String) -> String {
        let p = key.split(separator: "-")
        guard p.count == 3, let y = Int(p[0]), let mo = Int(p[1]), let d = Int(p[2]), mo >= 1, mo <= 12 else { return "" }
        let cal = Calendar.current
        let now = Date()
        let t = cal.dateComponents([.year, .month, .day], from: now)
        if t.year == y && t.month == mo && t.day == d { return "Сегодня" }
        if let yd = cal.date(byAdding: .day, value: -1, to: now) {
            let c = cal.dateComponents([.year, .month, .day], from: yd)
            if c.year == y && c.month == mo && c.day == d { return "Вчера" }
        }
        let base = "\(d) \(months[mo - 1])"
        if let ty = t.year, ty != y { return "\(base) \(y)" }
        return base
    }

    /// «16:40» из подписи времени (в ней может быть и «01.12 16:40»): в пузыре показываем только время.
    static func clock(_ label: String) -> String {
        String(label.suffix(5))
    }

    /// Минуты от полуночи по подписи «…16:40»; nil — разобрать нельзя.
    static func minutes(_ label: String) -> Int? {
        let parts = clock(label).split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) else { return nil }
        return h * 60 + m
    }

    static func sameAuthor(_ a: CityChatMessage, _ b: CityChatMessage) -> Bool {
        if a.mine != b.mine { return false }
        if let x = a.author.id, let y = b.author.id { return x == y }
        return a.author.id == nil && b.author.id == nil && a.author.name == b.author.name
    }

    /// Продолжает ли сообщение серию предыдущего: тот же автор, тот же день, пауза не больше 5 минут.
    static func continuesSeries(_ prev: CityChatMessage, _ m: CityChatMessage) -> Bool {
        if prev.isRejectedMine || m.isRejectedMine { return false }
        if !sameAuthor(prev, m) || prev.dayKey != m.dayKey { return false }
        guard let a = minutes(prev.timeLabel), let b = minutes(m.timeLabel) else { return false }
        return b - a >= 0 && b - a <= 5
    }
}

// MARK: - Строки ленты

struct CityChatBubbleInfo: Equatable {
    var isFirst = true
    var canEdit = false
    var highlighted = false
    /// Писать можно (нет блокирующей плашки): иначе скрыты «Ответить» / «Изменить», свайп выключен.
    var canReply = true
    /// Реакции можно ставить (нет запрета писать от модератора / 403 на реакцию): иначе чипы не нажимаются.
    var canReact = true
}

enum CityChatRow: Identifiable {
    case older
    /// Вверху истории, когда старше грузить нечего: «Сообщения старше N дней скрываются».
    case ageLimit(String)
    case divider
    case date(key: String, label: String)
    case msg(CityChatMessage, CityChatBubbleInfo)
    case out(ChatOutgoing)

    var id: String {
        switch self {
        case .older: return "older"
        case .ageLimit: return "agelimit"
        case .divider: return "divider"
        case .date(let key, _): return "d\(key)"
        case .msg(let m, _): return "m\(m.id)"
        case .out(let o): return "o\(o.clientId)"
        }
    }
}

// MARK: - Упоминания в тексте

enum CityChatMentionText {
    /// Текст с выделенными «@Имя» упомянутых жителей. Нет упоминаний / ни одно не нашлось в тексте — nil
    /// (тогда рисуем обычный Text). Строим сегментами по String-индексам: индексы AttributedString не нужны.
    static func attributed(_ text: String, mentions: [CityChatMention], color: Color?) -> AttributedString? {
        let needles = mentions.map { "@\($0.name)" }.filter { $0.count > 1 }
        guard !needles.isEmpty, text.contains("@") else { return nil }
        var out = AttributedString()
        var rest = Substring(text)
        var found = false
        while !rest.isEmpty {
            var best: Range<Substring.Index>?
            for n in needles {
                guard let r = rest.range(of: n) else { continue }
                if let b = best {
                    if r.lowerBound < b.lowerBound { best = r }
                } else {
                    best = r
                }
            }
            guard let r = best else { break }
            found = true
            if r.lowerBound > rest.startIndex { out.append(AttributedString(String(rest[rest.startIndex..<r.lowerBound]))) }
            var seg = AttributedString(String(rest[r]))
            seg.inlinePresentationIntent = .stronglyEmphasized
            if let c = color { seg.foregroundColor = c }
            out.append(seg)
            rest = rest[r.upperBound...]
        }
        guard found else { return nil }
        if !rest.isEmpty { out.append(AttributedString(String(rest))) }
        return out
    }
}

// MARK: - Разделитель даты

struct CityChatDateChip: View {
    let label: String

    var body: some View {
        Text(label)
            .font(YMFont.caption2).foregroundStyle(YMColor.muted)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(YMColor.surface, in: Capsule())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Аватар

struct CityChatAvatar: View {
    let author: ChatAuthor
    var size: CGFloat = 30

    var body: some View {
        ZStack {
            Circle().fill(YMUi.accentFill)
            if author.badge == "city" {
                Image(systemName: "megaphone.fill")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(YMPalette.goldInk)
            } else {
                Text(String(author.name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.42, weight: .heavy))
                    .foregroundStyle(YMPalette.goldInk)
                // П-90: превью 200 px, если сервер прислал; иначе исходная картинка.
                if let url = API.imageURL(author.avatarThumb ?? author.avatar) {
                    CachedAsyncImage(url: url, maxPixel: 96) { phase in
                        if let img = phase.image {
                            img.resizable().scaledToFill()
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

// MARK: - Пузырь

/// Equatable: перерисовывается, только когда изменилось само сообщение, его положение в серии или подсветка.
/// model и замыкания в сравнении не участвуют (модель — один и тот же объект).
struct CityChatBubble: View, Equatable {
    let message: CityChatMessage
    let info: CityChatBubbleInfo
    let reactionChoices: [String]
    let model: ChatRoomModel
    let onFocus: (Int) -> Void
    let onReply: (CityChatMessage) -> Void
    let onEdit: (CityChatMessage) -> Void
    let onHint: (String) -> Void

    /// Сдвиг при свайпе: GestureState сбрасывается сам, в т.ч. при отмене жеста (onEnded тогда не зовётся).
    @GestureState private var dragX: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    nonisolated static func == (a: CityChatBubble, b: CityChatBubble) -> Bool {
        a.message == b.message && a.info == b.info && a.reactionChoices == b.reactionChoices
    }

    private var m: CityChatMessage { message }
    private var textColor: Color { m.mine ? YMPalette.goldInk : YMColor.text }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if m.mine {
                Spacer(minLength: 48)
            } else {
                avatarSlot
            }
            VStack(alignment: m.mine ? .trailing : .leading, spacing: 3) {
                VStack(alignment: m.mine ? .trailing : .leading, spacing: 3) {
                    if !m.mine && info.isFirst { authorLine }
                    bubble
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(a11yLabel)
                .accessibilityActions {
                    if canReplyNow { Button("Ответить") { onReply(m) } }
                    Button("Копировать") { copyText() }
                }
                if !m.reactions.isEmpty { reactionsRow }
            }
            // iPad / альбом: пузырь не растягивается на всю ширину (по размеру текста остаётся как был).
            .frame(maxWidth: 560, alignment: m.mine ? .trailing : .leading)
            if !m.mine { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity, alignment: m.mine ? .trailing : .leading)
        .padding(.top, info.isFirst ? 8 : 2)
        .offset(x: dragX)
        .animation(.easeOut(duration: 0.2), value: dragX)
        .simultaneousGesture(swipe)
        .onAppear { shown() }
    }

    private func shown() {
        model.noteSeen(id: m.id)
        model.loadOlderIfNeeded(visibleId: m.id)
    }

    // Аватар только у первого сообщения серии; у остальных — пустое место, чтобы пузыри были в одну колонку.
    @ViewBuilder
    private var avatarSlot: some View {
        if info.isFirst {
            CityChatAvatar(author: m.author, size: 30)
        } else {
            Color.clear.frame(width: 30, height: 30)
        }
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

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let r = m.replyTo { quote(r) }
            messageText
            footer
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(m.mine ? YMUi.accentFill : YMColor.surface,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(YMColor.accent, lineWidth: info.highlighted ? 2 : (m.mentionsMe && !m.mine ? 1 : 0))
        )
        .animation(.easeOut(duration: 0.3), value: info.highlighted)
        .onTapGesture(count: 2) { doubleTap() }
        // Подсветка меню по форме пузыря, а не по прямоугольнику с отступами.
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu { menu }
    }

    /// Текст сообщения; «@Имя» упомянутых жителей (П-90) выделены, без упоминаний — обычный Text.
    @ViewBuilder
    private var messageText: some View {
        if let a = CityChatMentionText.attributed(m.text ?? "", mentions: m.mentions, color: m.mine ? nil : YMColor.accent) {
            Text(a)
                .font(YMFont.body).foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(m.text ?? "")
                .font(YMFont.body).foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func quote(_ r: ChatReplyRef) -> some View {
        Button { quoteTapped(r) } label: {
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

    /// Цитата без текста — сообщение удалено / скрыто: переходить некуда, только подсказка.
    private func quoteTapped(_ r: ChatReplyRef) {
        if r.text == nil { onHint("Сообщение удалено") } else { onFocus(r.id) }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if m.isPending { Text(m.statusText ?? "На проверке").font(YMFont.caption2).foregroundStyle(textColor.opacity(0.75)) }
            if m.editedAt != nil { Text("изменено").font(YMFont.caption2).foregroundStyle(textColor.opacity(0.6)) }
            Text(CityChatDates.clock(m.timeLabel)).font(YMFont.caption2).foregroundStyle(textColor.opacity(0.6))
        }
    }

    /// Крупный шрифт: реакции переносятся по строкам (FlexibleWrap, Layout iOS 16), иначе уезжают за край пузыря.
    @ViewBuilder
    private var reactionsRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            FlexibleWrap(spacing: 4) { reactionButtons }
        } else {
            HStack(spacing: 4) { reactionButtons }
        }
    }

    @ViewBuilder
    private var reactionButtons: some View {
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
            .disabled(!info.canReact && !r.mine)
            .accessibilityLabel(reactionLabel(r))
        }
    }

    private func reactionLabel(_ r: ChatReaction) -> String {
        r.mine ? "\(r.emoji) \(r.count), ваша реакция" : "\(r.emoji) \(r.count)"
    }

    // MARK: Контекстное меню

    @ViewBuilder
    private var menu: some View {
        Button { copyText() } label: { Label("Копировать", systemImage: "doc.on.doc") }
        if !m.isPending {
            if info.canReply {
                Button { onReply(m) } label: { Label("Ответить", systemImage: "arrowshape.turn.up.left") }
            }
            if !reactionChoices.isEmpty {
                Menu {
                    ForEach(reactionChoices, id: \.self) { e in
                        Button { model.toggleReaction(m, emoji: e) } label: { reactionItem(e) }
                    }
                } label: { Label("Реакция", systemImage: "face.smiling") }
            }
        }
        if info.canEdit && info.canReply {
            Button { onEdit(m) } label: { Label("Изменить", systemImage: "pencil") }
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

    // Галочка у реакций, которые уже поставлены.
    @ViewBuilder
    private func reactionItem(_ e: String) -> some View {
        if m.reactions.first(where: { $0.emoji == e })?.mine == true {
            Label(e, systemImage: "checkmark")
        } else {
            Text(e)
        }
    }

    // MARK: Действия

    private func copyText() {
        UIPasteboard.general.string = m.text ?? ""
        onHint("Скопировано")
    }

    /// Ответить можно: сообщение не на проверке и писать в чат можно.
    private var canReplyNow: Bool { !m.isPending && info.canReply }

    /// Двойной тап — первая реакция из списка сервера (повторный тап снимает её).
    private func doubleTap() {
        guard !m.isPending, let first = reactionChoices.first else { return }
        Haptics.selection()
        model.toggleReaction(m, emoji: first)
    }

    private var a11yLabel: String {
        let who = m.mine ? "Вы" : m.author.name
        var s = "\(who): \(m.text ?? ""), \(CityChatDates.clock(m.timeLabel))"
        if let r = m.replyTo { s = "\(who), ответ на \(r.authorName): \(m.text ?? ""), \(CityChatDates.clock(m.timeLabel))" }
        if m.isPending { s += ", на проверке" }
        if m.mentionsMe && !m.mine { s += ", упоминание вас" }
        if m.editedAt != nil { s += ", изменено" }
        return s
    }

    // MARK: Свайп для ответа

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .updating($dragX) { v, state, _ in
                state = (canReplyNow && isHorizontalLeft(v.translation)) ? max(v.translation.width, -80) : 0
            }
            .onEnded { v in swipeEnded(v.translation) }
    }

    private func isHorizontalLeft(_ t: CGSize) -> Bool {
        t.width < 0 && abs(t.width) > 2 * abs(t.height)
    }

    private func swipeEnded(_ t: CGSize) {
        let fire = canReplyNow && isHorizontalLeft(t) && t.width < -60
        if fire {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onReply(m)
        }
    }
}

// MARK: - Поле ввода

/// Поле ввода, плашка ответа/правки, подсказки. Смотрит на composer: набор текста и тик «медленного режима»
/// перерисовывают только этот вид, а не ленту.
struct CityChatComposerView: View {
    @ObservedObject var composer: CityChatComposerModel
    let model: ChatRoomModel
    let textMax: Int
    /// Секунды «медленного режима» для обычного жителя (0 — нет или админ).
    let slowModeSec: Int
    /// Растёт при «Ответить» / «Изменить»: тогда ставим фокус в поле.
    let focusRequest: Int

    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Были внизу ленты, когда поле получило фокус: при росте числа строк черновика держим низ.
    @State private var stickBottom = false
    @State private var draftLines = 1

    var body: some View {
        VStack(spacing: 6) {
            if let r = composer.replyTo {
                contextBar(title: "Ответ на \(r.author.name)", subtitle: r.text ?? "") { composer.replyTo = nil }
            }
            if let e = composer.editing {
                contextBar(title: "Изменение", subtitle: e.text ?? "", busy: composer.savingEdit) { model.cancelEdit() }
            }
            if !composer.mentionHits.isEmpty { mentionList }
            inputRow
            footer
        }
        .padding(.horizontal, YMSpace.lg).padding(.vertical, 8)
        .background(YMColor.surface)
        .onChange(of: focusRequest) { _ in focused = true }
        .onChange(of: focused) { f in focusChanged(f) }
        .onChange(of: composer.draft) { v in
            model.noteActivity()
            draftChanged(v)
            model.draftChangedForMentions(v)
        }
    }

    /// П-90: подсказка «@» — жители комнаты по началу имени; тап вставляет «@Имя » и запоминает id для mention_ids.
    private var mentionList: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(composer.mentionHits) { p in
                    mentionChip(p)
                }
            }
        }
    }

    private func mentionChip(_ p: CityChatPerson) -> some View {
        Button { Haptics.selection(); model.pickMention(p) } label: {
            HStack(spacing: 6) {
                CityChatAvatar(author: p.author, size: 24)
                Text(p.name).font(YMFont.subhead).foregroundStyle(YMColor.text).lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(YMColor.bg, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Упомянуть \(p.name)")
    }

    /// Многострочный ввод поднимает поле и сжимает ленту: если были внизу — остаёмся внизу.
    private func draftChanged(_ v: String) {
        let n = v.split(separator: "\n", omittingEmptySubsequences: false).count
        guard n != draftLines else { return }
        draftLines = n
        if stickBottom && model.atBottom { model.scrollToBottom(animated: false) }
    }

    // Фокус на поле: если были внизу — удержать низ ленты, когда поднимется клавиатура.
    private func focusChanged(_ f: Bool) {
        stickBottom = f && model.atBottom
        guard f else { return }
        model.noteActivity()
        if model.atBottom { model.scrollToBottom(animated: false) }
    }

    /// busy: идёт сохранение — вместо «✕» крутилка (отмена в этот момент затёрла бы набранное ответом сервера).
    private func contextBar(title: String, subtitle: String, busy: Bool = false, onClose: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(YMColor.accent).frame(width: 3)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(YMFont.caption2).foregroundStyle(YMColor.accent)
                Text(subtitle).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            if busy {
                ProgressView().frame(width: 28, height: 28)
            } else {
                Button { onClose() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(YMColor.muted).font(.system(size: 18))
                }
                .accessibilityLabel("Отмена")
            }
        }
        .frame(minHeight: 36)
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Сообщение", text: $composer.draft, axis: .vertical)
                .focused($focused)
                .lineLimit(inputLines)
                .font(YMFont.body)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(YMColor.bg, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Button { Haptics.light(); model.send() } label: {
                Image(systemName: composer.editing == nil ? "arrow.up.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(canSend ? YMColor.accent : YMColor.muted.opacity(0.5))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(!canSend)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel(composer.editing == nil ? "Отправить" : "Сохранить")
        }
    }

    /// На размерах шрифта для доступности поле короче: иначе оно съедает почти весь экран.
    private var inputLines: ClosedRange<Int> {
        dynamicTypeSize.isAccessibilitySize ? 1...3 : 1...5
    }

    private var canSend: Bool {
        let t = composer.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let free = composer.editing != nil || composer.cooldown == 0
        // Больше 15 строк сервер отвечает 422: кнопка гаснет вместе с красным предупреждением под полем.
        return !t.isEmpty && free && !composer.savingEdit && ChatLogic.textLength(t) <= textMax
            && CityChatComposerModel.lineCount(t) <= composer.maxLinesLimit
    }

    /// Строк после схлопывания пустых (см. CityChatComposerModel.lineCount); пусто — 0.
    private func lineCount(_ draft: String) -> Int {
        CityChatComposerModel.lineCount(draft)
    }

    @ViewBuilder
    private var footer: some View {
        // Считаем по обрезанному тексту — так же, как кнопка отправки и сервер.
        let count = ChatLogic.textLength(composer.draft.trimmingCharacters(in: .whitespacesAndNewlines))
        let lines = lineCount(composer.draft)
        if composer.cooldown > 0 && composer.editing == nil {
            Text("Подождите \(composer.cooldown) с, чтобы отправить снова")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
                .frame(maxWidth: .infinity, alignment: .trailing)
        } else if lines > composer.maxLinesLimit {
            Text("Слишком много строк: \(lines) из \(composer.maxLinesLimit)")
                .font(YMFont.caption).foregroundStyle(Color.red)
                .frame(maxWidth: .infinity, alignment: .trailing)
        } else if ChatLogic.showCounter(count: count, max: textMax) {
            Text("\(count) / \(textMax)")
                .font(YMFont.caption)
                .foregroundStyle(count > textMax ? Color.red : YMColor.muted)
                .frame(maxWidth: .infinity, alignment: .trailing)
        } else if slowModeSec > 0 {
            Text("Медленный режим: раз в \(slowModeSec) с")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
