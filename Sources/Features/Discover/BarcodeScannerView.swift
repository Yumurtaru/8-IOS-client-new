import SwiftUI
import AVFoundation
import Vision
import VisionKit

/// Сканер штрихкодов на VisionKit (iOS 16). Кнопку показываем только при isAvailable.
enum BarcodeScanner {
    /// Телефон умеет сканировать, камера разрешена и не запрещена родительским контролем.
    /// @MainActor: DataScannerViewController.isSupported/isAvailable изолированы главным потоком (Swift 6 / Xcode 26 —
    /// ошибка сборки из неизолированного контекста). Вызывается из body экрана — он и так на главном потоке.
    /// Круг Е (permissions №1): значок сканера зависит только от поддержки устройства. Отказ в камере
    /// не прячет значок молча, а показывает на экране сканера «Нет доступа к камере · Открыть настройки».
    @MainActor static var isAvailable: Bool {
        if #available(iOS 16.0, *) {
            return DataScannerViewController.isSupported
        }
        return false
    }

    /// Открыть системные настройки приложения (без одиночного open(url) в async-контексте).
    @MainActor static func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}

/// Доступ к камере для экрана сканера.
enum BarcodeCameraAccess {
    case granted
    case denied
}

/// Экран сканера: камера + подсказка + «Закрыть». Найденный код возвращается через onCode, экран закрывается.
struct BarcodeScannerScreen: View {
    let onCode: (String) -> Void
    /// П-84: «Добавить чек» сканирует QR (.qr); по умолчанию — штрихкоды товара, как раньше.
    var symbologies: [VNBarcodeSymbology]? = nil
    var hint: String = "Наведите камеру на штрихкод товара"
    @Environment(\.dismiss) private var dismiss
    @State private var access: BarcodeCameraAccess? = BarcodeScannerScreen.currentAccess()

    /// nil — ещё не спрашивали (запрос сделает .task до показа камеры).
    nonisolated private static func currentAccess() -> BarcodeCameraAccess? {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .granted
        case .notDetermined: return nil
        default: return .denied
        }
    }

    private func requestAccessIfNeeded() async {
        guard access == nil else { return }
        let ok = await AVCaptureDevice.requestAccess(for: .video)
        access = ok ? .granted : .denied
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if access == .denied {
                deniedView
            } else if access == nil {
                Color.black.ignoresSafeArea()
            } else if #available(iOS 16.0, *) {
                BarcodeScannerRepresentable(symbologies: symbologies, onCode: { code in
                    onCode(code)
                    dismiss()
                })
                .ignoresSafeArea()
            } else {
                Color.black.ignoresSafeArea()
            }
            VStack(spacing: 12) {
                if access != .denied {
                    Text(hint)
                        .font(YMFont.callout)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.6), in: Capsule())
                }
                Button("Закрыть") { dismiss() }
                    .font(.custom(YMFont.golosName(.bold), fixedSize: 16))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 12)
                    .background(Color.black.opacity(0.6), in: Capsule())
            }
            .padding(.bottom, 36)
        }
        .background(Color.black.ignoresSafeArea())
        .task { await requestAccessIfNeeded() }
    }

    /// Камера запрещена: объяснение и путь в настройки (как у сканера продавца).
    private var deniedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 40))
                .foregroundStyle(.white.opacity(0.8))
                .accessibilityHidden(true)
            Text("Нет доступа к камере")
                .font(YMFont.headline)
                .foregroundStyle(.white)
            Text("Разрешите камеру в настройках iPhone, чтобы сканировать коды.")
                .font(YMFont.callout)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
            Button("Открыть настройки") { BarcodeScanner.openSettings() }
                .font(.custom(YMFont.golosName(.bold), fixedSize: 16))
                .foregroundStyle(.black)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(Color.white, in: Capsule())
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@available(iOS 16.0, *)
private struct BarcodeScannerRepresentable: UIViewControllerRepresentable {
    let symbologies: [VNBarcodeSymbology]?
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let symbologies: [VNBarcodeSymbology] = self.symbologies ?? [.ean13, .ean8, .upce, .code128, .code39, .itf14]
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: symbologies)],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        if !scanner.isScanning {
            try? scanner.startScanning()
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        private var done = false

        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems { take(item) }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            take(item)
        }

        private func take(_ item: RecognizedItem) {
            guard !done else { return }
            if case .barcode(let code) = item,
               let value = code.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                done = true
                onCode(value)
            }
        }
    }
}
