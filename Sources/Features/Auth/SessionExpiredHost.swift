import SwiftUI

/// Круг Д (auth №7): вход слетел (сервер ответил 401 вошедшему) — раньше приложение молча
/// становилось гостевым. Теперь короткое окно «Сессия истекла — войдите снова» с кнопкой «Войти».
/// Нулевого размера: своё окно и свой лист живут здесь, а не на корне (два .sheet на одной вью не работают).
struct SessionExpiredHost: View {
    @ObservedObject private var session = Session.shared
    @State private var showAuth = false

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .alert("Сессия истекла — войдите снова", isPresented: $session.sessionExpired) {
                Button("Войти") { showAuth = true }
                Button("Позже", role: .cancel) {}
            }
            .sheet(isPresented: $showAuth) {
                NavigationStack {
                    AuthView(onAuthed: { showAuth = false })
                }
                .environmentObject(Session.shared)
            }
    }
}
