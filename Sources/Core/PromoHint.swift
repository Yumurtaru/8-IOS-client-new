import SwiftUI

/*
  Подсказка «Ещё 340 ₽ — и скидка 10%» (promo_hints[] в api/cart/promo-preview и api/cart/validate).
  Всё необязательное: старый сервер поля не шлёт. Деньги — Decimal (в JSON строкой "340.00"),
  progress — целое 0..100, kind — просто строка (discount | gift | free_delivery | points | другое).
  Клиент декодирует с convertFromSnakeCase: CodingKeys не нужны (promo_hints -> promoHints).
*/
struct PromoHint: Codable, Hashable, Identifiable {
    @LenientInt var promotionId: Int?
    @LenientText var kind: String?
    @LenientDecimal var threshold: Decimal?
    @LenientDecimal var need: Decimal?
    @LenientDouble var progress: Double?
    @LenientText var reward: String?
    @LenientText var text: String?

    var id: String {
        let k = kind ?? ""
        let t = text ?? ""
        return "\(promotionId ?? 0)-\(k)-\(t)"
    }

    /// Прогресс целым 0..100: дробная часть отбрасывается, мусор -> 0.
    var progressPercent: Int { PromoHintMath.percent(progress) }
    var shownText: String { (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum PromoHintMath {
    static func percent(_ raw: Double?) -> Int {
        guard let v = raw, v.isFinite else { return 0 }
        let f = v.rounded(.down)
        if f < 0 { return 0 }
        if f > 100 { return 100 }
        return Int(f)
    }

    /// Иконка SF Symbols по виду награды; неизвестный kind — ценник.
    static func symbol(_ kind: String?) -> String {
        switch kind ?? "" {
        case "gift": return "gift.fill"
        case "free_delivery": return "shippingbox.fill"
        case "points": return "star.circle.fill"
        default: return "tag.fill"
        }
    }

    /// Только непустые, не больше двух.
    static func visible(_ hints: [PromoHint]?) -> [PromoHint] {
        let ok = (hints ?? []).filter { !$0.shownText.isEmpty }
        return Array(ok.prefix(2))
    }
}

/// Карточки подсказок под суммой. Пусто — ничего не рисуем и места не занимаем.
struct PromoHintCardsView: View {
    let hints: [PromoHint]?
    let newLook: Bool

    var body: some View {
        let shown = PromoHintMath.visible(hints)
        if !shown.isEmpty {
            VStack(spacing: 8) {
                ForEach(shown) { h in
                    PromoHintCardView(hint: h, newLook: newLook)
                }
            }
        }
    }
}

struct PromoHintCardView: View {
    let hint: PromoHint
    let newLook: Bool

    private var fraction: CGFloat { CGFloat(hint.progressPercent) / 100 }
    private var cardFill: Color { newLook ? YMUi.card : YMColor.surface }
    private var radius: CGFloat { newLook ? YMForm.cardRadius : 14 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: PromoHintMath.symbol(hint.kind))
                    .font(.system(size: 18))
                    .foregroundStyle(YMColor.accent)
                Text(hint.shownText)
                    .font(YMFont.caption)
                    .foregroundStyle(newLook ? YMUi.text : YMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            progressBar
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(cardFill, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(hint.shownText)
    }

    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(YMColor.hairline)
                Capsule()
                    .fill(YMColor.accent)
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 4)
        .animation(.easeOut(duration: 0.4), value: hint.progressPercent)
    }
}
