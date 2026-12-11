import SwiftUI

/*
  Волна 2 маркетинга (п.2): «Сообщить о снижении цены» / «Сообщить о поступлении».
    POST   api/v1/products/{id}/price-alert -> {price_alert: true, target_price: "449.10"}
    DELETE api/v1/products/{id}/price-alert -> {price_alert: false}
    POST   api/v1/products/{id}/waitlist    -> {waitlist: true}
    DELETE api/v1/products/{id}/waitlist    -> {waitlist: false}
    GET    api/v1/profile/alerts            -> {price_alerts: [...], waitlist: [...]}
  Карточка товара отдаёт price_alert / waitlist (bool; у гостя false; старый сервер — нет поля).
  Деньги — Decimal (строкой "499.00" или числом). Клиент декодирует с convertFromSnakeCase.
  422 product_unavailable / product_available / alerts_limit — человеку идёт текст сервера.
*/

struct PriceAlertSetResp: Decodable {
    @LenientBool var priceAlert: Bool?
    @LenientDecimal var targetPrice: Decimal?
}

/// Строка «Подписок на товары» (и для цены, и для поступления; у поступления цен нет).
struct ProductAlertItem: Codable, Hashable, Identifiable {
    @LenientInt var productId: Int?
    @LenientInt var shopId: Int?
    @LenientText var name: String?
    @LenientText var image: String?
    @LenientDecimal var price: Decimal?
    @LenientDecimal var targetPrice: Decimal?
    @LenientText var createdAt: String?

    var id: Int { productId ?? 0 }
}

struct ProductAlertsResp: Decodable {
    @LossyList var priceAlerts: [ProductAlertItem]?
    @LossyList var waitlist: [ProductAlertItem]?

    var prices: [ProductAlertItem] { (priceAlerts ?? []).filter { $0.id > 0 } }
    var arrivals: [ProductAlertItem] { (waitlist ?? []).filter { $0.id > 0 } }
}

enum ProductAlertsAPI {
    static func setPriceAlert(_ productId: Int) async throws {
        let _: PriceAlertSetResp = try await API.shared.post("api/v1/products/\(productId)/price-alert")
    }
    static func removePriceAlert(_ productId: Int) async throws {
        try await API.shared.deleteVoid("api/v1/products/\(productId)/price-alert")
    }
    static func setWaitlist(_ productId: Int) async throws {
        try await API.shared.postVoid("api/v1/products/\(productId)/waitlist")
    }
    static func removeWaitlist(_ productId: Int) async throws {
        try await API.shared.deleteVoid("api/v1/products/\(productId)/waitlist")
    }
    static func mine() async throws -> ProductAlertsResp {
        try await API.shared.get("api/v1/profile/alerts", fresh: true)
    }
}

/// Колокольчик на карточке товара. Товар в наличии — «о снижении цены», нет — «о поступлении».
/// Гость по тапу уходит во вход (onNeedLogin).
struct ProductAlertButton: View {
    let productId: Int
    /// Нет в наличии (стоп-лист, закончился, категория выключена).
    let unavailable: Bool
    let initialPriceAlert: Bool
    let initialWaitlist: Bool
    let onNeedLogin: () -> Void
    /// Текст отказа сервера / сети — экран показывает его своим сообщением внизу.
    let onError: (String) -> Void

    @State private var priceOn = false
    @State private var waitOn = false
    @State private var busy = false

    private var isOn: Bool { unavailable ? waitOn : priceOn }

    private var title: String {
        if unavailable { return waitOn ? "Сообщим о поступлении" : "Сообщить о поступлении" }
        return priceOn ? "Сообщим о снижении цены" : "Сообщить о снижении цены"
    }

    var body: some View {
        Button { tapped() } label: {
            HStack(spacing: 8) {
                Image(systemName: isOn ? "bell.fill" : "bell").font(.system(size: 14))
                Text(title).font(YMFont.subhead)
            }
            .foregroundStyle(isOn ? YMColor.accent : YMColor.text)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(YMColor.surface2, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .onAppear { syncInitial() }
        .onChange(of: initialPriceAlert) { _ in syncInitial() }
        .onChange(of: initialWaitlist) { _ in syncInitial() }
        .accessibilityLabel(title)
        .accessibilityHint(isOn ? "Нажмите, чтобы отключить" : "Нажмите, чтобы включить")
    }

    private func syncInitial() {
        if !busy { priceOn = initialPriceAlert; waitOn = initialWaitlist }
    }

    private func tapped() {
        guard !busy else { return }
        guard Session.shared.isLoggedIn else { onNeedLogin(); return }
        Haptics.light()
        busy = true
        Task { await toggle() }
    }

    @MainActor
    private func toggle() async {
        let pid = productId
        let waiting = unavailable
        let wasOn = waiting ? waitOn : priceOn
        do {
            if waiting {
                if wasOn { try await ProductAlertsAPI.removeWaitlist(pid) } else { try await ProductAlertsAPI.setWaitlist(pid) }
                waitOn = !wasOn
            } else {
                if wasOn { try await ProductAlertsAPI.removePriceAlert(pid) } else { try await ProductAlertsAPI.setPriceAlert(pid) }
                priceOn = !wasOn
            }
            Haptics.success()
        } catch {
            if let m = error.userMessage { onError(m) }
        }
        busy = false
    }
}

/// Идентифицируемый номер товара для .sheet(item:).
private struct AlertProductRef: Identifiable { let id: Int }

/// «Подписки на товары» в профиле: снижение цены и поступление, с удалением.
struct ProductAlertsView: View {
    @State private var data: ProductAlertsResp?
    @State private var loading = true
    @State private var error: String?
    @State private var message: String?
    @State private var removing = Set<Int>()
    @State private var openProduct: AlertProductRef?

    var body: some View {
        Group {
            if loading && data == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let e = error, data == nil {
                ErrorRetryView(message: e) { Task { await load() } }
            } else if (data?.prices ?? []).isEmpty && (data?.arrivals ?? []).isEmpty {
                empty
            } else {
                list
            }
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Подписки на товары")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .errorToast($message)
        .sheet(item: $openProduct) { ref in
            NavigationStack { ProductView(id: ref.id) }
        }
    }

    private var empty: some View {
        VStack(spacing: YMSpace.sm) {
            Image(systemName: "bell").font(.system(size: 34)).foregroundStyle(YMColor.muted)
            Text("Подписок пока нет").font(YMFont.headline).foregroundStyle(YMColor.text)
            Text("На карточке товара нажмите «Сообщить о снижении цены» или «Сообщить о поступлении» — напишем, когда это случится.")
                .font(YMFont.callout).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, YMSpace.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: YMSpace.md) {
                if !(data?.prices ?? []).isEmpty {
                    Text("Снижение цены").font(YMFont.title3).foregroundStyle(YMColor.text)
                    ForEach(data?.prices ?? []) { item in
                        row(item, kind: .price)
                    }
                }
                if !(data?.arrivals ?? []).isEmpty {
                    Text("Поступление").font(YMFont.title3).foregroundStyle(YMColor.text)
                        .padding(.top, YMSpace.sm)
                    ForEach(data?.arrivals ?? []) { item in
                        row(item, kind: .arrival)
                    }
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
        }
    }

    private enum Kind { case price, arrival }

    private func subtitle(_ item: ProductAlertItem, kind: Kind) -> String {
        switch kind {
        case .price:
            var parts: [String] = []
            if let p = item.price { parts.append("Сейчас " + Money.format(p)) }
            if let t = item.targetPrice { parts.append("сообщим от " + Money.format(t)) }
            return parts.joined(separator: " · ")
        case .arrival:
            return "Сообщим, когда появится"
        }
    }

    private func row(_ item: ProductAlertItem, kind: Kind) -> some View {
        let key = item.id * 2 + (kind == .price ? 0 : 1)
        return HStack(spacing: YMSpace.md) {
            Button { openProduct = AlertProductRef(id: item.id) } label: {
                HStack(spacing: YMSpace.md) {
                    PhotoPlaceholder(url: API.imageURL(item.image), label: "", radius: 10, tone: item.id, maxPixel: 200)
                        .frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name ?? "Товар").font(YMFont.subhead).foregroundStyle(YMColor.text).lineLimit(2)
                        let sub = subtitle(item, kind: kind)
                        if !sub.isEmpty {
                            Text(sub).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { remove(item, kind: kind, key: key) } label: {
                Image(systemName: "trash").font(.system(size: 16)).foregroundStyle(YMColor.muted)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .disabled(removing.contains(key))
            .accessibilityLabel("Отписаться")
        }
        .padding(YMSpace.md)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func remove(_ item: ProductAlertItem, kind: Kind, key: Int) {
        guard !removing.contains(key) else { return }
        removing.insert(key)
        Task { await doRemove(item, kind: kind, key: key) }
    }

    @MainActor
    private func doRemove(_ item: ProductAlertItem, kind: Kind, key: Int) async {
        do {
            switch kind {
            case .price: try await ProductAlertsAPI.removePriceAlert(item.id)
            case .arrival: try await ProductAlertsAPI.removeWaitlist(item.id)
            }
            // Убираем строку локально: перечитывать весь список ради одной отписки не нужно.
            if let cur = data {
                var next = cur
                if kind == .price {
                    next.priceAlerts = (cur.priceAlerts ?? []).filter { $0.id != item.id }
                } else {
                    next.waitlist = (cur.waitlist ?? []).filter { $0.id != item.id }
                }
                data = next
            }
        } catch {
            if let m = error.userMessage { message = m }
        }
        removing.remove(key)
    }

    @MainActor
    private func load() async {
        loading = true
        error = nil
        do {
            let r = try await ProductAlertsAPI.mine()
            data = r
        } catch is CancellationError {
        } catch {
            if data == nil { self.error = error.localizedDescription }
        }
        loading = false
    }
}
