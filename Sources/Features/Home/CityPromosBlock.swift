//
//  CityPromosBlock.swift — «Акции в городе» на Главной (kM_ios_promos).
//  Круг Н: GET /api/v1/city-promos?city_id=&limit=12 (CityPromosAPI, ETag/304), порядок — как отдал сервер.
//  Запасной путь (старый сервер: 404 / не JSON): GET /api/v1/city-map?layers=promos (CityMapAPI.fetch):
//  открытые первыми, затем по дате окончания; не больше 12.
//  Нет акций / ошибка / карта выключена — блок не рисуется.
//

import SwiftUI

struct CityPromosBlock: View {
    let cityId: Int?
    let onOpenShop: (String) -> Void

    @ObservedObject private var features = FeaturesStore.shared
    @State private var items: [CityPromoItem] = []
    /// Круг У: город, для которого лежат items.
    @State private var itemsCity: Int?

    private var taskKey: String { "\(cityId ?? 0)" }

    var body: some View {
        // Круг У: VStack, а не Group — .task один на контейнер, смена ветки не перезапускает загрузку.
        VStack(spacing: 0) {
            if items.isEmpty {
                // Не пусто: на «ничего» .task не срабатывает — блок так и не грузился бы.
                Color.clear.frame(height: 0)
            } else {
                content
            }
        }
        .task(id: taskKey) { await load() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Акции в городе").font(YMFont.headline).foregroundStyle(YMColor.text)
                Spacer(minLength: 0)
                if features.current.cityMap {
                    NavigationLink { CityMapView(promoOnly: true) } label: {
                        Text("Все").font(YMFont.subhead).foregroundStyle(YMColor.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, YMSpace.xl)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(items) { s in
                        card(s)
                    }
                }
                .padding(.horizontal, YMSpace.xl)
            }
        }
        .padding(.top, 12)
    }

    private func card(_ s: CityPromoItem) -> some View {
        Button { Haptics.light(); open(s) } label: { cardBody(s) }
            .buttonStyle(.plain)
    }

    private func open(_ s: CityPromoItem) {
        if !s.slug.isEmpty { onOpenShop(s.slug) }
    }

    private func cardBody(_ s: CityPromoItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                logo(s)
                Text(s.name)
                    .font(YMFont.subhead).foregroundStyle(YMColor.text)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Text(s.title)
                .font(YMFont.caption).foregroundStyle(YMColor.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            let until = untilText(s.until)
            if !until.isEmpty {
                Text(until).font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            // Волна 2: расстояние («850 м», «1,2 км») — только если сервер его прислал.
            if let dist = CityPromoDistance.text(s.distanceM) {
                Text(dist).font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: 220, alignment: .topLeading)
        .frame(minHeight: 120, alignment: .topLeading)
        .ymCard(radius: 16)
        .contentShape(Rectangle())
    }

    private func logo(_ s: CityPromoItem) -> some View {
        ZStack {
            Circle().fill(YMUi.accentFill)
            Text(String(s.name.prefix(1)).uppercased())
                .font(.system(size: 14, weight: .heavy)).foregroundStyle(YMPalette.goldInk)
            if let url = API.imageURL(s.logo) {
                CachedAsyncImage(url: url, maxPixel: 200) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        Color.clear
                    }
                }
                .clipShape(Circle())
            }
        }
        .frame(width: 36, height: 36)
    }

    /// «до 12 дек»; нет даты или не разобралась — пусто.
    private func untilText(_ iso: String?) -> String {
        guard let d = CityJSON.date(iso) else { return "" }
        return "до \(Self.untilFormatter.string(from: d))"
    }

    private static let untilFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMM"
        return f
    }()

    private func load() async {
        let cid = cityId
        // Круг У: другой город — акции прежнего скрываем сразу, до ответа.
        if itemsCity != cid { items = [] }
        // Новая лёгкая ручка; nil — старый сервер / сбой → прежний путь через карту.
        // Волна 2: координаты адреса доставки, если они известны (гость / нет точки — как раньше).
        let geo = await DeliveryGeo.resolve()
        if Task.isCancelled { return }
        if let fresh = await CityPromosAPI.fetch(cityId: cid, limit: 12, lat: geo?.lat, lng: geo?.lng) {
            if Task.isCancelled { return }
            items = fresh
            itemsCity = cid
            return
        }
        if Task.isCancelled { return }
        do {
            let d = try await CityMapAPI.fetch(cityId: cid, layers: "promos")
            if Task.isCancelled { return }
            items = Self.pick(d.shops)
            itemsCity = cid
        } catch {
            if Task.isCancelled { return }
            // Сбой: те же акции того же города не стираем (лента не прыгает); другой город — пусто (уже очищено выше).
            if itemsCity != cid { items = [] }
            itemsCity = cid
        }
    }

    /// Только с акцией; открытые сейчас первыми, затем у кого акция кончается раньше; до 12.
    private static func pick(_ shops: [CityMapShop]) -> [CityPromoItem] {
        let withPromo = shops.filter { $0.promo != nil && !$0.slug.isEmpty }
        let sorted = withPromo.sorted { a, b in
            if a.openNow != b.openNow { return a.openNow && !b.openNow }
            let da = CityJSON.date(a.promo?.until) ?? Date.distantFuture
            let db = CityJSON.date(b.promo?.until) ?? Date.distantFuture
            return da < db
        }
        return Array(sorted.prefix(12)).compactMap { CityPromoItem(mapShop: $0) }
    }
}
