//
//  AdDetailView.swift — карточка объявления
//
//  Телефон показывается ПО НАЖАТИЮ (POST api/v1/ads/{id}/contact): владелец
//  видит реальное число обращений, а номер не достаётся тем, кто просто листал.
//  Если владелец спрятал номер, в карточке его нет вовсе — только кнопка.
//

import SwiftUI

private let adReportReasons: [(String, String)] = [
    ("fraud", "Мошенничество"),
    ("prohibited", "Запрещённый товар"),
    ("spam", "Спам или реклама"),
    ("wrong_category", "Не та категория"),
    ("sold", "Уже продано"),
    ("other", "Другое"),
]

/// Номер объявления: сервер хранит цифры с ведущей 7 («79991234567»).
enum AdPhoneFmt {
    private static func digits(_ raw: String) -> String { raw.filter { $0.isNumber } }

    /// «+7 999 123-45-67» для 11 цифр с 7/8 в начале; иначе номер как есть.
    static func pretty(_ raw: String) -> String {
        var d = digits(raw)
        if d.count == 11, d.hasPrefix("8") { d = "7" + d.dropFirst() }
        guard d.count == 11, d.hasPrefix("7") else { return raw }
        let a = Array(d)
        let code = String(a[1...3]), p1 = String(a[4...6]), p2 = String(a[7...8]), p3 = String(a[9...10])
        return "+7 \(code) \(p1)-\(p2)-\(p3)"
    }

    /// Адрес для набора: `tel:+7…` (без «+» часть операторов «7…» не набирает).
    static func dialURL(_ raw: String) -> URL? {
        var d = digits(raw)
        if d.count == 11, d.hasPrefix("8") { d = "7" + d.dropFirst() }
        guard !d.isEmpty else { return nil }
        let plus = (d.count == 11 && d.hasPrefix("7")) || raw.contains("+") ? "+" : ""
        return URL(string: "tel:" + plus + d)
    }
}

@MainActor
final class AdDetailViewModel: ObservableObject {
    @Published var ad: AdDetail?
    @Published var loading = true
    @Published var error: String?
    @Published var phone: String?
    @Published var favorite = false
    @Published var toast: String?
    /// Круг И: сервер ответил phone_hidden — вместо номера «Написать автору».
    @Published var phoneHidden = false
    @Published var chatBusy = false

    /// Круг И: открыть (создать) диалог с автором. nil — ошибка (текст в toast).
    func openChat(_ id: Int) async -> AdThread? {
        guard !chatBusy else { return nil }
        chatBusy = true
        defer { chatBusy = false }
        do {
            return try await AdChatAPI.openThread(adId: id)
        } catch is CancellationError {
            return nil
        } catch {
            toast = AdChatAPI.message(error)
            return nil
        }
    }

    /// Поколение избранного: ответ загрузки, ушедшей до переключения сердечка, его не затирает.
    private var favGen = 0
    /// Объявление, для которого уже показан телефон: повторное появление экрана его не прячет.
    private var phoneAdId: Int?

    func load(_ id: Int) async {
        let myFav = favGen
        do {
            let r = try await API.shared.ad(id)
            ad = r.ad
            if myFav == favGen && !favBusy { favorite = r.ad?.favorite ?? false }
            if !(phone != nil && phoneAdId == id) {
                phone = r.ad?.contactPhone?.isEmpty == false ? r.ad?.contactPhone : nil
                phoneAdId = phone != nil ? id : nil
            }
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "Объявление не найдено"
        }
        loading = false
    }

    /// Запросы в полёте. Двойной тап «Показать телефон» засчитывал владельцу два
    /// обращения (сервер считает каждое), а двойной тап сердечка переключал
    /// избранное туда и обратно — в итоге ничего не менялось.
    private var phoneBusy = false
    private var favBusy = false

    func showPhone(_ id: Int) async {
        guard !phoneBusy else { return }
        phoneBusy = true
        defer { phoneBusy = false }
        // Причина отказа словами (нет связи, лимит 429, объявление снято): раньше
        // любой сбой показывался как «Телефон недоступен», и человек не повторял.
        do {
            let r = try await API.shared.adContact(id)
            if let p = r.phone, !p.isEmpty { phone = p; phoneAdId = id }
            else if r.phoneHidden == true {
                phoneHidden = true
                // Чат сейчас выключен: «Написать автору» не появится — говорим, почему номера нет.
                if !AdChatFeature.shared.available {
                    toast = "Автор скрыл телефон — связь через чат пока недоступна"
                }
            }
            else { toast = "Телефон недоступен" }
        } catch is CancellationError {
        } catch {
            toast = (error as? LocalizedError)?.errorDescription ?? "Телефон недоступен"
        }
    }

    func toggleFavorite(_ id: Int) async {
        guard !favBusy else { return }
        favBusy = true
        favGen &+= 1
        defer { favBusy = false }
        // Текст сервера/сети вместо одного общего «Не удалось…».
        do {
            let r = try await API.shared.adFavorite(id)
            favGen &+= 1
            favorite = r.favorite ?? favorite
        } catch is CancellationError {
        } catch {
            toast = (error as? LocalizedError)?.errorDescription ?? "Не удалось изменить избранное"
        }
    }

    func report(_ id: Int, reason: String, comment: String = "") async {
        // Комментарий к жалобе необязателен (сервер принимает до 500 знаков).
        let c = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        let sent: String? = c.isEmpty ? nil : String(c.prefix(500))
        do { try await API.shared.adReport(id, reason: reason, comment: sent); toast = "Жалоба отправлена, спасибо" }
        // Текст сервера («Вы уже жаловались…», лимит, сессия) вместо одного общего.
        catch { toast = (error as? LocalizedError)?.errorDescription ?? "Не удалось отправить жалобу" }
    }
}

struct AdDetailView: View {
    let adId: Int
    @StateObject private var vm = AdDetailViewModel()
    @State private var bigPhoto: String?
    @State private var showReport = false
    @State private var reason = adReportReasons[0].0
    /// Выбранная причина жалобы ждёт необязательного комментария (alert с полем).
    @State private var reportReason: String?
    @State private var reportComment = ""
    @Environment(\.openURL) private var openURL
    /// Телефон, избранное и жалоба требуют входа (сервер отвечает 401). Гость
    /// раньше видел «Телефон недоступен» / «Не удалось…» и не знал, что надо войти.
    @State private var showAuth = false
    @State private var chatThread: AdThread?
    @State private var showChat = false
    @ObservedObject private var chatFeature = AdChatFeature.shared
    private func needsAuth() -> Bool {
        if Session.shared.isLoggedIn { return false }
        showAuth = true
        return true
    }

    var body: some View {
        Group {
            if vm.loading {
                AdsSkeletonView()
            } else if let a = vm.ad {
                content(a)
            } else {
                ErrorRetryView(message: vm.error ?? "Объявление не найдено") {
                    Task { vm.loading = true; await vm.load(adId) }
                }
            }
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Объявление")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load(adId) }
        .overlay(alignment: .bottom) {
            if let t = vm.toast {
                Text(t)
                    .font(YMFont.caption).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(YMColor.text.opacity(0.9), in: Capsule())
                    .padding(.bottom, YMSpace.lg)
                    // Свой таймер у каждого сообщения: таймер прежнего тоста гасил новый раньше срока.
                    .task(id: t) {
                        try? await Task.sleep(nanoseconds: toastNanos(t))
                        if !Task.isCancelled { vm.toast = nil }
                    }
            }
        }
        // На уровне body, а не на кнопке: переписка не вылетает, если условие показа кнопки поменялось.
        .navigationDestination(isPresented: $showChat) {
            if let t = chatThread { AdChatRoomView(threadId: t.id, initial: t) }
        }
        .sheet(isPresented: $showAuth) {
            NavigationStack {
                // После входа перечитываем объявление: у гостя «В избранном»
                // всегда false, и первое нажатие сердечка снимало уже избранное.
                AuthView(onAuthed: { showAuth = false; Task { await vm.load(adId) } })
            }
            .environmentObject(Session.shared)
        }
        .confirmationDialog("Пожаловаться", isPresented: $showReport, titleVisibility: .visible) {
            ForEach(adReportReasons, id: \.0) { value, label in
                Button(label) { reportReason = value; reportComment = "" }
            }
            Button("Отмена", role: .cancel) {}
        }
        .alert("Что не так?", isPresented: Binding(
            get: { reportReason != nil }, set: { if !$0 { reportReason = nil } }
        )) {
            TextField("Пояснение (по желанию)", text: $reportComment)
            // Причина захвачена при построении alert: SwiftUI обнуляет reportReason раньше действия кнопки.
            if let r = reportReason {
                Button("Отправить") { sendReport(r) }
            }
            Button("Отмена", role: .cancel) { reportReason = nil }
        } message: {
            Text("Коротко опишите причину жалобы — так модератор разберётся быстрее.")
        }
    }

    /// Круг И: «Написать автору» вместо «Показать телефон», когда автор скрыл номер
    /// (phone_hidden в карточке или в ответе contact). Чат выключен сервером (503) — кнопки нет.
    private func adChatShown(_ a: AdDetail) -> Bool {
        (a.phoneHidden == true || vm.phoneHidden) && vm.phone == nil && chatFeature.available
    }

    private var writeAuthorButton: some View {
        Button {
            if needsAuth() { return }
            Task { @MainActor in
                if let t = await vm.openChat(adId) { chatThread = t; showChat = true }
            }
        } label: {
            Label("Написать автору", systemImage: "bubble.left.fill")
                .font(YMFont.headline).foregroundStyle(YMColor.onAccent)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(YMColor.accent, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
        }
        .disabled(vm.chatBusy)
    }

    private func sendReport(_ r: String) {
        let c = reportComment
        reportReason = nil
        Task { await vm.report(adId, reason: r, comment: c) }
    }

    private func content(_ a: AdDetail) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: YMSpace.md) {
                if (a.status ?? "active") != "active" {
                    Text("Это объявление сейчас не показывается в общей ленте.")
                        .font(YMFont.callout).foregroundStyle(YMColor.muted)
                        .padding(YMSpace.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
                }

                if a.frozen == true {
                    Text(AdFrozenText.line(daysLeft: a.frozenDaysLeft))
                        .font(YMFont.callout).foregroundStyle(YMColor.statusPending)
                        .padding(YMSpace.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
                }

                let photos = a.photos ?? []
                ZStack {
                    Rectangle().fill(YMColor.surface2)
                    let shown = bigPhoto ?? photos.first?.full ?? photos.first?.card
                    if let u = API.imageURL(shown) {
                        CachedAsyncImage(url: u, maxPixel: ImagePipeline.screenMaxPixel) { phase in
                            if let img = phase.image { img.resizable().aspectRatio(contentMode: .fit) }
                            // П-19.2: файла нет (404) — заглушка, а не вечная крутилка.
                            else if case .failure = phase {
                                Image(systemName: "photo").font(.system(size: 44)).foregroundStyle(YMColor.muted)
                            }
                            else { ProgressView() }
                        }
                    } else {
                        Image(systemName: "photo").font(.system(size: 44)).foregroundStyle(YMColor.muted)
                    }
                }
                .frame(height: 280)
                .clipShape(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))

                if photos.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: YMSpace.sm) {
                            ForEach(photos) { p in
                                if let u = API.imageURL(p.thumb ?? p.card) {
                                    CachedAsyncImage(url: u, maxPixel: 200) { phase in
                                        if let img = phase.image { img.resizable().aspectRatio(contentMode: .fill) }
                                        else { Rectangle().fill(YMColor.surface2) }
                                    }
                                    .frame(width: 64, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: YMRadius.chip, style: .continuous))
                                    .onTapGesture { bigPhoto = p.full ?? p.card }
                                }
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(a.priceText ?? "").font(YMFont.largeTitle).foregroundStyle(YMColor.text)
                    Text(a.title ?? "").font(YMFont.title3).foregroundStyle(YMColor.text)
                    Text([
                        // Склонение: «1 просмотр», «3 просмотра» — раньше всегда «просмотров».
                        a.categoryName, a.city, LodgingDate.plural(a.viewsCount ?? 0, "просмотр", "просмотра", "просмотров"),
                    ].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }

                if a.isMine != true, adChatShown(a) {
                    writeAuthorButton
                } else if let p = vm.phone {
                    Button {
                        if let u = AdPhoneFmt.dialURL(p) { openURL(u) }
                    } label: {
                        Label("Позвонить: \(AdPhoneFmt.pretty(p))", systemImage: "phone.fill")
                            .font(YMFont.headline).foregroundStyle(YMColor.onAccent)
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                            .background(YMColor.accent, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                    }
                } else {
                    Button {
                        if needsAuth() { return }
                        Task { await vm.showPhone(adId) }
                    } label: {
                        Label("Показать телефон", systemImage: "phone.fill")
                            .font(YMFont.headline).foregroundStyle(YMColor.onAccent)
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                            .background(YMColor.accent, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                    }
                }

                HStack(spacing: YMSpace.md) {
                    Button {
                        if needsAuth() { return }
                        Task { await vm.toggleFavorite(adId) }
                    } label: {
                        Label(vm.favorite ? "В избранном" : "В избранное",
                              systemImage: vm.favorite ? "heart.fill" : "heart")
                            .font(YMFont.callout).foregroundStyle(YMColor.accent)
                    }
                    // На своё объявление сервер жалобу не заводит, но отвечает
                    // «отправлено» (routes/ads.php) — человек видел ложное «спасибо».
                    if a.isMine != true {
                        Button { if !needsAuth() { showReport = true } } label: {
                            Label("Пожаловаться", systemImage: "flag")
                                .font(YMFont.callout).foregroundStyle(YMColor.muted)
                        }
                    } else {
                        // Паритет с Android: у своего объявления — переход к управлению
                        // (продлить, снять, изменить), как «Управление» в Android.
                        NavigationLink { MyAdsView() } label: {
                            Text("Управление").font(YMFont.callout).foregroundStyle(YMColor.accent)
                        }
                    }
                    Spacer()
                }

                if let cond = a.conditionNew {
                    Text("Состояние: \(cond ? "новое" : "б/у")").font(YMFont.body).foregroundStyle(YMColor.text)
                }
                if let addr = a.address, !addr.isEmpty {
                    Text("Адрес: \(addr)").font(YMFont.body).foregroundStyle(YMColor.text)
                }

                Text("Описание").font(YMFont.title3).foregroundStyle(YMColor.text).padding(.top, YMSpace.sm)
                Text(a.description ?? "").font(YMFont.body).foregroundStyle(YMColor.text)

                Text("Продавец: \(a.author?.name?.isEmpty == false ? (a.author?.name ?? "") : "частное лицо")")
                    .font(YMFont.callout).foregroundStyle(YMColor.muted)
                    .padding(.top, YMSpace.sm)
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
        }
    }
}
