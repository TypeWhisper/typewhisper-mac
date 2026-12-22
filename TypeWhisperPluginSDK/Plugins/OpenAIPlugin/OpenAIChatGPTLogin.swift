// The App Store edition takes API keys only, so none of this is compiled into it.
#if !APPSTORE
import AppKit
import CryptoKit
import Foundation
import Network
import Security
import TypeWhisperPluginSDK
import os

/// "Sign in with ChatGPT" for open-source apps:
/// https://developers.openai.com/siwc/token-sharing-open-source
enum OpenAIChatGPTService {
    static let issuer = "https://auth.openai.com"
    static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let revokeURL = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
    static let signingKeysURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!

    static let resource = "https://api.openai.com/v1"
    static let responsesURL = URL(string: "https://api.openai.com/v1/responses")!
    static let modelsURL = URL(string: "https://api.openai.com/v1/models")!
    static let usageSettingsURL = URL(string: "https://chatgpt.com/settings/usage")!

    static let appName = "TypeWhisper"
    /// Starts a new registration. OpenAI answers with the client ID that every later request uses.
    static let registrationClientID = "dynamic_agent_client"
    static let planUsageScope = "chatgpt.tokens.use.direct"
    static let scopes = "openid profile email offline_access resource.invoke \(planUsageScope)"

    /// Only the port may differ between two sign-ins, and `localhost` is not accepted.
    static let callbackPath = "/auth/callback"
    static func redirectURI(port: UInt16) -> String {
        "http://127.0.0.1:\(port)\(callbackPath)"
    }

    /// `URLComponents` leaves "+" as it is, which a server reads as a space.
    static func encoded(_ items: [(name: String, value: String)]) -> String {
        var components = URLComponents()
        components.queryItems = items.map { URLQueryItem(name: $0.name, value: $0.value) }
        return (components.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }

    static func formRequest(to url: URL, _ items: [(name: String, value: String)]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(encoded(items).utf8)
        return request
    }
}

enum OpenAIChatGPTError: LocalizedError, Equatable {
    case callbackPortUnavailable
    case accessDenied
    case signInFailed
    case invalidState
    case timedOut
    case differentAccount
    case notSignedIn
    case signInChanged
    case signInEnded
    case signOutFailed
    case planUsageNotAllowed
    case planUsageNotEligible
    case usageLimitReached
    case temporarilyUnavailable
    case replyInterrupted

    var errorDescription: String? {
        let bundle = OpenAIPlugin.localizationBundle
        return switch self {
        case .callbackPortUnavailable:
            String(localized: "TypeWhisper could not wait for the ChatGPT sign-in on this Mac. Please try again.", bundle: bundle)
        case .accessDenied:
            String(localized: "The connection to ChatGPT was not allowed.", bundle: bundle)
        case .signInFailed:
            String(localized: "OpenAI did not complete the sign-in. Please try again.", bundle: bundle)
        case .invalidState:
            String(localized: "This page belongs to an earlier sign-in. Start again in TypeWhisper.", bundle: bundle)
        case .timedOut:
            String(localized: "The ChatGPT sign-in was not completed in time. Please try again.", bundle: bundle)
        case .differentAccount:
            String(localized: "You signed in with a different ChatGPT account. To use it, choose Other Account.", bundle: bundle)
        case .notSignedIn:
            String(localized: "ChatGPT is not connected. Sign in from the OpenAI plugin settings.", bundle: bundle)
        case .signInChanged:
            String(localized: "OpenAI has a new sign-in for apps. Sign in with ChatGPT again in the OpenAI plugin settings.", bundle: bundle)
        case .signInEnded:
            String(localized: "Your ChatGPT sign-in is no longer valid. Sign in again in the OpenAI plugin settings.", bundle: bundle)
        case .signOutFailed:
            String(localized: "The ChatGPT sign-in could not be deleted from the Keychain. Please try again.", bundle: bundle)
        case .planUsageNotAllowed:
            String(localized: "TypeWhisper is not allowed to use your ChatGPT plan. Allow it in the OpenAI plugin settings or use an API key.", bundle: bundle)
        case .planUsageNotEligible:
            String(localized: "OpenAI does not offer ChatGPT plan usage in apps for this account. Use an API key instead.", bundle: bundle)
        case .usageLimitReached:
            String(localized: "Your ChatGPT usage limit is reached. Check it at chatgpt.com/settings/usage.", bundle: bundle)
        case .temporarilyUnavailable:
            String(localized: "ChatGPT plan usage is temporarily unavailable. Please try again later.", bundle: bundle)
        case .replyInterrupted:
            String(localized: "ChatGPT stopped before the text was finished.", bundle: bundle)
        }
    }
}

// MARK: - Account

/// The user's ChatGPT sign-in: registers TypeWhisper with OpenAI, keeps the tokens in the Keychain
/// and renews them.
final class OpenAIChatGPTAccount: @unchecked Sendable {
    /// TypeWhisper's registration with one ChatGPT account. It outlives a sign-out, so that signing
    /// in again does not register TypeWhisper a second time.
    struct Registration: Codable, Equatable, Sendable {
        let clientID: String
        let subject: String
        var email: String?
        /// Tells OpenAI which account signs in again. Removed on sign-out.
        var idToken: String?
        /// OpenAI does not name the workspace, so registrations of the same account are numbered.
        /// Missing for the first one.
        var number: Int?

        /// What the settings call it.
        var name: String? {
            guard let email, let number else { return email }
            return "\(email) #\(number)"
        }
    }

    struct Credentials: Codable, Equatable, Sendable {
        let clientID: String
        var accessToken: String
        var refreshToken: String?
        var scopes: [String]
        var expiresAt: Date

        var allowsPlanUsage: Bool { scopes.contains(OpenAIChatGPTService.planUsageScope) }
        var token: AccessToken { AccessToken(value: accessToken, clientID: clientID) }
    }

    /// A token and the registration, and with it the account, it belongs to.
    struct AccessToken: Equatable, Sendable {
        let value: String
        let clientID: String
    }

    /// Kept as one Keychain item: a renewed access token and its new refresh token belong together.
    struct Stored: Codable, Equatable, Sendable {
        /// Identifies this Mac to OpenAI. Stays the same for every account and sign-in.
        var hostID: String?
        /// The account used last comes first.
        var registrations: [Registration] = []
        /// Issued by a registration that did not finish. The next attempt continues with it.
        var pendingClientID: String?
        var credentials: Credentials?
    }

    enum Status: Equatable, Sendable {
        case signedOut
        /// Signed in before 1.6.0, with a login OpenAI meant for its own apps.
        case signInChanged
        case signInEnded
        case planUsageNotAllowed
        case connected
    }

    static let storageKey = "chatgpt-login"
    private static let noticeKey = "chatGPTSignInNotice"
    private static let legacySecretKeys = ["oauth-access-token", "oauth-refresh-token", "oauth-id-token"]
    private static let legacyExpiryKey = "oauthExpiresAt"
    private static let legacyDefaultsKeys = ["oauthAccountID", "oauthPlanType", legacyExpiryKey]
    private static let logger = Logger(subsystem: "com.typewhisper.openai", category: "ChatGPT")

    private enum Notice: String {
        case changed
        case ended
    }

    private struct State {
        var host: HostServices?
        var stored = Stored()
        var notice: Notice?
        var refresh: Task<AccessToken, Error>?
        /// The Keychain does not have the last change yet, or did not take it. The host deletes an
        /// item before it writes the new one, so the Keychain may hold nothing now.
        var isUnsaved = false
        var loginServer: OpenAILoopbackOAuthServer?
        var isUsageLimitReached = false

        /// False once the sign-in was cancelled, turned off or replaced by a newer one.
        func isCurrent(_ server: OpenAILoopbackOAuthServer) -> Bool {
            host != nil && loginServer === server
        }
    }

    /// One for every instance of the plugin: turning it off and on creates a new instance, while a
    /// renewal the old one started may still run.
    static let shared = OpenAIChatGPTAccount()

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let storageLock = NSLock()
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func activate(host: HostServices) {
        // A renewal goes on while the plugin is turned off. Until its result is saved, the Keychain
        // holds a refresh token that is used up.
        let isNewerThanSaved = state.withLockUnchecked { $0.refresh != nil || $0.isUnsaved }
        // Waits for a save in progress, which deletes the item first.
        let saved = storageLock.withLock { Self.savedLogin(in: host) }
        let stored = state.withLockUnchecked { state in
            state.host = host
            // Without a saved login the plugin was uninstalled, or a failed save removed the login.
            // Both look the same here, and a login the user deleted must not come back.
            if saved == nil || !isNewerThanSaved {
                state.stored = saved ?? Stored()
                state.isUnsaved = false
            }
            state.isUsageLimitReached = false
            return state.stored
        }
        // Set by every earlier login, so other launches do not wait for the Keychain.
        if host.userDefault(forKey: Self.legacyExpiryKey) != nil {
            removeLegacyLogin(from: host, isSignedIn: stored.credentials != nil)
        }
        let notice = (host.userDefault(forKey: Self.noticeKey) as? String).flatMap(Notice.init(rawValue:))
        state.withLockUnchecked { $0.notice = notice }
    }

    private static func savedLogin(in host: HostServices) -> Stored? {
        host.loadSecret(key: storageKey).flatMap { try? JSONDecoder().decode(Stored.self, from: Data($0.utf8)) }
    }

    func deactivate() {
        saveAgainIfNeeded()
        // Waits for a save in progress. Uninstalling the plugin deletes the login right after this.
        let server = storageLock.withLock {
            state.withLockUnchecked { state in
                state.host = nil
                defer { state.loginServer = nil }
                return state.loginServer
            }
        }
        if let server {
            Task { await server.stop() }
        }
    }

    /// The earlier tokens belong to OpenAI's own Codex app, and an imported login shares them with
    /// it. They are only deleted here: revoking them could sign the user out of Codex.
    private func removeLegacyLogin(from host: HostServices, isSignedIn: Bool) {
        var isDeleted = true
        for key in Self.legacySecretKeys {
            do {
                try host.storeSecret(key: key, value: "")
            } catch {
                isDeleted = false
                Self.logger.error("Could not delete an earlier ChatGPT login: \(error.localizedDescription)")
            }
        }
        // Otherwise the next launch tries again.
        if isDeleted {
            Self.legacyDefaultsKeys.forEach { host.setUserDefault(nil, forKey: $0) }
        }
        if !isSignedIn {
            host.setUserDefault(Notice.changed.rawValue, forKey: Self.noticeKey)
        }
    }

    // MARK: State

    var status: Status {
        state.withLockUnchecked { state in
            if let credentials = state.stored.credentials {
                return credentials.allowsPlanUsage ? .connected : .planUsageNotAllowed
            }
            return switch state.notice {
            case .changed: .signInChanged
            case .ended: .signInEnded
            case nil: .signedOut
            }
        }
    }

    /// The error a request without a usable sign-in ends with, or nil when it can be sent.
    var unavailableError: OpenAIChatGPTError? {
        switch status {
        case .connected: nil
        case .planUsageNotAllowed: .planUsageNotAllowed
        case .signInChanged: .signInChanged
        case .signInEnded: .signInEnded
        case .signedOut: .notSignedIn
        }
    }

    var registrations: [Registration] {
        state.withLockUnchecked { $0.stored.registrations }
    }

    /// The registration whose tokens are in use.
    var activeRegistration: Registration? {
        state.withLockUnchecked { state in
            state.stored.registrations.first { $0.clientID == state.stored.credentials?.clientID }
        }
    }

    /// Whether the last request ended at the plan's limit or at the one set for TypeWhisper.
    var isUsageLimitReached: Bool {
        state.withLockUnchecked { $0.isUsageLimitReached }
    }

    /// An answer that arrives after the user changed the account says nothing about the new one.
    func setUsageLimitReached(_ isReached: Bool, for token: AccessToken) {
        state.withLockUnchecked { state in
            guard state.stored.credentials?.clientID == token.clientID else { return }
            state.isUsageLimitReached = isReached
        }
    }

    /// - Parameter earlierHost: Still takes the change when the plugin was turned off meanwhile, but
    ///   not when it was uninstalled, which deletes the login.
    private func persist(to earlierHost: HostServices? = nil) throws {
        try storageLock.withLock {
            let (activeHost, stored) = state.withLockUnchecked { ($0.host, $0.stored) }
            guard let host = activeHost ?? earlierHost,
                  activeHost != nil || Self.savedLogin(in: host) != nil else { return }
            let data = try JSONEncoder().encode(stored)
            do {
                try host.storeSecret(key: Self.storageKey, value: String(decoding: data, as: UTF8.self))
                // It may have changed again while it was written.
                state.withLockUnchecked { if $0.stored == stored { $0.isUnsaved = false } }
            } catch {
                state.withLockUnchecked { $0.isUnsaved = true }
                throw error
            }
        }
    }

    private func setNotice(_ notice: Notice?) {
        let host = state.withLockUnchecked { state in
            state.notice = notice
            return state.host
        }
        host?.setUserDefault(notice?.rawValue, forKey: Self.noticeKey)
    }

    // MARK: Sign-in

    /// Signs in in the user's browser. Without a `registration`, TypeWhisper is registered with the
    /// account the user picks there.
    /// - Parameter asksForConsent: Shows OpenAI's permission page again after plan usage was declined.
    func signIn(
        with registration: Registration?,
        asksForConsent: Bool = false,
        openURL: @Sendable (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) async throws {
        let attempt = OpenAISignInAttempt()
        let server = OpenAILoopbackOAuthServer(expectedState: attempt.state)

        // Only the newest sign-in may finish.
        let abandonedServer = state.withLockUnchecked { state in
            defer { state.loginServer = server }
            return state.loginServer
        }
        defer {
            state.withLockUnchecked { state in
                if state.loginServer === server { state.loginServer = nil }
            }
        }
        await abandonedServer?.stop()
        do {
            try await signIn(attempt, through: server, with: registration, asksForConsent: asksForConsent, openURL: openURL)
        } catch {
            // Once it was cancelled, it does not matter what else went wrong.
            try ensureCurrent(server)
            throw error
        }
    }

    private func signIn(
        _ attempt: OpenAISignInAttempt,
        through server: OpenAILoopbackOAuthServer,
        with registration: Registration?,
        asksForConsent: Bool,
        openURL: @Sendable (URL) -> Void
    ) async throws {
        let port = try await server.start(port: 0)
        try ensureCurrent(server)

        let requestedClientID = registration?.clientID ?? state.withLockUnchecked { $0.stored.pendingClientID }
        let redirectURI = OpenAIChatGPTService.redirectURI(port: port)
        openURL(attempt.authorizationURL(
            clientID: requestedClientID,
            hostID: try hostID(),
            redirectURI: redirectURI,
            idTokenHint: registration?.idToken,
            loginHint: registration?.email,
            asksForConsent: asksForConsent
        ))

        let callback: OpenAILoopbackOAuthServer.Callback
        do {
            callback = try await server.waitForCallback()
        } catch OpenAIChatGPTError.signInFailed {
            // OpenAI may not accept the unfinished registration anymore: the next attempt starts over.
            try? updateStored { $0.pendingClientID = nil }
            throw OpenAIChatGPTError.signInFailed
        }

        let clientID: String
        if let requestedClientID {
            guard callback.clientID == nil || callback.clientID == requestedClientID else {
                throw OpenAIChatGPTError.signInFailed
            }
            clientID = requestedClientID
        } else {
            guard let issuedClientID = callback.clientID,
                  issuedClientID != OpenAIChatGPTService.registrationClientID else {
                throw OpenAIChatGPTError.signInFailed
            }
            clientID = issuedClientID
            try updateStored { $0.pendingClientID = issuedClientID }
        }

        let tokens: OpenAITokenResponse
        do {
            tokens = try await requestTokens([
                ("grant_type", "authorization_code"),
                ("client_id", clientID),
                ("code", callback.code),
                ("code_verifier", attempt.verifier),
                ("redirect_uri", redirectURI),
                ("resource", OpenAIChatGPTService.resource),
            ])
        } catch let error as OpenAITokenRequestError {
            if error == .clientRemoved {
                try? updateStored { stored in
                    stored.pendingClientID = nil
                    stored.registrations.removeAll { $0.clientID == clientID }
                }
            }
            throw OpenAIChatGPTError.signInFailed
        }
        guard let idToken = tokens.id_token else { throw OpenAIChatGPTError.signInFailed }
        let identity = try OpenAIIDToken.verify(
            idToken,
            keys: try await signingKeys(),
            clientID: clientID,
            nonce: attempt.nonce,
            now: now()
        )
        if let registration, registration.subject != identity.subject {
            throw OpenAIChatGPTError.differentAccount
        }
        let credentials = Credentials(
            clientID: clientID,
            accessToken: tokens.access_token,
            refreshToken: tokens.refresh_token,
            // OAuth leaves the scopes out when all of the requested ones were granted.
            scopes: tokens.scopes ?? OpenAIChatGPTService.scopes.split(separator: " ").map(String.init),
            expiresAt: tokens.expiry(from: now())
        )
        try updateStored(by: server) { stored in
            let number = Self.number(for: clientID, of: identity.subject, in: stored.registrations)
            stored.registrations.removeAll { $0.clientID == clientID }
            stored.registrations.insert(
                Registration(clientID: clientID, subject: identity.subject, email: identity.email, idToken: idToken, number: number),
                at: 0
            )
            stored.credentials = credentials
            if registration == nil { stored.pendingClientID = nil }
        }
        state.withLockUnchecked { $0.isUsageLimitReached = false }
        setNotice(nil)
        notifyHost()
    }

    /// A registration keeps its number when the user signs in again.
    private static func number(for clientID: String, of subject: String, in registrations: [Registration]) -> Int? {
        if let known = registrations.first(where: { $0.clientID == clientID }) { return known.number }
        return registrations.filter { $0.subject == subject }.map { $0.number ?? 1 }.max().map { $0 + 1 }
    }

    /// Ends a sign-in that waits for the browser or, after its callback, for the tokens.
    func cancelSignIn() async {
        let server = state.withLockUnchecked { state in
            defer { state.loginServer = nil }
            return state.loginServer
        }
        await server?.stop()
    }

    /// Signs out on this Mac and ends the session at OpenAI. Returns whether OpenAI confirmed that.
    /// Throws when the tokens could not be deleted. Then the account stays connected, so that the
    /// user can try again.
    func signOut() async throws -> Bool {
        // A renewal in progress replaces the refresh token that has to be revoked.
        _ = try? await state.withLockUnchecked { $0.refresh }?.value

        let credentials = state.withLockUnchecked { $0.stored.credentials }
        do {
            try updateStored { stored in
                stored.credentials = nil
                for index in stored.registrations.indices where stored.registrations[index].clientID == credentials?.clientID {
                    stored.registrations[index].idToken = nil
                }
            }
        } catch {
            Self.logger.error("Could not delete the ChatGPT sign-in: \(error.localizedDescription)")
            throw OpenAIChatGPTError.signOutFailed
        }
        state.withLockUnchecked { $0.isUsageLimitReached = false }
        setNotice(nil)
        notifyHost()

        guard let credentials, let refreshToken = credentials.refreshToken else { return true }
        let request = OpenAIChatGPTService.formRequest(to: OpenAIChatGPTService.revokeURL, [
            ("token", refreshToken),
            ("token_type_hint", "refresh_token"),
            ("client_id", credentials.clientID),
        ])
        guard let (_, response) = try? await PluginHTTPClient.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private func ensureCurrent(_ server: OpenAILoopbackOAuthServer) throws {
        guard state.withLockUnchecked({ $0.isCurrent(server) }) else { throw CancellationError() }
    }

    private func hostID() throws -> String {
        if let hostID = state.withLockUnchecked({ $0.stored.hostID }) { return hostID }
        let hostID = "urn:uuid:\(UUID().uuidString.lowercased())"
        try updateStored { $0.hostID = hostID }
        return hostID
    }

    /// Changes nothing when the Keychain does not take it.
    /// - Parameter server: The sign-in the change belongs to. It is checked in the same step, so a
    ///   Cancel comes either before the change and prevents it, or after it.
    private func updateStored(by server: OpenAILoopbackOAuthServer? = nil, _ change: (inout Stored) -> Void) throws {
        let (before, after) = try state.withLockUnchecked { state in
            if let server, !state.isCurrent(server) { throw CancellationError() }
            let before = state.stored
            change(&state.stored)
            return (before, state.stored)
        }
        do {
            try persist()
        } catch {
            state.withLockUnchecked { state in
                if state.stored == after { state.stored = before }
            }
            throw error
        }
    }

    private func notifyHost() {
        state.withLockUnchecked { $0.host }?.notifyCapabilitiesChanged()
    }

    private func signingKeys() async throws -> [OpenAIIDToken.SigningKey] {
        struct Response: Decodable { let keys: [OpenAIIDToken.SigningKey] }
        let (data, response) = try await PluginHTTPClient.data(for: URLRequest(url: OpenAIChatGPTService.signingKeysURL))
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw OpenAIChatGPTError.signInFailed
        }
        return decoded.keys
    }

    // MARK: Tokens

    /// A token for the next request, renewed when it is about to expire.
    /// - Parameter rejected: A token OpenAI did not accept although it had not expired. Its request
    ///   does not move on to another account.
    func accessToken(replacing rejected: AccessToken? = nil) async throws -> AccessToken {
        enum Source {
            case valid(AccessToken)
            case renewal(Task<AccessToken, Error>)
            case unavailable
            case otherAccount
        }
        saveAgainIfNeeded()
        let source = state.withLockUnchecked { state -> Source in
            guard let credentials = state.stored.credentials, credentials.allowsPlanUsage else { return .unavailable }
            if let rejected, rejected.clientID != credentials.clientID { return .otherAccount }
            if credentials.token != rejected, credentials.expiresAt.timeIntervalSince(now()) > 60 {
                return .valid(credentials.token)
            }
            // A refresh token works once, so requests at the same time share one renewal. It also
            // goes on when the request that started it is cancelled.
            if let refresh = state.refresh { return .renewal(refresh) }
            // Without the plugin turned on, the new refresh token could not be saved.
            guard let host = state.host else { return .unavailable }
            let refresh = Task { try await self.renew(credentials, savingTo: host) }
            state.refresh = refresh
            return .renewal(refresh)
        }
        switch source {
        case .valid(let token): return token
        case .renewal(let task): return try await task.value
        case .unavailable: throw unavailableError ?? .notSignedIn
        case .otherAccount: throw OpenAIChatGPTError.signInEnded
        }
    }

    /// - Parameter host: Saves the new refresh token even when the plugin is turned off meanwhile,
    ///   because the one in the Keychain is used up.
    private func renew(_ credentials: Credentials, savingTo host: HostServices) async throws -> AccessToken {
        let result: Result<OpenAITokenResponse, Error>
        do {
            guard let refreshToken = credentials.refreshToken else { throw OpenAITokenRequestError.grantEnded }
            result = .success(try await requestTokens([
                ("grant_type", "refresh_token"),
                ("client_id", credentials.clientID),
                ("refresh_token", refreshToken),
                ("resource", OpenAIChatGPTService.resource),
            ]))
        } catch {
            result = .failure(error)
        }

        enum Outcome {
            case renewed(AccessToken, changesPlanUsage: Bool)
            case replaced(AccessToken?)
            case ended
            case failed(Error)
        }
        let outcome = state.withLockUnchecked { state -> Outcome in
            state.refresh = nil
            // Signed out or in again meanwhile. The scopes may differ: OpenAI can refuse the use of
            // the plan during the renewal, and the new refresh token is needed all the same.
            guard var renewed = state.stored.credentials,
                  renewed.clientID == credentials.clientID,
                  renewed.refreshToken == credentials.refreshToken else {
                return .replaced(state.stored.credentials?.token)
            }
            switch result {
            case .success(let tokens):
                let allowedPlanUsage = renewed.allowsPlanUsage
                renewed.accessToken = tokens.access_token
                renewed.refreshToken = tokens.refresh_token ?? renewed.refreshToken
                renewed.scopes = tokens.scopes ?? renewed.scopes
                renewed.expiresAt = tokens.expiry(from: now())
                state.stored.credentials = renewed
                state.isUnsaved = true
                return .renewed(renewed.token, changesPlanUsage: renewed.allowsPlanUsage != allowedPlanUsage)
            case .failure(let error as OpenAITokenRequestError):
                state.stored.credentials = nil
                if error == .clientRemoved {
                    // Signing in again has to register TypeWhisper anew.
                    state.stored.registrations.removeAll { $0.clientID == credentials.clientID }
                }
                return .ended
            case .failure(let error):
                // A network problem says nothing about the sign-in, so the tokens stay.
                return .failed(error)
            }
        }

        switch outcome {
        case .renewed(let token, let changesPlanUsage):
            persistOrLog()
            if state.withLockUnchecked({ $0.host == nil }) {
                // The plugin was turned off meanwhile. Uninstalling it deletes the login on the main
                // thread, so there the two cannot overlap and the login does not come back.
                await MainActor.run { persistOrLog(to: host) }
            }
            if changesPlanUsage { notifyHost() }
            return token
        case .replaced(let token):
            guard let token else { throw OpenAIChatGPTError.notSignedIn }
            guard token.clientID == credentials.clientID else { throw OpenAIChatGPTError.signInEnded }
            return token
        case .ended:
            persistOrLog()
            setNotice(.ended)
            notifyHost()
            throw OpenAIChatGPTError.signInEnded
        case .failed(let error):
            throw error
        }
    }

    /// OpenAI refused a token because the user took back the permission to use the plan. Without it
    /// the settings offer to ask for it again.
    func planUsageWasRefused(for token: AccessToken) {
        let isCurrent = state.withLockUnchecked { state in
            guard state.stored.credentials?.token == token else { return false }
            state.stored.credentials?.scopes.removeAll { $0 == OpenAIChatGPTService.planUsageScope }
            return true
        }
        guard isCurrent else { return }
        persistOrLog()
        notifyHost()
    }

    private func persistOrLog(to earlierHost: HostServices? = nil) {
        do {
            try persist(to: earlierHost)
        } catch {
            Self.logger.error("Could not save the ChatGPT sign-in: \(error.localizedDescription)")
        }
    }

    /// A failed save does not stop the request, which has its token. Later ones try to save again.
    private func saveAgainIfNeeded() {
        if state.withLockUnchecked({ $0.isUnsaved }) { persistOrLog() }
    }

    /// Both grants use up their code or token, so the request is never sent twice.
    private func requestTokens(_ items: [(name: String, value: String)]) async throws -> OpenAITokenResponse {
        var request = OpenAIChatGPTService.formRequest(to: OpenAIChatGPTService.tokenURL, items)
        request.timeoutInterval = 30
        let (data, response) = try await PluginHTTPClient.dataSentOnce(for: request, resourceTimeout: nil)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200, let tokens = try? JSONDecoder().decode(OpenAITokenResponse.self, from: data) {
            return tokens
        }

        let code = OpenAIChatGPTReply.errorCode(in: data)
        Self.logger.error("OpenAI token request failed: HTTP \(status), \(code ?? "no code", privacy: .public)")
        if let code, let error = OpenAITokenRequestError(code: code) { throw error }
        throw OpenAIChatGPTError.temporarilyUnavailable
    }
}

/// Why a code or refresh token does not work anymore. Trying again does not help.
private enum OpenAITokenRequestError: Error {
    case grantEnded
    case clientRemoved

    init?(code: String) {
        switch code {
        case "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
             "refresh_token_invalidated", "refresh_token_reused":
            self = .grantEnded
        case "invalid_client":
            self = .clientRemoved
        default:
            return nil
        }
    }
}

private struct OpenAITokenResponse: Decodable, Sendable {
    let access_token: String
    let refresh_token: String?
    let id_token: String?
    let expires_in: Double?
    let scope: String?

    var scopes: [String]? { scope?.split(separator: " ").map(String.init) }

    func expiry(from date: Date) -> Date {
        date.addingTimeInterval(expires_in ?? 3600)
    }
}

/// The random values of one sign-in.
struct OpenAISignInAttempt: Sendable {
    let state = Self.random()
    let nonce = Self.random()
    /// PKCE: proves at the exchange that the code belongs to this sign-in.
    let verifier = Self.random()

    /// - Parameter clientID: Nil registers TypeWhisper with the account the user picks.
    func authorizationURL(
        clientID: String?,
        hostID: String,
        redirectURI: String,
        idTokenHint: String? = nil,
        loginHint: String? = nil,
        asksForConsent: Bool = false
    ) -> URL {
        var items: [(name: String, value: String)] = [
            ("client_id", clientID ?? OpenAIChatGPTService.registrationClientID),
            ("ext_agent_host_id", hostID),
            ("response_type", "code"),
            ("redirect_uri", redirectURI),
            ("scope", OpenAIChatGPTService.scopes),
            ("resource", OpenAIChatGPTService.resource),
            ("state", state),
            ("nonce", nonce),
            ("code_challenge_method", "S256"),
            ("code_challenge", Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()),
        ]
        if clientID == nil { items.append(("agent_name_hint", OpenAIChatGPTService.appName)) }
        if let idTokenHint { items.append(("id_token_hint", idTokenHint)) }
        if let loginHint { items.append(("login_hint", loginHint)) }
        if asksForConsent { items.append(("prompt", "consent")) }

        var components = URLComponents(url: OpenAIChatGPTService.authorizeURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedQuery = OpenAIChatGPTService.encoded(items)
        return components.url!
    }

    private static func random() -> String {
        Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64URLEncodedString()
    }
}

// MARK: - ID token

/// Checks that an ID token comes from OpenAI and was issued for this sign-in.
enum OpenAIIDToken {
    struct Identity: Equatable, Sendable {
        let subject: String
        let email: String?
    }

    struct SigningKey: Decodable, Sendable {
        let kty: String
        let kid: String?
        let use: String?
        let n: String?
        let e: String?
    }

    private struct Header: Decodable {
        let alg: String
        let kid: String?
    }

    private struct Claims: Decodable {
        let iss: String
        let sub: String
        let aud: Audience
        let azp: String?
        let exp: Double
        let nonce: String?
        let email: String?
    }

    private struct Audience: Decodable {
        let values: [String]

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            values = try (try? container.decode([String].self)) ?? [container.decode(String.self)]
        }
    }

    static func verify(
        _ token: String,
        keys: [SigningKey],
        clientID: String,
        nonce: String,
        now: Date
    ) throws -> Identity {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let header = decode(Header.self, from: parts[0]),
              let claims = decode(Claims.self, from: parts[1]),
              let signature = Data(base64URLString: parts[2]),
              header.alg == "RS256",
              let key = keys.first(where: {
                  $0.kty == "RSA" && $0.kid == header.kid && ($0.use == nil || $0.use == "sig")
              }).flatMap(publicKey(from:)),
              SecKeyVerifySignature(
                  key,
                  .rsaSignatureMessagePKCS1v15SHA256,
                  Data("\(parts[0]).\(parts[1])".utf8) as CFData,
                  signature as CFData,
                  nil
              ),
              claims.iss == OpenAIChatGPTService.issuer,
              claims.aud.values.contains(clientID),
              claims.aud.values.count == 1 || claims.azp == clientID,
              // A minute for clocks that differ.
              claims.exp > now.timeIntervalSince1970 - 60,
              claims.nonce == nonce,
              !claims.sub.isEmpty else {
            throw OpenAIChatGPTError.signInFailed
        }
        return Identity(subject: claims.sub, email: claims.email)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from part: String) -> T? {
        Data(base64URLString: part).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private static func publicKey(from key: SigningKey) -> SecKey? {
        guard let modulus = key.n.flatMap(Data.init(base64URLString:)),
              let exponent = key.e.flatMap(Data.init(base64URLString:)) else { return nil }
        // Security reads an RSA key as PKCS #1: a DER sequence of the two numbers.
        let der = derElement(0x30, derInteger(modulus) + derInteger(exponent))
        return SecKeyCreateWithData(der as CFData, [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
        ] as CFDictionary, nil)
    }

    private static func derInteger(_ value: Data) -> Data {
        // A leading bit would make the number negative.
        derElement(0x02, (value.first ?? 0) >= 0x80 ? Data([0]) + value : value)
    }

    private static func derElement(_ tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 {
            length.append(UInt8(content.count))
        } else {
            let bytes = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Data($0.drop { $0 == 0 }) }
            length.append(0x80 | UInt8(bytes.count))
            length.append(bytes)
        }
        return Data([tag]) + length + content
    }
}

// MARK: - Requests with the ChatGPT plan

enum OpenAIChatGPTReply {
    /// The text of a finished reply. A reply that failed or broke off is an error, even when part of
    /// the text arrived: a dictation must not be replaced by half of it.
    static func text(fromEventStream data: Data) throws -> String {
        var text = ""
        // A damaged event may have carried a part of the text.
        var isDamaged = false
        for line in data.split(whereSeparator: { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") }) {
            guard line.starts(with: Data("data:".utf8)) else { continue }
            guard let event = try? JSONSerialization.jsonObject(with: line.dropFirst(5)) as? [String: Any] else {
                isDamaged = true
                continue
            }
            switch event["type"] as? String {
            case "response.output_text.delta":
                text += event["delta"] as? String ?? ""
            case "response.completed":
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, !isDamaged { return text }
                do {
                    // The last event repeats the whole text.
                    return try OpenAIResponsesClient.parseResponse(
                        JSONSerialization.data(withJSONObject: event["response"] as? [String: Any] ?? [:])
                    )
                } catch {
                    throw isDamaged ? OpenAIChatGPTError.replyInterrupted : error
                }
            case "response.incomplete":
                throw OpenAIChatGPTError.replyInterrupted
            case "response.failed":
                throw error(from: event["response"] as? [String: Any] ?? [:], statusCode: nil)
            case "error":
                throw error(from: event, statusCode: nil)
            default:
                continue
            }
        }
        throw OpenAIChatGPTError.replyInterrupted
    }

    static func error(from data: Data, statusCode: Int) -> Error {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if statusCode == 429, errorCode(in: json) != "subscription_sharing_usage_limit_exceeded" {
            return PluginChatError.rateLimitOrQuota(from: data)
        }
        return error(from: json, statusCode: statusCode)
    }

    private static func error(from json: [String: Any], statusCode: Int?) -> Error {
        switch errorCode(in: json) {
        case "subscription_sharing_usage_limit_exceeded":
            return OpenAIChatGPTError.usageLimitReached
        case "subscription_sharing_user_not_eligible":
            return OpenAIChatGPTError.planUsageNotEligible
        case "subscription_sharing_usage_unavailable", "subscription_sharing_user_unavailable":
            return OpenAIChatGPTError.temporarilyUnavailable
        case "chatpass_v2_scope_not_authorized", "chatpass_v2_invalid_authorization_context":
            return OpenAIChatGPTError.planUsageNotAllowed
        default:
            break
        }
        switch statusCode {
        case 401:
            return OpenAIChatGPTError.signInEnded
        case 503:
            return OpenAIChatGPTError.temporarilyUnavailable
        default:
            let message = (json["error"] as? [String: Any])?["message"] as? String
                ?? json["message"] as? String
                // Sent instead of an error object when a request is turned away before it starts.
                ?? json["detail"] as? String
            return PluginChatError.apiError(message ?? statusCode.map { "HTTP \($0)" } ?? "ChatGPT reported an error.")
        }
    }

    static func errorCode(in data: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]).flatMap(errorCode(in:))
    }

    /// OAuth endpoints send the code as `error`, the API inside of it.
    private static func errorCode(in json: [String: Any]) -> String? {
        (json["error"] as? [String: Any])?["code"] as? String
            ?? json["error"] as? String
            ?? json["code"] as? String
    }
}

// MARK: - Callback server

/// Receives the browser's redirect at the end of a ChatGPT sign-in.
///
/// Only this Mac can reach the port, but every web page open in its browser can still send requests
/// to it. A request without this sign-in's `state` is therefore answered and otherwise ignored: only
/// OpenAI's redirect ends the sign-in.
final class OpenAILoopbackOAuthServer: @unchecked Sendable {
    struct Callback: Equatable, Sendable {
        let code: String
        /// Issued for a new registration. May be missing when the request already named one.
        let clientID: String?
    }

    struct Limits: Sendable {
        /// The request's header, which includes the cookies of every other server on localhost.
        var headerBytes = 64 * 1024
        var connections = 16
        var requestTimeout: TimeInterval = 10
        var loginTimeout: TimeInterval = 10 * 60
    }

    private let queue = DispatchQueue(label: "com.typewhisper.openai.oauth")
    private let expectedState: String
    private let limits: Limits

    // Everything below is used on `queue` only.
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var startContinuation: CheckedContinuation<UInt16, Error>?
    private var callbackContinuation: CheckedContinuation<Callback, Error>?
    private var stopContinuations: [CheckedContinuation<Void, Never>] = []
    private var result: Result<Callback, Error>?

    init(expectedState: String, limits: Limits = Limits()) {
        self.expectedState = expectedState
        self.limits = limits
    }

    /// Listens on 127.0.0.1 and returns the port once it is bound. Port 0 takes any free one;
    /// throws if another port is taken.
    @discardableResult
    func start(port: UInt16) async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            self?.listenerChanged(to: state)
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.result == nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.listener = listener
                self.startContinuation = continuation
                listener.start(queue: self.queue)
            }
        }
    }

    func waitForCallback() async throws -> Callback {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let result = self.result {
                        continuation.resume(with: result)
                    } else {
                        self.callbackContinuation = continuation
                    }
                }
            }
        } onCancel: {
            queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    /// Ends the sign-in if it still waits, and returns once the port is free again.
    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.finish(.failure(CancellationError()))
                self.connections.values.forEach { $0.cancel() }
                if self.listener == nil {
                    continuation.resume()
                } else {
                    self.stopContinuations.append(continuation)
                }
            }
        }
    }

    private func listenerChanged(to state: NWListener.State) {
        switch state {
        case .ready:
            startContinuation?.resume(returning: listener?.port?.rawValue ?? 0)
            startContinuation = nil
            queue.asyncAfter(deadline: .now() + limits.loginTimeout) { [weak self] in
                self?.finish(.failure(OpenAIChatGPTError.timedOut))
            }
        case .failed, .waiting:
            startContinuation?.resume(throwing: OpenAIChatGPTError.callbackPortUnavailable)
            startContinuation = nil
            finish(.failure(OpenAIChatGPTError.callbackPortUnavailable))
        case .cancelled:
            startContinuation?.resume(throwing: CancellationError())
            startContinuation = nil
            listener = nil
            stopContinuations.forEach { $0.resume() }
            stopContinuations = []
        default:
            break
        }
    }

    private func finish(_ result: Result<Callback, Error>) {
        guard self.result == nil else { return }
        self.result = result
        listener?.cancel()
        callbackContinuation?.resume(with: result)
        callbackContinuation = nil
    }

    private func handle(_ connection: NWConnection) {
        guard result == nil, connections.count < limits.connections else {
            connection.cancel()
            return
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed:
                connection?.cancel()
            case .cancelled:
                self?.connections[id] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + limits.requestTimeout) { [weak connection] in
            connection?.cancel()
        }
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] content, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            var buffer = buffer
            if let content {
                buffer.append(content)
            }

            // The whole header is read first: closing a connection with unread data can cost the
            // browser the answer.
            if buffer.count <= self.limits.headerBytes, buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                let requestLine = buffer[..<(buffer.range(of: Data("\r\n".utf8))?.lowerBound ?? buffer.endIndex)]
                self.respond(to: String(decoding: requestLine, as: UTF8.self), on: connection)
                return
            }

            // Browsers also open spare connections and close them without a request.
            guard !isComplete, error == nil, buffer.count < self.limits.headerBytes else {
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: buffer)
        }
    }

    private func respond(to requestLine: String, on connection: NWConnection) {
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET",
              let components = URLComponents(string: "http://127.0.0.1\(parts[1])"),
              components.path == OpenAIChatGPTService.callbackPath else {
            // For example the browser asking for /favicon.ico.
            send(status: "404 Not Found", html: "", on: connection)
            return
        }

        // OAuth allows each parameter once.
        func parameter(_ name: String) -> String? {
            let values = (components.queryItems ?? []).filter { $0.name == name }
            guard values.count == 1, let value = values[0].value, !value.isEmpty else { return nil }
            return value
        }

        guard parameter("state") == expectedState else {
            send(status: "400 Bad Request", html: Self.page(for: OpenAIChatGPTError.invalidState), on: connection)
            return
        }

        let result: Result<Callback, Error> = if let error = parameter("error") {
            .failure(error == "access_denied" ? OpenAIChatGPTError.accessDenied : .signInFailed)
        } else if let code = parameter("code"),
                  parameter("iss") == nil || parameter("iss") == OpenAIChatGPTService.issuer {
            .success(Callback(code: code, clientID: parameter("client_id")))
        } else {
            .failure(OpenAIChatGPTError.signInFailed)
        }
        let failure: Error? = if case .failure(let error) = result { error } else { nil }
        send(status: "200 OK", html: Self.page(for: failure), on: connection)
        finish(result)
    }

    private func send(status: String, html: String, on connection: NWConnection) {
        let body = Data(html.utf8)
        let header = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(body.count)",
            "Connection: close",
        ].joined(separator: "\r\n") + "\r\n\r\n"
        connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// What the browser shows at the end of the sign-in, in the look of typewhisper.com. It loads
    /// nothing from the network.
    static func page(for error: Error?) -> String {
        let bundle = OpenAIPlugin.localizationBundle
        let title = error == nil
            ? String(localized: "Back to TypeWhisper", bundle: bundle)
            : String(localized: "Sign-in failed", bundle: bundle)
        let message = error?.localizedDescription
            ?? String(localized: "You can close this window. TypeWhisper finishes the sign-in.", bundle: bundle)
        // The app icon's waveform. After an error it stays silent: five dots.
        let bars = [48, 80, 112, 80, 48].enumerated().map { index, height in
            "<i style=\"--height: \(error == nil ? height : 16)px; --delay: \(index * 60)ms\"></i>"
        }.joined()
        let icon = zip([16, 64, 112, 160, 208], [96, 160, 224, 160, 96]).map { x, height in
            "<rect x='\(x)' y='\(128 - height / 2)' width='32' height='\(height)' rx='16' fill='%230078d7'/>"
        }.joined()
        return """
        <!doctype html>
        <html lang="\(bundle.preferredLocalizations.first ?? "en")">
          <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="color-scheme" content="dark light">
            <title>TypeWhisper</title>
            <link rel="icon" href="data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 256 256'>\(icon)</svg>">
            <style>
              :root {
                --background: #000;
                --foreground: #f5f5f7;
                --muted: #98989d;
                --wave: #5cafff;
              }
              @media (prefers-color-scheme: light) {
                :root {
                  --background: #fbfbfd;
                  --foreground: #1d1d1f;
                  --muted: #6e6e73;
                  --wave: #0071e3;
                }
              }
              body {
                box-sizing: border-box;
                margin: 0;
                min-height: 100vh;
                padding: 32px;
                display: grid;
                place-content: center;
                justify-items: center;
                text-align: center;
                font-family: -apple-system, BlinkMacSystemFont, sans-serif;
                background: var(--background);
                color: var(--foreground);
              }
              .wave { display: flex; align-items: center; gap: 8px; height: 112px; margin-bottom: 36px; }
              .wave i {
                width: 16px;
                height: var(--height);
                border-radius: 8px;
                background: var(--wave);
                animation: rise 0.7s cubic-bezier(0.2, 0.8, 0.2, 1) var(--delay) backwards;
              }
              .wave.silent { height: 48px; }
              .wave.silent i { background: var(--muted); }
              @keyframes rise { from { height: 16px; } }
              @media (prefers-reduced-motion: reduce) { .wave i { animation: none; } }
              h1 { margin: 0 0 12px; font-size: 40px; font-weight: 600; line-height: 1.1; letter-spacing: -0.02em; }
              p { margin: 0; max-width: 440px; font-size: 17px; line-height: 1.5; color: var(--muted); text-wrap: balance; }
            </style>
          </head>
          <body>
            <div class="wave\(error == nil ? "" : " silent")" aria-hidden="true">\(bars)</div>
            <h1>\(title)</h1>
            <p>\(message)</p>
            <script>history.replaceState(null, "", "/")</script>
          </body>
        </html>
        """
    }
}

// MARK: - Utilities

extension Data {
    fileprivate init?(base64URLString: String) {
        var normalized = base64URLString
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        normalized += String(repeating: "=", count: (4 - normalized.count % 4) % 4)
        self.init(base64Encoded: normalized)
    }

    fileprivate func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
#endif
