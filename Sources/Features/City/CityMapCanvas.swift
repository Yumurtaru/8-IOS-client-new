import SwiftUI
import UIKit
import CoreLocation
import MapLibre

// «Живая карта города» (А5457): обёртка над MapLibre Native (SPM MapLibre 7.0.0, ios-v7.0.0).
// Только API аннотаций (MLNPointAnnotation + MLNAnnotationView, MLNPolygon): слои стиля не используем.
// Кластеры — сеткой на клиенте по целому уровню зума, пересчёт в regionDidChange.
// Аннотации — только в видимой области с запасом (пересчёт при сдвиге за запас): не держим сотни UIKit-видов вне экрана.
// Атрибуцию © OpenStreetMap и логотип MapLibre не прячем (лицензия).

enum CityMapPinKind: String {
    case shop, restaurant, pharmacy, service, lodging, other
    case lost, found, event
    case user
    case place

    /// Вид заведения из ответа сервера; неизвестный — «other».
    static func shopKind(_ s: String) -> CityMapPinKind {
        switch s {
        case "shop": return .shop
        case "restaurant": return .restaurant
        case "pharmacy": return .pharmacy
        case "service": return .service
        case "lodging": return .lodging
        default: return .other
        }
    }
}

struct CityMapPin: Identifiable, Hashable {
    var id: String
    var kind: CityMapPinKind
    var lat: Double
    var lng: Double
    var closed = false
    var promo = false
    /// free / normal / busy
    var queueLevel: String?
    var queueWait: Int?
    /// Логотип заведения (путь или URL из ответа сервера).
    var logo: String?
    /// Название для подписи под маркером (только у заведений).
    var title: String?
    /// П-94: частное жильё — точка сдвинута на 80–200 м: рисуем большой полупрозрачный круг, а не метку.
    var approx = false

    /// Подпись для VoiceOver.
    var accessibilityName: String {
        if let t = title, !t.isEmpty { return approx ? "\(t), примерное место" : t }
        switch kind {
        case .lost: return "Потеряшка"
        case .found: return "Нашлось"
        case .event: return "Событие"
        case .place: return "Место"
        case .user: return "Вы здесь"
        default: return "Заведение"
        }
    }

    /// Всё, что меняет вид маркера: при изменении маркер пересоздаётся.
    var signature: String {
        "\(id)|\(kind.rawValue)|\(lat)|\(lng)|\(closed)|\(promo)|\(queueLevel ?? "")|\(queueWait ?? 0)|\(logo ?? "")|\(title ?? "")|\(approx)"
    }
}

/// Загрузчик логотипов для маркеров: общий конвейер картинок (раскодирование не на главном потоке),
/// круг вырезается один раз при загрузке, ошибка помнится 60 секунд (потом можно пробовать снова).
@MainActor
final class CityMapLogoLoader {
    static let shared = CityMapLogoLoader()
    private let cache = NSCache<NSString, UIImage>()
    private var waiting: [String: [@MainActor () -> Void]] = [:]
    private var failedAt: [String: Date] = [:]

    func cached(_ key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    /// Вызывает done на главном потоке, когда картинка легла в кэш. При ошибке done не вызывается.
    func load(_ key: String, done: @escaping @MainActor () -> Void) {
        if cache.object(forKey: key as NSString) != nil { done(); return }
        if let t = failedAt[key], Date().timeIntervalSince(t) < 60 { return }
        if waiting[key] != nil {
            waiting[key]?.append(done)
            return
        }
        guard let url = API.imageURL(key) else {
            failedAt[key] = Date()
            return
        }
        waiting[key] = [done]
        let job: Task<Void, Never> = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.fetch(key, url: url)
        }
        _ = job
    }

    private func fetch(_ key: String, url: URL) async {
        var img: UIImage?
        if let raw = try? await ImagePipeline.load(url, maxPixel: 84) {
            img = CityMapLogoLoader.circular(raw, side: 84)
        }
        let list = waiting.removeValue(forKey: key) ?? []
        guard let ok = img else {
            failedAt[key] = Date()
            return
        }
        failedAt.removeValue(forKey: key)
        cache.setObject(ok, forKey: key as NSString)
        for cb in list { cb() }
    }

    /// Квадрат side×side: белый круг и логотип по центру (aspect fill), вне круга прозрачно.
    private static func circular(_ img: UIImage, side: CGFloat) -> UIImage {
        let w = img.size.width
        let h = img.size.height
        if w <= 0 || h <= 0 { return img }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            let oval = UIBezierPath(ovalIn: CGRect(origin: .zero, size: size))
            UIColor.white.setFill()
            oval.fill()
            oval.addClip()
            let k = max(side / w, side / h)
            let dw = w * k
            let dh = h * k
            img.draw(in: CGRect(x: (side - dw) / 2, y: (side - dh) / 2, width: dw, height: dh))
        }
    }
}

struct CityMapCommand: Equatable {
    var id: Int
    var lat: Double
    var lng: Double
    var zoom: Double?
}

/// Аннотация-точка: обычный маркер или кластер.
final class CityMapPoint: MLNPointAnnotation {
    var itemKey = ""
    var pin: CityMapPin?
    var clusterCount = 0
    /// Координаты участников кластера (для «приблизить к ним»).
    var members: [CLLocationCoordinate2D] = []
    /// Показывать подпись с названием (зум ≥ 14 и нет наложения).
    var showLabel = false
}

/// Вид маркера: нажатие ловится только по кружку (широкая рамка с подписью не перехватывает тапы соседей).
final class CityMapPinView: MLNAnnotationView {
    var hitRect: CGRect?
    // Конструктор init(reuseIdentifier:) унаследован от MLNAnnotationView (своих init нет).

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if let r = hitRect { return r.insetBy(dx: -4, dy: -4).contains(point) }
        return super.point(inside: point, with: event)
    }

    /// VoiceOver: двойной тап шлёт касание в эту точку — берём центр кружка (hitRect), а не центр рамки.
    override var accessibilityActivationPoint: CGPoint {
        get {
            guard let r = hitRect else { return super.accessibilityActivationPoint }
            let local = CGPoint(x: r.midX, y: r.midY)
            if let w = window {
                return w.screen.coordinateSpace.convert(convert(local, to: w), from: w)
            }
            return super.accessibilityActivationPoint
        }
        set { super.accessibilityActivationPoint = newValue }
    }
}

/// Прямоугольник на карте (широта/долгота) — для отбора маркеров в видимой области.
struct CityMapBox {
    var minLat: Double
    var maxLat: Double
    var minLng: Double
    var maxLng: Double

    func contains(lat: Double, lng: Double) -> Bool {
        lat >= minLat && lat <= maxLat && lng >= minLng && lng <= maxLng
    }

    func contains(_ o: CityMapBox) -> Bool {
        o.minLat >= minLat && o.maxLat <= maxLat && o.minLng >= minLng && o.maxLng <= maxLng
    }

    /// Раздвинуть на k от размера с каждой стороны.
    func expanded(_ k: Double) -> CityMapBox {
        let dLat = (maxLat - minLat) * k
        let dLng = (maxLng - minLng) * k
        return CityMapBox(minLat: minLat - dLat, maxLat: maxLat + dLat, minLng: minLng - dLng, maxLng: maxLng + dLng)
    }
}

// MARK: - Вид маркеров (UIKit)

@MainActor
enum CityMapPinStyle {
    static func color(_ k: CityMapPinKind) -> UIColor {
        switch k {
        case .shop: return UIColor(red: 0.88, green: 0.60, blue: 0.10, alpha: 1)
        case .restaurant: return UIColor(red: 0.89, green: 0.34, blue: 0.18, alpha: 1)
        case .pharmacy: return UIColor(red: 0.18, green: 0.62, blue: 0.36, alpha: 1)
        case .service: return UIColor(red: 0.42, green: 0.36, blue: 0.82, alpha: 1)
        case .lodging: return UIColor(red: 0.16, green: 0.56, blue: 0.74, alpha: 1)
        case .other: return UIColor(red: 0.48, green: 0.48, blue: 0.48, alpha: 1)
        case .lost: return UIColor(red: 0.84, green: 0.20, blue: 0.42, alpha: 1)
        case .found: return UIColor(red: 0.18, green: 0.62, blue: 0.27, alpha: 1)
        case .event: return UIColor(red: 0.44, green: 0.28, blue: 0.91, alpha: 1)
        case .user: return UIColor(red: 0.10, green: 0.44, blue: 0.76, alpha: 1)
        case .place: return UIColor(red: 0.84, green: 0.29, blue: 0.24, alpha: 1)
        }
    }

    static func symbol(_ k: CityMapPinKind) -> String {
        switch k {
        case .shop: return "bag.fill"
        case .restaurant: return "fork.knife"
        case .pharmacy: return "cross.case.fill"
        case .service: return "wrench.and.screwdriver.fill"
        case .lodging: return "bed.double.fill"
        case .other: return "mappin"
        case .lost: return "magnifyingglass"
        case .found: return "hand.thumbsup.fill"
        case .event: return "calendar"
        case .user: return "circle.fill"
        case .place: return "mappin"
        }
    }

    static func outageColor(_ kind: String) -> UIColor {
        switch kind {
        case "water": return UIColor(red: 0.10, green: 0.45, blue: 0.95, alpha: 1)
        case "power": return UIColor(red: 0.98, green: 0.80, blue: 0.05, alpha: 1)
        case "gas": return UIColor(red: 0.98, green: 0.55, blue: 0.05, alpha: 1)
        case "road": return UIColor(red: 0.50, green: 0.50, blue: 0.50, alpha: 1)
        default: return UIColor(red: 0.58, green: 0.25, blue: 0.78, alpha: 1)
        }
    }

    private static func queueBadge(_ pin: CityMapPin) -> (text: String, color: UIColor)? {
        guard let level = pin.queueLevel else { return nil }
        switch level {
        case "free":
            return ("свободно", UIColor(red: 0.12, green: 0.62, blue: 0.33, alpha: 1))
        case "busy":
            let t = (pin.queueWait ?? 0) > 0 ? "≈ \(pin.queueWait ?? 0) мин" : "очередь"
            return (t, UIColor(red: 0.84, green: 0.29, blue: 0.24, alpha: 1))
        default:
            return ("обычно", UIColor(red: 0.80, green: 0.52, blue: 0.02, alpha: 1))
        }
    }

    private static func circle(size: CGFloat, color: UIColor, origin: CGPoint) -> UIView {
        let c = UIView(frame: CGRect(x: origin.x, y: origin.y, width: size, height: size))
        c.backgroundColor = color
        c.layer.cornerRadius = size / 2
        c.layer.borderWidth = 2
        c.layer.borderColor = UIColor.white.cgColor
        c.isUserInteractionEnabled = false
        return c
    }

    private static func icon(_ name: String, in box: CGRect, point: CGFloat) -> UIImageView {
        let cfg = UIImage.SymbolConfiguration(pointSize: point, weight: .bold)
        let iv = UIImageView(image: UIImage(systemName: name, withConfiguration: cfg))
        iv.tintColor = .white
        iv.contentMode = .center
        iv.frame = box
        iv.isUserInteractionEnabled = false
        return iv
    }

    private static let logoTag = 901

    /// Вставляет логотип в кружок маркера (только UIImageView, остальное не трогаем).
    static func applyLogo(_ v: MLNAnnotationView, image: UIImage) {
        // Повторный вызов для того же вида (два ожидания одной аннотации) не должен ужимать кружок ещё раз.
        guard let iv = v.viewWithTag(logoTag) as? UIImageView, iv.image !== image else { return }
        // Картинка уже круглая (вырезана в загрузчике) — без clipsToBounds/cornerRadius, чтобы не было offscreen-рендера.
        iv.image = image
        iv.tintColor = nil
        iv.contentMode = .scaleAspectFit
        iv.backgroundColor = .clear
        let inset: CGFloat = 3
        iv.frame = iv.frame.insetBy(dx: inset, dy: inset)
    }

    private static func titleLabel(_ text: String) -> UIView {
        let l = UILabel()
        l.text = text
        // Динамический шрифт, но не крупнее 15 pt: подпись не должна закрывать соседей.
        l.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: UIFont.systemFont(ofSize: 11, weight: .semibold),
                                                                   maximumPointSize: 15)
        // Цвета по теме: на тёмной карте светлая плашка с тёмным текстом слепит, делаем тёмную с светлым текстом.
        l.textColor = UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(white: 0.95, alpha: 1)
                : UIColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1)
        }
        l.textAlignment = .center
        l.numberOfLines = 2
        l.lineBreakMode = .byTruncatingTail
        let sz = l.sizeThatFits(CGSize(width: 102, height: CGFloat.greatestFiniteMagnitude))
        let lw = min(102, ceil(sz.width))
        let lh = min(40, ceil(sz.height))
        l.frame = CGRect(x: 4, y: 1, width: lw, height: lh)
        let box = UIView(frame: CGRect(x: 0, y: 0, width: lw + 8, height: lh + 2))
        box.backgroundColor = UIColor { t in
            t.userInterfaceStyle == .dark ? UIColor(white: 0.14, alpha: 0.88) : UIColor(white: 1, alpha: 0.85)
        }
        box.layer.cornerRadius = 6
        box.layer.shadowColor = UIColor.black.cgColor
        box.layer.shadowOpacity = 0.15
        box.layer.shadowRadius = 2
        box.layer.shadowOffset = CGSize(width: 0, height: 1)
        // Явный путь тени — иначе слой тени пересчитывается каждый кадр (offscreen).
        box.layer.shadowPath = UIBezierPath(roundedRect: box.bounds, cornerRadius: 6).cgPath
        box.isUserInteractionEnabled = false
        box.addSubview(l)
        return box
    }

    static func configure(_ v: MLNAnnotationView, point: CityMapPoint) {
        for s in v.subviews { s.removeFromSuperview() }
        v.transform = .identity
        v.backgroundColor = .clear
        v.alpha = 1
        // Выбор по тапу — в одном месте (Coordinator.handleMapTap): собственный выбор MapLibre отключаем.
        v.isEnabled = false
        v.centerOffset = CGVector(dx: 0, dy: 0)
        let pv = v as? CityMapPinView
        pv?.hitRect = nil
        v.isAccessibilityElement = true
        v.accessibilityTraits = .button
        if point.clusterCount > 1 {
            v.accessibilityLabel = "\(point.clusterCount) \(Money.ruPlural(point.clusterCount, "место", "места", "мест")) рядом"
        } else {
            v.accessibilityLabel = point.pin?.accessibilityName ?? ""
        }

        if point.clusterCount > 1 {
            let d: CGFloat = 42
            v.frame = CGRect(x: 0, y: 0, width: d, height: d)
            // Кластер: на тёмной карте тёмно-синий терялся — в тёмной теме светлее.
            let clusterColor = UIColor { t in
                t.userInterfaceStyle == .dark
                    ? UIColor(red: 0.34, green: 0.38, blue: 0.52, alpha: 0.95)
                    : UIColor(red: 0.20, green: 0.22, blue: 0.28, alpha: 0.92)
            }
            v.addSubview(circle(size: d - 4, color: clusterColor, origin: CGPoint(x: 2, y: 2)))
            let l = UILabel(frame: CGRect(x: 0, y: 0, width: d, height: d))
            l.text = "\(point.clusterCount)"
            l.textAlignment = .center
            l.textColor = .white
            l.font = UIFont.systemFont(ofSize: 14, weight: .heavy)
            l.isUserInteractionEnabled = false
            v.addSubview(l)
            pv?.hitRect = CGRect(x: 0, y: 0, width: d, height: d)
            return
        }
        guard let pin = point.pin else { return }

        if pin.kind == .user {
            let d: CGFloat = 22
            v.frame = CGRect(x: 0, y: 0, width: d, height: d)
            v.addSubview(circle(size: d, color: color(.user), origin: .zero))
            pv?.hitRect = CGRect(x: 0, y: 0, width: d, height: d)
            v.isAccessibilityElement = false
            return
        }

        let d: CGFloat = pin.approx ? 52 : 34
        let badge = queueBadge(pin)
        var caption: UIView?
        if point.showLabel, let t = pin.title, !t.isEmpty { caption = titleLabel(t) }
        let wide = badge != nil || caption != nil
        let w: CGFloat = wide ? max(76, (caption?.bounds.width ?? 0) + 2) : d + 6
        var h: CGFloat = badge == nil ? d + 6 : d + 24
        let cy: CGFloat = badge == nil ? 3 : 2
        if let c = caption {
            let top: CGFloat = badge == nil ? cy + d + 3 : d + 24
            c.frame = CGRect(x: (w - c.bounds.width) / 2, y: top, width: c.bounds.width, height: c.bounds.height)
            h = top + c.bounds.height + 2
        }
        v.frame = CGRect(x: 0, y: 0, width: w, height: h)
        let cx = (w - d) / 2
        let body = circle(size: d, color: color(pin.kind), origin: CGPoint(x: cx, y: cy))
        if pin.approx {
            // Примерное место: прозрачная заливка и цветной ободок вместо сплошной метки.
            body.backgroundColor = color(pin.kind).withAlphaComponent(0.22)
            body.layer.borderColor = color(pin.kind).cgColor
        }
        v.addSubview(body)
        pv?.hitRect = body.frame
        let ic = icon(symbol(pin.kind), in: body.frame, point: pin.approx ? 18 : 15)
        if pin.approx { ic.tintColor = color(pin.kind) }
        ic.tag = logoTag
        v.addSubview(ic)
        if !pin.approx, let key = pin.logo, !key.isEmpty, let img = CityMapLogoLoader.shared.cached(key) {
            applyLogo(v, image: img)
        }
        if wide {
            // центр круга — на координате точки
            v.centerOffset = CGVector(dx: 0, dy: h / 2 - (cy + d / 2))
        }
        if let c = caption { v.addSubview(c) }
        if pin.promo {
            let s = UIView(frame: CGRect(x: cx + d - 10, y: cy - 4, width: 16, height: 16))
            s.backgroundColor = UIColor(red: 0.93, green: 0.30, blue: 0.20, alpha: 1)
            s.layer.cornerRadius = 8
            s.layer.borderWidth = 1.5
            s.layer.borderColor = UIColor.white.cgColor
            s.isUserInteractionEnabled = false
            v.addSubview(s)
            v.addSubview(icon("star.fill", in: s.frame, point: 8))
        }
        if let b = badge {
            let l = UILabel()
            l.text = b.text
            l.font = UIFont.systemFont(ofSize: 11, weight: .bold)
            l.textColor = .white
            l.textAlignment = .center
            l.backgroundColor = b.color
            l.layer.cornerRadius = 8
            l.layer.masksToBounds = true
            l.isUserInteractionEnabled = false
            l.sizeToFit()
            let lw = min(w, l.bounds.width + 12)
            l.frame = CGRect(x: (w - lw) / 2, y: cy + d + 3, width: lw, height: 16)
            v.addSubview(l)
        }
        if pin.closed { v.alpha = 0.5 }
    }
}

// MARK: - Карта

struct CityMapCanvas: UIViewRepresentable {
    let styleURL: URL
    let startLat: Double
    let startLng: Double
    let startZoom: Double
    var pins: [CityMapPin] = []
    var outages: [CityMapOutage] = []
    var userCoordinate: CLLocationCoordinate2D?
    var command: CityMapCommand?
    var clustering = true
    var onSelectPin: (String) -> Void = { _ in }
    var onSelectOutage: (Int) -> Void = { _ in }
    var onCenterChange: (CLLocationCoordinate2D) -> Void = { _ in }
    /// Выбранный маркер (id пина) — рисуется крупнее.
    var selectedPinId: String?
    /// Растёт, когда нужно заново загрузить стиль («Повторить» после ошибки).
    var reloadToken = 0
    /// Несколько заведений в одной точке (≤10 px): список id вместо одного.
    var onSelectGroup: ([String]) -> Void = { _ in }
    /// Тап по пустому месту карты (закрыть карточку).
    var onTapEmpty: (() -> Void)?
    /// true — человек начал двигать карту пальцем; false — движение закончилось.
    var onUserGesture: (Bool) -> Void = { _ in }
    /// Стиль так и не загрузился (ни серверный, ни запасной).
    var onLoadFailed: () -> Void = {}
    /// Масштаб после каждого движения камеры (выбор точки адреса требует приближения).
    var onZoomChange: (Double) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MLNMapView {
        let map = MLNMapView(frame: .zero, styleURL: styleURL)
        map.delegate = context.coordinator
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.setCenter(CLLocationCoordinate2D(latitude: startLat, longitude: startLng), zoomLevel: startZoom, animated: false)
        context.coordinator.lastStyle = styleURL
        // Единственная точка решения «что под пальцем»: маркер, круг отключения или пустое место.
        // Ставим всегда (не только при onTapEmpty): иначе без неё маркеры не выбирались бы вовсе.
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleMapTap(_:)))
        tap.delegate = context.coordinator
        // Двойной тап (приближение) не должен выбирать маркер и закрывать карточку.
        for r in map.gestureRecognizers ?? [] {
            if let t = r as? UITapGestureRecognizer, t.numberOfTapsRequired == 2 { tap.require(toFail: t) }
            // «Быстрый зум» MapLibre (тап + протяжка) — long-press с одним тапом: как и у родного singleTap, ждём его отказа.
            if let lp = r as? UILongPressGestureRecognizer, lp.numberOfTapsRequired == 1 { tap.require(toFail: lp) }
        }
        map.addGestureRecognizer(tap)
        return map
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(map)
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate, UIGestureRecognizerDelegate {
        var parent: CityMapCanvas
        var lastStyle: URL?
        private var loaded = false
        private var styleFallbackUsed = false
        private var lastReloadToken = 0
        private var lastCommandId = 0
        private var allPins: [CityMapPin] = []
        private var lastZoomInt = -100
        private var items: [String: CityMapPoint] = [:]
        private var circles: [Int: (sig: String, shape: MLNPolygon)] = [:]
        private var userPoint: CityMapPoint?
        private var lastSelectedId: String?
        /// Область, с которой строились аннотации (с запасом), и «рубеж» — выйти за него = пересчитать.
        private var trigger: CityMapBox?
        /// Когда последний раз выбрали маркер/круг (защита от двойного срабатывания и ложного «пустого» тапа).
        private var lastPickAt = Date.distantPast
        private var lastChangingAt = Date.distantPast

        init(_ parent: CityMapCanvas) {
            self.parent = parent
            self.lastReloadToken = parent.reloadToken
            super.init()
        }

        // MARK: Синхронизация с SwiftUI

        func sync(_ map: MLNMapView) {
            if let u = lastStyle, u != parent.styleURL {
                lastStyle = parent.styleURL
                loaded = false
                styleFallbackUsed = false
                map.styleURL = parent.styleURL
            }
            if parent.reloadToken != lastReloadToken {
                lastReloadToken = parent.reloadToken
                loaded = false
                styleFallbackUsed = false
                map.styleURL = parent.styleURL
            }
            if let c = parent.command, c.id != lastCommandId {
                lastCommandId = c.id
                let target = CLLocationCoordinate2D(latitude: c.lat, longitude: c.lng)
                map.setCenter(target, zoomLevel: c.zoom ?? map.zoomLevel, animated: loaded)
            }
            if parent.pins != allPins {
                allPins = parent.pins
                rebuildPins(map)
            }
            syncCircles(map)
            syncUser(map)
            syncSelected(map)
        }

        /// Точка «я»: двигаем координату существующей аннотации, а не удаляем и добавляем заново.
        private func syncUser(_ map: MLNMapView) {
            guard let u = parent.userCoordinate else {
                if let old = userPoint {
                    map.removeAnnotation(old)
                    userPoint = nil
                }
                return
            }
            if let p = userPoint {
                if p.coordinate.latitude != u.latitude || p.coordinate.longitude != u.longitude { p.coordinate = u }
                return
            }
            let p = CityMapPoint()
            p.coordinate = u
            p.itemKey = "user"
            p.pin = CityMapPin(id: "user", kind: .user, lat: u.latitude, lng: u.longitude)
            map.addAnnotation(p)
            userPoint = p
        }

        // MARK: Выбранный маркер

        private func applyHighlight(_ v: MLNAnnotationView, _ a: CityMapPoint) {
            let on = a.clusterCount <= 1 && a.pin != nil && a.pin?.id == parent.selectedPinId
            v.transform = on ? CGAffineTransform(scaleX: 1.25, y: 1.25) : CGAffineTransform.identity
        }

        private func syncSelected(_ map: MLNMapView) {
            let now = parent.selectedPinId
            if now == lastSelectedId { return }
            lastSelectedId = now
            for (_, a) in items {
                if let v = map.view(for: a) { applyHighlight(v, a) }
            }
        }

        // MARK: Отключения — круги из 64 точек

        private static func circleCoordinates(lat: Double, lng: Double, radius: Double) -> [CLLocationCoordinate2D] {
            var out: [CLLocationCoordinate2D] = []
            let dLat = radius / 111_320.0
            let dLng = radius / (111_320.0 * max(0.2, cos(lat * Double.pi / 180)))
            for i in 0..<64 {
                let a = Double(i) / 64.0 * 2.0 * Double.pi
                out.append(CLLocationCoordinate2D(latitude: lat + dLat * sin(a), longitude: lng + dLng * cos(a)))
            }
            return out
        }

        private func syncCircles(_ map: MLNMapView) {
            var wanted: [Int: String] = [:]
            for o in parent.outages {
                wanted[o.postId] = "\(o.kind)|\(o.lat)|\(o.lng)|\(o.radiusM)"
            }
            var gone: [MLNAnnotation] = []
            for (id, c) in circles where wanted[id] != c.sig {
                gone.append(c.shape)
                circles.removeValue(forKey: id)
            }
            if !gone.isEmpty { map.removeAnnotations(gone) }
            var fresh: [MLNAnnotation] = []
            for o in parent.outages where circles[o.postId] == nil {
                let coords = Coordinator.circleCoordinates(lat: o.lat, lng: o.lng, radius: Double(o.radiusM))
                let poly = MLNPolygon(coordinates: coords, count: UInt(coords.count))
                poly.title = "outage:\(o.postId):\(o.kind)"
                circles[o.postId] = (sig: wanted[o.postId] ?? "", shape: poly)
                fresh.append(poly)
            }
            if !fresh.isEmpty { map.addAnnotations(fresh) }
        }

        // MARK: Кластеры сеткой

        private struct Desired {
            var key: String
            var lat: Double
            var lng: Double
            var pin: CityMapPin?
            var count: Int
            var label = false
            var members: [CLLocationCoordinate2D] = []
        }

        private func cellKey(_ p: CityMapPin, z: Int) -> (Int, Int) {
            let world = 512.0 * pow(2.0, Double(z))
            let x = (p.lng + 180.0) / 360.0 * world
            let latRad = max(-85.0, min(85.0, p.lat)) * Double.pi / 180
            let y = (1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / Double.pi) / 2.0 * world
            return (Int(floor(x / 56.0)), Int(floor(y / 56.0)))
        }

        /// Видимая область карты; nil — пока у карты нет размера (ещё не разложена).
        private func visibleBox(_ map: MLNMapView) -> CityMapBox? {
            if map.bounds.width < 2 || map.bounds.height < 2 { return nil }
            let b = map.visibleCoordinateBounds
            if b.sw.longitude > b.ne.longitude || b.sw.latitude > b.ne.latitude { return nil }
            return CityMapBox(minLat: b.sw.latitude, maxLat: b.ne.latitude, minLng: b.sw.longitude, maxLng: b.ne.longitude)
        }

        /// Нужно ли пересобрать аннотации из-за сдвига карты (вышли за «рубеж»).
        private func needsRegionRebuild(_ map: MLNMapView) -> Bool {
            guard let vis = visibleBox(map) else { return false }
            guard let t = trigger else { return true }
            return !t.contains(vis)
        }

        private func rebuildPins(_ map: MLNMapView) {
            let z = Int(floor(map.zoomLevel))
            lastZoomInt = z
            // Только маркеры в видимой области с запасом 60% с каждой стороны; «рубеж» — запас 30%.
            var src = allPins
            if let vis = visibleBox(map) {
                let build = vis.expanded(0.6)
                trigger = vis.expanded(0.3)
                src = allPins.filter { $0.kind == .place || $0.kind == .user || build.contains(lat: $0.lat, lng: $0.lng) }
            } else {
                trigger = nil
            }
            // Место поста и «я» не кластеризуем: они не должны растворяться в числе.
            var fixed: [CityMapPin] = []
            var regular: [CityMapPin] = []
            for p in src {
                if p.kind == .place || p.kind == .user { fixed.append(p) } else { regular.append(p) }
            }
            var desired: [String: Desired] = [:]
            // Подписи: зум ≥ 14; при зуме < 16 — только если в ячейке сетки один маркер.
            var cellCount: [String: Int] = [:]
            var cellOf: [String: String] = [:]
            if z < 16 {
                for p in regular {
                    let c = cellKey(p, z: z)
                    let k = "\(c.0):\(c.1)"
                    cellOf[p.signature] = k
                    cellCount[k, default: 0] += 1
                }
            }
            func labelOn(_ p: CityMapPin) -> Bool {
                if z < 14 || (p.title ?? "").isEmpty { return false }
                if z >= 16 { return true }
                return cellCount[cellOf[p.signature] ?? ""] == 1
            }
            if parent.clustering && z < 16 && regular.count > 1 {
                var groups: [String: [CityMapPin]] = [:]
                for p in regular {
                    let c = cellKey(p, z: z)
                    groups["\(c.0):\(c.1)", default: []].append(p)
                }
                for (cell, list) in groups {
                    if list.count == 1, let p = list.first {
                        desired[p.signature] = Desired(key: p.signature, lat: p.lat, lng: p.lng, pin: p, count: 1, label: labelOn(p))
                    } else {
                        var la = 0.0
                        var lo = 0.0
                        var mem: [CLLocationCoordinate2D] = []
                        for p in list {
                            la += p.lat
                            lo += p.lng
                            mem.append(CLLocationCoordinate2D(latitude: p.lat, longitude: p.lng))
                        }
                        let n = Double(list.count)
                        let key = "c:\(cell):\(z):\(list.count)"
                        desired[key] = Desired(key: key, lat: la / n, lng: lo / n, pin: nil, count: list.count, members: mem)
                    }
                }
            } else {
                for p in regular {
                    desired[p.signature] = Desired(key: p.signature, lat: p.lat, lng: p.lng, pin: p, count: 1, label: labelOn(p))
                }
            }
            for p in fixed {
                desired[p.signature] = Desired(key: p.signature, lat: p.lat, lng: p.lng, pin: p, count: 1, label: false)
            }
            resolveLabelOverlaps(map, &desired)

            var gone: [MLNAnnotation] = []
            for (k, a) in items where desired[k] == nil {
                gone.append(a)
                items.removeValue(forKey: k)
            }
            if !gone.isEmpty { map.removeAnnotations(gone) }
            // Уже стоящие маркеры: подпись могла появиться/пропасть — обновляем только их вид.
            for (k, a) in items {
                guard let d = desired[k], a.showLabel != d.label else { continue }
                a.showLabel = d.label
                if let v = map.view(for: a) {
                    // configure ставит frame в (0,0): вид уже на карте — возвращаем его на точку.
                    // MLNAnnotationView.setCenter прибавляет centerOffset, поэтому берём центр без старого сдвига.
                    let off = v.centerOffset
                    let base = CGPoint(x: v.center.x - off.dx, y: v.center.y - off.dy)
                    CityMapPinStyle.configure(v, point: a)
                    v.center = base
                    applyHighlight(v, a)
                }
            }
            var fresh: [MLNAnnotation] = []
            for (k, d) in desired where items[k] == nil {
                let a = CityMapPoint()
                a.showLabel = d.label
                a.coordinate = CLLocationCoordinate2D(latitude: d.lat, longitude: d.lng)
                a.itemKey = k
                a.pin = d.pin
                a.clusterCount = d.count
                a.members = d.members
                items[k] = a
                fresh.append(a)
            }
            if !fresh.isEmpty { map.addAnnotations(fresh) }
        }

        /// Подписи, которые налезают на другую подпись или на чужой маркер, выключаем (проверка в экранных координатах).
        private func resolveLabelOverlaps(_ map: MLNMapView, _ desired: inout [String: Desired]) {
            if map.bounds.width < 2 || map.bounds.height < 2 { return }
            var bodies: [String: CGRect] = [:]
            for (k, d) in desired {
                let pt = map.convert(CLLocationCoordinate2D(latitude: d.lat, longitude: d.lng), toPointTo: map)
                bodies[k] = CGRect(x: pt.x - 20, y: pt.y - 20, width: 40, height: 40)
            }
            var taken: [CGRect] = []
            for k in desired.keys.sorted() {
                guard let d = desired[k], d.label, let body = bodies[k] else { continue }
                let r = CGRect(x: body.midX - 52, y: body.midY + 18, width: 104, height: 32)
                var clash = false
                for t in taken where t.intersects(r) { clash = true; break }
                if !clash {
                    for (ok, b) in bodies where ok != k && b.intersects(r) { clash = true; break }
                }
                if clash {
                    desired[k]?.label = false
                } else {
                    taken.append(r)
                }
            }
        }

        // MARK: Жесты

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        /// Тап: маркер (ближайший к пальцу) важнее круга отключения; иначе — пустое место.
        /// Собственный выбор MapLibre выключен (isEnabled у видов, shapeAnnotationIsEnabled = false),
        /// поэтому порядка «кто успел первым» больше нет.
        @objc func handleMapTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended, let map = g.view as? MLNMapView else { return }
            let pt = g.location(in: map)
            if pickMarker(map, at: pt) { return }
            if pickOutage(map, at: pt) { return }
            // Запасная защита: если выбор MapLibre всё же сработал рядом по времени — пустой тап пропускаем.
            let cb = parent.onTapEmpty
            let task: Task<Void, Never> = Task { @MainActor [weak self] in
                guard let self else { return }
                if Date().timeIntervalSince(self.lastPickAt) < 0.35 { return }
                cb?()
            }
            _ = task
        }

        /// Маркер под пальцем: из всех, чей кружок задет (с запасом 6 pt), берём ближайший по центру кружка.
        private func pickMarker(_ map: MLNMapView, at pt: CGPoint) -> Bool {
            var best: CityMapPoint?
            var bestD = CGFloat.greatestFiniteMagnitude
            for (_, a) in items {
                guard let v = map.view(for: a) as? CityMapPinView, let r = v.hitRect else { continue }
                let local = v.convert(pt, from: map)
                if !r.insetBy(dx: -6, dy: -6).contains(local) { continue }
                let d = hypot(local.x - r.midX, local.y - r.midY)
                if d < bestD {
                    bestD = d
                    best = a
                }
            }
            guard let hit = best else { return false }
            pickPoint(map, hit)
            return true
        }

        /// Круг отключения под пальцем: расстояние до центра ≤ радиуса (минимум ~20 pt, чтобы мелкий круг можно было нажать).
        /// Из нескольких — с самым малым радиусом (он лежит поверх большого).
        private func pickOutage(_ map: MLNMapView, at pt: CGPoint) -> Bool {
            let c = map.convert(pt, toCoordinateFrom: map)
            let here = CLLocation(latitude: c.latitude, longitude: c.longitude)
            let mpp = map.metersPerPoint(atLatitude: c.latitude)
            var bestId: Int?
            var bestR = Double.greatestFiniteMagnitude
            for o in parent.outages {
                let center = CLLocation(latitude: o.lat, longitude: o.lng)
                let reach = max(Double(o.radiusM), 20 * mpp)
                if center.distance(from: here) <= reach && Double(o.radiusM) < bestR {
                    bestR = Double(o.radiusM)
                    bestId = o.postId
                }
            }
            guard let id = bestId else { return false }
            lastPickAt = Date()
            parent.onSelectOutage(id)
            return true
        }

        /// Действие по выбранному маркеру: кластер — приблизить, несколько в одной точке — список, иначе — карточка.
        private func pickPoint(_ map: MLNMapView, _ p: CityMapPoint) {
            lastPickAt = Date()
            if p.clusterCount > 1 {
                zoomToCluster(map, p)
            } else if let pin = p.pin, pin.kind != .user {
                let near = nearbyPins(map, p)
                if near.count > 1 {
                    parent.onSelectGroup(near)
                } else {
                    parent.onSelectPin(pin.id)
                }
            }
        }

        // MARK: MLNMapViewDelegate

        func mapViewDidFinishLoadingMap(_ mapView: MLNMapView) {
            loaded = true
            // Если разложить карту успели позже, чем собрали маркеры — пересобираем по видимой области.
            if needsRegionRebuild(mapView) { rebuildPins(mapView) }
        }

        func mapViewDidFailLoadingMap(_ mapView: MLNMapView, withError error: Error) {
            // Единичная ошибка тайла после успешной загрузки стиля — не повод показывать плашку.
            if loaded { return }
            let def = CityMapAPI.defaultStyle
            if !styleFallbackUsed && parent.styleURL.absoluteString != def {
                // Серверный стиль не открылся — пробуем стиль по умолчанию.
                styleFallbackUsed = true
                if let u = URL(string: def) { mapView.styleURL = u }
                return
            }
            let cb = parent.onLoadFailed
            Task { @MainActor in cb() }
        }

        func mapView(_ mapView: MLNMapView, regionWillChangeWith reason: MLNCameraChangeReason, animated: Bool) {
            if reason.contains(.programmatic) || reason.isEmpty { return }
            let cb = parent.onUserGesture
            Task { @MainActor in cb(true) }
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
            let z = Int(floor(mapView.zoomLevel))
            if z != lastZoomInt || needsRegionRebuild(mapView) { rebuildPins(mapView) }
            let c = mapView.centerCoordinate
            let cb = parent.onCenterChange
            let gesture = parent.onUserGesture
            let zoomCb = parent.onZoomChange
            let zoomNow = mapView.zoomLevel
            Task { @MainActor in
                cb(c)
                zoomCb(zoomNow)
                gesture(false)
            }
        }

        func mapView(_ mapView: MLNMapView, viewFor annotation: MLNAnnotation) -> MLNAnnotationView? {
            guard let p = annotation as? CityMapPoint else { return nil }
            let reuse = "ymCityMapPin"
            let v: MLNAnnotationView
            if let r = mapView.dequeueReusableAnnotationView(withIdentifier: reuse) {
                v = r
            } else {
                v = CityMapPinView(reuseIdentifier: reuse)
            }
            CityMapPinStyle.configure(v, point: p)
            applyHighlight(v, p)
            if p.pin?.approx != true, let key = p.pin?.logo, !key.isEmpty, CityMapLogoLoader.shared.cached(key) == nil {
                CityMapLogoLoader.shared.load(key) { [weak mapView, weak p] in
                    guard let m = mapView, let pt = p, let img = CityMapLogoLoader.shared.cached(key),
                          let view = m.view(for: pt) else { return }
                    CityMapPinStyle.applyLogo(view, image: img)
                }
            }
            return v
        }

        func mapView(_ mapView: MLNMapView, annotationCanShowCallout annotation: MLNAnnotation) -> Bool {
            false
        }

        /// Приблизить карту так, чтобы участники кластера влезли в экран; зум не больше 17.
        private func zoomToCluster(_ map: MLNMapView, _ p: CityMapPoint) {
            let cur = map.zoomLevel
            var minLa = 90.0
            var maxLa = -90.0
            var minLo = 180.0
            var maxLo = -180.0
            for m in p.members {
                minLa = min(minLa, m.latitude)
                maxLa = max(maxLa, m.latitude)
                minLo = min(minLo, m.longitude)
                maxLo = max(maxLo, m.longitude)
            }
            if p.members.isEmpty {
                map.setCenter(p.coordinate, zoomLevel: min(cur + 2, 17), animated: true)
                return
            }
            func merc(_ lat: Double) -> Double {
                let r = max(-85.0, min(85.0, lat)) * Double.pi / 180
                return (1.0 - log(tan(r) + 1.0 / cos(r)) / Double.pi) / 2.0
            }
            let fx = (maxLo - minLo) / 360.0
            let fy = abs(merc(minLa) - merc(maxLa))
            let w = Double(max(1, map.bounds.width - 100))
            let h = Double(max(1, map.bounds.height - 280))
            var z = 17.0
            if fx > 1e-9 { z = min(z, log2(w / (512.0 * fx))) }
            if fy > 1e-9 { z = min(z, log2(h / (512.0 * fy))) }
            z = min(17.0, max(z, cur + 1))
            let center = CLLocationCoordinate2D(latitude: (minLa + maxLa) / 2, longitude: (minLo + maxLo) / 2)
            map.setCenter(center, zoomLevel: z, animated: true)
        }

        /// Заведения почти в одной точке экрана (≤10 px), включая нажатое.
        private func nearbyPins(_ map: MLNMapView, _ p: CityMapPoint) -> [String] {
            let here = map.convert(p.coordinate, toPointTo: map)
            var ids: [String] = []
            for (_, a) in items {
                guard a.clusterCount <= 1, let pin = a.pin, pin.kind != .user else { continue }
                let q = map.convert(a.coordinate, toPointTo: map)
                if hypot(q.x - here.x, q.y - here.y) <= 10 { ids.append(pin.id) }
            }
            return ids.sorted()
        }

        func mapView(_ mapView: MLNMapView, didSelect annotation: MLNAnnotation) {
            // Обычно сюда не попадаем (выбор — в handleMapTap); если MapLibre всё же выбрал — не дублируем недавний выбор.
            mapView.deselectAnnotation(annotation, animated: false)
            if Date().timeIntervalSince(lastPickAt) < 0.35 { return }
            if let p = annotation as? CityMapPoint {
                pickPoint(mapView, p)
            }
        }

        /// Круги отключений MapLibre сам не выбирает: их выбирает handleMapTap по расстоянию до центра.
        func mapView(_ mapView: MLNMapView, shapeAnnotationIsEnabled annotation: MLNShape) -> Bool {
            false
        }

        /// Во время движения: если вышли за «рубеж» — пересобрать маркеры, не дожидаясь конца жеста (не чаще раза в 150 мс).
        func mapViewRegionIsChanging(_ mapView: MLNMapView) {
            let now = Date()
            if now.timeIntervalSince(lastChangingAt) < 0.15 { return }
            lastChangingAt = now
            if needsRegionRebuild(mapView) { rebuildPins(mapView) }
        }

        private func outageKind(_ s: MLNShape) -> String {
            let parts = (s.title ?? "").components(separatedBy: ":")
            return parts.count >= 3 ? parts[2] : "other"
        }

        func mapView(_ mapView: MLNMapView, alphaForShapeAnnotation annotation: MLNShape) -> CGFloat {
            0.32
        }

        func mapView(_ mapView: MLNMapView, fillColorForPolygonAnnotation annotation: MLNPolygon) -> UIColor {
            CityMapPinStyle.outageColor(outageKind(annotation))
        }

        func mapView(_ mapView: MLNMapView, strokeColorForShapeAnnotation annotation: MLNShape) -> UIColor {
            CityMapPinStyle.outageColor(outageKind(annotation))
        }
    }
}
