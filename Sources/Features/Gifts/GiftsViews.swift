import SwiftUI

// А5456: «Подарки» и «Подвешенное».
// Входы: Профиль → «Подарки» (только при features.gifts); push type=gift; плашка «Подвешено» на странице заведения;
// блок «Подвешено в городе» на Главной. Подарок покупают только на кассе — онлайн-оплаты в приложении нет.

extension Notification.Name {
    /// Круг Д: push type=gift при открытом приложении (object — gift_id или nil).
    static let ymGiftPushed = Notification.Name("ym.giftPushed")
}

enum GiftText {
    /// «5», «0,3» — без «.0» у целых.
    static func qty(_ q: Double) -> String { CityJSON.qtyText(q) }

    /// Форматтер создаётся один раз: dateText зовут на каждую строку списка.
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "dd.MM.yyyy"
        return f
    }()

    static func dateText(_ iso: String?) -> String {
        guard let d = CityJSON.date(iso) else { return "" }
        return dateFormatter.string(from: d)
    }

    static func statusText(_ g: GiftItem) -> String {
        switch g.status {
        case "active":
            let d = dateText(g.expiresAt)
            return d.isEmpty ? "Можно получить" : "Можно получить до \(d)"
        case "used": return "Получен ✓"
        case "expired": return "Срок истёк"
        case "refunded": return "Возвращён"
        default: return ""
        }
    }

    static func statusColor(_ g: GiftItem) -> Color {
        switch g.status {
        case "used": return YMColor.statusDone
        case "expired", "refunded": return YMColor.statusCancel
        default: return YMColor.accent
        }
    }

    /// Круг Д (gifts №8): сервер узнаёт дарителя по карте клиента, показанной на кассе.
    static let sentEmpty = "Чтобы подарок появился здесь, покажите кассиру свою карту клиента Yumurta (в Профиле)"

    static func remainder(_ g: GiftItem) -> String {
        "Осталось \(qty(g.qtyLeft)) из \(qty(g.qtyTotal))"
    }
}

// MARK: - Список «Подарки»

struct GiftsListView: View {
    let onOpen: (Int) -> Void
    let onLogin: () -> Void

    @ObservedObject private var session = Session.shared
    @ObservedObject private var features = FeaturesStore.shared

    private enum Tab: String { case received, sent }
    @State private var tab: Tab = .received
    @State private var received: [GiftItem]?
    @State private var sent: [GiftItem]?
    @State private var error: String?

    private var taskKey: String { "\(session.isLoggedIn)|\(tab.rawValue)" }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: YMSpace.md) {
                tabs
                content
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Подарки")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: taskKey) { await load() }
        .refreshable { await load() }
    }

    private var tabs: some View {
        Picker("Раздел", selection: $tab) {
            Text("Полученные").tag(Tab.received)
            Text("Отправленные").tag(Tab.sent)
        }
        .pickerStyle(.segmented)
    }

    private var current: [GiftItem]? { tab == .received ? received : sent }

    @ViewBuilder private var content: some View {
        if !session.isLoggedIn {
            VStack(spacing: YMSpace.md) {
                Text("Войдите, чтобы увидеть подарки").font(YMFont.body).foregroundStyle(YMColor.muted)
                Button { onLogin() } label: { Text("Войти") }
                    .buttonStyle(YMPrimaryButtonStyle())
            }
            .padding(.top, YMSpace.xl)
        } else if !features.current.gifts {
            Text("Раздел временно недоступен").font(YMFont.body).foregroundStyle(YMColor.muted)
                .padding(.top, YMSpace.lg)
        } else if let l = current {
            if l.isEmpty {
                Text(tab == .sent ? GiftText.sentEmpty : "Подарок можно купить на кассе любого заведения Yumurta: скажите кассиру номер друга")
                    .font(YMFont.body).foregroundStyle(YMColor.muted)
                    .padding(.top, YMSpace.lg)
            } else {
                ForEach(l) { g in row(g) }
            }
        } else if let e = error {
            ErrorRetryView(message: e) { Task { await load() } }
        } else {
            SkeletonBox(radius: YMRadius.card).frame(height: 110)
        }
    }

    private func row(_ g: GiftItem) -> some View {
        Button { Haptics.light(); onOpen(g.id) } label: { card(g) }
            .buttonStyle(.plain)
    }

    private func card(_ g: GiftItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            PhotoPlaceholder(url: API.thumbURL(g.productPhotoThumb, g.productPhoto), label: "ФОТО", radius: 14, tone: g.id, fit: true)
                .frame(width: 72, height: 72)
            VStack(alignment: .leading, spacing: 3) {
                Text(g.productName).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(2)
                Text(whoText(g)).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(1)
                if !g.shop.name.isEmpty {
                    Text(g.shop.name).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(1)
                }
                if g.showsRemainder {
                    Text(GiftText.remainder(g)).font(YMFont.caption).foregroundStyle(YMColor.text)
                }
                Text(GiftText.statusText(g))
                    .ymText(YMText.badge)
                    .foregroundStyle(GiftText.statusColor(g))
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(YMColor.muted)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
        .contentShape(Rectangle())
    }

    private func whoText(_ g: GiftItem) -> String {
        if tab == .sent {
            if let p = g.recipientPhoneMasked { return "для \(p)" }
            return "Отправлен"
        }
        if let n = g.giverName { return "от \(n)" }
        return "Подарок"
    }

    private func load() async {
        guard session.isLoggedIn else { return }
        error = nil
        let box = tab == .received ? "received" : "sent"
        do {
            let items = try await GiftsAPI.list(box: box)
            if box == "received" { received = items } else { sent = items }
        } catch is CancellationError {
            // Обновление прервано.
        } catch {
            if current == nil { self.error = CityAPI.message(error) }
        }
    }
}

// MARK: - Экран подарка

struct GiftDetailView: View {
    let giftId: Int

    @Environment(\.scenePhase) private var scenePhase
    @State private var gift: GiftItem?
    @State private var qrImage: UIImage?
    @State private var error: String?
    @State private var savedBrightness: CGFloat?
    @State private var onScreen = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: YMSpace.md) {
                content
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Подарок")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .onAppear { onScreen = true; syncBrightness() }
        .onDisappear { onScreen = false; restoreBrightness() }
        .sensitiveContent()   // Круг Х: QR подарка скрыт в переключателе и при записи экрана
        // Круг Д (gifts №4): push по подарку (выдан / возвращён) — открытый QR перечитывается сразу.
        .onReceive(NotificationCenter.default.publisher(for: .ymGiftPushed)) { n in
            if let id = n.object as? Int, id != giftId { return }
            Task { await load() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                if onScreen { syncBrightness() }
                Task { await load() }
            } else {
                restoreBrightness()
            }
        }
    }

    /// Яркость на максимум только пока есть QR для кассы.
    private func syncBrightness() {
        guard qrImage != nil, savedBrightness == nil else { return }
        savedBrightness = UIScreen.main.brightness
        UIScreen.main.brightness = 1.0
    }

    private func restoreBrightness() {
        if let b = savedBrightness {
            UIScreen.main.brightness = b
            savedBrightness = nil
        }
    }

    @ViewBuilder private var content: some View {
        if let g = gift {
            details(g)
        } else if let e = error {
            ErrorRetryView(message: e) { Task { await load() } }
        } else {
            SkeletonBox(radius: YMRadius.card).frame(height: 240)
        }
    }

    private func details(_ g: GiftItem) -> some View {
        VStack(alignment: .leading, spacing: YMSpace.md) {
            VStack(alignment: .leading, spacing: 10) {
                PhotoPlaceholder(url: API.imageURL(g.productPhoto), label: "ФОТО", radius: 16, tone: g.id, fit: true)
                    .frame(maxWidth: .infinity)
                    .frame(height: 180)
                Text(g.productName).font(YMFont.title).foregroundStyle(YMColor.text)
                if let n = g.giverName {
                    Text("от \(n)").font(YMFont.body).foregroundStyle(YMColor.muted)
                }
                if let m = g.recipientPhoneMasked {
                    Text("для \(m)").font(YMFont.body).foregroundStyle(YMColor.muted)
                }
                if g.showsRemainder {
                    Text(GiftText.remainder(g)).font(YMFont.body).foregroundStyle(YMColor.text)
                }
                Text(GiftText.statusText(g))
                    .ymText(YMText.button)
                    .foregroundStyle(GiftText.statusColor(g))
                if let gr = g.greeting {
                    Text(gr)
                        .font(YMFont.body).foregroundStyle(YMColor.text)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ymCard(radius: 20)

            if g.isActive, g.qr != nil {
                qrCard(g)
            }

            whereCard(g)
        }
    }

    private func qrCard(_ g: GiftItem) -> some View {
        VStack(spacing: 12) {
            if let img = qrImage {
                Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
                    .frame(width: 240, height: 240)
                    .padding(14)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .accessibilityLabel("QR-код подарка")
            }
            if let c = g.code {
                Text(c)
                    .ymFont(22, weight: .heavy)
                    .foregroundStyle(YMColor.text)
                    .textSelection(.enabled)
            }
            Text("Покажите QR или назовите код кассиру")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(14)
        .ymCard(radius: 20)
    }

    private func whereCard(_ g: GiftItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Где получить").font(YMFont.headline).foregroundStyle(YMColor.text)
            if !g.shop.name.isEmpty {
                Text(g.shop.name).font(YMFont.body).foregroundStyle(YMColor.text)
            }
            if !g.shop.address.isEmpty {
                Text(g.shop.address).font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            if g.isActive {
                let d = GiftText.dateText(g.expiresAt)
                if !d.isEmpty {
                    Text("Срок: до \(d)").font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
            }
            Button { CityMaps.route(to: g.shop) } label: { Text("Как дойти") }
                .buttonStyle(YMSecondaryButtonStyle())
                .padding(.top, 4)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
    }

    private func load() async {
        error = nil
        do {
            let g = try await GiftsAPI.one(giftId)
            gift = g
            if g.isActive, let q = g.qr {
                qrImage = CardBarcode.qr(q, level: "M")
            } else {
                qrImage = nil
            }
            if qrImage != nil { if onScreen { syncBrightness() } } else { restoreBrightness() }
        } catch is CancellationError {
            // Обновление прервано.
        } catch {
            if gift == nil { self.error = CityAPI.message(error) }
        }
    }
}

// MARK: - «Подвешено» на странице заведения

struct HangingShopBanner: View {
    let shopId: Int

    @ObservedObject private var features = FeaturesStore.shared
    @State private var data: HangingShop?

    private var taskKey: String { "\(features.current.gifts)|\(shopId)" }

    var body: some View {
        Group {
            if features.current.gifts, let d = data, d.total > 0, !d.items.isEmpty {
                banner(d)
                    .padding(.top, 12)
            } else {
                // Не пусто: на «ничего» .task ниже не срабатывает (как StoriesView) — плашка так и не грузилась бы.
                Color.clear.frame(height: 0)
            }
        }
        .task(id: taskKey) { await load() }
    }

    private func lineText(_ d: HangingShop) -> String {
        let parts = d.items.map { "\($0.name) — \(GiftText.qty($0.qty))" }
        let joined = parts.joined(separator: ", ")
        return "Подвешено: \(joined)"
    }

    private func banner(_ d: HangingShop) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "gift.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(YMColor.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text(lineText(d)).font(YMFont.subhead).foregroundStyle(YMColor.text)
                Text("Можно попросить на кассе бесплатно. Подвесить — тоже на кассе")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 16)
    }

    private func load() async {
        guard features.current.gifts, shopId > 0 else { data = nil; return }
        do {
            data = try await GiftsAPI.hanging(shopId: shopId)
        } catch {
            data = nil
        }
    }
}

// MARK: - «Подвешено в городе» на Главной

struct HangingHomeBlock: View {
    let cityId: Int?
    let onOpen: () -> Void

    @ObservedObject private var features = FeaturesStore.shared
    @State private var total: Double = 0
    @State private var loadedCity: Int?

    private var taskKey: String { "\(features.current.gifts)|\(cityId ?? 0)" }

    var body: some View {
        Group {
            if features.current.gifts, total > 0 {
                Button { Haptics.light(); onOpen() } label: { row }
                    .buttonStyle(.plain)
                    .padding(.horizontal, YMSpace.xl)
                    .padding(.top, YMSpace.sm)
            } else {
                // Не пусто: на «ничего» .task ниже не срабатывает (как StoriesView) — блок так и не грузился бы.
                Color.clear.frame(height: 0)
            }
        }
        .task(id: taskKey) { await load() }
    }

    private var row: some View {
        HStack(spacing: 12) {
            Image(systemName: "gift")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(YMColor.accent)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Подвешено в городе: \(GiftText.qty(total))").font(YMFont.subhead).foregroundStyle(YMColor.text)
                Text("Можно попросить на кассе бесплатно")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(YMColor.muted)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 16)
        .contentShape(Rectangle())
    }

    private func load() async {
        guard features.current.gifts else { total = 0; return }
        do {
            total = try await GiftsAPI.citySummary(cityId: cityId).total
            loadedCity = cityId
        } catch {
            // Сбой связи: уже показанный блок не убираем (лента не прыгает); данных не было — блока и нет (total == 0).
            // Но счётчик другого города не показываем: после смены города при сбое блок прячем.
            if loadedCity != cityId { total = 0 }
        }
    }
}

/// Список заведений с подвешенным (по тапу на блок на Главной).
struct HangingCityView: View {
    let cityId: Int?

    @State private var data: HangingCity?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: YMSpace.md) {
                content
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
            .ymReadableWidth()
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Подвешено в городе")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder private var content: some View {
        if let d = data {
            Text("Можно попросить на кассе бесплатно. Подвесить — тоже на кассе")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
            if d.shops.isEmpty {
                Text("Сейчас ничего не подвешено").font(YMFont.body).foregroundStyle(YMColor.muted)
            } else {
                ForEach(d.shops) { s in
                    NavigationLink {
                        OrgView(shopSlug: s.slug)
                    } label: {
                        shopRow(s)
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if let e = error {
            ErrorRetryView(message: e) { Task { await load() } }
        } else {
            SkeletonBox(radius: YMRadius.card).frame(height: 70)
        }
    }

    private func shopRow(_ s: HangingCityShop) -> some View {
        HStack(spacing: 12) {
            Text(s.name).font(YMFont.headline).foregroundStyle(YMColor.text).lineLimit(2)
            Spacer(minLength: 8)
            Text(GiftText.qty(s.total)).font(YMFont.headline).foregroundStyle(YMColor.accent)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(YMColor.muted)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 16)
        .contentShape(Rectangle())
    }

    private func load() async {
        error = nil
        do {
            data = try await GiftsAPI.citySummary(cityId: cityId)
        } catch is CancellationError {
            // Обновление прервано.
        } catch {
            if data == nil { self.error = CityAPI.message(error) }
        }
    }
}
