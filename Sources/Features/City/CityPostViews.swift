import SwiftUI

// «Мой город»: карточка поста, опрос «Голос города», сетка фото, аватар.
// Ссылки в тексте НЕ кликабельны (простой Text без разметки).

struct CityAvatar: View {
    let author: FeedAuthor
    var size: CGFloat = 38

    var body: some View {
        ZStack {
            Circle().fill(YMUi.accentFill)
            if author.isCity {
                Image(systemName: "megaphone.fill")
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(YMPalette.goldInk)
            } else {
                Text(String(author.name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.42, weight: .heavy))
                    .foregroundStyle(YMPalette.goldInk)
                if let url = API.imageURL(author.avatarUrl) {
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
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct CityPollView: View {
    let poll: FeedPoll
    let onVote: (Int) -> Void

    private var showResults: Bool { poll.resultsVisible || poll.myVote != nil || poll.closed }

    var body: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            if poll.closed {
                Text("Опрос завершён").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            ForEach(poll.options) { opt in
                if showResults { resultRow(opt) } else { voteButton(opt) }
            }
            if showResults {
                Text(percentsHidden ? (poll.myVote != nil ? "Голос учтён" : "Итоги скрыты") : votesText).font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
        }
    }

    /// Круг Ф: проголосовали, а итоги ещё скрыты (локальный ответ до сервера) — без процентов.
    private var percentsHidden: Bool { !poll.resultsVisible && (poll.myVote != nil || poll.closed) }

    private func resultA11y(_ opt: FeedPollOption) -> String {
        let mine = poll.myVote == opt.id ? ", ваш выбор" : ""
        if percentsHidden { return "\(opt.text)\(mine)" }
        return "\(opt.text), \(opt.percent)%\(mine)"
    }

    private var votesText: String {
        let n = poll.totalVotes
        let word = Money.ruPlural(n, "голос", "голоса", "голосов")
        return "\(n) \(word)"
    }

    private func voteButton(_ opt: FeedPollOption) -> some View {
        Button { onVote(opt.id) } label: {
            Text(opt.text)
                .font(YMFont.body)
                .foregroundStyle(YMColor.text)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .overlay(
                    RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                        .strokeBorder(YMColor.accent.opacity(0.6), lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(poll.closed)
    }

    private func resultRow(_ opt: FeedPollOption) -> some View {
        let mine = poll.myVote == opt.id
        let frac = percentsHidden ? 0 : CGFloat(opt.percent) / 100
        return HStack(spacing: 6) {
            if mine {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(YMColor.accent)
            }
            Text(opt.text).font(YMFont.body).foregroundStyle(YMColor.text)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 6)
            if !percentsHidden {
                Text("\(opt.percent)%").font(YMFont.subhead).foregroundStyle(YMColor.text)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .background(
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                    .fill(YMUi.segmentBg.opacity(0.5))
                GeometryReader { g in
                    RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                        .fill(mine ? YMColor.accent.opacity(0.35) : YMUi.segmentBg)
                        .frame(width: max(8, g.size.width * frac))
                }
            }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(resultA11y(opt))
    }
}

struct CityPhotoGrid: View {
    let photos: [FeedPhoto]
    let onTap: (Int) -> Void

    var body: some View {
        if photos.count == 1 {
            single(photos[0])
        } else if photos.count > 1 {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                ForEach(Array(photos.enumerated()), id: \.offset) { pair in
                    tile(pair.element, index: pair.offset)
                }
            }
        }
    }

    private func single(_ p: FeedPhoto) -> some View {
        var ratio: CGFloat = 1.5
        if let w = p.w, let h = p.h, w > 0, h > 0 {
            ratio = min(1.8, max(0.8, CGFloat(w) / CGFloat(h)))
        }
        return Button { onTap(0) } label: {
            Color.clear
                .aspectRatio(ratio, contentMode: .fit)
                .overlay(image(p, maxPixel: 1200))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Фото")
    }

    private func tile(_ p: FeedPhoto, index: Int) -> some View {
        Button { onTap(index) } label: {
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay(image(p, maxPixel: 600))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Фото \(index + 1)")
    }

    private func image(_ p: FeedPhoto, maxPixel: CGFloat) -> some View {
        CachedAsyncImage(url: API.imageURL(p.card ?? p.thumb ?? p.full), maxPixel: maxPixel) { phase in
            if let img = phase.image {
                img.resizable().scaledToFill()
            } else {
                YMUi.photoBg
            }
        }
    }
}

struct CityPostCard: View, Equatable {
    let post: FeedPost
    /// Не @ObservedObject: любое toast/sheet/metaLoading в CityActions не должно перерисовывать все карточки ленты.
    /// От подписок зависит только `following` — его передаёт экран.
    let actions: CityActions
    var following: Bool = false
    /// Подробный вид: текст целиком, без перехода по тапу.
    var detailed = false
    var onOpen: (() -> Void)? = nil
    let apply: (FeedPost) -> Void
    var onDelete: ((FeedPost) -> Void)? = nil
    @ObservedObject private var features = FeaturesStore.shared

    /// Замыкания не сравниваются: они читают состояние экрана в момент вызова (replace/route/deleteTarget).
    static func == (a: CityPostCard, b: CityPostCard) -> Bool {
        a.post == b.post && a.following == b.following && a.detailed == b.detailed && a.actions === b.actions
    }
    private var canFollow: Bool { post.author.isShop && !post.author.isMe && post.author.id > 0 }
    private var canBlock: Bool { !post.author.isMe && !post.author.isCity }

    var body: some View {
        VStack(alignment: .leading, spacing: YMSpace.md) {
            header
            statusBanner
            outageBanner
            content
            placeRow
            footer
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
    }

    // ── Шапка ──
    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            CityAvatar(author: post.author)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(post.author.name).font(YMFont.subhead).foregroundStyle(YMColor.text).lineLimit(1)
                    if let b = post.author.badge, !b.isEmpty {
                        Text(b)
                            .ymText(YMText.badge)
                            .foregroundStyle(YMPalette.goldInk)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(YMUi.accentFill, in: Capsule())
                    }
                }
                Text(subtitle).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            if post.pinned {
                HStack(spacing: 3) {
                    Image(systemName: "pin.fill")
                    Text("Закреплено")
                }
                .font(YMFont.caption2)
                .foregroundStyle(YMColor.muted)
            }
            if canFollow {
                Button { actions.toggleFollow(shopId: post.author.id) } label: {
                    Text(following ? "Вы подписаны" : "Подписаться")
                        .ymText(YMText.badge)
                        .foregroundStyle(following ? YMColor.muted : YMPalette.goldInk)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(following ? YMUi.segmentBg : YMUi.accentFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            menu
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        let ago = CityJSON.ago(post.createdAt)
        if !ago.isEmpty { parts.append(ago) }
        if !post.topicLabel.isEmpty { parts.append(post.topicLabel) }
        if post.editedAt != nil { parts.append("изменено") }
        return parts.joined(separator: " · ")
    }

    private var shareURL: URL? {
        guard let s = post.shareUrl, !s.isEmpty else { return nil }
        if s.hasPrefix("/") { return URL(string: API.base + s) }
        return URL(string: s)
    }

    private var menu: some View {
        Menu {
            if let u = shareURL {
                ShareLink(item: u) { Label("Поделиться", systemImage: "square.and.arrow.up") }
            }
            if post.canEdit {
                Button { actions.openCompose(editing: post) } label: { Label("Изменить", systemImage: "pencil") }
            }
            if post.canDelete {
                Button(role: .destructive) { onDelete?(post) } label: { Label("Удалить", systemImage: "trash") }
            }
            if !post.author.isMe {
                Button { actions.askReport(post: true, id: post.id) } label: {
                    Label("Пожаловаться", systemImage: "exclamationmark.bubble")
                }
            }
            if canBlock {
                Button(role: .destructive) { actions.askBlock(post.author) } label: {
                    Label("Заблокировать автора", systemImage: "hand.raised")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(YMColor.muted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Ещё")
    }

    // ── Плашка статуса (видит только автор) ──
    @ViewBuilder private var statusBanner: some View {
        if post.status == "pending" {
            banner("На проверке. Запись появится в ленте после проверки", YMColor.statusPending)
        } else if post.status == "rejected" {
            banner(rejectedText, YMColor.statusCancel)
        } else if post.status == "hidden" {
            banner(hiddenText, YMColor.statusCancel)
        }
    }

    private var hiddenText: String {
        let why = post.rejectReason ?? ""
        if why.isEmpty { return "Скрыто модератором" }
        return "Скрыто модератором. Причина: \(why)"
    }

    private var rejectedText: String {
        let why = post.rejectReason ?? ""
        if why.isEmpty { return "Отклонено" }
        return "Отклонено: \(why)"
    }

    private func banner(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(YMFont.caption)
            .foregroundStyle(color)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // ── А5457: отключение и место на карте ──
    @ViewBuilder private var outageBanner: some View {
        if let o = post.outage {
            banner(CityMapText.outageLine(kind: o.kind, from: o.from, to: o.to), YMColor.statusPending)
        }
    }

    @ViewBuilder private var placeRow: some View {
        if let pl = post.place {
            HStack(spacing: 8) {
                Text("📍 \(pl.caption)")
                    .font(YMFont.subhead)
                    .foregroundStyle(YMColor.text)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if features.current.cityMap {
                    NavigationLink {
                        CityMapView(focus: pl, postId: post.id)
                    } label: {
                        Text("На карте").font(YMFont.subhead).foregroundStyle(YMColor.accent)
                    }
                } else {
                    Button { CityMapLinks.show(lat: pl.lat, lng: pl.lng, label: pl.caption) } label: {
                        Text("На карте").font(YMFont.subhead).foregroundStyle(YMColor.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // ── Текст, опрос, фото ──
    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: YMSpace.md) {
            if !post.text.isEmpty {
                Text(post.text)
                    .font(post.poll != nil ? YMFont.headline : YMFont.body)
                    .foregroundStyle(YMColor.text)
                    .lineLimit(detailed ? nil : 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { onOpen?() }
                    .accessibilityAddTraits(onOpen != nil ? .isButton : [])
            }
            if let poll = post.poll {
                CityPollView(poll: poll, onVote: { optionId in
                    actions.vote(post, optionId: optionId, apply: apply)
                })
            }
            if !post.photos.isEmpty {
                CityPhotoGrid(photos: post.photos, onTap: { idx in
                    actions.openPhotos(post.photos, start: idx)
                })
            }
        }
    }

    // ── Низ: лайк, комментарии ──
    private var footer: some View {
        HStack(spacing: YMSpace.xl) {
            Button { actions.toggleLike(post, apply: apply) } label: {
                HStack(spacing: 5) {
                    Image(systemName: post.liked ? "heart.fill" : "heart")
                        .foregroundStyle(post.liked ? YMColor.statusCancel : YMColor.muted)
                    Text("\(post.likesCount)").font(YMFont.subhead).foregroundStyle(YMColor.text)
                }
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!post.isPublished)
            .accessibilityLabel(post.liked ? "Убрать отметку" : "Нравится")
            .accessibilityValue("\(post.likesCount)")

            Button { onOpen?() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "bubble.left").foregroundStyle(YMColor.muted)
                    Text("\(post.commentsCount)").font(YMFont.subhead).foregroundStyle(YMColor.text)
                }
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(onOpen == nil)
            .accessibilityLabel("Комментарии")
            .accessibilityValue("\(post.commentsCount)")
            Spacer(minLength: 0)
        }
    }
}
