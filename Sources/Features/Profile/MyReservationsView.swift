import SwiftUI

//
//  MyReservationsView.swift — «Мои брони столиков» (П-83.15). Профиль → «Мои брони столиков».
//  GET api/v1/profile/reservations?page&per_page (по 20; будущие — ближайшие первыми, затем прошедшие),
//  «Показать ещё» по meta.has_more, «Отменить бронь» при can_cancel
//  (POST api/v1/profile/reservations/{id}/cancel). Только брони, сделанные из аккаунта.
//  Паритет с Android: ui/screens/profile/MyReservationsScreen.kt.
//

// MARK: - Модели (декодер convertFromSnakeCase; числа и флаги — толерантно)

struct MyReservationShop: Decodable {
    @LenientInt var id: Int?
    let name: String?
    let slug: String?
}

struct MyReservation: Decodable {
    @LenientInt var id: Int?
    var shop: MyReservationShop?
    var date: String?
    var time: String?
    @LenientInt var guests: Int?
    var status: String?
    var statusTitle: String?
    var table: String?
    var zone: String?
    var comment: String?
    @LenientBool var canCancel: Bool?
    /// П-94: депозит брони {required, amount, status, url}; nil — старый сервер.
    var deposit: ReservationDeposit?
    /// Круг Т: гости были за столом, потом стол закрыли — сервер шлёт status "cancelled", но `visited: true`
    /// («Визит завершён»). Нет поля — nil (= false).
    @LenientBool var visited: Bool?
    /// Круг Т: итог депозита после отмены ("refunded" | "kept"), ставится локально из ответа cancel. С сервера не приходит.
    var depositOutcome: String? = nil

    var rowId: Int { id ?? 0 }
}

/// POST …/cancel → {id, status:"cancelled", status_title}.
struct MyReservationCancelResp: Decodable {
    @LenientInt var id: Int?
    let status: String?
    let statusTitle: String?
    /// Круг И (П-96 №6): что стало с депозитом — "refunded" | "kept" | nil (депозита не было / старый сервер).
    @LenientText var depositResult: String?
}

// MARK: - Чистая логика

/// Разбор срока возврата депозита: форматтеры создаются один раз, а не в каждой строке списка.
private enum ReservationISO {
    static let plain = ISO8601DateFormatter()
    static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

enum MyReservationsLogic {
    private static let months = ["января", "февраля", "марта", "апреля", "мая", "июня",
                                 "июля", "августа", "сентября", "октября", "ноября", "декабря"]

    /// Без id показать и отменить нечего.
    static func valid(_ list: [MyReservation]) -> [MyReservation] { list.filter { $0.rowId > 0 } }

    /// Слияние страниц: новые в конец, дубли по id отбрасываются, порядок сервера сохраняется.
    static func merge(_ current: [MyReservation], _ incoming: [MyReservation]) -> [MyReservation] {
        var seen = Set<Int>()
        var out: [MyReservation] = []
        for x in current + incoming where seen.insert(x.rowId).inserted { out.append(x) }
        return out
    }

    /// "2026-11-20" + "19:30:00" → «20 ноября, 19:30». Не разобралось — как пришло.
    /// `yearIfOther` (Круг Т): добавить год, если он не текущий — бронь прошлого/будущего года не читается как ближайшая.
    static func whenLabel(_ date: String?, _ time: String?, yearIfOther: Bool = false) -> String {
        let d0 = (date ?? "").trimmingCharacters(in: .whitespaces)
        let t0 = (time ?? "").trimmingCharacters(in: .whitespaces)
        let p = d0.split(separator: "-").map(String.init)
        var d = d0
        if p.count == 3, let day = Int(p[2]), let mon = Int(p[1]), mon >= 1, mon <= 12 {
            d = "\(day) \(months[mon - 1])"
            if yearIfOther, let y = Int(p[0]), y != Calendar.current.component(.year, from: Date()) { d += " \(y)" }
        }
        var t = t0
        let tp = t0.split(separator: ":").map(String.init)
        if tp.count >= 2, !tp[0].isEmpty, !tp[1].isEmpty { t = tp[0] + ":" + tp[1] }
        return [d, t].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// «стол 5 · Веранда»; нет обоих — nil.
    static func placeLabel(_ table: String?, _ zone: String?) -> String? {
        var parts: [String] = []
        if let t = table?.trimmingCharacters(in: .whitespaces), !t.isEmpty { parts.append("стол " + t) }
        if let z = zone?.trimmingCharacters(in: .whitespaces), !z.isEmpty { parts.append(z) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Депозит ждёт оплаты и есть ссылка (url сервер даёт только при pending).
    static func depositToPay(_ d: ReservationDeposit?) -> Bool {
        guard let d, d.required == true else { return false }
        let st = (d.status ?? "pending").lowercased()
        return st == "pending" && !(d.url ?? "").isEmpty
    }
    /// Депозит уже внесён: при отмене предупреждаем, что он может не вернуться.
    static func depositPaid(_ d: ReservationDeposit?) -> Bool {
        guard let d, d.required == true else { return false }
        let st = (d.status ?? "").lowercased()
        return st == "paid" || st == "applied"
    }

    /// "2026-12-05T18:00:00+05:00" → «05.12 18:00» (время города заведения, как отдал сервер); не разобралось — nil.
    static func refundUntilLabel(_ iso: String?) -> String? {
        guard let s = iso?.trimmingCharacters(in: .whitespaces), s.count >= 16 else { return nil }
        let chars = Array(s)
        guard chars[4] == "-", chars[7] == "-", chars[13] == ":" else { return nil }
        let day = String(chars[8..<10]), mon = String(chars[5..<7]), hm = String(chars[11..<16])
        return "\(day).\(mon) \(hm)"
    }
    /// Вернут ли депозит при отмене прямо сейчас: срок refund_until разбирается — сравниваем с текущим временем
    /// (экран мог быть открыт дольше срока), иначе — refundable_now с сервера; nil — сервер не сказал.
    static func refundableNow(_ d: ReservationDeposit?, now: Date = Date()) -> Bool? {
        guard let d else { return nil }
        if let raw = d.refundUntil?.trimmingCharacters(in: .whitespaces), !raw.isEmpty {
            var date = ReservationISO.plain.date(from: raw)
            if date == nil { date = ReservationISO.fractional.date(from: raw) }
            if let date { return now < date }
        }
        return d.refundableNow
    }
    /// Итог депозита после отмены для тоста: «Депозит вернётся» / «Депозит удержан»; иначе nil.
    static func depositResultText(_ r: String?) -> String? {
        switch (r ?? "").lowercased() {
        case "refunded": return "Депозит вернётся"
        case "kept": return "Депозит удержан"
        default: return nil
        }
    }

    /// Круг Т: «Визит завершён» (visited) — не отменена, хотя status = cancelled.
    static func isCancelled(_ r: MyReservation) -> Bool { r.visited != true && isCancelled(r.status) }
    static func isCancelled(_ s: String?) -> Bool { s == "cancelled" || s == "rejected" || s == "no_show" }
    static func isGood(_ s: String?) -> Bool { s == "confirmed" || s == "seated" }
}

// MARK: - Экран

struct MyReservationsView: View {
    /// Задан, когда экран показан листом поверх заведения (кнопка «Закрыть»).
    var onClose: (() -> Void)? = nil

    @State private var rows: [MyReservation]? = nil
    @State private var error: String?
    @State private var hasMore = false
    @State private var nextPage = 2
    /// Поколение выдачи: ответ «Показать ещё», запрошенный до обновления, отбрасывается.
    @State private var gen = 0
    @State private var moreBusy = false
    @State private var askCancel: MyReservation?
    @State private var cancelBusy = false
    @State private var toast: String?
    @Environment(\.openURL) private var openURL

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
        .navigationTitle("Мои брони столиков")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if let onClose { Button("Закрыть") { onClose() } }
            }
        }
        .task { await load() }
        .refreshable { await load(full: true) }
        .confirmationDialog("Отменить бронь?",
                            isPresented: Binding(get: { askCancel != nil }, set: { if !$0 { askCancel = nil } }),
                            titleVisibility: .visible, presenting: askCancel) { r in
            // presenting: к моменту нажатия isPresented уже опущен и askCancel == nil — бронь берём из замыкания.
            Button("Отменить бронь", role: .destructive) { Task { await cancel(r) } }
            Button("Не отменять", role: .cancel) {}
        } message: { r in
            Text(cancelMessage(r))
        }
    }

    @ViewBuilder private var content: some View {
        if !Session.shared.isLoggedIn {
            Text("Войдите, чтобы увидеть свои брони").font(YMFont.body).foregroundStyle(YMColor.muted)
        } else if let list = rows {
            if let t = toast {
                Text(t).font(YMFont.callout).foregroundStyle(YMColor.muted)
            }
            if list.isEmpty {
                Text("У вас пока нет броней").font(YMFont.body).foregroundStyle(YMColor.muted)
                    .padding(.top, YMSpace.lg)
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
            Text("Загружаем брони…").font(YMFont.body).foregroundStyle(YMColor.muted)
        }
    }

    private func statusColor(_ r: MyReservation) -> Color {
        if r.visited == true { return YMColor.statusDone }
        let s = r.status
        if MyReservationsLogic.isCancelled(s) { return YMColor.statusCancel }
        if MyReservationsLogic.isGood(s) { return YMColor.statusDone }
        return YMColor.accent
    }

    @ViewBuilder private func card(_ r: MyReservation) -> some View {
        let title = (r.statusTitle ?? "").isEmpty ? (r.status ?? "") : (r.statusTitle ?? "")
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    shopTitle(r)
                    Text(MyReservationsLogic.whenLabel(r.date, r.time, yearIfOther: true))
                        .font(YMFont.body).foregroundStyle(YMColor.text)
                }
                Spacer(minLength: 0)
                if !title.isEmpty {
                    Text(title)
                        .ymFont(10.5, weight: .bold)
                        .foregroundStyle(statusColor(r))
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(statusColor(r).opacity(0.16), in: Capsule())
                }
            }
            details(r)
            depositBlock(r)
            if r.canCancel == true {
                Button { Haptics.light(); askCancel = r } label: { Text("Отменить бронь") }
                    .buttonStyle(YMSecondaryButtonStyle())
                    .disabled(cancelBusy)
                    .padding(.top, 4)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
    }

    private func cancelMessage(_ r: MyReservation) -> String {
        let base = [r.shop?.name ?? "", MyReservationsLogic.whenLabel(r.date, r.time, yearIfOther: true)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        if MyReservationsLogic.depositPaid(r.deposit) {
            // Круг И (П-96 №6): сервер знает, вернут ли депозит при отмене прямо сейчас.
            let refundable = MyReservationsLogic.refundableNow(r.deposit)
            if refundable == true {
                if let u = MyReservationsLogic.refundUntilLabel(r.deposit?.refundUntil) {
                    return base + "\nДепозит вернётся, если отменить до \(u)"
                }
                return base + "\nДепозит вернётся."
            }
            if refundable == false { return base + "\nОтмена позже срока — депозит будет удержан." }
            return base + "\nВнесённый депозит может не вернуться — условия уточните у заведения."
        }
        return base
    }

    /// П-94: «Депозит 500 ₽ — ждёт оплаты» и кнопка «Оплатить депозит».
    @ViewBuilder private func depositBlock(_ r: MyReservation) -> some View {
        // У отменённой брони — только явно отданный сервером статус «оплачен» (человек видит, что депозит был внесён);
        // без явного статуса и «ждёт оплаты» у отменённой не показываем.
        if let d = r.deposit, d.required == true {
            let amount: String = d.amount.map { " " + Money.format($0) } ?? ""
            if MyReservationsLogic.isCancelled(r) {
                if r.depositOutcome == "refunded" {
                    Text("Депозит\(amount) — вернётся")
                        .font(YMFont.callout).foregroundStyle(YMColor.muted)
                } else if r.depositOutcome == "kept" {
                    Text("Депозит\(amount) — удержан")
                        .font(YMFont.callout).foregroundStyle(YMColor.muted)
                } else if MyReservationsLogic.depositPaid(d) {
                    Text("Депозит\(amount) — оплачен")
                        .font(YMFont.callout).foregroundStyle(YMColor.muted)
                }
            } else if r.visited == true {
                // Круг Т: визит завершён — оплачивать депозит уже нечего.
                if MyReservationsLogic.depositPaid(d) {
                    Text("Депозит\(amount) — оплачен")
                        .font(YMFont.callout).foregroundStyle(YMColor.muted)
                }
            } else if MyReservationsLogic.depositToPay(d) {
                Text("Депозит\(amount) — ждёт оплаты")
                    .font(YMFont.callout).foregroundStyle(YMColor.text)
                if let url = API.imageURL(d.url) {
                    Button { openURL(url) } label: { Text("Оплатить депозит") }
                        .buttonStyle(YMPrimaryButtonStyle())
                }
            } else if MyReservationsLogic.depositPaid(d) {
                Text("Депозит\(amount) — оплачен")
                    .font(YMFont.callout).foregroundStyle(YMColor.muted)
            }
        }
    }

    @ViewBuilder private func shopTitle(_ r: MyReservation) -> some View {
        let name = (r.shop?.name ?? "").isEmpty ? "Заведение" : (r.shop?.name ?? "")
        let slug = r.shop?.slug ?? ""
        if slug.isEmpty {
            Text(name).ymFont(17, weight: .semibold).foregroundStyle(YMColor.text).lineLimit(2)
        } else {
            NavigationLink(destination: OrgView(shopSlug: slug)) {
                Text(name).ymFont(17, weight: .semibold).foregroundStyle(YMColor.text).lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder private func details(_ r: MyReservation) -> some View {
        let bits = bitsLine(r)
        if !bits.isEmpty {
            Text(bits).font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
        if let c = r.comment?.trimmingCharacters(in: .whitespaces), !c.isEmpty {
            Text("Комментарий: " + c).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(3)
        }
    }

    private func bitsLine(_ r: MyReservation) -> String {
        var bits: [String] = []
        if let g = r.guests, g > 0 { bits.append("гостей: \(g)") }
        if let p = MyReservationsLogic.placeLabel(r.table, r.zone) { bits.append(p) }
        return bits.joined(separator: " · ")
    }

    // MARK: Загрузка

    /// full: «потяни-обнови» — как раньше, всё заново с первой страницы.
    private func load(full: Bool = false) async {
        guard Session.shared.isLoggedIn else { return }
        gen += 1
        let my = gen
        moreBusy = false
        do {
            let p: Page<MyReservation> = try await API.shared.page(
                "api/v1/profile/reservations", query: ["page": "1", "per_page": "20"])
            if my != gen || Task.isCancelled { return }
            if !full, nextPage > 2, let shown = rows {
                // Уже листали дальше первой страницы (возврат на экран): свежая первая
                // страница в приоритете, догруженное ниже не выбрасываем.
                let fresh = MyReservationsLogic.valid(p.items)
                let ids = Set(fresh.map(\.rowId))
                rows = MyReservationsLogic.merge(fresh, shown.filter { !ids.contains($0.rowId) })
            } else {
                rows = MyReservationsLogic.merge([], MyReservationsLogic.valid(p.items))
                hasMore = p.hasMore
                nextPage = 2
            }
            error = nil
        } catch {
            if my != gen || Task.isCancelled { return }
            if rows == nil { self.error = error.userMessage ?? "Не удалось загрузить брони" }
            else { toast = error.userMessage ?? "Не удалось обновить брони" }
        }
    }

    private func loadMore() async {
        if moreBusy || !hasMore { return }
        moreBusy = true
        let my = gen
        let page = nextPage
        do {
            let p: Page<MyReservation> = try await API.shared.page(
                "api/v1/profile/reservations", query: ["page": "\(page)", "per_page": "20"])
            if my != gen { return }
            rows = MyReservationsLogic.merge(rows ?? [], MyReservationsLogic.valid(p.items))
            hasMore = p.hasMore && !p.items.isEmpty
            nextPage = page + 1
        } catch {
            if my == gen { toast = error.userMessage ?? "Не удалось загрузить ещё" }
        }
        if my == gen { moreBusy = false }
    }

    private func cancel(_ r: MyReservation) async {
        if cancelBusy { return }
        cancelBusy = true
        defer { cancelBusy = false; askCancel = nil }
        do {
            let resp: MyReservationCancelResp = try await API.shared.post("api/v1/profile/reservations/\(r.rowId)/cancel")
            let title = (resp.statusTitle ?? "").trimmingCharacters(in: .whitespaces)
            rows = rows?.map { x in
                guard x.rowId == r.rowId else { return x }
                var y = x
                // Статус после отмены — серверный (rejected/no_show и т.п.); нет в ответе — cancelled.
                let st = (resp.status ?? "").trimmingCharacters(in: .whitespaces)
                y.status = st.isEmpty ? "cancelled" : st
                y.statusTitle = title.isEmpty ? "Отменена" : title
                y.canCancel = false
                // Круг Т: итог депозита — сразу в строке, а не «оплачен» до перезагрузки.
                let dr = (resp.depositResult ?? "").lowercased()
                if dr == "refunded" || dr == "kept" { y.depositOutcome = dr }
                return y
            }
            if let dr = MyReservationsLogic.depositResultText(resp.depositResult) {
                toast = "Бронь отменена. \(dr)"
            } else {
                toast = "Бронь отменена"
            }
            Haptics.success()
        } catch {
            toast = error.userMessage ?? "Не удалось отменить бронь"
            // 409: бронь уже нельзя отменить (заведение подтвердило/посадило гостей) — список устарел, перечитываем.
            if (error as? APIError)?.rejectStatus == 409 { Task { await load() } }
        }
    }
}
