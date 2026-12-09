import SwiftUI

/// Дизайнерская заглушка фото: градиентный прямоугольник с монопометкой «ФОТО»/«ОБЛОЖКА».
/// Реальные изображения приходят из API (см. API.imageURL). Если url есть — грузим через
/// AsyncImage поверх плейсхолдера; placeholder виден во время загрузки и при ошибке.
struct PhotoPlaceholder: View {
    var url: URL? = nil
    var label: String = "ФОТО"
    var radius: CGFloat = YMRadius.card
    /// Индекс для детерминированного выбора тона градиента (карусель выглядит разнообразно).
    var tone: Int = 0
    /// true для фото ТОВАРА: показывать целиком (scaledToFit) на нейтральном фоне, без кадрирования.
    var fit: Bool = false
    /// Предел размера картинки в пикселях (списки — 800; галереи передают 2000).
    var maxPixel: CGFloat = 800
    /// Подпись по центру, когда фото нет вовсе (url == nil), — для товаров
    /// `PhotoPlaceholder.noProductPhoto`. На плитке уже 96pt — прежняя пометка «ФОТО».
    var emptyNote: String? = nil

    /// Паритет с Android (NO_PRODUCT_PHOTO).
    static let noProductPhoto = "Фото товара скоро появится"

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            gradient
            if url == nil, let note = emptyNote {
                GeometryReader { g in
                    if g.size.width >= 96 {
                        noteView(note)
                            .frame(width: g.size.width, height: g.size.height)
                    } else {
                        labelView
                    }
                }
            } else {
                labelView
            }
        }
        .overlay {
            if let url {
                CachedAsyncImage(url: url, maxPixel: maxPixel) { phase in
                    // Под загруженным фото — белый фон (в обеих темах): у товаров с
                    // прозрачным PNG/WebP иначе просвечивала серая заглушка «ФОТО».
                    if case let .success(image) = phase {
                        if fit {
                            ZStack {
                                Color.white
                                image.resizable().scaledToFit()
                            }
                        } else {
                            image.resizable().scaledToFill()
                                .background(Color.white)
                        }
                    }
                }
            }
        }
        .ymClip(radius: radius)
        // КРИТИЧНО. Картинка внутри — .scaledToFill(), то есть её РЕАЛЬНЫЙ размер
        // заметно больше рамки: квадратное фото товара в полосе 120pt по высоте
        // вылезает больше чем на сотню точек вверх и вниз. clipShape и clipped()
        // обрезают только РИСОВАНИЕ — область нажатия остаётся по полному размеру
        // картинки. Из-за этого карточка «ловила» тапы далеко за своими границами:
        // нажатие на сегмент «Организации» над списком попадало в первую карточку
        // товара и открывало её вместо переключения вкладки.
        // contentShape задаёт область нажатия ровно по видимому прямоугольнику.
        .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    private var labelView: some View {
        Text(label)
            .ymFont(9, weight: .semibold, design: .monospaced)
            .tracking(0.5)
            .foregroundStyle(.white.opacity(0.45))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(10)
            .accessibilityHidden(true)
    }

    private func noteView(_ note: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: 22, weight: .regular))
                .accessibilityHidden(true)
            Text(note)
                .ymFont(12, weight: .medium)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(YMUi.textSecondary)
        .padding(10)
    }

    // Палитры — один раз на приложение: раньше 16 цветов разбирались из hex
    // (Scanner на каждый) при КАЖДОЙ перерисовке каждой карточки со фото —
    // в длинных списках это заметная доля работы на главном потоке.
    private static let darkTones: [[Color]] = [
        [Color(hex: "#33302B"), Color(hex: "#2E322E")],
        [Color(hex: "#3A342A"), Color(hex: "#342E30")],
        [Color(hex: "#2E322E"), Color(hex: "#302F36")],
        [Color(hex: "#342E30"), Color(hex: "#33302B")]
    ]
    private static let lightTones: [[Color]] = [
        [Color(hex: "#EBE3D2"), Color(hex: "#E4E8DE")],
        [Color(hex: "#E9DFC9"), Color(hex: "#EFE6DC")],
        [Color(hex: "#E4E8DE"), Color(hex: "#E6E7EE")],
        [Color(hex: "#EFE6DC"), Color(hex: "#EBE3D2")]
    ]

    private var gradient: LinearGradient {
        let pool = scheme == .dark ? Self.darkTones : Self.lightTones
        // abs: отрицательный tone (id-заглушка) давал индекс < 0 — вылет.
        let pair = pool[abs(tone % pool.count)]
        return LinearGradient(colors: pair, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

private extension View {
    /// Скругление фото; при радиусе 0 — обычная прямоугольная обрезка (дешевле маски со скруглением).
    @ViewBuilder func ymClip(radius: CGFloat) -> some View {
        if radius <= 0 {
            self.clipped()
        } else {
            self.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
    }
}
