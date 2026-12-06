import SwiftUI
import PhotosUI

// «Мой город»: создание и правка записи (тема, текст до 2000 знаков, до 5 фото, опрос «Голос города»).
// Фото с iPhone приходят в HEIC — перед загрузкой перекодируются в JPEG (ImageUpload.jpeg, сторона ≤ 2048).

/// Фото, которое ещё грузится на сервер или не загрузилось (можно повторить).
struct CityFeedPendingPhoto: Identifiable {
    let id = UUID()
    let data: Data
    var failed = false
}

/// Черновик новой записи: свой файл в Application Support. Раньше лежал в Caches (OfflineCache) —
/// система обрезала его, а смена города стирала. Выход из аккаунта стирает явно (Session.signOut).
enum CityComposeDraftStore {
    private static var fileURL: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent("city-compose-draft.json")
    }

    static func save(_ data: Data) {
        guard let f = fileURL else { return }
        try? data.write(to: f, options: .atomic)
    }

    static func read() -> Data? {
        guard let f = fileURL, let d = try? Data(contentsOf: f), !d.isEmpty else { return nil }
        return d
    }

    static func clear() {
        if let f = fileURL { try? FileManager.default.removeItem(at: f) }
        // Черновик прежних версий лежал в кэше раздела.
        OfflineCache.shared.removeKeyed(key: "cityfeed-compose-draft")
    }
}

struct CityComposeView: View {
    @ObservedObject var actions: CityActions
    @Environment(\.scenePhase) private var scenePhase
    @State private var draftTask: Task<Void, Never>?
    var editing: FeedPost? = nil

    @State private var topic = ""
    @State private var text = ""
    @State private var photos: [FeedPhoto] = []
    @State private var picked: [PhotosPickerItem] = []
    @State private var pollOn = false
    @State private var pollOptions: [String] = ["", ""]
    @State private var pollDays = 3
    @State private var busy = false
    @State private var error: String?
    @State private var started = false
    // Фото в загрузке, черновик, закрытие
    @State private var pending: [CityFeedPendingPhoto] = []
    @State private var uploadsRunning = 0
    @State private var askClose = false
    @State private var finished = false
    // Время загрузки фото (id → секунды с 1970): сервер удаляет неприкреплённые фото старше суток.
    @State private var photoTimes: [Int: Double] = [:]
    @State private var draftHint: String?
    /// П-91: client_id попытки публикации. Тот же при повторе (обрыв сети), новый — если содержимое изменили.
    @State private var attemptId = ""
    @State private var attemptFp = ""
    // Круг 3: эпоха аккаунта и uid владельца черновика (смена аккаунта не должна переносить чужой текст).
    @State private var startEpoch = -1
    @State private var ownerUid = 0
    private static let draftKey = "cityfeed-compose-draft"
    private static let photoMaxAge: Double = 20 * 3600
    // А5457: место на карте
    @ObservedObject private var features = FeaturesStore.shared
    @StateObject private var locator = CityLocator()
    @State private var placeLat: Double?
    @State private var placeLng: Double?
    @State private var placeLabel = ""
    @State private var placeTouched = false
    @State private var showPicker = false
    @State private var awaitingLocation = false

    private static let maxPhotos = 5
    private static let dayChoices = [1, 3, 7, 14, 30]

    private var topics: [FeedTopic] {
        actions.meta.topics.filter { $0.code != "poll" }
    }

    private var isEdit: Bool { editing != nil }
    private var isPollPost: Bool { editing?.poll != nil }
    private var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var filledOptions: [String] {
        pollOptions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private var uploading: Bool { pending.contains(where: { !$0.failed }) }
    private var hasFailedUpload: Bool { pending.contains(where: { $0.failed }) }

    /// Есть что терять при закрытии: для новой записи — любой ввод, для правки — изменения.
    private var isDirty: Bool {
        if let e = editing {
            let ids = photos.map { $0.id }
            let oldIds = e.photos.map { $0.id }
            let oldText = e.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedText != oldText || ids != oldIds { return true }
            return topic != e.topic && !topic.isEmpty && !isPollPost
        }
        return !trimmedText.isEmpty || !photos.isEmpty || !pending.isEmpty || !filledOptions.isEmpty
    }

    private var canSubmit: Bool {
        if busy || uploading || hasFailedUpload || trimmedText.isEmpty { return false }
        if pollOn && !isEdit && filledOptions.count < 2 { return false }
        if !pollOn && !isPollPost && topic.isEmpty { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: YMSpace.lg) {
                    if !isPollPost && !pollOn { topicBlock }
                    textBlock
                    if !isEdit { pollBlock }
                    if !isPollPost && !pollOn { placeBlock }
                    if !pollOn || isEdit { photosBlock }
                    if let e = error {
                        Text(e).font(YMFont.callout).foregroundStyle(YMColor.statusCancel)
                    }
                    if let h = draftHint {
                        Text(h).font(YMFont.callout).foregroundStyle(YMColor.muted)
                    }
                    if hasFailedUpload {
                        Text("Не все фото загрузились: нажмите на фото со стрелкой, чтобы повторить, или уберите его")
                            .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    }
                    Text("Ссылки и адреса сайтов в записях запрещены. Записи проверяются перед публикацией.")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                .padding(YMSpace.xl)
            }
            .background(YMColor.bg.ignoresSafeArea())
            .safeAreaInset(edge: .bottom) {
                Button { submit() } label: { Text(busy ? "Отправляем…" : (isEdit ? "Сохранить" : "Опубликовать")) }
                    .buttonStyle(YMPrimaryButtonStyle())
                    .disabled(!canSubmit)
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.vertical, YMSpace.md)
                    .background(YMColor.bg)
            }
            .navigationTitle(isEdit ? "Изменить запись" : "Новая запись")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Закрыть") { closeTapped() }.disabled(busy)
                }
            }
            .interactiveDismissDisabled(isDirty || busy)
            .confirmationDialog("Отменить запись?", isPresented: $askClose, titleVisibility: .visible) {
                if !isEdit {
                    Button("Сохранить черновик") { saveDraftAndClose() }
                    Button("Удалить черновик", role: .destructive) { discardAndClose() }
                } else {
                    Button("Отменить изменения", role: .destructive) { discardAndClose() }
                }
                Button("Продолжить писать", role: .cancel) {}
            }
            .onAppear { prepare() }
            .onDisappear { draftTask?.cancel(); saveDraftIfNeeded() }
            .onChange(of: scenePhase) { p in
                // Свернули приложение: система может его выгрузить, onDisappear тогда не придёт.
                if p != .active { saveDraftIfNeeded() }
            }
            .onChange(of: draftStamp) { _ in scheduleDraftSave() }
            .onChange(of: locator.stamp) { _ in onDeviceLocated() }
            .navigationDestination(isPresented: $showPicker) {
                CityPlacePickerView(initial: currentPlace, onDone: { la, lo in setPlace(la, lo) })
            }
            .onChange(of: picked) { items in
                if items.isEmpty { return }
                addPhotos(items)
            }
        }
    }

    /// Черновик пишем только тому, кто его начал: после 401 и входа другого человека форма
    /// ещё может жить, и её onDisappear вернул бы на диск чужой текст/фото/место.
    private var draftWritable: Bool {
        Session.shared.isLoggedIn && Session.shared.accountEpoch == startEpoch
    }

    private func prepare() {
        if started { return }
        started = true
        startEpoch = Session.shared.accountEpoch
        ownerUid = UserDefaults.standard.integer(forKey: AuthLastUser.key)
        if let p = editing {
            topic = p.topic
            text = p.text
            photos = p.photos
            if let pl = p.place {
                placeLat = pl.lat
                placeLng = pl.lng
                placeLabel = pl.label ?? ""
            }
        } else {
            restoreDraft()
            if topic.isEmpty, let first = topics.first { topic = first.code }
        }
    }

    // MARK: Закрытие и черновик

    private func closeTapped() {
        if busy { return }   // идёт отправка: закрывать нельзя
        if isDirty { askClose = true } else { actions.sheet = nil }
    }

    private func saveDraftAndClose() {
        if busy { return }
        finished = false
        actions.sheet = nil
    }

    private func discardAndClose() {
        if busy { return }
        finished = true   // черновик не сохраняем
        CityComposeDraftStore.clear()
        actions.sheet = nil
    }

    /// Всё, что попадает в черновик: по изменению через паузу пишем на диск (не только при закрытии).
    private var draftStamp: String {
        let place = "\(placeLat ?? 0),\(placeLng ?? 0),\(placeLabel)"
        let opts = pollOptions.joined(separator: "\u{1}")
        return "\(topic)|\(text)|\(photos.count)|\(pollOn)|\(opts)|\(place)"
    }

    private func scheduleDraftSave() {
        if isEdit || finished || !draftWritable { return }
        draftTask?.cancel()
        let t: Task<Void, Never> = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }
            saveDraftIfNeeded()
        }
        draftTask = t
    }

    /// Черновик живёт в Application Support (не в кэше): смена города его не стирает, выход из аккаунта — стирает.
    private func saveDraftIfNeeded() {
        if isEdit || finished || busy || !draftWritable { return }
        if !isDirty {
            CityComposeDraftStore.clear()
            return
        }
        var photoList: [[String: Any]] = []
        for p in photos {
            var d: [String: Any] = ["id": p.id]
            if let v = p.thumb { d["thumb"] = v }
            if let v = p.card { d["card"] = v }
            if let v = p.full { d["full"] = v }
            if let t = photoTimes[p.id] { d["uploaded_at"] = t }
            photoList.append(d)
        }
        var obj: [String: Any] = [
            "topic": topic, "text": text, "photos": photoList,
            "poll_on": pollOn, "poll_options": pollOptions, "poll_days": pollDays,
        ]
        if ownerUid > 0 { obj["uid"] = ownerUid }
        if let la = placeLat, let lo = placeLng {
            obj["lat"] = la
            obj["lng"] = lo
            obj["label"] = placeLabel
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            CityComposeDraftStore.save(data)
        }
    }

    private func restoreDraft() {
        // Старый черновик (из кэша раздела) подхватываем один раз.
        let raw: Data? = CityComposeDraftStore.read()
            ?? OfflineCache.shared.readKeyed(key: CityComposeView.draftKey)?.data
        guard let bytes = raw,
              let d = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { return }
        // Черновик другого аккаунта не поднимаем (старый формат без uid — как раньше).
        let draftUid = CityJSON.int(d["uid"])
        if draftUid > 0 && ownerUid > 0 && draftUid != ownerUid { return }
        let code = CityJSON.str(d["topic"])
        if topics.contains(where: { $0.code == code }) { topic = code }
        text = CityJSON.str(d["text"])
        // Старый формат без uploaded_at читаем как раньше (возраст неизвестен); свежие и «без метки» оставляем.
        let now = Date().timeIntervalSince1970
        var kept: [FeedPhoto] = []
        var dropped = 0
        for raw in CityJSON.array(d["photos"]) {
            let ph = FeedPhoto(json: raw)
            if ph.id <= 0 { continue }
            if let ts = CityJSON.double(raw["uploaded_at"]) {
                if now - ts > CityComposeView.photoMaxAge {
                    dropped += 1
                    let oldId = ph.id
                    Task { await CityAPI.deletePhoto(oldId) }   // П-91: старое фото черновика убираем и на сервере
                    continue
                }
                photoTimes[ph.id] = ts
            }
            kept.append(ph)
        }
        photos = kept
        if dropped > 0 { draftHint = "Фото из черновика устарели — добавьте заново" }
        pollOn = CityJSON.bool(d["poll_on"])
        if let list = d["poll_options"] as? [String], list.count >= 2 { pollOptions = Array(list.prefix(6)) }
        let days = CityJSON.int(d["poll_days"])
        if CityComposeView.dayChoices.contains(days) { pollDays = days }
        if let la = CityJSON.double(d["lat"]), let lo = CityJSON.double(d["lng"]) {
            placeLat = la
            placeLng = lo
            placeLabel = CityJSON.str(d["label"])
        }
    }

    // MARK: Место на карте (А5457)

    private var currentPlace: FeedPlace? {
        guard let la = placeLat, let lo = placeLng else { return nil }
        return FeedPlace(lat: la, lng: lo, label: placeLabel)
    }

    private var placeHintNeeded: Bool {
        topic == "lost" || topic == "found" || topic == "event"
    }

    private var labelBinding: Binding<String> {
        Binding(
            get: { placeLabel },
            set: { v in
                placeLabel = YMScalarCut.cut(v, 80)   // сервер считает кодовые точки (mb_strlen)
                placeTouched = true
            }
        )
    }

    private var placeBlock: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Место").font(YMFont.subhead).foregroundStyle(YMColor.text)
            if placeLat != nil {
                Label("Место выбрано", systemImage: "mappin.circle.fill")
                    .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                TextField("Подпись места", text: labelBinding)
                    .font(YMFont.body)
                    .padding(12)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                HStack(spacing: YMSpace.lg) {
                    Button { pickPlace() } label: {
                        Text("Изменить место").font(YMFont.subhead).foregroundStyle(YMColor.accent)
                    }
                    Button { clearPlace() } label: {
                        Text("Убрать место").font(YMFont.subhead).foregroundStyle(YMColor.statusCancel)
                    }
                }
            } else {
                Button { pickPlace() } label: {
                    Text(features.current.cityMap ? "📍 Указать место" : "📍 Указать: где я сейчас")
                        .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                }
                if placeHintNeeded {
                    Text("Укажите место — так быстрее найдут")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                if locator.denied {
                    Text("Нет доступа к геолокации. Разрешите её в Настройках")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
        }
    }

    private func pickPlace() {
        if features.current.cityMap {
            showPicker = true
        } else {
            awaitingLocation = true
            locator.request()
        }
    }

    private func onDeviceLocated() {
        guard awaitingLocation, let la = locator.lat, let lo = locator.lng else { return }
        awaitingLocation = false
        setPlace(la, lo)
    }

    private func setPlace(_ la: Double, _ lo: Double) {
        placeLat = la
        placeLng = lo
        placeTouched = true
    }

    private func clearPlace() {
        placeLat = nil
        placeLng = nil
        placeLabel = ""
        placeTouched = true
    }

    private func placeChange() -> FeedPlaceChange {
        if let la = placeLat, let lo = placeLng {
            if isEdit && !placeTouched { return .unchanged }
            return .set(lat: la, lng: lo, label: placeLabel)
        }
        if isEdit && placeTouched && editing?.place != nil { return .clear }
        return .unchanged
    }

    // MARK: Блоки

    private var topicBlock: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Тема").font(YMFont.subhead).foregroundStyle(YMColor.text)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(topics) { t in
                        Button { topic = t.code; Haptics.selection() } label: {
                            Text(t.label)
                                .font(YMFont.subhead)
                                .foregroundStyle(topic == t.code ? YMPalette.goldInk : YMColor.text)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(topic == t.code ? YMUi.accentFill : YMColor.surface, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var textBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pollOn || isPollPost ? "Вопрос" : "Текст").font(YMFont.subhead).foregroundStyle(YMColor.text)
            TextEditor(text: $text)
                .font(YMFont.body)
                .frame(minHeight: 140)
                .padding(8)
                .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                .onChange(of: text) { v in
                    if v.unicodeScalars.count > 2000 { text = YMScalarCut.cut(v, 2000) }
                }
            HStack {
                Spacer(minLength: 0)
                Text("\(text.unicodeScalars.count)/2000").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
        }
    }

    private var pollBlock: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Toggle("Опрос «Голос города»", isOn: $pollOn)
            if pollOn {
                ForEach(0..<pollOptions.count, id: \.self) { i in
                    HStack(spacing: 8) {
                        TextField("Вариант \(i + 1)", text: optionBinding(i))
                            .font(YMFont.body)
                            .padding(12)
                            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                        if pollOptions.count > 2 {
                            Button { removeOption(i) } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(YMColor.muted)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Убрать вариант")
                        }
                    }
                }
                if pollOptions.count < 6 {
                    Button { pollOptions.append("") } label: {
                        Label("Добавить вариант", systemImage: "plus.circle")
                            .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                    }
                }
                Picker("Срок опроса", selection: $pollDays) {
                    ForEach(CityComposeView.dayChoices, id: \.self) { d in
                        Text(dayLabel(d)).tag(d)
                    }
                }
                .pickerStyle(.menu)
            }
        }
    }

    private func dayLabel(_ d: Int) -> String {
        let w = Money.ruPlural(d, "день", "дня", "дней")
        return "\(d) \(w)"
    }

    private func optionBinding(_ i: Int) -> Binding<String> {
        Binding(
            get: { i < pollOptions.count ? pollOptions[i] : "" },
            set: { v in
                if i < pollOptions.count { pollOptions[i] = YMScalarCut.cut(v, 100) }
            }
        )
    }

    private func removeOption(_ i: Int) {
        if i < pollOptions.count && pollOptions.count > 2 { pollOptions.remove(at: i) }
    }

    private var photosBlock: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Фото").font(YMFont.subhead).foregroundStyle(YMColor.text)
            if !photos.isEmpty || !pending.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(photos) { p in photoThumb(p) }
                        ForEach(pending) { u in pendingThumb(u) }
                    }
                    .padding(.top, 8)
                }
            }
            if photos.count + pending.count < CityComposeView.maxPhotos {
                PhotosPicker(selection: $picked,
                             maxSelectionCount: CityComposeView.maxPhotos - photos.count - pending.count,
                             matching: .images) {
                    Label("Добавить фото", systemImage: "camera")
                        .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                }
            }
            Text("До 5 фотографий. Видео добавить нельзя.")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
    }

    private func photoThumb(_ p: FeedPhoto) -> some View {
        ZStack(alignment: .topTrailing) {
            CachedAsyncImage(url: API.imageURL(p.thumb ?? p.card ?? p.full), maxPixel: 300) { phase in
                if let img = phase.image {
                    img.resizable().scaledToFill()
                } else {
                    YMUi.photoBg
                }
            }
            .frame(width: 84, height: 84)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Button { removePhoto(p.id) } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.white, Color.black.opacity(0.6))
                    .frame(width: 44, height: 44)   // зона касания 44×44, значок прежнего размера
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: 14, y: -8)
            .accessibilityLabel("Убрать фото")
        }
    }

    private func removePhoto(_ id: Int) {
        photos.removeAll { $0.id == id }
        // П-91: убранное новое фото удаляем на сервере (освобождает дневной лимит). При правке записи
        // фото, уже прикреплённые к ней, не трогаем: у них нет метки загрузки в этой сессии.
        if !isEdit || photoTimes[id] != nil {
            photoTimes[id] = nil
            Task { await CityAPI.deletePhoto(id) }
        }
    }

    /// client_id для этой публикации: пока текст, тема, фото и опрос те же — прежний (повтор не плодит дубль).
    private func clientIdFor(_ fingerprint: String) -> String {
        if attemptId.isEmpty || attemptFp != fingerprint {
            attemptId = UUID().uuidString
            attemptFp = fingerprint
        }
        return attemptId
    }

    // MARK: Фото

    private func pendingThumb(_ u: CityFeedPendingPhoto) -> some View {
        ZStack(alignment: .topTrailing) {
            Button { retryUpload(u.id) } label: {
                ZStack {
                    YMUi.photoBg
                    if u.failed {
                        VStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                            Text("Повторить").font(YMFont.caption2)
                        }
                        .foregroundStyle(YMColor.statusCancel)
                    } else {
                        ProgressView()
                    }
                }
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(!u.failed)
            Button { pending.removeAll { $0.id == u.id } } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.white, Color.black.opacity(0.6))
                    .frame(width: 44, height: 44)   // зона касания 44×44, значок прежнего размера
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: 14, y: -8)
            .accessibilityLabel("Убрать фото")
        }
    }

    // MARK: Фото

    /// Каждое фото получает свою заглушку и грузится само (до 3 одновременно); неудача одного не прерывает остальные.
    private func addPhotos(_ items: [PhotosPickerItem]) {
        picked = []
        error = nil
        Task { await readPicked(items) }
    }

    private func readPicked(_ items: [PhotosPickerItem]) async {
        var unreadable = 0
        for item in items {
            if photos.count + pending.count >= CityComposeView.maxPhotos { break }
            guard let raw = try? await item.loadTransferable(type: Data.self) else { unreadable += 1; continue }
            // Круг У: не удалось сжать — пережимаем сильнее; исходник шлём, только если он не больше 8 МБ (предел сервера), иначе отказ.
            let prepared: Data? = await Task.detached(priority: .userInitiated) {
                if let d = ImageUpload.jpeg(from: raw) { return d }
                if let d = ImageUpload.jpeg(from: raw, maxSide: 1280, quality: 0.6) { return d }
                return raw.count <= 8 * 1024 * 1024 ? raw : nil
            }.value
            guard let data = prepared else { unreadable += 1; continue }
            let u = CityFeedPendingPhoto(data: data)
            pending.append(u)
            startUpload(u.id)
        }
        if unreadable > 0 && error == nil { error = "Не удалось подготовить фото: \(unreadable). Выберите другое" }
    }

    private func retryUpload(_ id: UUID) {
        guard let i = pending.firstIndex(where: { $0.id == id }), pending[i].failed else { return }
        pending[i].failed = false
        error = nil
        startUpload(id)
    }

    private func startUpload(_ id: UUID) {
        Task { await uploadOne(id) }
    }

    private func uploadOne(_ id: UUID) async {
        while uploadsRunning >= 3 { try? await Task.sleep(nanoseconds: 200_000_000) }
        guard let u = pending.first(where: { $0.id == id }) else { return }   // убрали, пока ждал очередь
        uploadsRunning += 1
        do {
            let ph = try await CityAPI.uploadPhoto(jpeg: u.data)
            // Если фото убрали во время загрузки — на сервере оно осталось, но к записи не привязываем.
            if pending.contains(where: { $0.id == id }) {
                pending.removeAll { $0.id == id }
                if photos.count < CityComposeView.maxPhotos {
                    photos.append(ph)
                    photoTimes[ph.id] = Date().timeIntervalSince1970
                }
            }
        } catch {
            if let i = pending.firstIndex(where: { $0.id == id }) { pending[i].failed = true }
            if let c = error as? CityError, c.needsLogin {
                actions.sheet = .login
            } else if handleRulesNotAccepted(error) {
                // Лист правил открыт; фото в списке помечено «Повторить».
            } else {
                self.error = CityAPI.message(error)
            }
        }
        uploadsRunning -= 1
    }

    /// 403 rules_not_accepted: вместо красного текста открываем лист правил; черновик сохранится
    /// при закрытии формы, после принятия форма откроется снова. Для правки — обычное сообщение.
    private func handleRulesNotAccepted(_ error: Error) -> Bool {
        guard !isEdit, let c = error as? CityError, c.isRulesNotAccepted else { return false }
        let a = actions
        a.handle(error, retry: { a.sheet = .compose(nil) })
        return true
    }

    // MARK: Отправка

    private func submit() {
        guard canSubmit else { return }
        busy = true
        error = nil
        let ids = photos.map { $0.id }
        let body = trimmedText
        let chosenTopic = pollOn ? "poll" : topic
        let opts = filledOptions
        let days = pollDays
        let editTarget = editing
        let usePoll = pollOn && !isEdit
        let placeArg: FeedPlaceChange = usePoll ? .unchanged : placeChange()
        let startedAt = Date()
        let fp = "\(body)|\(chosenTopic)|\(ids)|\(usePoll ? opts.joined(separator: "¦") : "")|\(days)|\(placeArgKey(placeArg))"
        let cid = clientIdFor(fp)
        Task {
            do {
                let saved: FeedPost
                if let e = editTarget {
                    saved = try await CityAPI.editPost(id: e.id, text: body, topic: chosenTopic.isEmpty ? e.topic : chosenTopic, photoIds: ids, place: placeArg)
                } else {
                    let poll: (options: [String], days: Int)? = usePoll ? (options: opts, days: days) : nil
                    saved = try await CityAPI.createPost(text: body, topic: chosenTopic, cityId: Session.shared.cityId,
                                                         photoIds: usePoll ? [] : ids, poll: poll, place: placeArg, clientId: cid)
                }
                finishSaved(saved)
            } catch {
                if let c = error as? CityError, c.needsLogin {
                    actions.sheet = .login
                } else if handleRulesNotAccepted(error) {
                    // Лист правил открыт; после принятия форма откроется снова с черновиком.
                } else if let saved = await recoverPublished(error, text: body, since: startedAt, isNew: editTarget == nil) {
                    // Ответ потерялся, а запись на сервере уже есть — это успех, а не повод публиковать второй раз.
                    finishSaved(saved)
                } else if let c = error as? CityError, c.status == 422, c.message.contains("Фотограф") {
                    dropStalePhotos()
                } else {
                    self.error = CityAPI.message(error)
                }
            }
            busy = false
        }
    }

    private func placeArgKey(_ p: FeedPlaceChange) -> String {
        switch p {
        case .unchanged: return "u"
        case .clear: return "c"
        case .set(let lat, let lng, let label): return "s\(lat),\(lng),\(label)"
        }
    }

    private func finishSaved(_ saved: FeedPost) {
        attemptId = ""
        attemptFp = ""
        finished = true
        draftTask?.cancel()
        CityComposeDraftStore.clear()
        actions.onPostSaved?(saved)
        actions.sheet = nil
        if saved.status == "pending" {
            actions.toast = "Запись отправлена на проверку. Она появится в ленте после проверки"
        }
        Haptics.success()
    }

    /// После обрыва, таймаута, 429, 5xx или 422 про фото: запись могла дойти до сервера (заявка П-91: client_id
    /// пока нет). Смотрим свои последние записи — такой же текст, созданный после начала отправки, считаем успехом.
    private func recoverPublished(_ error: Error, text: String, since: Date, isNew: Bool) async -> FeedPost? {
        guard isNew else { return nil }
        let st = (error as? CityError)?.status ?? 0
        let ambiguous = st == 0 || st == 429 || st >= 500 || (st == 422 && ((error as? CityError)?.message.contains("Фотограф") ?? false))
        guard ambiguous, Session.shared.isLoggedIn else { return nil }
        guard let page = try? await CityAPI.myPosts(cursor: nil) else { return nil }
        for p in page.items {
            guard p.text.trimmingCharacters(in: .whitespacesAndNewlines) == text,
                  let d = CityJSON.date(p.createdAt) else { continue }
            if d.timeIntervalSince(since) > -60 && Date().timeIntervalSince(d) < 900 { return p }
        }
        return nil
    }

    /// 422 «фото»: сервер удалил неприкреплённые фото старше суток. Убираем только устаревшие (из черновика);
    /// загруженные в этой сессии не трогаем — после обрыва сети они на сервере целы.
    private func dropStalePhotos() {
        let now = Date().timeIntervalSince1970
        let fresh = photos.filter { p in
            if let t = photoTimes[p.id] { return now - t <= CityComposeView.photoMaxAge }
            return false
        }
        if fresh.count == photos.count {
            self.error = "Не удалось опубликовать с фото. Проверьте соединение и попробуйте ещё раз"
            return
        }
        let keepIds = Set(fresh.map { $0.id })
        for old in photos where !keepIds.contains(old.id) {
            let oldId = old.id
            Task { await CityAPI.deletePhoto(oldId) }   // П-91: ответ 404/409 игнорируется
        }
        photos = fresh
        photoTimes = photoTimes.filter { keepIds.contains($0.key) }
        draftHint = "Фото из черновика устарели — добавьте заново"
        self.error = "Фотографии больше не хранятся на сервере. Добавьте их заново и опубликуйте"
    }
}
