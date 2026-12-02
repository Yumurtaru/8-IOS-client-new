//
//  ReferralView.swift — Реферальная программа (premium-клиент)
//
//  Экран «Пригласить друга»: свой код-приглашение, «Поделиться» (ShareLink) и «Копировать»,
//  счётчик приглашённых, ввод чужого кода + «Применить», блок «Как это работает».
//  Токены YM.*, light+dark, Dynamic Type, Reduce Motion. Состояния: загрузка/ошибка+Повторить/
//  программа выключена (422, без «Повторить»)/контент. Скелетоны — только до первой загрузки.
//
//  ПРИВЯЗКА К API (как в старом ReferralView + Android-аналог):
//    • GET  api/v1/referral         → ReferralInfo { code, invited, reward }
//    • POST api/v1/referral/apply   ← { code } → ReferralApplyResp { applied?, message?, reward? }
//
//  Пушится в NavigationStack профиля → системная кнопка «Назад» (как AddressesView/BookingsView).
//

import SwiftUI
import UIKit

struct ReferralView: View {
    /// Необязательный пред-заполненный код друга (например, из deeplink /r/CODE).
    var prefillCode: String? = nil

    @EnvironmentObject private var session: Session
    @State private var info: ReferralInfo?
    @State private var loading = true
    @State private var loadError: String?
    /// 422 «Реферальная программа недоступна» (выключена/нет колонок): «Повторить» тут бесполезен.
    @State private var disabledText: String?

    // Применение чужого кода.
    @State private var friendCode = ""
    @State private var didPrefill = false
    /// Код из ссылки ждёт ответа «Применить» / «Не сейчас».
    @State private var linkPrompt: String?
    /// П-95: имя друга по коду (GET referral/code/{code}); пусто — нет ответа / «Друг» — в вопросе только код.
    @State private var friendName = ""
    @State private var applying = false
    @State private var applyMsg: String?
    @State private var applyOk = false
    @State private var codeCopied = false

    /// Награда 0 (настройка площадки) — сумм не обещаем, код оставляем.
    private var reward: Int { max(0, info?.reward ?? 200) }
    /// Порог первого заказа друга (min_order); нет ключа / 0 — nil, порог не называем.
    private var minOrder: Decimal? { info?.minOrder.flatMap { $0 > 0 ? $0 : nil } }
    private var code: String { info?.code?.trimmingCharacters(in: .whitespaces) ?? "" }
    private var invited: Int { info?.invited ?? 0 }
    /// Сумма награды общим форматом денег («1 000 ₽»): было «1000 ₽»,
    /// не как на остальных экранах.
    private var rewardText: String { Money.format(Decimal(reward)) }

    // Условия сервера (Loyalty::awardReferral): бонус — на бонусный счёт обоим, когда ПЕРВЫЙ заказ друга выполнен;
    // первый заказ меньше порога referral_min_order (по товарам, без доставки) — бонуса не будет совсем, и за
    // следующие заказы тоже. Скидки на первый заказ нет («получишь N ₽ на первый заказ» было неправдой).
    // Те же тексты — Android ReferralScreen.kt.
    private var shareText: String {
        let link = "https://yumurta.ru/r/\(code)"
        if reward <= 0 { return "Заказывай в Yumurta — мой код \(code). \(link)" }
        if let m = minOrder {
            return "Заказывай в Yumurta по моему коду \(code) — получишь \(rewardText) бонусами после первого заказа от \(Money.format(m)). \(link)"
        }
        return "Заказывай в Yumurta по моему коду \(code) — получишь \(rewardText) бонусами после первого выполненного заказа. \(link)"
    }

    private var heroTitle: String {
        reward > 0 ? "Приглашайте друзей — получайте по \(rewardText)" : "Приглашайте друзей в Yumurta"
    }

    private var heroSubtitle: String {
        if reward <= 0 { return "Сейчас бонусы за приглашения не начисляются, но кодом можно поделиться." }
        if let m = minOrder {
            return "Когда друг выполнит первый заказ от \(Money.format(m)) за товары, \(rewardText) бонусами получите и вы, и он."
        }
        return "Когда первый заказ друга будет выполнен, \(rewardText) бонусами получите и вы, и он."
    }

    private var stepFriend: String {
        guard let m = minOrder else { return "Друг вводит код до первого заказа и оформляет заказ" }
        return "Друг вводит код до первого заказа и оформляет заказ от \(Money.format(m)) за товары (доставка не считается)"
    }

    private var stepReward: String {
        reward > 0 ? "Когда заказ выполнен, вы оба получаете по \(rewardText) на бонусный счёт"
            : "Бонусы за приглашения сейчас не начисляются"
    }

    /// Мелкий шрифт под шагами: засчитывается только первый заказ. Награды нет — условий не пишем.
    private var finePrint: String? {
        if reward <= 0 { return nil }
        if let m = minOrder {
            return "Засчитывается только первый заказ друга: если он меньше \(Money.format(m)) за товары, бонуса не будет — и за следующие заказы тоже."
        }
        return "Засчитывается только первый заказ друга: если он меньше минимальной суммы площадки, бонуса не будет — и за следующие заказы тоже."
    }

    var body: some View {
        ScrollView {
            content
                .padding(.horizontal, YMSpace.xl)
                .padding(.top, YMSpace.sm)
                .padding(.bottom, YMSpace.xxxl)
        }
        .background(YMColor.bg.ignoresSafeArea())
        .navigationTitle("Пригласить друга")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // Ссылку-приглашение /r/КОД чаще всего открывает тот, кто ещё не
            // вошёл. Раньше гость получал «Сессия истекла» с вечным «Повторить»,
            // и код друга пропадал. Теперь — вход; после него (.task срабатывает
            // снова при возврате на экран) код подставляется, и мы спрашиваем.
            guard session.isLoggedIn else { loading = false; return }
            await load()
            // Код из ссылки (в том числе из чата заказа и ответа «Помощника») только
            // подставляем в поле и спрашиваем «Применить код друга …?». Сервер
            // принимает код один раз — молча применённый чужой код отнимал бонус
            // у друга. Спрашиваем один раз: при возврате на экран (.task снова) не повторяем.
            if !didPrefill, let p = prefillCode?.trimmingCharacters(in: .whitespaces), !p.isEmpty, friendCode.isEmpty {
                didPrefill = true
                friendCode = p.uppercased()
                // Экран не загрузился (ошибка, программа выключена) — поле с кодом
                // останется, «Применить» под ним после «Повторить».
                if info != nil {
                    friendName = await Self.fetchFriendName(p.uppercased())
                    linkPrompt = p.uppercased()
                }
            }
        }
        .alert(linkPromptTitle, isPresented: linkPromptShown, presenting: linkPrompt) { p in
            Button("Не сейчас", role: .cancel) { linkPrompt = nil }
            Button("Применить") { applyFromLink(p) }
        } message: { _ in
            Text("Код можно ввести только один раз")
        }
    }

    /// Заголовок вопроса по коду из ссылки.
    private var linkPromptTitle: String {
        let who = friendName.isEmpty ? (linkPrompt ?? "") : friendName
        return "Применить код друга \(who)?"
    }

    /// Имя друга по коду для вопроса; любая ошибка / «Друг» / пустое — "" (покажем сам код).
    private static func fetchFriendName(_ code: String) async -> String {
        guard let enc = code.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return "" }
        let r: ReferralFriendInfo? = try? await API.shared.get("api/v1/referral/code/\(enc)")
        let n = (r?.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return n == "Друг" ? "" : n
    }

    private var linkPromptShown: Binding<Bool> {
        Binding(get: { linkPrompt != nil }, set: { if !$0 { linkPrompt = nil } })
    }

    /// «Применить» в вопросе: код из ссылки уходит на сервер только по этой кнопке.
    private func applyFromLink(_ p: String) {
        linkPrompt = nil
        friendCode = p
        Task { @MainActor in await apply() }
    }

    @ViewBuilder
    private var content: some View {
        if !session.isLoggedIn {
            guestState
        } else if loading && info == nil {
            // Только до первой загрузки: после «Применить» и при возврате на экран (.task) контент не мигает скелетонами.
            VStack(spacing: YMSpace.lg) {
                SkeletonBox(radius: YMRadius.card).frame(height: 150)
                SkeletonBox(radius: YMRadius.card).frame(height: 170)
                SkeletonBox(radius: YMRadius.card).frame(height: 120)
            }
        } else if let d = disabledText, info == nil {
            disabledState(d)
        } else if let e = loadError, info == nil {
            errorState(e)
        } else {
            VStack(spacing: YMSpace.lg) {
                heroCard
                codeCard
                if invited > 0 { invitedRow }
                applyCard
                howItWorksCard
            }
        }
    }

    // MARK: - Гость (вход не выполнен)

    private var guestState: some View {
        let p = (prefillCode ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        return VStack(alignment: .leading, spacing: YMSpace.md) {
            Text("🎁").ymFont(34)
            Text(p.isEmpty
                 ? "Войдите или зарегистрируйтесь — здесь появится ваш код-приглашение."
                 : "После входа или регистрации код друга \(p) подставится — останется нажать «Применить».")
                .font(YMFont.body).foregroundStyle(YMColor.text)
            NavigationLink { AuthView() } label: { Text("Войти") }
                .buttonStyle(YMPrimaryButtonStyle())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.xl)
        .ymCard()
    }

    // MARK: - Состояние ошибки

    private func errorState(_ message: String) -> some View {
        VStack(spacing: YMSpace.md) {
            Text("😔").ymFont(44)
            Text(message).font(YMFont.body).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
            Button { Haptics.light(); Task { await load() } } label: {
                Text("Повторить").font(YMFont.headline)
            }
            .buttonStyle(YMPrimaryButtonStyle())
            .frame(maxWidth: 220)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xl).padding(.top, 40)
    }

    /// Программа выключена на площадке (422): объясняем без «Повторить».
    private func disabledState(_ message: String) -> some View {
        VStack(spacing: YMSpace.md) {
            Text("🎁").ymFont(44).accessibilityHidden(true)
            Text(message).font(YMFont.headline).foregroundStyle(YMColor.text).multilineTextAlignment(.center)
            Text("Приглашать друзей с бонусами пока нельзя. Когда программа заработает, она появится здесь.")
                .font(YMFont.body).foregroundStyle(YMColor.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, YMSpace.xl).padding(.top, 40)
    }

    // MARK: - Hero (золотой градиент)

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("🎁").ymFont(34)
            Text(heroTitle)
                .font(YMFont.title3).foregroundStyle(YMColor.onAccent)
            Text(heroSubtitle)
                .font(YMFont.callout).foregroundStyle(YMColor.onAccent.opacity(0.85))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.xxl)
        .background(
            LinearGradient(colors: [YMPalette.goldBright, YMPalette.goldDeep],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: YMRadius.card, style: .continuous)
        )
    }

    // MARK: - Свой код + Копировать/Поделиться

    private var codeCard: some View {
        VStack(spacing: YMSpace.md) {
            Text("Ваш код-приглашение").font(YMFont.caption).foregroundStyle(YMColor.muted)
            Text(code.isEmpty ? "———" : code)
                .ymFont(30, weight: .heavy, design: .monospaced)
                .tracking(3)
                .foregroundStyle(YMColor.accent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, YMSpace.lg)
                .background(YMColor.accent.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                        .strokeBorder(YMColor.accent.opacity(0.4), lineWidth: 1)
                )
            HStack(spacing: YMSpace.sm) {
                Button { copyCode() } label: {
                    actionLabel(codeCopied ? "Скопировано" : "Копировать", codeCopied ? "checkmark" : "doc.on.doc", gold: false)
                }
                .buttonStyle(.plain)
                .disabled(code.isEmpty)
                .opacity(code.isEmpty ? 0.5 : 1)

                ShareLink(item: shareText) {
                    actionLabel("Поделиться", "square.and.arrow.up", gold: true)
                }
                .disabled(code.isEmpty)
                .opacity(code.isEmpty ? 0.5 : 1)
            }
        }
        .padding(YMSpace.xl)
        .ymCard()
    }

    /// Копирование с видимым подтверждением «Скопировано» на 2 секунды.
    private func copyCode() {
        guard !code.isEmpty else { return }
        Haptics.light()
        UIPasteboard.general.string = code
        codeCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { codeCopied = false }
    }

    private func actionLabel(_ title: String, _ icon: String, gold: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 15, weight: .semibold))
            Text(title).font(YMFont.subhead)
        }
        .frame(maxWidth: .infinity, minHeight: 48)
        .foregroundStyle(gold ? YMColor.onAccent : YMColor.accent)
        .background {
            if gold {
                LinearGradient(colors: [YMPalette.goldBright, YMPalette.goldDeep],
                               startPoint: .leading, endPoint: .trailing)
                    .clipShape(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                    .strokeBorder(YMColor.accent.opacity(0.55), lineWidth: 1)
            }
        }
    }

    // MARK: - Приглашено

    private var invitedRow: some View {
        HStack(spacing: YMSpace.md) {
            Text("👥").ymFont(22)
            VStack(alignment: .leading, spacing: 2) {
                Text("Вы уже пригласили").font(YMFont.caption).foregroundStyle(YMColor.muted)
                Text("\(invited) \(pluralInvited(invited))").font(YMFont.headline).foregroundStyle(YMColor.text)
            }
            Spacer(minLength: 0)
        }
        .padding(YMSpace.lg)
        .ymCard()
    }

    private func pluralInvited(_ n: Int) -> String {
        let m10 = n % 10, m100 = n % 100
        if m10 == 1 && m100 != 11 { return "друга" }
        if (2...4).contains(m10) && !(12...14).contains(m100) { return "друга" }
        return "друзей"
    }

    // MARK: - Ввести код друга

    private var applyCard: some View {
        VStack(alignment: .leading, spacing: YMSpace.sm) {
            Text("Ввести код друга").font(YMFont.title3).foregroundStyle(YMColor.text)
            HStack(spacing: YMSpace.sm) {
                TextField("Промокод друга", text: $friendCode)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { if canApply { Task { await apply() } } }
                    .font(YMFont.body)
                    .foregroundStyle(YMColor.text)
                    .padding(.horizontal, YMSpace.md)
                    .frame(height: 54)
                    .background(YMColor.surface2,
                                in: RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                    .onChange(of: friendCode) { new in if !new.isEmpty { applyMsg = nil } }   // очистка поля после «Код принят» не стирает сообщение

                Button { Haptics.light(); Task { await apply() } } label: {
                    Group {
                        if applying {
                            ProgressView().tint(YMColor.onAccent)
                        } else {
                            Text("Применить").font(YMFont.headline)
                        }
                    }
                    .foregroundStyle(canApply ? YMColor.onAccent : YMColor.muted)
                    .padding(.horizontal, YMSpace.lg)
                    .frame(height: 54)
                    .background {
                        if canApply {
                            LinearGradient(colors: [YMPalette.goldBright, YMPalette.goldDeep],
                                           startPoint: .leading, endPoint: .trailing)
                                .clipShape(RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: YMRadius.control, style: .continuous)
                                .fill(YMColor.surface2)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canApply)
            }
            if let m = applyMsg {
                Text(m).font(YMFont.subhead)
                    .foregroundStyle(applyOk ? YMColor.statusDone : YMColor.statusCancel)
            }
            Text("Код можно ввести только до первого заказа.")
                .font(YMFont.caption).foregroundStyle(YMColor.muted)
        }
        .padding(YMSpace.xl)
        .ymCard()
    }

    private var canApply: Bool {
        !friendCode.trimmingCharacters(in: .whitespaces).isEmpty && !applying
    }

    // MARK: - Как это работает

    private var howItWorksCard: some View {
        VStack(alignment: .leading, spacing: YMSpace.md) {
            Text("Как это работает").font(YMFont.title3).foregroundStyle(YMColor.text)
            howRow(1, "Поделитесь кодом с другом любым способом")
            howRow(2, stepFriend)
            howRow(3, stepReward)
            if let f = finePrint {
                Text(f).font(YMFont.caption).foregroundStyle(YMColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(YMSpace.xl)
        .ymCard()
    }

    private func howRow(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .center, spacing: YMSpace.md) {
            Text("\(n)")
                .font(YMFont.subhead).foregroundStyle(YMColor.accent)
                .frame(width: 32, height: 32)
                .background(YMColor.accent.opacity(0.14), in: Circle())
            Text(text).font(YMFont.callout).foregroundStyle(YMColor.muted)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Данные

    private func load() async {
        loading = true; loadError = nil
        do {
            info = try await API.shared.get("api/v1/referral")
            disabledText = nil
        } catch is CancellationError {
            // Ушли с экрана посреди загрузки — это не ошибка («Не удалось загрузить»).
        } catch APIError.rejected(let status, let message, _) where status == 422 {
            disabledText = message.isEmpty ? "Реферальная программа сейчас недоступна" : message
        } catch {
            loadError = (error as? APIError)?.errorDescription ?? "Не удалось загрузить"
        }
        loading = false
    }

    private func apply() async {
        // Паритет с Android: друг присылает сообщение «Поделиться» целиком — со
        // ссылкой https://yumurta.ru/r/КОД. Вставленный текст уходил на сервер как
        // код и получал «Код не найден». Берём код из ссылки, если она есть.
        let raw = friendCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = Self.codeFromLink(raw).uppercased()
        // Двойной тап «Применить» отправлял код дважды: второй ответ «код уже
        // применён» затирал сообщение об успехе.
        guard !clean.isEmpty, !applying else { return }
        applying = true; applyMsg = nil
        do {
            let res: ReferralApplyResp = try await API.shared.post(
                "api/v1/referral/apply", body: ReferralApplyBody(code: clean)
            )
            Haptics.success()
            applyOk = true
            applyMsg = res.message?.isEmpty == false
                ? res.message
                : "Код принят! Бонусы придут после вашего первого заказа."
            friendCode = ""
            await load()
        } catch {
            Haptics.error()
            applyOk = false
            applyMsg = (error as? APIError)?.errorDescription ?? "Не удалось применить код"
        }
        applying = false
    }
}

extension ReferralView {
    /// «…https://yumurta.ru/r/AB12…» → «AB12»; ссылки нет — текст как есть.
    static func codeFromLink(_ raw: String) -> String {
        guard let r = raw.range(of: "/r/") else { return raw }
        let tail = raw[r.upperBound...]
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        var code = ""
        for ch in tail.unicodeScalars {
            if allowed.contains(ch) && ch.isASCII { code.unicodeScalars.append(ch) } else { break }
        }
        return code.isEmpty ? raw : code
    }
}

// MARK: - DTO применения кода (локально; поля 1:1 с сервером/Android)

/// Тело POST api/v1/referral/apply. camelCase → snake_case автоматически (здесь один ключ `code`).
private struct ReferralApplyBody: Encodable { let code: String }

/// Ответ применения кода. Все поля толерантно-опциональны (сервер может вернуть только success).
private struct ReferralApplyResp: Decodable {
    let applied: Bool?
    let message: String?
    @LenientInt var reward: Int?
}

/// GET referral/code/{code} → {name}. Имя не строка — nil.
struct ReferralFriendInfo: Decodable {
    @LenientText var name: String?
}
