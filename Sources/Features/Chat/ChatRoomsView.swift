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

    private var taskKey: String { "\(session.isLoggedIn)|\(scenePhase == .active)" }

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
        .sheet(item: $sheet) { s in sheetContent(s) }
        .navigationDestination(isPresented: Binding(
            get: { openRoom != nil },
            set: { if !$0 { openRoom = nil } }
        )) {
            if let r = openRoom {
                ChatRoomView(roomId: r.id, room: r, overview: overview, cityId: overview?.cityId ?? session.cityId)
            }
        }
    }

    // MARK: Загрузка

    private func run() async {
        guard session.isLoggedIn, scenePhase == .active else { return }
        await features.refresh()
        guard features.current.cityChat else { loading = false; return }
        await load(silent: overview != nil)
        while !Task.isCancelled {
            do { try await Task.sleep(nanoseconds: 120 * 1_000_000_000) } catch { return }
            await load(silent: true)
        }
    }

    private func load(silent: Bool) async {
        if !silent { loading = true }
        do {
            overview = try await ChatAPI.overview(cityId: session.cityId)
            error = nil
        } catch is CancellationError {
            return
        } catch {
            if !silent || overview == nil { self.error = CityAPI.message(error) }
        }
        loading = false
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
            ForEach(o.rooms) { r in
                Button { Haptics.light(); openRoom = r } label: { roomCard(r) }
                    .buttonStyle(.plain)
            }
        }
    }

    private func roomCard(_ r: ChatRoom) -> some View {
        HStack(alignment: .top, spacing: 12) {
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
            }
            Spacer(minLength: 0)
            if r.unread > 0 {
                Text(r.unread >= 999 ? "999+" : "\(r.unread)")
                    .font(YMFont.caption2).foregroundStyle(YMPalette.goldInk)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(YMUi.accentFill, in: Capsule())
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 18)
        .contentShape(Rectangle())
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
            sheet = nil
        } catch {
            // Не вышло — окно остаётся открытым, можно нажать «Принимаю» ещё раз.
            Haptics.error()
        }
    }
}
