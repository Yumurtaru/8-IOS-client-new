import SwiftUI

//
//  MyReviewsView.swift — «Мои отзывы» (П-95). Профиль → «Мои отзывы».
//  GET api/v1/profile/reviews (Bearer): id, rating_overall, text, photos_json, status (модерация),
//  created_at, order_id, shop_name, reply (ответ продавца | null). Декодер convertFromSnakeCase.
//  Старый сервер (404) — экран честно пишет ошибку с «Повторить»; ничего не падает.
//

// MARK: - Модели (толерантно: числа строками, reply строкой или объектом, photos_json строкой JSON или массивом)

/// Текст, который сервер может прислать строкой или объектом {text|reply|body|message}.
struct MyReviewFlexText: Decodable {
    let text: String?
    init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            text = s
        } else if let c = try? decoder.container(keyedBy: Keys.self) {
            text = [Keys.text, .reply, .body, .message].compactMap { try? c.decode(String.self, forKey: $0) }.first
        } else {
            text = nil
        }
    }
    private enum Keys: String, CodingKey { case text, reply, body, message }
}

/// Список строк: массив или строка с JSON-массивом внутри (photos_json).
struct MyReviewFlexList: Decodable {
    let items: [String]
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let a = try? c.decode([String].self) {
            items = a
        } else if let s = try? c.decode(String.self), let d = s.data(using: .utf8),
                  let a = try? JSONDecoder().decode([String].self, from: d) {
            items = a
        } else {
            items = []
        }
    }
}

struct MyReviewItem: Decodable {
    @LenientInt var id: Int?
    @LenientDouble var ratingOverall: Double?
    var text: String?
    var photosJson: MyReviewFlexList?
    var status: String?
    var createdAt: String?
    @LenientInt var orderId: Int?
    var shopName: String?
    var reply: MyReviewFlexText?
    /// Круг И (П-97): причина решения модератора (moderation_note). Нет — nil.
    @LenientText var moderationNote: String?

    var rowId: Int { id ?? 0 }
    var replyText: String? {
        let t = (reply?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
    var photos: [String] { photosJson?.items ?? [] }
}

// MARK: - Чистая логика

enum MyReviewsLogic {
    static func valid(_ list: [MyReviewItem]) -> [MyReviewItem] { list.filter { $0.rowId > 0 } }

    static func merge(_ current: [MyReviewItem], _ incoming: [MyReviewItem]) -> [MyReviewItem] {
        var seen = Set<Int>()
        var out: [MyReviewItem] = []
        for x in current + incoming where seen.insert(x.rowId).inserted { out.append(x) }
        return out
    }

    /// Статус модерации по-русски; незнакомый статус — nil (ничего не выдумываем).
    static func statusTitle(_ s: String?) -> String? {
        switch (s ?? "").lowercased() {
        case "pending", "new", "moderation": return "На модерации"
        case "approved", "published", "visible": return "Опубликован"
        case "rejected", "hidden", "declined": return "Отклонён модератором"
        default: return nil
        }
    }

    static func isBad(_ s: String?) -> Bool { statusTitle(s) == "Отклонён модератором" }
    static func isGood(_ s: String?) -> Bool { statusTitle(s) == "Опубликован" }

    /// "2026-12-02 14:05:00" / "2026-12-02T14:05:00+03:00" → «2 декабря, 14:05».
    static func whenLabel(_ raw: String?) -> String {
        let s = (raw ?? "").trimmingCharacters(in: .whitespaces)
        guard s.count >= 10 else { return s }
        let date = String(s.prefix(10))
        var time = ""
        if s.count >= 16 {
            let idx = s.index(s.startIndex, offsetBy: 11)
            time = String(s[idx...].prefix(5))
        }
        return MyReservationsLogic.whenLabel(date, time)
    }

    static func stars(_ r: Double?) -> String {
        let n = max(0, min(5, Int((r ?? 0).rounded())))
        return String(repeating: "★", count: n) + String(repeating: "☆", count: 5 - n)
    }
}

// MARK: - Экран

struct MyReviewsView: View {
    @State private var rows: [MyReviewItem]? = nil
    @State private var error: String?
    @State private var hasMore = false
    @State private var nextPage = 2
    @State private var gen = 0
    @State private var moreBusy = false
    @State private var toast: String?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: YMSpace.md) {
                content
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Мои отзывы")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder private var content: some View {
        if !Session.shared.isLoggedIn {
            Text("Войдите, чтобы увидеть свои отзывы").font(YMFont.body).foregroundStyle(YMColor.muted)
        } else if let list = rows {
            if let t = toast {
                Text(t).font(YMFont.callout).foregroundStyle(YMColor.muted)
            }
            if list.isEmpty {
                Text("Вы пока не оставляли отзывов. Отзыв можно написать после заказа — в карточке заказа.")
                    .font(YMFont.body).foregroundStyle(YMColor.muted).padding(.top, YMSpace.lg)
            } else {
                ForEach(list, id: \.rowId) { r in card(r) }
                if hasMore {
                    Button { Task { await loadMore() } } label: { Text(moreBusy ? "Загружаем…" : "Показать ещё") }
                        .buttonStyle(YMSecondaryButtonStyle())
                        .disabled(moreBusy)
                }
            }
        } else if let e = error {
            ErrorRetryView(message: e) { Task { await load() } }
        } else {
            Text("Загружаем отзывы…").font(YMFont.body).foregroundStyle(YMColor.muted)
        }
    }

    private func statusColor(_ s: String?) -> Color {
        if MyReviewsLogic.isBad(s) { return YMColor.statusCancel }
        if MyReviewsLogic.isGood(s) { return YMColor.statusDone }
        return YMColor.accent
    }

    @ViewBuilder private func card(_ r: MyReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text((r.shopName ?? "").isEmpty ? "Заведение" : (r.shopName ?? ""))
                        .ymFont(17, weight: .semibold).foregroundStyle(YMColor.text).lineLimit(2)
                    Text(MyReviewsLogic.stars(r.ratingOverall))
                        .font(YMFont.body).foregroundStyle(YMColor.accent)
                        .accessibilityLabel("Оценка \(Int((r.ratingOverall ?? 0).rounded())) из 5")
                }
                Spacer(minLength: 0)
                if let st = MyReviewsLogic.statusTitle(r.status) {
                    Text(st)
                        .ymFont(10.5, weight: .bold)
                        .foregroundStyle(statusColor(r.status))
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(statusColor(r.status).opacity(0.16), in: Capsule())
                }
            }
            if let t = r.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                Text(t).font(YMFont.body).foregroundStyle(YMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            photosRow(r)
            let meta = metaLine(r)
            if !meta.isEmpty {
                Text(meta).font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            if let note = r.moderationNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty, MyReviewsLogic.isBad(r.status) {
                Text("Причина: \(note)")
                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reply = r.replyText {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ответ заведения").font(YMFont.caption).foregroundStyle(YMColor.muted)
                    Text(reply).font(YMFont.callout).foregroundStyle(YMColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
    }

    @ViewBuilder private func photosRow(_ r: MyReviewItem) -> some View {
        let list = Array(r.photos.prefix(4))
        if !list.isEmpty {
            HStack(spacing: 6) {
                ForEach(list, id: \.self) { p in
                    if let url = API.imageURL(p) {
                        CachedAsyncImage(url: url, maxPixel: 200) { phase in
                            if let img = phase.image { img.resizable().scaledToFill() } else { YMColor.surface2 }
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .accessibilityHidden(true)
        }
    }

    private func metaLine(_ r: MyReviewItem) -> String {
        var bits: [String] = []
        let d = MyReviewsLogic.whenLabel(r.createdAt)
        if !d.isEmpty { bits.append(d) }
        if let o = r.orderId, o > 0 { bits.append("заказ №\(o)") }
        return bits.joined(separator: " · ")
    }

    // MARK: Загрузка

    private func load() async {
        guard Session.shared.isLoggedIn else { return }
        gen += 1
        let my = gen
        moreBusy = false
        do {
            let p: Page<MyReviewItem> = try await API.shared.page("api/v1/profile/reviews", query: ["page": "1"])
            if my != gen || Task.isCancelled { return }
            rows = MyReviewsLogic.merge([], MyReviewsLogic.valid(p.items))
            hasMore = p.hasMore
            nextPage = 2
            error = nil
            toast = nil
        } catch {
            if my != gen || Task.isCancelled { return }
            if rows == nil { self.error = error.userMessage ?? "Не удалось загрузить отзывы" }
            else { toast = error.userMessage ?? "Не удалось обновить отзывы" }
        }
    }

    private func loadMore() async {
        if moreBusy || !hasMore { return }
        moreBusy = true
        let my = gen
        let page = nextPage
        do {
            let p: Page<MyReviewItem> = try await API.shared.page("api/v1/profile/reviews", query: ["page": "\(page)"])
            if my != gen { return }
            rows = MyReviewsLogic.merge(rows ?? [], MyReviewsLogic.valid(p.items))
            hasMore = p.hasMore && !p.items.isEmpty
            nextPage = page + 1
        } catch {
            if my == gen { toast = error.userMessage ?? "Не удалось загрузить ещё" }
        }
        if my == gen { moreBusy = false }
    }
}
