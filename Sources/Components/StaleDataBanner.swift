import SwiftUI

/// Плашка «Нет связи — данные на 14:32», когда экран показан из офлайн-кэша.
/// Подключается к экрану через `.staleDataBanner()`.
struct StaleDataBanner: View {
    @ObservedObject private var cache = OfflineCache.shared
    @EnvironmentObject private var net: NetworkMonitor

    var body: some View {
        // Показываем при любом ответе из кэша: и без сети, и на медленной сети,
        // когда свежий ответ не дошёл и экран остался на сохранённых данных.
        if let at = cache.staleAt {
            HStack(spacing: 6) {
                Image(systemName: net.online ? "exclamationmark.triangle" : "icloud.slash").accessibilityHidden(true)
                Text(bannerText(at))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
            }
            .font(YMFont.styled(.caption, .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 12)
            .background(Color.black.opacity(0.75))
            .accessibilityElement(children: .combine)
        }
    }

    private func bannerText(_ at: Date) -> String {
        let t = OfflineCache.timeText(at)
        return net.online ? "Не удалось обновить — данные на \(t)" : "Нет связи — данные на \(t)"
    }
}

extension View {
    func staleDataBanner() -> some View {
        VStack(spacing: 0) {
            StaleDataBanner()
            self
        }
    }
}
