//
//  StoriesView.swift — «Сторис»-лента для Главной (премиум iOS-клиент Yumurta)
//
//  Горизонтальная лента кружков (Instagram-style) для вставки на Главную.
//  ВСТАВКУ на Главную делает главный процесс — здесь только сам компонент.
//
//  Сигнатура: StoriesView(cityId: Int?)   // по умолчанию берёт Session.shared.cityId
//
//  ДАННЫЕ (реальный путь, сверено по core/api_v1.php):
//    • GET api/v1/banners?city_id={id}  → [Banner]
//        поля: id, position, title, link, image_webp  (Banner.image == imageWebp)
//    Грузит сам в .task. Пусто/ошибка → НИЧЕГО не рисует (graceful, без краша).
//
//  Тап по кружку → полноэкранный просмотр (fullScreenCover):
//    прогресс-полоски, авто-продвижение 5с, тап слева/справа — назад/вперёд,
//    свайп вниз / крестик — закрыть. Уважает Reduce Motion (без авто-таймера).
//
//  Картинки — только через API.imageURL (как везде в новом клиенте).
//  Токены YM.*, light+dark. Русские строки.
//

import SwiftUI

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Лента кружков
// ─────────────────────────────────────────────────────────────────────────────

struct StoriesView: View {
    /// Город для выборки баннеров. По умолчанию — текущий город сессии.
    var cityId: Int? = Session.shared.cityId
    /// Круг У: номер обновления Главной — вырос, значит перечитать ленту (тот же город).
    var reloadTick: Int = 0
    @State private var seenTick = 0

    private struct StoriesLoadKey: Hashable { let city: Int?; let tick: Int }

    @State private var banners: [Banner] = []
    @State private var openIndex: Int?
    @State private var loaded = false
    /// Город, для которого лента уже загружена.
    @State private var loadedCity: Int?

    var body: some View {
        VStack(spacing: 0) {
            // Пусто → ничего не рисуем (без пустого места и без краша).
            if banners.isEmpty {
                // Не EmptyView: на «ничего» .task ниже не срабатывает — лента,
                // пустая на старте, так и не запрашивала баннеры. Невидимая
                // полоска нулевой высоты держит загрузку.
                Color.clear.frame(height: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: YMSpace.md) {
                        ForEach(Array(banners.enumerated()), id: \.element.id) { idx, b in
                            StoryCircle(banner: b, tone: idx) {
                                Haptics.light(); openIndex = idx
                                BannerEvents.sendClick(b.id)   // Волна 2: тап по баннеру
                            }
                            .trackBannerView(b.id)   // Волна 2: ≥ 50 % на экране ≥ 1 с — показ
                        }
                    }
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.vertical, YMSpace.sm)
                }
                // Верхний отступ — только когда лента есть: снаружи он
                // давал пустую щель над чипами при отсутствии баннеров.
                .padding(.top, 6)
            }
        }
        .task(id: StoriesLoadKey(city: cityId, tick: reloadTick)) { await load() }
        .fullScreenCover(item: Binding(
            get: { openIndex.map { StoryStart(index: $0) } },
            set: { if $0 == nil { openIndex = nil } }
        )) { start in
            StoriesPlayer(banners: banners, startIndex: start.index) { openIndex = nil }
        }
    }

    private func load() async {
        // При смене города перезагружаем; повторно на тот же город — один раз.
        // Лента живёт в LazyVStack Главной: .task срабатывал при каждом
        // появлении на экране (прокрутили вниз и обратно, вернулись из
        // заведения) — баннеры качались заново, а сбой связи стирал уже
        // показанную ленту. Теперь тот же город не перезапрашиваем, а при
        // ошибке оставляем прежнее (другой город — убираем, он не наш).
        let city = cityId
        // Круг У: «потянуть» / возврат из фона > 10 мин на Главной меняют reloadTick — перечитываем.
        let tick = reloadTick
        let force = seenTick != tick
        await MainActor.run { seenTick = tick }
        if loaded && loadedCity == city && !force { return }
        // Круг У: другой город — истории прежнего скрываем сразу, до ответа.
        if loadedCity != city { await MainActor.run { banners = [] } }
        var query: [String: String] = [:]
        if let c = city, c > 0 { query["city_id"] = String(c) }
        do {
            let result: [Banner] = try await API.shared.list("api/v1/banners", query: query)
            await MainActor.run { banners = result; loaded = true; loadedCity = city }
        } catch {
            await MainActor.run { if loadedCity != city { banners = [] } }
        }
    }
}

/// Обёртка индекса для item-based fullScreenCover.
private struct StoryStart: Identifiable { let index: Int; var id: Int { index } }

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Кружок сторис
// ─────────────────────────────────────────────────────────────────────────────

/// Кружок 64pt с золотой градиентной рамкой + фото внутри + подпись под ним.
private struct StoryCircle: View {
    let banner: Banner
    var tone: Int = 0
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: YMSpace.xs) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [YMPalette.goldBright, YMPalette.goldDeep],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 66, height: 66)
                    Circle().fill(YMColor.bg).frame(width: 60, height: 60)
                    // Кружок 56 pt: полный кадр (1200 px) нужен только в просмотре — тут раскодируем до 200 px.
                    PhotoPlaceholder(url: API.thumbURL(banner.imageThumb, banner.image), label: "", radius: 27, tone: tone, maxPixel: 200)
                        .frame(width: 56, height: 56)
                        .clipShape(Circle())
                }
                Text(banner.title ?? "")
                    .ymFont(11, weight: .semibold)
                    .foregroundStyle(YMColor.muted)
                    .lineLimit(1)
                    .frame(width: 66)
                // Волна 2: маркировка рекламы под подписью (полная подпись и erid — в просмотре).
                if banner.adText != nil {
                    Text("Реклама")
                        .ymFont(9, weight: .semibold)
                        .foregroundStyle(YMColor.muted)
                        .frame(width: 66)
                }
            }
        }
        .buttonStyle(CardPressStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(banner.title.map { "История: \($0)" } ?? "История")
        .accessibilityAddTraits(.isButton)
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Полноэкранный просмотр
// ─────────────────────────────────────────────────────────────────────────────

/// Просмотр сторис: прогресс-полоски, авто-продвижение 5с, тап-зоны, свайп-вниз/крестик.
private struct StoriesPlayer: View {
    let banners: [Banner]
    let startIndex: Int
    var onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @State private var index: Int
    @State private var progress: CGFloat = 0
    @State private var timer: Timer?
    /// Номер запуска полоски: устаревшие отложенные блоки (быстрые тапы) сверяются с ним.
    @State private var startToken = 0
    /// Круг Т: таймер кадра стартует только после загрузки картинки, ставится на паузу удержанием;
    /// при включённом VoiceOver (как и Reduce Motion) автолистания нет.
    /// Кадр, картинка которого показана (или не загрузилась / страховка 2 с). Кадр «готов», когда равен index.
    @State private var readyIndex: Int?
    private var ready: Bool { readyIndex == index }
    @State private var paused = false
    @State private var playBase: CGFloat = 0
    @State private var playStart: Date?
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    private var autoPlay: Bool { !reduceMotion && !voiceOver }
    private let perStory: Double = 5

    init(banners: [Banner], startIndex: Int, onClose: @escaping () -> Void) {
        self.banners = banners
        self.startIndex = startIndex
        self.onClose = onClose
        _index = State(initialValue: max(0, min(startIndex, banners.count - 1)))
    }

    private var current: Banner? { banners.indices.contains(index) ? banners[index] : nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let b = current {
                let frameIndex = index
                if let url = API.imageURL(b.image) {
                    CachedAsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable().scaledToFit()
                                .onAppear { markReady(for: frameIndex) }
                        case .failure:
                            Image(systemName: "photo")
                                .ymIcon(40).foregroundStyle(.white.opacity(0.35))
                                .onAppear { markReady(for: frameIndex) }
                        default:
                            ProgressView().tint(.white)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(frameIndex)
                } else {
                    // Баннер без картинки: сразу готов, без вечного спиннера.
                    Image(systemName: "photo")
                        .ymIcon(40).foregroundStyle(.white.opacity(0.35))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onAppear { markReady(for: frameIndex) }
                }
            }

            // Тап-зоны: слева — назад, справа — вперёд.
            HStack(spacing: 0) {
                // Круг У: для VoiceOver зоны — кнопки «Предыдущая / Следующая история».
                Color.clear.contentShape(Rectangle()).onTapGesture { back() }
                    .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 60, pressing: { setPaused($0) }, perform: {})
                    .accessibilityElement()
                    .accessibilityLabel("Предыдущая история")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { back() }
                Color.clear.contentShape(Rectangle()).onTapGesture { advance() }
                    .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 60, pressing: { setPaused($0) }, perform: {})
                    .accessibilityElement()
                    .accessibilityLabel("Следующая история")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { advance() }
            }
            .ignoresSafeArea()

            VStack(spacing: YMSpace.sm) {
                // Прогресс-полоски по одной на кадр.
                HStack(spacing: 4) {
                    ForEach(banners.indices, id: \.self) { i in
                        GeometryReader { geo in
                            Capsule().fill(Color.white.opacity(0.3))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(Color.white)
                                        .frame(width: geo.size.width * fill(for: i))
                                }
                        }
                        .frame(height: 3)
                    }
                }

                HStack(alignment: .top) {
                    if let t = current?.title, !t.isEmpty {
                        Text(t).ymFont(15, weight: .bold).foregroundStyle(.white).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button { close() } label: {
                        Image(systemName: "xmark")
                            .accessibilityLabel("Закрыть")
                            .ymIcon(15, weight: .bold).foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.black.opacity(0.4), in: Circle())
                            // Круг Т: зона нажатия ≥ 44 pt.
                            .contentShape(Rectangle().inset(by: -6))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()

                // Волна 2: маркировка рекламы — «Реклама · Магазин» и erid; нет полей — ничего.
                if let ad = current?.adText {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ad).ymFont(12, weight: .semibold).foregroundStyle(.white.opacity(0.85))
                        if let e = current?.eridText {
                            Text("erid: \(e)").ymFont(11, weight: .regular).foregroundStyle(.white.opacity(0.6))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, YMSpace.sm)
                }

                // Кнопка «Подробнее» — если у баннера есть ссылка.
                // Только веб-ссылки и ссылки самого приложения — не произвольные схемы.
                if let url = storyURL(current?.link) {
                    Button {
                        close(); openStory(url)
                    } label: {
                        Text("Подробнее")
                            .ymFont(15, weight: .heavy).foregroundStyle(.black)
                            .frame(maxWidth: .infinity).padding(.vertical, 15)
                            .background(.white, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, YMSpace.lg)
                }
            }
            .padding(.horizontal, YMSpace.lg)
            .padding(.top, YMSpace.sm)
        }
        // Круг Ф: simultaneousGesture — долгое нажатие на тап-зонах (пауза) не должно глушить свайп вниз.
        .simultaneousGesture(DragGesture().onEnded { if $0.translation.height > 100 { close() } })
        // Круг У: VoiceOver — листание тремя пальцами (влево — вперёд, вправо — назад).
        .accessibilityScrollAction { edge in
            switch edge {
            case .trailing, .bottom: advance()
            default: back()
            }
        }
        .onAppear { startTimer() }
        // Волна 2: кадр на весь экран ≥ 1 с — показ баннера (раз за запуск на баннер).
        .task(id: index) {
            let i = index
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if !Task.isCancelled, banners.indices.contains(i) { BannerEvents.sendView(banners[i].id) }
        }
        // Страховка (как Android: delay(2000) → frameReady): картинка не ответила — через 2 с кадр считается готовым.
        .task(id: index) {
            let i = index
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled { markReady(for: i) }
        }
        .onDisappear { timer?.invalidate() }
        .statusBarHidden(true)
    }

    /// Ссылка баннера. Путь от корня сайта («/shop/…») дополняем адресом сайта,
    /// как Android: раньше у такой ссылки кнопки «Подробнее» не было вовсе.
    /// Только веб-ссылки и ссылки самого приложения — не произвольные схемы.
    private func storyURL(_ raw: String?) -> URL? {
        let s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let full = s.hasPrefix("/") ? API.base + s : s
        guard let u = URL(string: full),
              ["https", "http", "yumurta"].contains(u.scheme?.lowercased() ?? "") else { return nil }
        return u
    }

    /// Заведение и приглашение (yumurta://…, yumurta.ru/shop/…, /r/…) открываем
    /// внутри приложения, как ссылку извне; остальное — в браузере. Раньше
    /// ссылка на заведение уводила в Safari, а yumurta:// не открывалась.
    private func openStory(_ url: URL) {
        let host = url.host?.lowercased() ?? ""
        let ownScheme = url.scheme?.lowercased() == "yumurta"
        let ownSite = host == "yumurta.ru" || host.hasSuffix(".yumurta.ru")
        let parts = url.pathComponents
        if ownScheme || (ownSite && (parts.contains("shop") || parts.contains("r"))) {
            // Ждём, пока закроется сторис: вторую обложку поверх закрывающейся
            // SwiftUI не покажет.
            // Не разобрали (нет слага, лишний сегмент) — сайт открываем в браузере,
            // как раньше; свою схему без экрана — молча.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if !DeepLinkRouter.shared.handle(url: url), !ownScheme { UIApplication.shared.open(url, options: [:], completionHandler: nil) }
            }
        } else {
            openURL(url)
        }
    }

    /// Заполнение полоски i относительно текущего кадра.
    private func fill(for i: Int) -> CGFloat {
        if i < index { return 1 }
        if i == index { return progress }
        return 0
    }

    /// Круг Т: новый кадр — полоска в ноль, таймер НЕ запускаем: он стартует, когда картинка загружена.
    private func startTimer() {
        timer?.invalidate()
        timer = nil
        startToken += 1
        playStart = nil
        playBase = 0
        // Сброс в ноль без анимации (иначе полоска «откатывалась» бы плавно).
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { progress = autoPlay ? 0 : 1 }
        // Картинка этого кадра уже показана (назад на первом кадре, кэш раньше onAppear) — сразу идём.
        if ready { resume() }
    }

    /// Картинка кадра показана (или не загрузилась) — запускаем отсчёт.
    private func markReady(for i: Int) {
        guard i == index, readyIndex != i else { return }
        readyIndex = i
        resume()
    }

    /// Запуск/продолжение отсчёта с накопленного места (после паузы удержанием).
    private func resume() {
        guard ready, !paused, autoPlay, playStart == nil else { return }
        timer?.invalidate()
        let token = startToken
        let remaining = Swift.max(0.05, perStory * Double(1 - playBase))
        playStart = Date()
        // Анимацию запускаем на следующем витке: ноль должен успеть отрисоваться.
        DispatchQueue.main.async {
            guard token == startToken, playStart != nil else { return }
            withAnimation(.linear(duration: remaining)) { progress = 1 }
        }
        timer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { _ in
            guard token == startToken, !paused else { return }
            advance()
        }
    }

    /// Удержание: останавливаем таймер и замораживаем полоску на текущем месте.
    private func setPaused(_ p: Bool) {
        guard p != paused else { return }
        paused = p
        if p {
            guard let s = playStart else { return }
            timer?.invalidate()
            timer = nil
            playBase = Swift.min(1, playBase + CGFloat(Date().timeIntervalSince(s) / perStory))
            playStart = nil
            var freeze = Transaction()
            freeze.disablesAnimations = true
            withTransaction(freeze) { progress = playBase }
        } else {
            resume()
        }
    }
    private func advance() {
        if index < banners.count - 1 { index += 1; startTimer() } else { close() }
    }
    private func back() {
        if index > 0 { index -= 1 }
        startTimer()
    }
    private func close() { timer?.invalidate(); onClose() }
}
