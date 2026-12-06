import SwiftUI

// Круг Т (city №1): «Заблокированные авторы» в «Моём городе» — список и «Разблокировать».
// GET api/v1/feed/blocks → items[] (FeedAuthor), DELETE api/v1/feed/users/{id}/block (+ ?type=shop).
// Вход — меню «⋯» ленты (CityFeedView). Как Android CityBlockedScreen.

struct CityBlockedView: View {
    /// Кого-то разблокировали: лента перечитывается (его записи должны вернуться).
    var onUnblocked: () -> Void = {}

    @ObservedObject private var session = Session.shared
    @State private var list: [FeedAuthor]?
    @State private var error: String?
    @State private var busyKey: String?
    @State private var toast: String?

    var body: some View {
        content
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle("Заблокированные")
            .navigationBarTitleDisplayMode(.inline)
            .errorToast($toast)
            .task(id: session.accountEpoch) { await load() }
    }

    @ViewBuilder private var content: some View {
        if !session.isLoggedIn {
            Text("Войдите, чтобы видеть заблокированных авторов")
                .font(YMFont.body).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(YMSpace.xl)
        } else if let l = list {
            if l.isEmpty {
                Text("Вы никого не блокировали")
                    .font(YMFont.body).foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(YMSpace.xl)
            } else {
                ScrollView {
                    LazyVStack(spacing: YMSpace.md) {
                        ForEach(l, id: \.self) { a in row(a) }
                    }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.vertical, YMSpace.md)
                    .ymReadableWidth()
                }
            }
        } else if let e = error {
            VStack(spacing: YMSpace.md) {
                Text(e).font(YMFont.body).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
                Button("Повторить") { Task { await load() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(YMSpace.xl)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func row(_ a: FeedAuthor) -> some View {
        HStack(spacing: YMSpace.md) {
            CityAvatar(author: a)
            Text(a.name.isEmpty ? "Автор" : a.name)
                .font(YMFont.headline).foregroundStyle(YMColor.text)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Разблокировать") { Task { await unblock(a) } }
                .font(YMFont.callout)
                .disabled(busyKey != nil)
        }
        .padding(YMSpace.md)
        .ymCard(radius: 16)
    }

    private func load() async {
        guard session.isLoggedIn else { return }
        do {
            list = try await CityAPI.blocks()
            error = nil
        } catch {
            if list == nil { self.error = CityAPI.message(error) }
        }
    }

    private func unblock(_ a: FeedAuthor) async {
        guard busyKey == nil else { return }
        busyKey = "\(a.type):\(a.id)"
        defer { busyKey = nil }
        do {
            try await CityAPI.block(author: a, on: false)
            list = list?.filter { !($0.id == a.id && $0.type == a.type) }
            toast = "Автор разблокирован"
            onUnblocked()
        } catch {
            toast = CityAPI.message(error)
        }
    }
}
