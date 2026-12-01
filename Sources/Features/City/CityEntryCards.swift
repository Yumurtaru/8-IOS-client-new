import SwiftUI

// Входы в «Мой город» и «Найти в городе» на Главной и во вкладке «Поиск».
// Видны только при features.city_feed / features.city_find == true (нет ключа или false — ничего не рисуем).

/// Карточки на Главной (под поиском): «Мой город» и «Найти товар в городе».
struct CityHomeCards: View {
    @ObservedObject private var features = FeaturesStore.shared
    let onFeed: () -> Void
    let onFind: () -> Void
    /// А5457: «Карта города» (только при features.city_map).
    var onMap: (() -> Void)? = nil
    /// А5459: «Чат города» (только при features.city_chat).
    var onChat: (() -> Void)? = nil

    var body: some View {
        if features.current.cityFeed || features.current.cityFind || features.current.cityMap || features.current.cityChat {
            VStack(spacing: YMForm.cardGap) {
                if features.current.cityFeed {
                    Button { Haptics.light(); onFeed() } label: { feedCard }
                        .buttonStyle(.plain)
                }
                if features.current.cityFind {
                    CityFindRow(onTap: onFind)
                }
                if features.current.cityMap, let open = onMap {
                    mapRow(open)
                }
                if features.current.cityChat, let open = onChat {
                    chatRow(open)
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, 14)
        }
    }

    private func chatRow(_ open: @escaping () -> Void) -> some View {
        Button { Haptics.light(); open() } label: {
            HStack(spacing: 12) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(YMColor.accent)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Чат города").font(YMFont.subhead).foregroundStyle(YMColor.text)
                    Text("Общение с соседями: объявления, вопросы, новости")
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

    private func mapRow(_ open: @escaping () -> Void) -> some View {
        Button { Haptics.light(); open() } label: {
            HStack(spacing: 12) {
                Image(systemName: "map.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(YMColor.accent)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Карта города").font(YMFont.subhead).foregroundStyle(YMColor.text)
                    Text("Заведения, акции, очереди и события рядом")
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
                Text("Новости, вопросы и опросы жителей")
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
