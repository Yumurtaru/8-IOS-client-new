import SwiftUI
import UIKit

//
//  MyDataView.swift — «Мои данные» (152-ФЗ, П-95). Профиль → «Мои данные»; push pd_request_* открывает этот экран.
//  GET  api/v1/pd/me        → {consent, requests, types, answer_days, contact_email}
//  GET  api/v1/pd/export    → файл с копией данных (10/мин) — «Поделиться файлом»
//  POST api/v1/pd/requests  {type, details?} → объект запроса (422 — проверьте поля, 409 — уже есть открытый)
//  Типы: access, rectify, delete, withdraw (отзыв согласия), restrict. Декодер convertFromSnakeCase,
//  поля толерантны (старый сервер / иная форма consent и types — экран не падает).
//

extension Notification.Name {
    /// Push ответа по запросу 152-ФЗ (pd_request_done|rejected|extended): открытый экран перечитывается.
    static let ymPDPushed = Notification.Name("ym.pdPushed")
}

/// Открыт ли сейчас «Мои данные» (push по нему — только перечитать).
enum MyDataLive {
    static var open = false
}

// MARK: - Модели

struct PDConsentInfo: Decodable {
    let given: Bool
    let at: String?
    init(from decoder: Decoder) throws {
        if let c = try? decoder.singleValueContainer() {
            if let b = try? c.decode(Bool.self) { given = b; at = nil; return }
            if let i = try? c.decode(Int.self) { given = i != 0; at = nil; return }
            if let s = try? c.decode(String.self) {
                let low = s.lowercased()
                given = !(low.isEmpty || low == "0" || low == "false" || low == "no")
                at = nil
                return
            }
        }
        if let k = try? decoder.container(keyedBy: Keys.self) {
            let flag = (try? k.decode(LenientBool.self, forKey: .given))?.wrappedValue
                ?? (try? k.decode(LenientBool.self, forKey: .accepted))?.wrappedValue
            let when = [Keys.acceptedAt, .givenAt, .at, .createdAt].compactMap { try? k.decode(String.self, forKey: $0) }.first
            // Есть дата согласия — оно дано, даже если флага нет.
            given = flag ?? (when != nil)
            at = when
        } else {
            given = false
            at = nil
        }
    }
    private enum Keys: String, CodingKey { case given, accepted, acceptedAt, givenAt, at, createdAt }
}

struct PDRequestItem: Decodable {
    @LenientInt var id: Int?
    var type: String?
    var typeLabel: String?
    var status: String?
    var statusLabel: String?
    var details: String?
    var answer: String?
    var dueAt: String?
    var createdAt: String?
    var closedAt: String?
    @LenientBool var overdue: Bool?
    @LenientInt var daysLeft: Int?

    var rowId: Int { id ?? 0 }
}

struct PDTypeOption: Hashable {
    let code: String
    let label: String
}

/// types: массив строк, массив объектов {type|code, label|title} или словарь {код: подпись}.
struct PDTypeList: Decodable {
    let items: [PDTypeOption]

    private struct Obj: Decodable {
        var type: String?
        var code: String?
        var value: String?
        var label: String?
        var title: String?
        var name: String?
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let a = try? c.decode([String].self) {
            items = a.map { PDTypeOption(code: $0, label: PDLogic.typeTitle($0, nil)) }
        } else if let a = try? c.decode([Obj].self) {
            items = a.compactMap { o in
                guard let code = o.type ?? o.code ?? o.value, !code.isEmpty else { return nil }
                return PDTypeOption(code: code, label: PDLogic.typeTitle(code, o.label ?? o.title ?? o.name))
            }
        } else if let d = try? c.decode([String: String].self) {
            items = d.keys.sorted().map { PDTypeOption(code: $0, label: PDLogic.typeTitle($0, d[$0])) }
        } else {
            items = []
        }
    }
}

struct PDMe: Decodable {
    var consent: PDConsentInfo?
    var requests: [PDRequestItem] = []
    var types: [PDTypeOption] = []
    var answerDays: Int?
    var contactEmail: String?

    private enum Keys: String, CodingKey { case consent, requests, types, answerDays, contactEmail }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        consent = try? c.decode(PDConsentInfo.self, forKey: .consent)
        requests = (try? c.decode([PDRequestItem].self, forKey: .requests)) ?? []
        types = (try? c.decode(PDTypeList.self, forKey: .types))?.items ?? []
        answerDays = (try? c.decode(LenientInt.self, forKey: .answerDays))?.wrappedValue
        contactEmail = try? c.decode(String.self, forKey: .contactEmail)
    }
}

private struct PDRequestBody: Encodable {
    let type: String
    let details: String?
}

// MARK: - Чистая логика

enum PDLogic {
    /// Порядок и подписи пяти известных типов (сервер может прислать свои подписи).
    static let known: [String] = ["access", "rectify", "delete", "restrict", "withdraw"]

    static func typeTitle(_ code: String, _ serverLabel: String?) -> String {
        switch code {
        case "access":   return "Получить копию моих данных"
        case "rectify":  return "Исправить мои данные"
        case "delete":   return "Удалить мои данные"
        case "restrict": return "Ограничить обработку данных"
        case "withdraw": return "Отозвать согласие на обработку"
        default:
            let t = (serverLabel ?? "").trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? code : t
        }
    }

    /// Типы для выбора: от сервера (если пришли), иначе пять известных. Порядок — известные первыми.
    static func options(_ fromServer: [PDTypeOption]) -> [PDTypeOption] {
        let base = fromServer.isEmpty ? known.map { PDTypeOption(code: $0, label: typeTitle($0, nil)) } : fromServer
        return base.sorted { a, b in
            let ia = known.firstIndex(of: a.code) ?? 99
            let ib = known.firstIndex(of: b.code) ?? 99
            return ia < ib
        }
    }

    /// «Исправить» требует описание (≥ 3 знаков, сервер: 422); остальным оно необязательно.
    static func needsDetails(_ code: String) -> Bool { code == "rectify" }

    static func detailsOk(_ code: String, _ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > 2000 { return false }
        return needsDetails(code) ? t.count >= 3 : true
    }

    static func statusTitle(_ r: PDRequestItem) -> String {
        let l = (r.statusLabel ?? "").trimmingCharacters(in: .whitespaces)
        if !l.isEmpty { return l }
        switch (r.status ?? "").lowercased() {
        case "new": return "Принят"
        case "in_progress": return "В работе"
        case "done": return "Выполнен"
        case "rejected": return "Отклонён"
        default: return ""
        }
    }

    static func isOpen(_ r: PDRequestItem) -> Bool {
        let s = (r.status ?? "").lowercased()
        return s == "new" || s == "in_progress"
    }

    static func isRejected(_ r: PDRequestItem) -> Bool { (r.status ?? "").lowercased() == "rejected" }

    static func requestTitle(_ r: PDRequestItem) -> String {
        typeTitle(r.type ?? "", r.typeLabel)
    }

    /// "2026-12-09" / "2026-12-09 10:00:00" → «9 декабря».
    static func dayLabel(_ raw: String?) -> String {
        let s = (raw ?? "").trimmingCharacters(in: .whitespaces)
        guard s.count >= 10 else { return "" }
        return MyReservationsLogic.whenLabel(String(s.prefix(10)), nil)
    }

    /// Текст отказа из сырого ответа: error строкой или {message}; иначе — по коду.
    static func errorText(_ status: Int, _ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let e = obj["error"] as? String, !e.isEmpty { return e }
            if let e = obj["error"] as? [String: Any], let m = e["message"] as? String, !m.isEmpty { return m }
        }
        if status == 429 { return "Слишком много запросов. Подождите минуту и повторите" }
        return APIError.httpText(status)
    }

    /// Тело выгрузки: конверт {success,data} разворачиваем (в файле — только данные), иначе как пришло.
    static func exportBody(_ data: Data) -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["success"] != nil, let inner = obj["data"], !(inner is NSNull),
              JSONSerialization.isValidJSONObject(inner),
              let pretty = try? JSONSerialization.data(withJSONObject: inner, options: [.prettyPrinted])
        else { return data }
        return pretty
    }
}

// MARK: - Экран

struct MyDataView: View {
    @State private var me: PDMe?
    @State private var loadError: String?
    @State private var loading = false

    @State private var pickedType = ""
    @State private var details = ""
    @State private var sending = false
    @State private var formError: String?
    @State private var notice: String?
    /// Тип, который ждёт подтверждения (отзыв согласия / удаление) — диалог с presenting.
    @State private var confirmType: PDTypeOption?

    @State private var exporting = false
    @State private var exportURL: URL?
    @State private var exportError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: YMSpace.md) {
                content
            }
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.sm)
            .padding(.bottom, YMSpace.xxxl)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Мои данные")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .onAppear { MyDataLive.open = true }
        .onDisappear { MyDataLive.open = false }
        // Push pd_request_* при открытом экране — перечитываем (второй экран не кладём).
        .onReceive(NotificationCenter.default.publisher(for: .ymPDPushed)) { _ in
            Task { await load() }
        }
        .confirmationDialog("Подтвердите запрос", isPresented: Binding(get: { confirmType != nil }, set: { if !$0 { confirmType = nil } }),
                            titleVisibility: .visible, presenting: confirmType) { t in
            Button(t.label, role: .destructive) { Task { await send(t.code) } }
            Button("Отмена", role: .cancel) {}
        } message: { t in
            Text(confirmText(t.code))
        }
    }

    @ViewBuilder private var content: some View {
        if !Session.shared.isLoggedIn {
            Text("Войдите, чтобы управлять своими данными").font(YMFont.body).foregroundStyle(YMColor.muted)
        } else if let m = me {
            intro(m)
            if m.consent != nil { consentCard(m) }
            exportCard
            requestCard(m)
            historyBlock(m)
        } else if let e = loadError {
            ErrorRetryView(message: e) { Task { await load() } }
        } else {
            Text("Загружаем…").font(YMFont.body).foregroundStyle(YMColor.muted)
        }
    }

    // MARK: Блоки

    private func intro(_ m: PDMe) -> some View {
        let days = m.answerDays ?? 0
        let tail = days > 0 ? " Ответим в течение \(days) \(Money.ruPlural(days, "день", "дня", "дней"))." : ""
        return Text("Вы можете получить копию своих данных, исправить или удалить их, ограничить обработку или отозвать согласие.\(tail)")
            .font(YMFont.callout).foregroundStyle(YMColor.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func consentCard(_ m: PDMe) -> some View {
        let given = m.consent?.given == true
        let when = PDLogic.dayLabel(m.consent?.at)
        let line: String = given
            ? (when.isEmpty ? "Согласие на обработку данных дано" : "Согласие на обработку данных дано \(when)")
            : "Согласие на обработку данных не дано или отозвано"
        return Text(line)
            .font(YMFont.body).foregroundStyle(YMColor.text)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ymCard(radius: 20)
    }

    private var exportCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Копия данных").ymFont(17, weight: .semibold).foregroundStyle(YMColor.text)
            Text("Файл со всем, что мы о вас храним. Его можно сохранить или отправить.")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
            Button { Task { await exportData() } } label: { Text(exporting ? "Готовим файл…" : "Выгрузить мои данные") }
                .buttonStyle(YMSecondaryButtonStyle())
                .disabled(exporting)
            if let url = exportURL {
                Button { shareExport(url) } label: {
                    Label("Поделиться файлом", systemImage: "square.and.arrow.up")
                        .font(YMFont.body).foregroundStyle(YMColor.accent)
                }
                .buttonStyle(.plain)
            }
            if let e = exportError {
                Text(e).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
    }

    private func requestCard(_ m: PDMe) -> some View {
        let options = PDLogic.options(m.types)
        let code = pickedType.isEmpty ? (options.first?.code ?? "") : pickedType
        return VStack(alignment: .leading, spacing: 10) {
            Text("Новый запрос").ymFont(17, weight: .semibold).foregroundStyle(YMColor.text)
            Picker("Что нужно", selection: Binding(get: { code }, set: { pickedType = $0; formError = nil })) {
                ForEach(options, id: \.code) { o in Text(o.label).tag(o.code) }
            }
            .pickerStyle(.menu)
            .tint(YMColor.accent)
            detailsField(code)
            if let e = formError {
                Text(e).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let n = notice {
                Text(n).font(YMFont.caption).foregroundStyle(YMColor.statusDone)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { startRequest(code, options) } label: { Text(sending ? "Отправляем…" : "Отправить запрос") }
                .buttonStyle(YMPrimaryButtonStyle())
                .disabled(sending || code.isEmpty || !PDLogic.detailsOk(code, details))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ymCard(radius: 20)
    }

    private func detailsField(_ code: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(PDLogic.needsDetails(code) ? "Что исправить (обязательно)" : "Комментарий (по желанию)",
                      text: $details, axis: .vertical)
                .lineLimit(3...6)
                .font(YMFont.body)
                .padding(10)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if details.trimmingCharacters(in: .whitespacesAndNewlines).count > 2000 {
                Text("Не больше 2000 знаков").font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
            }
        }
    }

    @ViewBuilder private func historyBlock(_ m: PDMe) -> some View {
        Text("Мои запросы").ymFont(17, weight: .semibold).foregroundStyle(YMColor.text).padding(.top, YMSpace.sm)
        if m.requests.isEmpty {
            Text("Запросов пока не было").font(YMFont.body).foregroundStyle(YMColor.muted)
        } else {
            ForEach(m.requests.filter { $0.rowId > 0 }, id: \.rowId) { r in requestRow(r) }
        }
        if let mail = m.contactEmail, !mail.isEmpty {
            Text("Вопросы по персональным данным — \(mail)")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
                .padding(.top, YMSpace.sm)
        }
    }

    private func requestRow(_ r: PDRequestItem) -> some View {
        let st = PDLogic.statusTitle(r)
        let color: Color = PDLogic.isRejected(r) ? YMColor.statusCancel : (PDLogic.isOpen(r) ? YMColor.accent : YMColor.statusDone)
        let due = PDLogic.dayLabel(r.dueAt)
        let created = PDLogic.dayLabel(r.createdAt)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(PDLogic.requestTitle(r)).ymFont(15, weight: .semibold).foregroundStyle(YMColor.text)
                Spacer(minLength: 0)
                if !st.isEmpty {
                    Text(st).ymFont(10.5, weight: .bold).foregroundStyle(color)
                        .padding(.horizontal, 9).padding(.vertical, 3)
                        .background(color.opacity(0.16), in: Capsule())
                }
            }
            if !created.isEmpty {
                Text("Отправлен \(created)").font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
            if PDLogic.isOpen(r), !due.isEmpty {
                Text("Ответим до \(due)").font(YMFont.caption)
                    .foregroundStyle(r.overdue == true ? YMColor.statusCancel : YMColor.muted)
            }
            if let d = r.details?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                Text(d).font(YMFont.caption).foregroundStyle(YMColor.muted).lineLimit(3)
            }
            if let a = r.answer?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ответ").font(YMFont.caption).foregroundStyle(YMColor.muted)
                    Text(a).font(YMFont.callout).foregroundStyle(YMColor.text)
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

    private func confirmText(_ code: String) -> String {
        switch code {
        case "withdraw": return "Согласие на обработку данных будет отозвано. Часть функций приложения может стать недоступна."
        case "delete":   return "Мы удалим ваши данные, насколько это позволяет закон. Это нельзя отменить."
        default:         return "Отправить запрос?"
        }
    }

    // MARK: Действия

    private func startRequest(_ code: String, _ options: [PDTypeOption]) {
        formError = nil
        notice = nil
        guard PDLogic.detailsOk(code, details) else {
            formError = PDLogic.needsDetails(code) ? "Опишите, что нужно исправить (хотя бы 3 знака)" : "Комментарий слишком длинный"
            return
        }
        // Необратимые — с подтверждением, остальные сразу.
        if code == "withdraw" || code == "delete" {
            confirmType = options.first(where: { $0.code == code }) ?? PDTypeOption(code: code, label: PDLogic.typeTitle(code, nil))
        } else {
            Task { await send(code) }
        }
    }

    private func send(_ code: String) async {
        if sending { return }
        sending = true
        formError = nil
        notice = nil
        defer { sending = false }
        let text = details.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let _: EmptyResp = try await API.shared.post("api/v1/pd/requests",
                                                         body: PDRequestBody(type: code, details: text.isEmpty ? nil : text))
            details = ""
            notice = "Запрос принят. Ответ придёт уведомлением и появится ниже."
            Haptics.success()
            await load()
        } catch {
            // 409 «уже есть открытый запрос», 422 — текст сервера как есть.
            formError = error.userMessage ?? "Не удалось отправить запрос"
            if (error as? APIError)?.rejectStatus == 409 { await load() }
        }
    }

    private func exportData() async {
        if exporting { return }
        exporting = true
        exportError = nil
        exportURL = nil
        PDExportFile.purge()   // Круг Х: прежние выгрузки не копим
        defer { exporting = false }
        do {
            let r = try await API.shared.raw("GET", "api/v1/pd/export", json: nil)
            guard r.status == 200 else {
                exportError = PDLogic.errorText(r.status, r.data)
                return
            }
            let url = try PDExportFile.newURL()
            try PDLogic.exportBody(r.data).write(to: url, options: .atomic)
            exportURL = url
        } catch {
            exportError = error.userMessage ?? "Не удалось подготовить файл"
        }
    }

    /// Круг Х (Х-S3): системное «Поделиться»; файл с ПДн удаляется, как только окно закрыто.
    private func shareExport(_ url: URL) {
        let av = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        av.completionWithItemsHandler = { _, _, _, _ in
            PDExportFile.purge()
            DispatchQueue.main.async { exportURL = nil }
        }
        var top = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }?
            .rootViewController
        while let p = top?.presentedViewController { top = p }
        av.popoverPresentationController?.sourceView = top?.view
        top?.present(av, animated: true)
    }

    private func load() async {
        guard Session.shared.isLoggedIn, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let m: PDMe = try await API.shared.get("api/v1/pd/me", fresh: true)
            me = m
            loadError = nil
            if pickedType.isEmpty { pickedType = PDLogic.options(m.types).first?.code ?? "" }
        } catch {
            if error is CancellationError { return }
            if me == nil { loadError = error.userMessage ?? "Не удалось загрузить раздел" }
        }
    }
}

/// Круг Х (Х-S3): выгрузка «Мои данные» лежит в своей подпапке tmp под уникальным именем с временем;
/// удаляется после закрытия «Поделиться», перед новой выгрузкой и при выходе из аккаунта.
enum PDExportFile {
    private static var dir: URL { FileManager.default.temporaryDirectory.appendingPathComponent("pd_export", isDirectory: true) }

    static func newURL() throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return dir.appendingPathComponent("yumurta-my-data-\(f.string(from: Date())).json")
    }

    static func purge() {
        try? FileManager.default.removeItem(at: dir)
        // Файл прежней версии приложения (лежал прямо в tmp).
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("yumurta-my-data.json"))
    }
}
