import SwiftUI
import CoreLocation

// «Мой город»: выбор места для записи (А5457). Карта с маркером по центру экрана:
// человек двигает карту, нажимает «Готово» — берётся координата центра. «Где я» — по нажатию.

struct CityPlacePickerView: View {
    /// Уже выбранное место (при правке) — карта открывается на нём.
    var initial: FeedPlace? = nil
    let onDone: (Double, Double) -> Void

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var features = FeaturesStore.shared
    @ObservedObject private var session = Session.shared
    @StateObject private var locator = CityLocator()

    @State private var startLat: Double?
    @State private var startLng: Double?
    @State private var startZoom = 12.0
    @State private var center: CLLocationCoordinate2D?
    @State private var command: CityMapCommand?
    @State private var commandSeq = 0
    @State private var userCoord: CLLocationCoordinate2D?
    @State private var failed = false
    @State private var hint: String?

    private var styleURL: URL { CityMapAPI.styleURL(features.current.cityMapStyle) }

    var body: some View {
        ZStack {
            mapLayer
            if startLat != nil {
                Image(systemName: "mappin")
                    .font(.system(size: 36, weight: .bold))
                    .foregroundStyle(YMColor.statusCancel)
                    .shadow(color: Color.black.opacity(0.3), radius: 3, y: 2)
                    .offset(y: -18)
                    .allowsHitTesting(false)
                controls
            }
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Место на карте")
        .navigationBarTitleDisplayMode(.inline)
        .task { await prepare() }
        .onChange(of: locator.stamp) { _ in onLocated() }
        .onChange(of: locator.denied) { v in
            if v { hint = "Нет доступа к геолокации. Разрешите её в Настройках" }
        }
    }

    @ViewBuilder private var mapLayer: some View {
        if let la = startLat, let lo = startLng {
            CityMapCanvas(
                styleURL: styleURL,
                startLat: la, startLng: lo, startZoom: startZoom,
                userCoordinate: userCoord,
                command: command,
                clustering: false,
                onCenterChange: { c in center = c }
            )
            .ignoresSafeArea(edges: .bottom)
        } else if failed {
            ErrorRetryView(message: "Не удалось загрузить карту") { retry() }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 0)
            if let h = hint {
                Text(h)
                    .font(YMFont.caption).foregroundStyle(Color.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.75), in: Capsule())
            }
            HStack {
                Spacer(minLength: 0)
                Button { Haptics.light(); locator.request() } label: {
                    Image(systemName: "location.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(YMColor.accent)
                        .frame(width: 46, height: 46)
                        .background(YMColor.surface, in: Circle())
                        .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Где я")
            }
            Button { done() } label: { Text("Готово") }
                .buttonStyle(YMPrimaryButtonStyle())
        }
        .padding(.horizontal, YMSpace.lg)
        .padding(.bottom, 44)
    }

    private func done() {
        let c = center ?? CLLocationCoordinate2D(latitude: startLat ?? 0, longitude: startLng ?? 0)
        onDone(c.latitude, c.longitude)
        dismiss()
    }

    private func onLocated() {
        guard let la = locator.lat, let lo = locator.lng else { return }
        userCoord = CLLocationCoordinate2D(latitude: la, longitude: lo)
        commandSeq += 1
        command = CityMapCommand(id: commandSeq, lat: la, lng: lo, zoom: 16)
    }

    private func retry() {
        failed = false
        Task { @MainActor in await prepare() }
    }

    private func prepare() async {
        if startLat != nil { return }
        if let p = initial {
            startLat = p.lat
            startLng = p.lng
            startZoom = 16
            center = p.coordinate
            return
        }
        do {
            let d = try await CityMapAPI.fetch(cityId: session.cityId)
            if let la = d.centerLat, let lo = d.centerLng {
                startLat = la
                startLng = lo
                startZoom = d.zoom
            } else {
                startLat = 55.7558
                startLng = 37.6173
                startZoom = 10
            }
            if let la = startLat, let lo = startLng {
                center = CLLocationCoordinate2D(latitude: la, longitude: lo)
            }
        } catch {
            failed = true
        }
    }
}
