//
//  AuthView.swift
//  Yumurta — маркетплейс (iOS, SwiftUI)
//
//  Экран входа/регистрации премиум-клиента (flash call убран — дорого).
//
//   Вход:  POST api/v1/auth/login  {login, password}  → {user, token, refresh, redirect}
//          login — email ИЛИ телефон.
//   Регистрация (2 шага, подтверждение почты):
//     1) POST api/v1/auth/register/request {name, phone, email, password} → {sent, ttl, email, debug_code}
//        (сервер шлёт 6-значный код на почту)
//     2) POST api/v1/auth/register/confirm {email, code} → {user, token, refresh, redirect}
//
//  Токены сохраняются через Session.signIn(token, refresh:): access → "token"
//  (Authorization: Bearer), refresh → "refresh_token". isLoggedIn флипается реактивно.
//
//  API.post<T> декодирует уже env.data. Ключи snake_case (debug_code) маппятся
//  авто-конвертером .convertFromSnakeCase.
//

import SwiftUI
import UIKit
import AuthenticationServices

// MARK: - DTO (полезная нагрузка `data` конверта v1)

/// Ответ register/request: подтверждение отправки + замаскированный email + dev-код.
private struct RegRequestResult: Decodable {
    let sent: Bool?
    let ttl: Int?
    let email: String?      // замаскированный адрес для UI
    let debugCode: String?  // dev-режим (debug_code → debugCode)
}

/// Ответ login / register/confirm: токены доступа и продления.
struct AuthTokens: Decodable {
    let token: String?
    let refresh: String?
    /// user.id из ответа входа — только чтобы узнать, тот же ли это человек.
    let user: AuthUser?
}

/// Из `user` берём один id. Разбор не бросает ошибок: неожиданная форма
/// `user` не должна ломать сам вход.
struct AuthUser: Decodable {
    let id: Int?
    private enum K: String, CodingKey { case id }
    init(from decoder: Decoder) throws {
        var v: Int? = nil
        if let c = try? decoder.container(keyedBy: K.self),
           let w = try? c.decode(LenientInt.self, forKey: .id) { v = w.wrappedValue }
        id = v
    }
}

/// Кто входил в этом телефоне последним. Сессия, кончившаяся сама (401),
/// оставляет корзину, историю поиска и «недавно смотрели» — чтобы тот же
/// человек вошёл и продолжил. Но если входит ДРУГОЙ человек, раньше он
/// получал всё это от прежнего. Явный выход чистит данные сам и забывает id.
enum AuthLastUser {
    static let key = "auth_last_user_id"
    static func forget() { UserDefaults.standard.removeObject(forKey: key) }
    /// Вход, сделанный до этой версии: id ещё не записан — запоминаем по профилю.
    static func seed(_ uid: Int?) {
        guard let uid, uid > 0, UserDefaults.standard.integer(forKey: key) == 0 else { return }
        UserDefaults.standard.set(uid, forKey: key)
    }
    /// Профиль — точный источник: кто сейчас вошёл. Иначе после выхода по 401
    /// и входа другого человека без id в ответе чужим считались бы его же пуши.
    static func confirm(_ uid: Int?) {
        guard let uid, uid > 0 else { return }
        UserDefaults.standard.set(uid, forKey: key)
    }
    /// Вызывать до signIn. Другой id — чистим локальные данные прежнего.
    @MainActor static func switchTo(_ uid: Int?) {
        guard let uid, uid > 0 else { return }
        let prev = UserDefaults.standard.integer(forKey: key)
        if prev != 0 && prev != uid {
            // Cart.clear() снимает и неотвеченное оформление прежнего (AT-3).
            Cart.shared.clear()
            LodgingPendingStore.clearAll()
            SearchHistoryStore.clear()
            CityFindHistory.clear()
            RecentStore.clear()
            OrderChatDraft.clearAll()
            ThreadOutbox.clearAll()
            PDExportFile.purge()
            // Черновик оформления (комментарий, стол, промокод) прежнего
            // человека не должен достаться новому.
            CheckoutDraft.clear()
        }
        // Выход по 401 оставляет черновики / «Не отправлено» «Чата города», черновик записи «Мой город»
        // и Live Activity заказа в пути (тот же человек войдёт снова). Входит не тот или прежний
        // неизвестен (0) — снимаем: гостю чат и записи недоступны, гостевого здесь ничего не теряется.
        if prev != uid {
            CityChatCache.shared.clear()
            CityComposeDraftStore.clear()
            CourierSignupDraft.clearAll()
            OrderLiveActivity.endAll()
        }
        UserDefaults.standard.set(uid, forKey: key)
    }
}

// MARK: - AuthView

struct AuthView: View {
    var onAuthed: (() -> Void)? = nil

    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Вход по паролю; регистрация — форма → код с почты.
    private enum Step { case password, register, registerCode }
    @State private var step: Step = .password

    // Вход
    @State private var loginField = ""
    @State private var password = ""
    // Регистрация
    @State private var name = ""
    @State private var phone = ""
    @State private var regEmail = ""
    // Подтверждение почты
    @State private var code = ""
    @State private var sentMask: String?
    /// Повторная отправка кода: раньше ни паузы, ни отклика — каждое нажатие
    /// слало новое письмо (быстро упирались в лимит 429), а на экране ничего
    /// не менялось, и было непонятно, ушёл ли код. Теперь пауза 60 с с отсчётом.
    @State private var resendLeft = 0
    @State private var resendTimer: Task<Void, Never>?
    @State private var notice: String?

    @State private var busy = false
    @State private var error: String?
    /// «Забыли пароль?» — страница восстановления сайта во встроенном Safari.
    @State private var forgotOpen = false
    /// Восстановление пароля — только по почте (страница сайта, ссылка приходит в письме).
    private static let forgotURL = URL(string: "\(API.base)/forgot-password")
    /// 152-ФЗ: отдельная галочка согласия на обработку ПДн — при каждом показе экрана не отмечена.
    @State private var pdChecked = false
    /// Время отметки согласия при регистрации: в register/request и тем же — в register/confirm.
    @State private var regConsentAt: String?
    @State private var pdError = false
    /// А114: 422 email_invalid на «Получить код» — текст у поля почты и
    /// исправленный адрес для кнопки «Исправить на …» (nil — подсказки нет).
    @State private var emailError: String?
    @State private var emailFix: String?

    /// Вход через соцсети: кнопки приходят с сервера (пусто/ошибка — кнопок нет).
    @State private var providers: [SocialProvider] = []
    @State private var socialBusy = false
    @State private var social = SocialLoginSession()
    /// П-110: сервер включил «Вход с Apple» (apple_signin) + сырой nonce текущей попытки.
    @State private var appleEnabled = false
    @State private var appleNonce = ""
    /// Идёт вход с Apple (от onRequest до onCompletion): второй onRequest nonce не перезаписывает.
    @State private var appleInFlight = false
    @Environment(\.colorScheme) private var colorScheme

    @FocusState private var focused: Field?
    private enum Field { case login, password, name, phone, email, newPassword, code }

    // MARK: Нормализация / валидация

    private func normalizedPhone() -> String {
        let digits = phone.filter(\.isNumber)
        let d: String
        switch true {
        case digits.count == 11 && digits.hasPrefix("8"): d = "7" + digits.dropFirst()
        case digits.count == 11 && digits.hasPrefix("7"): d = digits
        case digits.count == 10:                          d = "7" + digits
        default:                                          d = digits
        }
        return "+" + d
    }

    /// Паритет с Android и сервером (isValidPhone: 7XXXXXXXXXX после нормализации):
    /// 10 цифр или 11, начиная с 7/8. Раньше подходили любые 10–11 цифр
    /// («9…» с лишней цифрой), и сервер отвечал «Некорректный телефон».
    private var phoneValid: Bool {
        let d = phone.filter { $0.isASCII && $0.isNumber }
        if d.count == 10 { return true }
        return d.count == 11 && (d.hasPrefix("7") || d.hasPrefix("8"))
    }
    private var emailValid: Bool {
        let e = regEmail.trimmingCharacters(in: .whitespaces)
        return e.contains("@") && (e.split(separator: "@").last?.contains(".") ?? false) && !e.hasSuffix("@")
    }
    private var passwordValid: Bool { !loginField.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty }
    private var registerValid: Bool {
        name.trimmingCharacters(in: .whitespaces).count >= 2 && phoneValid && emailValid && password.count >= 6
    }
    private var codeValid: Bool { code.filter(\.isNumber).count == 6 }

    /// Почему «Получить код» ещё серая. Раньше кнопка молча не нажималась
    /// (пароль из 5 символов, телефон с лишней цифрой) — «кнопка не работает».
    /// Показываем, только когда человек уже начал заполнять форму.
    private var registerHint: String? {
        guard step == .register, !registerValid else { return nil }
        let started = !name.isEmpty || !phone.isEmpty || !regEmail.isEmpty || !password.isEmpty
        guard started else { return nil }
        if name.trimmingCharacters(in: .whitespaces).count < 2 { return "Укажите имя — минимум 2 буквы" }
        if !phoneValid { return "Номер в формате +7 900 000-00-00" }
        if !emailValid { return "Проверьте адрес почты — на него придёт код" }
        return "Пароль — минимум 6 символов"
    }

    private var actionEnabled: Bool {
        guard !busy else { return false }
        switch step {
        case .password:     return passwordValid
        case .register:     return registerValid
        case .registerCode: return codeValid
        }
    }

    private var actionTitle: String {
        if busy { return "Подождите…" }
        switch step {
        case .password:     return "Войти"
        case .register:     return "Получить код"
        case .registerCode: return "Подтвердить"
        }
    }

    // MARK: Body

    var body: some View {
        ZStack(alignment: .top) {
            YMColor.bg.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    topBar
                    logo.padding(.top, YMSpace.xxl)
                    heading.padding(.top, YMSpace.lg)
                    fields.padding(.top, YMSpace.xxl)

                    if let error, !error.isEmpty {
                        Text(error)
                            .font(YMFont.subhead)
                            .foregroundStyle(YMColor.statusCancel)
                            .padding(.top, YMSpace.sm)
                            // VoiceOver: фокус остаётся на «Войти» — ошибку произносим сами (как ErrorToast).
                            .task(id: error) {
                                UIAccessibility.post(notification: .announcement, argument: error)
                            }
                    } else if let notice, !notice.isEmpty {
                        Text(notice)
                            .font(YMFont.subhead)
                            .foregroundStyle(YMColor.muted)
                            .padding(.top, YMSpace.sm)
                    } else if let hint = registerHint {
                        Text(hint)
                            .font(YMFont.subhead)
                            .foregroundStyle(YMColor.muted)
                            .padding(.top, YMSpace.sm)
                    }

                    // 152-ФЗ: галочка — на входе (пароль, ключ доступа) и в регистрации; на шаге кода согласие уже дано.
                    if step != .registerCode {
                        PdConsentRow(checked: $pdChecked, showError: pdError)
                            .padding(.top, YMSpace.md)
                            .onChange(of: pdChecked) { on in if on { pdError = false } }
                    }

                    Button(action: act) {
                        HStack(spacing: YMSpace.sm) {
                            if busy { ProgressView().tint(YMColor.onAccent) }
                            Text(actionTitle)
                        }
                    }
                    .buttonStyle(YMPrimaryButtonStyle())
                    .disabled(!actionEnabled)
                    .opacity(actionEnabled ? 1 : 0.55)
                    .padding(.top, YMSpace.xl)

                    if step == .password {
                        Button(action: loginByPasskey) {
                            Label("Войти с ключом доступа", systemImage: "person.badge.key.fill")
                                .font(YMFont.subhead)
                                .foregroundStyle(YMColor.accent)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, YMSpace.md)
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        .accessibilityLabel("Войти с ключом доступа")
                        .accessibilityHint("Вход по Face ID или Touch ID без пароля")
                        .padding(.top, YMSpace.sm)

                        socialButtons
                    }

                    footerLinks.padding(.top, YMSpace.md)
                }
                .ymReadableWidth()
                .padding(.horizontal, YMSpace.xl)
                .padding(.bottom, YMSpace.xxxl)
            }
            // У цифровой клавиатуры (телефон, код) нет «Готово»: на маленьком
            // экране она закрывала кнопку. Убирается жестом прокрутки.
            .scrollDismissesKeyboard(.interactively)
        }
        .animation(YMMotion.adaptive(YMMotion.spring, reduceMotion: reduceMotion), value: step)
        .task { await loadProviders() }
        .onDisappear { social.cancel() }
        .sheet(isPresented: $forgotOpen) {
            if let url = Self.forgotURL {
                SafariSheet(url: url).ignoresSafeArea()
            }
        }
    }

    // MARK: Вход через соцсети

    @ViewBuilder
    private var socialButtons: some View {
        if !providers.isEmpty || appleEnabled {
            VStack(spacing: YMSpace.sm) {
                Text("Или войти через")
                    .font(YMFont.caption)
                    .foregroundStyle(YMColor.muted)
                    .frame(maxWidth: .infinity)
                // П-110: «Вход с Apple» — выше остальных (правило App Store 4.8).
                if appleEnabled { appleButton }
                ForEach(providers, id: \.stableId) { p in
                    Button {
                        Haptics.light()
                        loginBySocial(p)
                    } label: {
                        Text(socialBusy ? "Подождите…" : "Войти через \(p.name ?? "")")
                            .font(YMFont.subhead)
                            .foregroundStyle(YMColor.text)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                                    .strokeBorder(YMColor.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || socialBusy)
                    .opacity(pdChecked ? 1 : 0.55)
                    .accessibilityLabel("Войти через \(p.name ?? "")")
                }
            }
            .padding(.top, YMSpace.md)
        }
    }

    private func loadProviders() async {
        do {
            let cfg: SocialConfig = try await API.shared.get("api/v1/auth/social/config")
            providers = (cfg.providers ?? []).filter { $0.isUsable }
            appleEnabled = AppleSignIn.enabledInBuild && cfg.appleSignin == true
        } catch {
            providers = []
            appleEnabled = false
        }
    }

    // MARK: П-110 Вход с Apple

    private var appleButton: some View {
        SignInWithAppleButton(.signIn) { request in
            // Сырой nonce храним у себя, в Apple уходит его SHA-256.
            if !appleInFlight || appleNonce.isEmpty {
                appleNonce = AppleSignIn.newNonce()
                appleInFlight = true
            }
            let raw = appleNonce
            request.requestedScopes = [.fullName, .email]
            request.nonce = AppleSignIn.sha256Hex(raw)
        } onCompletion: { result in
            handleApple(result)
        }
        .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
        .id(colorScheme)
        .frame(height: 48)
        .clipShape(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
        .allowsHitTesting(pdChecked && !busy && !socialBusy)
        .opacity(pdChecked ? 1 : 0.55)
        // Без галочки ПДн нажатие не доходит до Apple — показываем ту же подсказку, что у соцсетей.
        .overlay {
            if !pdChecked && !busy && !socialBusy {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { pdError = true; Haptics.error() }
            }
        }
        .accessibilityLabel("Войти с Apple")
    }

    @MainActor
    private func handleApple(_ result: Result<ASAuthorization, Error>) {
        // Ответ без нашего запроса (или второй на тот же nonce) — игнорируем.
        guard appleInFlight else { return }
        appleInFlight = false
        // Уже идёт вход — молча.
        if busy || socialBusy { return }
        switch result {
        case .failure(let err):
            if let e = err as? ASAuthorizationError, e.code == .canceled { return }
            error = AppleSignIn.textFailed; Haptics.error()
        case .success(let auth):
            guard let cred = auth.credential as? ASAuthorizationAppleIDCredential,
                  var json = AppleSignIn.body(cred, nonce: appleNonce) else {
                error = AppleSignIn.textFailed; Haptics.error()
                return
            }
            guard PdConsent.allowed(pdChecked) else { pdError = true; Haptics.error(); return }
            json.merge(PdConsent.fields(PdConsent.now())) { _, new in new }
            socialBusy = true; busy = true; error = nil
            sendApple(json, appleUserId: cred.user)
        }
    }

    private func sendApple(_ json: [String: Any], appleUserId: String) {
        Task { @MainActor in
            defer { socialBusy = false }
            do {
                let t: AuthTokens = try await API.shared.postJSON("api/v1/auth/apple", json: json)
                finish(t, social: true)
                // Запоминаем только после успешного входа (finish выше сам не стирает id).
                if session.isLoggedIn { AppleSignInState.remember(appleUserId) }
            } catch {
                busy = false
                if error is CancellationError { return }
                if let api = error as? APIError {
                    switch api {
                    case .http(let s) where s == 404:
                        self.error = AppleSignIn.textUnavailable; Haptics.error(); return
                    case .rejected(let status, _, _) where status == 404:
                        self.error = AppleSignIn.textUnavailable; Haptics.error(); return
                    default:
                        break
                    }
                }
                fail(error, fallback: AppleSignIn.textFailed)
            }
        }
    }

    /// Браузер → билет → POST auth/social/ticket → тот же finish(), что у пароля.
    private func loginBySocial(_ p: SocialProvider) {
        guard !busy, !socialBusy, !social.active else { return }
        // 152-ФЗ: вход через соцсеть может создать аккаунт — нужна та же галочка согласия, что при регистрации.
        guard PdConsent.allowed(pdChecked) else { pdError = true; Haptics.error(); return }
        socialBusy = true; error = nil
        Task { @MainActor in
            defer { socialBusy = false }
            switch await social.start(p) {
            case .cancelled:
                break
            case .denied:
                error = SocialPkce.textDenied; Haptics.error()
            case .failed:
                error = SocialPkce.textFailed; Haptics.error()
            case .ticket(let ticket, let verifier):
                busy = true
                do {
                    var json: [String: Any] = ["ticket": ticket, "verifier": verifier]
                    json.merge(PdConsent.fields(PdConsent.now())) { _, new in new }
                    let t: AuthTokens = try await API.shared.postJSON("api/v1/auth/social/ticket", json: json)
                    finish(t, social: true)
                } catch {
                    busy = false
                    if error is CancellationError { return }
                    if let api = error as? APIError {
                        switch api {
                        case .unauthorized, .guestNeedsLogin:
                            self.error = SocialPkce.textTicket; Haptics.error(); return
                        case .rejected(let status, _, _) where status == 401:
                            self.error = SocialPkce.textTicket; Haptics.error(); return
                        default:
                            break
                        }
                    }
                    fail(error, fallback: SocialPkce.textTicket)
                }
            }
        }
    }

    // MARK: Шапка «← Назад»

    private var topBar: some View {
        HStack {
            Button {
                Haptics.light()
                back()
            } label: {
                Image(systemName: "chevron.left")
                    .accessibilityLabel("Назад")
                    .ymIcon(17, weight: .bold)
                    .foregroundStyle(YMColor.text)
                    .frame(width: 38, height: 38)
                    .background(YMColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(YMColor.hairline, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.top, YMSpace.md)
    }

    // MARK: Логотип

    private var logo: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(LinearGradient(colors: [YMPalette.goldBright, YMPalette.goldDeep],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 64, height: 64)
            .overlay(
                Text("Y").ymFont(34, weight: .heavy)
                    .foregroundStyle(YMPalette.goldInk)
            )
            .shadow(color: YMPalette.gold.opacity(0.45), radius: 20, y: 10)
    }

    // MARK: Заголовок + подзаголовок

    private var heading: some View {
        VStack(alignment: .leading, spacing: YMSpace.xs) {
            Text(titleText)
                .ymFont(30, weight: .heavy)
                .tracking(-0.6)
                .foregroundStyle(YMColor.text)
            Text(subtitleText)
                .font(YMFont.body)
                .foregroundStyle(YMColor.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleText: String {
        switch step {
        case .password:     return "Вход"
        case .register:     return "Регистрация"
        case .registerCode: return "Подтвердите почту"
        }
    }

    private var subtitleText: String {
        switch step {
        case .password:     return "Введите почту или телефон и пароль"
        case .register:     return "Заполните данные — на почту придёт код подтверждения"
        case .registerCode: return "Мы отправили 6-значный код на \(sentMask ?? regEmail.trimmingCharacters(in: .whitespaces))"
        }
    }

    // MARK: Поля ввода

    @ViewBuilder
    private var fields: some View {
        switch step {
        case .password:
            VStack(alignment: .leading, spacing: YMSpace.md) {
                AuthField(placeholder: "Телефон или почта",text: $loginField.phoneInput)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.username)
                    .focused($focused, equals: .login)
                    .submitLabel(.next)
                    .onSubmit { focused = .password }
                    .onAppear { focused = .login }
                AuthField(placeholder: "Пароль", text: $password, secure: true)
                    .textContentType(.password)
                    .focused($focused, equals: .password)
                    .submitLabel(.go)
                    .onSubmit { if actionEnabled { act() } }
                forgotLink
            }

        case .register:
            VStack(alignment: .leading, spacing: YMSpace.md) {
                AuthField(placeholder: "Ваше имя", text: $name)
                    .textContentType(.name)
                    .textInputAutocapitalization(.words)
                    .focused($focused, equals: .name)
                    .submitLabel(.next)
                    .onSubmit { focused = .phone }
                    .onAppear { focused = .name }
                AuthField(placeholder: "+7 900 000-00-00", text: $phone.phoneInput)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .focused($focused, equals: .phone)
                AuthField(placeholder: "Почта", text: $regEmail)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textContentType(.emailAddress)
                    .focused($focused, equals: .email)
                    .submitLabel(.next)
                    .onSubmit { focused = .newPassword }
                    // Адрес поправили (сами или кнопкой) — прежний отказ к нему не относится.
                    .onChange(of: regEmail) { _ in emailError = nil; emailFix = nil }
                if let m = emailError {
                    EmailFixHint(message: m, suggestion: emailFix) { fixed in regEmail = fixed }
                }
                AuthField(placeholder: "Пароль (минимум 6 символов)", text: $password, secure: true)
                    .textContentType(.newPassword)
                    .focused($focused, equals: .newPassword)
                    .submitLabel(.go)
                    .onSubmit { if actionEnabled { act() } }
            }

        case .registerCode:
            AuthField(placeholder: "Код из письма", text: $code)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(YMFont.title2)
                .multilineTextAlignment(.center)
                .focused($focused, equals: .code)
                .onAppear { focused = .code }
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("Готово") { focused = nil }
                    }
                }
                .onChange(of: code) { new in
                    code = String(new.filter(\.isNumber).prefix(6))
                }
        }
    }

    /// Раньше восстановить пароль из приложения было нельзя: после «Слишком много
    /// неверных попыток» или забытого пароля — тупик (регистрация на ту же почту — 409).
    private var forgotLink: some View {
        HStack {
            Spacer(minLength: 0)
            Button(action: openForgot) {
                Text("Забыли пароль?")
                    .font(YMFont.subhead)
                    .foregroundStyle(YMColor.accent)
                    .padding(.vertical, YMSpace.xs)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityHint("Откроет восстановление пароля: ссылка придёт на почту")
        }
    }

    private func openForgot() {
        Haptics.light()
        focused = nil
        forgotOpen = true
    }

    // MARK: Нижние ссылки

    @ViewBuilder
    private var footerLinks: some View {
        if step == .registerCode {
            linkButton(resendLeft > 0 ? "Отправить код повторно через \(resendLeft) с" : "Отправить код повторно",
                       enabled: resendLeft == 0) { registerRequest() }
        }
        if step == .password || step == .register {
            linkButton(step == .register ? "Уже есть аккаунт? Войти" : "Регистрация") {
                back(to: step == .register ? .password : .register)
            }
        }
    }

    private func linkButton(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: { Haptics.light(); action() }) {
            Text(title)
                .font(YMFont.subhead)
                .foregroundStyle(enabled ? YMColor.accent : YMColor.muted)
                .frame(maxWidth: .infinity)
                .padding(.vertical, YMSpace.sm)
        }
        .buttonStyle(.plain)
        .disabled(busy || !enabled)
    }

    /// Пауза перед следующей повторной отправкой кода (см. resendLeft).
    private func startResendCooldown() {
        resendTimer?.cancel()
        resendLeft = 60
        // Считаем от момента-цели по монотонным часам, а не «−1 каждую секунду»:
        // после сворачивания приложения и смены времени на телефоне остаток верный.
        let deadline = (Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000) + 60
        resendTimer = Task { @MainActor in
            while resendLeft > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                resendLeft = max(0, Int((deadline - (Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000)).rounded(.up)))
            }
        }
    }

    // MARK: Переходы

    private func back(to step: Step) {
        self.step = step
        error = nil
        notice = nil
    }

    /// Кнопка «назад» в шапке: registerCode → register → password → закрыть.
    private func back() {
        switch step {
        case .password:     dismiss()
        case .register:     back(to: .password)
        case .registerCode: code = ""; back(to: .register)
        }
    }

    // MARK: Действия

    private func act() {
        switch step {
        case .password:     loginByPassword()
        case .register:     registerRequest()
        case .registerCode: registerConfirm()
        }
    }

    /// Вход логин(email/телефон) + пароль → токены.
    private func loginByPassword() {
        guard passwordValid, !busy else { return }
        guard PdConsent.allowed(pdChecked) else { pdError = true; Haptics.error(); return }
        busy = true; error = nil
        Task {
            do {
                // postJSON: pd_consent — bool, как на Android (П-74 п.4).
                var json: [String: Any] = ["login": loginField.trimmingCharacters(in: .whitespaces), "password": password]
                json.merge(PdConsent.fields(PdConsent.now())) { _, new in new }
                let t: AuthTokens = try await API.shared.postJSON("api/v1/auth/login", json: json)
                finish(t)
            } catch {
                fail(error, fallback: "Неверный логин или пароль")
            }
        }
    }

    /// Вход по ключу доступа - дальше тот же finish(), что у пароля.
    private func loginByPasskey() {
        guard !busy else { return }
        guard PdConsent.allowed(pdChecked) else { pdError = true; Haptics.error(); return }
        busy = true; error = nil
        Task { @MainActor in
            switch await Passkeys.signIn(consentAt: PdConsent.now()) {
            case .ok(let t): finish(t)
            case .cancelled: busy = false
            case .fail(let m): busy = false; error = m; Haptics.error()
            }
        }
    }

    /// Шаг 1 регистрации: отправить код на почту.
    private func registerRequest() {
        guard registerValid, !busy else { return }
        guard PdConsent.allowed(pdChecked) else { pdError = true; Haptics.error(); return }
        busy = true; error = nil
        let consentAt = PdConsent.now()
        regConsentAt = consentAt
        var body: [String: Any] = [
            "name": name.trimmingCharacters(in: .whitespaces),
            "phone": normalizedPhone(),
            "email": regEmail.trimmingCharacters(in: .whitespaces),
            "password": password,
        ]
        body.merge(PdConsent.fields(consentAt)) { _, new in new }
        Task {
            do {
                let r: RegRequestResult = try await API.shared.postJSON("api/v1/auth/register/request", json: body)
                await MainActor.run {
                    let resent = step == .registerCode
                    busy = false
                    sentMask = r.email
                    // После повторной отправки прежний набранный код уже не тот —
                    // поле очищаем (как Android), иначе «Подтвердить» слало старый
                    // и получало «Неверный код». dev-режим — подставляем новый.
                    if let dc = r.debugCode, !dc.isEmpty { code = dc } else { code = "" }
                    Haptics.success()
                    back(to: .registerCode)
                    if resent { notice = "Новый код отправлен на почту" }
                    startResendCooldown()
                }
            } catch {
                // А114: опечатка в почте / неживой адрес — текст у поля почты.
                if let api = error as? APIError, api.isEmailInvalid {
                    let msg = api.errorDescription ?? "Проверьте адрес почты"
                    let fix = api.emailSuggestion
                    await MainActor.run {
                        busy = false
                        if step == .registerCode { code = ""; back(to: .register) }
                        self.error = nil
                        emailError = msg
                        emailFix = fix
                        Haptics.error()
                    }
                    return
                }
                fail(error, fallback: "Не удалось отправить код")
            }
        }
    }

    /// Шаг 2 регистрации: подтвердить код → аккаунт создан, входим.
    private func registerConfirm() {
        guard codeValid, !busy else { return }
        busy = true; error = nil
        let email = regEmail.trimmingCharacters(in: .whitespaces).lowercased()
        let consentAt = regConsentAt ?? PdConsent.now()
        Task {
            do {
                // Только цифры: codeValid считает цифры, и вставленный «123 456»
                // или «123-456» проходил проверку, а сервер отвечал «Неверный код».
                var json: [String: Any] = ["email": email, "code": code.filter { $0.isASCII && $0.isNumber }]
                json.merge(PdConsent.fields(consentAt)) { _, new in new }
                let t: AuthTokens = try await API.shared.postJSON("api/v1/auth/register/confirm", json: json)
                finish(t)
            } catch {
                fail(error, fallback: "Неверный код")
            }
        }
    }

    /// Сохранение токенов + колбэк.
    @MainActor
    private func finish(_ tokens: AuthTokens, social: Bool = false) {
        busy = false
        guard let token = tokens.token, !token.isEmpty else {
            error = "Не получили токен"
            Haptics.error()
            return
        }
        AuthLastUser.switchTo(tokens.user?.id)
        PdConsent.remember()
        session.signIn(token, refresh: tokens.refresh)
        Haptics.success()
        if let onAuthed { onAuthed() } else { dismiss() }
    }

    @MainActor
    private func fail(_ error: Error, fallback: String) {
        busy = false
        if error is CancellationError { return }
        let msg = error.localizedDescription
        self.error = msg.isEmpty ? fallback : msg
        Haptics.error()
    }
}

// MARK: - AuthField (стилизованное поле под премиум-токены)

/// Поле ввода в surface-боксе с hairline. secure=true → SecureField.
private struct AuthField: View {
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false

    var body: some View {
        Group {
            if secure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .font(YMFont.body)
        .foregroundStyle(YMColor.text)
        .tint(YMColor.accent)
        .padding(.horizontal, YMSpace.lg)
        .frame(height: 54)
        .background(YMColor.surface, in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                .strokeBorder(YMColor.hairline, lineWidth: 1)
        )
    }
}
