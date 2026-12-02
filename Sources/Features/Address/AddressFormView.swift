import SwiftUI
import CoreLocation

// Форма адреса доставки — одна на профиль («Адреса доставки») и оформление заказа:
// новый адрес и правка сохранённого. Правила (П-92, аудит «адрес» 01.12):
//  • улица и дом обязательны, подсказку выбирать не обязательно — сервер найдёт точку по тексту;
//  • подсказки — только города адреса; точка подсказки действует, пока дом тот же, что в ней
//    (и только у подсказки дома: точка улицы/города — не точка дома);
//  • «Моё местоположение» (подпись — сервер geo/reverse, запасной — геокодер iPhone) и
//    уточнение точки на карте (CityPlacePickerView), метка «Точка уточнена на карте»;
//  • сервер не нашёл точку — форма не закрывается как успех: «Не нашли дом на карте — уточните точку»;
//  • введённое не теряется: смахнуть нельзя, пока есть несохранённые правки, «Отмена» спрашивает.

enum AddressFormMode {
    case create
    case edit(Address)
}

/// Как быть, если у адреса после сохранения нет точки на карте.
enum AddressPointRule {
    /// Зона доставки считается по точке — без неё адрес не годится, форма не закрывается.
    case required
    /// Предупредить и дать сохранить без точки (профиль: заведение ещё неизвестно).
    case warn
    /// Точка не нужна (у заведения единый тариф по городу) — закрыть как обычно.
    case optional
}

/// Откуда точка адреса — от этого зависит, переживёт ли она ручную правку.
enum AddressPointSource {
    case none, saved, suggest, location, map
}

/// Значения полей формы (сравнение — «есть несохранённые правки»).
struct AddressFormValues {
    var label = "Дом"
    var street = ""
    var house = ""
    var apartment = ""
    var entrance = ""
    var floor = ""
    var intercom = ""
    var lat: Double?
    var lng: Double?
    var isDefault = false

    init() {}

    init(address a: Address) {
        label = a.label ?? ""
        street = a.street ?? ""
        house = a.house ?? ""
        apartment = a.apartment ?? ""
        entrance = a.entrance ?? ""
        floor = a.floor ?? ""
        intercom = a.intercom ?? ""
        if a.hasGeo {
            lat = a.lat
            lng = a.lng
        }
        isDefault = a.isDefaultBool
    }

    var hasPoint: Bool {
        guard let la = lat, let lo = lng else { return false }
        return !(la == 0 && lo == 0)
    }

    /// Пробелы по краям не считаются правкой.
    func same(_ o: AddressFormValues) -> Bool {
        let t = AddressText.trim
        return t(label) == t(o.label) && t(street) == t(o.street) && t(house) == t(o.house)
            && t(apartment) == t(o.apartment) && t(entrance) == t(o.entrance)
            && t(floor) == t(o.floor) && t(intercom) == t(o.intercom)
            && lat == o.lat && lng == o.lng && isDefault == o.isDefault
    }
}

struct AddressFormView: View {
    let mode: AddressFormMode
    /// Город нового адреса (оформление — город заведения, профиль — город приложения).
    /// При правке берётся город самого адреса, если он есть.
    let cityName: String
    /// id этого города для geo/reverse и geo/search; nil — город не тот, что в приложении.
    let cityId: Int?
    /// Пояснение под городом: «Заведение в городе X — доставка только туда».
    let cityHint: String?
    let pointRule: AddressPointRule
    /// Сохранено (и точка есть или не нужна) — форма закрывается сама.
    let onSaved: (Address) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var locator = AddressLocator()

    @State private var f: AddressFormValues
    /// То, что уже лежит на сервере: при правке — исходный адрес, после POST — созданный.
    @State private var stored: AddressFormValues
    /// id на сервере: при правке — адреса; после первого POST — созданного (повтор — уже PUT, не дубль).
    @State private var storedId: Int?
    @State private var source: AddressPointSource
    /// Дом, к которому относится точка (подсказка, место, сохранённый адрес).
    @State private var pointHouse: String?

    @State private var suggestions: [AddrSuggest] = []
    @State private var suggestTask: Task<Void, Never>?
    @State private var suppressSuggest = false
    @State private var needHouse = false
    @FocusState private var streetFocused: Bool
    @State private var saving = false
    @State private var error: String?
    /// Адрес сохранён, но сервер не нашёл точку.
    @State private var noPointAfterSave = false
    /// Круг И (П-98 №7): мягкая подсказка «Точка вне города» после сохранения (адрес уже сохранён, не блокируем).
    @State private var cityHintText = ""
    @State private var showCityHint = false
    @State private var hintAddress: Address?
    @State private var locating = false
    @State private var geoNote: String?
    /// Круг Е (permissions №6): к заметке про геопозицию добавить «Открыть настройки» (отказ или только приблизительно).
    @State private var geoNeedsSettings = false
    @State private var mapPreparing = false
    @State private var showMap = false
    @State private var mapStart: FeedPlace?
    @State private var askDiscard = false
    @State private var discardNow = false

    static let notFoundText = "Не нашли дом на карте — уточните точку"

    init(mode: AddressFormMode, cityName: String, cityId: Int? = nil, cityHint: String? = nil,
         pointRule: AddressPointRule = .warn, onSaved: @escaping (Address) -> Void) {
        self.mode = mode
        self.cityName = cityName
        self.cityId = cityId
        self.cityHint = cityHint
        self.pointRule = pointRule
        self.onSaved = onSaved
        var start = AddressFormValues()
        var sid: Int? = nil
        var src = AddressPointSource.none
        var ph: String? = nil
        if case .edit(let a) = mode {
            start = AddressFormValues(address: a)
            sid = a.id
            if start.hasPoint {
                src = .saved
                ph = start.house
            }
        }
        _f = State(initialValue: start)
        _stored = State(initialValue: start)
        _storedId = State(initialValue: sid)
        _source = State(initialValue: src)
        _pointHouse = State(initialValue: ph)
    }

    // MARK: - Вспомогательное

    // Обёртки над AddressText: сами функции — вне View (View изолирован главным
    // потоком, а AddressGeoText зовёт их из фоновой async-функции).
    static func trim(_ s: String) -> String { AddressText.trim(s) }
    static func norm(_ s: String) -> String { AddressText.norm(s) }

    private var isEdit: Bool {
        if case .edit = mode { return true }
        return false
    }

    private var displayCity: String {
        if case .edit(let a) = mode {
            let c = Self.trim(a.city ?? "")
            if !c.isEmpty { return c }
        }
        return Self.trim(cityName)
    }

    /// Город для geo/reverse и geo/search: сервер ищет только в городе с этим id.
    private var geoCityId: Int? {
        let c = displayCity
        if c.isEmpty { return nil }
        if let s = Session.shared.cityName, Self.trim(s).caseInsensitiveCompare(c) == .orderedSame {
            return Session.shared.cityId
        }
        if Self.trim(cityName).caseInsensitiveCompare(c) == .orderedSame { return cityId }
        return nil
    }

    private var isDirty: Bool { !f.same(stored) }

    private var labelOut: String {
        let l = Self.trim(f.label)
        return l.isEmpty ? "Адрес" : l
    }

    private func opt(_ s: String) -> String? {
        let t = Self.trim(s)
        return t.isEmpty ? nil : t
    }

    // MARK: - Экран

    var body: some View {
        NavigationStack {
            Form {
                // П-25 №6: пределы полей — как хранит сервер (лишнее он режет молча).
                Section {
                    TextField("Название (Дом, Работа…)", text: $f.label).ymMaxLength($f.label, 100)
                }
                addressSection
                pointSection
                Section {
                    Toggle("Сделать основным", isOn: $f.isDefault)
                }
                if let e = error {
                    Section {
                        Text(e).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section { saveButton }
            }
            .navigationTitle(isEdit ? "Изменить адрес" : "Новый адрес")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { cancelTapped() }.disabled(saving)
                }
            }
            .navigationDestination(isPresented: $showMap) {
                CityPlacePickerView(initial: mapStart, onDone: { la, lo in setMapPoint(la, lo) },
                                    addressMode: true, addressCityId: geoCityId, addressQuery: mapAddressQuery)
            }
            .confirmationDialog("Выйти без сохранения?", isPresented: $askDiscard, titleVisibility: .visible) {
                Button("Не сохранять", role: .destructive) { discardNow = true }
                Button("Продолжить", role: .cancel) { }
            } message: {
                Text("Введённый адрес пропадёт.")
            }
        }
        .tint(YMColor.accent)
        .presentationDetents([.large])
        // Смахнуть шторку нельзя, пока идёт сохранение или есть несохранённые правки:
        // раньше случайный жест стирал набранные улицу, квартиру и домофон.
        .interactiveDismissDisabled(saving || isDirty)
        .alert("Адрес сохранён", isPresented: $showCityHint) {
            Button("Понятно") { finishAfterHint() }
        } message: {
            Text("\(cityHintText). Проверьте, что точка на карте указана верно.")
        }
        .onChange(of: askDiscard) { shown in
            // Закрываем форму после того, как закрылся сам диалог: dismiss из его кнопки мог потеряться.
            if !shown && discardNow { dismiss() }
        }
        .onChange(of: locator.stamp) { _ in onLocated() }
        .onChange(of: locator.deniedStamp) { _ in
            locating = false
            geoNeedsSettings = true
            geoNote = "Нет доступа к геолокации — введите адрес вручную или разрешите доступ в Настройках"
        }
        .onChange(of: locator.failStamp) { _ in
            guard locating else { return }
            locating = false
            geoNote = "Не удалось определить место — введите адрес вручную"
        }
        .onDisappear { suggestTask?.cancel() }
    }

    private var addressSection: some View {
        Section {
            // Город не вводится: у нового — город заведения/приложения, у старого — свой.
            if !displayCity.isEmpty {
                HStack {
                    Text("Город")
                    Spacer()
                    Text(displayCity).foregroundStyle(YMColor.muted)
                }
                .accessibilityElement(children: .combine)
            }
            if let h = cityHint, !h.isEmpty {
                Text(h).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Улица", text: $f.street)
                .focused($streetFocused)
                .textContentType(.streetAddressLine1)
                .onChange(of: f.street) { v in streetEdited(v) }
                .onChange(of: streetFocused) { fo in if !fo { suggestions = [] } }
                .ymMaxLength($f.street, 190)
            // Подсказки (серверный прокси Dadata), только города адреса.
            if streetFocused && !suggestions.isEmpty {
                AddressSuggestRows(items: suggestions) { s in pick(s) }
            }
            TextField("Дом", text: $f.house)
                .onChange(of: f.house) { v in houseEdited(v) }
                .ymMaxLength($f.house, 30)
            if needHouse && Self.trim(f.house).isEmpty {
                Text("Укажите номер дома").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            TextField("Квартира (по желанию)", text: $f.apartment).keyboardType(.numbersAndPunctuation)
                .ymMaxLength($f.apartment, 30)
            TextField("Подъезд (по желанию)", text: $f.entrance).keyboardType(.numbersAndPunctuation)
                .ymMaxLength($f.entrance, 20)
            TextField("Этаж (по желанию)", text: $f.floor).keyboardType(.numbersAndPunctuation)
                .ymMaxLength($f.floor, 20)
            TextField("Домофон (по желанию)", text: $f.intercom).keyboardType(.numbersAndPunctuation)
                .ymMaxLength($f.intercom, 50)
        } header: {
            Text("Адрес")
        }
    }

    private var pointSection: some View {
        Section {
            Button(action: useMyLocation) {
                HStack(spacing: 10) {
                    Image(systemName: "location.fill").foregroundStyle(YMColor.accent)
                    Text("Моё местоположение").foregroundStyle(YMColor.text)
                    Spacer()
                    if locating { ProgressView() }
                }
            }
            .disabled(locating || saving)
            .accessibilityHint("Заполнит улицу и дом по тому, где вы сейчас")
            Button(action: openMap) {
                HStack(spacing: 10) {
                    Image(systemName: "map").foregroundStyle(YMColor.accent)
                    Text(f.hasPoint ? "Уточнить точку на карте" : "Указать точку на карте").foregroundStyle(YMColor.text)
                    Spacer()
                    if mapPreparing { ProgressView() }
                }
            }
            .disabled(mapPreparing || saving)
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: pointIcon).foregroundStyle(pointColor)
                Text(pointStatus).font(YMFont.caption).foregroundStyle(pointColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            if let n = geoNote {
                Text(n).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if geoNeedsSettings {
                    Button("Открыть настройки") { BarcodeScanner.openSettings() }
                        .font(YMFont.caption)
                }
            }
        } header: {
            Text("Точка для курьера")
        }
    }

    private var pointStatus: String {
        switch source {
        case .map: return "Точка уточнена на карте"
        case .location: return "Точка — ваше местоположение"
        case .suggest: return "Точка — по выбранному адресу"
        case .saved: return "Точка на карте есть"
        case .none:
            return noPointAfterSave ? Self.notFoundText : "Точку найдём по адресу при сохранении"
        }
    }

    private var pointIcon: String {
        switch source {
        case .map, .location, .suggest, .saved: return "checkmark.circle.fill"
        case .none: return noPointAfterSave ? "exclamationmark.triangle.fill" : "mappin.circle"
        }
    }

    private var pointColor: Color {
        switch source {
        case .map, .location, .suggest, .saved: return YMColor.accent
        case .none: return noPointAfterSave ? YMColor.statusCancel : YMColor.muted
        }
    }

    private var saveTitle: String {
        (noPointAfterSave && pointRule == .warn && !isDirty) ? "Сохранить без точки" : "Сохранить"
    }

    private var saveButton: some View {
        Button(action: save) {
            HStack {
                Spacer()
                if saving {
                    ProgressView()
                } else {
                    Text(saveTitle).font(YMFont.golos(17, .bold, relativeTo: .body))
                }
                Spacer()
            }
        }
        .disabled(saving)
    }

    // MARK: - Ввод

    /// Точка больше не относится к адресу в полях.
    private func dropPoint() {
        if source == .none && f.lat == nil && f.lng == nil { return }
        f.lat = nil
        f.lng = nil
        source = .none
        pointHouse = nil
    }

    private func streetEdited(_ text: String) {
        suggestTask?.cancel()
        // Сначала флаг подстановки: pick()/место меняют улицу сами, и сбрасывать
        // только что взятую точку нельзя. Флаг ставится, только если улица реально сменилась.
        if suppressSuggest {
            suppressSuggest = false
            suggestions = []
            return
        }
        needHouse = false
        // Улицу правят руками — точка подсказки или сохранённая больше не этого адреса.
        // Точку с карты и «Моё местоположение» поставил сам человек — правка опечатки её не сбрасывает.
        if source == .suggest || source == .saved { dropPoint() }
        let q = Self.trim(text)
        guard q.count >= 3 else {
            suggestions = []
            return
        }
        let city = displayCity
        let query = city.isEmpty ? q : "\(city), \(q)"
        let job: Task<Void, Never> = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            if Task.isCancelled { return }
            let res: [AddrSuggest] = await AddressSuggestService.shared.fetch(query) ?? []
            if Task.isCancelled { return }
            suggestions = res.filter { s in AddressText.sameCity(s.city, city) }
        }
        suggestTask = job
    }

    /// П-92 №1: точка подсказки (или сохранённая) — точка конкретного дома. Вписали другой
    /// дом — lat/lng = nil, и сервер найдёт точку по «город, улица, д N». Точку с карты и
    /// «Моё местоположение» правка дома не трогает: это место, где человек сам указал/стоит.
    private func houseEdited(_ v: String) {
        guard source == .suggest || source == .saved else { return }
        guard let ph = pointHouse, !Self.norm(ph).isEmpty else { return }
        if Self.norm(v) != Self.norm(ph) { dropPoint() }
    }

    private func pick(_ s: AddrSuggest) {
        suggestTask?.cancel()
        let fromStreet = Self.trim(s.street ?? "")
        let newStreet = fromStreet.isEmpty ? (s.value ?? f.street) : fromStreet
        let h = Self.trim(s.house ?? "")
        // Точку берём только у подсказки дома: у улицы или города это центр улицы/города,
        // а не дом (П-92 №4: precision, если сервер его пришлёт).
        let houseLevel = !h.isEmpty && (s.precision == nil || s.precision == "house")
        if houseLevel, let la = s.lat, let lo = s.lng, !(la == 0 && lo == 0) {
            f.lat = la
            f.lng = lo
            source = .suggest
            pointHouse = h
        } else {
            f.lat = nil
            f.lng = nil
            source = .none
            pointHouse = nil
        }
        noPointAfterSave = false
        suppressSuggest = newStreet != f.street
        f.street = newStreet
        if !h.isEmpty { f.house = h }
        suggestions = []
        needHouse = h.isEmpty
        streetFocused = true
    }

    // MARK: - Место и карта

    private func useMyLocation() {
        Haptics.light()
        geoNote = nil
        geoNeedsSettings = false
        locating = true
        locator.request()
    }

    private func onLocated() {
        guard locating, let la = locator.lat, let lo = locator.lng else { return }
        let acc = locator.accuracy ?? Double.greatestFiniteMagnitude
        // Грубое место (выключена «Точная геопозиция», сотовая сеть — ±1–3 км): улица и дом
        // по нему — случайный чужой дом, сервер нашёл бы точку по нему, и курьер поехал бы туда.
        // Поля не трогаем. Временную точность не просим: в Info.plist нет
        // NSLocationTemporaryUsageDescriptionDictionary, новых ключей не добавляем.
        if acc > AddressLocator.fillAccuracy {
            locating = false
            geoNeedsSettings = true
            let meters = acc < 100_000 ? " (±\(Int(acc.rounded())) м)" : ""
            geoNote = "Место определено неточно\(meters) — включите «Точная геопозиция» для приложения в Настройках или введите адрес вручную"
            return
        }
        let city = displayCity
        let cid = geoCityId
        let job: Task<Void, Never> = Task { @MainActor in
            let r = await AddressGeoText.lookup(lat: la, lng: lo, cityId: cid, expectedCity: city)
            locating = false
            applyLocated(r, lat: la, lng: lo, accuracy: acc)
        }
        _ = job
    }

    private func applyLocated(_ r: AddressGeoText.Result, lat: Double, lng: Double, accuracy: Double) {
        switch r {
        case .otherCity(let c):
            geoNote = "Вы сейчас в городе \(c), а адрес нужен в городе \(displayCity) — введите его вручную"
        case .notFound:
            geoNote = NetworkMonitor.isOnlineNow
                ? "Не нашли адрес по вашему месту — введите его вручную"
                : "Нет связи — адрес по точке не определить, введите улицу и дом"
        case .found(let street, let house):
            suggestTask?.cancel()
            suggestions = []
            let precise = accuracy <= AddressLocator.goodAccuracy
            if precise {
                f.lat = lat
                f.lng = lng
                source = .location
                pointHouse = house
            } else {
                f.lat = nil
                f.lng = nil
                source = .none
                pointHouse = nil
            }
            noPointAfterSave = false
            suppressSuggest = street != f.street
            f.street = street
            f.house = house
            needHouse = house.isEmpty
            if !precise {
                geoNote = "Место определено неточно — точку найдём по адресу. Её можно уточнить на карте"
            } else if house.isEmpty {
                geoNote = "Проверьте улицу и впишите номер дома"
            } else {
                geoNote = "Проверьте адрес: заполнен по вашему месту"
            }
            Haptics.success()
        }
    }

    /// «Город, улица, дом» — центр карты, когда город адреса не совпадает с городом шапки.
    private var mapAddressQuery: String {
        [displayCity, Self.trim(f.street), Self.trim(f.house)].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func openMap() {
        Haptics.light()
        if f.hasPoint, let la = f.lat, let lo = f.lng {
            mapStart = FeedPlace(lat: la, lng: lo, label: nil)
            showMap = true
            return
        }
        // Точки нет — открываем карту на доме из полей (geo/search в городе адреса).
        let st = Self.trim(f.street)
        guard let cid = geoCityId, !st.isEmpty else {
            mapStart = nil
            showMap = true
            return
        }
        mapPreparing = true
        let q = [displayCity, st, Self.trim(f.house)].filter { !$0.isEmpty }.joined(separator: ", ")
        let job: Task<Void, Never> = Task { @MainActor in
            let r = await CityMapAPI.search(query: q, cityId: cid)
            mapPreparing = false
            mapStart = r.found ? FeedPlace(lat: r.lat, lng: r.lng, label: nil) : nil
            showMap = true
        }
        _ = job
    }

    private func setMapPoint(_ la: Double, _ lo: Double) {
        f.lat = la
        f.lng = lo
        source = .map
        pointHouse = nil
        noPointAfterSave = false
        if error == Self.notFoundText { error = nil }
    }

    // MARK: - Сохранение

    private func cancelTapped() {
        if isDirty {
            askDiscard = true
        } else {
            dismiss()
        }
    }

    private func save() {
        // Двойное нажатие до перерисовки кнопки сохраняло адрес дважды.
        guard !saving else { return }
        if Self.trim(f.street).isEmpty {
            error = "Укажите улицу"
            return
        }
        if Self.trim(f.house).isEmpty {
            error = "Укажите номер дома"
            needHouse = true
            return
        }
        // Адрес уже сохранён без точки, правок с тех пор нет, точка не обязательна — закрываем.
        if noPointAfterSave && pointRule == .warn && !isDirty, let id = storedId {
            finish(id: id, lat: nil, lng: nil)
            return
        }
        saving = true
        error = nil
        let job: Task<Void, Never> = Task { @MainActor in await performSave() }
        _ = job
    }

    @MainActor private func performSave() async {
        defer { saving = false }
        do {
            var la: Double? = f.hasPoint ? f.lat : nil
            var lo: Double? = f.hasPoint ? f.lng : nil
            let id: Int
            var cityHint: String? = nil
            if let existing = storedId {
                let textMoved = Self.norm(f.street) != Self.norm(stored.street)
                    || Self.norm(f.house) != Self.norm(stored.house)
                if la == nil && !textMoved && stored.hasPoint {
                    // Дом поправили и вернули как было — сохранённая точка снова верна.
                    la = stored.lat
                    lo = stored.lng
                }
                if la == nil && (textMoved || !stored.hasPoint) {
                    // PUT сам точку не ищет (сервер), а старая после смены дома — чужая.
                    // У старого адреса без точки ищем её и без правки текста.
                    if let p = await AddressGeoText.housePoint(city: displayCity, street: Self.trim(f.street),
                                                               house: Self.trim(f.house)) {
                        la = p.lat
                        lo = p.lng
                    }
                }
                var patch = changesBody()
                if la != stored.lat || lo != stored.lng {
                    if let a = la, let b = lo {
                        patch.set("lat", .number(a))
                        patch.set("lng", .number(b))
                    } else {
                        patch.set("lat", .null)
                        patch.set("lng", .null)
                    }
                }
                if !patch.isEmpty {
                    let ack: AddressSaveAck = try await API.shared.put(AddressAPI.path(existing), body: patch)
                    if let a = ack.lat, let b = ack.lng, !(a == 0 && b == 0) {
                        la = a
                        lo = b
                    }
                    cityHint = ack.pointCheck?.hint
                }
                id = existing
            } else {
                let ack: AddressSaveAck = try await API.shared.post("api/v1/profile/addresses",
                                                                    body: createBody(lat: la, lng: lo), retryKey: true)
                var newId = ack.id ?? 0
                if newId <= 0 {
                    // Старый ответ без id: берём самый новый адрес из списка.
                    let list: [Address] = (try? await API.shared.list("api/v1/profile/addresses")) ?? []
                    newId = list.max(by: { $0.id < $1.id })?.id ?? 0
                }
                id = newId
                cityHint = ack.pointCheck?.hint
                // Ответ POST — точка, которую нашёл (или не нашёл) сервер.
                if let a = ack.lat, let b = ack.lng, !(a == 0 && b == 0) {
                    la = a
                    lo = b
                } else {
                    la = nil
                    lo = nil
                }
                storedId = id
            }
            // На сервере теперь то, что в форме (с найденной точкой).
            if la != nil && source == .none {
                source = .saved
                pointHouse = f.house
            }
            f.lat = la
            f.lng = lo
            stored = f
            if la == nil && pointRule != .optional {
                // П-92 №5 / аудит №5: не закрываем как успех — человек сразу видит, что не так.
                noPointAfterSave = true
                error = Self.notFoundText
                Haptics.warning()
                return
            }
            finish(id: id, lat: la, lng: lo, hint: cityHint)
        } catch is CancellationError {
        } catch {
            Haptics.error()
            self.error = (error as? LocalizedError)?.errorDescription ?? "Не удалось сохранить адрес"
        }
    }

    private func createBody(lat: Double?, lng: Double?) -> AddressPatchBody {
        var b = AddressPatchBody()
        b.set("label", .text(labelOut))
        if !displayCity.isEmpty { b.set("city", .text(displayCity)) }
        b.set("street", .text(Self.trim(f.street)))
        b.set("house", .text(Self.trim(f.house)))
        if let v = opt(f.apartment) { b.set("apartment", .text(v)) }
        if let v = opt(f.entrance) { b.set("entrance", .text(v)) }
        if let v = opt(f.floor) { b.set("floor", .text(v)) }
        if let v = opt(f.intercom) { b.set("intercom", .text(v)) }
        // Без точки ключи не шлём: сервер найдёт её по тексту.
        if let a = lat, let o = lng {
            b.set("lat", .number(a))
            b.set("lng", .number(o))
        }
        if f.isDefault { b.set("is_default", .flag(true)) }
        return b
    }

    /// Изменение одного поля для PUT: пусто у необязательного — null (очистить),
    /// у обязательного — не шлём (сервер пустую строку и так не пишет).
    private static func change(_ now: String, _ was: String, required: Bool) -> AddressPatchBody.Value? {
        let n = trim(now)
        let w = trim(was)
        if n == w { return nil }
        if n.isEmpty { return required ? nil : .null }
        return .text(n)
    }

    /// PUT — только изменённые поля: частичная правка не стирает остальные.
    private func changesBody() -> AddressPatchBody {
        var b = AddressPatchBody()
        if let v = Self.change(f.label, stored.label, required: true) { b.set("label", v) }
        if let v = Self.change(f.street, stored.street, required: true) { b.set("street", v) }
        if let v = Self.change(f.house, stored.house, required: true) { b.set("house", v) }
        if let v = Self.change(f.apartment, stored.apartment, required: false) { b.set("apartment", v) }
        if let v = Self.change(f.entrance, stored.entrance, required: false) { b.set("entrance", v) }
        if let v = Self.change(f.floor, stored.floor, required: false) { b.set("floor", v) }
        if let v = Self.change(f.intercom, stored.intercom, required: false) { b.set("intercom", v) }
        if f.isDefault != stored.isDefault { b.set("is_default", .flag(f.isDefault)) }
        // У старого адреса (с сайта) города могло не быть — дописываем город, в котором правят.
        if case .edit(let a) = mode, Self.trim(a.city ?? "").isEmpty, !displayCity.isEmpty, !b.isEmpty {
            b.set("city", .text(displayCity))
        }
        return b
    }

    private func finish(id: Int, lat: Double?, lng: Double?, hint: String? = nil) {
        let a = Address(
            id: id, label: labelOut, city: displayCity.isEmpty ? nil : displayCity,
            street: Self.trim(f.street), house: Self.trim(f.house),
            apartment: opt(f.apartment), entrance: opt(f.entrance),
            floor: opt(f.floor), intercom: opt(f.intercom),
            lat: lat, lng: lng, isDefault: f.isDefault ? 1 : 0
        )
        if let h = hint, !h.isEmpty {
            // Круг И: адрес уже сохранён — сообщаем вызывающему сразу (не после подсказки), чтобы закрытие/пересоздание
            // формы не оставило его без адреса и не привело к дублю; подсказка закрывается кнопкой «Понятно», затем форма.
            onSaved(a)
            hintAddress = a
            cityHintText = h
            showCityHint = true
            return
        }
        Haptics.success()
        onSaved(a)
        dismiss()
    }

    private func finishAfterHint() {
        hintAddress = nil
        Haptics.success()
        dismiss()
    }
}
