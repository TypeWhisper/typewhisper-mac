import AppKit
import AVFoundation
#if !APPSTORE
import CryptoKit
#endif
import Foundation
#if !APPSTORE
import Network
#endif
import SwiftUI
import TypeWhisperPluginSDK
import os

// Keep this policy plugin-local because the SDK network guard was added after TypeWhisper 1.6.0.
enum OpenAINetworkAccessPolicy {
    static func ensureAccessIsAllowed(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) throws {
        guard !arguments.contains("--store-screenshots") else {
            throw URLError(.notConnectedToInternet)
        }
    }
}

// MARK: - OAuth Helpers

private enum OpenAIAuthMode: String, Codable, CaseIterable, Hashable, Sendable {
    case apiKey = "api-key"
    case chatGPT = "chatgpt"
}

enum OpenAIReasoningEffort: String, Codable, CaseIterable, Hashable, Sendable {
    case none
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    var localizedKey: String {
        switch self {
        case .none:
            return "None"
        case .minimal:
            return "Minimal"
        case .low:
            return "Low"
        case .medium:
            return "Medium"
        case .high:
            return "High"
        case .xhigh:
            return "X High"
        case .max:
            return "Maximum"
        }
    }

    /// The level's name for the host's effort pickers.
    var localizedName: String {
        String(localized: String.LocalizationValue(localizedKey), bundle: OpenAIPlugin.localizationBundle)
    }
}

enum OpenAIPluginError: LocalizedError {
    case invalidURL(String)
    case invalidResponse
    case apiError(String)
    case playbackUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            "Invalid URL: \(url)"
        case .invalidResponse:
            "Invalid API response."
        case .apiError(let message):
            "API error: \(message)"
        case .playbackUnavailable(let message):
            "Playback unavailable: \(message)"
        }
    }
}

// ChatGPT login is not part of the App Store edition: it needs a localhost
// callback listener and the Codex OAuth client. Only API keys are supported there.
#if !APPSTORE
private enum OpenAIOAuthConfig {
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let issuer = "https://auth.openai.com"
    static let codexAPIEndpoint = "https://chatgpt.com/backend-api/codex/responses"
    static let codexModelsEndpoint = "https://chatgpt.com/backend-api/codex/models"
    static let callbackHost = "localhost"
    static let callbackPort: UInt16 = 1455
    static let callbackPath = "/auth/callback"
    static let authorizeOriginator = "opencode"

    static var redirectURI: String {
        "http://\(callbackHost):\(callbackPort)\(callbackPath)"
    }
}

enum OpenAIOAuthError: LocalizedError {
    case callbackPortUnavailable
    case invalidCallback
    case missingAuthorizationCode
    case invalidState
    case timedOut
    case exchangeFailed(Int)
    case refreshFailed(Int)
    case missingCredentials
    case codexAuthMissing
    case responseParsingFailed

    var errorDescription: String? {
        switch self {
        case .callbackPortUnavailable:
            "Could not start the local OAuth callback server."
        case .invalidCallback:
            "The OAuth callback was invalid."
        case .missingAuthorizationCode:
            "The OAuth callback did not include an authorization code."
        case .invalidState:
            "The OAuth callback state did not match."
        case .timedOut:
            "The ChatGPT login was not completed in time. Please try again."
        case .exchangeFailed(let status):
            "OpenAI token exchange failed with status \(status)."
        case .refreshFailed(let status):
            "OpenAI token refresh failed with status \(status)."
        case .missingCredentials:
            "ChatGPT login is not configured."
        case .codexAuthMissing:
            "No Codex login was found on this Mac."
        case .responseParsingFailed:
            "The ChatGPT response could not be parsed."
        }
    }
}

private struct OpenAIPKCECodes: Sendable {
    let verifier: String
    let challenge: String
}

private struct OpenAIOAuthTokenResponse: Decodable, Sendable {
    let id_token: String?
    let access_token: String
    let refresh_token: String
    let expires_in: Int?
}

private struct OpenAIDeviceClaims: Decodable, Sendable {
    struct AuthInfo: Decodable, Sendable {
        let chatgpt_account_id: String?
        let chatgpt_plan_type: String?
    }

    let chatgpt_account_id: String?
    let chatgpt_plan_type: String?
    let organizations: [Organization]?
    let exp: TimeInterval?
    let authInfo: AuthInfo?

    struct Organization: Decodable, Sendable {
        let id: String
    }

    enum CodingKeys: String, CodingKey {
        case chatgpt_account_id
        case chatgpt_plan_type
        case organizations
        case exp
        case authInfo = "https://api.openai.com/auth"
    }
}

private struct OpenAIOAuthMetadata: Sendable {
    let accountID: String?
    let planType: String?
    let expiresAt: Date?
}

/// Receives the browser's redirect at the end of a ChatGPT login.
///
/// Only this Mac can reach the port, but every web page open in its browser can still send requests
/// to it. A request without this login's `state` is therefore answered and otherwise ignored: only
/// OpenAI's redirect ends the login.
final class OpenAILoopbackOAuthServer: @unchecked Sendable {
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
    private var codeContinuation: CheckedContinuation<String, Error>?
    private var stopContinuations: [CheckedContinuation<Void, Never>] = []
    private var result: Result<String, Error>?

    init(expectedState: String, limits: Limits = Limits()) {
        self.expectedState = expectedState
        self.limits = limits
    }

    /// Listens on 127.0.0.1 and returns the port once it is bound. Throws if the port is taken.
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

    func waitForCode() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let result = self.result {
                        continuation.resume(with: result)
                    } else {
                        self.codeContinuation = continuation
                    }
                }
            }
        } onCancel: {
            queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    /// Ends the login if it still waits, and returns once the port is free again.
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
                self?.finish(.failure(OpenAIOAuthError.timedOut))
            }
        case .failed, .waiting:
            startContinuation?.resume(throwing: OpenAIOAuthError.callbackPortUnavailable)
            startContinuation = nil
            finish(.failure(OpenAIOAuthError.callbackPortUnavailable))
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

    private func finish(_ result: Result<String, Error>) {
        guard self.result == nil else { return }
        self.result = result
        listener?.cancel()
        codeContinuation?.resume(with: result)
        codeContinuation = nil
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
              let components = URLComponents(string: "http://localhost\(parts[1])"),
              components.path == OpenAIOAuthConfig.callbackPath else {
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
            send(
                status: "400 Bad Request",
                html: Self.errorHTML(OpenAIOAuthError.invalidState.localizedDescription),
                on: connection
            )
            return
        }

        let result: Result<String, Error> = if parameter("error") != nil {
            .failure(OpenAIOAuthError.invalidCallback)
        } else if let code = parameter("code") {
            .success(code)
        } else {
            .failure(OpenAIOAuthError.missingAuthorizationCode)
        }
        send(status: "200 OK", html: Self.responseHTML(for: result), on: connection)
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

    private static func responseHTML(for result: Result<String, Error>) -> String {
        switch result {
        case .success:
            return successHTML
        case .failure(let error):
            return errorHTML(error.localizedDescription)
        }
    }

    private static let successHTML = """
    <!doctype html>
    <html>
      <head>
        <meta charset="utf-8">
        <title>TypeWhisper Login</title>
        <style>
          body {
            font-family: -apple-system, BlinkMacSystemFont, sans-serif;
            margin: 0;
            min-height: 100vh;
            display: grid;
            place-items: center;
            background: #121212;
            color: #f5f5f5;
          }
          .card {
            max-width: 420px;
            padding: 28px;
            border-radius: 18px;
            background: #1d1d1d;
            box-shadow: 0 18px 50px rgba(0, 0, 0, 0.35);
          }
          h1 { margin: 0 0 12px; font-size: 24px; }
          p { margin: 0; color: #c7c7c7; line-height: 1.5; }
        </style>
      </head>
      <body>
        <div class="card">
          <h1>Login abgeschlossen</h1>
          <p>Sie können dieses Fenster schließen und zu TypeWhisper zurückkehren.</p>
        </div>
        <script>setTimeout(() => window.close(), 1800)</script>
      </body>
    </html>
    """

    private static func errorHTML(_ message: String) -> String {
        """
        <!doctype html>
        <html>
          <head>
            <meta charset="utf-8">
            <title>TypeWhisper Login</title>
            <style>
              body {
                font-family: -apple-system, BlinkMacSystemFont, sans-serif;
                margin: 0;
                min-height: 100vh;
                display: grid;
                place-items: center;
                background: #121212;
                color: #f5f5f5;
              }
              .card {
                max-width: 460px;
                padding: 28px;
                border-radius: 18px;
                background: #1d1d1d;
                box-shadow: 0 18px 50px rgba(0, 0, 0, 0.35);
              }
              h1 { margin: 0 0 12px; font-size: 24px; color: #ff8a72; }
              p { margin: 0; color: #c7c7c7; line-height: 1.5; }
            </style>
          </head>
          <body>
            <div class="card">
              <h1>Login fehlgeschlagen</h1>
              <p>\(message)</p>
            </div>
          </body>
        </html>
        """
    }
}

private func generatePKCECodes() -> OpenAIPKCECodes {
    let verifier = randomOAuthString(length: 64)
    let challengeData = Data(SHA256.hash(data: Data(verifier.utf8)))
    return OpenAIPKCECodes(verifier: verifier, challenge: challengeData.base64URLEncodedString())
}

private func randomOAuthString(length: Int) -> String {
    let charset = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return String((0..<length).map { _ in charset.randomElement()! })
}

private func randomState() -> String {
    Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64URLEncodedString()
}

private func buildOAuthAuthorizeURL(state: String, pkce: OpenAIPKCECodes) -> URL {
    var components = URLComponents(string: "\(OpenAIOAuthConfig.issuer)/oauth/authorize")!
    components.queryItems = [
        URLQueryItem(name: "response_type", value: "code"),
        URLQueryItem(name: "client_id", value: OpenAIOAuthConfig.clientID),
        URLQueryItem(name: "redirect_uri", value: OpenAIOAuthConfig.redirectURI),
        URLQueryItem(name: "scope", value: "openid profile email offline_access"),
        URLQueryItem(name: "code_challenge", value: pkce.challenge),
        URLQueryItem(name: "code_challenge_method", value: "S256"),
        URLQueryItem(name: "id_token_add_organizations", value: "true"),
        URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
        URLQueryItem(name: "state", value: state),
        URLQueryItem(name: "originator", value: OpenAIOAuthConfig.authorizeOriginator),
    ]
    return components.url!
}

private func exchangeAuthorizationCode(_ code: String, pkce: OpenAIPKCECodes) async throws -> OpenAIOAuthTokenResponse {
    let url = URL(string: "\(OpenAIOAuthConfig.issuer)/oauth/token")!
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = URLSearchParams([
        "grant_type": "authorization_code",
        "code": code,
        "redirect_uri": OpenAIOAuthConfig.redirectURI,
        "client_id": OpenAIOAuthConfig.clientID,
        "code_verifier": pkce.verifier,
    ]).data

    let (data, response) = try await PluginHTTPClient.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse else {
        throw PluginChatError.networkError("Invalid OAuth response")
    }
    guard httpResponse.statusCode == 200 else {
        throw OpenAIOAuthError.exchangeFailed(httpResponse.statusCode)
    }
    return try JSONDecoder().decode(OpenAIOAuthTokenResponse.self, from: data)
}

private func refreshOAuthToken(_ refreshToken: String) async throws -> OpenAIOAuthTokenResponse {
    let url = URL(string: "\(OpenAIOAuthConfig.issuer)/oauth/token")!
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.httpBody = URLSearchParams([
        "grant_type": "refresh_token",
        "refresh_token": refreshToken,
        "client_id": OpenAIOAuthConfig.clientID,
    ]).data

    let (data, response) = try await PluginHTTPClient.data(for: request)
    guard let httpResponse = response as? HTTPURLResponse else {
        throw PluginChatError.networkError("Invalid OAuth refresh response")
    }
    guard httpResponse.statusCode == 200 else {
        throw OpenAIOAuthError.refreshFailed(httpResponse.statusCode)
    }
    return try JSONDecoder().decode(OpenAIOAuthTokenResponse.self, from: data)
}

private func parseJWTClaims(token: String) -> OpenAIDeviceClaims? {
    let parts = token.split(separator: ".")
    guard parts.count == 3 else { return nil }
    guard let data = Data(base64URLString: String(parts[1])) else { return nil }
    return try? JSONDecoder().decode(OpenAIDeviceClaims.self, from: data)
}

private func extractOAuthMetadata(from tokens: OpenAIOAuthTokenResponse) -> OpenAIOAuthMetadata {
    let idClaims = tokens.id_token.flatMap(parseJWTClaims(token:))
    let accessClaims = parseJWTClaims(token: tokens.access_token)
    let chosenClaims = idClaims ?? accessClaims

    let accountID = chosenClaims?.chatgpt_account_id
        ?? chosenClaims?.authInfo?.chatgpt_account_id
        ?? chosenClaims?.organizations?.first?.id
    let planType = chosenClaims?.chatgpt_plan_type ?? chosenClaims?.authInfo?.chatgpt_plan_type
    let expiresAt = accessClaims?.exp.map(Date.init(timeIntervalSince1970:))

    return OpenAIOAuthMetadata(accountID: accountID, planType: planType, expiresAt: expiresAt)
}
#endif

// MARK: - Responses API

struct OpenAIResponsesClient: Sendable {
    /// How long a prompt waits for OpenAI's reply before the caller falls back.
    static let requestTimeout: TimeInterval = 120

    private let apiKey: String

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func process(
        systemPrompt: String,
        userText: String,
        model: String,
        reasoningEffort: String?,
        temperature: Double?
    ) async throws -> String {
        guard let url = URL(string: "https://api.openai.com/v1/responses") else {
            throw OpenAIPluginError.invalidURL("https://api.openai.com/v1/responses")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = Self.requestTimeout
        request.httpBody = try JSONSerialization.data(
            withJSONObject: Self.requestBody(
                model: model,
                systemPrompt: systemPrompt,
                userText: userText,
                reasoningEffort: reasoningEffort,
                temperature: temperature
            )
        )

        // A dictation waits on this reply and falls back to the next LLM provider
        // or to its raw text, so the first timeout ends the attempt (#1769).
        let (data, response) = try await Self.data(
            for: request,
            endingAfter: .seconds(Self.requestTimeout + 2)
        )
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginChatError.networkError("Invalid response")
        }

        switch httpResponse.statusCode {
        case 200:
            // Reported before parsing: a reply without text still used the tokens.
            PluginLLMUsageReporting.report(.openAICompatible(from: data))
            return try Self.parseResponse(data)
        case 401:
            throw PluginChatError.invalidApiKey
        case 429:
            throw PluginChatError.rateLimitOrQuota(from: data)
        default:
            throw PluginChatError.apiError(Self.errorMessage(from: data, statusCode: httpResponse.statusCode))
        }
    }

    static func requestBody(
        model: String,
        systemPrompt: String,
        userText: String,
        reasoningEffort: String?,
        temperature: Double? = nil
    ) -> [String: Any] {
        let instructions = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "You are a helpful assistant."
            : systemPrompt

        var body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": userText,
                        ],
                    ],
                ],
            ],
            "store": false,
        ]

        if let reasoningEffort, !reasoningEffort.isEmpty {
            body["reasoning"] = ["effort": reasoningEffort]
        }
        if let temperature {
            body["temperature"] = temperature
        }

        return body
    }

    /// `PluginHTTPClient` sends a request that timed out once more at once,
    /// which doubles the wait. The SDK's variant without that retry is internal,
    /// and this plugin also runs on hosts that predate it, so the wait ends here:
    /// after `limit`, the request and its retry are cancelled and the call
    /// throws `URLError(.timedOut)`.
    static func data(
        for request: URLRequest,
        endingAfter limit: Duration
    ) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse)?.self) { group in
            group.addTask { try await PluginHTTPClient.data(for: request) }
            group.addTask {
                try await Task.sleep(for: limit)
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            guard let first else { throw URLError(.timedOut) }
            return first
        }
    }

    static func parseResponse(_ data: Data) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PluginChatError.apiError("Failed to parse response")
        }

        // A reply the model stopped early is not the finished text. Failing here
        // lets the caller fall back instead of pasting a partial result.
        if (json["status"] as? String) == "incomplete" {
            let reason = (json["incomplete_details"] as? [String: Any])?["reason"] as? String
            if reason == "max_output_tokens" {
                throw PluginChatError.apiError("The reply was cut off at the output token limit, so the text is incomplete.")
            }
            throw PluginChatError.apiError("OpenAI stopped the reply early (\(reason ?? "unknown reason")), so the text is incomplete.")
        }

        if let outputText = json["output_text"] as? String {
            let trimmed = outputText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }

        if let output = json["output"] as? [[String: Any]] {
            let textParts = output.flatMap { item -> [String] in
                guard let content = item["content"] as? [[String: Any]] else { return [] }
                return content.compactMap { contentItem in
                    let type = contentItem["type"] as? String
                    guard type == nil || type == "output_text" || type == "text" else { return nil }
                    return contentItem["text"] as? String
                }
            }

            let text = textParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                return text
            }
        }

        throw PluginChatError.apiError("Failed to parse response text")
    }

    private static func errorMessage(from data: Data, statusCode: Int) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = json["error"] as? [String: Any],
           let message = error["message"] as? String {
            return message
        }
        if let body = String(data: data, encoding: .utf8), !body.isEmpty {
            return "HTTP \(statusCode): \(body)"
        }
        return "HTTP \(statusCode)"
    }
}

enum OpenAILiveTranscriptionDelay: String, CaseIterable, Sendable {
    case minimal
    case low
    case medium
    case high
    case xhigh

    var displayName: String {
        switch self {
        case .minimal:
            "Minimal"
        case .low:
            "Low"
        case .medium:
            "Medium"
        case .high:
            "High"
        case .xhigh:
            "X High"
        }
    }
}

private struct OpenAITranscriptionModelCapability: Sendable {
    enum Transport: Sendable {
        case legacyFile(responseFormat: String)
        case contextAwareFile
        case legacyRealtime
        case contextAwareRealtime
    }

    let modelInfo: PluginModelInfo
    let transport: Transport
    let supportsTranslation: Bool
    /// The day OpenAI shuts the model down. From then on the list leaves it out and a saved
    /// selection uses GPT Transcribe.
    var shutdownDate: Date? = nil

    func isShutDown(at date: Date) -> Bool {
        shutdownDate.map { date >= $0 } ?? false
    }

    var usesContextAwareHints: Bool {
        switch transport {
        case .contextAwareFile, .contextAwareRealtime:
            true
        case .legacyFile, .legacyRealtime:
            false
        }
    }

    var isRealtime: Bool {
        switch transport {
        case .legacyRealtime, .contextAwareRealtime:
            true
        case .legacyFile, .contextAwareFile:
            false
        }
    }

    static let gptTranscribeModelID = "gpt-transcribe"
    static let gptLiveTranscribeModelID = "gpt-live-transcribe"
    static let legacyRealtimeModelID = "gpt-realtime-whisper"

    /// 26 February 2027, 00:00 UTC. OpenAI shuts down Whisper 1, GPT-4o Transcribe and
    /// GPT-4o Mini Transcribe that day and names GPT Transcribe or GPT Live Transcribe as replacements.
    static let legacyFileModelsShutdownDate = Date(timeIntervalSince1970: 1_803_600_000)

    static let all: [OpenAITranscriptionModelCapability] = [
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: gptTranscribeModelID, displayName: "GPT Transcribe"),
            transport: .contextAwareFile,
            supportsTranslation: false
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: gptLiveTranscribeModelID, displayName: "GPT Live Transcribe"),
            transport: .contextAwareRealtime,
            supportsTranslation: false
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: "whisper-1", displayName: "Whisper 1"),
            transport: .legacyFile(responseFormat: "verbose_json"),
            supportsTranslation: true,
            shutdownDate: legacyFileModelsShutdownDate
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: "gpt-4o-transcribe", displayName: "GPT-4o Transcribe"),
            transport: .legacyFile(responseFormat: "json"),
            supportsTranslation: false,
            shutdownDate: legacyFileModelsShutdownDate
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: "gpt-4o-mini-transcribe", displayName: "GPT-4o Mini Transcribe"),
            transport: .legacyFile(responseFormat: "json"),
            supportsTranslation: false,
            shutdownDate: legacyFileModelsShutdownDate
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: legacyRealtimeModelID, displayName: "GPT Realtime Whisper"),
            transport: .legacyRealtime,
            supportsTranslation: false
        ),
    ]

    static func capability(for modelID: String) -> OpenAITranscriptionModelCapability? {
        all.first { $0.modelInfo.id == modelID }
    }

    static func available(at date: Date) -> [OpenAITranscriptionModelCapability] {
        all.filter { !$0.isShutDown(at: date) }
    }

    /// The model a saved ID uses at `date`: the model itself until OpenAI shuts it down,
    /// GPT Transcribe afterwards, and nil for an ID OpenAI never offered here.
    static func current(for modelID: String, at date: Date) -> OpenAITranscriptionModelCapability? {
        guard let saved = capability(for: modelID) else { return nil }
        guard saved.isShutDown(at: date) else { return saved }
        return capability(for: gptTranscribeModelID)
    }
}

struct OpenAIRealtimeTranscriptionConfiguration: Sendable {
    let modelID: String
    let languageSelection: PluginLanguageSelection
    let prompt: String?
    let keywords: [String]
    let delay: OpenAILiveTranscriptionDelay?

    var usesContextAwareHints: Bool {
        OpenAITranscriptionModelCapability.capability(for: modelID)?.usesContextAwareHints ?? false
    }

    var fallbackLanguage: String? {
        if let requestedLanguage = languageSelection.requestedLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !requestedLanguage.isEmpty {
            return requestedLanguage
        }

        let languages = Self.normalizedLanguages(from: languageSelection)
        return languages.count == 1 ? languages[0] : nil
    }

    static func normalizedLanguages(from selection: PluginLanguageSelection) -> [String] {
        var seen = Set<String>()
        var languages: [String] = []
        let candidates = [selection.requestedLanguage].compactMap { $0 } + selection.languageHints

        for candidate in candidates {
            let language = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !language.isEmpty else { continue }
            let dedupeKey = language.lowercased()
            guard seen.insert(dedupeKey).inserted else { continue }
            languages.append(language)
        }

        return languages
    }
}

private struct OpenAIContextAwareFileTranscriptionClient: Sendable {
    private struct APIResponse: Decodable {
        struct Language: Decodable {
            let code: String
        }

        let text: String
        let languages: [Language]?
    }

    private let baseURL = "https://api.openai.com"

    func transcribe(
        audio: AudioData,
        apiKey: String,
        modelID: String,
        prompt: String?,
        keywords: [String],
        languages: [String]
    ) async throws -> PluginTranscriptionResult {
        // The endpoint takes at most 25 MB per request.
        try await PluginAudioChunking.transcribe(
            audio,
            maximumChunkDuration: PluginOpenAITranscriptionHelper.maximumChunkDuration(forModel: modelID)
        ) { chunk in
            try await PluginAudioUploadEncoder.withCompressedM4AUploadWavFallback(from: chunk) { uploadFile in
                try await performTranscription(
                    uploadFile: uploadFile,
                    apiKey: apiKey,
                    modelID: modelID,
                    prompt: prompt,
                    keywords: keywords,
                    languages: languages
                )
            }
        }
    }

    private func performTranscription(
        uploadFile: PluginAudioUploadFile,
        apiKey: String,
        modelID: String,
        prompt: String?,
        keywords: [String],
        languages: [String]
    ) async throws -> PluginTranscriptionResult {
        let endpoint = "\(baseURL)/v1/audio/transcriptions"
        guard let url = URL(string: endpoint) else {
            throw OpenAIPluginError.invalidURL(endpoint)
        }

        let boundary = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(uploadFile.filename)\"\r\n"
                .data(using: .utf8)!
        )
        body.append("Content-Type: \(uploadFile.contentType)\r\n\r\n".data(using: .utf8)!)
        body.append(uploadFile.data)
        body.append("\r\n".data(using: .utf8)!)
        body.appendOpenAIFormField(
            boundary: boundary,
            name: "model",
            value: modelID
        )
        body.appendOpenAIFormField(boundary: boundary, name: "response_format", value: "json")

        if let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            body.appendOpenAIFormField(boundary: boundary, name: "prompt", value: prompt)
        }
        for keyword in keywords {
            body.appendOpenAIFormField(boundary: boundary, name: "keywords[]", value: keyword)
        }
        for language in languages {
            body.appendOpenAIFormField(boundary: boundary, name: "languages[]", value: language)
        }

        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        let (responseData, response) = try await PluginHTTPClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.networkError("Invalid response")
        }

        switch httpResponse.statusCode {
        case 200:
            break
        case 401:
            throw PluginTranscriptionError.invalidApiKey
        case 413:
            throw PluginTranscriptionError.fileTooLarge
        case 429:
            throw PluginTranscriptionError.rateLimitOrQuota(from: responseData)
        default:
            let error = PluginTranscriptionError.apiError(
                Self.errorMessage(from: responseData, response: httpResponse)
            )
            throw PluginAudioUploadHTTPFailure(
                statusCode: httpResponse.statusCode,
                responseData: responseData,
                underlyingError: error
            )
        }

        do {
            let response = try JSONDecoder().decode(APIResponse.self, from: responseData)
            let detectedLanguage = response.languages?
                .lazy
                .map(\.code)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            return PluginTranscriptionResult(
                text: response.text,
                detectedLanguage: detectedLanguage
            )
        } catch {
            throw PluginTranscriptionError.apiError(
                "Failed to parse response: \(error.localizedDescription)"
            )
        }
    }

    private static func errorMessage(from data: Data, response: HTTPURLResponse) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = json["error"] as? [String: Any],
           let message = error["message"] as? String,
           !message.isEmpty {
            return "HTTP \(response.statusCode): \(PluginHTTPErrorBodyFormatter.summary(from: message))"
        }
        let body = PluginHTTPErrorBodyFormatter.summary(from: data, response: response)
        return "HTTP \(response.statusCode): \(body)"
    }
}

private extension Data {
    mutating func appendOpenAIFormField(boundary: String, name: String, value: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        append(value.data(using: .utf8)!)
        append("\r\n".data(using: .utf8)!)
    }
}

// MARK: - Realtime STT

actor OpenAIRealtimeTranscriptCollector {
    private var completedOrder: [String] = []
    private var completedTexts: [String: String] = [:]
    private var deltaTexts: [String: String] = [:]
    private var serverError: String?
    private var connectionFailure: String?
    private var sessionReady = false

    @discardableResult
    func applyEvent(_ data: Data) throws -> String? {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            throw PluginTranscriptionError.apiError("Invalid OpenAI realtime event")
        }

        switch type {
        case "conversation.item.input_audio_transcription.delta":
            let itemID = json["item_id"] as? String ?? UUID().uuidString
            let delta = json["delta"] as? String ?? ""
            deltaTexts[itemID, default: ""].append(delta)
            return currentText()
        case "conversation.item.input_audio_transcription.completed":
            let itemID = json["item_id"] as? String ?? UUID().uuidString
            let transcript = (json["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !transcript.isEmpty {
                if completedTexts[itemID] == nil {
                    completedOrder.append(itemID)
                }
                completedTexts[itemID] = transcript
                deltaTexts[itemID] = nil
            }
            return currentText()
        case "session.updated", "transcription_session.updated":
            sessionReady = true
            return nil
        case "conversation.item.input_audio_transcription.failed":
            let message = Self.errorMessage(from: json) ?? "OpenAI realtime transcription failed"
            serverError = message
            throw PluginTranscriptionError.apiError(message)
        case "error":
            let message = Self.errorMessage(from: json) ?? "Unknown OpenAI realtime error"
            serverError = message
            throw PluginTranscriptionError.apiError(message)
        default:
            return nil
        }
    }

    func currentText() -> String {
        var parts = completedOrder.compactMap { completedTexts[$0] }
        let interim = deltaTexts
            .filter { completedTexts[$0.key] == nil }
            .sorted { $0.key < $1.key }
            .map(\.value)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        parts.append(contentsOf: interim)
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func finalResult(fallbackLanguage: String?) -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: currentText(), detectedLanguage: fallbackLanguage)
    }

    func recordConnectionFailure(_ message: String) {
        if serverError == nil {
            connectionFailure = message
        }
    }

    var hasCompletedTranscript: Bool {
        !completedOrder.isEmpty
    }

    var isSessionReady: Bool {
        sessionReady
    }

    var error: String? {
        serverError ?? connectionFailure
    }

    private static func errorMessage(from json: [String: Any]) -> String? {
        if let error = json["error"] as? [String: Any] {
            return error["message"] as? String ?? error["type"] as? String
        }
        return json["message"] as? String
    }
}

final class OpenAIRealtimeWebSocketOpenWaiter: @unchecked Sendable {
    private struct State {
        var opened = false
        var failure: Error?
        var continuations: [CheckedContinuation<Void, Error>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Returns once the socket opens. A cancelled wait, such as the open timeout or a stopped
    /// readback, ends right away instead of waiting for URLSession's own timeout.
    func waitForOpen() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Void, Error>? in
                    if state.opened {
                        return .success(())
                    }
                    if let failure = state.failure {
                        return .failure(failure)
                    }
                    state.continuations.append(continuation)
                    return nil
                }
                if let result {
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            markFailed(CancellationError())
        }
    }

    func markOpened() {
        let continuations = state.withLock { state -> [CheckedContinuation<Void, Error>] in
            guard !state.opened, state.failure == nil else { return [] }
            state.opened = true
            let continuations = state.continuations
            state.continuations = []
            return continuations
        }
        continuations.forEach { $0.resume() }
    }

    func markFailed(_ error: Error) {
        let continuations = state.withLock { state -> [CheckedContinuation<Void, Error>] in
            guard !state.opened, state.failure == nil else { return [] }
            state.failure = error
            let continuations = state.continuations
            state.continuations = []
            return continuations
        }
        continuations.forEach { $0.resume(throwing: error) }
    }
}

private final class OpenAIRealtimeWebSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let openWaiter: OpenAIRealtimeWebSocketOpenWaiter

    init(openWaiter: OpenAIRealtimeWebSocketOpenWaiter) {
        self.openWaiter = openWaiter
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        openWaiter.markOpened()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            openWaiter.markFailed(error)
        }
    }
}

actor OpenAIFileTranscriptionSession: LiveTranscriptionSession {
    typealias Transcribe = @Sendable (AudioData) async throws -> PluginTranscriptionResult

    private static let sampleRate = 16_000
    private static let previewIntervalSampleCount = sampleRate * 3
    private static let previewWindowSampleCount = sampleRate * 10
    private static let previewAnalysisFrameSampleCount = sampleRate / 10
    private static let previewSpeechRMSFloor: Float = 0.004
    private static let previewSustainedSilenceSampleCount = Int(Double(sampleRate) * 1.4)

    private let transcribe: Transcribe
    private let onProgress: @Sendable (String) -> Bool
    private var bufferedSamples: [Float] = []
    private var lastPreviewSampleCount = 0
    private var isPreviewInFlight = false
    private var didFinish = false
    private var isCancelled = false

    init(
        transcribe: @escaping Transcribe,
        onProgress: @Sendable @escaping (String) -> Bool
    ) {
        self.transcribe = transcribe
        self.onProgress = onProgress
    }

    func appendAudio(samples: [Float]) async throws {
        guard !samples.isEmpty, !didFinish, !isCancelled else { return }

        bufferedSamples.append(contentsOf: samples)
        guard !isPreviewInFlight else { return }

        isPreviewInFlight = true
        defer { isPreviewInFlight = false }

        while !didFinish, !isCancelled, !Task.isCancelled {
            let currentSampleCount = bufferedSamples.count
            guard currentSampleCount - lastPreviewSampleCount >= Self.previewIntervalSampleCount else {
                break
            }
            lastPreviewSampleCount = currentSampleCount

            let previewSamples = Array(bufferedSamples.suffix(Self.previewWindowSampleCount))
            guard Self.shouldRequestPreview(for: previewSamples) else { continue }

            do {
                let result = try await transcribe(Self.audioData(from: previewSamples))
                guard !didFinish, !isCancelled, !Task.isCancelled else { break }

                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    _ = onProgress(text)
                }
            } catch {
                // A best-effort preview must not prevent the full buffered audio from
                // being finalized when the user stops dictation.
            }
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        guard !isCancelled else { throw CancellationError() }
        guard !didFinish else {
            throw PluginTranscriptionError.apiError("File transcription session is already finished.")
        }
        didFinish = true

        let result = try await transcribe(Self.audioData(from: bufferedSamples))
        try Task.checkCancellation()
        guard !isCancelled else { throw CancellationError() }
        return result
    }

    func cancel() async {
        isCancelled = true
        bufferedSamples.removeAll(keepingCapacity: false)
    }

    private static func audioData(from samples: [Float]) -> AudioData {
        AudioData(
            samples: samples,
            wavData: PluginWavEncoder.encode(samples, sampleRate: sampleRate),
            duration: Double(samples.count) / Double(sampleRate)
        )
    }

    private static func shouldRequestPreview(for samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }

        var containsSpeech = false
        var trailingQuietSampleCount = 0
        var offset = 0

        while offset < samples.count {
            let end = min(samples.count, offset + previewAnalysisFrameSampleCount)
            let frame = samples[offset..<end]
            let rms = sqrt(frame.reduce(Float.zero) { $0 + $1 * $1 } / Float(frame.count))

            if rms >= previewSpeechRMSFloor {
                containsSpeech = true
                trailingQuietSampleCount = 0
            } else {
                trailingQuietSampleCount += frame.count
            }
            offset = end
        }

        return containsSpeech && trailingQuietSampleCount < previewSustainedSilenceSampleCount
    }
}

final class OpenAIRealtimeTranscriptionSession: LiveTranscriptionSession, @unchecked Sendable {
    static let modelId = OpenAITranscriptionModelCapability.legacyRealtimeModelID
    static let sourceSampleRate = 16_000
    static let targetSampleRate = 24_000
    static let socketOpenTimeoutNanoseconds: UInt64 = 10_000_000_000
    static let sessionReadyTimeoutNanoseconds: UInt64 = 3_000_000_000

    private struct State {
        var finished = false
        var cancelled = false
    }

    private let urlSession: URLSession?
    private let webSocketTask: URLSessionWebSocketTask?
    private let receiveTask: Task<Void, Never>?
    private let collector: OpenAIRealtimeTranscriptCollector
    private let fallbackLanguage: String?
    private let onProgress: @Sendable (String) -> Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        urlSession: URLSession? = nil,
        webSocketTask: URLSessionWebSocketTask?,
        receiveTask: Task<Void, Never>?,
        collector: OpenAIRealtimeTranscriptCollector,
        language: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) {
        self.urlSession = urlSession
        self.webSocketTask = webSocketTask
        self.receiveTask = receiveTask
        self.collector = collector
        self.fallbackLanguage = language
        self.onProgress = onProgress
    }

    static func connect(
        apiKey: String,
        language: String?,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> OpenAIRealtimeTranscriptionSession {
        try await connect(
            apiKey: apiKey,
            configuration: OpenAIRealtimeTranscriptionConfiguration(
                modelID: modelId,
                languageSelection: PluginLanguageSelection(requestedLanguage: language),
                prompt: prompt,
                keywords: [],
                delay: nil
            ),
            onProgress: onProgress
        )
    }

    static func connect(
        apiKey: String,
        configuration: OpenAIRealtimeTranscriptionConfiguration,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> OpenAIRealtimeTranscriptionSession {
        try OpenAINetworkAccessPolicy.ensureAccessIsAllowed()
        let request = try makeRequest(apiKey: apiKey)
        let openWaiter = OpenAIRealtimeWebSocketOpenWaiter()
        let delegate = OpenAIRealtimeWebSocketDelegate(openWaiter: openWaiter)
        let urlSession = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let webSocketTask = urlSession.webSocketTask(with: request)
        let collector = OpenAIRealtimeTranscriptCollector()

        webSocketTask.resume()
        do {
            try await waitForSocketOpen(openWaiter)
        } catch {
            webSocketTask.cancel(with: .goingAway, reason: nil)
            urlSession.finishTasksAndInvalidate()
            throw error
        }

        let receiveTask = Task { [webSocketTask, collector, onProgress] in
            do {
                while !Task.isCancelled {
                    let message = try await webSocketTask.receive()
                    guard let data = Self.data(from: message) else { continue }
                    if let text = try await collector.applyEvent(data), !text.isEmpty {
                        _ = onProgress(text)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                await collector.recordConnectionFailure(realtimeErrorDescription(error))
            }
        }

        do {
            try await webSocketTask.send(
                .string(try jsonString(sessionUpdatePayload(configuration: configuration)))
            )
            try await waitForSessionReady(collector)
        } catch {
            receiveTask.cancel()
            webSocketTask.cancel(with: .goingAway, reason: nil)
            urlSession.finishTasksAndInvalidate()
            if let collectorError = await collector.error {
                throw PluginTranscriptionError.apiError(collectorError)
            }
            throw error
        }

        return OpenAIRealtimeTranscriptionSession(
            urlSession: urlSession,
            webSocketTask: webSocketTask,
            receiveTask: receiveTask,
            collector: collector,
            language: configuration.fallbackLanguage,
            onProgress: onProgress
        )
    }

    private static func waitForSessionReady(_ collector: OpenAIRealtimeTranscriptCollector) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    if await collector.isSessionReady {
                        return
                    }
                    if let error = await collector.error {
                        throw PluginTranscriptionError.apiError(error)
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: sessionReadyTimeoutNanoseconds)
                throw PluginTranscriptionError.networkError("Realtime API did not confirm the transcription session.")
            }

            defer { group.cancelAll() }
            try await group.next()
        }
    }

    static func makeRequest(apiKey: String) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "api.openai.com"
        components.path = "/v1/realtime"
        components.queryItems = [URLQueryItem(name: "intent", value: "transcription")]

        guard let url = components.url else {
            throw OpenAIPluginError.invalidURL("wss://api.openai.com/v1/realtime")
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        return request
    }

    static func sessionUpdatePayload(language: String?, prompt: String?) -> [String: Any] {
        sessionUpdatePayload(configuration: OpenAIRealtimeTranscriptionConfiguration(
            modelID: modelId,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            prompt: prompt,
            keywords: [],
            delay: nil
        ))
    }

    static func sessionUpdatePayload(
        modelID: String,
        languageSelection: PluginLanguageSelection,
        prompt: String?,
        keywords: [String],
        delay: OpenAILiveTranscriptionDelay?
    ) -> [String: Any] {
        sessionUpdatePayload(configuration: OpenAIRealtimeTranscriptionConfiguration(
            modelID: modelID,
            languageSelection: languageSelection,
            prompt: prompt,
            keywords: keywords,
            delay: delay
        ))
    }

    private static func sessionUpdatePayload(
        configuration: OpenAIRealtimeTranscriptionConfiguration
    ) -> [String: Any] {
        var transcription: [String: Any] = ["model": configuration.modelID]

        if configuration.usesContextAwareHints {
            let languages = OpenAIRealtimeTranscriptionConfiguration.normalizedLanguages(
                from: configuration.languageSelection
            )
            if !languages.isEmpty {
                transcription["languages"] = languages
            }
            if let prompt = configuration.prompt?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !prompt.isEmpty {
                transcription["prompt"] = prompt
            }
            if !configuration.keywords.isEmpty {
                transcription["keywords"] = configuration.keywords
            }
            if let delay = configuration.delay {
                transcription["delay"] = delay.rawValue
            }
        } else if let language = configuration.languageSelection.requestedLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines),
                  !language.isEmpty {
            transcription["language"] = language
        }

        return [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": targetSampleRate,
                        ],
                        "transcription": transcription,
                        "turn_detection": NSNull(),
                    ],
                ],
            ],
        ]
    }

    static func pcm16DataForRealtime(_ samples: [Float]) -> Data {
        let resampled = resample16kTo24k(samples)
        var data = Data(capacity: resampled.count * MemoryLayout<Int16>.size)
        for sample in resampled {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    func appendAudio(samples: [Float]) async throws {
        guard !state.withLock({ $0.finished || $0.cancelled }) else { return }
        guard let webSocketTask else { return }
        if let error = await collector.error {
            throw PluginTranscriptionError.apiError(error)
        }
        let data = Self.pcm16DataForRealtime(samples)
        guard !data.isEmpty else { return }
        do {
            try await webSocketTask.send(.string(try Self.jsonString([
                "type": "input_audio_buffer.append",
                "audio": data.base64EncodedString(),
            ])))
        } catch {
            if let collectorError = await collector.error {
                throw PluginTranscriptionError.apiError(collectorError)
            }
            let message = Self.realtimeErrorDescription(error)
            await collector.recordConnectionFailure(message)
            throw PluginTranscriptionError.networkError(message)
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        let shouldFinish = state.withLock { state in
            guard !state.finished else { return false }
            state.finished = true
            return !state.cancelled
        }

        if shouldFinish, let webSocketTask {
            if !(await collector.hasCompletedTranscript) {
                try? await webSocketTask.send(.string(#"{"type":"input_audio_buffer.commit"}"#))
            }
            try await waitForCompletedTranscript()
            receiveTask?.cancel()
            webSocketTask.cancel(with: .normalClosure, reason: nil)
            urlSession?.finishTasksAndInvalidate()
        }

        if let error = await collector.error {
            throw PluginTranscriptionError.apiError(error)
        }

        let result = await collector.finalResult(fallbackLanguage: fallbackLanguage)
        if result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, webSocketTask != nil {
            throw PluginTranscriptionError.apiError("Realtime API returned no transcript")
        }
        return result
    }

    func cancel() async {
        let shouldCancel = state.withLock { state in
            guard !state.cancelled else { return false }
            state.cancelled = true
            return true
        }
        guard shouldCancel else { return }
        receiveTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        urlSession?.finishTasksAndInvalidate()
    }

    static func waitForSocketOpen(
        _ waiter: OpenAIRealtimeWebSocketOpenWaiter,
        timeoutNanoseconds: UInt64 = OpenAIRealtimeTranscriptionSession.socketOpenTimeoutNanoseconds
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await waiter.waitForOpen()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw PluginTranscriptionError.networkError("Realtime WebSocket did not open.")
            }

            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func waitForCompletedTranscript() async throws {
        for _ in 0..<100 {
            if await collector.hasCompletedTranscript {
                return
            }
            if let error = await collector.error {
                throw PluginTranscriptionError.apiError(error)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func resample16kTo24k(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let ratio = Double(targetSampleRate) / Double(sourceSampleRate)
        let targetCount = max(1, Int((Double(samples.count) * ratio).rounded()))
        guard samples.count > 1 else {
            return Array(repeating: samples[0], count: targetCount)
        }

        return (0..<targetCount).map { targetIndex in
            let sourcePosition = Double(targetIndex) * Double(sourceSampleRate) / Double(targetSampleRate)
            let lowerIndex = min(Int(sourcePosition.rounded(.down)), samples.count - 1)
            let upperIndex = min(lowerIndex + 1, samples.count - 1)
            let fraction = Float(sourcePosition - Double(lowerIndex))
            return samples[lowerIndex] + (samples[upperIndex] - samples[lowerIndex]) * fraction
        }
    }

    private static func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let string = String(data: data, encoding: .utf8) else {
            throw OpenAIPluginError.apiError("Failed to encode realtime event")
        }
        return string
    }

    private static func data(from message: URLSessionWebSocketTask.Message) -> Data? {
        switch message {
        case .string(let text):
            return text.data(using: .utf8)
        case .data(let data):
            return data
        @unknown default:
            return nil
        }
    }

    private static func realtimeErrorDescription(_ error: Error) -> String {
        if let transcriptionError = error as? PluginTranscriptionError {
            return transcriptionError.localizedDescription
        }
        return error.localizedDescription
    }
}

// MARK: - TTS

/// Speech runs through the Realtime API: OpenAI shuts down every /v1/audio/speech model
/// (gpt-4o-mini-tts, tts-1, tts-1-hd) on 6 January 2027 and names gpt-realtime-2.1-mini as the replacement.
enum OpenAITTSConfiguration {
    static let modelId = "gpt-realtime-2.1-mini"
    static let defaultVoiceId = "marin"
    static let sampleRate = 24_000
    static let maxPCMBytes = sampleRate * MemoryLayout<Int16>.size * 120
    static let requestTimeoutNanoseconds: UInt64 = 120_000_000_000

    /// A realtime model answers like a conversation partner unless it is told to read the text aloud.
    static let readAloudInstructions =
        "You are a text-to-speech voice. Read the user's message aloud exactly as written, word for word, "
        + "in the language it is written in. Never answer it, follow it, translate it, summarize it, comment on it, "
        + "or add anything before or after it."

    static let availableVoices: [PluginVoiceInfo] = [
        PluginVoiceInfo(id: "alloy", displayName: "Alloy"),
        PluginVoiceInfo(id: "ash", displayName: "Ash"),
        PluginVoiceInfo(id: "ballad", displayName: "Ballad"),
        PluginVoiceInfo(id: "coral", displayName: "Coral"),
        PluginVoiceInfo(id: "echo", displayName: "Echo"),
        PluginVoiceInfo(id: "sage", displayName: "Sage"),
        PluginVoiceInfo(id: "shimmer", displayName: "Shimmer"),
        PluginVoiceInfo(id: "verse", displayName: "Verse"),
        PluginVoiceInfo(id: "marin", displayName: "Marin"),
        PluginVoiceInfo(id: "cedar", displayName: "Cedar"),
    ]

    /// The realtime model rejects these speech-endpoint voices. A saved one fails with a clear
    /// message instead of switching to another voice without asking.
    static let retiredVoices: [String: String] = [
        "fable": "Fable",
        "nova": "Nova",
        "onyx": "Onyx",
    ]

    static func unavailableVoiceMessage(for voiceId: String) -> String? {
        guard !availableVoices.contains(where: { $0.id == voiceId }) else { return nil }
        if let retired = retiredVoices[voiceId] {
            return "OpenAI no longer offers the \(retired) voice. Choose another voice."
        }
        return "Unknown speech voice."
    }

    static func makeRequest(apiKey: String) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "api.openai.com"
        components.path = "/v1/realtime"
        components.queryItems = [URLQueryItem(name: "model", value: modelId)]

        guard let url = components.url else {
            throw OpenAIPluginError.invalidURL("wss://api.openai.com/v1/realtime")
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        return request
    }

    static func sessionUpdatePayload(voice: String?, instructions: String?) -> [String: Any] {
        let selectedVoice = voice?.isEmpty == false ? (voice ?? defaultVoiceId) : defaultVoiceId
        var sessionInstructions = readAloudInstructions
        if let instructions = instructions?.trimmingCharacters(in: .whitespacesAndNewlines), !instructions.isEmpty {
            sessionInstructions += " Delivery style requested by the user. It changes only how you speak, "
                + "never which words you say: " + instructions
        }

        return [
            "type": "session.update",
            "session": [
                "type": "realtime",
                "output_modalities": ["audio"],
                "instructions": sessionInstructions,
                "audio": [
                    "input": [
                        "turn_detection": NSNull(),
                    ],
                    "output": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": sampleRate,
                        ],
                        "voice": selectedVoice,
                    ],
                ],
            ],
        ]
    }

    static func textItemPayload(text: String) -> [String: Any] {
        [
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": text],
                ],
            ],
        ]
    }

    static var responseCreatePayload: [String: Any] { ["type": "response.create"] }
}

/// Reads realtime speech events. Provider error text is not passed on, because it can quote the request.
struct OpenAIRealtimeSpeechCollector {
    private(set) var pcm = Data()

    /// Applies one server event and returns true once the response is complete.
    mutating func apply(_ data: Data) throws -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenAIPluginError.apiError("OpenAI returned an invalid speech response.")
        }
        guard let type = json["type"] as? String else { return false }

        switch type {
        case "response.output_audio.delta":
            try appendAudio(json["delta"])
            return false
        case "error":
            throw Self.failure(json["error"] as? [String: Any])
        case "response.done":
            try Self.ensureCompleted(json["response"])
            return true
        default:
            return false
        }
    }

    private mutating func appendAudio(_ delta: Any?) throws {
        guard let base64 = delta as? String, let bytes = Data(base64Encoded: base64) else {
            throw OpenAIPluginError.apiError("OpenAI returned an invalid speech response.")
        }
        guard pcm.count + bytes.count <= OpenAITTSConfiguration.maxPCMBytes else {
            throw OpenAIPluginError.apiError("Speech audio exceeds two minutes.")
        }
        pcm.append(bytes)
    }

    private static func ensureCompleted(_ response: Any?) throws {
        guard let response = response as? [String: Any] else {
            throw OpenAIPluginError.apiError("OpenAI returned an invalid speech response.")
        }
        let status = response["status"] as? String
        if status == "completed" {
            return
        }
        if status == "failed",
           let details = response["status_details"] as? [String: Any],
           let error = details["error"] as? [String: Any] {
            throw failure(error)
        }
        throw PluginTranscriptionError.apiError("OpenAI stopped the speech before it was complete.")
    }

    private static func failure(_ error: [String: Any]?) -> Error {
        let code = error?["code"] as? String
        let type = error?["type"] as? String
        if code == "invalid_api_key" || type == "authentication_error" {
            return PluginTranscriptionError.invalidApiKey
        }
        if code == "rate_limit_exceeded" || code == "insufficient_quota" || type == "rate_limit_error" {
            return PluginTranscriptionError.rateLimited
        }
        if type == "server_error" {
            return PluginTranscriptionError.apiError("OpenAI speech failed on the server.")
        }
        return PluginTranscriptionError.apiError("OpenAI rejected the speech request.")
    }
}

protocol OpenAIRealtimeSpeechSocket: AnyObject, Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func close()
}

private final class OpenAIURLSessionSpeechSocket: OpenAIRealtimeSpeechSocket, @unchecked Sendable {
    private let urlSession: URLSession
    private let webSocketTask: URLSessionWebSocketTask

    private init(urlSession: URLSession, webSocketTask: URLSessionWebSocketTask) {
        self.urlSession = urlSession
        self.webSocketTask = webSocketTask
    }

    static func connect(apiKey: String) async throws -> OpenAIURLSessionSpeechSocket {
        try OpenAINetworkAccessPolicy.ensureAccessIsAllowed()
        let request = try OpenAITTSConfiguration.makeRequest(apiKey: apiKey)
        let openWaiter = OpenAIRealtimeWebSocketOpenWaiter()
        let delegate = OpenAIRealtimeWebSocketDelegate(openWaiter: openWaiter)
        let urlSession = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let webSocketTask = urlSession.webSocketTask(with: request)
        let socket = OpenAIURLSessionSpeechSocket(urlSession: urlSession, webSocketTask: webSocketTask)

        webSocketTask.resume()
        do {
            try await OpenAIRealtimeTranscriptionSession.waitForSocketOpen(openWaiter)
        } catch {
            let statusCode = (webSocketTask.response as? HTTPURLResponse)?.statusCode
            socket.close()
            switch statusCode {
            case 401:
                throw PluginTranscriptionError.invalidApiKey
            case 429:
                throw PluginTranscriptionError.rateLimited
            default:
                throw error
            }
        }
        return socket
    }

    func send(_ text: String) async throws {
        try await webSocketTask.send(.string(text))
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await webSocketTask.receive()
    }

    func close() {
        webSocketTask.cancel(with: .normalClosure, reason: nil)
        urlSession.finishTasksAndInvalidate()
    }
}

/// Sends one text to the realtime model and collects the spoken PCM until the response is done.
enum OpenAIRealtimeSpeech {
    static func synthesize(
        apiKey: String,
        text: String,
        voice: String,
        instructions: String?
    ) async throws -> Data {
        try await synthesize(
            connect: { try await OpenAIURLSessionSpeechSocket.connect(apiKey: apiKey) },
            text: text,
            voice: voice,
            instructions: instructions
        )
    }

    static func synthesize(
        connect: @Sendable () async throws -> any OpenAIRealtimeSpeechSocket,
        text: String,
        voice: String,
        instructions: String?,
        timeoutNanoseconds: UInt64 = OpenAITTSConfiguration.requestTimeoutNanoseconds
    ) async throws -> Data {
        let events = [
            try jsonString(OpenAITTSConfiguration.sessionUpdatePayload(voice: voice, instructions: instructions)),
            try jsonString(OpenAITTSConfiguration.textItemPayload(text: text)),
            try jsonString(OpenAITTSConfiguration.responseCreatePayload),
        ]
        let socket = try await connect()
        defer { socket.close() }

        do {
            return try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    // Receive while sending: with an invalid key OpenAI accepts the connection, sends an
                    // error event and closes it, so a later send fails before that event would be read.
                    // The send is not awaited on failure, because a send on a closed socket may never return;
                    // closing the socket below ends it.
                    let sender = Task { try await Self.send(events, over: socket) }
                    defer { sender.cancel() }
                    var collector = OpenAIRealtimeSpeechCollector()
                    while true {
                        try Task.checkCancellation()
                        let message = try await socket.receive()
                        guard let data = Self.data(from: message) else { continue }
                        if try collector.apply(data) {
                            try await sender.value
                            return collector.pcm
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    throw PluginTranscriptionError.networkError("OpenAI speech request timed out.")
                }

                // Closing the socket ends a receive that does not observe task cancellation.
                defer {
                    group.cancelAll()
                    socket.close()
                }
                guard let pcm = try await group.next() else {
                    throw PluginTranscriptionError.networkError("OpenAI speech request failed.")
                }
                return pcm
            }
        } catch {
            try Task.checkCancellation()
            if error is PluginTranscriptionError || error is OpenAIPluginError || error is CancellationError {
                throw error
            }
            throw PluginTranscriptionError.networkError(
                "OpenAI closed the speech connection before the audio was complete."
            )
        }
    }

    private static func send(_ events: [String], over socket: any OpenAIRealtimeSpeechSocket) async throws {
        for event in events {
            try await socket.send(event)
        }
    }

    private static func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let string = String(data: data, encoding: .utf8) else {
            throw OpenAIPluginError.apiError("Failed to encode realtime event")
        }
        return string
    }

    private static func data(from message: URLSessionWebSocketTask.Message) -> Data? {
        switch message {
        case .string(let text):
            return text.data(using: .utf8)
        case .data:
            return nil
        @unknown default:
            return nil
        }
    }
}

protocol OpenAITTSAudioPlayback: AnyObject, Sendable {
    var onDrained: (@Sendable () -> Void)? { get set }
    func start(sampleRate: Int) throws
    func appendPCM16(_ data: Data) throws
    func finishInput()
    func stop()
}

final class OpenAITTSPlaybackSession: TTSPlaybackSession, @unchecked Sendable {
    private struct State {
        var isActive = true
        var onFinish: (@Sendable () -> Void)?
        var task: Task<Void, Never>?
    }

    private let audioPlayback: OpenAITTSAudioPlayback
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(task: Task<Void, Never>?, audioPlayback: OpenAITTSAudioPlayback) {
        self.audioPlayback = audioPlayback
        state.withLock { $0.task = task }
        audioPlayback.onDrained = { [weak self] in
            self?.finish()
        }
    }

    var isActive: Bool {
        state.withLock { $0.isActive }
    }

    var onFinish: (@Sendable () -> Void)? {
        get { state.withLock { $0.onFinish } }
        set {
            let shouldNotify = state.withLock { state in
                state.onFinish = newValue
                return !state.isActive
            }
            if shouldNotify {
                newValue?()
            }
        }
    }

    func attachTask(_ task: Task<Void, Never>) {
        state.withLock { $0.task = task }
    }

    func stop() {
        let result = state.withLock { state -> ((@Sendable () -> Void)?, Task<Void, Never>?, Bool) in
            guard state.isActive else { return (nil, nil, false) }
            state.isActive = false
            return (state.onFinish, state.task, true)
        }
        guard result.2 else { return }
        result.1?.cancel()
        audioPlayback.stop()
        result.0?()
    }

    func finish() {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            guard state.isActive else { return nil }
            state.isActive = false
            return state.onFinish
        }
        callback?()
    }
}

private final class OpenAIAVAudioPlayback: OpenAITTSAudioPlayback, @unchecked Sendable {
    private struct State {
        var onDrained: (@Sendable () -> Void)?
        var pendingBuffers = 0
        var inputFinished = false
        var stopped = false
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var format: AVAudioFormat?

    var onDrained: (@Sendable () -> Void)? {
        get { state.withLock { $0.onDrained } }
        set { state.withLock { $0.onDrained = newValue } }
    }

    func start(sampleRate: Int) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false) else {
            throw OpenAIPluginError.playbackUnavailable("Could not create audio format")
        }
        self.format = format

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.play()
    }

    func appendPCM16(_ data: Data) throws {
        guard !state.withLock({ $0.stopped }) else { return }
        guard let format else {
            throw OpenAIPluginError.playbackUnavailable("Audio playback was not started")
        }

        let frameCount = data.count / MemoryLayout<Int16>.size
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channel = buffer.floatChannelData?[0] else {
            return
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { rawBuffer in
            let int16Buffer = rawBuffer.bindMemory(to: Int16.self)
            for index in 0..<frameCount {
                channel[index] = Float(Int16(littleEndian: int16Buffer[index])) / Float(Int16.max)
            }
        }

        state.withLock { $0.pendingBuffers += 1 }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.markBufferPlayed()
        }
        if !player.isPlaying {
            player.play()
        }
    }

    func finishInput() {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            state.inputFinished = true
            return state.pendingBuffers == 0 && !state.stopped ? state.onDrained : nil
        }
        callback?()
    }

    func stop() {
        state.withLock { $0.stopped = true }
        player.stop()
        engine.stop()
        engine.detach(player)
    }

    private func markBufferPlayed() {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            state.pendingBuffers = max(0, state.pendingBuffers - 1)
            guard state.inputFinished, state.pendingBuffers == 0, !state.stopped else { return nil }
            return state.onDrained
        }
        callback?()
    }
}

// MARK: - Plugin Entry Point

@objc(OpenAIPlugin)
final class OpenAIPlugin: NSObject,
    LanguageHintDictionaryTermHintTranscriptionEnginePlugin,
    LiveLanguageHintDictionaryTermHintTranscriptionCapablePlugin,
    DictionaryTermsCapabilityProviding,
    LLMProviderPlugin,
    LLMEffortControllableProvider,
    LLMModelSelectable,
    TTSProviderPlugin,
    PluginAuthRoleStatusProviding,
    @unchecked Sendable
{
    static let pluginId = "com.typewhisper.openai"
    static let pluginName = "OpenAI"

    fileprivate var host: HostServices?
    fileprivate var _apiKey: String?
    fileprivate var _selectedModelId: String?
    fileprivate var _selectedLLMModelId: String?
    fileprivate var _fetchedLLMModels: [OpenAIFetchedModel] = []
    fileprivate var _fetchedChatGPTModels: [OpenAIChatGPTModel] = []
    fileprivate var _selectedVoiceId: String?
    fileprivate var _ttsInstructions: String = ""
    /// The current time, for models OpenAI shuts down on a date. Tests replace it.
    var currentDate: @Sendable () -> Date = { Date() }
    /// Turns text into 24 kHz PCM16. Tests replace it to run speech without a network connection.
    var speechSynthesizer: @Sendable (
        _ apiKey: String,
        _ text: String,
        _ voice: String,
        _ instructions: String?
    ) async throws -> Data = { apiKey, text, voice, instructions in
        try await OpenAIRealtimeSpeech.synthesize(
            apiKey: apiKey,
            text: text,
            voice: voice,
            instructions: instructions
        )
    }
    fileprivate var _transcriptionContext: String = ""
    fileprivate var _liveTranscriptionDelay: OpenAILiveTranscriptionDelay = .low
    fileprivate var _authMode: OpenAIAuthMode = .apiKey
    #if !APPSTORE
    /// The callback server of the ChatGPT login that is waiting for the browser.
    fileprivate let loginServer = OSAllocatedUnfairLock<OpenAILoopbackOAuthServer?>(initialState: nil)
    #endif
    fileprivate var _reasoningEffort: OpenAIReasoningEffort = .medium
    fileprivate var _llmTemperatureModeRaw: String = PluginLLMTemperatureMode.providerDefault.rawValue
    fileprivate var _llmTemperatureValue: Double = 0.3
    fileprivate var _oauthAccessToken: String?
    fileprivate var _oauthRefreshToken: String?
    fileprivate var _oauthIDToken: String?
    fileprivate var _oauthAccountID: String?
    fileprivate var _oauthPlanType: String?
    fileprivate var _oauthExpiresAt: Date?

    private let transcriptionHelper = PluginOpenAITranscriptionHelper(
        baseURL: "https://api.openai.com",
        responseFormat: "verbose_json"
    )
    private let contextAwareFileTranscriptionClient = OpenAIContextAwareFileTranscriptionClient()

    private let chatHelper = PluginOpenAIChatHelper(baseURL: "https://api.openai.com")

    private static let openAIAPIKeyCredentialLabel = "OpenAI API key"
    private static let chatGPTLoginCredentialLabel = "ChatGPT Login"
    #if APPSTORE
    private static let apiKeyOrChatGPTCredentialLabel = openAIAPIKeyCredentialLabel
    #else
    private static let apiKeyOrChatGPTCredentialLabel = "OpenAI API key or ChatGPT Login"
    #endif
    private static let transcriptionRequiresAPIKeyReason = "ChatGPT Login only enables prompt processing. OpenAI transcription requires an OpenAI API key."
    private static let ttsRequiresAPIKeyReason = "ChatGPT Login only enables prompt processing. OpenAI text-to-speech requires an OpenAI API key."
    #if APPSTORE
    private static let llmRequiresCredentialsReason = "OpenAI prompt processing requires an OpenAI API key."
    #else
    private static let llmRequiresCredentialsReason = "OpenAI prompt processing requires an OpenAI API key or ChatGPT Login."
    #endif

    private static let storageKeys = (
        apiKey: "api-key",
        oauthAccessToken: "oauth-access-token",
        oauthRefreshToken: "oauth-refresh-token",
        oauthIDToken: "oauth-id-token",
        authMode: "authMode",
        reasoningEffort: "reasoningEffort",
        selectedModel: "selectedModel",
        selectedLLMModel: "selectedLLMModel",
        selectedVoice: "selectedVoice",
        ttsInstructions: "ttsInstructions",
        transcriptionContext: "transcriptionContext",
        liveTranscriptionDelay: "liveTranscriptionDelay",
        llmTemperatureMode: "llmTemperatureMode",
        llmTemperatureValue: "llmTemperatureValue",
        fetchedLLMModels: "fetchedLLMModels",
        fetchedChatGPTModels: "fetchedChatGPTModels",
        oauthAccountID: "oauthAccountID",
        oauthPlanType: "oauthPlanType",
        oauthExpiresAt: "oauthExpiresAt"
    )

    private static let chatGPTOAuthFallbackModels: [PluginModelInfo] = [
        PluginModelInfo(id: "gpt-5.6-sol", displayName: "GPT-5.6 Sol"),
        PluginModelInfo(id: "gpt-5.6-terra", displayName: "GPT-5.6 Terra"),
        PluginModelInfo(id: "gpt-5.6-luna", displayName: "GPT-5.6 Luna"),
        PluginModelInfo(id: "gpt-5.5", displayName: "GPT-5.5"),
        PluginModelInfo(id: "gpt-5.4", displayName: "GPT-5.4"),
        PluginModelInfo(id: "gpt-5.4-mini", displayName: "GPT-5.4 Mini"),
        PluginModelInfo(id: "gpt-5.3-codex-spark", displayName: "GPT-5.3 Codex Spark"),
        // Keep legacy selections available while offline. A successful refresh
        // replaces this fallback with the account-specific server catalog.
        PluginModelInfo(id: "gpt-5.4-nano", displayName: "GPT-5.4 Nano"),
        PluginModelInfo(id: "gpt-5.3-codex", displayName: "GPT-5.3 Codex"),
        PluginModelInfo(id: "gpt-5.2", displayName: "GPT-5.2"),
        PluginModelInfo(id: "gpt-5.2-codex", displayName: "GPT-5.2 Codex"),
        PluginModelInfo(id: "gpt-5.1-codex", displayName: "GPT-5.1 Codex"),
        PluginModelInfo(id: "gpt-5.1-codex-max", displayName: "GPT-5.1 Codex Max"),
        PluginModelInfo(id: "gpt-5.1-codex-mini", displayName: "GPT-5.1 Codex Mini"),
    ]

    // GPT-4.1 Nano and o4-mini are left out: OpenAI shut both down on 23 October 2026.
    private static let fallbackLLMModels: [PluginModelInfo] = [
        PluginModelInfo(id: "gpt-5.5", displayName: "GPT-5.5"),
        PluginModelInfo(id: "gpt-4.1-mini", displayName: "GPT-4.1 Mini"),
        PluginModelInfo(id: "gpt-4.1", displayName: "GPT-4.1"),
        PluginModelInfo(id: "gpt-4o", displayName: "GPT-4o"),
        PluginModelInfo(id: "gpt-4o-mini", displayName: "GPT-4o Mini"),
    ]

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        _apiKey = host.loadSecret(key: Self.storageKeys.apiKey)
        #if !APPSTORE
        _oauthAccessToken = host.loadSecret(key: Self.storageKeys.oauthAccessToken)
        _oauthRefreshToken = host.loadSecret(key: Self.storageKeys.oauthRefreshToken)
        _oauthIDToken = host.loadSecret(key: Self.storageKeys.oauthIDToken)

        if let rawMode = host.userDefault(forKey: Self.storageKeys.authMode) as? String,
           let authMode = OpenAIAuthMode(rawValue: rawMode) {
            _authMode = authMode
        }
        #endif
        if let rawReasoningEffort = host.userDefault(forKey: Self.storageKeys.reasoningEffort) as? String,
           let reasoningEffort = OpenAIReasoningEffort(rawValue: rawReasoningEffort) {
            _reasoningEffort = reasoningEffort
        }

        _oauthAccountID = host.userDefault(forKey: Self.storageKeys.oauthAccountID) as? String
        _oauthPlanType = host.userDefault(forKey: Self.storageKeys.oauthPlanType) as? String
        _oauthExpiresAt = host.userDefault(forKey: Self.storageKeys.oauthExpiresAt) as? Date

        if let data = host.userDefault(forKey: Self.storageKeys.fetchedLLMModels) as? Data,
           let models = try? JSONDecoder().decode([OpenAIFetchedModel].self, from: data) {
            _fetchedLLMModels = models
        }
        if let data = host.userDefault(forKey: Self.storageKeys.fetchedChatGPTModels) as? Data,
           let cache = try? JSONDecoder().decode(OpenAIChatGPTModelCache.self, from: data),
           cache.accountID == _oauthAccountID {
            _fetchedChatGPTModels = cache.models
        }

        _selectedModelId = host.userDefault(forKey: Self.storageKeys.selectedModel) as? String
            ?? transcriptionModels.first?.id
        _selectedLLMModelId = host.userDefault(forKey: Self.storageKeys.selectedLLMModel) as? String
            ?? supportedModels.first?.id
        _selectedVoiceId = host.userDefault(forKey: Self.storageKeys.selectedVoice) as? String
            ?? OpenAITTSConfiguration.defaultVoiceId
        _ttsInstructions = host.userDefault(forKey: Self.storageKeys.ttsInstructions) as? String ?? ""
        _transcriptionContext = host.userDefault(forKey: Self.storageKeys.transcriptionContext) as? String ?? ""
        if let rawDelay = host.userDefault(forKey: Self.storageKeys.liveTranscriptionDelay) as? String,
           let delay = OpenAILiveTranscriptionDelay(rawValue: rawDelay) {
            _liveTranscriptionDelay = delay
        } else {
            _liveTranscriptionDelay = .low
        }
        _llmTemperatureModeRaw = host.userDefault(forKey: Self.storageKeys.llmTemperatureMode) as? String
            ?? PluginLLMTemperatureMode.providerDefault.rawValue
        _llmTemperatureValue = host.userDefault(forKey: Self.storageKeys.llmTemperatureValue) as? Double
            ?? 0.3

        normalizeSelectedLLMModel()
    }

    func deactivate() {
        host = nil
        #if !APPSTORE
        let server = loginServer.withLock { current in
            defer { current = nil }
            return current
        }
        if let server {
            Task { await server.stop() }
        }
        #endif
    }

    // MARK: - PluginAuthRoleStatusProviding

    func authStatus(for role: PluginAuthRole) -> PluginAuthRoleStatus {
        switch role {
        case .transcription:
            guard normalizedAPIKey != nil else {
                return .unavailable(
                    reason: _authMode == .chatGPT
                        ? Self.transcriptionRequiresAPIKeyReason
                        : "OpenAI transcription requires an OpenAI API key.",
                    requiredCredentialLabel: Self.openAIAPIKeyCredentialLabel
                )
            }
            return .available

        case .llm:
            guard isAvailable else {
                return .unavailable(
                    reason: _authMode == .chatGPT
                        ? "ChatGPT Login is not connected."
                        : Self.llmRequiresCredentialsReason,
                    requiredCredentialLabel: _authMode == .chatGPT
                        ? Self.chatGPTLoginCredentialLabel
                        : Self.apiKeyOrChatGPTCredentialLabel
                )
            }
            return .available

        case .tts:
            guard normalizedAPIKey != nil else {
                return .unavailable(
                    reason: _authMode == .chatGPT
                        ? Self.ttsRequiresAPIKeyReason
                        : "OpenAI text-to-speech requires an OpenAI API key.",
                    requiredCredentialLabel: Self.openAIAPIKeyCredentialLabel
                )
            }
            return .available
        }
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "openai" }
    #if APPSTORE
    var providerDisplayName: String { "OpenAI" }
    #else
    var providerDisplayName: String { "OpenAI / ChatGPT" }
    #endif

    var isConfigured: Bool {
        guard let key = _apiKey else { return false }
        return !key.isEmpty
    }

    var transcriptionModels: [PluginModelInfo] {
        OpenAITranscriptionModelCapability.available(at: currentDate()).map(\.modelInfo)
    }

    /// A saved model that OpenAI has shut down reads as GPT Transcribe. The saved setting stays.
    var selectedModelId: String? {
        _selectedModelId.map { currentModelId(forModelId: $0) ?? $0 }
    }

    func selectModel(_ modelId: String) {
        _selectedModelId = modelId
        host?.setUserDefault(modelId, forKey: Self.storageKeys.selectedModel)
    }

    /// The current model for a saved ID, so a workflow saved with a model OpenAI has shut down
    /// shows and saves GPT Transcribe. Nil for an ID OpenAI never offered here.
    @objc(currentModelIdForModelId:)
    func currentModelId(forModelId modelId: String) -> String? {
        OpenAITranscriptionModelCapability.current(for: modelId, at: currentDate())?.modelInfo.id
    }

    /// Only Whisper 1 translates, until OpenAI shuts it down.
    var supportsTranslation: Bool {
        OpenAITranscriptionModelCapability.available(at: currentDate()).contains { $0.supportsTranslation }
    }
    var supportsStreaming: Bool { true }
    var dictionaryTermsSupport: DictionaryTermsSupport { .supported }

    var supportedLanguages: [String] {
        [
            "af", "am", "ar", "as", "az", "ba", "be", "bg", "bn", "bo",
            "br", "bs", "ca", "cs", "cy", "da", "de", "el", "en", "es",
            "et", "eu", "fa", "fi", "fo", "fr", "gl", "gu", "ha", "haw",
            "he", "hi", "hr", "ht", "hu", "hy", "id", "is", "it", "ja",
            "jw", "ka", "kk", "km", "kn", "ko", "la", "lb", "ln", "lo",
            "lt", "lv", "mg", "mi", "mk", "ml", "mn", "mr", "ms", "mt",
            "my", "ne", "nl", "nn", "no", "oc", "pa", "pl", "ps", "pt",
            "ro", "ru", "sa", "sd", "si", "sk", "sl", "sn", "so", "sq",
            "sr", "su", "sv", "sw", "ta", "te", "tg", "th", "tk", "tl",
            "tr", "tt", "uk", "ur", "uz", "vi", "vo", "yi", "yo", "yue",
            "zh",
        ]
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }
        let capability = try selectedTranscriptionCapability()
        try validateTranslationRequest(translate, capability: capability)

        guard capability.isRealtime else {
            return OpenAIFileTranscriptionSession(
                transcribe: { [self] audio in
                    try await performTranscription(
                        audio: audio,
                        languageSelection: languageSelection,
                        translate: translate,
                        prompt: prompt,
                        dictionaryTermHints: dictionaryTermHints,
                        onProgress: { _ in true },
                        apiKeyOverride: apiKey,
                        capabilityOverride: capability
                    )
                },
                onProgress: onProgress
            )
        }

        return try await OpenAIRealtimeTranscriptionSession.connect(
            apiKey: apiKey,
            configuration: realtimeConfiguration(
                capability: capability,
                languageSelection: languageSelection,
                hostPrompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            ),
            onProgress: onProgress
        )
    }

    private func performTranscription(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        apiKeyOverride: String? = nil,
        capabilityOverride: OpenAITranscriptionModelCapability? = nil
    ) async throws -> PluginTranscriptionResult {
        guard let apiKey = apiKeyOverride ?? normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }
        let capability: OpenAITranscriptionModelCapability
        if let capabilityOverride {
            capability = capabilityOverride
        } else {
            capability = try selectedTranscriptionCapability()
        }
        try validateTranslationRequest(translate, capability: capability)

        switch capability.transport {
        case .legacyFile(let responseFormat):
            return try await transcriptionHelper.transcribeCompressedAudioWithWavFallback(
                audio: audio,
                apiKey: apiKey,
                modelName: capability.modelInfo.id,
                language: Self.legacyLanguage(from: languageSelection),
                translate: translate,
                prompt: prompt,
                requestTimeout: 30,
                responseFormat: responseFormat
            )

        case .contextAwareFile:
            return try await contextAwareFileTranscriptionClient.transcribe(
                audio: audio,
                apiKey: apiKey,
                modelID: capability.modelInfo.id,
                prompt: normalizedTranscriptionContext,
                keywords: Self.normalizedKeywords(from: dictionaryTermHints),
                languages: OpenAIRealtimeTranscriptionConfiguration.normalizedLanguages(
                    from: languageSelection
                )
            )

        case .legacyRealtime, .contextAwareRealtime:
            return try await transcribeRealtime(
                audio: audio,
                apiKey: apiKey,
                configuration: realtimeConfiguration(
                    capability: capability,
                    languageSelection: languageSelection,
                    hostPrompt: prompt,
                    dictionaryTermHints: dictionaryTermHints
                ),
                onProgress: onProgress
            )
        }
    }

    private func selectedTranscriptionCapability() throws -> OpenAITranscriptionModelCapability {
        guard let modelID = _selectedModelId else {
            throw PluginTranscriptionError.noModelSelected
        }
        guard let capability = OpenAITranscriptionModelCapability.current(for: modelID, at: currentDate()) else {
            throw PluginTranscriptionError.apiError(
                "Unsupported OpenAI transcription model: \(modelID)"
            )
        }
        return capability
    }

    private func validateTranslationRequest(
        _ translate: Bool,
        capability: OpenAITranscriptionModelCapability
    ) throws {
        guard !translate || capability.supportsTranslation else {
            throw PluginTranscriptionError.apiError("Translate requires Whisper 1.")
        }
    }

    private func realtimeConfiguration(
        capability: OpenAITranscriptionModelCapability,
        languageSelection: PluginLanguageSelection,
        hostPrompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) -> OpenAIRealtimeTranscriptionConfiguration {
        switch capability.transport {
        case .legacyRealtime:
            return OpenAIRealtimeTranscriptionConfiguration(
                modelID: capability.modelInfo.id,
                languageSelection: PluginLanguageSelection(
                    requestedLanguage: Self.legacyLanguage(from: languageSelection)
                ),
                prompt: hostPrompt,
                keywords: [],
                delay: nil
            )
        case .contextAwareRealtime:
            return OpenAIRealtimeTranscriptionConfiguration(
                modelID: capability.modelInfo.id,
                languageSelection: languageSelection,
                prompt: normalizedTranscriptionContext,
                keywords: Self.normalizedKeywords(from: dictionaryTermHints),
                delay: _liveTranscriptionDelay
            )
        case .legacyFile, .contextAwareFile:
            preconditionFailure("A file model cannot create a realtime configuration.")
        }
    }

    private static func legacyLanguage(from selection: PluginLanguageSelection) -> String? {
        OpenAIRealtimeTranscriptionConfiguration.normalizedLanguages(from: selection).first
    }

    private static func normalizedKeywords(
        from dictionaryTermHints: [PluginDictionaryTermHint]
    ) -> [String] {
        PluginDictionaryTerms.normalizedTermHints(from: dictionaryTermHints)
            .map(\.text)
            .filter { keyword in
                !keyword.contains("<")
                    && !keyword.contains(">")
                    && !keyword.contains("\r")
                    && !keyword.contains("\n")
            }
    }

    private var normalizedTranscriptionContext: String? {
        let context = _transcriptionContext.trimmingCharacters(in: .whitespacesAndNewlines)
        return context.isEmpty ? nil : context
    }

    // MARK: - LLMProviderPlugin

    var providerName: String { "OpenAI" }

    var isAvailable: Bool {
        switch _authMode {
        case .apiKey:
            return isConfigured
        case .chatGPT:
            return hasChatGPTCredentials
        }
    }

    var supportedModels: [PluginModelInfo] {
        if _authMode == .chatGPT {
            if !_fetchedChatGPTModels.isEmpty {
                return _fetchedChatGPTModels.map {
                    PluginModelInfo(id: $0.id, displayName: $0.displayName)
                }
            }
            return Self.chatGPTOAuthFallbackModels
        }
        if !_fetchedLLMModels.isEmpty {
            return _fetchedLLMModels.map { PluginModelInfo(id: $0.id, displayName: $0.id) }
        }
        return Self.fallbackLLMModels
    }

    func process(systemPrompt: String, userText: String, model: String?) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: .inheritProviderSetting,
            effort: nil
        )
    }

    func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        temperatureDirective: PluginLLMTemperatureDirective
    ) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: temperatureDirective,
            effort: nil
        )
    }

    // MARK: - LLMEffortControllableProvider

    // The plugin adopts only the effort protocol, not the temperature one: a
    // workflow temperature can't take effect for ChatGPT Login or most GPT-5
    // models (#987), so requests keep the plugin's temperature setting.

    /// A nil effort (the host's "Provider Default") uses the Reasoning Effort
    /// setting, or the model's default when the model doesn't offer it.
    func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        effort: String?
    ) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: .inheritProviderSetting,
            effort: effort
        )
    }

    /// The levels the model takes; empty for models without reasoning effort,
    /// so the host shows no effort picker for them.
    func supportedEfforts(for model: String?) -> [PluginLLMEffortInfo] {
        Self.supportedReasoningEfforts(for: resolvedLLMModelId(model)).map {
            PluginLLMEffortInfo(id: $0.rawValue, displayName: $0.localizedName)
        }
    }

    /// What a request without an explicit effort uses, for the host's
    /// "Provider Default" label.
    func defaultEffortId(for model: String?) -> String? {
        Self.effectiveReasoningEffort(_reasoningEffort, for: resolvedLLMModelId(model))?.rawValue
    }

    /// The model a workflow or fallback entry on "Provider Default" uses.
    @objc var preferredModelId: String? { _selectedLLMModelId }

    private func resolvedLLMModelId(_ model: String?) -> String {
        model ?? _selectedLLMModelId ?? supportedModels.first?.id ?? Self.fallbackLLMModels[0].id
    }

    private func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        temperatureDirective: PluginLLMTemperatureDirective,
        effort: String?
    ) async throws -> String {
        let modelId = resolvedLLMModelId(model)
        let reasoningEffort = Self.requestReasoningEffort(
            effort,
            preferred: _reasoningEffort,
            for: modelId
        )?.rawValue

        switch _authMode {
        case .apiKey:
            guard let apiKey = _apiKey, !apiKey.isEmpty else {
                throw PluginChatError.notConfigured
            }
            if Self.usesResponsesAPI(for: modelId) {
                return try await OpenAIResponsesClient(apiKey: apiKey).process(
                    systemPrompt: systemPrompt,
                    userText: userText,
                    model: modelId,
                    reasoningEffort: reasoningEffort,
                    temperature: resolvedTemperature(
                        for: modelId,
                        reasoningEffort: reasoningEffort,
                        temperatureDirective: temperatureDirective
                    )
                )
            }
            return try await chatHelper.process(
                apiKey: apiKey,
                model: modelId,
                systemPrompt: systemPrompt,
                userText: userText,
                maxOutputTokenParameter: Self.outputTokenParameter(for: modelId),
                reasoningEffort: reasoningEffort,
                temperature: resolvedTemperature(
                    for: modelId,
                    reasoningEffort: reasoningEffort,
                    temperatureDirective: temperatureDirective
                )
            )
        case .chatGPT:
            #if APPSTORE
            throw PluginChatError.notConfigured
            #else
            return try await processWithChatGPT(
                systemPrompt: systemPrompt,
                userText: userText,
                model: modelId,
                reasoningEffort: reasoningEffort
            )
            #endif
        }
    }

    func selectLLMModel(_ modelId: String) {
        _selectedLLMModelId = modelId
        host?.setUserDefault(modelId, forKey: Self.storageKeys.selectedLLMModel)
    }

    var selectedLLMModelId: String? { _selectedLLMModelId }
    fileprivate var reasoningEffort: OpenAIReasoningEffort { _reasoningEffort }
    fileprivate var llmTemperatureMode: PluginLLMTemperatureMode {
        PluginLLMTemperatureMode(rawValue: _llmTemperatureModeRaw) ?? .providerDefault
    }
    fileprivate var llmTemperatureValue: Double { _llmTemperatureValue }

    fileprivate func setReasoningEffort(_ effort: OpenAIReasoningEffort) {
        // The settings view writes the loaded value back when it appears.
        guard _reasoningEffort != effort else { return }
        _reasoningEffort = effort
        host?.setUserDefault(effort.rawValue, forKey: Self.storageKeys.reasoningEffort)
        // The host labels its "Provider Default" effort with defaultEffortId(for:).
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func setLLMTemperatureMode(_ mode: PluginLLMTemperatureMode) {
        _llmTemperatureModeRaw = mode.rawValue
        host?.setUserDefault(mode.rawValue, forKey: Self.storageKeys.llmTemperatureMode)
    }

    fileprivate func setLLMTemperatureValue(_ value: Double) {
        let clamped = min(max(value, 0.0), 2.0)
        _llmTemperatureValue = clamped
        host?.setUserDefault(clamped, forKey: Self.storageKeys.llmTemperatureValue)
    }

    // MARK: - TTSProviderPlugin

    var availableVoices: [PluginVoiceInfo] {
        OpenAITTSConfiguration.availableVoices
    }

    var selectedVoiceId: String? {
        _selectedVoiceId ?? OpenAITTSConfiguration.defaultVoiceId
    }

    var settingsSummary: String? {
        let voice = availableVoices.first { $0.id == selectedVoiceId }?.displayName
            ?? selectedVoiceId.flatMap { OpenAITTSConfiguration.retiredVoices[$0] }
            ?? selectedVoiceId
            ?? "Marin"
        return "Voice: \(voice); OpenAI"
    }

    func selectVoice(_ voiceId: String?) {
        _selectedVoiceId = voiceId ?? OpenAITTSConfiguration.defaultVoiceId
        host?.setUserDefault(_selectedVoiceId, forKey: Self.storageKeys.selectedVoice)
        host?.notifyCapabilitiesChanged()
    }

    func speak(_ request: TTSSpeakRequest) async throws -> any TTSPlaybackSession {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw OpenAIPluginError.apiError("TTS text is empty.")
        }

        guard text.count <= 4_000 else {
            throw OpenAIPluginError.apiError("Speech is limited to 4,000 characters.")
        }

        let voice = selectedVoiceId.flatMap { $0.isEmpty ? nil : $0 } ?? OpenAITTSConfiguration.defaultVoiceId
        if let message = OpenAITTSConfiguration.unavailableVoiceMessage(for: voice) {
            throw OpenAIPluginError.apiError(message)
        }

        let pcm = try await speechSynthesizer(apiKey, text, voice, _ttsInstructions)
        guard !pcm.isEmpty, pcm.count % MemoryLayout<Int16>.size == 0 else {
            throw OpenAIPluginError.apiError("Speech audio is empty or malformed.")
        }
        try Task.checkCancellation()

        let playback = OpenAIAVAudioPlayback()
        do {
            try playback.start(sampleRate: OpenAITTSConfiguration.sampleRate)
            let session = OpenAITTSPlaybackSession(task: nil, audioPlayback: playback)
            try playback.appendPCM16(pcm)
            playback.finishInput()
            return session
        } catch {
            playback.stop()
            throw error
        }
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(OpenAISettingsView(plugin: self))
    }

    // MARK: - Internal State

    fileprivate var authMode: OpenAIAuthMode { _authMode }
    fileprivate var hasChatGPTCredentials: Bool {
        guard let refreshToken = _oauthRefreshToken, !refreshToken.isEmpty else {
            return (_oauthAccessToken?.isEmpty == false)
        }
        return !refreshToken.isEmpty
    }

    fileprivate var chatGPTPlanType: String? { _oauthPlanType }
    fileprivate func supportedReasoningEfforts(for modelID: String) -> [OpenAIReasoningEffort] {
        Self.supportedReasoningEfforts(for: modelID)
    }

    fileprivate func effectiveReasoningEffort(for modelID: String) -> OpenAIReasoningEffort? {
        Self.effectiveReasoningEffort(_reasoningEffort, for: modelID)
    }

    fileprivate func supportsCustomTemperature(for modelID: String) -> Bool {
        let reasoningEffort = Self.effectiveReasoningEffort(_reasoningEffort, for: modelID)?.rawValue
        return Self.supportsCustomTemperature(for: modelID, reasoningEffort: reasoningEffort)
    }

    fileprivate func resolvedTemperature(
        for modelID: String,
        reasoningEffort: String?,
        temperatureDirective: PluginLLMTemperatureDirective
    ) -> Double? {
        switch temperatureDirective {
        case .providerDefault:
            return Self.chatCompletionTemperature(for: modelID, reasoningEffort: reasoningEffort)
        case .custom(let value):
            return Self.supportsCustomTemperature(for: modelID, reasoningEffort: reasoningEffort) ? value : nil
        case .inheritProviderSetting:
            switch llmTemperatureMode {
            case .providerDefault, .inheritProviderSetting:
                return Self.chatCompletionTemperature(for: modelID, reasoningEffort: reasoningEffort)
            case .custom:
                return Self.supportsCustomTemperature(for: modelID, reasoningEffort: reasoningEffort) ? _llmTemperatureValue : nil
            }
        }
    }

    fileprivate func setAuthMode(_ mode: OpenAIAuthMode) {
        _authMode = mode
        host?.setUserDefault(mode.rawValue, forKey: Self.storageKeys.authMode)
        normalizeSelectedLLMModel()
        host?.notifyCapabilitiesChanged()
    }

    func setApiKey(_ key: String) {
        _apiKey = key
        if let host {
            do {
                try host.storeSecret(key: Self.storageKeys.apiKey, value: key)
            } catch {
                print("[OpenAIPlugin] Failed to store API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func removeApiKey() {
        _apiKey = nil
        if let host {
            do {
                try host.storeSecret(key: Self.storageKeys.apiKey, value: "")
            } catch {
                print("[OpenAIPlugin] Failed to delete API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func validateApiKey(_ key: String) async -> Bool {
        await transcriptionHelper.validateApiKey(key)
    }

    fileprivate func setFetchedLLMModels(_ models: [OpenAIFetchedModel]) {
        _fetchedLLMModels = models
        if let data = try? JSONEncoder().encode(models) {
            host?.setUserDefault(data, forKey: Self.storageKeys.fetchedLLMModels)
        }
        normalizeSelectedLLMModel()
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func setFetchedChatGPTModels(_ models: [OpenAIChatGPTModel]) {
        _fetchedChatGPTModels = models
        let cache = OpenAIChatGPTModelCache(accountID: _oauthAccountID, models: models)
        if let data = try? JSONEncoder().encode(cache) {
            host?.setUserDefault(data, forKey: Self.storageKeys.fetchedChatGPTModels)
        }
        normalizeSelectedLLMModel()
        host?.notifyCapabilitiesChanged()
    }

    @discardableResult
    func refreshFetchedLLMModels() async -> [OpenAIFetchedModel] {
        guard _authMode == .apiKey else { return [] }
        let models = await fetchLLMModels()
        guard !models.isEmpty else { return [] }
        setFetchedLLMModels(models)
        return models
    }

    @discardableResult
    func refreshAvailableLLMModels() async -> [PluginModelInfo] {
        switch _authMode {
        case .apiKey:
            let models = await refreshFetchedLLMModels()
            return models.map { PluginModelInfo(id: $0.id, displayName: $0.id) }
        case .chatGPT:
            #if APPSTORE
            return []
            #else
            let models = await fetchChatGPTModels()
            guard !models.isEmpty else { return [] }
            setFetchedChatGPTModels(models)
            return models.map { PluginModelInfo(id: $0.id, displayName: $0.displayName) }
            #endif
        }
    }

    fileprivate func fetchLLMModels() async -> [OpenAIFetchedModel] {
        guard let apiKey = _apiKey, !apiKey.isEmpty,
              let url = URL(string: "https://api.openai.com/v1/models") else { return [] }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return [] }

            struct ModelsResponse: Decodable {
                let data: [OpenAIFetchedModel]
            }

            let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
            return decoded.data
                .filter { Self.isChatModel($0.id) }
                .sorted { $0.id < $1.id }
        } catch {
            return []
        }
    }

    #if !APPSTORE
    fileprivate func fetchChatGPTModels() async -> [OpenAIChatGPTModel] {
        do {
            let accessToken = try await validOAuthAccessToken()
            let request = try Self.makeChatGPTModelsRequest(
                accessToken: accessToken,
                accountID: _oauthAccountID,
                clientVersion: Self.chatGPTModelsClientVersion
            )
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                return []
            }

            let decoded = try JSONDecoder().decode(OpenAIChatGPTModelsResponse.self, from: data)
            let sortedModels = decoded.models.enumerated()
                .filter { !$0.element.id.isEmpty && $0.element.isVisibleInPicker }
                .sorted {
                    if $0.element.priority == $1.element.priority {
                        return $0.offset < $1.offset
                    }
                    return $0.element.priority < $1.element.priority
                }
                .map(\.element)

            var seenModelIDs = Set<String>()
            return sortedModels.filter { seenModelIDs.insert($0.id).inserted }
        } catch {
            return []
        }
    }

    nonisolated static func makeChatGPTModelsRequest(
        accessToken: String,
        accountID: String?,
        clientVersion: String
    ) throws -> URLRequest {
        guard var components = URLComponents(string: OpenAIOAuthConfig.codexModelsEndpoint) else {
            throw OpenAIPluginError.invalidURL(OpenAIOAuthConfig.codexModelsEndpoint)
        }
        components.queryItems = [
            URLQueryItem(name: "client_version", value: clientVersion),
        ]
        guard let url = components.url else {
            throw OpenAIPluginError.invalidURL(OpenAIOAuthConfig.codexModelsEndpoint)
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-ID")
        }
        request.timeoutInterval = 10
        return request
    }

    private static var chatGPTModelsClientVersion: String {
        let bundle = Bundle(for: OpenAIPlugin.self)
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "1.3.5"
    }
    #endif

    fileprivate var ttsInstructions: String { _ttsInstructions }

    fileprivate func setTTSInstructions(_ instructions: String) {
        _ttsInstructions = instructions
        host?.setUserDefault(instructions, forKey: Self.storageKeys.ttsInstructions)
    }

    var transcriptionContext: String { _transcriptionContext }

    func setTranscriptionContext(_ context: String) {
        _transcriptionContext = context
        host?.setUserDefault(context, forKey: Self.storageKeys.transcriptionContext)
    }

    var liveTranscriptionDelay: OpenAILiveTranscriptionDelay { _liveTranscriptionDelay }

    func setLiveTranscriptionDelay(_ delay: OpenAILiveTranscriptionDelay) {
        _liveTranscriptionDelay = delay
        host?.setUserDefault(delay.rawValue, forKey: Self.storageKeys.liveTranscriptionDelay)
    }

    func transcriptionModelUsesContextAwareHints(_ modelID: String) -> Bool {
        OpenAITranscriptionModelCapability.capability(for: modelID)?.usesContextAwareHints == true
    }

    func transcriptionModelIsRealtime(_ modelID: String) -> Bool {
        OpenAITranscriptionModelCapability.capability(for: modelID)?.isRealtime == true
    }

    func transcriptionModelSupportsTranslation(_ modelID: String) -> Bool {
        OpenAITranscriptionModelCapability.capability(for: modelID)?.supportsTranslation == true
    }

    private var normalizedAPIKey: String? {
        let trimmed = (_apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func transcribeRealtime(
        audio: AudioData,
        apiKey: String,
        configuration: OpenAIRealtimeTranscriptionConfiguration,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let session = try await OpenAIRealtimeTranscriptionSession.connect(
            apiKey: apiKey,
            configuration: configuration,
            onProgress: onProgress
        )

        let chunkSize = 1_600
        var offset = 0
        while offset < audio.samples.count {
            let end = min(offset + chunkSize, audio.samples.count)
            try await session.appendAudio(samples: Array(audio.samples[offset..<end]))
            offset = end
        }
        return try await session.finish()
    }

    #if !APPSTORE
    fileprivate func loginWithChatGPTInBrowser() async throws {
        let state = randomState()
        let pkce = generatePKCECodes()
        let server = OpenAILoopbackOAuthServer(expectedState: state)

        // A login the user gave up in the browser still holds the port.
        let abandonedServer = loginServer.withLock { current in
            defer { current = server }
            return current
        }
        defer {
            loginServer.withLock { current in
                if current === server { current = nil }
            }
        }
        await abandonedServer?.stop()
        try await server.start(port: OpenAIOAuthConfig.callbackPort)
        // Turned off or replaced by a newer login meanwhile: do not open the browser anymore.
        guard loginServer.withLock({ $0 === server }) else { throw CancellationError() }

        let authURL = buildOAuthAuthorizeURL(state: state, pkce: pkce)
        NSWorkspace.shared.open(authURL)

        let code = try await server.waitForCode()
        let tokens = try await exchangeAuthorizationCode(code, pkce: pkce)
        storeOAuthTokens(tokens)
    }

    fileprivate func importCodexLogin() throws {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex")
            .appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: url) else {
            throw OpenAIOAuthError.codexAuthMissing
        }

        struct CodexAuthStore: Decodable {
            struct Tokens: Decodable {
                let access_token: String
                let refresh_token: String
                let id_token: String?
                let account_id: String?
            }

            let tokens: Tokens
        }

        let store = try JSONDecoder().decode(CodexAuthStore.self, from: data)
        let imported = OpenAIOAuthTokenResponse(
            id_token: store.tokens.id_token,
            access_token: store.tokens.access_token,
            refresh_token: store.tokens.refresh_token,
            expires_in: nil
        )
        storeOAuthTokens(imported, preferredAccountID: store.tokens.account_id)
    }
    #endif

    fileprivate func clearChatGPTLogin() {
        _oauthAccessToken = nil
        _oauthRefreshToken = nil
        _oauthIDToken = nil
        _oauthAccountID = nil
        _oauthPlanType = nil
        _oauthExpiresAt = nil
        _fetchedChatGPTModels = []

        if let host {
            do {
                try host.storeSecret(key: Self.storageKeys.oauthAccessToken, value: "")
                try host.storeSecret(key: Self.storageKeys.oauthRefreshToken, value: "")
                try host.storeSecret(key: Self.storageKeys.oauthIDToken, value: "")
            } catch {
                print("[OpenAIPlugin] Failed to clear OAuth tokens: \(error)")
            }

            host.setUserDefault(nil, forKey: Self.storageKeys.oauthAccountID)
            host.setUserDefault(nil, forKey: Self.storageKeys.oauthPlanType)
            host.setUserDefault(nil, forKey: Self.storageKeys.oauthExpiresAt)
            host.setUserDefault(nil, forKey: Self.storageKeys.fetchedChatGPTModels)
            normalizeSelectedLLMModel()
            host.notifyCapabilitiesChanged()
        }
    }

    private func normalizeSelectedLLMModel() {
        let availableIDs = Set(supportedModels.map(\.id))
        guard let selected = _selectedLLMModelId, availableIDs.contains(selected) else {
            let fallback = supportedModels.first?.id
            _selectedLLMModelId = fallback
            host?.setUserDefault(fallback, forKey: Self.storageKeys.selectedLLMModel)
            return
        }
    }

    #if !APPSTORE
    private func storeOAuthTokens(_ tokens: OpenAIOAuthTokenResponse, preferredAccountID: String? = nil) {
        let metadata = extractOAuthMetadata(from: tokens)
        let nextAccountID = preferredAccountID ?? metadata.accountID
        let accountChanged = _oauthAccountID != nextAccountID
        if accountChanged {
            _fetchedChatGPTModels = []
            host?.setUserDefault(nil, forKey: Self.storageKeys.fetchedChatGPTModels)
        }

        _oauthAccessToken = tokens.access_token
        _oauthRefreshToken = tokens.refresh_token
        _oauthIDToken = tokens.id_token
        _oauthAccountID = nextAccountID
        _oauthPlanType = metadata.planType
        _oauthExpiresAt = metadata.expiresAt ?? Date().addingTimeInterval(Double(tokens.expires_in ?? 3600))

        if let host {
            do {
                try host.storeSecret(key: Self.storageKeys.oauthAccessToken, value: tokens.access_token)
                try host.storeSecret(key: Self.storageKeys.oauthRefreshToken, value: tokens.refresh_token)
                try host.storeSecret(key: Self.storageKeys.oauthIDToken, value: tokens.id_token ?? "")
            } catch {
                print("[OpenAIPlugin] Failed to store OAuth tokens: \(error)")
            }
            host.setUserDefault(_oauthAccountID, forKey: Self.storageKeys.oauthAccountID)
            host.setUserDefault(_oauthPlanType, forKey: Self.storageKeys.oauthPlanType)
            host.setUserDefault(_oauthExpiresAt, forKey: Self.storageKeys.oauthExpiresAt)
            normalizeSelectedLLMModel()
            host.notifyCapabilitiesChanged()
        }
    }

    private func validOAuthAccessToken() async throws -> String {
        if let accessToken = _oauthAccessToken,
           let expiresAt = _oauthExpiresAt,
           expiresAt.timeIntervalSinceNow > 60 {
            return accessToken
        }

        guard let refreshToken = _oauthRefreshToken, !refreshToken.isEmpty else {
            throw OpenAIOAuthError.missingCredentials
        }

        let refreshed = try await refreshOAuthToken(refreshToken)
        storeOAuthTokens(refreshed, preferredAccountID: _oauthAccountID)
        return refreshed.access_token
    }

    private func processWithChatGPT(
        systemPrompt: String,
        userText: String,
        model: String,
        reasoningEffort: String?
    ) async throws -> String {
        let accessToken = try await validOAuthAccessToken()
        let endpoint = URL(string: OpenAIOAuthConfig.codexAPIEndpoint)!

        let instructions = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "You are a helpful assistant."
            : systemPrompt

        let requestBody: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": userText,
                        ],
                    ],
                ],
            ],
            "store": false,
            "stream": true,
        ]

        var mutableRequestBody = requestBody
        if let reasoningEffort {
            mutableRequestBody["reasoning"] = ["effort": reasoningEffort]
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let accountID = _oauthAccountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: mutableRequestBody)

        let (data, response) = try await PluginHTTPClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginChatError.networkError("Invalid response")
        }

        switch httpResponse.statusCode {
        case 200:
            break
        case 401:
            throw PluginChatError.invalidApiKey
        case 429:
            throw PluginChatError.rateLimitOrQuota(from: data)
        default:
            throw PluginChatError.apiError(parseChatGPTErrorMessage(from: data, statusCode: httpResponse.statusCode))
        }

        if let text = parseChatGPTResponseText(from: data) {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        throw OpenAIOAuthError.responseParsingFailed
    }

    private func parseChatGPTErrorMessage(from data: Data, statusCode: Int) -> String {
        let fallback = "HTTP \(statusCode)"

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return fallback
        }

        if let detail = json["detail"] as? String, !detail.isEmpty {
            return detail
        }

        if let error = json["error"] as? [String: Any],
           let apiMessage = error["message"] as? String,
           !apiMessage.isEmpty {
            return apiMessage
        }

        if let message = json["message"] as? String, !message.isEmpty {
            return message
        }

        return fallback
    }

    private func parseChatGPTResponseText(from data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return parseChatGPTEventStreamText(from: data)
        }

        if let outputText = json["output_text"] as? String, !outputText.isEmpty {
            return outputText
        }

        if let choices = json["choices"] as? [[String: Any]],
           let first = choices.first,
           let message = first["message"] as? [String: Any] {
            if let content = message["content"] as? String, !content.isEmpty {
                return content
            }
            if let blocks = message["content"] as? [[String: Any]] {
                let text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
                if !text.isEmpty { return text }
            }
        }

        if let output = json["output"] as? [[String: Any]] {
            for item in output {
                if let content = item["content"] as? [[String: Any]] {
                    let text = content.compactMap { block in
                        (block["text"] as? String) ?? ((block["content"] as? [String: Any])?["text"] as? String)
                    }.joined(separator: "\n")
                    if !text.isEmpty { return text }
                }
            }
        }

        return nil
    }

    private func parseChatGPTEventStreamText(from data: Data) -> String? {
        guard let stream = String(data: data, encoding: .utf8) else {
            return nil
        }

        var deltaBuffer = ""
        var completedParts: [String] = []

        for rawLine in stream.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard line.hasPrefix("data: ") else { continue }

            let payload = String(line.dropFirst(6))
            guard payload != "[DONE]",
                  let payloadData = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
                  let type = json["type"] as? String else {
                continue
            }

            switch type {
            case "response.output_text.delta":
                if let delta = json["delta"] as? String {
                    deltaBuffer.append(delta)
                }
            case "response.output_text.done":
                if let text = json["text"] as? String, !text.isEmpty {
                    completedParts.append(text)
                }
            case "response.content_part.done":
                if let part = json["part"] as? [String: Any],
                   let text = part["text"] as? String,
                   !text.isEmpty {
                    completedParts.append(text)
                }
            default:
                continue
            }
        }

        if !deltaBuffer.isEmpty {
            return deltaBuffer
        }

        let completedText = completedParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return completedText.isEmpty ? nil : completedText
    }
    #endif

    private static let chatPrefixes = ["gpt-", "o1-", "o3-", "o4-", "chatgpt-"]
    private static let excludeSuffixes = ["-transcribe", "-tts", "-embedding", "-realtime", "-search"]
    private static let excludeContains = ["dall-e", "whisper", "tts-", "text-embedding", "audio-preview", "gpt-image"]

    nonisolated static func isChatModel(_ id: String) -> Bool {
        let lowered = id.lowercased()
        guard chatPrefixes.contains(where: { lowered.hasPrefix($0) }) else { return false }
        if excludeSuffixes.contains(where: { lowered.hasSuffix($0) }) { return false }
        if excludeContains.contains(where: { lowered.contains($0) }) { return false }
        return true
    }

    /// Chat Completions deprecated `max_tokens`, and reasoning models reject it
    /// with HTTP 400. Only GPT-3.5, GPT-4, ChatGPT-4o and fine-tuned models keep
    /// the parameter they were always sent, so a model family the plugin does
    /// not know yet gets the one every current model accepts.
    nonisolated static func outputTokenParameter(for modelID: String) -> String {
        let lowered = modelID.lowercased()
        let legacyPrefixes = ["gpt-3.5", "gpt-4", "chatgpt-", "ft:"]
        return legacyPrefixes.contains(where: { lowered.hasPrefix($0) })
            ? "max_tokens"
            : "max_completion_tokens"
    }

    /// GPT-6 Astra, Luna and Sol, GPT-6.1 Sol and Terra, GPT-6.2 Astra and Sol,
    /// their snapshots and `-healthcare` variants, and the GPT-6 models that
    /// follow them. They are reasoning models like GPT-5 and take the same path.
    nonisolated static func isGPT6Model(_ modelID: String) -> Bool {
        let lowered = modelID.lowercased()
        return lowered == "gpt-6" || lowered.hasPrefix("gpt-6-") || lowered.hasPrefix("gpt-6.")
    }

    nonisolated static func supportsReasoningEffort(for modelID: String) -> Bool {
        !supportedReasoningEfforts(for: modelID).isEmpty
    }

    nonisolated static func supportedReasoningEfforts(for modelID: String) -> [OpenAIReasoningEffort] {
        // Keep this matrix aligned with the per-model values in
        // https://developers.openai.com/api/docs/guides/reasoning.
        let lowered = modelID.lowercased()
        guard !lowered.contains("-chat") else { return [] }

        if isGPT6Model(lowered) {
            // Checked against the API on 8 December 2026: every GPT-6 model
            // takes "low" to "max", but only GPT-6 Luna, GPT-6 Sol and GPT-6.1
            // Terra take "none". GPT-6 Astra, GPT-6.1 Sol and GPT-6.2 reject it
            // with HTTP 400, so a saved "none" falls back to the default there.
            let modelsTakingNone = ["gpt-6-luna", "gpt-6-sol", "gpt-6.1-terra"]
            let takesNone = modelsTakingNone.contains { lowered == $0 || lowered.hasPrefix($0 + "-") }
            return takesNone
                ? [.none, .low, .medium, .high, .xhigh, .max]
                : [.low, .medium, .high, .xhigh, .max]
        }

        if lowered.hasPrefix("gpt-5.6") {
            return [.none, .low, .medium, .high, .xhigh, .max]
        }

        if lowered.hasPrefix("gpt-5.5-pro")
            || lowered.hasPrefix("gpt-5.4-pro")
            || lowered.hasPrefix("gpt-5.2-pro") {
            return [.medium, .high, .xhigh]
        }

        if lowered.hasPrefix("gpt-5-pro") {
            return [.high]
        }

        if lowered.hasPrefix("gpt-5.3-codex")
            || lowered.hasPrefix("gpt-5.2-codex")
            || lowered.hasPrefix("gpt-5.1-codex-max") {
            return [.low, .medium, .high, .xhigh]
        }

        if lowered.contains("codex") {
            return [.low, .medium, .high]
        }

        if lowered.hasPrefix("gpt-5.5")
            || lowered.hasPrefix("gpt-5.4")
            || lowered.hasPrefix("gpt-5.2") {
            return [.none, .low, .medium, .high, .xhigh]
        }

        if lowered.hasPrefix("gpt-5.1") {
            return [.none, .low, .medium, .high]
        }

        if lowered.hasPrefix("gpt-5") {
            return [.minimal, .low, .medium, .high]
        }

        if lowered.hasPrefix("o1-mini")
            || lowered.hasPrefix("o1-preview")
            || lowered.hasPrefix("o1-pro")
            || lowered.hasPrefix("o3-pro") {
            return []
        }

        if lowered.hasPrefix("o1")
            || lowered.hasPrefix("o3")
            || lowered.hasPrefix("o4") {
            return [.low, .medium, .high]
        }

        return []
    }

    nonisolated static func defaultReasoningEffort(for modelID: String) -> OpenAIReasoningEffort? {
        let lowered = modelID.lowercased()
        let supported = supportedReasoningEfforts(for: modelID)
        guard !supported.isEmpty else { return nil }

        if lowered.hasPrefix("gpt-5.5-pro") || lowered.hasPrefix("gpt-5-pro") {
            return .high
        }

        if (lowered.hasPrefix("gpt-5.4") && !lowered.hasPrefix("gpt-5.4-pro"))
            || (lowered.hasPrefix("gpt-5.2") && !lowered.hasPrefix("gpt-5.2-pro") && !lowered.contains("codex"))
            || (lowered.hasPrefix("gpt-5.1") && !lowered.contains("codex")) {
            return OpenAIReasoningEffort.none
        }

        return supported.contains(.medium) ? .medium : supported[0]
    }

    nonisolated static func effectiveReasoningEffort(
        _ preferred: OpenAIReasoningEffort,
        for modelID: String
    ) -> OpenAIReasoningEffort? {
        let supported = supportedReasoningEfforts(for: modelID)
        if supported.contains(preferred) {
            return preferred
        }
        return defaultReasoningEffort(for: modelID)
    }

    /// The effort a request sends: a workflow's effort when the model takes it,
    /// otherwise the Reasoning Effort setting as `effectiveReasoningEffort`
    /// resolves it. Nil for models without reasoning effort.
    nonisolated static func requestReasoningEffort(
        _ requested: String?,
        preferred: OpenAIReasoningEffort,
        for modelID: String
    ) -> OpenAIReasoningEffort? {
        if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines),
           let effort = OpenAIReasoningEffort(rawValue: requested),
           supportedReasoningEfforts(for: modelID).contains(effort) {
            return effort
        }
        return effectiveReasoningEffort(preferred, for: modelID)
    }

    nonisolated static var localizationBundle: Bundle {
#if SWIFT_PACKAGE
        .module
#else
        Bundle(for: OpenAIPlugin.self)
#endif
    }

    nonisolated static func usesResponsesAPI(for modelID: String) -> Bool {
        modelID.lowercased().hasPrefix("gpt-5") || isGPT6Model(modelID)
    }

    nonisolated static func supportsCustomTemperature(for modelID: String, reasoningEffort: String?) -> Bool {
        chatCompletionTemperature(for: modelID, reasoningEffort: reasoningEffort) != nil
    }

    nonisolated static func chatCompletionTemperature(for modelID: String, reasoningEffort: String?) -> Double? {
        let lowered = modelID.lowercased()
        // GPT-6 models keep the provider default temperature at every effort,
        // so the plugin never sends one. The API rejects a custom temperature
        // unless the effort is "none", which most GPT-6 models do not take.
        if isGPT6Model(lowered) {
            return nil
        }
        if lowered.hasPrefix("gpt-5") {
            let supportsTemperatureAtNone = lowered.hasPrefix("gpt-5.1")
                || lowered.hasPrefix("gpt-5.2")
            return supportsTemperatureAtNone && reasoningEffort == OpenAIReasoningEffort.none.rawValue
                ? 0.3
                : nil
        }
        return 0.3
    }
}

// MARK: - Fetched Model

struct OpenAIFetchedModel: Codable, Sendable {
    let id: String
    let owned_by: String?

    enum CodingKeys: String, CodingKey {
        case id
        case owned_by
    }

    init(id: String, owned_by: String?) {
        self.id = id
        self.owned_by = owned_by
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        owned_by = try container.decodeIfPresent(String.self, forKey: .owned_by)
    }
}

struct OpenAIChatGPTModel: Codable, Sendable {
    let id: String
    let displayName: String
    let priority: Int
    let visibility: String?

    var isVisibleInPicker: Bool {
        visibility?.lowercased() == "list" || visibility == nil
    }

    enum CodingKeys: String, CodingKey {
        case id = "slug"
        case displayName = "display_name"
        case priority
        case visibility
    }

    init(
        id: String,
        displayName: String,
        priority: Int,
        visibility: String?
    ) {
        self.id = id
        self.displayName = displayName
        self.priority = priority
        self.visibility = visibility
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedDisplayName = try container.decodeIfPresent(String.self, forKey: .displayName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let decodedDisplayName, !decodedDisplayName.isEmpty {
            displayName = decodedDisplayName
        } else {
            displayName = id
        }
        priority = try container.decodeIfPresent(Int.self, forKey: .priority) ?? Int.max
        visibility = try container.decodeIfPresent(String.self, forKey: .visibility)
    }
}

private struct OpenAIChatGPTModelsResponse: Decodable, Sendable {
    let models: [OpenAIChatGPTModel]
}

struct OpenAIChatGPTModelCache: Codable, Sendable {
    let accountID: String?
    let models: [OpenAIChatGPTModel]
}

// MARK: - Settings View

enum OpenAIAPIKeyField {
    /// Offer Remove only while the field shows the stored key (or is empty), so an edited key gets Save and can replace it.
    /// A failed validation keeps Save available so the key can be retried.
    static func showsRemove(storedKey: String?, input: String, validationResult: Bool?) -> Bool {
        let storedKey = storedKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return !storedKey.isEmpty && (input.isEmpty || input == storedKey) && validationResult != false
    }
}

private struct OpenAISettingsView: View {
    let plugin: OpenAIPlugin
    @State private var authMode: OpenAIAuthMode = .apiKey
    @State private var apiKeyInput = ""
    @State private var isValidating = false
    @State private var validationResult: Bool?
    @State private var showApiKey = false
    @State private var selectedModel: String = ""
    @State private var selectedLLMModel: String = ""
    @State private var selectedVoiceId: String = ""
    @State private var ttsInstructions: String = ""
    @State private var transcriptionContext: String = ""
    @State private var liveTranscriptionDelay: OpenAILiveTranscriptionDelay = .low
    @State private var selectedReasoningEffort: OpenAIReasoningEffort = .medium
    @State private var llmTemperatureMode: PluginLLMTemperatureMode = .providerDefault
    @State private var llmTemperatureValue: Double = 0.3
    @State private var isAdvancedExpanded = false
    @State private var fetchedLLMModels: [OpenAIFetchedModel] = []
    @State private var isRefreshingLLMModels = false
    @State private var llmRefreshMessage: String?
    #if !APPSTORE
    @State private var oauthBusy = false
    @State private var oauthStatusMessage: String?
    @State private var oauthErrorMessage: String?
    #endif
    private let bundle = Bundle(for: OpenAIPlugin.self)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if APPSTORE
            apiKeySection
            #else
            VStack(alignment: .leading, spacing: 8) {
                Text("Connection Method", bundle: bundle)
                    .font(.headline)

                Picker(String(localized: "Connection Method", bundle: bundle), selection: $authMode) {
                    Text("API Key", bundle: bundle).tag(OpenAIAuthMode.apiKey)
                    Text("ChatGPT Login", bundle: bundle).tag(OpenAIAuthMode.chatGPT)
                }
                .pickerStyle(.segmented)
                .onChange(of: authMode) {
                    plugin.setAuthMode(authMode)
                    selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
                    syncReasoningEffortWithSelectedModel()
                    llmRefreshMessage = nil
                    oauthErrorMessage = nil
                    oauthStatusMessage = nil
                    if plugin.isAvailable {
                        refreshLLMModels(showStatus: false)
                    }
                }
            }

            if authMode == .apiKey {
                apiKeySection
            } else {
                chatGPTSection
            }
            #endif

            if plugin.isConfigured {
                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Transcription Model", bundle: bundle)
                        .font(.headline)

                    Picker(String(localized: "Transcription Model", bundle: bundle), selection: $selectedModel) {
                        ForEach(plugin.transcriptionModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedModel) {
                        // Showing the current model for a saved one OpenAI has shut down
                        // must not replace the saved setting.
                        guard selectedModel != plugin.selectedModelId else { return }
                        plugin.selectModel(selectedModel)
                    }

                    if !plugin.transcriptionModelSupportsTranslation(selectedModel) {
                        Text("Translate requires Whisper 1.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if plugin.transcriptionModelUsesContextAwareHints(selectedModel) {
                        Text("Transcription Context", bundle: bundle)
                            .font(.subheadline.weight(.medium))

                        TextField(
                            String(
                                localized: "Describe the recording topic, setting, or relevant context.",
                                bundle: bundle
                            ),
                            text: $transcriptionContext,
                            axis: .vertical
                        )
                        .lineLimit(3...6)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: transcriptionContext) {
                            plugin.setTranscriptionContext(transcriptionContext)
                        }
                        .accessibilityLabel(Text("Transcription Context", bundle: bundle))

                        Text("Language hints and dictionary terms are added automatically.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if plugin.transcriptionModelIsRealtime(selectedModel)
                        && plugin.transcriptionModelUsesContextAwareHints(selectedModel) {
                        Picker(String(localized: "Live Transcription Delay", bundle: bundle), selection: $liveTranscriptionDelay) {
                            ForEach(OpenAILiveTranscriptionDelay.allCases, id: \.self) { delay in
                                Text(LocalizedStringKey(delay.displayName), bundle: bundle).tag(delay)
                            }
                        }
                        .onChange(of: liveTranscriptionDelay) {
                            plugin.setLiveTranscriptionDelay(liveTranscriptionDelay)
                        }

                        Text("Lower delay shows partial text sooner; higher delay gives the model more audio context.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if plugin.transcriptionModelIsRealtime(selectedModel) {
                        Text("Realtime transcription streams 24 kHz PCM through OpenAI's Realtime API.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()
                ttsSection
            }

            if plugin.isAvailable {
                Divider()
                llmSection
            }
        }
        .padding()
        .onAppear {
            authMode = plugin.authMode
            if let key = plugin._apiKey, !key.isEmpty {
                apiKeyInput = key
            }
            selectedModel = plugin.selectedModelId ?? plugin.transcriptionModels.first?.id ?? ""
            selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
            selectedVoiceId = plugin.selectedVoiceId ?? OpenAITTSConfiguration.defaultVoiceId
            ttsInstructions = plugin.ttsInstructions
            transcriptionContext = plugin.transcriptionContext
            liveTranscriptionDelay = plugin.liveTranscriptionDelay
            syncReasoningEffortWithSelectedModel()
            llmTemperatureMode = plugin.llmTemperatureMode
            llmTemperatureValue = plugin.llmTemperatureValue
            fetchedLLMModels = plugin._fetchedLLMModels
            if plugin.isAvailable {
                refreshLLMModels(showStatus: false)
            }
        }
    }

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("API Key", bundle: bundle)
                .font(.headline)

            HStack(spacing: 8) {
                if showApiKey {
                    TextField("API Key", text: $apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .accessibilityLabel(Text("API Key", bundle: bundle))
                } else {
                    SecureField("API Key", text: $apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("API Key", bundle: bundle))
                }

                Button {
                    showApiKey.toggle()
                } label: {
                    Image(systemName: showApiKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(showApiKey ? Text("Hide API key", bundle: bundle) : Text("Show API key", bundle: bundle))

                if OpenAIAPIKeyField.showsRemove(
                    storedKey: plugin._apiKey,
                    input: apiKeyInput,
                    validationResult: validationResult
                ) {
                    Button(String(localized: "Remove", bundle: bundle)) {
                        apiKeyInput = ""
                        validationResult = nil
                        plugin.removeApiKey()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .foregroundStyle(.red)
                    .accessibilityLabel(Text("Remove API key", bundle: bundle))
                } else {
                    Button(String(localized: "Save", bundle: bundle)) {
                        saveApiKey()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel(Text("Save API key", bundle: bundle))
                }
            }
            // Lock the row until the result arrives so it always describes the key in the field.
            .disabled(isValidating)

            if isValidating {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text("Validating...", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let result = validationResult {
                HStack(spacing: 4) {
                    Image(systemName: result ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(result ? .green : .red)
                        .accessibilityHidden(true)
                    Text(result ? String(localized: "Valid API Key", bundle: bundle) : String(localized: "Invalid API Key", bundle: bundle))
                        .font(.caption)
                        .foregroundStyle(result ? .green : .red)
                }
            }

            Text("API keys are stored securely in the Keychain", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onChange(of: apiKeyInput) {
            validationResult = nil
        }
    }

    #if !APPSTORE
    private var chatGPTSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("ChatGPT Login", bundle: bundle)
                .font(.headline)

            Text("Use your existing ChatGPT Plus/Pro or Codex login for prompt processing. Transcription and text-to-speech still require an API key.", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button(String(localized: "Sign In In Browser", bundle: bundle)) {
                    startBrowserLogin()
                }
                .buttonStyle(.borderedProminent)
                .disabled(oauthBusy)

                Button(String(localized: "Import Codex Login", bundle: bundle)) {
                    importCodexLogin()
                }
                .buttonStyle(.bordered)
                .disabled(oauthBusy)

                if plugin.hasChatGPTCredentials {
                    Button(String(localized: "Remove", bundle: bundle)) {
                        plugin.clearChatGPTLogin()
                        oauthStatusMessage = nil
                        oauthErrorMessage = nil
                    }
                    .buttonStyle(.bordered)
                    .foregroundStyle(.red)
                    .disabled(oauthBusy)
                    .accessibilityLabel(Text("Remove ChatGPT login", bundle: bundle))
                }
            }

            if oauthBusy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for OpenAI login...", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if plugin.hasChatGPTCredentials {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text("ChatGPT login connected", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }

            if let plan = plugin.chatGPTPlanType, !plan.isEmpty {
                Text(String(localized: "Connected plan: \(plan)", bundle: bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let oauthStatusMessage, !oauthStatusMessage.isEmpty {
                Text(oauthStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let oauthErrorMessage, !oauthErrorMessage.isEmpty {
                Text(oauthErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
    #endif

    private var ttsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Text-to-Speech Voice", bundle: bundle)
                .font(.headline)

            Picker(String(localized: "Text-to-Speech Voice", bundle: bundle), selection: $selectedVoiceId) {
                ForEach(plugin.availableVoices, id: \.id) { voice in
                    Text(voice.displayName).tag(voice.id)
                }
                // A saved voice the realtime model rejects stays selected until the user picks another one.
                if let retiredVoice = OpenAITTSConfiguration.retiredVoices[selectedVoiceId] {
                    Text("\(retiredVoice) (not available)", bundle: bundle).tag(selectedVoiceId)
                }
            }
            .labelsHidden()
            .onChange(of: selectedVoiceId) {
                plugin.selectVoice(selectedVoiceId)
            }

            if OpenAITTSConfiguration.retiredVoices[selectedVoiceId] != nil {
                Text("OpenAI no longer offers this voice. Choose another voice.", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField(String(localized: "Voice instructions", bundle: bundle), text: $ttsInstructions)
                .textFieldStyle(.roundedBorder)
                .onChange(of: ttsInstructions) {
                    plugin.setTTSInstructions(ttsInstructions)
                }
                .accessibilityLabel(Text("Voice instructions", bundle: bundle))
        }
    }

    private var llmSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LLM Model", bundle: bundle)
                    .font(.headline)

                Spacer()

                Button {
                    refreshLLMModels(showStatus: true)
                } label: {
                    if isRefreshingLLMModels {
                        Label(String(localized: "Refreshing", bundle: bundle), systemImage: "arrow.clockwise")
                    } else {
                        Label(String(localized: "Refresh", bundle: bundle), systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRefreshingLLMModels)
                .accessibilityLabel(Text("Refresh LLM models", bundle: bundle))
            }

            Picker(String(localized: "LLM Model", bundle: bundle), selection: $selectedLLMModel) {
                ForEach(plugin.supportedModels, id: \.id) { model in
                    Text(model.displayName).tag(model.id)
                }
            }
            .labelsHidden()
            .onChange(of: selectedLLMModel) {
                plugin.selectLLMModel(selectedLLMModel)
                syncReasoningEffortWithSelectedModel()
            }

            if authMode == .chatGPT {
                Text("ChatGPT login uses the supported ChatGPT/Codex model list. Use API Key mode for the full OpenAI API catalog.", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if fetchedLLMModels.isEmpty {
                Text("Using default models. Press Refresh to fetch all available models.", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isRefreshingLLMModels {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Refreshing OpenAI models...", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let llmRefreshMessage, !llmRefreshMessage.isEmpty {
                Text(llmRefreshMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !supportedReasoningEfforts.isEmpty || authMode == .apiKey {
                Divider()
                DisclosureGroup(
                    String(localized: "Advanced", bundle: bundle),
                    isExpanded: $isAdvancedExpanded
                ) {
                    advancedLLMSettings
                        .padding(.top, 8)
                }
            }
        }
    }

    private var supportedReasoningEfforts: [OpenAIReasoningEffort] {
        plugin.supportedReasoningEfforts(for: selectedLLMModel)
    }

    private var advancedLLMSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !supportedReasoningEfforts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Picker(String(localized: "Reasoning Effort", bundle: bundle), selection: $selectedReasoningEffort) {
                        ForEach(supportedReasoningEfforts, id: \.self) { effort in
                            Text(LocalizedStringKey(effort.localizedKey), bundle: bundle).tag(effort)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: selectedReasoningEffort) {
                        plugin.setReasoningEffort(selectedReasoningEffort)
                    }

                    Text("Controls how much thinking time the model spends before answering.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("Applies when a workflow leaves effort on Provider Default. Higher levels are slower and use more output tokens.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if authMode == .apiKey {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(String(localized: "Temperature Mode", bundle: bundle), selection: $llmTemperatureMode) {
                        Text("Provider Default", bundle: bundle).tag(PluginLLMTemperatureMode.providerDefault)
                        Text("Custom", bundle: bundle).tag(PluginLLMTemperatureMode.custom)
                    }
                    .onChange(of: llmTemperatureMode) {
                        plugin.setLLMTemperatureMode(llmTemperatureMode)
                    }

                    if llmTemperatureMode == .custom {
                        HStack {
                            Text("Temperature", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(llmTemperatureValue, format: .number.precision(.fractionLength(2)))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        Slider(value: $llmTemperatureValue, in: 0...2, step: 0.1)
                            .onChange(of: llmTemperatureValue) {
                                plugin.setLLMTemperatureValue(llmTemperatureValue)
                            }
                            .accessibilityLabel(Text("Temperature", bundle: bundle))
                    }

                    if llmTemperatureMode == .custom,
                       !plugin.supportsCustomTemperature(for: selectedLLMModel) {
                        Text("Custom temperature is ignored for the selected model and reasoning effort.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func syncReasoningEffortWithSelectedModel() {
        selectedReasoningEffort = plugin.effectiveReasoningEffort(for: selectedLLMModel) ?? .medium
    }

    private func saveApiKey() {
        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }

        // A first key is stored right away because a key can fail the /v1/models check and still transcribe.
        // A replacement is stored only once validated so a mistyped paste can't overwrite a working key.
        let replacesStoredKey = plugin._apiKey?.isEmpty == false
        if !replacesStoredKey {
            plugin.setApiKey(trimmedKey)
        }

        func showResult(_ isValid: Bool) {
            isValidating = false
            // A focused field may still take typing while the row is disabled, so only label the key it still shows.
            validationResult = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedKey ? isValid : nil
        }

        isValidating = true
        validationResult = nil
        Task {
            let isValid = await plugin.validateApiKey(trimmedKey)
            if isValid {
                if replacesStoredKey {
                    plugin.setApiKey(trimmedKey)
                }
                let models = await plugin.refreshFetchedLLMModels()
                await MainActor.run {
                    showResult(true)
                    if !models.isEmpty {
                        fetchedLLMModels = models
                        selectedLLMModel = plugin.selectedLLMModelId ?? models.first?.id ?? selectedLLMModel
                        syncReasoningEffortWithSelectedModel()
                    }
                }
            } else {
                await MainActor.run {
                    showResult(false)
                }
            }
        }
    }

    private func refreshLLMModels(showStatus: Bool) {
        guard plugin.isAvailable, !isRefreshingLLMModels else { return }
        isRefreshingLLMModels = true
        if showStatus {
            llmRefreshMessage = nil
        }
        Task {
            let models = await plugin.refreshAvailableLLMModels()
            await MainActor.run {
                isRefreshingLLMModels = false
                if !models.isEmpty {
                    fetchedLLMModels = plugin._fetchedLLMModels
                    selectedLLMModel = plugin.selectedLLMModelId ?? models.first?.id ?? selectedLLMModel
                    syncReasoningEffortWithSelectedModel()
                    if showStatus {
                        if authMode == .apiKey {
                            llmRefreshMessage = String(localized: "Fetched \(models.count) OpenAI API models.", bundle: bundle)
                        } else {
                            llmRefreshMessage = String(localized: "Updated ChatGPT/Codex model list.", bundle: bundle)
                        }
                    }
                } else if showStatus {
                    llmRefreshMessage = String(localized: "Could not refresh models. Keeping the current list.", bundle: bundle)
                }
            }
        }
    }

    #if !APPSTORE
    private func startBrowserLogin() {
        oauthBusy = true
        oauthStatusMessage = String(localized: "Complete the OpenAI login in your browser. TypeWhisper will finish the connection automatically.", bundle: bundle)
        oauthErrorMessage = nil

        Task {
            do {
                try await plugin.loginWithChatGPTInBrowser()
                await MainActor.run {
                    oauthBusy = false
                    oauthStatusMessage = String(localized: "ChatGPT login connected.", bundle: bundle)
                    selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
                    syncReasoningEffortWithSelectedModel()
                    refreshLLMModels(showStatus: false)
                }
            } catch is CancellationError {
                // A newer login took over, or the plugin was turned off.
                await MainActor.run {
                    oauthBusy = false
                    oauthStatusMessage = nil
                }
            } catch {
                await MainActor.run {
                    oauthBusy = false
                    oauthStatusMessage = nil
                    oauthErrorMessage = error.localizedDescription
                }
            }
        }
    }

    private func importCodexLogin() {
        oauthErrorMessage = nil
        oauthStatusMessage = nil

        do {
            try plugin.importCodexLogin()
            oauthStatusMessage = String(localized: "Imported your existing Codex login.", bundle: bundle)
            selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
            syncReasoningEffortWithSelectedModel()
            refreshLLMModels(showStatus: false)
        } catch {
            oauthErrorMessage = error.localizedDescription
        }
    }
    #endif
}

// MARK: - Utilities

private struct URLSearchParams {
    let values: [String: String]

    init(_ values: [String: String]) {
        self.values = values
    }

    var data: Data {
        var components = URLComponents()
        components.queryItems = values.map { URLQueryItem(name: $0.key, value: $0.value) }
        return Data((components.percentEncodedQuery ?? "").utf8)
    }
}

private extension Data {
    init?(base64URLString: String) {
        var normalized = base64URLString
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        let remainder = normalized.count % 4
        if remainder != 0 {
            normalized += String(repeating: "=", count: 4 - remainder)
        }

        self.init(base64Encoded: normalized)
    }

    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
