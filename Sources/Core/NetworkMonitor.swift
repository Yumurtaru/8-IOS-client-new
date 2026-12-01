import Foundation
import Network
import Combine

/// Следит за наличием сети для офлайн-баннера.
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()
    @Published var online = true
    private let monitor = NWPathMonitor()
    /// Копия «есть сеть» для API.offlineNow(): читается с любого потока без
    /// перехода на главный (раньше каждый запрос ждал MainActor на старте).
    private let onlineLock = NSLock()
    private var onlineFlag = true
    static var isOnlineNow: Bool {
        let m = NetworkMonitor.shared
        m.onlineLock.lock(); defer { m.onlineLock.unlock() }
        return m.onlineFlag
    }
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            // Пишем только при смене: @Published шлёт изменение и на то же
            // значение, а за ним следят приложение и корень вкладок — каждое
            // обновление пути (Wi-Fi ↔ LTE, смена интерфейса) перерисовывало всё.
            let now = path.status == .satisfied
            if let s = self { s.onlineLock.lock(); s.onlineFlag = now; s.onlineLock.unlock() }
            DispatchQueue.main.async { if self?.online != now { self?.online = now } }
        }
        monitor.start(queue: DispatchQueue(label: "network.monitor"))
    }
}
