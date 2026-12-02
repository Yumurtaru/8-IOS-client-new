import SwiftUI

// Входы в «Мой город» на Главной, плитки «Найти товар / Карта / Чат» на экране «Мой город», строка «Найти в городе» во вкладке «Поиск».
// Видны только при features.city_feed / features.city_find == true (нет ключа или false — ничего не рисуем).

/// Карточка на Главной (под поиском): «Мой город». Поиск по городу, карта и чат — плитки вверху экрана
/// «Мой город» (CityFeedTiles); карточка видна, пока включён хоть один из четырёх разделов.
struct CityHomeCards: View {
    @ObservedObject private var features = FeaturesStore.shared
    let onFeed: () -> Void

    var body: some View {
        if features.current.cityFeed || features.current.cityFind || features.current.cityMap || features.current.cityChat {
            Button { Haptics.light(); onFeed() } label: { feedCard }
                .buttonStyle(.plain)
                .padding(.horizontal, YMSpace.xl)
                .padding(.top, 14)
        }
    }

    private var feedCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(YMUi.accentFill)
                Image(systemName: "building.2.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(YMPalette.goldInk)
            }
            .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 2) {
                Text("Мой город").font(YMFont.headline).foregroundStyle(YMColor.text)
                Text("Новости, карта, чат и поиск по городу")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(YMColor.muted)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
        .contentShape(Rectangle())
    }
}

/// Строка «Найти товар в городе» (Главная и «Поиск»). Сама решает, показываться ли.
struct CityFindRow: View {
    let onTap: () -> Void

    var body: some View {
        Button { Haptics.light(); onTap() } label: {
            HStack(spacing: 12) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(YMColor.accent)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Найти товар в городе").font(YMFont.subhead).foregroundStyle(YMColor.text)
                    Text("Где есть прямо сейчас — и можно забронировать")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(YMColor.muted)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ymCard(radius: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Строка «Найти товар в городе» только при включённом разделе (вкладка «Поиск»).
struct CityFindRowIfEnabled: View {
    @ObservedObject private var features = FeaturesStore.shared
    let onTap: () -> Void

    var body: some View {
        if features.current.cityFind {
            CityFindRow(onTap: onTap)
                .padding(.horizontal, YMSpace.xl)
                .padding(.bottom, YMSpace.sm)
        }
    }
}

/// Ряд плиток вверху экрана «Мой город»: «Найти товар», «Карта», «Чат». Каждая видна по своему флагу
/// features (city_find / city_map / city_chat); все выключены — ряд не рисуется.
struct CityFeedTiles: View {
    @ObservedObject private var features = FeaturesStore.shared

    var body: some View {
        if features.current.cityFind || features.current.cityMap || features.current.cityChat {
            HStack(spacing: 10) {
                if features.current.cityFind {
                    NavigationLink { CityFindView() } label: { tile(icon: "mappin.and.ellipse", title: "Найти товар") }
                        .buttonStyle(.plain)
                }
                if features.current.cityMap {
                    NavigationLink { CityMapView() } label: { tile(icon: "map.fill", title: "Карта") }
                        .buttonStyle(.plain)
                }
                if features.current.cityChat {
                    NavigationLink { ChatRoomsView() } label: { tile(icon: "bubble.left.and.bubble.right.fill", title: "Чат") }
                        .buttonStyle(.plain)
                }
            }
        }
    }

    private func tile(icon: String, title: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(YMColor.accent)
            Text(title)
                .font(YMFont.subhead).foregroundStyle(YMColor.text)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 6).padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 72)
        .ymCard(radius: 16)
        .contentShape(Rectangle())
    }
}
