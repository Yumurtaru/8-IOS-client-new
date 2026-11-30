import SwiftUI
import UIKit
import CoreLocation
import MapLibre

// «Живая карта города» (А5457): обёртка над MapLibre Native (SPM MapLibre 7.0.0, ios-v7.0.0).
// Только API аннотаций (MLNPointAnnotation + MLNAnnotationView, MLNPolygon): слои стиля не используем.
// Кластеры — сеткой на клиенте по целому уровню зума, пересчёт в regionDidChange.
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

    /// Всё, что меняет вид маркера: при изменении маркер пересоздаётся.
    var signature: String {
        "\(id)|\(closed)|\(promo)|\(queueLevel ?? "")|\(queueWait ?? 0)"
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

    static func configure(_ v: MLNAnnotationView, point: CityMapPoint) {
        for s in v.subviews { s.removeFromSuperview() }
        v.backgroundColor = .clear
        v.alpha = 1
        v.centerOffset = CGVector(dx: 0, dy: 0)

        if point.clusterCount > 1 {
            let d: CGFloat = 42
            v.frame = CGRect(x: 0, y: 0, width: d, height: d)
            v.addSubview(circle(size: d - 4, color: UIColor(red: 0.20, green: 0.22, blue: 0.28, alpha: 0.92),
                                origin: CGPoint(x: 2, y: 2)))
            let l = UILabel(frame: CGRect(x: 0, y: 0, width: d, height: d))
            l.text = "\(point.clusterCount)"
            l.textAlignment = .center
            l.textColor = .white
            l.font = UIFont.systemFont(ofSize: 14, weight: .heavy)
            l.isUserInteractionEnabled = false
            v.addSubview(l)
            return
        }
        guard let pin = point.pin else { return }

        if pin.kind == .user {
            let d: CGFloat = 22
            v.frame = CGRect(x: 0, y: 0, width: d, height: d)
            v.addSubview(circle(size: d, color: color(.user), origin: .zero))
            return
        }

        let d: CGFloat = 34
        let badge = queueBadge(pin)
        let w: CGFloat = badge == nil ? 40 : 76
        let h: CGFloat = badge == nil ? 40 : 58
        v.frame = CGRect(x: 0, y: 0, width: w, height: h)
        let cx = (w - d) / 2
        let cy: CGFloat = badge == nil ? 3 : 2
        let body = circle(size: d, color: color(pin.kind), origin: CGPoint(x: cx, y: cy))
        v.addSubview(body)
        v.addSubview(icon(symbol(pin.kind), in: body.frame, point: 15))
        if badge != nil {
            // центр круга — на координате точки
            v.centerOffset = CGVector(dx: 0, dy: h / 2 - (cy + d / 2))
        }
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

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MLNMapView {
        let map = MLNMapView(frame: .zero, styleURL: styleURL)
        map.delegate = context.coordinator
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.setCenter(CLLocationCoordinate2D(latitude: startLat, longitude: startLng), zoomLevel: startZoom, animated: false)
        context.coordinator.lastStyle = styleURL
        return map
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.sync(map)
    }

    @MainActor
    final class Coordinator: NSObject, MLNMapViewDelegate {
        var parent: CityMapCanvas
        var lastStyle: URL?
        private var loaded = false
        private var lastCommandId = 0
        private var pinsSig = ""
        private var allPins: [CityMapPin] = []
        private var lastZoomInt = -100
        private var items: [String: CityMapPoint] = [:]
        private var circles: [Int: (sig: String, shape: MLNPolygon)] = [:]
        private var userPoint: CityMapPoint?
        private var userSig = ""

        init(_ parent: CityMapCanvas) {
            self.parent = parent
            super.init()
        }

        // MARK: Синхронизация с SwiftUI

        func sync(_ map: MLNMapView) {
            if let u = lastStyle, u != parent.styleURL {
                lastStyle = parent.styleURL
                map.styleURL = parent.styleURL
            }
            if let c = parent.command, c.id != lastCommandId {
                lastCommandId = c.id
                let target = CLLocationCoordinate2D(latitude: c.lat, longitude: c.lng)
                map.setCenter(target, zoomLevel: c.zoom ?? map.zoomLevel, animated: loaded)
            }
            let sig = parent.pins.map { $0.signature }.joined(separator: ";")
            if sig != pinsSig {
                pinsSig = sig
                allPins = parent.pins
                rebuildPins(map)
            }
            syncCircles(map)
            syncUser(map)
        }

        private func syncUser(_ map: MLNMapView) {
            let sig: String
            if let u = parent.userCoordinate { sig = "\(u.latitude),\(u.longitude)" } else { sig = "" }
            if sig == userSig { return }
            userSig = sig
            if let old = userPoint {
                map.removeAnnotation(old)
                userPoint = nil
            }
            if let u = parent.userCoordinate {
                let p = CityMapPoint()
                p.coordinate = u
                p.itemKey = "user"
                p.pin = CityMapPin(id: "user", kind: .user, lat: u.latitude, lng: u.longitude)
                map.addAnnotation(p)
                userPoint = p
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
        }

        private func cellKey(_ p: CityMapPin, z: Int) -> (Int, Int) {
            let world = 512.0 * pow(2.0, Double(z))
            let x = (p.lng + 180.0) / 360.0 * world
            let latRad = max(-85.0, min(85.0, p.lat)) * Double.pi / 180
            let y = (1.0 - log(tan(latRad) + 1.0 / cos(latRad)) / Double.pi) / 2.0 * world
            return (Int(floor(x / 56.0)), Int(floor(y / 56.0)))
        }

        private func rebuildPins(_ map: MLNMapView) {
            let z = Int(floor(map.zoomLevel))
            lastZoomInt = z
            var desired: [String: Desired] = [:]
            if parent.clustering && z < 16 && allPins.count > 1 {
                var groups: [String: [CityMapPin]] = [:]
                for p in allPins {
                    let c = cellKey(p, z: z)
                    groups["\(c.0):\(c.1)", default: []].append(p)
                }
                for (cell, list) in groups {
                    if list.count == 1, let p = list.first {
                        desired[p.signature] = Desired(key: p.signature, lat: p.lat, lng: p.lng, pin: p, count: 1)
                    } else {
                        var la = 0.0
                        var lo = 0.0
                        for p in list { la += p.lat; lo += p.lng }
                        let n = Double(list.count)
                        let key = "c:\(cell):\(z):\(list.count)"
                        desired[key] = Desired(key: key, lat: la / n, lng: lo / n, pin: nil, count: list.count)
                    }
                }
            } else {
                for p in allPins {
                    desired[p.signature] = Desired(key: p.signature, lat: p.lat, lng: p.lng, pin: p, count: 1)
                }
            }
            var gone: [MLNAnnotation] = []
            for (k, a) in items where desired[k] == nil {
                gone.append(a)
                items.removeValue(forKey: k)
            }
            if !gone.isEmpty { map.removeAnnotations(gone) }
            var fresh: [MLNAnnotation] = []
            for (k, d) in desired where items[k] == nil {
                let a = CityMapPoint()
                a.coordinate = CLLocationCoordinate2D(latitude: d.lat, longitude: d.lng)
                a.itemKey = k
                a.pin = d.pin
                a.clusterCount = d.count
                items[k] = a
                fresh.append(a)
            }
            if !fresh.isEmpty { map.addAnnotations(fresh) }
        }

        // MARK: MLNMapViewDelegate

        func mapViewDidFinishLoadingMap(_ mapView: MLNMapView) {
            loaded = true
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
            let z = Int(floor(mapView.zoomLevel))
            if z != lastZoomInt { rebuildPins(mapView) }
            let c = mapView.centerCoordinate
            let cb = parent.onCenterChange
            Task { @MainActor in cb(c) }
        }

        func mapView(_ mapView: MLNMapView, viewFor annotation: MLNAnnotation) -> MLNAnnotationView? {
            guard let p = annotation as? CityMapPoint else { return nil }
            let reuse = "ymCityMapPin"
            let v: MLNAnnotationView
            if let r = mapView.dequeueReusableAnnotationView(withIdentifier: reuse) {
                v = r
            } else {
                v = MLNAnnotationView(reuseIdentifier: reuse)
            }
            CityMapPinStyle.configure(v, point: p)
            return v
        }

        func mapView(_ mapView: MLNMapView, annotationCanShowCallout annotation: MLNAnnotation) -> Bool {
            false
        }

        func mapView(_ mapView: MLNMapView, didSelect annotation: MLNAnnotation) {
            mapView.deselectAnnotation(annotation, animated: false)
            if let p = annotation as? CityMapPoint {
                if p.clusterCount > 1 {
                    let target = min(mapView.zoomLevel + 2, 18)
                    mapView.setCenter(p.coordinate, zoomLevel: target, animated: true)
                } else if let pin = p.pin, pin.kind != .user {
                    parent.onSelectPin(pin.id)
                }
                return
            }
            if let s = annotation as? MLNPolygon, let t = s.title {
                let parts = t.components(separatedBy: ":")
                if parts.count >= 2, parts[0] == "outage", let id = Int(parts[1]) {
                    parent.onSelectOutage(id)
                }
            }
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
