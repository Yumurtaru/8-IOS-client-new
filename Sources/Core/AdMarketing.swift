import SwiftUI

/*
  Волна 2 маркетинга: реклама.
  п.3 Баннеры («истории» на главной):
    POST api/v1/banners/{id}/event  {type: "view" | "click"} -> {ok: true}. Гость можно. Fire-and-forget.
    view  — баннер виден не меньше чем на 50 % не меньше 1 с, не чаще раза за запуск на баннер;
    click — по тапу (сервер сам не засчитывает больше 1 клика в час).
    В элементах баннеров: is_ad, ad_label «Реклама · …», erid (все необязательные).
  п.5 Спонсорские заведения в списках: sponsored, ad_label, erid (необязательные);
    по тапу — POST api/v1/ads/click {shop_id, placement: home | shops | search} fire-and-forget, затем обычный переход.
  Сбой сети / старый сервер (404) на эти вызовы не влияет на экран: ответ не читаем, ошибки глотаем.
*/

struct BannerEventBody: Encodable {
    let type: String
}

struct AdClickBody: Encodable {
    let shopId: Int
    let placement: String
}

enum BannerEvents {
    private static let lock = NSLock()
    private static var viewed = Set<Int>()

    /// Показ ещё не засчитывали в этом запуске.
    static func notViewedYet(_ id: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !viewed.contains(id)
    }

    /// Засчитать показ: первый раз за запуск — отправляем, дальше — молча.
    static func sendView(_ id: Int) {
        guard id > 0 else { return }
        lock.lock()
        let first = viewed.insert(id).inserted
        lock.unlock()
        if first { send(id, type: "view") }
    }

    /// Тап по баннеру.
    static func sendClick(_ id: Int) {
        guard id > 0 else { return }
        send(id, type: "click")
    }

    private static func send(_ id: Int, type: String) {
        Task {
            try? await API.shared.postVoid("api/v1/banners/\(id)/event", body: BannerEventBody(type: type))
        }
    }
}

enum AdsClick {
    /// Клик по спонсорскому заведению. placement: home | shops | search.
    static func send(shopId: Int, placement: String) {
        guard shopId > 0 else { return }
        Task {
            try? await API.shared.postVoid("api/v1/ads/click", body: AdClickBody(shopId: shopId, placement: placement))
        }
    }

    /// Тап по карточке: если заведение спонсорское — сообщить серверу (не мешая переходу).
    static func tapped(_ shop: Shop, placement: String) {
        if shop.sponsored == true { send(shopId: shop.id, placement: placement) }
    }
}

extension Shop {
    /// Подпись рекламы для карточки: «Реклама · Название»; спонсорское без подписи — просто «Реклама»;
    /// не спонсорское — nil. Платное продвижение (is_promoted) подписывается отдельно, как раньше.
    var sponsoredLabel: String? {
        guard sponsored == true else { return nil }
        let t = (adLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Реклама" : t
    }
}

extension Banner {
    /// Подпись рекламы баннера; нет — nil. Платный (is_ad) без подписи — просто «Реклама».
    var adText: String? {
        let t = (adLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        return isAd == true ? "Реклама" : nil
    }

    /// Идентификатор рекламной разметки (ОРД); пусто — nil.
    var eridText: String? {
        let t = (erid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

/// Плашка «Реклама · …» на карточке заведения (поверх фото или в строке).
struct SponsoredBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .ymFont(10, weight: .bold)
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.black.opacity(0.55), in: Capsule())
            .accessibilityLabel(text)
    }
}

/// Доля площади рамки, попавшая на экран (0...1). Рамка нулевой площади — 0.
enum BannerVisibility {
    static func fraction(frame: CGRect, screen: CGRect) -> CGFloat {
        let area = frame.width * frame.height
        guard area > 0, frame.width.isFinite, frame.height.isFinite else { return 0 }
        let r = frame.intersection(screen)
        if r.isNull || r.isEmpty { return 0 }
        return (r.width * r.height) / area
    }
}

private struct BannerFrameKey: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// Следит, что баннер ≥ 50 % на экране ≥ 1 с, и один раз за запуск шлёт view.
struct BannerViewTracker: ViewModifier {
    let bannerId: Int
    @State private var pending: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { g in
                    Color.clear.preference(key: BannerFrameKey.self, value: g.frame(in: .global))
                }
            )
            .onPreferenceChange(BannerFrameKey.self) { f in frameChanged(f) }
            .onDisappear { cancel() }
    }

    private func frameChanged(_ f: CGRect) {
        if BannerVisibility.fraction(frame: f, screen: UIScreen.main.bounds) >= 0.5 {
            schedule()
        } else {
            cancel()
        }
    }

    private func schedule() {
        guard pending == nil, BannerEvents.notViewedYet(bannerId) else { return }
        let id = bannerId
        pending = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
            BannerEvents.sendView(id)
        }
    }

    private func cancel() {
        pending?.cancel()
        pending = nil
    }
}

extension View {
    /// Засчитывать показ баннера (≥ 50 % на экране ≥ 1 с, раз за запуск).
    func trackBannerView(_ id: Int) -> some View { modifier(BannerViewTracker(bannerId: id)) }
}
