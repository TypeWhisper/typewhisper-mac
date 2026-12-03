import Foundation
import os
import SwiftUI
import TypeWhisperPluginSDK

/// How dictations are transcribed.
enum FishAudioTranscriptionMode: String, CaseIterable, Sendable {
    /// Dictations with a live preview stream to Transcribe Stream 2, which also
    /// writes the final text. Recordings and files go to Transcribe 2 Pro.
    case live
    /// Every recording goes to Transcribe 2 Pro after it stops.
    case batch
}

enum FishAudioKeyStorageError: LocalizedError {
    case hostUnavailable

    var errorDescription: String? {
        switch self {
        case .hostUnavailable:
            "Fish Audio is not connected to TypeWhisper."
        }
    }
}

// MARK: - Plugin Entry Point

@objc(FishAudioPlugin)
public final class FishAudioPlugin: NSObject,
    TranscriptionEnginePlugin,
    LanguageHintTranscriptionEnginePlugin,
    DictionaryTermsCapabilityProviding,
    DictionaryTermsBudgetProviding,
    LiveLanguageHintTranscriptionCapablePlugin,
    LiveTranscriptionModelSupportProviding,
    LiveTranscriptionProgressModeProviding,
    TranscriptPreviewFallbackPolicyProviding,
    @unchecked Sendable
{
    public static var pluginId: String { "com.typewhisper.fish-audio" }
    public static var pluginName: String { "Fish Audio" }

    static let transcriptionModeKey = "transcriptionMode"

    /// The model for recordings and files. 5.74 % WER in English and 7.64 % in
    /// German in TypeWhisper's benchmark (TypeWhisper/typewhisper-benchmark#38).
    static let batchModelId = "transcribe-2-pro"
    static let batchModelName = "Transcribe 2 Pro"
    /// The model for live dictation.
    static let streamModelId = "transcribe-stream-2"

    /// The languages Fish Audio's speech-to-text labels (`language_code` in the
    /// realtime reference). Transcribe 2 Pro takes more, but these are the ones
    /// both models know.
    static let supportedLanguageCodes = [
        "ar", "zh", "cs", "da", "nl", "en", "fi", "fr", "de", "el", "hi", "hu", "id", "it", "ja",
        "ko", "mk", "ms", "fa", "pl", "pt", "ro", "ru", "es", "sv", "tl", "th", "tr", "vi",
    ]

    typealias LiveSocketFactory = @Sendable (URLRequest) -> any FishAudioLiveSocket

    private let lock = NSRecursiveLock()
    private var _host: HostServices?
    private var _transcriptionMode = FishAudioTranscriptionMode.live
    private let liveSocketFactory: LiveSocketFactory
    private let batchRetryDelays: [Duration]
    private let logger = Logger(subsystem: "com.typewhisper.fish-audio", category: "Plugin")

    private var host: HostServices? {
        get { lock.withLock { _host } }
        set { lock.withLock { _host = newValue } }
    }

    public var apiKey: String {
        host?.loadSecret(key: "api-key") ?? ""
    }

    public override init() {
        liveSocketFactory = { request in URLSessionFishAudioLiveSocket(request: request) }
        batchRetryDelays = FishAudioAPIClient.retryDelays
        super.init()
    }

    init(liveSocketFactory: @escaping LiveSocketFactory, batchRetryDelays: [Duration] = FishAudioAPIClient.retryDelays) {
        self.liveSocketFactory = liveSocketFactory
        self.batchRetryDelays = batchRetryDelays
        super.init()
    }

    public func activate(host: HostServices) {
        lock.withLock {
            _host = host
            _transcriptionMode = (host.userDefault(forKey: Self.transcriptionModeKey) as? String)
                .flatMap(FishAudioTranscriptionMode.init(rawValue:)) ?? .live
        }
    }

    public func deactivate() {
        lock.withLock { _host = nil }
    }

    public var settingsView: AnyView? {
        AnyView(FishAudioSettingsView(plugin: self))
    }

    /// Stores `key` in the Keychain; throws when it could not, so the settings
    /// show the error instead of a saved key.
    func setApiKey(_ key: String) throws {
        try storeApiKey(key)
    }

    /// Deletes the key; throws when the Keychain kept it.
    func clearApiKey() throws {
        try storeApiKey("")
    }

    private func storeApiKey(_ key: String) throws {
        guard let host else {
            logger.error("Failed to store API key: host services not active")
            throw FishAudioKeyStorageError.hostUnavailable
        }
        do {
            try host.storeSecret(key: "api-key", value: key)
        } catch {
            logger.error("Failed to store API key: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        host.notifyCapabilitiesChanged()
    }

    /// Checks a key without transcribing anything, through the account's API
    /// credit, which needs a valid key.
    func validateApiKey(_ key: String) async throws -> Bool {
        try await FishAudioAPIClient(apiKey: key).validateKey()
    }

    // MARK: - Identity & TranscriptionEnginePlugin

    public var providerId: String { "fish-audio" }
    public var providerDisplayName: String { "Fish Audio" }
    public var isConfigured: Bool { !apiKey.isEmpty }

    public var transcriptionModels: [PluginModelInfo] {
        guard !apiKey.isEmpty else { return [] }
        return [
            PluginModelInfo(
                id: Self.batchModelId,
                displayName: Self.batchModelName,
                languageCount: Self.supportedLanguageCodes.count
            ),
        ]
    }

    /// One model: live dictations use Transcribe Stream 2 in the Live mode.
    public var selectedModelId: String? { Self.batchModelId }

    public func selectModel(_ modelId: String) {}

    var transcriptionMode: FishAudioTranscriptionMode { lock.withLock { _transcriptionMode } }

    func setTranscriptionMode(_ mode: FishAudioTranscriptionMode) {
        let changed = lock.withLock {
            guard _transcriptionMode != mode else { return false }
            _transcriptionMode = mode
            return true
        }
        guard changed else { return }
        host?.setUserDefault(mode.rawValue, forKey: Self.transcriptionModeKey)
        host?.notifyCapabilitiesChanged()
    }

    public var supportsTranslation: Bool { false }

    /// Dictations stream through live sessions; finished audio goes to
    /// Transcribe 2 Pro, which is faster than replaying it in real time.
    public var supportsStreaming: Bool { supportsLiveTranscriptionSession(forModelId: nil) }

    public var supportedLanguages: [String] { Self.supportedLanguageCodes }

    public var dictionaryTermsSupport: DictionaryTermsSupport { .supported }

    /// Transcribe 2 Pro's `keyterms` limits. The 1,000 characters keep the list
    /// under its 1,024 tokens also for Chinese and Japanese terms; live sessions
    /// take the first 100 terms of up to 32 characters.
    public var dictionaryTermsBudget: DictionaryTermsBudget {
        FishAudioKeyterms.budget
    }

    // MARK: - Live Sessions

    public func supportsLiveTranscriptionSession(forModelId modelId: String?) -> Bool {
        transcriptionMode == .live
    }

    /// Committed turns and the draft of the open one make up the whole transcript.
    public var liveTranscriptionProgressMode: LiveTranscriptionProgressMode { .completeSnapshot }

    /// The After recording mode shows no preview, so it costs what the recording
    /// costs instead of sending the last seconds again every few seconds.
    public var allowsTranscriptPreviewFallback: Bool { transcriptionMode == .live }

    public func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            onProgress: onProgress
        )
    }

    public func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        let apiKey = self.apiKey
        guard !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        guard supportsLiveTranscriptionSession(forModelId: nil) else {
            throw PluginTranscriptionError.apiError("Live transcription is off in the Fish Audio settings")
        }
        try PluginHTTPClient.ensureNetworkAccessIsAllowed()

        let request = FishAudioStreamRequest(
            languageHints: FishAudioLanguages.codes(for: languageSelection),
            terms: FishAudioKeyterms.streamTerms(from: FishAudioKeyterms.terms(fromPrompt: prompt))
        )
        do {
            return try await connectLiveSession(apiKey: apiKey, request: request, onProgress: onProgress)
        } catch let rejection as FishAudioConfigRejection {
            guard !request.terms.isEmpty else {
                throw PluginTranscriptionError.apiError(rejection.message)
            }
            // A dictionary term Fish Audio does not take should not cost the
            // live preview.
            logger.warning("Live settings refused with dictionary terms, retrying without: \(rejection.message, privacy: .public)")
            do {
                return try await connectLiveSession(
                    apiKey: apiKey,
                    request: FishAudioStreamRequest(languageHints: request.languageHints, terms: []),
                    onProgress: onProgress
                )
            } catch let rejection as FishAudioConfigRejection {
                throw PluginTranscriptionError.apiError(rejection.message)
            }
        }
    }

    private func connectLiveSession(
        apiKey: String,
        request: FishAudioStreamRequest,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> FishAudioLiveTranscriptionSession {
        try await FishAudioLiveTranscriptionSession.connect(
            socket: liveSocketFactory(FishAudioAPIClient.realtimeRequest(apiKey: apiKey)),
            request: request,
            onProgress: onProgress
        )
    }

    // MARK: - Transcription

    /// Recordings, files and dictations without a live session go to
    /// Transcribe 2 Pro, in pieces of up to ten minutes.
    public func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt
        )
    }

    public func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        let apiKey = self.apiKey
        guard !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        let client = FishAudioAPIClient(apiKey: apiKey, retryDelays: batchRetryDelays)
        let codes = FishAudioLanguages.codes(for: languageSelection)
        // Transcribe 2 Pro takes one language; with several it detects the language.
        let language = codes.count == 1 ? codes[0] : nil
        let keyterms = FishAudioKeyterms.terms(fromPrompt: prompt)
        return try await PluginAudioChunking.transcribe(audio) { chunk in
            try await client.transcribe(audio: chunk, language: language, keyterms: keyterms)
        }
    }

    public func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(audio: audio, language: language, translate: translate, prompt: prompt)
    }
}

// MARK: - Languages

enum FishAudioLanguages {
    /// The two-letter codes Fish Audio knows from `selection`: the requested
    /// language, or else the hints. Empty means automatic detection.
    static func codes(for selection: PluginLanguageSelection) -> [String] {
        if let requested = selection.requestedLanguage.flatMap(code(for:)) {
            return [requested]
        }
        var codes: [String] = []
        for hint in selection.languageHints {
            if let code = code(for: hint), !codes.contains(code) {
                codes.append(code)
            }
        }
        return codes
    }

    /// `de` for `de`, `de-DE` or `de_AT`; nil for a language Fish Audio does not list.
    static func code(for language: String) -> String? {
        let base = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map(String.init) ?? ""
        return FishAudioPlugin.supportedLanguageCodes.contains(base) ? base : nil
    }
}

// MARK: - Dictionary Terms

enum FishAudioKeyterms {
    static let budget = DictionaryTermsBudget(
        maxTerms: 128,
        maxCharsPerTerm: 50,
        maxWordsPerTerm: 8,
        maxTotalChars: 1_000
    )
    /// `context.terms` of a live session.
    static let maximumStreamTermCount = 100
    static let maximumStreamTermLength = 32

    private static let forbiddenCharacters = CharacterSet(charactersIn: ",\\<>[]{}").union(.controlCharacters)
    private static let reservedPrefixes = ["style:", "format:", "verbatim:", "tags:", "language hint:", "glossary:"]

    /// The dictionary terms in `prompt` that Transcribe 2 Pro takes, within its
    /// limits. Fish Audio refuses the whole request for one bad term, so terms
    /// it would refuse are left out.
    static func terms(fromPrompt prompt: String?) -> [String] {
        var seen = Set<String>()
        let accepted = PluginDictionaryTerms.terms(fromPrompt: prompt).filter { term in
            guard term.rangeOfCharacter(from: forbiddenCharacters) == nil,
                  !reservedPrefixes.contains(where: { term.lowercased().hasPrefix($0) }) else {
                return false
            }
            // Fish Audio also counts case and width variants as repeats.
            let key = term.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            return seen.insert(key).inserted
        }
        return PluginDictionaryTerms.clippedTerms(from: accepted, budget: budget)
    }

    static func streamTerms(from terms: [String]) -> [String] {
        Array(terms.filter { $0.count <= maximumStreamTermLength }.prefix(maximumStreamTermCount))
    }
}

// MARK: - Live Request

/// The settings of one Transcribe Stream 2 session.
struct FishAudioStreamRequest: Sendable, Equatable {
    /// `language_hints`; empty when the model detects the language.
    let languageHints: [String]
    /// `context.terms`.
    let terms: [String]

    /// The `config` message: push-to-talk dictation with manual turn detection
    /// (the turn ends when the audio does), live drafts, and plain text without
    /// speaker markers or sound cues.
    var config: MessagePackValue {
        var config: [String: MessagePackValue] = [
            "type": "config",
            "audio": [
                "format": "pcm_s16le",
                "sample_rate": .int(Int64(FishAudioLiveTranscriptionSession.sampleRate)),
                "channels": 1,
            ],
            "turn_detection": ["mode": "manual"],
            "results": [
                "drafts": true,
                "diarize": false,
                "tag_audio_events": false,
            ],
        ]
        if !languageHints.isEmpty {
            config["language_hints"] = .array(languageHints.map(MessagePackValue.string))
        }
        if !terms.isEmpty {
            config["context"] = ["terms": .array(terms.map(MessagePackValue.string))]
        }
        return .map(config)
    }
}

// MARK: - API Client

struct FishAudioAPIClient: Sendable {
    static let batchURL = URL(string: "https://api.fish.audio/v1/asr")!
    static let realtimeURL = URL(string: "wss://api.fish.audio/v1/asr/realtime")!
    static let creditURL = URL(string: "https://api.fish.audio/wallet/self/api-credit")!

    /// Waits before the second and third attempt after a 429 (the account's
    /// limit of parallel requests, without Retry-After) or a 5xx. Fish Audio
    /// bills no failed request.
    static let retryDelays: [Duration] = [.seconds(1), .seconds(3)]

    static let noCreditMessage = "Your Fish Audio account has no API credit left. Add credit at fish.audio."
    static let concurrencyLimitMessage = "Fish Audio's limit of parallel requests for your account is reached. Try again in a moment."
    static let serviceBusyMessage = "Fish Audio is busy right now. Try again in a moment."

    let apiKey: String
    var retryDelays: [Duration] = Self.retryDelays

    private static let logger = Logger(subsystem: "com.typewhisper.fish-audio", category: "API")

    static func realtimeRequest(apiKey: String) -> URLRequest {
        var request = URLRequest(url: realtimeURL)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        // The header selects the model; without it Fish Audio uses Transcribe Stream 1.
        request.setValue(FishAudioPlugin.streamModelId, forHTTPHeaderField: "model")
        return request
    }

    /// One `POST /v1/asr` with Transcribe 2 Pro. `diarize=false` and
    /// `tag_audio_events=false` keep speaker markers such as `<|speaker:0|>`
    /// and cues such as `[typing sound]` out of the text.
    static func batchRequest(
        upload: PluginAudioUploadFile,
        apiKey: String,
        language: String?,
        keyterms: [String]
    ) -> URLRequest {
        let boundary = "TypeWhisper-\(UUID().uuidString)"
        var request = URLRequest(url: batchURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        // The header selects the model; a missing or misspelled one silently
        // falls back to Transcribe 1.
        request.setValue(FishAudioPlugin.batchModelId, forHTTPHeaderField: "model")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // Fish Audio recommends a long timeout; long files take a while.
        request.timeoutInterval = 300

        var body = Data()
        body.appendMultipartFile(
            boundary: boundary,
            name: "audio",
            filename: upload.filename,
            contentType: upload.contentType,
            data: upload.data
        )
        if let language {
            body.appendMultipartField(boundary: boundary, name: "language", value: language)
        }
        body.appendMultipartField(boundary: boundary, name: "diarize", value: "false")
        body.appendMultipartField(boundary: boundary, name: "tag_audio_events", value: "false")
        for term in keyterms {
            body.appendMultipartField(boundary: boundary, name: "keyterms", value: term)
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        request.httpBody = body
        return request
    }

    func transcribe(audio: AudioData, language: String?, keyterms: [String]) async throws -> PluginTranscriptionResult {
        try await PluginAudioUploadEncoder.withCompressedM4AUploadWavFallback(from: audio) { upload in
            try await transcribe(upload: upload, language: language, keyterms: keyterms)
        }
    }

    private func transcribe(upload: PluginAudioUploadFile, language: String?, keyterms: [String]) async throws -> PluginTranscriptionResult {
        var keyterms = keyterms
        var retries = 0
        while true {
            let request = Self.batchRequest(upload: upload, apiKey: apiKey, language: language, keyterms: keyterms)
            let (data, response) = try await PluginHTTPClient.data(
                for: request,
                resourceTimeout: Self.uploadResourceTimeout(forUploadOf: request.httpBody?.count ?? 0)
            )
            guard let httpResponse = response as? HTTPURLResponse else {
                throw PluginTranscriptionError.networkError("No response from Fish Audio")
            }

            // A dictionary term Fish Audio does not take fails the whole request;
            // the text without terms is better than none.
            if httpResponse.statusCode == 400, !keyterms.isEmpty, Self.errorCode(from: data) == "invalid_parameter" {
                Self.logger.warning("Request refused with dictionary terms, retrying without: \(Self.errorMessage(from: data, response: httpResponse), privacy: .public)")
                keyterms = []
                continue
            }
            if Self.isRetryable(httpResponse.statusCode), retries < retryDelays.count {
                Self.logger.warning("HTTP \(httpResponse.statusCode), retrying in \(retryDelays[retries], privacy: .public)")
                try await Task.sleep(for: retryDelays[retries])
                retries += 1
                continue
            }

            try Self.check(httpResponse, data: data, preservesRawResponseForUploadRetry: true)
            return try Self.parseTranscription(data, fallbackLanguage: language)
        }
    }

    static func isRetryable(_ statusCode: Int) -> Bool {
        statusCode == 429 || (500...504).contains(statusCode)
    }

    /// The SDK sends an upload that timed out or lost its connection a second
    /// time on its shared session, and Fish Audio may already have transcribed
    /// and billed the first one. With a resource timeout above the shared
    /// session's 600 s, every upload gets a session of its own, which does not
    /// send it again. `PluginHTTPClient.dataSentOnce` does that directly, but
    /// TypeWhisper 1.8.3 does not have it.
    static func uploadResourceTimeout(forUploadOf byteCount: Int) -> TimeInterval {
        max(PluginHTTPClient.resourceTimeout(forUploadOf: byteCount), 660)
    }

    static func parseTranscription(_ data: Data, fallbackLanguage: String?) throws -> PluginTranscriptionResult {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PluginTranscriptionError.apiError("Failed to parse the Fish Audio response")
        }
        let text = (json["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let detected = (json["language_code"] as? String).flatMap { $0.isEmpty ? nil : $0.lowercased() }
        return PluginTranscriptionResult(text: text, detectedLanguage: detected ?? fallbackLanguage)
    }

    func validateKey() async throws -> Bool {
        var request = URLRequest(url: Self.creditURL)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20

        let (data, response) = try await PluginHTTPClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.networkError("No response from Fish Audio")
        }
        switch httpResponse.statusCode {
        case 200..<300:
            return true
        case 401, 403:
            return false
        default:
            try Self.check(httpResponse, data: data)
            return true
        }
    }

    static func check(_ response: HTTPURLResponse, data: Data, preservesRawResponseForUploadRetry: Bool = false) throws {
        switch response.statusCode {
        case 200..<300:
            return
        case 401, 403:
            throw PluginTranscriptionError.invalidApiKey
        case 402:
            throw PluginTranscriptionError.apiError(noCreditMessage)
        case 413:
            throw PluginTranscriptionError.fileTooLarge
        case 429:
            throw PluginTranscriptionError.apiError(concurrencyLimitMessage)
        default:
            let error = PluginTranscriptionError.apiError(errorMessage(from: data, response: response))
            guard preservesRawResponseForUploadRetry else { throw error }
            // Lets the upload encoder retry with WAV when Fish Audio cannot read the M4A.
            throw PluginAudioUploadHTTPFailure(
                statusCode: response.statusCode,
                responseData: data,
                underlyingError: error
            )
        }
    }

    /// Fish Audio's errors carry `message` and, for request errors, a `code`
    /// such as `audio_too_long`.
    static func errorMessage(from data: Data, response: HTTPURLResponse) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = json["message"] as? String, !message.isEmpty {
            return PluginHTTPErrorBodyFormatter.summary(from: message)
        }
        let body = PluginHTTPErrorBodyFormatter.summary(from: data, response: response)
        return "HTTP \(response.statusCode): \(body)"
    }

    static func errorCode(from data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["code"] as? String
    }
}

private extension Data {
    mutating func appendMultipartField(boundary: String, name: String, value: String) {
        append(Data("--\(boundary)\r\n".utf8))
        append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
        append(Data("\(value)\r\n".utf8))
    }

    mutating func appendMultipartFile(boundary: String, name: String, filename: String, contentType: String, data: Data) {
        append(Data("--\(boundary)\r\n".utf8))
        append(Data("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".utf8))
        append(Data("Content-Type: \(contentType)\r\n\r\n".utf8))
        append(data)
        append(Data("\r\n".utf8))
    }
}

// MARK: - Settings View

struct FishAudioSettingsView: View {
    let plugin: FishAudioPlugin
    @State private var apiKeyInput = ""
    @State private var showApiKey = false
    @State private var isValidating = false
    @State private var validationResult: Bool?
    /// Why the Keychain did not take the last Save or Remove.
    @State private var storageErrorMessage: String?
    @State private var transcriptionMode = FishAudioTranscriptionMode.live
    @State private var hasApiKey = false
    /// Changes with every Save and Remove, so a key check that finishes after
    /// either cannot save its key again.
    @State private var keyRequestId = UUID()
    private let bundle = Bundle(for: FishAudioPlugin.self)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Fish Audio", bundle: bundle)
                .font(.headline)
            Text("Cloud speech recognition with Fish Audio: Transcribe 2 Pro for recordings and files, Transcribe Stream 2 for live dictation. Needs an API key from Fish Audio.", bundle: bundle)
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            apiKeySection

            if hasApiKey {
                Divider()
                transcriptionSection
            }
        }
        .padding()
        .onAppear {
            apiKeyInput = plugin.apiKey
            hasApiKey = !plugin.apiKey.isEmpty
            transcriptionMode = plugin.transcriptionMode
        }
    }

    // MARK: API Key

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("API Key", bundle: bundle)
                .font(.subheadline)
                .fontWeight(.medium)

            HStack {
                if showApiKey {
                    TextField(String(localized: "API key from fish.audio", bundle: bundle), text: $apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("API Key", bundle: bundle))
                } else {
                    SecureField(String(localized: "API key from fish.audio", bundle: bundle), text: $apiKeyInput)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("API Key", bundle: bundle))
                }

                Button(action: { showApiKey.toggle() }) {
                    Image(systemName: showApiKey ? "eye.slash" : "eye")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(showApiKey ? Text("Hide API key", bundle: bundle) : Text("Show API key", bundle: bundle))

                if hasApiKey {
                    Button(String(localized: "Remove", bundle: bundle)) {
                        removeApiKey()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Remove API key", bundle: bundle))
                }

                Button(String(localized: "Save", bundle: bundle)) {
                    validateAndSave()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(apiKeyInput.trimmingCharacters(in: .whitespaces).isEmpty || isValidating)
                .accessibilityLabel(Text("Save API key", bundle: bundle))
            }

            if isValidating {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text("Validating...", bundle: bundle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else if let storageErrorMessage {
                HStack(spacing: 4) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.red)
                        .accessibilityHidden(true)
                    Text(storageErrorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if let result = validationResult {
                HStack(spacing: 4) {
                    Image(systemName: result ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(result ? .green : .red)
                        .accessibilityHidden(true)
                    Text(result ? String(localized: "Valid API Key", bundle: bundle) : String(localized: "Invalid API Key", bundle: bundle))
                        .font(.caption)
                        .foregroundColor(result ? .green : .red)
                }
            }

            Text("Create a key at fish.audio under API Keys. Fish Audio bills transcription from your API credit.", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Transcription

    private var transcriptionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Transcription", bundle: bundle)
                .font(.subheadline)
                .fontWeight(.medium)

            Picker(String(localized: "Transcription", bundle: bundle), selection: $transcriptionMode) {
                Text("Live", bundle: bundle)
                    .tag(FishAudioTranscriptionMode.live)
                Text("After recording", bundle: bundle)
                    .tag(FishAudioTranscriptionMode.batch)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .onChange(of: transcriptionMode) { _, newValue in
                plugin.setTranscriptionMode(newValue)
            }

            Group {
                switch transcriptionMode {
                case .live:
                    Text("Streams dictations that show a live preview to Transcribe Stream 2 while you speak. The final text is usually ready a fraction of a second after you stop. Recordings, files and dictations without a preview go to Transcribe 2 Pro when they end.", bundle: bundle)
                case .batch:
                    Text("Sends every recording to Transcribe 2 Pro when you stop. No live preview from Fish Audio.", bundle: bundle)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Actions

    private func removeApiKey() {
        keyRequestId = UUID()
        isValidating = false
        validationResult = nil
        do {
            try plugin.clearApiKey()
        } catch {
            // The Keychain still holds the key, so Remove stays for another try.
            storageErrorMessage = error.localizedDescription
            return
        }
        storageErrorMessage = nil
        apiKeyInput = ""
        hasApiKey = false
    }

    private func validateAndSave() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isValidating = true
        validationResult = nil
        storageErrorMessage = nil
        let requestId = UUID()
        keyRequestId = requestId

        Task {
            let isValid: Bool?
            do {
                isValid = try await plugin.validateApiKey(trimmed)
            } catch {
                // Offline or an outage: the key is saved but not shown as valid.
                isValid = nil
            }
            await MainActor.run {
                guard keyRequestId == requestId else { return }
                isValidating = false
                if isValid == false {
                    validationResult = false
                    return
                }
                do {
                    try plugin.setApiKey(trimmed)
                } catch {
                    storageErrorMessage = error.localizedDescription
                    return
                }
                validationResult = isValid
                hasApiKey = true
            }
        }
    }
}
