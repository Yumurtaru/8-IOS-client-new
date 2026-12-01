import SwiftUI

//
//  ShopPhotoViewer.swift — фото товара и фото отзывов на весь экран.
//  Листание (TabView), щипок до 4×, двойной тап — приблизить / вернуть,
//  перетаскивание приближенного фото. Пока фото приближено, свайп двигает
//  фото, а не листает (жест с приоритетом включается только при зуме).
//  Круг А (shop), 02.12.2026. Без сервера.
//

/// Что открыть во весь экран: адреса фото и с какого начать.
struct ShopPhotoViewerItem: Identifiable {
    let id = UUID()
    let urls: [URL]
    let start: Int
}

struct ShopPhotoViewer: View {
    let urls: [URL]
    let start: Int
    @State private var index = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            TabView(selection: $index) {
                ForEach(Array(urls.enumerated()), id: \.offset) { pair in
                    ShopZoomablePhoto(url: pair.element)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Фото \(pair.offset + 1) из \(urls.count)")
                        .accessibilityAddTraits(.isImage)
                        .tag(pair.offset)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            HStack {
                if urls.count > 1 {
                    Text("\(index + 1) из \(urls.count)")
                        .ymFont(14, weight: .semibold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.white.opacity(0.18), in: Capsule())
                        .accessibilityHidden(true)
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .ymIcon(16, weight: .semibold)
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.white.opacity(0.18), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Закрыть")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .onAppear { index = min(max(0, start), max(0, urls.count - 1)) }
    }
}

/// Одно фото с зумом. Состояние зума своё у каждой страницы и сбрасывается при уходе.
struct ShopZoomablePhoto: View {
    let url: URL
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Режим жестов меняется только по окончании жеста (lastScale), иначе смена маски
    /// посреди щипка обрывала бы его.
    private var zoomed: Bool { lastScale > 1.01 }

    var body: some View {
        GeometryReader { geo in
            CachedAsyncImage(url: url, maxPixel: 2400) { phase in
                if let img = phase.image {
                    img.resizable().scaledToFit()
                } else if phase.error != nil {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .ymIcon(34).foregroundStyle(Color.white.opacity(0.7))
                        Text("Не удалось загрузить фото")
                            .ymFont(14).foregroundStyle(Color.white.opacity(0.7))
                    }
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .scaleEffect(scale)
            .offset(offset)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { toggleZoom(geo.size) }
            // Без зума: щипок, а свайп листает фото. С зумом: щипок и перетаскивание вместе
            // и главнее листания.
            .gesture(pinch(geo.size), including: zoomed ? .subviews : .all)
            .highPriorityGesture(pan(geo.size).simultaneously(with: pinch(geo.size)),
                                 including: zoomed ? .all : .subviews)
        }
        .onDisappear { reset(animated: false) }
    }

    private func pinch(_ size: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { v in scale = min(max(lastScale * v, 1), 4) }
            .onEnded { _ in
                if scale <= 1.01 { reset(animated: true) } else {
                    lastScale = scale
                    offset = clamped(offset, size)
                    lastOffset = offset
                }
            }
    }

    private func pan(_ size: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { v in
                offset = CGSize(width: lastOffset.width + v.translation.width,
                                height: lastOffset.height + v.translation.height)
            }
            .onEnded { _ in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { offset = clamped(offset, size) }
                lastOffset = offset
            }
    }

    private func toggleZoom(_ size: CGSize) {
        if zoomed { reset(animated: true); return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { scale = 2.5 }
        lastScale = 2.5
    }

    private func reset(animated: Bool) {
        withAnimation(animated && !reduceMotion ? .easeOut(duration: 0.25) : nil) {
            scale = 1; offset = .zero
        }
        lastScale = 1; lastOffset = .zero
    }

    /// Фото не уезжает за край дальше, чем позволяет увеличение.
    private func clamped(_ o: CGSize, _ size: CGSize) -> CGSize {
        let mx = max(0, (size.width * scale - size.width) / 2)
        let my = max(0, (size.height * scale - size.height) / 2)
        return CGSize(width: min(max(o.width, -mx), mx), height: min(max(o.height, -my), my))
    }
}
