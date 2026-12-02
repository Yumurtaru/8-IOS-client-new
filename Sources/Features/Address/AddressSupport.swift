import SwiftUI
import CoreLocation

// Адрес доставки — общее для профиля и оформления (П-92, решения владельца 01.12.2026):
// тело частичной правки, ответ сервера, «Сделать основным», подпись места,
// геолокация с проверкой точности и «последний использованный адрес».
//
// Сервер (routes/_v1/05_profile.php):
//   POST api/v1/profile/addresses       -> {id, lat, lng}  (нет координат — сервер ищет точку по тексту)
//   PUT  api/v1/profile/addresses/{id}  -> {updated}       (только присланные поля; "" — не менять,
//                                                           null — очистить; is_default true/false)
//   GET  api/v1/geo/reverse?lat&lng&city_id -> {found, label, precision} (П-91, CityMapAPI.reverse)

/// Сравнение текстов адреса (вне View: зовётся и из фоновых async-функций).
enum AddressText {
    static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Номер дома для сравнения: без регистра и пробелов («12 А» = «12а»).
    static func norm(_ s: String) -> String {
        trim(s).lowercased().replacingOccurrences(of: " ", with: "")
    }

    /// Подсказка из города адреса (или без города — прокси его не всегда отдаёт).
    static func sameCity(_ s: String?, _ city: String) -> Bool {
        let c = trim(city)
        let v = trim(s ?? "")
        return c.isEmpty || v.isEmpty || v.caseInsensitiveCompare(c) == .orderedSame
    }
}

/// Тело POST/PUT адреса: только нужные ключи, null — явной очисткой.
/// Синтезированный Encodable пропускает nil, а серверу для сброса устаревшей
/// точки нужен именно `"lat": null` (иначе PUT оставит старую точку).
struct AddressPatchBody: Encodable {
    enum Value {
        case text(String)
        case number(Double)
        case flag(Bool)
        case null
    }

    private(set) var fields: [(key: String, value: Value)] = []

    var isEmpty: Bool { fields.isEmpty }

    mutating func set(_ key: String, _ value: Value) {
        fields.removeAll { $0.key == key }
        fields.append((key: key, value: value))
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        for f in fields {
            let k = Key(f.key)
            switch f.value {
            case .text(let s): try c.encode(s, forKey: k)
            case .number(let d): try c.encode(d, forKey: k)
            case .flag(let b): try c.encode(b, forKey: k)
            case .null: try c.encodeNil(forKey: k)
            }
        }
    }
}

/// Ответ POST (`id`, `lat`, `lng`) и PUT (`updated`). П-92 №5: если сервер начнёт
/// отдавать точку и `geocoded` и в PUT — прочитаем; без полей — nil.
struct AddressSaveAck: Decodable {
    @LenientInt var id: Int?
    @LenientDouble var lat: Double?
    @LenientDouble var lng: Double?
    @LenientBool var geocoded: Bool?
    /// Круг И (П-98 №7): проверка точки — в городе ли она. Подсказка, не отказ. Нет ключа — nil.
    var pointCheck: AddressPointCheck?
}

/// `point_check {in_city: bool|null, distance_km: float|null}` в ответе POST/PUT адреса.
struct AddressPointCheck: Decodable {
    var inCity: Bool?
    var distanceKm: Double?

    private enum CodingKeys: String, CodingKey { case inCity, distanceKm }
    /// Не бросает: чужая форма поля не роняет разбор ответа сохранения адреса.
    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        inCity = ((try? c.decodeIfPresent(LenientBool.self, forKey: .inCity)) ?? nil)?.wrappedValue
        distanceKm = ((try? c.decodeIfPresent(LenientDouble.self, forKey: .distanceKm)) ?? nil)?.wrappedValue
    }

    /// «Точка вне города (~12 км)» — только если сервер уверенно сказал in_city == false.
    var hint: String? {
        guard inCity == false else { return nil }
        if let d = distanceKm, d > 0.5 {
            let n = Int(d.rounded())
            return "Точка вне города (~\(max(1, n)) км)"
        }
        return "Точка вне города"
    }
}

enum AddressAPI {
    static func path(_ id: Int) -> String { "api/v1/profile/addresses/\(id)" }

    /// «Сделать основным»: сервер снимает признак с остальных адресов сам.
    static func makeDefault(_ id: Int) async throws {
        var b = AddressPatchBody()
        b.set("is_default", .flag(true))
        let _: AddressSaveAck = try await API.shared.put(path(id), body: b)
    }
}

/// Подпись места и точка дома по тексту.
enum AddressGeoText {
    enum Result {
        case found(street: String, house: String)
        case otherCity(String)
        case notFound
    }

    /// Адрес под точкой. Сервер (П-91) сам проверяет, что точка в городе cityId;
    /// без cityId (город адреса не совпадает с городом приложения) — сразу геокодер
    /// iPhone со сверкой города, иначе можно подписать дом из чужого города.
    static func lookup(lat: Double, lng: Double, cityId: Int?, expectedCity: String) async -> Result {
        if let cid = cityId, cid > 0,
           let label = await CityMapAPI.reverse(lat: lat, lng: lng, cityId: cid),
           let p = parse(label) {
            return .found(street: p.street, house: p.house)
        }
        let loc = CLLocation(latitude: lat, longitude: lng)
        guard let marks = try? await CLGeocoder().reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "ru_RU")),
              let m = marks.first else { return .notFound }
        let city = (m.locality ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let want = expectedCity.trimmingCharacters(in: .whitespacesAndNewlines)
        if !want.isEmpty, !city.isEmpty, city.caseInsensitiveCompare(want) != .orderedSame {
            return .otherCity(city)
        }
        let street = (m.thoroughfare ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if street.isEmpty { return .notFound }
        let house = (m.subThoroughfare ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return .found(street: street, house: house)
    }

    /// Подпись сервера «ул. Ленина, 12, Миллерово» (ShopGeo::reverseShape): улица,
    /// затем дом (начинается с цифры) и город. Без дома — «ул. Ленина, Миллерово».
    static func parse(_ label: String) -> (street: String, house: String)? {
        let parts = label.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let road = parts.first else { return nil }
        var house = ""
        if parts.count >= 2, let ch = parts[1].first, ch.isNumber { house = parts[1] }
        return (street: road, house: house)
    }

    /// Точка дома по тексту — тем же путём, что сервер при создании адреса
    /// (подсказка по «город, улица, д N»), но строже: дом подсказки должен совпасть.
    /// Нужна при правке: PUT сам точку не ищет, а старая точка после смены дома — чужая.
    static func housePoint(city: String, street: String, house: String) async -> (lat: Double, lng: Double)? {
        let h = house.trimmingCharacters(in: .whitespaces)
        guard !street.isEmpty, !h.isEmpty else { return nil }
        let q = [city, street, "д \(h)"].filter { !$0.isEmpty }.joined(separator: ", ")
        guard let list = await AddressSuggestService.shared.fetch(q) else { return nil }
        for s in list.prefix(3) {
            guard let sh = s.house, AddressText.norm(sh) == AddressText.norm(h) else { continue }
            if let p = s.precision, !p.isEmpty, p != "house" { continue }
            if !AddressText.sameCity(s.city, city) { continue }
            if let la = s.lat, let lo = s.lng, !(la == 0 && lo == 0) { return (lat: la, lng: lo) }
        }
        return nil
    }
}

/// «Моё местоположение» в форме адреса. Своя копия вместо CityLocator: нужна
/// точность (horizontalAccuracy) — грубое место (сотовая сеть, «Точная геопозиция»
/// выключена) не годится как точка дома. Разрешение спрашиваем только по нажатию;
/// отказ — счётчик для onChange, без ошибки на экране.
final class AddressLocator: NSObject, ObservableObject, CLLocationManagerDelegate {
    /// Точку места берём как точку дома, только если погрешность не больше этого (м).
    static let goodAccuracy: Double = 100
    /// Грубее этого (м) — по месту не заполняем даже улицу и дом: адрес был бы чужим.
    static let fillAccuracy: Double = 300

    @Published private(set) var stamp = 0
    @Published private(set) var deniedStamp = 0
    @Published private(set) var failStamp = 0
    private(set) var lat: Double?
    private(set) var lng: Double?
    private(set) var accuracy: Double?

    private var pending = false
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    private var allowed: Bool {
        let s = manager.authorizationStatus
        return s == .authorizedWhenInUse || s == .authorizedAlways
    }

    func request() {
        let s = manager.authorizationStatus
        if s == .notDetermined {
            pending = true
            manager.requestWhenInUseAuthorization()
            return
        }
        guard allowed else {
            deniedStamp += 1
            return
        }
        // Свежая точная точка уже есть — не ждём GPS.
        if let loc = manager.location, Date().timeIntervalSince(loc.timestamp) < 60,
           loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= Self.goodAccuracy,
           CLLocationCoordinate2DIsValid(loc.coordinate) {
            take(loc)
            return
        }
        manager.requestLocation()
    }

    private func take(_ loc: CLLocation) {
        lat = loc.coordinate.latitude
        lng = loc.coordinate.longitude
        accuracy = loc.horizontalAccuracy >= 0 ? loc.horizontalAccuracy : nil
        stamp += 1
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // iOS зовёт это и при создании менеджера — без нажатия ничего не делаем.
        guard pending else { return }
        let s = manager.authorizationStatus
        if s == .authorizedWhenInUse || s == .authorizedAlways {
            pending = false
            manager.requestLocation()
        } else if s == .denied || s == .restricted {
            pending = false
            deniedStamp += 1
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, CLLocationCoordinate2DIsValid(loc.coordinate) else { return }
        take(loc)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        failStamp += 1
    }
}

/// Какой адрес выбрать при входе в оформление (решение владельца №3):
/// 1) выбранный в этом запуске (пережил возврат в корзину) — того же аккаунта;
/// 2) адрес последнего успешного заказа — хранится на телефоне с id пользователя;
/// 3) иначе вызывающий берёт основной. Стирается при выходе (Session.signOut).
enum AddressCheckoutMemo {
    private static let lastKey = "checkout_last_address"
    private static var pickedId: Int?
    private static var pickedEpoch = -1

    private static var currentUser: Int { UserDefaults.standard.integer(forKey: AuthLastUser.key) }

    /// Человек выбрал адрес на оформлении.
    static func pick(_ id: Int) {
        pickedId = id
        pickedEpoch = Session.shared.accountEpoch
    }

    /// Заказ с доставкой на этот адрес создан.
    static func rememberUsed(_ id: Int) {
        guard id > 0 else { return }
        UserDefaults.standard.set("\(currentUser):\(id)", forKey: lastKey)
    }

    static func lastUsedId() -> Int? {
        guard let s = UserDefaults.standard.string(forKey: lastKey) else { return nil }
        let p = s.split(separator: ":")
        guard p.count == 2, let uid = Int(p[0]), let id = Int(p[1]), uid == currentUser else { return nil }
        return id
    }

    static func preferred(in list: [Address]) -> Address? {
        if let id = pickedId, pickedEpoch == Session.shared.accountEpoch,
           let a = list.first(where: { $0.id == id }) { return a }
        if let id = lastUsedId(), let a = list.first(where: { $0.id == id }) { return a }
        return nil
    }

    /// Обычный выход / 401: только выбор этого запуска. Последний адрес на диске
    /// привязан к id пользователя — тот же человек после входа получит его снова.
    static func clearMemory() {
        pickedId = nil
        pickedEpoch = -1
    }

    /// Явный выход с очисткой данных / удаление аккаунта: и диск.
    static func clear() {
        clearMemory()
        UserDefaults.standard.removeObject(forKey: lastKey)
    }
}
