//
//  AppleSignIn.swift
//  П-110: «Вход с Apple» (правило App Store 4.8).
//
//  Нативный вход → POST api/v1/auth/apple {identity_token, authorization_code, nonce (сырой),
//  given_name?, family_name?, pd_consent…} → AuthTokens. Кнопка видна, только если
//  GET api/v1/auth/social/config вернул apple_signin: true.
//  Entitlement com.apple.developer.applesignin — см. комментарий в project.yml.
//

import Foundation
import AuthenticationServices
import CryptoKit
import Security

enum AppleSignIn {
    /// П-110: в сборке есть entitlement com.apple.developer.applesignin (project.yml). Пока false — кнопки нет,
    /// даже если сервер прислал apple_signin: true (без entitlement нативный вход падает с ошибкой).
    /// Включать ВМЕСТЕ со строкой в project.yml, после Sign In with Apple у App ID и перевыпуска профиля Codemagic.
    static let enabledInBuild = false
    static let textFailed = "Не удалось войти через Apple"
    static let textUnavailable = "Вход с Apple пока недоступен"

    /// 32 случайных байта → hex (64 знака). Сырая строка уходит на сервер, в Apple — её SHA-256.
    static func newNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Тело запроса из результата Apple; nil — токена нет (сбой).
    static func body(_ cred: ASAuthorizationAppleIDCredential, nonce: String) -> [String: Any]? {
        guard let tokenData = cred.identityToken,
              let token = String(data: tokenData, encoding: .utf8), !token.isEmpty else { return nil }
        var json: [String: Any] = ["identity_token": token, "nonce": nonce]
        if let codeData = cred.authorizationCode, let code = String(data: codeData, encoding: .utf8) {
            json["authorization_code"] = code
        } else {
            json["authorization_code"] = ""
        }
        // Имя Apple отдаёт только при первом входе.
        if let g = cred.fullName?.givenName, !g.isEmpty { json["given_name"] = g }
        if let f = cred.fullName?.familyName, !f.isEmpty { json["family_name"] = f }
        return json
    }
}

/// Apple user id текущего входа (только если вошли через Apple) и проверка отзыва.
enum AppleSignInState {
    private static let userKey = "apple_signin_user_id"
    private static let checkKey = "apple_signin_last_check"

    static func remember(_ userId: String) {
        guard !userId.isEmpty else { return }
        UserDefaults.standard.set(userId, forKey: userKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: checkKey)
    }

    /// Выход любым путём — id стираем.
    static func forget() {
        UserDefaults.standard.removeObject(forKey: userKey)
        UserDefaults.standard.removeObject(forKey: checkKey)
    }

    /// Возврат в приложение: не чаще раза в час спросить Apple. Отозван/не найден — выходим из аккаунта.
    @MainActor
    static func verifyIfNeeded() async {
        guard Session.shared.isLoggedIn,
              let uid = UserDefaults.standard.string(forKey: userKey), !uid.isEmpty else { return }
        let last = UserDefaults.standard.double(forKey: checkKey)
        let now = Date().timeIntervalSince1970
        if last > 0 && now - last < 3600 && now >= last { return }
        UserDefaults.standard.set(now, forKey: checkKey)
        let state: ASAuthorizationAppleIDProvider.CredentialState? = await withCheckedContinuation { cont in
            ASAuthorizationAppleIDProvider().getCredentialState(forUserID: uid) { st, err in
                cont.resume(returning: err == nil ? st : nil)
            }
        }
        guard let state else { return }
        // Пока ждали Apple, человек мог выйти или войти другим способом/аккаунтом — тогда ничего не делаем.
        guard Session.shared.isLoggedIn,
              UserDefaults.standard.string(forKey: userKey) == uid else { return }
        if state == .revoked || state == .notFound {
            await signOutRevoked()
        }
    }

    /// Тот же путь, что ручной выход (ProfileView.logout): запрос logout с refresh_token и push_token
    /// (до 3 с, без сети — выходим локально всё равно), затем локальный выход.
    @MainActor
    private static func signOutRevoked() async {
        var body: [String: String] = Push.shared.fcmToken.map { ["push_token": $0] } ?? [:]
        if let rt = TokenStore.refresh, !rt.isEmpty { body["refresh_token"] = rt }
        let logoutBody = body
        let req = Task { try? await API.shared.postVoid("api/v1/auth/logout", body: logoutBody) }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let once = AppleResumeOnce(c)
            Task { await req.value; once.fire() }
            Task { try? await Task.sleep(nanoseconds: 3_000_000_000); once.fire() }
        }
        // За время запроса могли выйти/войти заново — чужую сессию не трогаем.
        guard Session.shared.isLoggedIn else { return }
        Session.shared.signOut(clearLocalData: true)
        Push.shared.markPendingUnbind()
        Push.shared.unregisterSilently()
        AuthLastUser.forget()
        BonusCardCache.code = nil; BonusCardCache.balance = nil
        forget()
    }
}

/// Продолжение, которое возобновляется ровно один раз (ответ logout или таймер 3 с).
private final class AppleResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Void, Never>?
    init(_ c: CheckedContinuation<Void, Never>) { cont = c }
    func fire() {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume()
    }
}
