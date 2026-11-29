import SwiftUI
import UIKit

/// Короткое сообщение внизу экрана (2,5 с) — для отказов фоновых действий без
/// своей формы: например ♥ «в избранное». Раньше сердечко молча возвращалось
/// назад, и человек не знал причины (нет связи, нужно войти, отказ сервера).
/// Тёмная подложка и белый текст читаются и в светлой, и в тёмной теме.
private struct ErrorToastModifier: ViewModifier {
    @Binding var text: String?
    var bottom: CGFloat

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let t = text {
                Text(t)
                    .font(YMFont.caption).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(Color.black.opacity(0.85), in: Capsule())
                    .padding(.horizontal, YMSpace.lg)
                    .padding(.bottom, bottom)
                    // Свой таймер у каждого текста: новый не гаснет раньше срока.
                    .accessibilityElement(children: .combine)
                    .task(id: t) {
                        UIAccessibility.post(notification: .announcement, argument: t)
                        try? await Task.sleep(nanoseconds: toastNanos(t))
                        if !Task.isCancelled { text = nil }
                    }
                    // Ушли с экрана раньше таймера — при возврате старое сообщение не показываем.
                    .onDisappear { text = nil }
            }
        }
    }
}

/// Сколько держать сообщение: не меньше 2,5 с, длинный (больше 60 знаков) — не меньше 6 с
/// (около 55 мс на символ), но не дольше 8 с — иначе важную ошибку не успевали прочитать.
func toastNanos(_ text: String) -> UInt64 {
    let ms = min(8000, max(text.count > 60 ? 6000 : 2500, text.count * 55))
    return UInt64(ms) * 1_000_000
}

extension View {
    /// Показать text коротким сообщением внизу; по таймеру text сбрасывается в nil.
    /// bottom — отступ снизу (над липкой корзиной экрана — побольше).
    func errorToast(_ text: Binding<String?>, bottom: CGFloat = YMSpace.lg) -> some View {
        modifier(ErrorToastModifier(text: text, bottom: bottom))
    }
}

extension Error {
    /// Текст для человека или nil, если показывать нечего (отмена запроса).
    var userMessage: String? {
        if self is CancellationError { return nil }
        return (self as? LocalizedError)?.errorDescription ?? "Не удалось выполнить действие. Попробуйте ещё раз"
    }
}
