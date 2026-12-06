import SwiftUI
import UIKit

/// Круг Х (Х-S1/Х-S2): экраны с денежным кодом / QR закрываются заглушкой, когда сцена не .active
/// (снимок переключателя приложений) и пока идёт запись или трансляция экрана (UIScreen.isCaptured).
private struct SensitiveContentModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @State private var inactive = false
    @State private var captured = UIScreen.main.isCaptured

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(inactive || captured)   // под заглушкой содержимое скрыто и от VoiceOver
            .overlay {
                if inactive || captured { cover }
            }
            .onAppear {
                inactive = scenePhase != .active
                captured = UIScreen.main.isCaptured
            }
            // Ловушка №8: значение берём из параметра, не из stale scenePhase.
            .onChange(of: scenePhase) { phase in
                inactive = phase != .active
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
                captured = UIScreen.main.isCaptured
            }
    }

    private var cover: some View {
        ZStack {
            YMColor.bg.ignoresSafeArea()
            VStack(spacing: 10) {
                Image(systemName: "lock.fill").font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(YMColor.muted)
                Text(captured ? "Экран записывается — код скрыт" : "Код скрыт")
                    .font(YMFont.callout).foregroundStyle(YMColor.muted)
                    .multilineTextAlignment(.center)
            }
            .padding(YMSpace.xl)
        }
    }
}

extension View {
    /// Заглушка поверх секретного содержимого (код сертификата, QR подарка, код бонусов).
    func sensitiveContent() -> some View { modifier(SensitiveContentModifier()) }
}

/// Круг Х (Х-S1): код сертификата по умолчанию скрыт маской «•••• 1234».
enum GiftCodeMask {
    static let revealSeconds: UInt64 = 30

    static func text(_ code: String, revealed: Bool) -> String {
        if revealed || code.count <= 4 { return code }
        return "•••• \(String(code.suffix(4)))"
    }
}
