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

struct CityComposeView: View {
    @ObservedObject var actions: CityActions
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
            .onDisappear { saveDraftIfNeeded() }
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

    private func prepare() {
        if started { return }
        started = true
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
        OfflineCache.shared.removeKeyed(key: CityComposeView.draftKey)
        actions.sheet = nil
    }

    /// Черновик живёт в папке OfflineCache: чистится при выходе из аккаунта и смене города, срок — 14 дней.
    private func saveDraftIfNeeded() {
        if isEdit || finished || busy { return }
        if !isDirty {
            OfflineCache.shared.removeKeyed(key: CityComposeView.draftKey)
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
        if let la = placeLat, let lo = placeLng {
            obj["lat"] = la
            obj["lng"] = lo
            obj["label"] = placeLabel
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            OfflineCache.shared.storeKeyed(data, key: CityComposeView.draftKey)
        }
    }

    private func restoreDraft() {
        guard let hit = OfflineCache.shared.readKeyed(key: CityComposeView.draftKey),
              let d = (try? JSONSerialization.jsonObject(with: hit.data)) as? [String: Any] else { return }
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
                if now - ts > CityComposeView.photoMaxAge { dropped += 1; continue }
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
                placeLabel = String(v.prefix(80))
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
                    if v.count > 2000 { text = String(v.prefix(2000)) }
                }
            HStack {
                Spacer(minLength: 0)
                Text("\(text.count)/2000").font(YMFont.caption).foregroundStyle(YMColor.muted)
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
                if i < pollOptions.count { pollOptions[i] = String(v.prefix(100)) }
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
                    .padding(.top, 6)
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
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .accessibilityLabel("Убрать фото")
        }
    }

    private func removePhoto(_ id: Int) {
        photos.removeAll { $0.id == id }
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
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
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
            let data = await Task.detached(priority: .userInitiated) { ImageUpload.jpeg(from: raw) ?? raw }.value
            let u = CityFeedPendingPhoto(data: data)
            pending.append(u)
            startUpload(u.id)
        }
        if unreadable > 0 && error == nil { error = "Не удалось открыть фото: \(unreadable). Выберите другое" }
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
            } else {
                self.error = CityAPI.message(error)
            }
        }
        uploadsRunning -= 1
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
        Task {
            do {
                let saved: FeedPost
                if let e = editTarget {
                    saved = try await CityAPI.editPost(id: e.id, text: body, topic: chosenTopic.isEmpty ? e.topic : chosenTopic, photoIds: ids, place: placeArg)
                } else {
                    let poll: (options: [String], days: Int)? = usePoll ? (options: opts, days: days) : nil
                    saved = try await CityAPI.createPost(text: body, topic: chosenTopic, cityId: Session.shared.cityId,
                                                         photoIds: usePoll ? [] : ids, poll: poll, place: placeArg)
                }
                finished = true
                OfflineCache.shared.removeKeyed(key: CityComposeView.draftKey)
                actions.onPostSaved?(saved)
                actions.sheet = nil
                if saved.status == "pending" {
                    actions.toast = "Запись отправлена на проверку. Она появится в ленте после проверки"
                }
                Haptics.success()
            } catch {
                if let c = error as? CityError, c.needsLogin {
                    actions.sheet = .login
                } else if let c = error as? CityError, c.status == 422, c.message.contains("Фотограф") {
                    // Фото удалены сервером (не прикреплены больше суток): убираем их, просим добавить заново.
                    photos = []
                    photoTimes = [:]
                    draftHint = "Фото из черновика устарели — добавьте заново"
                    self.error = "Фотографии больше не хранятся на сервере. Добавьте их заново и опубликуйте"
                } else {
                    self.error = CityAPI.message(error)
                }
            }
            busy = false
        }
    }
}
