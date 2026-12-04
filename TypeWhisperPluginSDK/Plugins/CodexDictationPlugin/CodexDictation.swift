import Foundation

struct CodexCredentials: Sendable {
    let token: String
    let accountID: String?

    static func authURL(environment: [String: String], home: URL) throws -> URL {
        guard let override = environment["CODEX_HOME"], !override.isEmpty else {
            return home.appendingPathComponent(".codex/auth.json")
        }
        // Codex resolves non-empty overrides relative to the working directory and
        // treats invalid overrides as errors instead of falling back to another account.
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let directory = URL(fileURLWithPath: override, isDirectory: true, relativeTo: cwd)
            .absoluteURL.resolvingSymlinksInPath()
        guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw CodexDictationError.invalidCodexHome
        }
        return directory.appendingPathComponent("auth.json")
    }

    static func load() throws -> Self {
        try load(from: authURL(environment: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser))
    }

    static func load(from url: URL) throws -> Self {
        let file = url.resolvingSymlinksInPath()
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: file) else { throw CodexDictationError.signInRequired }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1_048_577), data.count <= 1_048_576 else {
            throw CodexDictationError.signInRequired
        }
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> Self {
        struct Store: Decodable {
            struct Tokens: Decodable {
                let access_token: String
                let account_id: String?
            }
            let auth_mode: String?
            let tokens: Tokens?

            enum CodingKeys: String, CodingKey {
                case auth_mode, tokens, OPENAI_API_KEY, personal_access_token, bedrock_api_key, bedrock_access_keys
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                tokens = try container.decodeIfPresent(Tokens.self, forKey: .tokens)
                if let mode = try container.decodeIfPresent(String.self, forKey: .auth_mode) {
                    auth_mode = mode
                } else {
                    let otherCredentials: [CodingKeys] = [.OPENAI_API_KEY, .personal_access_token, .bedrock_api_key, .bedrock_access_keys]
                    let hasOtherCredentials = try otherCredentials.contains { key in
                        guard container.contains(key) else { return false }
                        return try !container.decodeNil(forKey: key)
                    }
                    auth_mode = hasOtherCredentials ? nil : "chatgpt"
                }
            }
        }
        // Managed ChatGPT OAuth is stored on disk. The official chatgptAuthTokens
        // mode is ephemeral (external tokens); it is not a file-backed login.
        guard let store = try? JSONDecoder().decode(Store.self, from: data),
              store.auth_mode == "chatgpt", let tokens = store.tokens,
              isHeaderValue(tokens.access_token) else { throw CodexDictationError.signInRequired }
        let accountID = tokens.account_id.flatMap { isHeaderValue($0) ? $0 : nil }
        return Self(token: tokens.access_token, accountID: accountID)
    }

    private static func isHeaderValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

enum CodexDictationError: LocalizedError, Equatable {
    case consentRequired, invalidCodexHome, signInRequired, signInExpired, accessDenied, rateLimited
    case noAudio, audioTooLarge, translationUnavailable, invalidResponse, http(Int)

    var errorDescription: String? {
        switch self {
        case .consentRequired: "Allow audio uploads in Codex Dictation settings first."
        case .invalidCodexHome: "CODEX_HOME does not point to a folder TypeWhisper can access. Fix it or remove the override."
        case .signInRequired: "Sign in to Codex with ChatGPT using a file-backed login, then check your sign-in again."
        case .signInExpired: "Your Codex sign-in was rejected. Sign in again with codex login, then retry."
        case .accessDenied: "ChatGPT did not allow dictation for this account."
        case .rateLimited: "ChatGPT is limiting dictation requests. Try again later."
        case .noAudio: "There is no recorded audio to transcribe."
        case .audioTooLarge: "This recording is too large for Codex Dictation. Try a shorter one."
        case .translationUnavailable: "Codex Dictation transcribes in the spoken language; it does not translate."
        case .invalidResponse: "ChatGPT did not return a valid transcript."
        case .http(let code): "ChatGPT dictation failed (HTTP \(code))."
        }
    }
}

struct CodexDictationClient: Sendable {
    static let endpoint = URL(string: "https://chatgpt.com/backend-api/transcribe")!
    static let responseLimit = 64 * 1024
    // Local cap for the private beta, not a claim about an upstream limit.
    static let audioLimit = 20_000_000
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
    }()

    func transcribe(wav: Data, credentials: CodexCredentials, attempt: String) async throws -> String {
        let request = try Self.request(wav: wav, credentials: credentials)
        let logger = DictationDiagnostics.transcription
        logger.notice("upload_start attempt=\(attempt, privacy: .public)")
        let (bytes, response) = try await Self.session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw CodexDictationError.invalidResponse }
        logger.notice("upload_response attempt=\(attempt, privacy: .public) status=\(http.statusCode, privacy: .public)")
        try Self.checkStatus(http.statusCode)
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.responseLimit else { throw CodexDictationError.invalidResponse }
            data.append(byte)
        }
        return try Self.transcript(from: data)
    }

    // Match Codex backend-client's recorded dictation body: one file, no language, model, or prompt.
    static func request(wav: Data, credentials: CodexCredentials, boundary: String = UUID().uuidString) throws -> URLRequest {
        guard !wav.isEmpty else { throw CodexDictationError.noAudio }
        guard wav.count <= audioLimit else { throw CodexDictationError.audioTooLarge }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(credentials.token)", forHTTPHeaderField: "Authorization")
        request.setValue(credentials.accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        request.setValue("TypeWhisperCodexDictation/\(DictationDiagnostics.version)", forHTTPHeaderField: "User-Agent")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        return request
    }

    static func checkStatus(_ code: Int) throws {
        switch code {
        case 200..<300: break
        case 401: throw CodexDictationError.signInExpired
        case 403: throw CodexDictationError.accessDenied
        case 429: throw CodexDictationError.rateLimited
        default: throw CodexDictationError.http(code)
        }
    }

    static func transcript(from data: Data) throws -> String {
        struct Transcript: Decodable { let text: String }
        guard data.count <= responseLimit, let decoded = try? JSONDecoder().decode(Transcript.self, from: data) else {
            throw CodexDictationError.invalidResponse
        }
        return decoded.text
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
