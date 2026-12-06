//
//  NotificationsView.swift — Уведомления (premium-клиент)
//
//  Список уведомлений с непрочитанной точкой (золото), иконкой по типу,
//  заголовком/текстом и датой. При открытии непрочитанные помечаются
//  прочитанными на сервере. Токены YM, light+dark, Dynamic Type, Reduce Motion.
//
//  ТОЧКА ВХОДА (для навигации из ProfileView):
//    NotificationsView()   — самодостаточный экран (внутренний ScrollView),
//                            навешивается через .navigationDestination.
//
//  ПРИВЯЗКА К API (как в старом NotificationsView):
//    • GET  api/v1/notifications        → [AppNotification] (поле is_read → .read)
//    • POST api/v1/notifications/read   ← NotifReadBody(ids:[Int])  (пометить прочитанными)
//

import SwiftUI
import UIKit
import UserNotifications

struct NotificationsView: View {
    /// Строки ленты вместе с их data_json (куда вести по тапу).
    @State private var items: [NotifEntry] = []
    @State private var loading = true
    @State private var error: String?
    // Догрузка (волна А3): уведомлений по 20 на страницу, meta.has_more.
    @State private var page = 1
    @State private var hasMore = false
    @State private var moreFailed = false
    @State private var loadingMore = false
    /// Непрочитанные ЗА пределами уже открытых страниц (meta.unread минус
    /// отмеченные). Раньше при 20+ новых счётчик в профиле так и оставался
    /// ненулевым, пока человек не долистает до конца, — «Прочитать все».
    @State private var unreadLeft = 0
    @State private var markingAll = false
    /// Тихий доклад первой страницы (возврат на экран, из фона, «потянуть вниз»).
    @State private var refreshing = false
    /// Круг Ч: непрочитанные из догруженных страниц — отмечаются, только когда строка реально показана.
    @State private var lateUnread: Set<Int> = []
    @State private var shownPending: Set<Int> = []
    @State private var flushTask: Task<Void, Never>?
    /// Лента на экране. Раздел, открытый из неё, ложится сверху, а лента остаётся в
    /// стеке: возврат из фона не должен тихо отмечать прочитанными строки, которых не видели.
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    /// Разрешение iOS на уведомления: выключены — плашка «Включить» прямо в ленте
    /// (раньше — только в Настройках; паритет с Android).
    @State private var notifStatus: UNAuthorizationStatus?

    var body: some View {
        ScrollView {
            // Lazy: подвал догрузки должен «появляться» при прокрутке, а не сразу.
            LazyVStack(alignment: .leading, spacing: YMSpace.md) {
                if notifStatus == .denied || notifStatus == .notDetermined {
                    NotifOffBanner(denied: notifStatus == .denied) { enableNotifs() }
                }
                if loading {
                    ForEach(0..<5, id: \.self) { _ in SkeletonBox(radius: 18).frame(height: 74) }
                } else if let error {
                    NotifErrorState(message: error) { Task { await load() } }
                } else if items.isEmpty {
                    NotifEmptyState()
                } else {
                    // Строка ведёт туда же, куда push этого типа (заказ, чат,
                    // заведение, кошелёк, поездки, мои объявления). Раньше лента
                    // была только для чтения — открыть заказ из неё было нельзя.
                    ForEach(items) { n in
                        Group {
                            if n.opensSomething {
                                Button { Haptics.light(); n.open() } label: { NotifRow(item: n.base) }
                                    .buttonStyle(.plain)
                            } else {
                                NotifRow(item: n.base)
                            }
                        }
                        .onAppear { noteShown(n.id) }
                    }
                    if hasMore {
                        LoadMoreFooter(page: page, failed: moreFailed) { await loadMore() }
                    }
                }
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Уведомления")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if unreadLeft > 0 {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Прочитать все") { Task { await markAllRead() } }
                        .disabled(markingAll)
                }
            }
        }
        // Первый показ — полная загрузка. Возврат из кошелька/заказа, открытых из
        // ленты, — тихий доклад новых сверху: без скелетона и без прокрутки наверх.
        .task { if items.isEmpty { await load() } else { await refreshTop() } }
        .task { refreshNotifStatus() }
        .refreshable { await refreshTop() }
        // Вернулись из фона (пришёл push, пока лента была открыта; включили уведомления
        // в настройках iPhone) — новые сверху, плашка пересчитывается.
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .onChange(of: scenePhase) { phase in
            guard phase == .active, visible else { return }
            refreshNotifStatus()
            Task { await refreshTop() }
        }
    }

    private func load() async {
        loading = true
        error = nil
        page = 1; hasMore = false; moreFailed = false; loadingMore = false
        lateUnread = []; shownPending = []   // Круг Ч: полная перезагрузка — старые догруженные id не нужны
        do {
            let first: Page<NotifEntry> = try await API.shared.page("api/v1/notifications")
            let list = first.items
            await MainActor.run { items = list; hasMore = first.hasMore; loading = false }
            // Отметить непрочитанные прочитанными (тихо, ошибки не показываем).
            let unread = list.filter { !$0.base.read }.map { $0.id }
            var left = first.meta?.unread ?? 0
            if !unread.isEmpty,
               (try? await API.shared.postVoid("api/v1/notifications/read", body: NotifReadBody(ids: unread))) != nil {
                left -= unread.count
            }
            let rest = max(0, left)
            await MainActor.run { unreadLeft = rest }
        } catch is CancellationError {
            // экран закрыли во время загрузки — игнор
        } catch {
            await MainActor.run {
                self.error = (error as? APIError)?.errorDescription ?? "Не удалось загрузить уведомления"
                loading = false
            }
        }
    }
}

extension NotificationsView {
    /// Круг Ч: строка показана — если она из догруженных и непрочитана, копим и отмечаем пачкой с задержкой.
    fileprivate func noteShown(_ id: Int) {
        guard lateUnread.contains(id) else { return }
        shownPending.insert(id)
        flushTask?.cancel()
        flushTask = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if Task.isCancelled { return }
            await flushShown()
        }
    }

    fileprivate func flushShown() async {
        let ids = Array(shownPending)
        guard !ids.isEmpty else { return }
        shownPending = []
        if (try? await API.shared.postVoid("api/v1/notifications/read", body: NotifReadBody(ids: ids))) != nil {
            lateUnread.subtract(ids)
            unreadLeft = max(0, unreadLeft - ids.count)
        }
    }

    /// Следующая страница. Зовёт подвал списка, когда он виден.
    fileprivate func loadMore() async {
        guard hasMore, !loadingMore, !loading else { return }
        loadingMore = true; moreFailed = false
        let next = page + 1
        do {
            let p: Page<NotifEntry> = try await API.shared.page("api/v1/notifications", query: ["page": String(next)])
            let known = Set(items.map(\.id))
            items += p.items.filter { !known.contains($0.id) }
            page = next
            hasMore = p.hasMore && !p.items.isEmpty
            // Круг Ч: догруженные непрочитанные отмечаем не пачкой, а когда строка
            // реально показана (noteShown); счётчик убывает после успешной отметки.
            lateUnread.formUnion(p.items.filter { !$0.base.read }.map { $0.id })
        } catch {
            if !(error is CancellationError) { moreFailed = true }
        }
        loadingMore = false
    }

    /// Тихий доклад первой страницы: новые строки — сверху, у показанных — свежая
    /// отметка прочтения; дубли по id отсекаются. Пусто или ошибка — полная загрузка.
    fileprivate func refreshTop() async {
        guard !loading, !refreshing else { return }
        if items.isEmpty || error != nil { await load(); return }
        refreshing = true
        defer { refreshing = false }
        guard let first: Page<NotifEntry> = try? await API.shared.page("api/v1/notifications") else { return }
        let fresh = Dictionary(first.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let known = Set(items.map(\.id))
        let added = first.items.filter { !known.contains($0.id) }
        items = added + items.map { fresh[$0.id] ?? $0 }
        let unread = first.items.filter { !$0.base.read }.map { $0.id }
        var left = first.meta?.unread ?? 0
        if !unread.isEmpty,
           (try? await API.shared.postVoid("api/v1/notifications/read", body: NotifReadBody(ids: unread))) != nil {
            left -= unread.count
            lateUnread.subtract(unread)   // Круг Ч: уже отмечены — не отмечать и не вычитать повторно
        }
        unreadLeft = max(0, left)
    }

    fileprivate func refreshNotifStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let st = s.authorizationStatus
            DispatchQueue.main.async { notifStatus = st }
        }
    }

    /// Отказано — системное окно больше не появится: ведём в настройки iPhone.
    /// Ещё не спрашивали — системный запрос (ответ вернёт приложение в .active).
    fileprivate func enableNotifs() {
        Haptics.light()
        if notifStatus == .denied {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        } else {
            Push.shared.requestAuthorization()
        }
    }

    /// «Прочитать все»: пустой ids — сервер гасит всю ленту (как на сайте).
    fileprivate func markAllRead() async {
        guard !markingAll else { return }
        markingAll = true
        if (try? await API.shared.postVoid("api/v1/notifications/read", body: NotifReadBody(ids: []))) != nil {
            unreadLeft = 0
            lateUnread = []; shownPending = []   // Круг Ч
        }
        markingAll = false
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Куда ведёт строка (data_json)
// ─────────────────────────────────────────────────────────────────────────────

/// Строка ленты + данные перехода. Переход — ОБЩИЙ с тапом по push
/// (AppDelegate.openNotification): раньше у ленты была своя устаревшая таблица —
/// кассовая покупка открывалась как онлайн-заказ, а «Мой город», подарок, «Чат
/// города», общий заказ, «Стать курьером» и брони стола не нажимались вовсе.
private struct NotifEntry: Decodable, Identifiable {
    let base: AppNotification
    /// data_json строки — те же ключи, что в data push.
    let userInfo: [AnyHashable: Any]
    var id: Int { base.id }

    init(from decoder: Decoder) throws {
        // Сама строка — тем же декодером (как раньше Page<AppNotification>).
        base = try decoder.singleValueContainer().decode(AppNotification.self)
        var d = base.notifPayload
        let feedType = (base.type ?? "").trimmingCharacters(in: .whitespaces)
        // Старые строки без data: «кошелёк пополнен» (wallet_topup) и рассылка (campaign)
        // вели в кошелёк и на главную по типу самой строки — так и оставляем.
        if feedType == "wallet_topup", d["screen"] == nil { d["screen"] = "wallet" }
        if feedType == "campaign", d["type"] == nil { d["type"] = "campaign" }
        // Круг Л (П-102 п. 2): сообщение заведения в чате заказа — строка ленты order_chat; тап — чат этого заказа (order_id).
        // Лента — покупателя, поэтому shop_id (признак push продавцу) не учитываем.
        if feedType == "order_chat" {
            if d["type"] == nil { d["type"] = "order_chat" }
            d["shop_id"] = nil
        }
        userInfo = d
    }

    /// Есть ли куда вести (AppDelegate — на главном потоке, поэтому не в декодере).
    @MainActor var opensSomething: Bool { AppDelegate.canOpenNotification(userInfo) }

    /// Переход по строке. Лента — в шторке профиля: разделы профиля открываются поверх неё.
    @MainActor func open() {
        AppDelegate.openNotification(userInfo, fromProfile: NavCoordinator.shared.profileOpen)
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Строка уведомления
// ─────────────────────────────────────────────────────────────────────────────

private struct NotifRow: View {
    let item: AppNotification

    /// Эмодзи-иконка по типу уведомления (аддитивно; неизвестный тип → 🔔).
    private var icon: String {
        switch (item.type ?? "").lowercased() {
        case let t where t.contains("order"):    return "🧾"
        case let t where t.contains("delivery"): return "🚚"
        case let t where t.contains("promo"), let t where t.contains("discount"): return "🎁"
        case let t where t.contains("bonus"), let t where t.contains("point"):    return "💎"
        case let t where t.contains("chat"), let t where t.contains("message"):   return "💬"
        default: return "🔔"
        }
    }

    /// А104: выигрыш в розыгрыше — тип шаблона giveaway_win (core/Giveaway.php, Notify::user)
    /// или data_json.type = giveaway (тот же data, что у push). Текст — как пришёл.
    private var isGiveaway: Bool {
        if (item.type ?? "").trimmingCharacters(in: .whitespaces) == "giveaway_win" { return true }
        return (item.notifPayload["type"] as? String) == "giveaway"
    }

    var body: some View {
        let giveaway = isGiveaway
        HStack(alignment: .top, spacing: 12) {
            if giveaway {
                Image(systemName: "gift.fill")
                    .ymIcon(17, weight: .semibold)
                    .foregroundStyle(YMColor.onAccent)
                    .frame(width: 40, height: 40)
                    .background(YMColor.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                Text(icon)
                    .ymFont(17)
                    .frame(width: 40, height: 40)
                    .background(item.read ? YMColor.surface2 : YMColor.accent.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .top, spacing: 8) {
                    Text(item.title ?? "Уведомление")
                        .ymFont(15, weight: .heavy)
                        .foregroundStyle(YMColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !item.read {
                        Circle().fill(YMColor.accent).frame(width: 8, height: 8).padding(.top, 5)
                    }
                }
                if let body = item.body, !body.isEmpty {
                    Text(body)
                        .ymFont(13)
                        .foregroundStyle(giveaway ? YMColor.text : YMColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(DateFmt.short(item.createdAt))
                    .ymFont(11.5, weight: .semibold)
                    .foregroundStyle(YMColor.muted)
                    .padding(.top, 1)
            }
        }
        .padding(14)
        // А104: розыгрыш — акцентный (золотой) фон поверх карточки и золотая рамка. Этот
        // фон — ближе к содержимому, т.е. над непрозрачным surface ниже.
        .background(giveaway ? YMColor.accent.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(giveaway ? YMColor.accent.opacity(0.6)
                              : (item.read ? YMColor.hairline : YMColor.accent.opacity(0.35)),
                              lineWidth: item.read && !giveaway ? 1 : 1.5)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(giveaway ? "Розыгрыш, " : "")\(item.read ? "" : "Новое, ")\(item.title ?? "Уведомление"). \(item.body ?? "")")
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Плашка «Уведомления выключены»
// ─────────────────────────────────────────────────────────────────────────────

private struct NotifOffBanner: View {
    let denied: Bool
    let onEnable: () -> Void
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "bell.slash.fill")
                .ymIcon(17, weight: .semibold)
                .foregroundStyle(YMColor.accent)
                .accessibilityHidden(true)
            Text(denied ? "Уведомления выключены — статус заказа не придёт"
                        : "Включите уведомления, чтобы узнавать о статусе заказа")
                .font(YMFont.subhead)
                .foregroundStyle(YMColor.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: onEnable) {
                Text("Включить")
                    .font(YMFont.subhead)
                    .foregroundStyle(YMColor.accent)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityHint(denied ? "Откроет настройки iPhone" : "Покажет запрос iPhone")
        }
        .padding(14)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(YMColor.accent.opacity(0.35), lineWidth: 1)
        )
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// MARK: - Пусто / ошибка (локальные, уникальные имена)
// ─────────────────────────────────────────────────────────────────────────────

private struct NotifEmptyState: View {
    var body: some View {
        VStack(spacing: YMSpace.sm) {
            Text("🔔").ymFont(44)
            Text("Уведомлений пока нет")
                .font(YMFont.title3).foregroundStyle(YMColor.text)
            Text("Здесь появятся статусы заказов, акции и важные события.")
                .font(YMFont.callout).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xxxl).padding(.top, 60)
    }
}

private struct NotifErrorState: View {
    let message: String
    let onRetry: () -> Void
    var body: some View {
        VStack(spacing: YMSpace.md) {
            Text("😕").ymFont(44)
            Text(message)
                .font(YMFont.callout).foregroundStyle(YMColor.muted)
                .multilineTextAlignment(.center)
            Button("Повторить") { Haptics.light(); onRetry() }
                .buttonStyle(YMPrimaryButtonStyle())
                .frame(maxWidth: 220)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xxxl).padding(.top, 60)
    }
}
