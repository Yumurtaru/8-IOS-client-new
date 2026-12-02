//
//  EditProfileView.swift — Редактирование профиля (premium-клиент)
//
//  Имя и Email редактируются, телефон — только чтение (это логин).
//  Токены YM, light+dark, Dynamic Type, состояния загрузка/ошибка/сохранение.
//
//  ТОЧКА ВХОДА (для навигации из ProfileView):
//    EditProfileView()   — самодостаточный экран (внутренний ScrollView),
//                          навешивается через .navigationDestination.
//
//  ПРИВЯЗКА К API (как в старом EditProfileView):
//    • GET api/v1/profile   → Profile (name/phone/email)
//    • PUT api/v1/profile   ← {name, email}  (email опционален)  через putVoid
//

import SwiftUI

/// Тело обновления профиля (PUT api/v1/profile). camelCase → snake_case автоматически.
/// email/phone/password опциональны: nil-поля сервер пропускает (isset() == false для null).
private struct EditProfileBody: Encodable {
    let name: String
    let email: String?
    let phone: String?
    let password: String?
}

/// Подтверждаемая смена данных. changes — только изменённые поля; method: "email" (звонков и SMS нет).
/// password — А114: ТЕКУЩИЙ пароль верхнего уровня, только при неживой почте
/// (email_problem): код на неё не дойдёт, и смену почты сервер подтверждает
/// паролем и кодом на НОВЫЙ адрес. nil — в JSON не попадает.
/// П-83 п.13: день рождения уходит отдельным PUT {birthday: "YYYY-MM-DD"}.
private struct BirthdayBody: Encodable { let birthday: String }

/// Чистая логика даты рождения (строки "YYYY-MM-DD").
enum BirthdayLogic {
    /// Григорианский календарь в ТЕКУЩЕМ поясе (берётся при каждом вызове: человек мог
    /// сменить пояс, а прежний DateFormatter запоминал пояс первого вызова навсегда).
    private static var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone.current
        return c
    }
    private static func pad(_ n: Int, _ width: Int) -> String {
        let s = String(n)
        return String(repeating: "0", count: max(0, width - s.count)) + s
    }
    static func string(_ d: Date) -> String {
        let p = cal.dateComponents([.year, .month, .day], from: d)
        return "\(pad(p.year ?? 0, 4))-\(pad(p.month ?? 0, 2))-\(pad(p.day ?? 0, 2))"
    }
    /// "YYYY-MM-DD" → полдень этого дня. Раньше — полночь через DateFormatter: в Москве
    /// 1 апреля 1981–1984 летнее время начиналось в 00:00, полуночи не было — nil, и дата
    /// рождения в профиле «пропадала». Полдень есть всегда. 31.02 и т.п. — nil, как раньше.
    static func date(_ s: String?) -> Date? {
        guard let t = s?.trimmingCharacters(in: .whitespaces), t.count >= 10 else { return nil }
        let parts = t.prefix(10).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              y > 0, (1...12).contains(m), (1...31).contains(d) else { return nil }
        var dc = DateComponents()
        dc.year = y; dc.month = m; dc.day = d; dc.hour = 12
        let c = cal
        guard let r = c.date(from: dc), c.component(.day, from: r) == d,
              c.component(.month, from: r) == m else { return nil }
        return r
    }
    /// Самая ранняя допустимая дата: сегодня минус 120 лет.
    static var minDate: Date { Calendar.current.date(byAdding: .year, value: -120, to: Date()) ?? Date.distantPast }
    /// Поле только для чтения: дата смены в будущем.
    static func locked(_ changeableAt: String?) -> Bool {
        guard let d = date(changeableAt) else { return false }
        return string(d) > string(Date())
    }
    /// "2000-05-17" -> "17.05.2000".
    static func display(_ s: String?) -> String {
        guard let d = date(s) else { return "" }
        let p = string(d).split(separator: "-")
        return p.count == 3 ? "\(p[2]).\(p[1]).\(p[0])" : ""
    }
}

private struct ChangeRequestBody: Encodable {
    let changes: [String: String]
    let method: String
    var password: String? = nil
}
/// Ответ на запрос подтверждения (data-нагрузка). debug_code → debugCode (convertFromSnakeCase).
private struct ChangeRequestResult: Decodable {
    let method: String?
    let ttl: Int?
    let target: String?
    let debugCode: String?
}
private struct ChangeConfirmBody: Encodable { let code: String }
/// А114: ответ POST api/v1/profile/email/verify — {sent, ttl, email, debug_code}
/// или {already: true, email_verified: true}; verify/confirm — {email_verified: true}.
private struct EmailVerifyResult: Decodable {
    @LenientBool var sent: Bool?
    @LenientBool var already: Bool?
    @LenientBool var emailVerified: Bool?
    let email: String?
    let debugCode: String?
}

struct EditProfileView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var email = ""
    @State private var phone = ""
    @State private var password = ""
    @State private var loading = true
    @State private var loadError: String?
    @State private var saving = false
    @State private var saveError: String?

    // Исходные значения — чтобы понять, что реально изменилось.
    @State private var origName = ""
    @State private var origEmail = ""
    @State private var origPhone = ""
    // П-83 п.13: день рождения. birthday — выбранная дата (nil — не задана).
    @State private var birthday: Date?
    @State private var origBirthday: String = ""
    @State private var birthdayChangeableAt: String?
    @State private var showBirthdayPicker = false
    @State private var birthdayDraft = Date()
    // Поток подтверждения.
    @State private var showCodeSheet = false
    @State private var showSupportSheet = false
    /// Что сделать, когда лист кода закроется. Раньше поддержка открывалась
    /// через 0,35 с (на медленном устройстве лист ещё закрывался — и ничего
    /// не показывалось), а dismiss() в одной транзакции с закрытием листа
    /// часто проглатывался.
    private enum AfterCodeSheet { case none, support, close }
    @State private var afterCodeSheet: AfterCodeSheet = .none
    @State private var pendingChanges: [String: String] = [:]
    @State private var confirmTarget: String?
    @State private var code = ""
    @State private var didLoad = false
    /// Обращение в поддержку из листа кода ушло — говорим об этом на экране.
    @State private var supportNotice: String?
    // А114: состояние почты из профиля (nil — старый сервер или почты нет).
    @State private var emailVerified: Bool?
    /// П-94: фото профиля (путь от сервера); меняется через POST profile/avatar.
    @State private var avatarPath: String?
    @State private var emailProblem: String?
    /// 422 email_invalid / need new_email — текст у поля почты и «Исправить на …».
    @State private var emailError: String?
    @State private var emailFix: String?
    /// 403 need password (неживая почта): поле текущего пароля и повтор.
    @State private var needCurrentPassword = false
    @State private var currentPassword = ""
    @State private var currentPasswordError: String?
    /// Лист кода: подтверждение смены данных или подтверждение почты.
    private enum CodeMode { case change, verify }
    @State private var codeMode: CodeMode = .change
    @State private var verifying = false
    @State private var verifyNotice: String?
    /// Порядок полей: «Далее» на клавиатуре переводит к следующему, последнее — «Готово».
    private enum FormField { case name, email, phone }
    @FocusState private var focusedField: FormField?

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    /// А114: письма на почту не доходят, а человек меняет почту — сервер подтвердит
    /// смену паролем (если он задан). Поле пароля — сразу: попытка без пароля
    /// тоже считается в лимит сервера (5 за 15 минут). Или сервер уже попросил (403).
    private var askCurrentPassword: Bool {
        if needCurrentPassword { return true }
        let e = email.trimmingCharacters(in: .whitespaces)
        return emailProblem != nil && !e.isEmpty && e != origEmail
    }
    private var emailValid: Bool {
        let e = email.trimmingCharacters(in: .whitespaces)
        if e.isEmpty { return true }  // email опционален
        return e.contains("@") && e.contains(".") && !e.hasSuffix("@")
    }
    // Пустой телефон — допустим (вход через соцсеть, старый аккаунт): раньше
    // без телефона нельзя было сохранить даже имя. Пустое поле на сервер не уходит.
    // Паритет с Android и сервером (change/request: isValidPhone): российский
    // номер — 10 цифр или 11 с 7/8. Раньше подходили любые 10–11 цифр, и код
    // уходил на почту зря — сервер потом отвечал «Некорректный телефон».
    private var phoneValid: Bool {
        let d = phone.filter { $0.isASCII && $0.isNumber }
        // Номер не меняли — не проверяем (как Android): старый номер в профиле,
        // не подходящий под правило, не должен запрещать сменить одно имя.
        let od = origPhone.filter { $0.isASCII && $0.isNumber }
        if d.isEmpty || d == od || d.count == 10 { return true }
        return d.count == 11 && (d.hasPrefix("7") || d.hasPrefix("8"))
    }
    private var passwordValid: Bool { password.isEmpty || password.count >= 6 }  // пустой = не меняем
    private var canSave: Bool { !trimmedName.isEmpty && emailValid && phoneValid && passwordValid && !saving }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: YMSpace.lg) {
                if loading {
                    ForEach(0..<3, id: \.self) { _ in SkeletonBox(radius: 16).frame(height: 74) }
                } else if let loadError {
                    EditProfileErrorState(message: loadError) { Task { await load() } }
                } else {
                    ProfileAvatarEditor(avatar: $avatarPath, letter: String((name.isEmpty ? "U" : name).prefix(1)).uppercased())
                    field(title: "Имя", placeholder: "Ваше имя", text: $name,
                          contentType: .name, keyboard: .default, autocap: .words, focus: .name, next: .email)
                    // Пустое имя гасило «Сохранить» без объяснения (у почты,
                    // телефона и пароля подсказки были, у имени — нет).
                    if trimmedName.isEmpty {
                        Text("Укажите имя")
                            .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                            .padding(.top, -8).padding(.leading, 4)
                    }

                    field(title: "Почта", placeholder: "email@example.com", text: $email,
                          contentType: .emailAddress, keyboard: .emailAddress, autocap: .never, focus: .email, next: .phone)
                    if !emailValid {
                        Text("Проверьте адрес почты")
                            .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                            .padding(.top, -8).padding(.leading, 4)
                    } else if let m = emailError {
                        EmailFixHint(message: m, suggestion: emailFix) { fixed in email = fixed }
                            .padding(.top, -8).padding(.leading, 4)
                    } else {
                        emailStatus
                    }
                    if askCurrentPassword { currentPasswordField }

                    field(title: "Телефон", placeholder: "+7 900 000-00-00", text: $phone,
                          contentType: .telephoneNumber, keyboard: .phonePad, autocap: .never, focus: .phone, next: nil)
                    if !phoneValid {
                        Text("Проверьте номер телефона")
                            .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                            .padding(.top, -8).padding(.leading, 4)
                    }

                    birthdayBlock

                    passwordField

                    if let saveError {
                        Text(saveError)
                            .font(YMFont.callout).foregroundStyle(YMColor.statusCancel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else if let supportNotice {
                        Text(supportNotice)
                            .font(YMFont.callout).foregroundStyle(YMColor.statusDone)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Button(action: save) {
                        if saving { ProgressView().tint(YMColor.onAccent) }
                        else { Text("Сохранить") }
                    }
                    .buttonStyle(YMPrimaryButtonStyle())
                    .disabled(!canSave)
                    .opacity(canSave ? 1 : 0.5)
                    .padding(.top, YMSpace.sm)
                }
            }
            .ymReadableWidth()
            .padding(.horizontal, YMSpace.xl)
            .padding(.top, YMSpace.lg)
            .padding(.bottom, YMSpace.xxxl)
        }
        // У клавиатуры телефона нет «Готово» — она закрывала «Сохранить».
        // Убирается жестом прокрутки.
        .scrollDismissesKeyboard(.interactively)
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Редактировать профиль")
        .navigationBarTitleDisplayMode(.inline)
        // Только первый раз: .task срабатывает и при возврате на экран (смена
        // вкладки), и перезагрузка затирала несохранённые правки.
        .task { if !didLoad { didLoad = true; await load() } }
        .sheet(isPresented: $showCodeSheet, onDismiss: {
            let next = afterCodeSheet; afterCodeSheet = .none
            switch next {
            case .support: showSupportSheet = true
            case .close: dismiss()
            case .none: break
            }
        }) { codeSheet }
        .sheet(isPresented: $showSupportSheet) { supportSheet }
        // Адрес поправили — прежний отказ сервера к нему не относится.
        .onChange(of: email) { _ in emailError = nil; emailFix = nil }
        .onChange(of: currentPassword) { _ in currentPasswordError = nil }
    }

    // ── А114: состояние почты (только для сохранённого адреса) ──
    @ViewBuilder
    private var emailStatus: some View {
        let e = email.trimmingCharacters(in: .whitespaces)
        if !e.isEmpty && e == origEmail {
            if emailProblem != nil {
                Text("Письма на эту почту не доходят — укажите другую")
                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, -8).padding(.leading, 4)
            } else if emailVerified == false {
                HStack(spacing: YMSpace.sm) {
                    Text("Не подтверждена")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    Button(action: requestVerify) {
                        if verifying { ProgressView().controlSize(.small) }
                        else { Text("Подтвердить").font(YMFont.subhead).foregroundStyle(YMColor.accent) }
                    }
                    .buttonStyle(.plain)
                    .disabled(verifying || saving)
                    Spacer(minLength: 0)
                }
                .padding(.top, -8).padding(.leading, 4)
            } else if let n = verifyNotice {
                Text(n).font(YMFont.caption).foregroundStyle(YMColor.statusDone)
                    .padding(.top, -8).padding(.leading, 4)
            }
        }
    }

    // ── А114: текущий пароль — смена неживой почты (сервер ответил need: password) ──
    private var currentPasswordField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Текущий пароль")
                .ymFont(13, weight: .heavy).foregroundStyle(YMColor.muted)
            SecureField("Пароль от аккаунта", text: $currentPassword)
                .textContentType(.password)
                .ymFont(15)
                .foregroundStyle(YMColor.text)
                .padding(.horizontal, 14).padding(.vertical, 14)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            // А116: у аккаунта без почты (вход через соцсеть) почту привязывают тем
            // же путём: method = email_new, код — на новый адрес.
            Text(currentPasswordError ?? (origEmail.isEmpty
                 ? "Почта к аккаунту не привязана — подтвердите паролем, код придёт на новый адрес"
                 : "Письма на прежнюю почту не доходят — подтвердите смену паролем, код придёт на новый адрес"))
                .font(YMFont.caption)
                .foregroundStyle(currentPasswordError == nil ? YMColor.muted : YMColor.statusCancel)
                .fixedSize(horizontal: false, vertical: true)
            Text("Если пароль не задан (входите по коду) — оставьте пустым")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // ── Поле ввода ──
    private func field(title: String, placeholder: String, text: Binding<String>,
                       contentType: UITextContentType, keyboard: UIKeyboardType,
                       autocap: TextInputAutocapitalization,
                       focus: FormField, next: FormField?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .ymFont(13, weight: .heavy).foregroundStyle(YMColor.muted)
            TextField(placeholder, text: text)
                .textContentType(contentType)
                .keyboardType(keyboard)
                .textInputAutocapitalization(autocap)
                .autocorrectionDisabled(contentType == .emailAddress)
                .focused($focusedField, equals: focus)
                .submitLabel(next == nil ? .done : .next)
                .onSubmit { focusedField = next }
                .ymFont(15)
                .foregroundStyle(YMColor.text)
                .padding(.horizontal, 14).padding(.vertical, 14)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
        }
    }

    // ── День рождения (П-83 п.13) ──
    private var birthdayLocked: Bool { BirthdayLogic.locked(birthdayChangeableAt) }
    private var birthdayString: String { birthday.map { BirthdayLogic.string($0) } ?? "" }
    private var birthdayChanged: Bool { !birthdayLocked && !birthdayString.isEmpty && birthdayString != origBirthday }

    private var birthdayBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("День рождения")
                .ymFont(13, weight: .heavy).foregroundStyle(YMColor.muted)
            Button {
                birthdayDraft = birthday ?? (Calendar.current.date(byAdding: .year, value: -25, to: Date()) ?? Date())
                showBirthdayPicker = true
            } label: {
                let shown = BirthdayLogic.display(birthdayString)
                Text(shown.isEmpty ? "Выберите дату" : shown)
                    .ymFont(15)
                    .foregroundStyle(birthdayLocked || shown.isEmpty ? YMColor.muted : YMColor.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.vertical, 14)
                    .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(birthdayLocked)
            if birthdayLocked {
                Text("Изменить можно с \(BirthdayLogic.display(birthdayChangeableAt))")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            } else {
                Text("Заведения дарят подарки в день рождения — укажите дату заранее, минимум за 30 дней")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(isPresented: $showBirthdayPicker) { birthdaySheet }
    }

    private var birthdaySheet: some View {
        NavigationView {
            VStack {
                DatePicker("", selection: $birthdayDraft,
                           in: BirthdayLogic.minDate...Date(), displayedComponents: .date)
                    .datePickerStyle(.wheel)
                    .labelsHidden()
                    .environment(\.locale, Locale(identifier: "ru_RU"))
                Spacer()
            }
            .padding(YMSpace.xl)
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle("День рождения")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { showBirthdayPicker = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { birthday = birthdayDraft; showBirthdayPicker = false }
                }
            }
        }
    }

    // ── Новый пароль (опционально) ──
    private var passwordField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Новый пароль")
                .ymFont(13, weight: .heavy).foregroundStyle(YMColor.muted)
            SecureField("Оставьте пустым, чтобы не менять", text: $password)
                .textContentType(.newPassword)
                .ymFont(15)
                .foregroundStyle(YMColor.text)
                .padding(.horizontal, 14).padding(.vertical, 14)
                .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            if !passwordValid {
                Text("Пароль минимум 6 символов")
                    .font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
            } else {
                Text("Смена телефона, почты или пароля требует подтверждения (код на почту).")
                    .font(YMFont.caption).foregroundStyle(YMColor.muted)
            }
        }
    }

    // ── Лист ввода кода подтверждения ──
    private var codeSheet: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: YMSpace.lg) {
                Text(confirmTarget != nil ? "Мы отправили код на \(confirmTarget!)" : "Введите код подтверждения из письма")
                    .font(YMFont.callout).foregroundStyle(YMColor.muted)
                TextField("Код", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .ymFont(22, weight: .bold)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 14)
                    .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                    .onChange(of: code) { new in code = String(new.filter(\.isNumber).prefix(6)) }
                if let saveError {
                    Text(saveError).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                }
                Button(action: confirmCode) {
                    if saving { ProgressView().tint(YMColor.onAccent) } else { Text("Подтвердить") }
                }
                .buttonStyle(YMPrimaryButtonStyle())
                .disabled(code.isEmpty || saving)
                .opacity((code.isEmpty || saving) ? 0.5 : 1)

                Button("Код не приходит? Написать в поддержку") {
                    afterCodeSheet = .support
                    showCodeSheet = false; code = ""
                }
                .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                .frame(maxWidth: .infinity)
                .disabled(saving)

                Spacer()
            }
            .padding(YMSpace.xl)
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle("Подтверждение")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { showCodeSheet = false; code = "" }
                        .disabled(saving)
                }
                // VStack без прокрутки: у цифровой клавиатуры иначе нет способа закрыться.
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Готово") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    // ── Лист «Написать в поддержку» ──
    private var supportSheet: some View {
        SupportComposeSheet(
            onCancel: { showSupportSheet = false },
            // Раньше лист просто закрывался — непонятно, ушло ли обращение.
            onSent: { showSupportSheet = false; saveError = nil
                      supportNotice = "Обращение отправлено — поддержка свяжется с вами." }
        )
    }

    // ── Data ──
    private func load() async {
        loading = true
        loadError = nil
        do {
            let p: Profile = try await API.shared.get("api/v1/profile")
            await MainActor.run {
                name = p.name ?? ""; email = p.email ?? ""; phone = p.phone ?? ""
                origName = name; origEmail = email; origPhone = phone
                origBirthday = BirthdayLogic.date(p.birthday).map { BirthdayLogic.string($0) } ?? ""
                birthday = BirthdayLogic.date(p.birthday)
                birthdayChangeableAt = p.birthdayChangeableAt
                emailVerified = p.emailVerified
                emailProblem = p.emailProblem
                avatarPath = p.avatar
                loading = false
            }
        } catch is CancellationError {
            // Ушли с экрана посреди загрузки — при следующем появлении грузим
            // снова, иначе скелетон оставался навсегда.
            await MainActor.run { didLoad = false }
        } catch {
            await MainActor.run {
                loadError = (error as? APIError)?.errorDescription ?? "Не удалось загрузить профиль"
                loading = false
            }
        }
    }

    // Что реально изменилось относительно загруженного профиля.
    private func buildChanges() -> [String: String] {
        var m: [String: String] = [:]
        let n = trimmedName
        if !n.isEmpty && n != origName { m["name"] = n }
        let e = email.trimmingCharacters(in: .whitespaces)
        if e != origEmail { m["email"] = e }
        // Только цифры и «+», как в Android: «8 (938) 112-11-91» с пробелами и
        // скобками уходил на сервер как есть.
        let p = phone.filter { $0.isASCII && ($0.isNumber || $0 == "+") }
        let op = origPhone.filter { $0.isASCII && ($0.isNumber || $0 == "+") }
        if !p.isEmpty && p != op { m["phone"] = p }
        if !password.isEmpty { m["password"] = password }
        return m
    }

    private func save() {
        guard canSave else { return }
        saveError = nil
        let m = buildChanges()
        if m.isEmpty && !birthdayChanged { saveError = "Нет изменений"; return }
        let sensitive = m["email"] != nil || m["phone"] != nil || m["password"] != nil
        if birthdayChanged {
            // День рождения уходит отдельным запросом; ошибку сервера («раз в год» и т. п.) показываем как есть.
            saving = true
            let bd = birthdayString
            Task {
                do {
                    try await API.shared.putVoid("api/v1/profile", body: BirthdayBody(birthday: bd))
                } catch {
                    await MainActor.run {
                        Haptics.error()
                        saveError = (error as? APIError)?.errorDescription ?? "Не удалось сохранить дату рождения"
                        saving = false
                    }
                    return
                }
                let fresh: Profile? = try? await API.shared.get("api/v1/profile", fresh: true)
                await MainActor.run {
                    origBirthday = bd
                    if let fresh { birthdayChangeableAt = fresh.birthdayChangeableAt }
                    saving = false
                    if m.isEmpty { Haptics.success(); dismiss() }
                    else { saveRest(m, sensitive: sensitive) }
                }
            }
            return
        }
        saveRest(m, sensitive: sensitive)
    }

    /// Остальные поля профиля: чувствительные — через код на почту, имя — сразу.
    private func saveRest(_ m: [String: String], sensitive: Bool) {
        if sensitive {
            pendingChanges = m
            requestConfirm("email")         // → код на почту
        } else {
            // Только имя — сохраняем сразу, без подтверждения.
            saving = true
            Task {
                do {
                    try await API.shared.putVoid("api/v1/profile",
                        body: EditProfileBody(name: trimmedName, email: nil, phone: nil, password: nil))
                    await MainActor.run { Haptics.success(); saving = false; dismiss() }
                } catch {
                    await MainActor.run {
                        Haptics.error()
                        saveError = (error as? APIError)?.errorDescription ?? "Не удалось сохранить изменения"
                        saving = false
                    }
                }
            }
        }
    }

    // Запросить подтверждение выбранным способом (call | email).
    private func requestConfirm(_ method: String) {
        saving = true; saveError = nil
        // А114: при неживой почте сервер подтверждает смену текущим паролем.
        let pw = currentPassword
        let body = ChangeRequestBody(changes: pendingChanges, method: method,
                                     password: askCurrentPassword && !pw.isEmpty ? pw : nil)
        Task {
            do {
                let r: ChangeRequestResult = try await API.shared.post(
                    "api/v1/profile/change/request", body: body)
                await MainActor.run {
                    saving = false
                    currentPasswordError = nil
                    codeMode = .change
                    confirmTarget = r.target
                    code = r.debugCode ?? ""
                    showCodeSheet = true
                }
            } catch {
                await MainActor.run {
                    Haptics.error()
                    saving = false
                    let api = error as? APIError
                    let msg = api?.errorDescription ?? "Не удалось отправить код"
                    if api?.isEmailInvalid == true {
                        // Опечатка в новой почте или неживой адрес — у поля почты.
                        emailError = msg; emailFix = api?.emailSuggestion
                    } else if api?.need == "password" {
                        // Неживая почта: нужен текущий пароль (пустой или неверный).
                        needCurrentPassword = true
                        currentPasswordError = msg
                    } else if api?.need == "new_email" {
                        // Неживая почта: сначала только новая почта (и имя).
                        emailError = msg; emailFix = nil
                    } else {
                        saveError = msg
                    }
                }
            }
        }
    }

    // А114: «Подтвердить» у неподтверждённой почты — код на текущий адрес.
    private func requestVerify() {
        guard !verifying, !saving else { return }
        verifying = true; saveError = nil; verifyNotice = nil
        Task {
            do {
                let r: EmailVerifyResult = try await API.shared.post(
                    "api/v1/profile/email/verify", body: [String: String]())
                await MainActor.run {
                    verifying = false
                    if r.already == true || r.emailVerified == true {
                        emailVerified = true; emailProblem = nil
                        verifyNotice = "Почта подтверждена"
                        return
                    }
                    codeMode = .verify
                    confirmTarget = r.email
                    code = r.debugCode ?? ""
                    showCodeSheet = true
                }
            } catch {
                await MainActor.run {
                    Haptics.error()
                    verifying = false
                    saveError = (error as? APIError)?.errorDescription ?? "Не удалось отправить код"
                }
            }
        }
    }

    // А114: код из письма → почта подтверждена (экран не закрываем).
    private func confirmVerify(_ c: String) {
        saving = true; saveError = nil
        Task {
            do {
                let _: EmptyResp = try await API.shared.post(
                    "api/v1/profile/email/verify/confirm", body: ChangeConfirmBody(code: c))
                await MainActor.run {
                    Haptics.success(); saving = false
                    code = ""
                    // Код дошёл — адрес живой (сервер снимает и пометку «не доходят»).
                    emailVerified = true; emailProblem = nil
                    verifyNotice = "Почта подтверждена"
                    afterCodeSheet = .none
                    showCodeSheet = false
                }
            } catch {
                await MainActor.run {
                    Haptics.error(); saving = false
                    saveError = (error as? APIError)?.errorDescription ?? "Неверный код"
                }
            }
        }
    }

    // Подтвердить код → сервер применяет изменения.
    private func confirmCode() {
        let c = code.trimmingCharacters(in: .whitespaces)
        guard !c.isEmpty, !saving else { return }
        if codeMode == .verify { confirmVerify(c); return }
        saving = true; saveError = nil
        Task {
            do {
                try await API.shared.postVoid("api/v1/profile/change/confirm", body: ChangeConfirmBody(code: c))
                await MainActor.run {
                    Haptics.success(); saving = false
                    password = ""; code = ""
                    if showCodeSheet { afterCodeSheet = .close; showCodeSheet = false } else { dismiss() }
                }
            } catch {
                await MainActor.run {
                    Haptics.error(); saving = false
                    saveError = (error as? APIError)?.errorDescription ?? "Неверный код"
                }
            }
        }
    }

}

private struct EditProfileErrorState: View {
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
        .padding(.top, 60)
    }
}

/// Лист «Написать в поддержку» — создаёт тикет через POST api/v1/support.
/// Самодостаточный: свой стейт, свой сетевой вызов. onSent вызывается при успехе.
private struct SupportComposeSheet: View {
    let onCancel: () -> Void
    let onSent: () -> Void

    @State private var message = ""
    @State private var sending = false
    @State private var error: String?

    private struct Payload: Encodable { let subject: String?; let message: String }

    // Переводы строк тоже пустота: пять «Enter» проходили проверку и уходили
    // в поддержку пустым обращением.
    private var canSend: Bool { message.trimmingCharacters(in: .whitespacesAndNewlines).count >= 5 && !sending }

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: YMSpace.lg) {
                // Экрана обращений в приложении нет — обещание «ответим прямо в
                // приложении» было неправдой: человек ждал ответа там, где его не будет.
                Text("Опишите проблему — поддержка свяжется с вами по контактам из профиля.")
                    .font(YMFont.callout).foregroundStyle(YMColor.muted)
                ZStack(alignment: .topLeading) {
                    if message.isEmpty {
                        Text("Ваше сообщение…")
                            .ymFont(15).foregroundStyle(YMColor.muted)
                            .padding(.horizontal, 14).padding(.vertical, 16)
                    }
                    TextEditor(text: $message)
                        .frame(minHeight: 140)
                        .padding(6)
                        .scrollContentBackground(.hidden)
                        .background(YMColor.surface2, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                        // Паритет с Android: сервер молча обрезает обращение до 4000
                        // символов (POST api/v1/support) — ограничиваем прямо в поле.
                        .onChange(of: message) { v in if v.count > 4000 { message = String(v.prefix(4000)) } }
                }
                if let error {
                    Text(error).font(YMFont.caption).foregroundStyle(YMColor.statusCancel)
                } else if !canSend && !sending && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // Сообщение короче 5 знаков гасило «Отправить» без объяснения.
                    Text("Напишите хотя бы 5 символов")
                        .font(YMFont.caption).foregroundStyle(YMColor.muted)
                }
                Button(action: send) {
                    if sending { ProgressView().tint(YMColor.onAccent) } else { Text("Отправить") }
                }
                .buttonStyle(YMPrimaryButtonStyle())
                .disabled(!canSend)
                .opacity(canSend ? 1 : 0.5)
                Spacer()
            }
            .padding(YMSpace.xl)
            .background(YMColor.bg.ignoresSafeArea())
            .navigationTitle("Поддержка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена", action: onCancel).disabled(sending) }
            }
        }
        // Пока обращение уходит, лист не закрывается: закрытый смахиванием
        // прятал ошибку отправки, и человек считал, что написал в поддержку.
        // Набранный текст случайным смахиванием тоже не теряем: «Отмена» закрывает.
        .interactiveDismissDisabled(sending || !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func send() {
        let msg = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard msg.count >= 5, !sending else { return }
        sending = true; error = nil
        Task {
            do {
                try await API.shared.postVoid("api/v1/support",
                    body: Payload(subject: "Не могу подтвердить смену данных", message: msg))
                await MainActor.run { sending = false; Haptics.success(); onSent() }
            } catch {
                await MainActor.run {
                    sending = false; Haptics.error()
                    self.error = (error as? APIError)?.errorDescription ?? "Не удалось отправить обращение"
                }
            }
        }
    }
}
