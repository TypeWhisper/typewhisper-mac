import AppKit
import AuthenticationServices
import Combine
import CryptoKit
import Foundation
import Network
import Security
import SwiftUI

private func readPremiumAccountToken(service: String) -> String? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: "access-token",
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var value: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
          let data = value as? Data else { return nil }
    return String(data: data, encoding: .utf8)
}

enum PremiumSyncMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case automaticICloud
    case cloudFolder

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .off: String(localized: "premium.window.sync.mode.off")
        case .automaticICloud: String(localized: "premium.window.sync.mode.automaticICloud")
        case .cloudFolder: String(localized: "premium.window.sync.mode.cloudFolder")
        }
    }
}

private enum TypeWhisperBuildCapabilities {
    static var iCloudSyncEnabled: Bool {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "TypeWhisperICloudEnabled") as? String else {
            return true
        }
        return !["no", "false", "0"].contains(value.lowercased())
    }
}

struct CrossDevicePremiumEntitlement: Codable, Equatable, Sendable {
    struct SignedClaims: Codable, Equatable, Sendable {
        let status: String
        let tier: String
        let source: String
        let isLifetime: Bool
        let expiresAt: Date?
        let deviceLimit: Int?
        let verifiedAt: Date
    }

    let status: String
    let tier: String
    let source: String
    let isLifetime: Bool
    let expiresAt: Date?
    let deviceLimit: Int?
    let verifiedAt: Date
    let signature: String?

    var isActive: Bool {
        guard status == "active" || status == "granted" else { return false }
        return expiresAt.map { $0 > Date() } ?? true
    }

    var signedClaims: SignedClaims {
        SignedClaims(
            status: status,
            tier: tier,
            source: source,
            isLifetime: isLifetime,
            expiresAt: expiresAt,
            deviceLimit: deviceLimit,
            verifiedAt: verifiedAt
        )
    }
}

struct CrossDevicePremiumEntitlementVerifier: Sendable {
    private let publicKey: P256.Signing.PublicKey

    init?(publicKeyBase64: String) {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let key = try? P256.Signing.PublicKey(rawRepresentation: keyData) else {
            return nil
        }
        publicKey = key
    }

    func verified(_ entitlement: CrossDevicePremiumEntitlement) -> CrossDevicePremiumEntitlement? {
        guard let signatureValue = entitlement.signature else { return nil }
        let components = signatureValue.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 2,
              let payload = Self.decodeBase64URL(String(components[0])),
              let signatureData = Self.decodeBase64URL(String(components[1])),
              let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signatureData),
              publicKey.isValidSignature(signature, for: payload) else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(
            decodeISO8601DateWithOptionalFractionalSeconds
        )
        guard let claims = try? decoder.decode(
            CrossDevicePremiumEntitlement.SignedClaims.self,
            from: payload
        ), claims == entitlement.signedClaims else {
            return nil
        }
        return entitlement
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        let base64 = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padded = base64.padding(
            toLength: ((base64.count + 3) / 4) * 4,
            withPad: "=",
            startingAt: 0
        )
        return Data(base64Encoded: padded)
    }
}

private enum PremiumAccountServiceError: LocalizedError {
    case invalidEntitlementSignature
    case commercialLicenseLinkFailed
    case appleSignInCancelled
    case invalidAppleAuthorizationCallback
    case appleAuthorizationFailed
    case secureRandomGenerationFailed

    var errorDescription: String? {
        switch self {
        case .invalidEntitlementSignature:
            String(localized: "The Premium entitlement signature could not be verified.")
        case .commercialLicenseLinkFailed:
            String(localized: "premium.window.access.linkFailed")
        case .appleSignInCancelled:
            nil
        case .invalidAppleAuthorizationCallback:
            String(localized: "The Sign in with Apple response could not be verified.")
        case .appleAuthorizationFailed:
            String(localized: "Sign in with Apple could not be completed.")
        case .secureRandomGenerationFailed:
            String(localized: "Secure sign-in data could not be generated.")
        }
    }
}

private func decodeISO8601DateWithOptionalFractionalSeconds(
    from decoder: Decoder
) throws -> Date {
    let container = try decoder.singleValueContainer()
    let value = try container.decode(String.self)
    let formatter = ISO8601DateFormatter()

    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: value) {
        return date
    }

    formatter.formatOptions = [.withInternetDateTime]
    if let date = formatter.date(from: value) {
        return date
    }

    throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription: "Expected an ISO 8601 date"
    )
}

@MainActor
protocol AppleWebAuthenticating: AnyObject {
    func authenticate(at authorizationURL: URL, callbackScheme: String) async throws -> URL
}

private final class AppleWebAuthenticationCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?

    init(continuation: CheckedContinuation<URL, Error>) {
        self.continuation = continuation
    }

    func resume(callbackURL: URL?, error: Error?) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()

        guard let continuation else { return }
        if let callbackURL {
            continuation.resume(returning: callbackURL)
        } else {
            continuation.resume(throwing: error ?? URLError(.cancelled))
        }
    }
}

private func makeAppleWebAuthenticationSession(
    authorizationURL: URL,
    callbackScheme: String,
    completion: AppleWebAuthenticationCompletion
) -> ASWebAuthenticationSession {
    ASWebAuthenticationSession(
        url: authorizationURL,
        callbackURLScheme: callbackScheme
    ) { callbackURL, error in
        completion.resume(callbackURL: callbackURL, error: error)
    }
}

@MainActor
final class AppleWebAuthenticationSession: NSObject, AppleWebAuthenticating, ASWebAuthenticationPresentationContextProviding {
    private var authenticationSession: ASWebAuthenticationSession?
    private let fallbackWindow = NSWindow()

    func authenticate(at authorizationURL: URL, callbackScheme: String) async throws -> URL {
        defer { authenticationSession = nil }
        return try await withCheckedThrowingContinuation { continuation in
            let completion = AppleWebAuthenticationCompletion(continuation: continuation)
            let session = makeAppleWebAuthenticationSession(
                authorizationURL: authorizationURL,
                callbackScheme: callbackScheme,
                completion: completion
            )
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            authenticationSession = session
            guard session.start() else {
                completion.resume(
                    callbackURL: nil,
                    error: URLError(.cannotLoadFromNetwork)
                )
                return
            }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first ?? fallbackWindow
    }
}

@MainActor
final class PremiumAccountService: ObservableObject {
    private struct AccountSession: Decodable {
        let accessToken: String
        let entitlement: CrossDevicePremiumEntitlement?
    }
    private struct EntitlementResponse: Decodable { let entitlement: CrossDevicePremiumEntitlement? }
    private struct DeviceDetachResponse: Decodable {
        let ok: Bool
        let released: Bool
    }
    private struct ErrorResponse: Decodable { let error: String }
    private struct AppleWebStartResponse: Decodable {
        let authorizationURL: URL
        let state: String
        let expiresAt: Date
    }

    private enum Keys {
        static let cachedEntitlement = "premium.account.cachedEntitlement"
        static let lastRefresh = "premium.account.lastRefresh"
        static let deviceID = "premium.account.deviceID"
    }

    @Published private(set) var entitlement: CrossDevicePremiumEntitlement? {
        didSet { scheduleExpiryChange() }
    }
    @Published private(set) var isSignedIn: Bool
    @Published private(set) var isWorking = false
    @Published var errorMessage: String?

    private let defaults: UserDefaults
    private let baseURL: URL
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder
    private let requestExecutor: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let keychainService: String
    private let deviceID: String
    private let entitlementVerifier: CrossDevicePremiumEntitlementVerifier?
    private let appleWebAuthenticator: any AppleWebAuthenticating
    private var startupTokenTask: Task<Void, Never>?
    /// Reads the stored session token for a keychain service.
    private let storedTokenReader: @Sendable (String) -> String?
    private let now: @Sendable () -> Date
    private let dailyRefreshTriggers: @Sendable () -> AsyncStream<Void>
    private var dailyRefreshTask: Task<Void, Never>?
    private var signedInObservation: AnyCancellable?
    private var isRefreshing = false
    private var lastFailedRefresh: Date?
    private var expiryTask: Task<Void, Never>?
    /// Advances on sign-out and whenever an entitlement is stored, so a
    /// refresh answer that started before either is discarded.
    private var entitlementGeneration = 0

    /// How often the entitlement is refreshed while the app runs.
    static let refreshInterval: TimeInterval = 24 * 60 * 60
    /// How long a failed refresh waits before the next attempt.
    static let refreshRetryInterval: TimeInterval = 15 * 60

    private static let productionEntitlementPublicKeyBase64 =
        "8ZwFh+yrpkZZ1VsZgjpZcOz2h3jKpGG93MTdRaCPqXFn/Loqh8u36hB9FLho+ozwuHbaNeoN1MxM2/AJKyBNvQ=="

    /// Whether Premium features are available: an active account entitlement,
    /// or the Debug grant of `--debug-premium`.
    var hasPremiumEntitlement: Bool { Self.debugGrantsPremium || hasActiveEntitlement }

    /// The account's own entitlement, without the Debug grant, for refreshes
    /// and license links.
    private var hasActiveEntitlement: Bool { entitlement?.isActive == true }

    /// Debug builds started with `--debug-premium` have Premium for that run,
    /// without an account. Nothing is stored or sent to the server. Always
    /// false in Release builds.
    static let debugGrantsPremium: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("--debug-premium")
        #else
        false
        #endif
    }()

    /// The verified entitlement exactly as the server signed it, for modules
    /// that check it themselves. Nil without a signed-in account, also while
    /// the stored token is still being read at launch.
    var signedEntitlement: String? { isSignedIn ? entitlement?.signature : nil }

    #if DEBUG
    func prepareScreenshotFixture(hasPremiumAccess: Bool) {
        startupTokenTask?.cancel()
        startupTokenTask = nil
        isSignedIn = hasPremiumAccess
        errorMessage = nil
        entitlement = hasPremiumAccess
            ? CrossDevicePremiumEntitlement(
                status: "active",
                tier: "individual",
                source: "screenshot-fixture",
                isLifetime: true,
                expiresAt: nil,
                deviceLimit: 3,
                verifiedAt: Date(),
                signature: nil
            )
            : nil
    }
    #endif

    init(
        defaults: UserDefaults = .standard,
        baseURL: URL? = nil,
        session: URLSession = .shared,
        requestExecutor: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil,
        appleWebAuthenticator: (any AppleWebAuthenticating)? = nil,
        keychainService: String = AppConstants.premiumAccountKeychainService,
        entitlementPublicKeyBase64: String = PremiumAccountService.productionEntitlementPublicKeyBase64,
        isSignedInOverride: Bool? = nil,
        automaticallyRefresh: Bool = true,
        startupTokenReader: @escaping @Sendable (String) -> String? = readPremiumAccountToken,
        now: @escaping @Sendable () -> Date = { Date() },
        dailyRefreshTriggers: @escaping @Sendable () -> AsyncStream<Void> = {
            PremiumAccountService.dailyRefreshTriggers()
        }
    ) {
        self.defaults = defaults
        self.storedTokenReader = startupTokenReader
        self.now = now
        self.dailyRefreshTriggers = dailyRefreshTriggers
        self.baseURL = baseURL
            ?? (Bundle.main.object(forInfoDictionaryKey: "TypeWhisperAccountBaseURL") as? String)
                .flatMap(URL.init(string:))
            ?? URL(string: "https://app.typewhisper.com")!
        self.requestExecutor = requestExecutor ?? { try await session.data(for: $0) }
        self.appleWebAuthenticator = appleWebAuthenticator ?? AppleWebAuthenticationSession()
        self.keychainService = keychainService
        entitlementVerifier = CrossDevicePremiumEntitlementVerifier(
            publicKeyBase64: entitlementPublicKeyBase64
        )
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(
            decodeISO8601DateWithOptionalFractionalSeconds
        )
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let existing = defaults.string(forKey: Keys.deviceID) {
            deviceID = existing
        } else {
            let generated = UUID().uuidString
            defaults.set(generated, forKey: Keys.deviceID)
            deviceID = generated
        }
        if let data = defaults.data(forKey: Keys.cachedEntitlement),
           let cached = try? decoder.decode(CrossDevicePremiumEntitlement.self, from: data),
           let verified = entitlementVerifier?.verified(cached) {
            entitlement = verified
        } else {
            entitlement = nil
            defaults.removeObject(forKey: Keys.cachedEntitlement)
        }
        isSignedIn = isSignedInOverride ?? false
        if let isSignedInOverride {
            if isSignedInOverride, automaticallyRefresh {
                Task { await refreshIfNeeded() }
            }
        } else {
            startupTokenTask = Task { @MainActor [weak self] in
                let hasStoredToken = await Task.detached {
                    startupTokenReader(keychainService) != nil
                }.value
                guard !Task.isCancelled, let self else { return }
                self.isSignedIn = hasStoredToken
                self.startupTokenTask = nil
                if hasStoredToken, automaticallyRefresh {
                    await self.refreshIfNeeded()
                }
            }
        }
        scheduleExpiryChange()
        if automaticallyRefresh {
            signedInObservation = $isSignedIn
                .removeDuplicates()
                .sink { [weak self] isSignedIn in
                    MainActor.assumeIsolated {
                        self?.setDailyRefreshRunning(isSignedIn)
                    }
                }
        }
    }

    func signInWithApple(
        commercialLicenseProof: CommercialLicenseLinkProof?
    ) async {
        await perform {
            let nonce = try Self.randomBase64URLToken()
            let codeVerifier = try Self.randomBase64URLToken()
            let nonceHash = Self.sha256Hex(nonce)
            let codeChallenge = Self.sha256Base64URL(codeVerifier)
            let start: AppleWebStartResponse = try await request(
                path: "/v1/auth/apple/web/start",
                method: "POST",
                body: try encoder.encode([
                    "nonceHash": nonceHash,
                    "codeChallenge": codeChallenge,
                ]),
                authenticated: false
            )
            guard start.expiresAt > Date(),
                  start.authorizationURL.scheme == "https",
                  start.authorizationURL.host == "appleid.apple.com" else {
                throw PremiumAccountServiceError.invalidAppleAuthorizationCallback
            }

            let callbackURL: URL
            do {
                callbackURL = try await appleWebAuthenticator.authenticate(
                    at: start.authorizationURL,
                    callbackScheme: "typewhisper"
                )
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                throw PremiumAccountServiceError.appleSignInCancelled
            } catch let error as URLError where error.code == .cancelled {
                throw PremiumAccountServiceError.appleSignInCancelled
            }

            let callback = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)
            let values = (callback?.queryItems ?? []).reduce(into: [String: String]()) { result, item in
                if result[item.name] == nil, let value = item.value {
                    result[item.name] = value
                }
            }
            guard callbackURL.scheme == "typewhisper",
                  callbackURL.host == "premium-auth",
                  callbackURL.path == "/callback",
                  values["state"] == start.state else {
                throw PremiumAccountServiceError.invalidAppleAuthorizationCallback
            }
            if values["error"] == "user_cancelled_authorize" {
                throw PremiumAccountServiceError.appleSignInCancelled
            }
            guard values["error"] == nil, let code = values["code"], !code.isEmpty else {
                throw PremiumAccountServiceError.appleAuthorizationFailed
            }

            let accountSession: AccountSession = try await request(
                path: "/v1/auth/apple/web/exchange",
                method: "POST",
                body: try encoder.encode([
                    "state": start.state,
                    "code": code,
                    "codeVerifier": codeVerifier,
                ]),
                authenticated: false
            )
            try await acceptAccountSession(
                accountSession,
                commercialLicenseProof: commercialLicenseProof
            )
        }
    }

    /// Refreshes at launch and after sign-in: always without an active
    /// entitlement, otherwise once per `refreshInterval`.
    func refreshIfNeeded() async {
        guard isSignedIn else { return }
        if hasActiveEntitlement, !isRefreshDue(at: now()) { return }
        await refreshKeepingLastState()
    }

    /// Refreshes while the app runs, once per `refreshInterval`. After a
    /// failed attempt, also one that launch or sign-in started early, it
    /// retries once `refreshRetryInterval` has passed.
    func refreshIfDue() async {
        let now = now()
        guard isSignedIn else { return }
        if let lastFailedRefresh {
            let age = now.timeIntervalSince(lastFailedRefresh)
            if age >= 0, age < Self.refreshRetryInterval { return }
        } else if !isRefreshDue(at: now) {
            return
        }
        await refreshKeepingLastState()
    }

    private func isRefreshDue(at now: Date) -> Bool {
        guard let last = defaults.object(forKey: Keys.lastRefresh) as? Date else { return true }
        let age = now.timeIntervalSince(last)
        // A clock set back must not postpone the refresh.
        return age < 0 || age >= Self.refreshInterval
    }

    /// A failure keeps the last entitlement.
    private func refreshKeepingLastState() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let generation = entitlementGeneration
        do {
            try await refresh()
            lastFailedRefresh = nil
        } catch is CancellationError {
            // Signed out or a newer entitlement arrived while the request ran.
        } catch {
            // A failure that arrives after a sign-out or a newer entitlement
            // says nothing about the current state. A rejected token does: it
            // has just signed the account out.
            let failure = error as NSError
            let rejectedToken = failure.domain == "PremiumAccount" && [401, 403].contains(failure.code)
            guard generation == entitlementGeneration || rejectedToken else { return }
            lastFailedRefresh = now()
            if entitlement == nil { errorMessage = error.localizedDescription }
        }
    }

    /// `hasPremiumEntitlement` turns false when `expiresAt` passes, so publish
    /// then, before observers read the new state.
    private func scheduleExpiryChange() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let expiresAt = entitlement?.expiresAt else { return }
        let delay = expiresAt.timeIntervalSinceNow
        guard delay > 0 else { return }
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.objectWillChange.send()
        }
    }

    private func setDailyRefreshRunning(_ running: Bool) {
        guard running else {
            dailyRefreshTask?.cancel()
            dailyRefreshTask = nil
            return
        }
        guard dailyRefreshTask == nil else { return }
        let triggers = dailyRefreshTriggers()
        dailyRefreshTask = Task { [weak self] in
            for await _ in triggers {
                guard !Task.isCancelled, let self else { return }
                await self.refreshIfDue()
            }
        }
    }

    /// Yields every hour, after the Mac wakes and when a network becomes
    /// available, until its consumer stops iterating. `refreshIfDue()`
    /// decides whether a trigger reaches the server.
    nonisolated static func dailyRefreshTriggers(
        every interval: Duration = .seconds(60 * 60),
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let timer = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    continuation.yield()
                }
            }
            nonisolated(unsafe) let wake = workspaceNotificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: nil
            ) { _ in
                continuation.yield()
            }
            let monitor = NWPathMonitor()
            let path = PathUpdates()
            monitor.pathUpdateHandler = { update in
                // The first update reports the network the app started with.
                if path.consumeFirst() { return }
                if update.status == .satisfied { continuation.yield() }
            }
            monitor.start(queue: DispatchQueue(label: "com.typewhisper.premium-account.network", qos: .utility))
            continuation.onTermination = { _ in
                timer.cancel()
                workspaceNotificationCenter.removeObserver(wake)
                monitor.cancel()
            }
        }
    }

    /// Touched only on the monitor's serial queue.
    private final class PathUpdates: @unchecked Sendable {
        private var sawFirst = false

        func consumeFirst() -> Bool {
            defer { sawFirst = true }
            return !sawFirst
        }
    }

    func signOut() {
        clearAuthorizationState()
    }

    func signOutFromAccount() async {
        await perform {
            let response: DeviceDetachResponse = try await request(
                path: "/v1/entitlements/polar/device/current",
                method: "DELETE"
            )
            guard response.ok else { throw URLError(.badServerResponse) }
            _ = response.released
            clearAuthorizationState()
        }
    }

    func linkCommercialLicense(_ proof: CommercialLicenseLinkProof) async {
        await perform {
            let entitlement = try await attachCommercialLicense(proof)
            try acceptEntitlement(entitlement)
            guard hasActiveEntitlement else {
                throw PremiumAccountServiceError.commercialLicenseLinkFailed
            }
            defaults.set(Date(), forKey: Keys.lastRefresh)
        }
    }

    func deleteAccount() async {
        await perform {
            let _: [String: Bool] = try await request(path: "/v1/account", method: "DELETE")
            signOut()
        }
    }

    private func refresh() async throws {
        let generation = entitlementGeneration
        let response: EntitlementResponse = try await request(path: "/v1/entitlements/current")
        guard generation == entitlementGeneration, isSignedIn else { throw CancellationError() }
        try acceptEntitlement(response.entitlement)
        defaults.set(now(), forKey: Keys.lastRefresh)
    }

    private func acceptAccountSession(
        _ accountSession: AccountSession,
        commercialLicenseProof: CommercialLicenseLinkProof?
    ) async throws {
        startupTokenTask?.cancel()
        startupTokenTask = nil
        try Self.saveToken(accountSession.accessToken, service: keychainService)
        isSignedIn = true
        try acceptEntitlement(accountSession.entitlement)
        if let commercialLicenseProof,
           !commercialLicenseProof.key.isEmpty,
           !commercialLicenseProof.activationId.isEmpty {
            do {
                try acceptEntitlement(
                    try await attachCommercialLicense(commercialLicenseProof)
                )
            } catch {
                clearAuthorizationState()
                throw error
            }
        } else {
            do {
                try await refresh()
                lastFailedRefresh = nil
            } catch {
                // The triggers wait `refreshRetryInterval` before trying again.
                if !(error is CancellationError) { lastFailedRefresh = now() }
                throw error
            }
        }
    }

    private func attachCommercialLicense(
        _ proof: CommercialLicenseLinkProof
    ) async throws -> CrossDevicePremiumEntitlement? {
        let response: EntitlementResponse = try await request(
            path: "/v1/entitlements/polar/device/attach",
            method: "POST",
            body: try encoder.encode([
                "licenseKey": proof.key,
                "activationId": proof.activationId,
            ])
        )
        return response.entitlement
    }

    private func acceptEntitlement(_ value: CrossDevicePremiumEntitlement?) throws {
        guard let value else {
            entitlementGeneration += 1
            entitlement = nil
            defaults.removeObject(forKey: Keys.cachedEntitlement)
            return
        }
        // An answer that fails verification leaves the verified entitlement in place.
        guard let verified = entitlementVerifier?.verified(value) else {
            throw PremiumAccountServiceError.invalidEntitlementSignature
        }
        entitlementGeneration += 1
        entitlement = verified
        if let data = try? encoder.encode(verified) {
            defaults.set(data, forKey: Keys.cachedEntitlement)
        }
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do { try await operation() }
        catch PremiumAccountServiceError.appleSignInCancelled {}
        catch is CancellationError {}
        catch { errorMessage = error.localizedDescription }
    }

    private func request<Response: Decodable>(
        path: String,
        method: String = "GET",
        body: Data? = nil,
        authenticated: Bool = true
    ) async throws -> Response {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(deviceID, forHTTPHeaderField: "X-TypeWhisper-Device-ID")
        request.setValue("macos", forHTTPHeaderField: "X-TypeWhisper-Platform")
        request.setValue("2", forHTTPHeaderField: "X-TypeWhisper-Entitlement-Version")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        var sentToken: String?
        if authenticated {
            guard let token = Self.readToken(service: keychainService) else {
                throw NSError(domain: "PremiumAccount", code: 401, userInfo: [NSLocalizedDescriptionKey: "Sign in with Apple first."])
            }
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            sentToken = token
        }
        let (data, response) = try await requestExecutor(request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            if authenticated, http.statusCode == 401 || http.statusCode == 403 {
                // A rejected token from before a sign-out or a new sign-in
                // must not end the current session.
                guard Self.readToken(service: keychainService) == sentToken else { throw CancellationError() }
                clearAuthorizationState()
            }
            let message = (try? decoder.decode(ErrorResponse.self, from: data).error) ?? "Account request failed (HTTP \(http.statusCode))."
            throw NSError(domain: "PremiumAccount", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: message])
        }
        return try decoder.decode(Response.self, from: data)
    }

    /// A download request for `url` that carries this Mac's account session, for
    /// files only Premium may download. Nil without a session or when `url` is not
    /// on the account server, so the session never goes anywhere else.
    func authorizedDownloadRequest(for url: URL) -> URLRequest? {
        guard isSignedIn,
              isAccountServerURL(url),
              let token = storedTokenReader(keychainService) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(deviceID, forHTTPHeaderField: "X-TypeWhisper-Device-ID")
        request.setValue("macos", forHTTPHeaderField: "X-TypeWhisper-Platform")
        request.setValue("2", forHTTPHeaderField: "X-TypeWhisper-Entitlement-Version")
        return request
    }

    /// The same download with a commercial license instead of the account: the
    /// license key and this Mac's activation, which the server confirms. Nil when
    /// `url` is not on the account server, so the key never goes anywhere else.
    func licenseDownloadRequest(for url: URL, proof: CommercialLicenseLinkProof) -> URLRequest? {
        guard isAccountServerURL(url) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(proof.key, forHTTPHeaderField: "X-TypeWhisper-License-Key")
        request.setValue(proof.activationId, forHTTPHeaderField: "X-TypeWhisper-License-Activation")
        request.setValue("macos", forHTTPHeaderField: "X-TypeWhisper-Platform")
        return request
    }

    private func isAccountServerURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.scheme?.lowercased() == baseURL.scheme?.lowercased()
            && url.host?.lowercased() == baseURL.host?.lowercased()
            && url.port == baseURL.port
    }

    func clearAuthorizationForHTTPStatus(_ statusCode: Int) {
        guard statusCode == 401 || statusCode == 403 else { return }
        clearAuthorizationState()
    }

    private func clearAuthorizationState() {
        startupTokenTask?.cancel()
        startupTokenTask = nil
        Self.deleteToken(service: keychainService)
        isSignedIn = false
        entitlement = nil
        defaults.removeObject(forKey: Keys.cachedEntitlement)
        defaults.removeObject(forKey: Keys.lastRefresh)
        lastFailedRefresh = nil
        entitlementGeneration += 1
    }

    private static func readToken(service: String) -> String? {
        readPremiumAccountToken(service: service)
    }

    private static func saveToken(_ token: String, service: String) throws {
        deleteToken(service: service)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "access-token",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data(token.utf8),
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    private static func deleteToken(service: String) {
        SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "access-token",
        ] as CFDictionary)
    }

    private static func randomBase64URLToken(byteCount: Int = 32) throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PremiumAccountServiceError.secureRandomGenerationFailed
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func sha256Hex(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func sha256Base64URL(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8)))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

#if APPSTORE
extension PremiumAccountService {
    /// Links an App Store transaction to the signed-in account, so Premium
    /// bought on this Mac is also available on the account's other devices.
    func syncStoreKitTransaction(_ transactionID: UInt64) async throws {
        let response: EntitlementResponse = try await request(
            path: "/v1/entitlements/storekit/sync",
            method: "POST",
            body: try encoder.encode([
                "transactionId": String(transactionID),
                // "app" names the App Store record, not the platform. The Mac
                // edition is a universal purchase of the iOS app record
                // (com.typewhisper.typewhisper-app); the platform is sent in
                // the X-TypeWhisper-Platform header.
                "app": "ios",
            ])
        )
        guard let synced = response.entitlement else { throw URLError(.badServerResponse) }
        defaults.set(Date(), forKey: Keys.lastRefresh)
        // A subscription answer must not replace an active lifetime entitlement.
        if let entitlement, entitlement.isActive, entitlement.isLifetime, !synced.isLifetime {
            entitlementGeneration += 1
            return
        }
        try acceptEntitlement(synced)
    }

    private struct PolarWebLinkStartResponse: Decodable {
        let authorizationURL: URL
        let state: String
        let expiresAt: Date
    }

    /// Connects an existing TypeWhisper license to the signed-in account and
    /// activates this Mac as one of its devices. The key is entered on the
    /// TypeWhisper web page only; see `AppStoreLicenseLink`.
    func connectExistingLicense() async throws {
        guard isSignedIn else { throw AppStoreLicenseLink.Failure.notSignedIn }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }

        let codeVerifier = try Self.randomBase64URLToken()
        let start: PolarWebLinkStartResponse = try await request(
            path: "/v1/entitlements/polar/web/start",
            method: "POST",
            body: try encoder.encode([
                "codeChallenge": Self.sha256Base64URL(codeVerifier),
                "deviceName": AppStoreLicenseLink.deviceName,
            ])
        )
        guard start.expiresAt > Date(),
              AppStoreLicenseLink.isValidLinkURL(start.authorizationURL, accountBaseURL: baseURL) else {
            throw AppStoreLicenseLink.Failure.invalidResponse
        }

        let callbackURL: URL
        do {
            callbackURL = try await appleWebAuthenticator.authenticate(
                at: start.authorizationURL,
                callbackScheme: AppStoreLicenseLink.callbackScheme
            )
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw AppStoreLicenseLink.Failure.cancelled
        } catch let error as URLError where error.code == .cancelled {
            throw AppStoreLicenseLink.Failure.cancelled
        }

        let code = try AppStoreLicenseLink.authorizationCode(from: callbackURL, expectedState: start.state)
        let response: EntitlementResponse = try await request(
            path: "/v1/entitlements/polar/web/exchange",
            method: "POST",
            body: try encoder.encode([
                "state": start.state,
                "code": code,
                "codeVerifier": codeVerifier,
            ])
        )
        try acceptEntitlement(response.entitlement)
        guard hasActiveEntitlement else { throw AppStoreLicenseLink.Failure.notConnected }
        defaults.set(Date(), forKey: Keys.lastRefresh)
    }
}
#endif

@MainActor
final class CloudFolderSyncController: ObservableObject {
    private enum Keys {
        static let mode = "premiumSync.mode"
        static let automaticSyncState = "premiumSync.iCloudState"
        static let folderBookmark = "cloudFolderSync.folderBookmark"
        static let syncState = "cloudFolderSync.syncState"
        static let legacyFolderBookmark = "plugin.com.typewhisper.cloud-folder-sync.folderBookmark"
        static let legacySyncState = "plugin.com.typewhisper.cloud-folder-sync.syncState"
    }

    private let premiumAccountService: PremiumAccountService
    private let syncStore: any UserDataSyncStore
    private let defaults: UserDefaults
    private let automaticICloudBridge: any PremiumICloudBridging
    private let automaticICloudAvailableOverride: Bool?
    private var automaticICloudAvailable: Bool {
        automaticICloudAvailableOverride
            ?? (TypeWhisperBuildCapabilities.iCloudSyncEnabled && automaticICloudBridge.isAvailable)
    }
    #if APPSTORE
    private var ubiquityIdentityObserver: NSObjectProtocol?
    #endif
    private let historyService: HistoryService?
    let historySyncPreferences: HistorySyncPreferences?
    private var customState: CloudFolderSyncState
    private var automaticState: CloudFolderSyncState
    private var localChangeObserverId: UUID?
    private var scheduledSyncTask: Task<Void, Never>?
    private var automaticPollTask: Task<Void, Never>?
    private var entitlementCancellable: AnyCancellable?
    private var needsResync = false
    private var needsChangeCheck = false
    private var isCheckingForChanges = false
    private var isInstallingSynchronizedAudio = false
    private var hasPendingLocalChanges = false
    private var synchronizedPackage: (
        mode: PremiumSyncMode,
        folderURL: URL,
        fingerprint: CloudFolderSyncPackageFingerprint?,
        heldBackUntil: Date?
    )?
    private let syncCache = CloudFolderSyncCache()
    private(set) var initialSyncTask: Task<Void, Never>?

    private let automaticPollInterval: Duration

    @Published private(set) var mode: PremiumSyncMode
    @Published private(set) var selectedFolderURL: URL?
    @Published private(set) var provider: CloudFolderSyncProvider = .custom
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var pendingChanges = 0
    @Published private(set) var deviceCount = 0
    @Published private(set) var devices: [CloudFolderSyncDeviceRecord] = []
    @Published private(set) var isSyncing = false
    @Published var errorMessage: String?
    @Published var statusMessage: String?

    var canUseSync: Bool {
        #if APPSTORE
        // An App Store purchase also unlocks sync; the account connects the devices.
        AppConstants.isPremiumSyncSmokeTest
            || (premiumAccountService.isSignedIn
                && (AppStorePremiumService.shared?.hasPremiumAccess == true || PremiumAccountService.debugGrantsPremium))
        #else
        AppConstants.isPremiumSyncSmokeTest
            || (premiumAccountService.isSignedIn && premiumAccountService.hasPremiumEntitlement)
        #endif
    }

    var availableModes: [PremiumSyncMode] {
        #if APPSTORE
        // Keep a chosen automatic iCloud sync selectable while iCloud is signed out.
        automaticICloudAvailable || mode == .automaticICloud
            ? PremiumSyncMode.allCases : [.off, .cloudFolder]
        #else
        automaticICloudAvailable ? PremiumSyncMode.allCases : [.off, .cloudFolder]
        #endif
    }

    var selectedFolderDisplayName: String {
        switch mode {
        case .automaticICloud: String(localized: "premium.window.sync.privateICloudContainer")
        case .cloudFolder: selectedFolderURL?.path(percentEncoded: false)
            ?? String(localized: "premium.window.sync.noFolderSelected")
        case .off: String(localized: "premium.window.sync.syncOff")
        }
    }

    var isConfigured: Bool { mode == .automaticICloud || (mode == .cloudFolder && selectedFolderURL != nil) }

    init(
        premiumAccountService: PremiumAccountService,
        syncStore: any UserDataSyncStore,
        historyService: HistoryService? = nil,
        historySyncPreferences: HistorySyncPreferences? = nil,
        defaults: UserDefaults = .standard,
        automaticICloudBridge: any PremiumICloudBridging = PremiumICloudBridgeFactory.makeDefault(),
        automaticICloudAvailable: Bool? = nil,
        automaticPollInterval: Duration = .seconds(30)
    ) {
        self.premiumAccountService = premiumAccountService
        self.syncStore = syncStore
        self.historyService = historyService
        self.historySyncPreferences = historySyncPreferences
        self.defaults = defaults
        self.automaticICloudBridge = automaticICloudBridge
        self.automaticICloudAvailableOverride = automaticICloudAvailable
        self.automaticPollInterval = automaticPollInterval
        #if !APPSTORE
        let isAutomaticICloudAvailable = automaticICloudAvailable
            ?? (TypeWhisperBuildCapabilities.iCloudSyncEnabled && automaticICloudBridge.isAvailable)
        #endif
        self.customState = Self.loadState(from: defaults, key: Keys.syncState, legacyKey: Keys.legacySyncState)
        self.automaticState = Self.loadState(from: defaults, key: Keys.automaticSyncState)
        let storedMode = defaults.string(forKey: Keys.mode).flatMap(PremiumSyncMode.init(rawValue:))
        let requestedMode = AppConstants.isPremiumSyncSmokeTest
            ? PremiumSyncMode.automaticICloud
            : storedMode ?? (defaults.data(forKey: Keys.folderBookmark) != nil ? .cloudFolder : .off)
        #if APPSTORE
        // iCloud can be signed out only temporarily; syncs report it until it returns.
        self.mode = requestedMode
        #else
        self.mode = requestedMode == .automaticICloud && !isAutomaticICloudAvailable ? .off : requestedMode
        #endif
        self.lastSyncDate = mode == .automaticICloud ? automaticState.lastSyncAt : customState.lastSyncAt

        restoreSelectedFolder()
        if mode == .automaticICloud { provider = .iCloudDrive }
        installLocalChangeObserver()
        updateChangePolling()
        #if APPSTORE
        // Offer automatic iCloud once the user signs in to iCloud while TypeWhisper runs,
        // and resume a chosen automatic iCloud sync.
        ubiquityIdentityObserver = NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleUbiquityIdentityChange() }
        }
        #endif
        // Entitlement refreshes republish unchanged values; only gaining access starts a sync.
        #if APPSTORE
        let premiumAccess = (AppStorePremiumService.shared?.$hasPremiumAccess.eraseToAnyPublisher()
            ?? Just(false).eraseToAnyPublisher())
            .map { $0 || PremiumAccountService.debugGrantsPremium }
            .eraseToAnyPublisher()
        #else
        // The same access `canUseSync` sees, the Debug grant included.
        let premiumAccess = premiumAccountService.$entitlement
            .map { $0?.isActive == true || PremiumAccountService.debugGrantsPremium }
            .eraseToAnyPublisher()
        #endif
        entitlementCancellable = premiumAccess
            .combineLatest(premiumAccountService.$isSignedIn)
            .map { hasPremium, isSignedIn in
                AppConstants.isPremiumSyncSmokeTest
                    || (isSignedIn && hasPremium)
            }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] canUseSync in
                guard canUseSync else { return }
                Task { @MainActor in
                    guard let self, self.isConfigured, self.canUseSync else { return }
                    await self.syncIfNeeded()
                }
            }
        if isConfigured, canUseSync {
            initialSyncTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, self.isConfigured, self.canUseSync else { return }
                await self.syncIfNeeded()
            }
        }
    }

    deinit {
        scheduledSyncTask?.cancel()
        automaticPollTask?.cancel()
    }

    func deactivate() {
        scheduledSyncTask?.cancel()
        if let localChangeObserverId {
            syncStore.removeLocalChangeObserver(localChangeObserverId)
            self.localChangeObserverId = nil
        }
        stopChangePolling()
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = String(localized: "Choose a cloud-synced folder for TypeWhisper.")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await selectCustomFolder(url) }
    }

    func setMode(_ newMode: PremiumSyncMode) async {
        guard automaticICloudAvailable || newMode != .automaticICloud else { return }
        guard newMode != mode, !isSyncing else { return }
        if isConfigured, canUseSync { await syncNow() }
        guard !isSyncing else { return }
        mode = newMode
        if newMode == .automaticICloud { provider = .iCloudDrive }
        if newMode == .cloudFolder, let selectedFolderURL {
            provider = CloudFolderSyncProvider.detect(folderURL: selectedFolderURL)
        }
        defaults.set(newMode.rawValue, forKey: Keys.mode)
        pendingChanges = 0
        statusMessage = nil
        errorMessage = nil
        if newMode != .off {
            // The list shows the devices of the previous sync location until a sync in the
            // new one replaces it; a failing first sync would leave them on screen.
            devices = []
            deviceCount = 0
        }
        updateChangePolling()
        lastSyncDate = state(for: newMode)?.lastSyncAt
        if isConfigured { await syncNow() }
    }

    func setHistorySyncEnabled(_ enabled: Bool) async {
        guard let historySyncPreferences,
              historySyncPreferences.isEnabled != enabled else { return }
        historySyncPreferences.isEnabled = enabled
        // The records that waited in the folder need a full pass, even if it has not changed.
        if enabled { hasPendingLocalChanges = true }
        objectWillChange.send()
        if enabled, isConfigured, canUseSync {
            await syncNow()
        }
    }

    func setHistoryAudioSyncEnabled(_ enabled: Bool) {
        historySyncPreferences?.isAudioEnabled = enabled
        // The next automatic check installs audio that is now allowed to arrive.
        if enabled { hasPendingLocalChanges = true }
        objectWillChange.send()
    }

    func clearFolder() {
        guard !isSyncing else { return }
        scheduledSyncTask?.cancel()
        selectedFolderURL = nil
        provider = .custom
        resetCustomSyncState()
        removeDefault(forKey: Keys.folderBookmark, legacyKey: Keys.legacyFolderBookmark)
        pendingChanges = 0
        devices = []
        deviceCount = 0
        statusMessage = nil
        errorMessage = nil
        if mode == .cloudFolder {
            mode = .off
            defaults.set(mode.rawValue, forKey: Keys.mode)
            updateChangePolling()
        }
    }

    /// True for this Mac's record, including an older record of the same
    /// installation that still carries its history origin.
    func isCurrentDevice(_ device: CloudFolderSyncDeviceRecord) -> Bool {
        let state = mode == .automaticICloud ? automaticState : customState
        if device.deviceId == state.deviceId { return true }
        guard let origin = device.historyOriginDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !origin.isEmpty else {
            return false
        }
        return origin == historySyncPreferences?.deviceID
    }

    /// Removes another device from the sync list. Its synced entries stay, and
    /// it appears again when it syncs.
    func removeDevice(_ device: CloudFolderSyncDeviceRecord) async {
        guard mode != .off, !isSyncing, !isCurrentDevice(device),
              let folderURL = activeFolderURL() else {
            return
        }
        let removalMode = mode
        isSyncing = true
        errorMessage = nil
        defer { finishSyncWork() }
        do {
            if removalMode == .automaticICloud {
                try await automaticICloudBridge.removeDevice(device.deviceId)
            } else {
                let accessed = folderURL.startAccessingSecurityScopedResource()
                defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }
                let deviceID = device.deviceId
                try await Task.detached(priority: .utility) {
                    try PremiumSyncDeviceRemoval.removeRecords(
                        of: deviceID,
                        inPackages: [CloudFolderSyncEngine.packageURL(for: folderURL)]
                    )
                }.value
            }
            let remaining = await Task.detached(priority: .utility) {
                CloudFolderSyncEngine.devices(folderURL: folderURL)
            }.value
            guard mode == removalMode else { return }
            devices = remaining ?? devices.filter { $0.deviceId != device.deviceId }
            deviceCount = devices.count
            statusMessage = String(localized: "Device removed from the sync list. Synced data was kept.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Ends a sync or a device removal and runs what was requested meanwhile:
    /// local edits and folder changes only set a flag while one is running.
    private func finishSyncWork() {
        isSyncing = false
        if needsResync {
            needsResync = false
            needsChangeCheck = false
            Task { @MainActor [weak self] in
                await self?.syncNow()
            }
        } else if needsChangeCheck {
            needsChangeCheck = false
            Task { @MainActor [weak self] in
                await self?.syncIfNeeded()
            }
        }
    }

    func syncNow() async {
        if AppConstants.isScreenshotAutomation {
            isSyncing = false
            return
        }

        let syncMode = mode
        guard syncMode != .off else { return }
        guard canUseSync else {
            errorMessage = CloudFolderSyncError.notEntitled.localizedDescription
            return
        }
        guard let folderURL = activeFolderURL(for: syncMode) else { return }
        guard !isSyncing else {
            needsResync = true
            return
        }

        errorMessage = nil
        isSyncing = true
        hasPendingLocalChanges = false
        synchronizedPackage = nil
        let accessed = syncMode == .cloudFolder && folderURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                folderURL.stopAccessingSecurityScopedResource()
            }
            finishSyncWork()
        }

        do {
            var iCloudStorageFull = false
            if syncMode == .automaticICloud {
                try await automaticICloudBridge.synchronize()
            }
            var syncState = state(for: syncMode) ?? CloudFolderSyncState()
            let result = try await CloudFolderSyncEngine.sync(
                folderURL: folderURL,
                store: syncStore,
                state: &syncState,
                entitlements: PaidEntitlements(canUseCloudFolderSync: canUseSync),
                historyOriginDeviceID: historySyncPreferences?.deviceID,
                cache: syncCache,
                saveState: { [weak self] in self?.setState($0, for: syncMode) }
            )
            setState(syncState, for: syncMode)
            if syncMode == .automaticICloud {
                iCloudStorageFull = try await automaticICloudBridge.synchronize().iCloudStorageFull
            }
            let audioDiagnostics = await installPendingSynchronizedAudio(in: folderURL)
            guard mode == syncMode else { return }
            let diagnostics = result.diagnostics + audioDiagnostics
            // Later checks only skip an unchanged package when nothing is left to retry. Files
            // that become readable or finish downloading often keep their size and date, and a
            // requested republish does not change the package either.
            if !result.requiresFollowUpSync, !diagnostics.contains(where: \.isTransient) {
                synchronizedPackage = (syncMode, folderURL, result.packageFingerprint, result.heldBackUntil)
            }
            lastSyncDate = result.syncedAt
            pendingChanges = 0
            devices = result.devices
            deviceCount = devices.count
            let synchronizedChanges = result.operationsWritten + result.mutationsApplied
            if diagnostics.isEmpty {
                statusMessage = String.localizedStringWithFormat(
                    String(localized: "Synced %lld changes."), Int64(synchronizedChanges)
                )
            } else {
                statusMessage = String.localizedStringWithFormat(
                    String(localized: "Synced %lld changes; skipped %lld invalid files."),
                    Int64(synchronizedChanges), Int64(diagnostics.count)
                )
            }
            showICloudStorageFull(iCloudStorageFull)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// A pass still completes while iCloud is full: this Mac's changes wait in the iCloud
    /// container on disk until iCloud has space, and files already in iCloud still download.
    private func showICloudStorageFull(_ isFull: Bool) {
        let message = PremiumICloudBridgeError.iCloudStorageFull.localizedDescription
        if isFull {
            errorMessage = message
        } else if errorMessage == message {
            errorMessage = nil
        }
    }

    private func selectCustomFolder(_ url: URL) async {
        guard !isSyncing else { return }
        let bookmark: Data
        do {
            bookmark = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if isConfigured, canUseSync { await syncNow() }
        guard !isSyncing else { return }
        if selectedFolderURL != url {
            scheduledSyncTask?.cancel()
            resetCustomSyncState()
            pendingChanges = 0
            statusMessage = nil
            errorMessage = nil
        }
        selectedFolderURL = url
        mode = .cloudFolder
        defaults.set(mode.rawValue, forKey: Keys.mode)
        provider = CloudFolderSyncProvider.detect(folderURL: url)
        saveDefault(bookmark, forKey: Keys.folderBookmark, legacyKey: Keys.legacyFolderBookmark)
        updateChangePolling()
        await syncNow()
    }

    private func restoreSelectedFolder() {
        guard let data = migratedData(forKey: Keys.folderBookmark, legacyKey: Keys.legacyFolderBookmark) else { return }
        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            selectedFolderURL = url
            provider = CloudFolderSyncProvider.detect(folderURL: url)
            if isStale {
                let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
                saveDefault(bookmark, forKey: Keys.folderBookmark, legacyKey: Keys.legacyFolderBookmark)
            } else if defaults.object(forKey: Keys.folderBookmark) == nil {
                saveDefault(data, forKey: Keys.folderBookmark, legacyKey: Keys.legacyFolderBookmark)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func installLocalChangeObserver() {
        localChangeObserverId = syncStore.observeLocalChanges { [weak self] in
            self?.scheduleSyncAfterLocalChange()
        }
    }

    private func scheduleSyncAfterLocalChange() {
        // Installing received audio only records the local file name, which is not synced.
        guard !isInstallingSynchronizedAudio else { return }
        hasPendingLocalChanges = true
        guard isConfigured, canUseSync else { return }
        pendingChanges += 1
        if isSyncing {
            needsResync = true
            return
        }
        scheduledSyncTask?.cancel()
        scheduledSyncTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(2))
                try Task.checkCancellation()
                await self?.syncNow()
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    #if APPSTORE
    private func handleUbiquityIdentityChange() {
        objectWillChange.send()
        updateChangePolling()
        guard mode == .automaticICloud, automaticICloudAvailable else { return }
        errorMessage = nil
        Task { await syncNow() }
    }
    #endif

    /// Neither iCloud nor the app that fills a chosen folder tells when another device
    /// changed something, so TypeWhisper looks regularly while it runs.
    private func updateChangePolling() {
        stopChangePolling()
        switch mode {
        case .off: return
        case .automaticICloud: guard automaticICloudBridge.isAvailable else { return }
        case .cloudFolder: guard selectedFolderURL != nil else { return }
        }
        automaticPollTask = Task { [weak self, automaticPollInterval] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: automaticPollInterval)
                    try Task.checkCancellation()
                    guard let self else { return }
                    await self.automaticPollTick()
                } catch is CancellationError {
                    return
                } catch {
                    return
                }
            }
        }
    }

    /// Checks for remote changes; a full sync only runs when the package or local data changed.
    func automaticPollTick() async {
        guard isConfigured, canUseSync, !isSyncing else { return }
        await syncIfNeeded()
    }

    func handleApplicationDidBecomeActive() async {
        await syncIfNeeded()
    }

    /// Runs a full sync only when local edits are pending or the sync package changed since
    /// the last completed sync; otherwise only mirrors iCloud and lists the package.
    /// Returns false when the check found nothing to synchronize.
    @discardableResult
    func syncIfNeeded() async -> Bool {
        let syncMode = mode
        guard syncMode != .off else { return false }
        guard !isSyncing else {
            needsChangeCheck = true
            return true
        }
        guard !isCheckingForChanges else { return true }
        guard canUseSync,
              !hasPendingLocalChanges,
              let synchronizedPackage,
              synchronizedPackage.mode == syncMode,
              let folderURL = activeFolderURL(for: syncMode),
              synchronizedPackage.folderURL == folderURL else {
            await syncNow()
            return true
        }

        isCheckingForChanges = true
        defer { isCheckingForChanges = false }
        var iCloudStorageFull: Bool?
        if syncMode == .automaticICloud {
            do {
                iCloudStorageFull = try await automaticICloudBridge.synchronize().iCloudStorageFull
            } catch {
                // Let a full sync report the bridge failure, as the unconditional poll did.
                await syncNow()
                return true
            }
        }
        let accessed = syncMode == .cloudFolder && folderURL.startAccessingSecurityScopedResource()
        // Device files are rewritten in place by every sync of their device, so they are read
        // directly instead of being part of the fingerprint.
        let (fingerprint, packageDevices) = await Task.detached(priority: .utility) {
            (
                CloudFolderSyncEngine.packageFingerprint(folderURL: folderURL),
                CloudFolderSyncEngine.devices(folderURL: folderURL)
            )
        }.value
        if accessed {
            folderURL.stopAccessingSecurityScopedResource()
        }
        guard mode == syncMode else { return true }
        // Only after the mode check: deleting the sync folder meanwhile turns sync off and
        // clears the message, and the check's answer must not bring it back.
        if let iCloudStorageFull {
            showICloudStorageFull(iCloudStorageFull)
        }
        guard !isSyncing else {
            // A sync started meanwhile; compare again once it has recorded its package state.
            needsChangeCheck = true
            return true
        }
        guard !hasPendingLocalChanges,
              fingerprint != nil,
              fingerprint == self.synchronizedPackage?.fingerprint else {
            await syncNow()
            return true
        }
        // Speaker components held back at the last sync are released once every
        // recent device reads them: after an update, or when an old device has
        // not synced for long enough.
        let state = syncMode == .automaticICloud ? automaticState : customState
        let now = Date()
        let releasesSpeakerComponents = !CloudFolderSyncEngine.speakerComponentsCanBeWritten(
            devices: devices, ownDeviceId: state.deviceId, now: lastSyncDate ?? now
        ) && CloudFolderSyncEngine.speakerComponentsCanBeWritten(
            devices: packageDevices ?? devices, ownDeviceId: state.deviceId, now: now
        )
        if let packageDevices, packageDevices != devices {
            devices = packageDevices
            deviceCount = packageDevices.count
        }
        // Operations held back for a date ahead of this Mac's clock are released by that date.
        let releasesOperations = self.synchronizedPackage?.heldBackUntil.map { $0 <= now } == true
        if releasesSpeakerComponents || releasesOperations {
            await syncNow()
            return true
        }
        return false
    }

    private func stopChangePolling() {
        automaticPollTask?.cancel()
        automaticPollTask = nil
    }

    private func resetCustomSyncState() {
        synchronizedPackage = nil
        customState = CloudFolderSyncState()
        lastSyncDate = nil
        removeDefault(forKey: Keys.syncState, legacyKey: Keys.legacySyncState)
    }

    private func saveState(_ state: CloudFolderSyncState, key: String, legacyKey: String? = nil) {
        guard let data = try? Self.encoder.encode(state) else { return }
        defaults.set(data, forKey: key)
        if let legacyKey { defaults.removeObject(forKey: legacyKey) }
    }

    private func migratedData(forKey key: String, legacyKey: String) -> Data? {
        if let data = defaults.data(forKey: key) {
            return data
        }
        return defaults.data(forKey: legacyKey)
    }

    private func saveDefault(_ value: Any, forKey key: String, legacyKey: String) {
        defaults.set(value, forKey: key)
        defaults.removeObject(forKey: legacyKey)
    }

    private func removeDefault(forKey key: String, legacyKey: String) {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: legacyKey)
    }

    private static func loadState(from defaults: UserDefaults, key: String, legacyKey: String? = nil) -> CloudFolderSyncState {
        let data = defaults.data(forKey: key) ?? legacyKey.flatMap(defaults.data(forKey:))
        guard let data,
              let state = try? decoder.decode(CloudFolderSyncState.self, from: data) else {
            return CloudFolderSyncState()
        }
        return state
    }

    private func state(for mode: PremiumSyncMode) -> CloudFolderSyncState? {
        switch mode {
        case .off: nil
        case .automaticICloud: automaticState
        case .cloudFolder: customState
        }
    }

    private func setState(_ state: CloudFolderSyncState, for mode: PremiumSyncMode) {
        switch mode {
        case .off: return
        case .automaticICloud:
            automaticState = state
            saveState(state, key: Keys.automaticSyncState)
        case .cloudFolder:
            customState = state
            saveState(state, key: Keys.syncState, legacyKey: Keys.legacySyncState)
        }
    }

    private func activeFolderURL(for mode: PremiumSyncMode? = nil) -> URL? {
        switch mode ?? self.mode {
        case .off: return nil
        case .cloudFolder:
            guard let selectedFolderURL else {
                errorMessage = String(localized: "Choose a sync folder first.")
                return nil
            }
            return selectedFolderURL
        case .automaticICloud:
            guard let folderURL = automaticICloudBridge.localFolderURL else {
                errorMessage = PremiumICloudBridgeError.appGroupUnavailable.localizedDescription
                return nil
            }
            return folderURL
        }
    }

    func canRetrieveHistoryAudio(_ record: TranscriptionRecord) -> Bool {
        guard canUseSync, mode != .off,
              historySyncPreferences?.isEnabled == true,
              historySyncPreferences?.isAudioEnabled == true,
              let descriptor = historyService?.synchronizedAudioDescriptor(for: record),
              historySyncPreferences?.shouldReceiveSynchronizedAudio(createdAt: descriptor.createdAt) == true else {
            return false
        }
        return descriptor.isValid
    }

    /// Called only after explicit download consent. Uses the verified sync asset directly,
    /// so cancellation or a provider error does not install audio or modify the record.
    func retrieveHistoryAudio(_ record: TranscriptionRecord) async throws -> URL {
        guard canRetrieveHistoryAudio(record), let folder = activeFolderURL(),
              let descriptor = historyService?.synchronizedAudioDescriptor(for: record) else {
            throw HistoryRetranscriptionError.audioMissing
        }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let package = CloudFolderSyncEngine.packageURL(for: folder)
        let source = try await HistorySyncAssetStore.verifiedAssetURL(packageURL: package, descriptor: descriptor)
        try Task.checkCancellation()
        guard canRetrieveHistoryAudio(record) else { throw HistoryRetranscriptionError.audioMissing }
        let copy = UserDataLocations.temporaryItemURL("history-comparison-\(UUID().uuidString).wav")
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }

    func installPendingSynchronizedAudio(
        in folderURL: URL
    ) async -> [CloudFolderSyncDiagnostic] {
        guard let historySyncPreferences,
              historySyncPreferences.isEnabled,
              historySyncPreferences.isAudioEnabled,
              let historyService else {
            return []
        }
        let records: [TranscriptionRecord]
        do {
            records = try historyService.recordsWithSynchronizedAudio()
        } catch {
            // Reported as a transient failure so the package is not recorded as synchronized
            // while received audio may still be waiting to be installed.
            return [.init(kind: .audioTransferFailed, fileName: "history")]
        }
        let pending = records.compactMap { record -> (UUID, UserDataSyncHistoryAudioV1)? in
            guard historyService.audioFileURL(for: record) == nil,
                  let descriptor = historyService.synchronizedAudioDescriptor(for: record),
                  historySyncPreferences.shouldReceiveSynchronizedAudio(
                      createdAt: descriptor.createdAt
                  ) else {
                return nil
            }
            return (record.id, descriptor)
        }
        guard !pending.isEmpty else { return [] }

        let packageURL = CloudFolderSyncEngine.packageURL(for: folderURL)
        var diagnostics: [CloudFolderSyncDiagnostic] = []
        for (recordID, descriptor) in pending {
            do {
                let sourceURL = try await Task.detached(priority: .utility) {
                    try await HistorySyncAssetStore.verifiedAssetURL(
                        packageURL: packageURL,
                        descriptor: descriptor
                    )
                }.value
                // The install runs synchronously on the main actor, so only its own history
                // refresh is ignored by the local change observer.
                isInstallingSynchronizedAudio = true
                defer { isInstallingSynchronizedAudio = false }
                try historyService.installSynchronizedAudio(
                    recordID: recordID,
                    sourceURL: sourceURL
                )
            } catch {
                diagnostics.append(.init(
                    kind: .audioTransferFailed,
                    fileName: descriptor.relativeAssetPath
                ))
            }
        }
        return diagnostics
    }

    #if DEBUG
    func prepareScreenshotFixture(hasPremiumAccess: Bool) {
        scheduledSyncTask?.cancel()
        scheduledSyncTask = nil
        stopChangePolling()
        selectedFolderURL = nil
        mode = hasPremiumAccess ? .automaticICloud : .off
        provider = hasPremiumAccess ? .iCloudDrive : .custom
        lastSyncDate = hasPremiumAccess ? AppConstants.screenshotFixtureReferenceDate : nil
        pendingChanges = 0
        if AppConstants.screenshotState == "history" {
            deviceCount = 2
            devices = [
                CloudFolderSyncDeviceRecord(
                    deviceId: "screenshot-mac",
                    historyOriginDeviceID: historySyncPreferences?.deviceID
                        ?? "screenshot-mac-history",
                    platform: "macOS",
                    appVersion: "1.7.0",
                    updatedAt: AppConstants.screenshotFixtureReferenceDate,
                    name: "MacBook Pro"
                ),
                CloudFolderSyncDeviceRecord(
                    deviceId: "screenshot-iphone",
                    historyOriginDeviceID: "screenshot-iphone-history",
                    platform: "iOS",
                    appVersion: "1.1.0",
                    updatedAt: AppConstants.screenshotFixtureReferenceDate,
                    name: "iPhone 16 Pro"
                ),
            ]
        } else {
            deviceCount = hasPremiumAccess ? 2 : 0
            devices = []
        }
        isSyncing = false
        errorMessage = nil
        statusMessage = nil
    }
    #endif

    func deletePrivateSyncFolder() async {
        guard !isSyncing else { return }
        let deletedMode = mode
        guard let folderURL = activeFolderURL(for: deletedMode) else { return }
        // An error of an earlier sync no longer applies once the folder is deleted;
        // a deletion error below replaces it.
        errorMessage = nil
        scheduledSyncTask?.cancel()
        scheduledSyncTask = nil
        stopChangePolling()
        synchronizedPackage = nil
        mode = .off
        defaults.set(mode.rawValue, forKey: Keys.mode)
        pendingChanges = 0

        let accessed = deletedMode == .cloudFolder && folderURL.startAccessingSecurityScopedResource()
        defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }
        do {
            if deletedMode == .automaticICloud {
                try await automaticICloudBridge.deleteRemotePackage()
            }
            let packageURL = CloudFolderSyncEngine.packageURL(for: folderURL)
            if FileManager.default.fileExists(atPath: packageURL.path) { try FileManager.default.removeItem(at: packageURL) }
            setState(CloudFolderSyncState(), for: deletedMode)
            lastSyncDate = nil
            deviceCount = 0
            devices = []
            statusMessage = String(localized: "The private sync folder was deleted. Local data was kept.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Announces a background sync error once instead of on every failed retry, and
/// again when it comes back after a sync has succeeded or the user started one.
struct SyncErrorAnnouncementFilter {
    private var lastAnnounced: String?

    mutating func shouldAnnounce(_ message: String?) -> Bool {
        guard let message, message != lastAnnounced else { return false }
        lastAnnounced = message
        return true
    }

    mutating func reset() {
        lastAnnounced = nil
    }
}

struct CloudFolderSyncSettingsView: View {
    @ObservedObject var controller: CloudFolderSyncController
    @State private var confirmingSyncFolderDeletion = false
    @State private var showingSyncDevices = false
    @State private var confirmingHistorySync = false
    @State private var errorAnnouncementFilter = SyncErrorAnnouncementFilter()

    private var modePicker: some View {
        Picker(String(localized: "premium.window.sync.modePicker"), selection: Binding(
            get: { controller.mode },
            set: { mode in Task { await controller.setMode(mode) } }
        )) {
            ForEach(controller.availableModes) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PremiumSettingsDetailHeader(
                icon: "cloud",
                accent: .cyan,
                title: String(localized: "premium.hub.sync.title"),
                description: String(localized: "premium.window.sync.description"),
                status: statusText,
                statusColor: statusColor
            )

            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "premium.window.sync.modeTitle"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)

                    // Long mode names do not fit side by side in a narrow window.
                    ViewThatFits(in: .horizontal) {
                        modePicker.pickerStyle(.segmented)
                        modePicker.pickerStyle(.menu).fixedSize()
                    }
                    .labelsHidden()
                    .disabled(controller.isSyncing)
                    .accessibilityIdentifier("premium.sync.mode")

                    Toggle(
                        String(localized: "Sync History & Inbox"),
                        isOn: Binding(
                            get: { controller.historySyncPreferences?.isEnabled == true },
                            set: { enabled in
                                if enabled {
                                    confirmingHistorySync = true
                                } else {
                                    Task { await controller.setHistorySyncEnabled(false) }
                                }
                            }
                        )
                    )
                    .disabled(controller.mode == .off || controller.isSyncing)
                    .accessibilityIdentifier("premium.sync.history")

                    if controller.historySyncPreferences?.isEnabled == true {
                        Toggle(
                            String(localized: "Sync Audio for New Entries"),
                            isOn: Binding(
                                get: { controller.historySyncPreferences?.isAudioEnabled == true },
                                set: { controller.setHistoryAudioSyncEnabled($0) }
                            )
                        )
                        .disabled(controller.mode == .off || controller.isSyncing)
                        .accessibilityIdentifier("premium.sync.historyAudio")
                    }

                    Text(String(localized: "premium.window.sync.modeHelp"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "premium.window.sync.statusTitle"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)

                    statusRow(title: String(localized: "premium.window.sync.provider"), value: controller.provider.displayName, systemImage: "cloud")
                    statusRow(title: String(localized: "premium.window.sync.folder"), value: controller.selectedFolderDisplayName, systemImage: "folder")
                    statusRow(title: String(localized: "premium.window.sync.lastSync"), value: lastSyncText, systemImage: "clock")
                    statusRow(title: String(localized: "premium.window.sync.pending"), value: "\(controller.pendingChanges)", systemImage: "arrow.triangle.2.circlepath")
                    Button {
                        showingSyncDevices = true
                    } label: {
                        HStack(spacing: 0) {
                            statusRow(title: String(localized: "premium.window.sync.devices"), value: "\(controller.deviceCount)", systemImage: "laptopcomputer.and.iphone")
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.leading, 6)
                                .accessibilityHidden(true)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "premium.window.sync.devices"))
                    .accessibilityValue(controller.deviceCount.formatted())
                    .accessibilityIdentifier("premium.sync.devices")
                }
            }

            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "premium.window.sync.actionsTitle"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)

                    HStack(spacing: 8) {
                        // Choosing a folder switches to Cloud Folder; in the other modes the
                        // folder actions would change the mode behind the user's back.
                        if controller.mode == .cloudFolder {
                            Button {
                                controller.chooseFolder()
                            } label: {
                                Label(String(localized: "premium.window.sync.chooseFolder"), systemImage: "folder.badge.plus")
                            }
                            .disabled(!controller.canUseSync || controller.isSyncing)
                            .accessibilityIdentifier("premium.sync.chooseFolder")
                        }

                        Button {
                            errorAnnouncementFilter.reset()
                            Task {
                                await controller.syncNow()
                                announceStatus()
                            }
                        } label: {
                            if controller.isSyncing {
                                Label(String(localized: "premium.window.sync.syncing"), systemImage: "arrow.triangle.2.circlepath")
                            } else {
                                Label(String(localized: "premium.window.sync.syncNow"), systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .disabled(!controller.canUseSync || !controller.isConfigured || controller.isSyncing)
                        .accessibilityIdentifier("premium.sync.syncNow")

                        if controller.mode == .cloudFolder {
                            Button {
                                controller.clearFolder()
                            } label: {
                                Label(String(localized: "premium.window.sync.clear"), systemImage: "xmark.circle")
                            }
                            .disabled(controller.selectedFolderURL == nil || controller.isSyncing)
                            .accessibilityIdentifier("premium.sync.clearFolder")
                        }
                    }
                }
            }

            SettingsCard(accent: .red) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "premium.window.sync.deleteTitle"))
                            .font(.callout.weight(.semibold))
                        Text(String(localized: "premium.window.sync.deleteHelp"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 12)

                    Button(role: .destructive) {
                        confirmingSyncFolderDeletion = true
                    } label: {
                        Label(String(localized: "premium.window.sync.deleteData"), systemImage: "trash")
                    }
                    .disabled(!controller.isConfigured || controller.isSyncing)
                    .accessibilityIdentifier("premium.sync.deleteData")
                }
            }

            if let status = controller.statusMessage {
                Label(status, systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }

            if let error = controller.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        // Results and errors only appear in the labels above, so VoiceOver
        // users hear them. A repeated background error is announced once,
        // until a sync succeeds again.
        .onChange(of: controller.errorMessage) { _, message in
            guard errorAnnouncementFilter.shouldAnnounce(message), let message else { return }
            ServiceContainer.shared.accessibilityAnnouncementService.announceError(message)
        }
        .onChange(of: controller.lastSyncDate) { _, date in
            if date != nil { errorAnnouncementFilter.reset() }
        }
        .sheet(isPresented: $showingSyncDevices) {
            PremiumSyncDevicesView(controller: controller)
        }
        .confirmationDialog(
            String(localized: "premium.window.sync.deleteConfirmationTitle"),
            isPresented: $confirmingSyncFolderDeletion
        ) {
            Button(String(localized: "premium.window.sync.deleteConfirmationAction"), role: .destructive) {
                errorAnnouncementFilter.reset()
                Task {
                    await controller.deletePrivateSyncFolder()
                    announceStatus()
                }
            }
            Button(String(localized: "premium.common.cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "premium.window.sync.deleteConfirmationMessage"))
        }
        .confirmationDialog(
            String(localized: "Sync History & Inbox?"),
            isPresented: $confirmingHistorySync
        ) {
            Button(String(localized: "Enable History Sync")) {
                Task { await controller.setHistorySyncEnabled(true) }
            }
            Button(String(localized: "premium.common.cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Existing transcription text and metadata will be added to your private sync folder. Audio is synchronized only for new entries created after you enable this feature."))
        }
    }

    private func statusRow(title: String, value: String, systemImage: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .leading)
            Text(value)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        // "Last Sync, Oct 20, 2026" as one element.
        .accessibilityElement(children: .combine)
    }

    /// Announces the result of an action the user started; errors are
    /// announced when they appear.
    private func announceStatus() {
        guard controller.errorMessage == nil, let status = controller.statusMessage else { return }
        ServiceContainer.shared.accessibilityAnnouncementService.announce(status)
    }

    private var lastSyncText: String {
        guard let date = controller.lastSyncDate else {
            return String(localized: "premium.window.sync.never")
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private var statusText: String {
        if controller.isSyncing {
            return String(localized: "premium.window.sync.syncing")
        }
        return controller.mode.displayName
    }

    private var statusColor: Color {
        if controller.isSyncing {
            return .blue
        }
        return controller.mode == .off ? .secondary : .green
    }
}

/// The devices that sync through the private folder, as on iOS: a list, and
/// for each device its details and a way to remove it from the list.
private struct PremiumSyncDevicesView: View {
    @ObservedObject var controller: CloudFolderSyncController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if controller.devices.isEmpty {
                    ContentUnavailableView(
                        String(localized: "No Synced Devices"),
                        systemImage: "laptopcomputer.and.iphone",
                        description: Text(String(localized: "Devices appear here after their first successful sync."))
                    )
                } else {
                    Section {
                        ForEach(controller.devices, id: \.deviceId) { device in
                            NavigationLink {
                                PremiumSyncDeviceDetailView(controller: controller, device: device)
                            } label: {
                                PremiumSyncDeviceRow(device: device, isCurrent: controller.isCurrentDevice(device))
                            }
                        }
                    } footer: {
                        Text(String(localized: "Removing a device only removes it from this list. Synced entries stay available, and the device appears again if it syncs later."))
                    }
                }
            }
            .navigationTitle(String(localized: "premium.window.sync.devices"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 360)
        .accessibilityIdentifier("premium.sync.devices.sheet")
    }
}

private struct PremiumSyncDeviceRow: View {
    let device: CloudFolderSyncDeviceRecord
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: device.platformSymbol)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
                .accessibilityLabel(device.platformDisplayName)
                .accessibilityHidden(device.displayName == device.platformDisplayName)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(device.displayName)
                    if isCurrent {
                        Text(String(localized: "This Device"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Text(device.updatedAt, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct PremiumSyncDeviceDetailView: View {
    @ObservedObject var controller: CloudFolderSyncController
    let device: CloudFolderSyncDeviceRecord
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingRemoval = false

    var body: some View {
        Form {
            Section {
                LabeledContent(String(localized: "Platform"), value: device.platformDisplayName)
                LabeledContent(String(localized: "App Version"), value: device.appVersion)
                LabeledContent(
                    String(localized: "premium.window.sync.lastSync"),
                    value: device.updatedAt.formatted(date: .abbreviated, time: .shortened)
                )
                LabeledContent(String(localized: "Device ID"), value: device.shortIdentifier)
            }

            if controller.isCurrentDevice(device) {
                Section {
                    Label(String(localized: "This is the current device."), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    Button(String(localized: "Remove Device"), role: .destructive) {
                        confirmingRemoval = true
                    }
                    // With sync off the list still shows the last known devices, but
                    // there is no folder to remove them from.
                    .disabled(controller.isSyncing || controller.mode == .off)
                } footer: {
                    Text(String(localized: "This keeps all synchronized entries. If the device syncs again, it will reappear in the list."))
                }
            }

            if let errorMessage = controller.errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(device.displayName)
        .confirmationDialog(
            String(localized: "Remove this device from the sync list?"),
            isPresented: $confirmingRemoval,
            titleVisibility: .visible
        ) {
            Button(String(localized: "Remove Device"), role: .destructive) {
                Task {
                    await controller.removeDevice(device)
                    if controller.errorMessage == nil {
                        dismiss()
                    }
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Synchronized entries remain in your private sync folder. The device will reappear if it syncs again."))
        }
        .accessibilityIdentifier("premium.sync.device.detail")
    }
}

private extension CloudFolderSyncDeviceRecord {
    var displayName: String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        return platformDisplayName
    }

    var platformDisplayName: String {
        switch platform.lowercased() {
        case "ios", "ipados": String(localized: "iPhone or iPad")
        case "macos": "Mac"
        default: platform
        }
    }

    var platformSymbol: String {
        switch platform.lowercased() {
        case "ios", "ipados": "iphone"
        case "macos": "macbook"
        default: "laptopcomputer.and.iphone"
        }
    }

    var shortIdentifier: String {
        String(deviceId.prefix(8)).uppercased()
    }
}
