import SwiftUI
import UIKit

//
//  OrgContact.swift — карточка заведения: связь, часы и вакансии (паритет с Android, круг Б):
//   1. 💬 «Написать заведению» — чат в API привязан к заказу. Есть заказ в этом заведении —
//      открываем чат последнего (GET api/v1/orders, поле shop_id). Нет — подсказка
//      «Чат с заведением откроется после заказа» и «Позвонить». Раньше открывался общий
//      список чатов: пустой или с переписками по другим заведениям.
//   2. «Часы работы» — полный график по дням из hours карточки (как «Подробнее» на сайте /m).
//   3. «Вакансии (N)» — GET api/v1/shops/{slug}/jobs; один отклик — сразу вакансия, иначе список.
//  Контракт не меняется: все поля и пути сервер уже отдаёт.
//

// MARK: - Чат с заведением

/// Поиск заказа в заведении для «Написать заведению».
enum OrgChatLookup {
    enum Outcome { case order(Int), noOrder, failed }

    /// Сколько страниц истории (по 100 заказов) смотрим, прежде чем отдать общий список чатов.
    static let maxPages = 4

    /// Последний заказ покупателя в этом заведении (сервер отдаёт список `id DESC`, по 100 на странице).
    /// Покупки на кассе (channel = store) и записи на услуги (is_appointment) — не чат с заведением.
    /// Нет на странице, но есть ещё — следующая страница (до `maxPages`). История кончилась —
    /// `.noOrder`; сбой сети или страницы кончились раньше истории — `.failed` (общий список чатов).
    @MainActor
    static func lastOrder(shopId: Int) async -> Outcome {
        guard Session.shared.isLoggedIn else { return .noOrder }
        do {
            for n in 1...maxPages {
                let p: Page<Order> = try await API.shared.page("api/v1/orders", query: ["page": String(n)])
                if let o = p.items.first(where: {
                    $0.shopId == shopId && $0.channel != "store" && $0.isAppointment != true
                }) {
                    return .order(o.id)
                }
                if !p.hasMore { return .noOrder }
            }
            return .failed
        } catch {
            return .failed
        }
    }
}

/// Круглая кнопка 💬 над корзиной на карточке заведения.
struct OrgChatFab: View {
    let shopId: Int?
    /// Телефон как в карточке (для текста) и готовая tel:-ссылка (nil — звонить некуда).
    let phone: String?
    let telURL: URL?
    let onOpenOrder: (Int) -> Void
    let onOpenList: () -> Void
    /// Гостю в окне — «Войти»: после входа 💬 откроет чат заказа, если он был (паритет с Android).
    var onLogin: (() -> Void)? = nil
    /// chat_enabled заведения: без заказа открываем переписку с заведением (POST shops/{id}/threads), а не подсказку.
    var chatEnabled: Bool = false
    /// Круг Т: если задан — переписку открывает экран заведения (один navigationDestination на стек).
    var onOpenRoom: ((ShopThread) -> Void)? = nil

    @State private var busy = false
    @State private var showAuth = false
    @State private var showRoom = false
    @State private var roomThread: ShopThread?
    @State private var errorText: String?
    @State private var showHint = false
    /// Окно показано гостю (кнопка «Войти»).
    @State private var guestHint = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        Button(action: tap) {
            ZStack {
                if busy {
                    ProgressView().tint(YMColor.accent)
                } else {
                    Text("💬").ymFont(22)
                }
            }
            .frame(width: 52, height: 52)
            .background(YMColor.surface, in: Circle())
            .overlay(Circle().strokeBorder(YMColor.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel("Написать заведению")
        .alert("Чат с заведением откроется после заказа", isPresented: $showHint) {
            if let tel = telURL {
                Button("Позвонить") { UIApplication.shared.open(tel, options: [:], completionHandler: nil) }
            }
            if guestHint, let login = onLogin {
                // Шторка входа — после закрытия окна, иначе SwiftUI её не покажет.
                Button("Войти") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { login() } }
            }
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(hintText)
        }
        .modifier(ShopRoomDestination(enabled: onOpenRoom == nil, isPresented: $showRoom, thread: roomThread))
        .sheet(isPresented: $showAuth) {
            AuthView { showAuth = false; start() }
                .environmentObject(Session.shared)
        }
        .alert("Написать", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(errorText ?? "")
        }
        .onDisappear { task?.cancel(); task = nil; busy = false }
    }

    private var hintText: String {
        if telURL != nil, let p = phone?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            return "Пока можно позвонить: \(p)"
        }
        return "Напишите после оформления — в карточке заказа."
    }

    private func tap() {
        guard !busy else { return }
        Haptics.light()
        // Карточка ещё не пришла — как раньше, общий список чатов.
        guard shopId != nil else { onOpenList(); return }
        // Гость: при chat_enabled — вход и переписка; иначе подсказка (вход — при оформлении).
        guard Session.shared.isLoggedIn else {
            if chatEnabled { showAuth = true; return }
            guestHint = true; showHint = true; return
        }
        start()
    }

    /// Вошедший покупатель: есть заказ — чат заказа; нет — переписка с заведением (chat_enabled) или подсказка.
    private func start() {
        guard !busy, let sid = shopId else { return }
        guestHint = false
        busy = true
        task = Task { @MainActor in
            let r = await OrgChatLookup.lastOrder(shopId: sid)
            if Task.isCancelled { busy = false; return }
            switch r {
            case .order(let id): busy = false; onOpenOrder(id)
            case .noOrder:
                if chatEnabled { await openShopThread(sid) } else { busy = false; showHint = true }
            // Нет связи — общий список: у него свой экран «Не удалось загрузить».
            case .failed:
                busy = false
                if chatEnabled { await openShopThread(sid) } else { onOpenList() }
            }
        }
    }

    @MainActor
    private func openShopThread(_ sid: Int) async {
        defer { busy = false }
        do {
            let t = try await ShopChatAPI.openThread(shopId: sid)
            if Task.isCancelled { return }
            if let open = onOpenRoom { open(t) } else { roomThread = t; showRoom = true }
        } catch is CancellationError {
        } catch {
            errorText = ShopChatAPI.message(error)
        }
    }
}

// MARK: - Часы работы по дням

/// «Часы работы · Сегодня: 10:00–22:00», по нажатию — график Пн…Вс.
/// Сегодня считается по поясу заведения (`timezone` карточки), а не телефона.
struct OrgWeekHoursCard: View {
    let hours: [ShopHour]
    let allDay: Bool
    let tz: TimeZone
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    private static let short = ["", "Пн", "Вт", "Ср", "Чт", "Пт", "Сб", "Вс"]
    private static let full = ["", "Понедельник", "Вторник", "Среда", "Четверг", "Пятница", "Суббота", "Воскресенье"]

    /// Нет данных о часах и не круглосуточно — карточки нет.
    var hasData: Bool { allDay || !hours.isEmpty }
    private var canExpand: Bool { !allDay && !hours.isEmpty }

    private var today: Int {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        let w = c.component(.weekday, from: Date())   // 1 = Вс … 7 = Сб
        return w == 1 ? 7 : w - 1
    }

    /// Запись дня: сервер шлёт 1 = Пн … 7 = Вс, воскресенье иногда 0.
    private func entry(_ dow: Int) -> ShopHour? {
        hours.first { h in
            let d = h.dayOfWeek ?? -1
            return (d == 0 ? 7 : d) == dow
        }
    }

    /// «10:00–22:00», «Выходной», «Круглосуточно», нет записи — «—».
    private func value(_ dow: Int) -> String {
        guard let h = entry(dow) else { return "—" }
        if h.isClosed == 1 { return "Выходной" }
        let o = String((h.openTime ?? "").prefix(5)), c = String((h.closeTime ?? "").prefix(5))
        guard !o.isEmpty, !c.isEmpty else { return "—" }
        if o == c || (o == "00:00" && (c == "23:59" || c == "24:00")) { return "Круглосуточно" }
        return "\(o)–\(c)"
    }

    /// Для VoiceOver: «с 10:00 до 22:00» вместо тире.
    private func spoken(_ dow: Int) -> String {
        let v = value(dow)
        if v == "—" { return "часы не указаны" }
        let parts = v.components(separatedBy: "–")
        if parts.count == 2 { return "с \(parts[0]) до \(parts[1])" }
        return v.lowercased()
    }

    private var todaySummary: String {
        if allDay { return "Круглосуточно" }
        let v = value(today)
        if v == "—" { return "Сегодня: часы не указаны" }
        return "Сегодня: " + (v == "Выходной" || v == "Круглосуточно" ? v.lowercased() : v)
    }

    var body: some View {
        if hasData {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    Haptics.light()
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "clock")
                            .ymIcon(18, weight: .semibold)
                            .foregroundStyle(YMColor.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Часы работы")
                                .ymFont(14.5, weight: .semibold)
                                .foregroundStyle(YMColor.text)
                            Text(todaySummary)
                                .ymFont(12.5)
                                .foregroundStyle(YMColor.muted)
                        }
                        Spacer(minLength: 8)
                        if canExpand {
                            Image(systemName: "chevron.down")
                                .ymIcon(13, weight: .semibold)
                                .foregroundStyle(YMColor.muted)
                                .rotationEffect(.degrees(expanded ? 180 : 0))
                        }
                    }
                    .padding(14)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canExpand)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Часы работы, \(allDay ? "круглосуточно" : todaySummary.lowercased())")
                .accessibilityHint(canExpand ? (expanded ? "Скрыть график по дням" : "Показать график по дням") : "")

                if expanded && canExpand {
                    Divider().overlay(YMColor.hairline).padding(.horizontal, 14)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(1...7, id: \.self) { d in
                            HStack(spacing: 12) {
                                Text(Self.short[d])
                                    .frame(minWidth: 34, alignment: .leading)
                                Text(value(d))
                                Spacer(minLength: 0)
                            }
                            .ymFont(13.5, weight: d == today ? .bold : .regular)
                            .foregroundStyle(d == today ? YMColor.text : YMColor.muted)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(Self.full[d])\(d == today ? ", сегодня" : ""): \(spoken(d))")
                        }
                        // Покупатель в другом поясе читал часы как свои (паритет с Android).
                        if tz.secondsFromGMT() != TimeZone.current.secondsFromGMT() {
                            Text("Время местное — по часовому поясу заведения")
                                .ymFont(12)
                                .foregroundStyle(YMColor.muted)
                                .padding(.top, 4)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
            }
            .background(YMColor.surface)
            .clipShape(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous)
                .strokeBorder(YMColor.hairline, lineWidth: 1))
            .padding(.top, 12)
        }
    }
}

// MARK: - Вакансии заведения

/// «Вакансии (N)» на карточке заведения. Пусто или сбой — ничего не рисует.
struct OrgJobsCard: View {
    let slug: String
    @State private var jobs: [Job] = []

    var body: some View {
        // Пустая ветка — Color.clear: .task на пустом Group не срабатывает.
        Group {
            if jobs.isEmpty {
                Color.clear.frame(height: 0)
            } else {
                NavigationLink {
                    destination
                } label: {
                    row
                }
                .buttonStyle(.plain)
                .padding(.top, 16)
            }
        }
        .task(id: slug) { await load() }
    }

    @ViewBuilder private var destination: some View {
        if jobs.count == 1, let j = jobs.first {
            JobDetailView(jobId: j.id).navigationBarHidden(false)
        } else {
            OrgJobsListView(jobs: jobs)
        }
    }

    private var row: some View {
        HStack(spacing: 12) {
            Image(systemName: "briefcase")
                .ymIcon(18, weight: .semibold)
                .foregroundStyle(YMColor.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Вакансии (\(jobs.count))")
                    .ymFont(14.5, weight: .semibold)
                    .foregroundStyle(YMColor.text)
                Text("Работа в этом заведении")
                    .ymFont(12.5)
                    .foregroundStyle(YMColor.muted)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .ymIcon(13, weight: .semibold)
                .foregroundStyle(YMColor.muted)
        }
        .padding(14)
        .frame(minHeight: 44)
        .background(YMColor.surface)
        .clipShape(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous)
            .strokeBorder(YMColor.hairline, lineWidth: 1))
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Вакансии заведения: \(jobs.count)")
        .accessibilityAddTraits(.isButton)
    }

    private func load() async {
        guard !slug.isEmpty else { return }
        // Сбой — строки нет (как и без вакансий); прежний список не стираем.
        if let list: [Job] = try? await API.shared.list("api/v1/shops/\(slug)/jobs") {
            jobs = list
        }
    }
}

/// Список вакансий одного заведения (их больше одной).
struct OrgJobsListView: View {
    let jobs: [Job]

    var body: some View {
        ScrollView {
            LazyVStack(spacing: YMSpace.md) {
                ForEach(jobs) { j in
                    NavigationLink {
                        JobDetailView(jobId: j.id)
                    } label: {
                        JobCard(job: j)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.vertical, YMSpace.md)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationBarHidden(false)
        .navigationTitle("Вакансии")
        .navigationBarTitleDisplayMode(.inline)
    }
}
