import SwiftUI

// «Чат города» (А5459): окно правил и жалоба на сообщение.

/// Правила чата: rules.text — markdown-лайт. «Принимаю» — только если правила ещё не приняты.
struct ChatRulesSheet: View {
    let text: String
    let accepted: Bool
    let onAccept: () async -> Void
    let onClose: () -> Void

    @State private var busy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YMSpace.sm) {
                    Text("Правила чата города").font(YMFont.title3).foregroundStyle(YMColor.text)
                    ForEach(Array(ChatMarkdown.lines(text).enumerated()), id: \.offset) { pair in
                        if pair.element.characters.isEmpty {
                            Color.clear.frame(height: 4)
                        } else {
                            Text(pair.element).font(YMFont.body).foregroundStyle(YMColor.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(YMSpace.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(YMColor.bg.ignoresSafeArea())
            .safeAreaInset(edge: .bottom) {
                if !accepted {
                    Button { accept() } label: { Text(busy ? "Сохраняем…" : "Принимаю") }
                        .buttonStyle(YMPrimaryButtonStyle())
                        .disabled(busy)
                        .padding(.horizontal, YMSpace.xl)
                        .padding(.vertical, YMSpace.md)
                        .background(YMColor.bg)
                }
            }
            .navigationTitle("Правила")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { onClose() }
                }
            }
        }
    }

    private func accept() {
        guard !busy else { return }
        busy = true
        Task {
            await onAccept()
            busy = false
        }
    }
}

/// Жалоба на сообщение: причина + комментарий.
struct ChatReportSheet: View {
    let messageId: Int
    let onSend: (String, String) async -> Bool
    let onClose: () -> Void

    @State private var reason = ""
    @State private var comment = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YMSpace.md) {
                    Text("Что не так?").font(YMFont.title3).foregroundStyle(YMColor.text)
                    ForEach(ChatReportReason.all) { r in
                        reasonRow(code: r.code, label: r.label)
                    }
                    Text("Комментарий (необязательно)").font(YMFont.caption).foregroundStyle(YMColor.muted)
                        .padding(.top, YMSpace.sm)
                    TextField("Что именно нарушает правила", text: $comment, axis: .vertical)
                        .lineLimit(3...5)
                        .font(YMFont.body)
                        .padding(12)
                        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                        .onChange(of: comment) { v in
                            if v.count > 200 { comment = String(v.prefix(200)) }
                        }
                    Text("\(comment.count)/200")
                        .font(YMFont.caption).foregroundStyle(comment.count >= 200 ? Color.red : YMColor.muted)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    Button { send() } label: { Text(busy ? "Отправляем…" : "Отправить жалобу") }
                        .buttonStyle(YMPrimaryButtonStyle())
                        .disabled(reason.isEmpty || busy)
                        .padding(.top, YMSpace.md)
                }
                .padding(YMSpace.xl)
            }
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle("Пожаловаться")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { onClose() }
                }
            }
        }
    }

    private func reasonRow(code: String, label: String) -> some View {
        Button { reason = code; Haptics.selection() } label: {
            HStack {
                Text(label).font(YMFont.body).foregroundStyle(YMColor.text)
                Spacer(minLength: 0)
                Image(systemName: reason == code ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(reason == code ? YMColor.accent : YMColor.muted)
            }
            .padding(14)
            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func send() {
        guard !reason.isEmpty, !busy else { return }
        busy = true
        Task {
            let ok = await onSend(reason, comment)
            busy = false
            if ok { onClose() }
        }
    }
}
