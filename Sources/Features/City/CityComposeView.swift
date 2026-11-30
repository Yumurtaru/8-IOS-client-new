import SwiftUI
import PhotosUI

// «Мой город»: создание и правка записи (тема, текст до 2000 знаков, до 5 фото, опрос «Голос города»).
// Фото с iPhone приходят в HEIC — перед загрузкой перекодируются в JPEG (ImageUpload.jpeg, сторона ≤ 2048).

struct CityComposeView: View {
    @ObservedObject var actions: CityActions
    var editing: FeedPost? = nil

    @State private var topic = ""
    @State private var text = ""
    @State private var photos: [FeedPhoto] = []
    @State private var picked: [PhotosPickerItem] = []
    @State private var uploading = false
    @State private var pollOn = false
    @State private var pollOptions: [String] = ["", ""]
    @State private var pollDays = 3
    @State private var busy = false
    @State private var error: String?
    @State private var started = false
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

    private var canSubmit: Bool {
        if busy || uploading || trimmedText.isEmpty { return false }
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
                    Button("Закрыть") { actions.sheet = nil }
                }
            }
            .onAppear { prepare() }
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
        } else if let first = topics.first {
            topic = first.code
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
            if !photos.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(photos) { p in photoThumb(p) }
                    }
                    .padding(.top, 6)
                }
            }
            if photos.count < CityComposeView.maxPhotos {
                PhotosPicker(selection: $picked, maxSelectionCount: CityComposeView.maxPhotos - photos.count, matching: .images) {
                    Label(uploading ? "Загружаем…" : "Добавить фото", systemImage: "camera")
                        .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                }
                .disabled(uploading)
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

    private func addPhotos(_ items: [PhotosPickerItem]) {
        picked = []
        guard !uploading else { return }
        uploading = true
        error = nil
        Task {
            var unreadable = 0
            for item in items {
                if photos.count >= CityComposeView.maxPhotos { break }
                guard let raw = try? await item.loadTransferable(type: Data.self) else { unreadable += 1; continue }
                let data = await Task.detached(priority: .userInitiated) { ImageUpload.jpeg(from: raw) ?? raw }.value
                do {
                    let ph = try await CityAPI.uploadPhoto(jpeg: data)
                    photos.append(ph)
                } catch {
                    if let c = error as? CityError, c.needsLogin { actions.sheet = .login; break }
                    self.error = CityAPI.message(error)
                    break
                }
            }
            if unreadable > 0 && self.error == nil { self.error = "Не удалось открыть фото: \(unreadable). Выберите другое" }
            uploading = false
        }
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
                actions.onPostSaved?(saved)
                actions.sheet = nil
                if saved.status == "pending" {
                    actions.toast = "Запись отправлена на проверку. Она появится в ленте после проверки"
                }
                Haptics.success()
            } catch {
                if let c = error as? CityError, c.needsLogin {
                    actions.sheet = .login
                } else {
                    self.error = CityAPI.message(error)
                }
            }
            busy = false
        }
    }
}
