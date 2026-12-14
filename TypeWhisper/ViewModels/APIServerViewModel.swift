import Foundation
import Combine
import Security
import os

private let apiServerLogger = Logger(subsystem: AppConstants.loggerSubsystem, category: "APIServer")

@MainActor
final class APIServerViewModel: ObservableObject {
    nonisolated(unsafe) static var _shared: APIServerViewModel?
    static var shared: APIServerViewModel {
        guard let instance = _shared else {
            fatalError("APIServerViewModel not initialized")
        }
        return instance
    }

    @Published var isRunning = false
    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: UserDefaultsKeys.apiServerEnabled) }
    }
    @Published var port: UInt16 {
        didSet { defaults.set(Int(port), forKey: UserDefaultsKeys.apiServerPort) }
    }
    /// True until the user dismisses the note that the server no longer
    /// runs without a token. Only set for people who ran it without one.
    @Published private(set) var showsTokenRequirementNotice: Bool
    @Published var errorMessage: String?

    private let httpServer: HTTPServer
    private let apiAuthenticator: LocalAPIAuthenticator
    private let defaults: UserDefaults
    private let discoveryDirectory: URL
    private var startTask: Task<Void, Never>?
    /// The port the discovery files name while the server runs.
    private var runningPort: UInt16?

    init(
        httpServer: HTTPServer,
        apiAuthenticator: LocalAPIAuthenticator,
        defaults: UserDefaults = .standard,
        discoveryDirectory: URL = AppConstants.appSupportDirectory
    ) {
        self.httpServer = httpServer
        self.apiAuthenticator = apiAuthenticator
        self.defaults = defaults
        self.discoveryDirectory = discoveryDirectory
        self.isEnabled = defaults.bool(forKey: UserDefaultsKeys.apiServerEnabled)
        let savedPort = defaults.integer(forKey: UserDefaultsKeys.apiServerPort)
        self.port = savedPort > 0 ? UInt16(savedPort) : 8978
        LocalAPIAuthenticator.retireTokenlessMode(defaults)
        self.showsTokenRequirementNotice = defaults.bool(forKey: UserDefaultsKeys.apiServerTokenRequirementNoticePending)

        httpServer.onUnexpectedStop = { [weak self] in
            DispatchQueue.main.async {
                // Not if the server was started again in the meantime.
                guard let self, !httpServer.isListening else { return }
                self.isRunning = false
                self.runningPort = nil
                self.errorMessage = "Server stopped unexpectedly"
                self.removeDiscoveryFiles()
            }
        }
    }

    /// The discovery files tell local tools where to send the token, so they
    /// only exist while this server holds the port: files from an earlier
    /// run are removed first, and new ones are written once the server
    /// listens. If it cannot start, there are none.
    func startServer() {
        startTask?.cancel()
        errorMessage = nil
        removeDiscoveryFiles()
        let selectedPort = port
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await apiAuthenticator.loadOrCreateToken()
                try Task.checkCancellation()
                try await httpServer.start(port: selectedPort)
                // A cancelled start leaves the server alone: whoever
                // cancelled it has stopped or restarted it already.
                try Task.checkCancellation()
                do {
                    try publishDiscoveryFiles(port: selectedPort)
                } catch {
                    // Part of the files may be written, the token included.
                    httpServer.stop()
                    removeDiscoveryFiles()
                    throw error
                }
                runningPort = selectedPort
                isRunning = true
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
                isRunning = false
            }
        }
    }

    var currentAPIToken: String? {
        apiAuthenticator.currentToken()
    }

    func dismissTokenRequirementNotice() {
        showsTokenRequirementNotice = false
        defaults.removeObject(forKey: UserDefaultsKeys.apiServerTokenRequirementNoticePending)
    }

    /// Replaces the token. Tools that read the discovery file pick up the
    /// new one; a token copied elsewhere stops working.
    func renewToken() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await apiAuthenticator.replaceToken()
            } catch {
                errorMessage = error.localizedDescription
                return
            }
            objectWillChange.send()
            // A server that is still starting writes the files itself.
            guard isRunning, let runningPort else { return }
            do {
                try publishDiscoveryFiles(port: runningPort)
            } catch {
                // The files would keep the token that no longer works.
                stopServer()
                errorMessage = error.localizedDescription
            }
        }
    }

    func stopServer() {
        startTask?.cancel()
        startTask = nil
        httpServer.stop()
        isRunning = false
        runningPort = nil
        errorMessage = nil
        removeDiscoveryFiles()
    }

    /// Used before deleting all data: also aborts requests that were already
    /// accepted, so none of them writes an upload afterwards.
    func stopServerAndCancelActiveRequests() {
        stopServer()
        httpServer.stopAndCancelActiveRequests()
    }

    func restartIfNeeded() {
        if isEnabled {
            stopServer()
            startServer()
        }
    }

    // MARK: - Discovery Files

    private var portFileURL: URL {
        discoveryDirectory.appendingPathComponent("api-port")
    }

    private var discoveryFileURL: URL {
        discoveryDirectory.appendingPathComponent("api-discovery.json")
    }

    /// Writes the files with the token the server accepts at this moment.
    /// It is read here, with nothing awaited before the write, so a start
    /// and a renewal that overlap cannot leave an older token behind.
    private func publishDiscoveryFiles(port: UInt16) throws {
        guard let apiToken = apiAuthenticator.currentToken() else {
            throw CocoaError(.fileWriteUnknown)
        }
        try writeDiscoveryFiles(apiToken: apiToken, port: port)
    }

    private func writeDiscoveryFiles(apiToken: String, port: UInt16) throws {
        try FileManager.default.createDirectory(at: discoveryDirectory, withIntermediateDirectories: true)

        let document = APIDiscoveryDocument(port: port, token: apiToken)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        try data.write(to: discoveryFileURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: discoveryFileURL.path)

        try String(port).write(to: portFileURL, atomically: true, encoding: .utf8)

        // The Safari extension works without it, after the user pastes the token.
        do {
            if let connectionURL = Self.safariExtensionConnectionURL {
                try SafariExtensionConnection(port: Int(port), token: apiToken).write(to: connectionURL)
            }
        } catch {
            apiServerLogger.error("Could not share the API connection with the Safari extension: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func removeDiscoveryFiles() {
        try? FileManager.default.removeItem(at: portFileURL)
        try? FileManager.default.removeItem(at: discoveryFileURL)
        if let connectionURL = Self.safariExtensionConnectionURL {
            try? FileManager.default.removeItem(at: connectionURL)
        }
    }

    /// Where the Safari extension's handler reads the port and token. Tests and screenshot
    /// runs use the development app's bundle identifier and must not replace its connection.
    private static var safariExtensionConnectionURL: URL? {
        guard !AppConstants.isRunningTests,
              !AppConstants.isScreenshotAutomation,
              let bundleIdentifier = Bundle.main.bundleIdentifier,
              let container = SafariExtensionConnection.containerURL() else {
            return nil
        }
        return SafariExtensionConnection.fileURL(hostBundleIdentifier: bundleIdentifier, in: container)
    }
}

private struct APIDiscoveryDocument: Encodable {
    let version = 1
    let port: UInt16
    let token: String
}

final class LocalAPIAuthenticator: @unchecked Sendable {
    private static let keychainService = "local-api-token"
    private static let tokenByteCount = 32

    private let token: OSAllocatedUnfairLock<String?>
    private let tokenLoader: @Sendable () -> String?
    private let tokenSaver: @Sendable (String) throws -> Void

    init(
        initialToken: String? = nil,
        tokenLoader: @escaping @Sendable () -> String? = {
            KeychainService.load(service: LocalAPIAuthenticator.keychainService)
        },
        tokenSaver: @escaping @Sendable (String) throws -> Void = {
            // In place: a renewal that cannot be stored keeps the token in use.
            try KeychainService.saveInPlace(key: $0, service: LocalAPIAuthenticator.keychainService)
        }
    ) {
        token = OSAllocatedUnfairLock<String?>(initialState: initialToken)
        self.tokenLoader = tokenLoader
        self.tokenSaver = tokenSaver
    }

    /// Earlier versions could run the server without a token: when it was
    /// already on before the token existed, or when the user turned the
    /// requirement off. The token is now always required. Whoever ran
    /// without one gets a note in settings, once, because their own scripts
    /// have to send it from now on.
    static func retireTokenlessMode(_ defaults: UserDefaults = .standard) {
        let stored = defaults.object(forKey: UserDefaultsKeys.apiServerRequiresAuthentication) as? Bool
        guard stored != true else { return }
        // Without a stored choice, the old default was "no token" for a
        // server that was already on.
        if stored == false || defaults.bool(forKey: UserDefaultsKeys.apiServerEnabled) {
            defaults.set(true, forKey: UserDefaultsKeys.apiServerTokenRequirementNoticePending)
        }
        // Kept at true, so an older version started later requires the token too.
        defaults.set(true, forKey: UserDefaultsKeys.apiServerRequiresAuthentication)
    }

    func currentToken() -> String? {
        token.withLock { $0 }
    }

    func authenticationRequirement() -> APIAuthenticationRequirement {
        .required(token: currentToken())
    }

    func loadOrCreateToken() async throws -> String {
        try await Task.detached { [token, tokenLoader, tokenSaver] in
            try token.withLock { cachedToken in
                if let cachedToken, !cachedToken.isEmpty {
                    return cachedToken
                }

                if let storedToken = tokenLoader(), !storedToken.isEmpty {
                    cachedToken = storedToken
                    return storedToken
                }

                let newToken = try Self.makeToken()
                try tokenSaver(newToken)
                cachedToken = newToken
                return newToken
            }
        }.value
    }

    /// Creates and stores a new token; the previous one stops working.
    func replaceToken() async throws -> String {
        try await Task.detached { [token, tokenSaver] in
            try token.withLock { cachedToken in
                let newToken = try Self.makeToken()
                try tokenSaver(newToken)
                cachedToken = newToken
                return newToken
            }
        }.value
    }

    private static func makeToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: tokenByteCount)
        let status = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, tokenByteCount, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw LocalAPIAuthenticatorError.randomGenerationFailed(status)
        }

        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private enum LocalAPIAuthenticatorError: LocalizedError {
    case randomGenerationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .randomGenerationFailed(let status):
            return "Failed to create API token (status: \(status))"
        }
    }
}
