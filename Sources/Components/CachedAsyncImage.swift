import SwiftUI
import UIKit
import ImageIO

/// Загрузка картинок вместо системного AsyncImage.
///
/// Почему не AsyncImage. Он качает через URLSession.shared, а там на один сервер
/// не больше 6 соединений, если сервер не говорит по HTTP/2. После переезда
/// сайта картинки встали в очередь: список организаций и товаров — это сотня
/// фото, и фото в открытой карточке товара ждало, пока докачается весь список
/// (жалоба владельца 2026-10-09: «фото появляется через 15 секунд»; в браузере
/// при этом всё сразу — он грузит только видимое).
///
/// Здесь — своя сессия: до 16 соединений на сервер, свой кэш на диске
/// (картинки сервер отдаёт с кэшем на год), кэш готовых картинок в памяти,
/// раскодирование не на главном потоке. Ушла ячейка с экрана — её загрузка
/// отменяется и не занимает очередь.
///
/// Интерфейс тот же, что у AsyncImage(url:content:): замена — одно слово.
struct CachedAsyncImage<Content: View>: View {
    private let url: URL?
    private let maxPixel: CGFloat
    private let content: (AsyncImagePhase) -> Content

    @State private var phase: AsyncImagePhase
    @State private var shownURL: URL?
    @ObservedObject private var net = NetworkMonitor.shared

    init(url: URL?, maxPixel: CGFloat = 2000, @ViewBuilder content: @escaping (AsyncImagePhase) -> Content) {
        self.url = url
        self.maxPixel = maxPixel
        self.content = content
        // Уже в памяти — показываем сразу, без мигания заглушкой при прокрутке.
        if let url, let img = ImagePipeline.memoryImage(for: url, maxPixel: maxPixel) {
            _phase = State(initialValue: .success(Image(uiImage: img)))
            _shownURL = State(initialValue: url)
        } else {
            _phase = State(initialValue: .empty)
            _shownURL = State(initialValue: nil)
        }
    }

    var body: some View {
        // Пустая фаза у вызывающих часто не рисует ничего; .task на «ничего» не
        // срабатывает, поэтому загрузку держит невидимая точка нулевого размера.
        ZStack {
            content(phase)
            Color.clear
                .frame(width: 0, height: 0)
                // Связь вернулась — несостоявшиеся загрузки повторяются сами:
                // раньше фото, не скачанные без сети, оставались заглушками, пока
                // карточку не прокрутят с экрана и обратно. Скачанные не трогаем
                // (load() выходит сразу при показанной картинке).
                .task(id: ImageLoadKey(url: url, online: net.online, maxPixel: maxPixel)) { await load() }
        }
    }

    @MainActor
    private func load() async {
        guard let url else {
            phase = .empty
            shownURL = nil
            return
        }
        if shownURL == url, case .success = phase { return }
        if let img = ImagePipeline.memoryImage(for: url, maxPixel: maxPixel) {
            phase = .success(Image(uiImage: img))
            shownURL = url
            return
        }
        // Другой адрес (переиспользованная ячейка) — старую картинку не держим.
        if shownURL != url {
            phase = .empty
            shownURL = nil
        }
        do {
            let img = try await ImagePipeline.load(url, maxPixel: maxPixel)
            if Task.isCancelled { return }
            phase = .success(Image(uiImage: img))
            shownURL = url
        } catch {
            // Отмена — ячейка ушла с экрана; это не ошибка, заглушку не ставим.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError { return }
            phase = .failure(error)
        }
    }
}

/// Ключ загрузки картинки: адрес и наличие сети (см. CachedAsyncImage.body).
private struct ImageLoadKey: Hashable {
    let url: URL?
    let online: Bool
    let maxPixel: CGFloat
}

/// Сессия, кэши и раскодирование картинок — общие для всего приложения.
enum ImagePipeline {
    private static let memory: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 400
        // Байты раскодированных картинок: 1/8 физической памяти, но не больше 256 МБ и не меньше 64 МБ.
        let eighth = Int(min(ProcessInfo.processInfo.physicalMemory / 8, UInt64(256 * 1024 * 1024)))
        c.totalCostLimit = max(64 * 1024 * 1024, eighth)
        // Нехватка памяти — сбрасываем кэш картинок (загрузятся заново из дискового кэша).
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: nil) { [weak c] _ in c?.removeAllObjects() }
        return c
    }()

    /// Крупные кадры (просмотрщики фото, 2000+ px) — в отдельном малом кэше: иначе 2–3 таких кадра вытесняют
    /// из общего кэша сотни миниатюр ленты.
    private static let largeMemory: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 8
        c.totalCostLimit = 96 * 1024 * 1024
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: nil) { [weak c] _ in c?.removeAllObjects() }
        return c
    }()
    private static let largePixelThreshold: CGFloat = 1900
    private static func cache(for maxPixel: CGFloat) -> NSCache<NSString, UIImage> {
        maxPixel >= largePixelThreshold ? largeMemory : memory
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        // Главное: без HTTP/2 по умолчанию 6 соединений — отсюда была очередь.
        cfg.httpMaximumConnectionsPerHost = 16
        cfg.requestCachePolicy = .useProtocolCachePolicy
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("yumurta-images", isDirectory: true)
        cfg.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024,
                                diskCapacity: 300 * 1024 * 1024,
                                directory: dir)
        return URLSession(configuration: cfg)
    }()

    /// Ключ кэша памяти: адрес + предельный размер (одно и то же фото в списке и в галерее — разные записи).
    private static func cacheKey(_ url: URL, _ maxPixel: CGFloat) -> NSString {
        "\(url.absoluteString)|\(Int(maxPixel))" as NSString
    }

    /// Предел для картинки «во всю ширину экрана» (галерея, обложка): ширина × масштаб
    /// (~1170–1290 на современных iPhone), а не 2000 — это в 2,5 раза меньше памяти на кадр
    /// и миниатюры не вытесняются из кэша. 2000 оставляем для полноэкранного зума.
    @MainActor static var screenMaxPixel: CGFloat {
        let s = UIScreen.main
        return min(2000, max(800, (s.bounds.width * s.scale).rounded()))
    }

    static func memoryImage(for url: URL, maxPixel: CGFloat = 2000) -> UIImage? {
        cache(for: maxPixel).object(forKey: cacheKey(url, maxPixel))
    }

    // ── Склейка одинаковых загрузок и кэш неудач ──
    // Один и тот же адрес с одним размером качается один раз, сколько бы ячеек его ни
    // просило (лента, карта, галерея). Загрузка отменяется, только когда ушли ВСЕ ждущие.
    private final class Flight: @unchecked Sendable {
        var task: Task<UIImage, Error>?
        var waiters = 1
    }
    private static let flightLock = NSLock()
    private static var flights: [String: Flight] = [:]
    /// Адреса, на которые сервер ответил 4xx (404 и т.п.): 5 минут не перезапрашиваем.
    private static var failures: [String: Date] = [:]
    private static let failureTTL: TimeInterval = 5 * 60

    private static func recentlyFailed(_ key: String) -> Bool {
        flightLock.lock(); defer { flightLock.unlock() }
        guard let at = failures[key] else { return false }
        if Date().timeIntervalSince(at) < failureTTL { return true }
        failures[key] = nil
        return false
    }

    private static func noteFailure(_ key: String) {
        flightLock.lock(); defer { flightLock.unlock() }
        if failures.count > 500 { failures.removeAll() }
        failures[key] = Date()
    }

    /// Присоединиться к идущей загрузке или начать новую.
    private static func joinFlight(_ key: String, url: URL, maxPixel: CGFloat) -> (flight: Flight, task: Task<UIImage, Error>) {
        flightLock.lock(); defer { flightLock.unlock() }
        if let f = flights[key], let t = f.task {
            f.waiters += 1
            return (f, t)
        }
        let f = Flight()
        // detached: раскодирование не должно уходить на главный поток, даже если вызывающий — на MainActor.
        let t: Task<UIImage, Error> = Task.detached(priority: .userInitiated) {
            defer { finishFlight(key, f) }
            return try await download(url, maxPixel: maxPixel, key: key)
        }
        f.task = t
        flights[key] = f
        return (f, t)
    }

    private static func finishFlight(_ key: String, _ f: Flight) {
        flightLock.lock(); defer { flightLock.unlock() }
        if flights[key] === f { flights[key] = nil }
    }

    /// Ждущий отменился: когда не осталось ни одного — отменяем и саму загрузку.
    private static func leaveFlight(_ key: String, _ f: Flight) {
        flightLock.lock()
        f.waiters -= 1
        let last = f.waiters <= 0
        if last, flights[key] === f { flights[key] = nil }
        let t = f.task
        flightLock.unlock()
        if last { t?.cancel() }
    }

    static func load(_ url: URL, maxPixel: CGFloat = 2000) async throws -> UIImage {
        if let img = memoryImage(for: url, maxPixel: maxPixel) { return img }
        let key = cacheKey(url, maxPixel) as String
        if recentlyFailed(key) { throw URLError(.fileDoesNotExist) }
        let joined = joinFlight(key, url: url, maxPixel: maxPixel)
        let flight = joined.flight
        return try await withTaskCancellationHandler {
            try await joined.task.value
        } onCancel: {
            leaveFlight(key, flight)
        }
    }

    private static func download(_ url: URL, maxPixel: CGFloat, key: String) async throws -> UIImage {
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            // Постоянный отказ (404/403/410…) запоминаем; 408/429 и 5xx — временные.
            if (400..<500).contains(http.statusCode), http.statusCode != 408, http.statusCode != 429 {
                noteFailure(key)
            }
            throw URLError(.badServerResponse)
        }
        // Раскодировать заранее, не на главном потоке — иначе подтормаживает прокрутка.
        // Большой снимок (4000×3000 в отзыве или объявлении) раскрывался целиком —
        // около 48 МБ на одну картинку, и несколько таких фото подряд выбивали
        // приложение по памяти. Уменьшаем при чтении (ImageIO), не раскрывая полный кадр.
        let img: UIImage
        if let small = downsample(data, maxPixel: maxPixel) {
            img = small
        } else {
            guard let raw = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
            let prepared = await raw.byPreparingForDisplay()
            img = prepared ?? raw
        }
        let cost = Int(img.size.width * img.scale * img.size.height * img.scale * 4)
        cache(for: maxPixel).setObject(img, forKey: cacheKey(url, maxPixel), cost: cost)
        return img
    }

    /// Раскодирование с уменьшением через ImageIO: полный кадр в память не попадает.
    /// Маленькие картинки не растягиваем (предел = меньшее из maxPixel и их стороны).
    private static func downsample(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        let limit = Int(min(Double(maxPixel), max(w, h)))
        guard limit > 0 else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // учесть поворот из EXIF
            kCGImageSourceShouldCacheImmediately: true,         // раскодировать здесь, не при первой отрисовке
            kCGImageSourceThumbnailMaxPixelSize: limit
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
