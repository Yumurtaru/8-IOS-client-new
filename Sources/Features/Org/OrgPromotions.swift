import SwiftUI

/// Круг И (П-97 №10): акция заведения из карточки `/shops/{slug}` → `promotions[]` (до 5 штук):
/// `{id, title, description, until, until_ts}`. Поля необязательные; нет ключа (старый сервер) — блока нет.
struct ShopPromotion: Codable, Hashable {
    @LenientInt var id: Int?
    @LenientText var title: String?
    @LenientText var description: String?
    /// "ГГГГ-ММ-ДД ЧЧ:ММ:СС" по поясу заведения (или пусто — бессрочно).
    @LenientText var until: String?
    /// Конец акции unix-секундами (nil — бессрочно).
    @LenientInt var untilTs: Int?
}

/// Блок «Акции» на карточке заведения: компактный список «название · описание · до …». Пусто — ничего не рисует.
struct OrgPromotionsCard: View {
    let items: [ShopPromotion]
    let timezone: String?

    private var shown: [ShopPromotion] {
        items.filter { !($0.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// «до 05.12» — в поясе заведения; нет срока — nil.
    private func untilText(_ p: ShopPromotion) -> String? {
        if let ts = p.untilTs, ts >= 1_000_000_000 {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = ShopTime.zone(timezone)
            let c = cal.dateComponents([.day, .month], from: Date(timeIntervalSince1970: TimeInterval(ts)))
            return String(format: "до %02d.%02d", c.day ?? 0, c.month ?? 0)
        }
        let raw = (p.until ?? "").trimmingCharacters(in: .whitespaces)
        guard raw.count >= 10 else { return nil }
        let parts = raw.prefix(10).split(separator: "-")
        guard parts.count == 3 else { return nil }
        return "до \(parts[2]).\(parts[1])"
    }

    var body: some View {
        if shown.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: YMSpace.sm) {
                Text("Акции")
                    .font(YMFont.title3).foregroundStyle(YMColor.text)
                ForEach(Array(shown.enumerated()), id: \.offset) { idx, p in
                    if idx > 0 { Divider().overlay(YMColor.hairline) }
                    row(p)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(YMSpace.lg)
            .ymCard(radius: YMForm.cardRadius)
            .padding(.top, 16)
        }
    }

    private func row(_ p: ShopPromotion) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(p.title ?? "")
                .font(YMFont.headline).foregroundStyle(YMColor.text)
                .fixedSize(horizontal: false, vertical: true)
            if let d = p.description?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                Text(d)
                    .font(YMFont.callout).foregroundStyle(YMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let u = untilText(p) {
                Text(u).font(YMFont.caption).foregroundStyle(YMColor.accent)
            }
        }
    }
}
