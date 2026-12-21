import Foundation
import os
import SwiftUI
import TypeWhisperPluginSDK

/// Which text of a dictation TypeWhisper uses.
enum SpeechifyStyle: String, CaseIterable, Sendable {
    /// Homer's formatted text in the `formal` style: full sentences, filler words
    /// and false starts removed, numbers and lists formatted.
    case formal
    case casual
    case veryCasual = "very_casual"
    /// The words as heard (`transcript`), punctuated but not reworded.
    case verbatim

    /// `formatting_style` of the dictation. The verbatim transcript does not
    /// depend on it.
    var formattingStyle: String {
        switch self {
        case .formal, .verbatim: "formal"
        case .casual: "casual"
        case .veryCasual: "very_casual"
        }
    }
}

/// Whether a key opens dictations.
enum SpeechifyKeyCheck: Equatable, Sendable {
    case valid
    case invalid
    /// The key works but cannot dictate, for the reason given.
    case refused(String)
}

enum SpeechifyKeyStorageError: LocalizedError {
    case hostUnavailable

    var errorDescription: String? {
        switch self {
        case .hostUnavailable:
            "Speechify is not connected to TypeWhisper."
        }
    }
}

// MARK: - Plugin Entry Point

@objc(SpeechifyPlugin)
public final class SpeechifyPlugin: NSObject,
    TranscriptionEnginePlugin,
    DictionaryTermsCapabilityProviding,
    DictionaryTermsBudgetProviding,
    LiveTranscriptionCapablePlugin,
    LiveTranscriptionProgressModeProviding,
    @unchecked Sendable
{
    public static var pluginId: String { "com.typewhisper.speechify" }
    public static var pluginName: String { "Speechify" }

    static let modelId = "homer-1.0"
    static let modelName = "Homer 1"
    /// Homer 1 transcribes English only and has no language setting.
    static let languageCode = "en"

    static let styleKey = "formattingStyle"
    static let sendsCursorContextKey = "sendsCursorContext"

    /// Finished audio goes out in pieces below Speechify's five minutes per
    /// dictation, cut at a quiet stretch.
    static let maximumChunkDuration: TimeInterval = 270
    /// Finished audio goes out in frames of four seconds, as fast as the socket
    /// takes them; 270 s took 3.2 s in our tests.
    static let batchFrameSampleCount = 4 * SpeechifyDictation.sampleRate
    /// Waits before the second and third attempt when Speechify refused to start
    /// a dictation for a busy account or an outage. A refused dictation is not billed.
    static let retryDelays: [Duration] = [.seconds(1), .seconds(3)]

    typealias SocketFactory = @Sendable (URLRequest) -> any SpeechifyDictationSocket
    typealias CursorContextReader = @Sendable () -> SpeechifyCursorContext

    private let lock = NSLock()
    private var _host: HostServices?
    private var _style = SpeechifyStyle.formal
    private var _sendsCursorContext = false
    /// The task in which TypeWhisper marked a dictation into the focused app,
    /// right before it creates that dictation's live session; the session takes it.
    private var _dictationContextTask: Int?
    private let socketFactory: SocketFactory
    private let cursorContextReader: CursorContextReader
    private let retryDelays: [Duration]
    private let logger = Logger(subsystem: "com.typewhisper.speechify", category: "Plugin")

    private var host: HostServices? {
        lock.withLock { _host }
    }

    public var apiKey: String {
        host?.loadSecret(key: "api-key") ?? ""
    }

    public override init() {
        socketFactory = { request in URLSessionSpeechifyDictationSocket(request: request) }
        #if APPSTORE
        cursorContextReader = { SpeechifyCursorContext() }
        #else
        cursorContextReader = { SpeechifyContextReader.read() }
        #endif
        retryDelays = Self.retryDelays
        super.init()
    }

    init(
        socketFactory: @escaping SocketFactory,
        cursorContextReader: @escaping CursorContextReader = { SpeechifyCursorContext() },
        retryDelays: [Duration] = SpeechifyPlugin.retryDelays
    ) {
        self.socketFactory = socketFactory
        self.cursorContextReader = cursorContextReader
        self.retryDelays = retryDelays
        super.init()
    }

    public func activate(host: HostServices) {
        lock.withLock {
            _host = host
            _style = (host.userDefault(forKey: Self.styleKey) as? String)
                .flatMap(SpeechifyStyle.init(rawValue:)) ?? .formal
            _sendsCursorContext = host.userDefault(forKey: Self.sendsCursorContextKey) as? Bool ?? false
        }
    }

    public func deactivate() {
        lock.withLock { _host = nil }
    }

    public var settingsView: AnyView? {
        AnyView(SpeechifySettingsView(plugin: self))
    }

    // MARK: Settings

    var style: SpeechifyStyle { lock.withLock { _style } }

    func setStyle(_ style: SpeechifyStyle) {
        lock.withLock { _style = style }
        host?.setUserDefault(style.rawValue, forKey: Self.styleKey)
    }

    /// The App Store edition reads no other app's text field through
    /// Accessibility, so it offers no cursor context.
    static let offersCursorContext: Bool = {
        #if APPSTORE
        false
        #else
        true
        #endif
    }()

    /// Whether dictations send the app, the kind of field and the text around
    /// the cursor. Off unless the user turns it on.
    var sendsCursorContext: Bool { Self.offersCursorContext && lock.withLock { _sendsCursorContext } }

    func setSendsCursorContext(_ sends: Bool) {
        lock.withLock { _sendsCursorContext = sends }
        host?.setUserDefault(sends, forKey: Self.sendsCursorContextKey)
    }

    /// TypeWhisper after 1.9.0 calls this with true right before it creates the
    /// live session of a dictation into the focused app, in the same task, and
    /// with false right after. Never for the Recorder, live subtitles or files,
    /// and never under a cloud text restriction.
    @objc(setLiveTranscriptionDictationContextAllowed:)
    public func setLiveTranscriptionDictationContextAllowed(_ allowed: NSNumber?) {
        let task = allowed?.boolValue == true ? Self.currentTaskIdentity() : nil
        lock.withLock { _dictationContextTask = task }
    }

    /// Whether the session created now may read the field: only the first one
    /// created in the task TypeWhisper marked. A Recorder or subtitle session
    /// that starts meanwhile runs in another task and cannot take it.
    private func takeDictationContextPermission() -> Bool {
        let task = Self.currentTaskIdentity()
        return lock.withLock {
            guard let marked = _dictationContextTask, marked == task else { return false }
            _dictationContextTask = nil
            return true
        }
    }

    /// Identifies the running task while it runs; nil outside a task.
    private static func currentTaskIdentity() -> Int? {
        withUnsafeCurrentTask { $0?.hashValue }
    }

    // MARK: API Key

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
            throw SpeechifyKeyStorageError.hostUnavailable
        }
        do {
            try host.storeSecret(key: "api-key", value: key)
        } catch {
            logger.error("Failed to store API key: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        host.notifyCapabilitiesChanged()
    }

    /// Opens a dictation with `key` and closes it without audio, which Speechify
    /// does not bill. Throws when Speechify could not be reached.
    func validateApiKey(_ key: String) async throws -> SpeechifyKeyCheck {
        try PluginHTTPClient.ensureNetworkAccessIsAllowed()
        let request = Self.dictationRequest(apiKey: key, style: .formal)
        do {
            let dictation = try await SpeechifyDictation.open(socket: socketFactory(request))
            dictation.abort()
            return .valid
        } catch {
            switch error.speechifyUnwrapped {
            case PluginTranscriptionError.invalidApiKey:
                return .invalid
            case PluginTranscriptionError.apiError(let message)
                where message == SpeechifyErrors.noAccessMessage || message == SpeechifyErrors.noBalanceMessage:
                return .refused(message)
            default:
                throw error.speechifyUnwrapped
            }
        }
    }

    // MARK: - Identity & TranscriptionEnginePlugin

    public var providerId: String { "speechify" }
    public var providerDisplayName: String { "Speechify" }
    public var isConfigured: Bool { !apiKey.isEmpty }

    public var transcriptionModels: [PluginModelInfo] {
        guard !apiKey.isEmpty else { return [] }
        return [PluginModelInfo(id: Self.modelId, displayName: Self.modelName, languageCount: 1)]
    }

    public var selectedModelId: String? { Self.modelId }

    public func selectModel(_ modelId: String) {}

    public var supportsTranslation: Bool { false }

    /// Dictations stream while they are recorded.
    public var supportsStreaming: Bool { true }

    public var supportedLanguages: [String] { [Self.languageCode] }

    public var dictionaryTermsSupport: DictionaryTermsSupport { .supported }

    public var dictionaryTermsBudget: DictionaryTermsBudget { SpeechifyTerms.budget }

    /// Each dictation's partial text covers all its audio so far.
    public var liveTranscriptionProgressMode: LiveTranscriptionProgressMode { .completeSnapshot }

    // MARK: - Live Sessions

    public func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        let mayReadField = takeDictationContextPermission()
        let apiKey = self.apiKey
        guard !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        try Self.checkLanguage(language)
        try PluginHTTPClient.ensureNetworkAccessIsAllowed()

        let style = self.style
        let verbatim = style == .verbatim || PluginVerbatimTranscript.isRequired
        let terms = SpeechifyTerms.terms(fromPrompt: prompt)
        let request = Self.dictationRequest(apiKey: apiKey, style: style)
        let socketFactory = self.socketFactory

        // The field is read once, while the first dictation opens; later
        // dictations of a long recording send the same context.
        let cursorTask: Task<SpeechifyCursorContext, Never>?
        if mayReadField, sendsCursorContext {
            let reader = cursorContextReader
            cursorTask = Task.detached(priority: .userInitiated) { reader() }
        } else {
            cursorTask = nil
        }
        let context: @Sendable () async -> SpeechifyDictationContext = {
            SpeechifyDictationContext(terms: terms, cursor: await cursorTask?.value)
        }

        logger.info("Starting live session: style \(style.rawValue, privacy: .public), \(terms.count) term(s), field context \(cursorTask != nil, privacy: .public)")
        return try await SpeechifyLiveTranscriptionSession.start(verbatim: verbatim, onProgress: onProgress) { onPartial, onSpeech in
            try await SpeechifyDictation.open(
                socket: socketFactory(request),
                context: context,
                onPartial: onPartial,
                onSpeech: onSpeech
            )
        }
    }

    // MARK: - Transcription

    /// Recordings, files and dictations whose live session failed go over the
    /// same WebSocket, faster than real time, in pieces below five minutes.
    public func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        let apiKey = self.apiKey
        guard !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        try Self.checkLanguage(language)
        try PluginHTTPClient.ensureNetworkAccessIsAllowed()

        let style = self.style
        let verbatim = style == .verbatim || PluginVerbatimTranscript.isRequired
        let context = SpeechifyDictationContext(terms: SpeechifyTerms.terms(fromPrompt: prompt))
        let request = Self.dictationRequest(apiKey: apiKey, style: style)

        return try await PluginAudioChunking.transcribe(audio, maximumChunkDuration: Self.maximumChunkDuration) { chunk in
            let result = try await dictate(samples: chunk.samples, request: request, context: context)
            return PluginTranscriptionResult(text: result.output(verbatim: verbatim), detectedLanguage: Self.languageCode)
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

    /// One dictation of finished audio, tried again when Speechify refused to
    /// start it.
    private func dictate(samples: [Float], request: URLRequest, context: SpeechifyDictationContext) async throws -> SpeechifyDictationResult {
        guard !samples.isEmpty else {
            return SpeechifyDictationResult(reason: "closed", text: "", transcript: "", audioDurationMs: 0, requestId: nil)
        }
        var attempt = 0
        while true {
            do {
                let dictation = try await SpeechifyDictation.open(socket: socketFactory(request), context: { context })
                do {
                    try await dictation.send(samples: samples, maximumFrameSampleCount: Self.batchFrameSampleCount)
                    return try await dictation.finish(timeout: Self.finishTimeout(forSampleCount: samples.count))
                } catch {
                    dictation.abort()
                    throw error
                }
            } catch let refusal as SpeechifyRetryableRefusal {
                guard attempt < retryDelays.count else { throw refusal.underlying }
                logger.warning("Dictation refused, retrying in \(self.retryDelays[attempt], privacy: .public): \(refusal.underlying.localizedDescription, privacy: .public)")
                try await Task.sleep(for: retryDelays[attempt])
                attempt += 1
            }
        }
    }

    /// Thirty seconds plus a quarter of the audio's duration.
    static func finishTimeout(forSampleCount count: Int) -> Duration {
        .milliseconds(30_000 + count * 1_000 / SpeechifyDictation.sampleRate / 4)
    }

    // MARK: - Requests

    static let dictationURL = URL(string: "wss://api.speechify.ai/v1/audio/dictation/ws")!

    static func dictationRequest(apiKey: String, style: SpeechifyStyle) -> URLRequest {
        var components = URLComponents(url: dictationURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "input_format", value: "pcm_16000"),
            URLQueryItem(name: "model", value: modelId),
            URLQueryItem(name: "formatting_style", value: style.formattingStyle),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        return request
    }

    /// Homer 1 has no language setting and writes English. Another language
    /// asked for by name fails instead of coming back as English words.
    static func checkLanguage(_ language: String?) throws {
        guard let language = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !language.isEmpty, language != "auto" else {
            return
        }
        let base = language.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
        guard base == languageCode else {
            throw PluginTranscriptionError.apiError(englishOnlyMessage)
        }
    }

    static let englishOnlyMessage = "Speechify Homer transcribes English only. Choose English or automatic detection as the language, or another engine for other languages."
}

// MARK: - Language

extension SpeechifyPlugin: HostLanguageDetectionEnginePlugin {
    /// Homer hears English only. Listing it here makes TypeWhisper reject a saved
    /// language that Speechify does not offer, instead of leaving the language
    /// out, which Homer would answer in English.
    public var languagesForHostDetection: [String] { [Self.languageCode] }
}

// MARK: - Dictionary Terms

enum SpeechifyTerms {
    /// `dictionary` takes up to 200 terms; more end the dictation.
    static let budget = DictionaryTermsBudget(maxTerms: SpeechifyDictationContext.maximumTermCount, maxCharsPerTerm: 100)

    static func terms(fromPrompt prompt: String?) -> [String] {
        PluginDictionaryTerms.clippedTerms(from: PluginDictionaryTerms.terms(fromPrompt: prompt), budget: budget)
    }
}

// MARK: - Settings View

struct SpeechifySettingsView: View {
    let plugin: SpeechifyPlugin
    @State private var apiKeyInput = ""
    @State private var showApiKey = false
    @State private var isValidating = false
    @State private var keyCheck: SpeechifyKeyCheck?
    /// Why the Keychain did not take the last Save or Remove.
    @State private var storageErrorMessage: String?
    @State private var hasApiKey = false
    @State private var style = SpeechifyStyle.formal
    @State private var sendsCursorContext = false
    /// Changes with every Save and Remove, so a key check that finishes after
    /// either cannot save its key again.
    @State private var keyRequestId = UUID()
    private let bundle = Bundle(for: SpeechifyPlugin.self)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Speechify", bundle: bundle)
                .font(.headline)
            Text("Cloud dictation with Speechify Homer 1, in English only. Homer writes finished text: it removes filler words and false starts and formats numbers and lists. Needs an API key from Speechify.", bundle: bundle)
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            apiKeySection

            if hasApiKey {
                Divider()
                styleSection
                if SpeechifyPlugin.offersCursorContext {
                    Divider()
                    contextSection
                }
            }
        }
        .padding()
        .onAppear {
            apiKeyInput = plugin.apiKey
            hasApiKey = !plugin.apiKey.isEmpty
            style = plugin.style
            sendsCursorContext = plugin.sendsCursorContext
        }
    }

    // MARK: API Key

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("API Key", bundle: bundle)
                .font(.subheadline)
                .fontWeight(.medium)

            HStack {
                // Locked while the key is checked, so the status beside it describes the key it shows.
                Group {
                    if showApiKey {
                        TextField(String(localized: "API key from Speechify", bundle: bundle), text: $apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("API Key", bundle: bundle))
                    } else {
                        SecureField(String(localized: "API key from Speechify", bundle: bundle), text: $apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("API Key", bundle: bundle))
                    }
                }
                .disabled(isValidating)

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
                failureLabel(storageErrorMessage)
            } else if let keyCheck {
                switch keyCheck {
                case .valid:
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .accessibilityHidden(true)
                        Text("Valid API Key", bundle: bundle)
                            .font(.caption)
                            .foregroundColor(.green)
                    }
                case .invalid:
                    failureLabel(String(localized: "Invalid API Key", bundle: bundle))
                case .refused(let message):
                    failureLabel(message)
                }
            }

            Text("Create a key at platform.speechify.ai under API Keys, with the audio:dictation or audio:all scope. Speechify bills each second of audio it receives.", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func failureLabel(_ message: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Style

    private var styleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Text Style", bundle: bundle)
                .font(.subheadline)
                .fontWeight(.medium)

            Picker(String(localized: "Text Style", bundle: bundle), selection: $style) {
                Text("Formal", bundle: bundle)
                    .tag(SpeechifyStyle.formal)
                Text("Casual", bundle: bundle)
                    .tag(SpeechifyStyle.casual)
                Text("Very casual", bundle: bundle)
                    .tag(SpeechifyStyle.veryCasual)
                Text("Word for word", bundle: bundle)
                    .tag(SpeechifyStyle.verbatim)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .onChange(of: style) { _, newValue in
                plugin.setStyle(newValue)
            }

            Group {
                switch style {
                case .formal:
                    Text("Full punctuation and capitalization.", bundle: bundle)
                case .casual:
                    Text("Lighter punctuation and capitalization, as in chat messages.", bundle: bundle)
                case .veryCasual:
                    Text("The lightest punctuation and capitalization, as in quick texts.", bundle: bundle)
                case .verbatim:
                    Text("The words as you said them, with punctuation. Homer keeps filler words and does not reformat numbers or lists.", bundle: bundle)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Context

    private var contextSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $sendsCursorContext) {
                Text("Send the text around the cursor", bundle: bundle)
            }
            .onChange(of: sendsCursorContext) { _, newValue in
                plugin.setSendsCursorContext(newValue)
            }

            Text("When you dictate into an app, Speechify also gets the app's name, the kind of field and up to 2,000 characters before and after the cursor, so Homer can fit the text to the field. The text goes to Speechify with the audio. Password fields are never read, and neither are Recorder sessions, subtitles or files. Needs TypeWhisper 1.9.1 or later.", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Actions

    private func removeApiKey() {
        keyRequestId = UUID()
        isValidating = false
        keyCheck = nil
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
        keyCheck = nil
        storageErrorMessage = nil
        let requestId = UUID()
        keyRequestId = requestId

        Task {
            let check: SpeechifyKeyCheck?
            do {
                check = try await plugin.validateApiKey(trimmed)
            } catch {
                // Offline or an outage: the key is saved but not shown as valid.
                check = nil
            }
            await MainActor.run {
                guard keyRequestId == requestId else { return }
                isValidating = false
                if check == .invalid {
                    keyCheck = .invalid
                    return
                }
                do {
                    try plugin.setApiKey(trimmed)
                } catch {
                    storageErrorMessage = error.localizedDescription
                    return
                }
                keyCheck = check
                hasApiKey = true
            }
        }
    }
}
