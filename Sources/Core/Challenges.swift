import SwiftUI

/*
  Волна 2 маркетинга (п.4): челленджи «N заказов за M дней».
    GET  api/v1/challenges[?city_id=]   -> {items:[{id, title, description, orders_required, days_window,
                                            min_order_sum "500.00", reward_points "300.00", ends_at, joined,
                                            orders_done, deadline_at, status, progress 0..100}]}
    POST api/v1/challenges/{id}/join    -> {item:{…}}; 409 challenge_active_exists / challenge_closed; гость 401.
  Всё необязательное: старый сервер ручки не знает (404) — блока «Задания» просто нет.
  Деньги и баллы — Decimal (строкой или числом). Неизвестный status -> безопасный дефолт
  (joined ? active : available). Клиент декодирует с convertFromSnakeCase: CodingKeys не нужны.
*/
struct Challenge: Codable, Hashable {
    @LenientInt var id: Int?
    @LenientText var title: String?
    @LenientText var description: String?
    @LenientInt var ordersRequired: Int?
    @LenientInt var daysWindow: Int?
    @LenientDecimal var minOrderSum: Decimal?
    @LenientDecimal var rewardPoints: Decimal?
    @LenientText var endsAt: String?
    @LenientBool var joined: Bool?
    @LenientInt var ordersDone: Int?
    @LenientText var deadlineAt: String?
    @LenientText var status: String?
    @LenientInt var progress: Int?

    var listId: Int { id ?? 0 }
}

enum ChallengeStatus {
    case available, active, completed, rewarded, expired

    /// Неизвестная или пустая строка -> по признаку участия: участвует — active, иначе available.
    static func from(_ raw: String?, joined: Bool?) -> ChallengeStatus {
        switch (raw ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
        case "available": return .available
        case "active": return .active
        case "completed": return .completed
        case "rewarded": return .rewarded
        case "expired": return .expired
        default: return joined == true ? .active : .available
        }
    }
}

struct ChallengeJoinResp: Decodable {
    var item: Challenge?
    private enum CodingKeys: String, CodingKey { case item }
    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        item = (try? c.decodeIfPresent(Challenge.self, forKey: .item)) ?? nil
    }
}

/// Чистая логика карточки (без UI) — паритет с Android.
enum ChallengeMath {
    static func status(_ c: Challenge) -> ChallengeStatus { ChallengeStatus.from(c.status, joined: c.joined) }

    static func required(_ c: Challenge) -> Int { max(0, c.ordersRequired ?? 0) }

    /// Сделано заказов: не меньше нуля и не больше нужного (если нужное известно).
    static func done(_ c: Challenge) -> Int {
        let d = max(0, c.ordersDone ?? 0)
        let r = required(c)
        return r > 0 ? min(d, r) : d
    }

    /// Прогресс 0..100: значение сервера, а без него — по заказам. Выполненное — 100.
    static func percent(_ c: Challenge) -> Int {
        let s = status(c)
        if s == .completed || s == .rewarded { return 100 }
        if let p = c.progress { return max(0, min(100, p)) }
        let r = required(c)
        if r <= 0 { return 0 }
        return max(0, min(100, done(c) * 100 / r))
    }

    /// «2 из 3»; нужное число неизвестно — пусто.
    static func progressText(_ c: Challenge) -> String {
        let r = required(c)
        if r <= 0 { return "" }
        return "\(done(c)) из \(r)"
    }

    /// «+300 баллов»; нет награды — пусто.
    static func rewardText(_ c: Challenge) -> String {
        guard let p = c.rewardPoints, p > 0 else { return "" }
        return "+\(ReviewRewardText.pointsText(p)) \(ReviewRewardText.pointsWord(p))"
    }

    /// «Заказы от 500 ₽»; порога нет — пусто.
    static func conditionText(_ c: Challenge) -> String {
        guard let m = c.minOrderSum, m > 0 else { return "" }
        return "Заказы от " + Money.format(m)
    }

    /// Целых суток до даты (вверх): 0 — уже прошла.
    static func daysLeft(_ iso: String?, now: Date = Date()) -> Int? {
        guard let d = CityJSON.date(iso) else { return nil }
        let sec = d.timeIntervalSince(now)
        if sec <= 0 { return 0 }
        return Int((sec / 86400).rounded(.up))
    }

    /// «день / дня / дней».
    static func dayWord(_ n: Int) -> String {
        let a = abs(n) % 100
        let b = a % 10
        if a >= 11 && a <= 14 { return "дней" }
        if b == 1 { return "день" }
        if b >= 2 && b <= 4 { return "дня" }
        return "дней"
    }

    /// «Осталось 5 дней» / «Последний день»; для активного — до дедлайна, для доступного — до конца акции.
    /// Статус завершённого/просроченного, нет даты или она прошла — пусто.
    static func timeLeftText(_ c: Challenge, now: Date = Date()) -> String {
        let s = status(c)
        if s != .active && s != .available { return "" }
        let iso = (s == .active ? (c.deadlineAt ?? c.endsAt) : c.endsAt)
        guard let n = daysLeft(iso, now: now), n > 0 else { return "" }
        if n == 1 { return "Последний день" }
        return "Осталось \(n) \(dayWord(n))"
    }

    /// Показываемые: с названием и нужным числом заказов; не больше десяти.
    static func visible(_ list: [Challenge]) -> [Challenge] {
        let ok = list.filter { c in
            let t = (c.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return c.listId > 0 && !t.isEmpty && required(c) > 0
        }
        return Array(ok.prefix(10))
    }
}

enum ChallengesAPI {
    /// nil — старый сервер / сбой (блок не показываем); пустой список — заданий нет.
    static func fetch() async -> [Challenge]? {
        var q: [String: String] = [:]
        if let c = Session.shared.cityId, c > 0 { q["city_id"] = String(c) }
        guard let list: [Challenge] = try? await API.shared.list("api/v1/challenges", query: q) else { return nil }
        return ChallengeMath.visible(list)
    }

    static func join(_ id: Int) async throws -> Challenge? {
        let r: ChallengeJoinResp = try await API.shared.post("api/v1/challenges/\(id)/join")
        return r.item
    }
}

/// Список карточек заданий. standalone — экран «Задания» (с пустым состоянием); иначе блок внутри «Бонусов»:
/// пусто или ошибка — ничего не рисуем и места не занимаем.
struct ChallengesList: View {
    let standalone: Bool

    @State private var items: [Challenge] = []
    @State private var loaded = false
    @State private var joining = Set<Int>()
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: YMSpace.md) {
            if items.isEmpty {
                if standalone && loaded {
                    emptyState
                } else {
                    Color.clear.frame(height: 0)
                }
            } else {
                if !standalone {
                    Text("Задания").font(YMFont.title3).foregroundStyle(YMColor.text)
                        .padding(.top, YMSpace.xs)
                }
                ForEach(items, id: \.listId) { c in
                    card(c)
                }
            }
        }
        .task { await load() }
        .errorToast($message)
    }

    private var emptyState: some View {
        VStack(spacing: YMSpace.sm) {
            Image(systemName: "target").font(.system(size: 34)).foregroundStyle(YMColor.muted)
            Text("Пока нет заданий").font(YMFont.headline).foregroundStyle(YMColor.text)
            Text("Когда появится задание «N заказов за M дней», оно будет здесь.")
                .font(YMFont.callout).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, YMSpace.xxxl)
    }

    private func card(_ c: Challenge) -> some View {
        let st = ChallengeMath.status(c)
        let pct = ChallengeMath.percent(c)
        let reward = ChallengeMath.rewardText(c)
        let cond = ChallengeMath.conditionText(c)
        let left = ChallengeMath.timeLeftText(c)
        let desc = (c.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text(c.title ?? "").font(YMFont.headline).foregroundStyle(YMColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if !reward.isEmpty {
                    Text(reward).font(YMFont.subhead).foregroundStyle(YMColor.accent)
                }
            }
            if !desc.isEmpty {
                Text(desc).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !cond.isEmpty {
                Text(cond).font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            if st == .active || st == .completed || st == .rewarded {
                progressBar(pct)
                HStack {
                    Text(ChallengeMath.progressText(c)).font(YMFont.subhead).foregroundStyle(YMColor.text)
                    Spacer(minLength: 8)
                    if !left.isEmpty {
                        Text(left).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    }
                }
            }
            footer(c, status: st, timeLeft: left)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private func progressBar(_ pct: Int) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(YMColor.hairline)
                Capsule().fill(YMColor.accent)
                    .frame(width: geo.size.width * CGFloat(pct) / 100)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func footer(_ c: Challenge, status st: ChallengeStatus, timeLeft left: String) -> some View {
        switch st {
        case .available:
            HStack {
                if !left.isEmpty {
                    Text(left).font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                Spacer(minLength: 8)
                Button { joinTapped(c) } label: {
                    Text(joining.contains(c.listId) ? "…" : "Участвую")
                        .font(YMFont.subhead).foregroundStyle(YMColor.onAccent)
                        .padding(.horizontal, 18).padding(.vertical, 8)
                        .background(YMColor.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(joining.contains(c.listId))
            }
        case .active:
            Text("Вы участвуете").font(YMFont.caption).foregroundStyle(YMColor.accent)
        case .completed:
            Text("Задание выполнено — баллы придут в течение суток")
                .font(YMFont.caption).foregroundStyle(YMColor.accent)
        case .rewarded:
            Text("Баллы начислены").font(YMFont.caption).foregroundStyle(YMColor.accent)
        case .expired:
            Text("Время вышло").font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
    }

    private func joinTapped(_ c: Challenge) {
        let id = c.listId
        guard id > 0, !joining.contains(id) else { return }
        guard Session.shared.isLoggedIn else { message = "Войдите, чтобы участвовать"; return }
        Haptics.light()
        joining.insert(id)
        Task { await join(id) }
    }

    @MainActor
    private func join(_ id: Int) async {
        do {
            if let upd = try await ChallengesAPI.join(id) {
                var next = upd
                if next.joined == nil { next.joined = true }
                replace(next, id: id)
            } else {
                await reload()
            }
            Haptics.success()
        } catch {
            message = error.userMessage
            // 409 «уже участвуете в другом» / «закрыт» — состояние на сервере другое: перечитываем.
            await reload()
        }
        joining.remove(id)
    }

    @MainActor
    private func replace(_ upd: Challenge, id: Int) {
        var list = items
        if let i = list.firstIndex(where: { $0.listId == id }) {
            // Сервер мог не вернуть id в item — оставляем прежний.
            var n = upd
            if n.id == nil { n.id = id }
            list[i] = n
            items = list
        }
    }

    @MainActor
    private func reload() async {
        if let fresh = await ChallengesAPI.fetch() { items = fresh }
    }

    @MainActor
    private func load() async {
        let fresh = await ChallengesAPI.fetch()
        if Task.isCancelled { return }
        if let f = fresh { items = f }
        loaded = true
    }
}

/// Экран «Задания» (профиль → «Задания», push type=challenge).
struct ChallengesView: View {
    var body: some View {
        ScrollView {
            ChallengesList(standalone: true)
                .padding(.horizontal, YMSpace.xl)
                .padding(.top, YMSpace.sm)
                .padding(.bottom, YMSpace.xxxl)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Задания")
        .navigationBarTitleDisplayMode(.inline)
    }
}
