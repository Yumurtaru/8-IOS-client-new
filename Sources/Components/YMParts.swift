import SwiftUI

/*
 Общие детали редизайна (ТЗ 12.11.2026, раздел 4), этап 3. Делаются один раз и подключаются к экранам
 на следующих этапах (плитка товара, карточка товара, корзина). Только вид: что делают «+»/«−» —
 решает экран, как и раньше (те же вызовы корзины). Зеркало Android — ui/components/YMParts.kt.
*/

/// Круг Х: объявление для VoiceOver (ничего не делает при выключенном VoiceOver).
enum A11yAnnounce {
    static func post(_ text: String) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}

/// Счётчик количества «− 1 +» в серой круглой рамке. `qtyText` — уже отформатированное количество.
/// `onMinus` при количестве 1 — удаление из корзины (так ведёт себя существующая корзина; логики тут нет).
/// `height` — 34 в плитке, 48 в нижней полосе карточки товара.
struct QtyStepper: View {
    let qtyText: String
    var height: CGFloat = 34
    var plusEnabled: Bool = true
    /// Название позиции и признак «последняя штука» — только для VoiceOver (вид не меняют).
    var itemName: String? = nil
    var isLast: Bool = false
    /// Круг Х: степпер только что заменил «+» — фокус VoiceOver переходит на него.
    var focusOnAppear: Bool = false
    /// Круг Х: сообщает плитке, что фокус уже отдан — флаг сбрасывается, чтобы ленивая плитка
    /// не уводила фокус при каждом возврате на экран.
    var onFocusConsumed: () -> Void = {}
    @AccessibilityFocusState private var countFocused: Bool
    let onMinus: () -> Void
    let onPlus: () -> Void

    private var minusLabel: String {
        let base = isLast ? "Удалить из корзины" : "Убрать одну штуку"
        return nameSuffix(base)
    }

    private func nameSuffix(_ base: String) -> String {
        if let n = itemName, !n.isEmpty { return "\(base), \(n)" }
        return base
    }

    var body: some View {
        HStack(spacing: 0) {
            key("minus", label: minusLabel, enabled: true) {
                Haptics.selection()
                // Круг Х: последняя штука — позиция исчезнет, степпер пропадёт; говорим об этом сразу.
                if isLast { A11yAnnounce.post("Удалено из корзины") }
                onMinus()
            }
            Text(qtyText)
                .ymText(YMText.cardPrice)
                .foregroundStyle(YMUi.text)
                .lineLimit(1)
                .frame(minWidth: 18)
                .accessibilityLabel("Количество \(qtyText)")
                .accessibilityFocused($countFocused)
            key("plus", label: nameSuffix("Добавить ещё одну"), enabled: plusEnabled) { Haptics.selection(); onPlus() }
        }
        // minHeight: при крупном шрифте (AX-размеры) капсула растёт вместе с цифрой и
        // значками, а не обрезает их и не наезжает на соседние строки (паритет с Android heightIn).
        .frame(minHeight: height)
        .background(YMUi.stepperBg, in: Capsule())
        // Круг Х: смена количества объявляется («Количество 3»).
        .onChange(of: qtyText) { new in A11yAnnounce.post("Количество \(new)") }
        .onAppear {
            if focusOnAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { countFocused = true }
                onFocusConsumed()
            }
        }
    }

    private func key(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .ymIcon(14, weight: .semibold)
                .foregroundStyle(enabled ? YMUi.text : YMUi.disabledText)
                .frame(minWidth: height, minHeight: height)
                // Зона нажатия не меньше 44 pt (вид не меняется; соседние кнопки разделяет число).
                .contentShape(Rectangle().inset(by: -max(0, (44 - height) / 2)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

/// Вид метки-наклейки на фото товара.
enum StickerKind { case hit, new, deal, property }

/// Метка-наклейка («Хит», «Новинка», «Без сахара»): маленькая плашка, слегка повёрнута (3°), как наклейка.
/// Цвета по ТЗ: «Хит» — красный, «Новинка» — зелёный, свойство — светло-голубой с синим текстом.
struct StickerBadge: View {
    let text: String
    let kind: StickerKind
    var tilt: Bool = true

    var body: some View {
        let colors: (Color, Color) = {
            switch kind {
            case .hit: return (YMUi.badgeHitBg, YMUi.badgeHitText)
            case .new: return (YMUi.badgeNewBg, YMUi.badgeNewText)
            case .deal: return (YMUi.badgeDealBg, YMUi.badgeDealText)
            case .property: return (YMUi.badgePropBg, YMUi.badgePropText)
            }
        }()
        Text(text)
            .ymText(YMText.badge)
            .foregroundStyle(colors.1)
            .lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(colors.0, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .rotationEffect(.degrees(tilt ? -YMForm.badgeTiltDegrees : 0))
    }
}

/// Колонка меток в левом нижнем углу фото: не больше трёх, наклон чередуется — «пачка наклеек».
struct StickerStack: View {
    let items: [(String, StickerKind)]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.prefix(YMForm.maxBadges).enumerated()), id: \.offset) { i, it in
                StickerBadge(text: it.0, kind: it.1, tilt: i % 2 == 0)
            }
        }
    }
}
