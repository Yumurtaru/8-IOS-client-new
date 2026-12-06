import SwiftUI

/// П-112: заглушка «Заведение недоступно» (сервер ответил 403 shop_blocked).
/// Без «Повторить» и без причины; только кнопка выхода.
struct ShopBlockedView: View {
    var buttonTitle: String = "Назад"
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: YMSpace.md) {
            Image(systemName: "storefront")
                .ymIcon(34, weight: .semibold)
                .foregroundStyle(YMColor.muted)
            Text("Заведение недоступно")
                .font(YMFont.callout)
                .foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
            Button(buttonTitle) { onBack() }
                .buttonStyle(YMSecondaryButtonStyle())
                .frame(maxWidth: 200)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, YMSpace.xxxl)
        .accessibilityElement(children: .contain)
    }
}
