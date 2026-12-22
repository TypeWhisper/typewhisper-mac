import Foundation
import os
import SwiftUI
import TypeWhisperPluginSDK

enum GeminiTranscriptionMode: String, Sendable {
    case verbatim
    case smart
}

// MARK: - Plugin Entry Point

@objc(GeminiPlugin)
final class GeminiPlugin: NSObject,
    LLMProviderPlugin,
    LLMTemperatureControllableProvider,
    LLMModelSelectable,
    TranscriptionEnginePlugin,
    LiveLanguageHintDictionaryTermHintTranscriptionCapablePlugin,
    LiveTranscriptionModelSupportProviding,
    LiveTranscriptionProgressModeProviding,
    DictionaryTermsCapabilityProviding,
    DictionaryTermsBudgetProviding,
    @unchecked Sendable
{
    static let pluginId = "com.typewhisper.gemini"
    static let pluginName = "Gemini"
    private static let cachedLLMModelsKey = "fetchedLLMModels.v2"
    private static let cachedTranscriptionModelsKey = "fetchedTranscriptionModels.v2"
    /// Written by plugin 1.1.9 and older. They found Live models only by the
    /// `-live` suffix, so they cached Gemini Transcribe 1 without one.
    private static let legacyCachedTranscriptionModelsKey = "fetchedTranscriptionModels.v1"
    private static let modelCatalogRefreshDateKey = "modelCatalogRefreshDate.v1"
    private static let legacyCachedLLMModelsKey = "fetchedLLMModels"
    private static let selectedLLMModelKey = "selectedLLMModel"
    private static let selectedTranscriptionModelKey = "selectedModel"
    private static let transcriptionModeKey = "transcriptionMode"
    private static let modelsEndpoint = "https://generativelanguage.googleapis.com/v1beta/models"
    private static let transcriptionRequestTimeout: TimeInterval = 60
    private static let dedicatedTranscriptionRequestTimeout: TimeInterval = 900
    /// Gemini accepts a request of up to 20 MB with inline audio, and Base64
    /// makes audio a third larger. Larger audio goes through the Files API.
    static let maximumInlineAudioBytes = 14_000_000
    static let dedicatedTranscriptionChunkDuration: TimeInterval = 1_800
    private static let modelCatalogRefreshInterval: TimeInterval = 24 * 60 * 60
    /// TypeWhisper often runs for days without activating plugins again, so an
    /// active plugin checks this often whether its catalog is a day old.
    private static let modelCatalogRecheckInterval: Duration = .seconds(60 * 60)
    private static let maxModelCatalogPages = 100
    fileprivate static let dictionaryTermsMaxCount = 1_000
    private static let modelIdPrefix = "models/"
    private static let excludedCompatibleModelTokens = [
        "embedding",
        "-image",
        "tts",
        "live",
        "audio",
        "robotics",
        "computer-use",
        "deep-research",
        "transcribe",
        "translate",
    ]

    private struct State {
        var host: HostServices?
        var apiKey: String?
        var selectedLLMModelId: String?
        var selectedTranscriptionModelId: String?
        var transcriptionMode: GeminiTranscriptionMode = .verbatim
        var llmTemperatureModeRaw = PluginLLMTemperatureMode.providerDefault.rawValue
        var llmTemperatureValue = 0.3
        var fetchedLLMModels: [GeminiFetchedModel] = []
        var fetchedTranscriptionModels: [GeminiFetchedTranscriptionModel] = []
        var liveSessionPool: GeminiLiveSessionPool? = GeminiLiveSessionPool()
        var modelCatalogRefreshTask: Task<Void, Never>?
        var modelCatalogRefreshGeneration = 0
        var modelCatalogRecheckTask: Task<Void, Never>?
        var inlineAudioByteLimit = GeminiPlugin.maximumInlineAudioBytes
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    fileprivate var host: HostServices? {
        get { state.withLock { $0.host } }
        set { state.withLock { $0.host = newValue } }
    }
    fileprivate var _apiKey: String? {
        get { state.withLock { $0.apiKey } }
        set { state.withLock { $0.apiKey = newValue } }
    }
    fileprivate var _selectedLLMModelId: String? {
        get { state.withLock { $0.selectedLLMModelId } }
        set { state.withLock { $0.selectedLLMModelId = newValue } }
    }
    fileprivate var _selectedTranscriptionModelId: String? {
        get { state.withLock { $0.selectedTranscriptionModelId } }
        set { state.withLock { $0.selectedTranscriptionModelId = newValue } }
    }
    fileprivate var _llmTemperatureModeRaw: String {
        get { state.withLock { $0.llmTemperatureModeRaw } }
        set { state.withLock { $0.llmTemperatureModeRaw = newValue } }
    }
    fileprivate var _llmTemperatureValue: Double {
        get { state.withLock { $0.llmTemperatureValue } }
        set { state.withLock { $0.llmTemperatureValue = newValue } }
    }
    fileprivate var _fetchedLLMModels: [GeminiFetchedModel] {
        get { state.withLock { $0.fetchedLLMModels } }
        set { state.withLock { $0.fetchedLLMModels = newValue } }
    }
    fileprivate var _fetchedTranscriptionModels: [GeminiFetchedTranscriptionModel] {
        get { state.withLock { $0.fetchedTranscriptionModels } }
        set { state.withLock { $0.fetchedTranscriptionModels = newValue } }
    }
    /// Audio up to this size goes inline. Tests lower it to use the Files API.
    var inlineAudioByteLimit: Int {
        get { state.withLock { $0.inlineAudioByteLimit } }
        set { state.withLock { $0.inlineAudioByteLimit = newValue } }
    }
    typealias LiveSessionCheckout = @Sendable (
        GeminiLiveSessionPool, GeminiLiveConfiguration, @Sendable @escaping (String) -> Bool
    ) async throws -> GeminiLiveTranscriptionSession
    typealias ModelCatalogFetch = @Sendable (_ apiKey: String) async -> GeminiModelCatalog
    private static let poolLiveSessionCheckout: LiveSessionCheckout = { pool, configuration, onProgress in
        try await pool.checkout(configuration: configuration, onProgress: onProgress)
    }
    private let liveSessionCheckout: LiveSessionCheckout
    private let modelCatalogRecheckInterval: Duration
    private let now: @Sendable () -> Date
    private let modelCatalogFetch: ModelCatalogFetch

    private let chatHelper = PluginOpenAIChatHelper(
        baseURL: "https://generativelanguage.googleapis.com/v1beta/openai",
        chatEndpoint: "/chat/completions"
    )

    required override init() {
        liveSessionCheckout = Self.poolLiveSessionCheckout
        modelCatalogRecheckInterval = Self.modelCatalogRecheckInterval
        now = { Date() }
        modelCatalogFetch = { await GeminiPlugin.fetchModelCatalog(apiKey: $0) }
        super.init()
    }

    init(liveSessionCheckout: @escaping LiveSessionCheckout) {
        self.liveSessionCheckout = liveSessionCheckout
        modelCatalogRecheckInterval = Self.modelCatalogRecheckInterval
        now = { Date() }
        modelCatalogFetch = { await GeminiPlugin.fetchModelCatalog(apiKey: $0) }
        super.init()
    }

    /// For tests: the catalog requests go to `fetchModelCatalog` instead of Gemini.
    init(
        modelCatalogRecheckInterval: Duration,
        now: @escaping @Sendable () -> Date,
        fetchModelCatalog: @escaping ModelCatalogFetch,
        liveSessionCheckout: LiveSessionCheckout? = nil
    ) {
        self.liveSessionCheckout = liveSessionCheckout ?? Self.poolLiveSessionCheckout
        self.modelCatalogRecheckInterval = modelCatalogRecheckInterval
        self.now = now
        modelCatalogFetch = fetchModelCatalog
        super.init()
    }

    func activate(host: HostServices) {
        cancelModelCatalogRefresh()
        self.host = host
        _apiKey = host.loadSecret(key: "api-key")
        if let data = host.userDefault(forKey: Self.cachedLLMModelsKey) as? Data,
           let models = try? JSONDecoder().decode([GeminiFetchedModel].self, from: data) {
            _fetchedLLMModels = models
        }
        if let data = host.userDefault(forKey: Self.cachedTranscriptionModelsKey) as? Data,
           let models = try? JSONDecoder().decode([GeminiFetchedTranscriptionModel].self, from: data) {
            let compatibleModels = Self.compatibleTranscriptionModels(from: models)
            _fetchedTranscriptionModels = compatibleModels
            if compatibleModels.count != models.count,
               let compatibleData = try? JSONEncoder().encode(compatibleModels) {
                host.setUserDefault(compatibleData, forKey: Self.cachedTranscriptionModelsKey)
            }
        } else if let data = host.userDefault(forKey: Self.legacyCachedTranscriptionModelsKey) as? Data,
                  let models = try? JSONDecoder().decode([GeminiFetchedTranscriptionModel].self, from: data) {
            // Until the catalog loads again, known models keep their Live model.
            _fetchedTranscriptionModels = Self.addingFallbackLiveModels(
                to: Self.compatibleTranscriptionModels(from: models)
            )
        }
        host.setUserDefault(nil, forKey: Self.legacyCachedLLMModelsKey)
        _llmTemperatureModeRaw = host.userDefault(forKey: "llmTemperatureMode") as? String
            ?? PluginLLMTemperatureMode.providerDefault.rawValue
        _llmTemperatureValue = host.userDefault(forKey: "llmTemperatureValue") as? Double
            ?? 0.3
        let storedTranscriptionMode = host.userDefault(forKey: Self.transcriptionModeKey) as? String
        state.withLock {
            $0.transcriptionMode = storedTranscriptionMode.flatMap(GeminiTranscriptionMode.init(rawValue:))
                ?? .verbatim
        }
        _selectedTranscriptionModelId = Self.resolvedTranscriptionModelId(
            host.userDefault(forKey: Self.selectedTranscriptionModelKey) as? String,
            availableModels: resolvedTranscriptionModels,
            host: host
        )
        normalizeSelectedModel()
        resetLiveSessionPool()
        refreshModelCatalogIfNeeded()
        startModelCatalogRechecks()
    }

    func deactivate() {
        stopModelCatalogRechecks()
        cancelModelCatalogRefresh(clearingHost: true)
        resetLiveSessionPool()
    }

    // MARK: - LLMProviderPlugin

    var providerName: String { "Gemini" }

    var isAvailable: Bool {
        guard let key = _apiKey else { return false }
        return !key.isEmpty
    }

    private static let fallbackLLMModels: [PluginModelInfo] = [
        PluginModelInfo(id: "gemini-flash-latest", displayName: "Gemini Flash Latest"),
        PluginModelInfo(id: "gemini-pro-latest", displayName: "Gemini Pro Latest"),
        PluginModelInfo(id: "gemini-flash-lite-latest", displayName: "Gemini Flash-Lite Latest"),
    ]

    /// Transient default when the user has not selected a model. Prefers the
    /// curated auto-updating alias over `supportedModels.first`, which for
    /// fetched models is the alphabetically-oldest (and possibly retired)
    /// model, e.g. `gemini-2.0-flash`.
    private static let curatedDefaultModelId = "gemini-flash-latest"

    fileprivate var defaultLLMModelId: String? {
        let models = supportedModels
        return models.first(where: { $0.id == Self.curatedDefaultModelId })?.id ?? models.first?.id
    }

    var supportedModels: [PluginModelInfo] {
        if !_fetchedLLMModels.isEmpty {
            return _fetchedLLMModels.map { PluginModelInfo(id: $0.id, displayName: $0.displayName ?? $0.id) }
        }
        return Self.fallbackLLMModels
    }

    func process(systemPrompt: String, userText: String, model: String?) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: .inheritProviderSetting
        )
    }

    func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        temperatureDirective: PluginLLMTemperatureDirective
    ) async throws -> String {
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginChatError.notConfigured
        }
        guard let modelId = model ?? _selectedLLMModelId ?? defaultLLMModelId else {
            throw PluginChatError.notConfigured
        }
        return try await chatHelper.process(
            apiKey: apiKey,
            model: modelId,
            systemPrompt: systemPrompt,
            userText: userText,
            temperature: providerTemperatureDirective.resolvedTemperature(applying: temperatureDirective)
        )
    }

    func selectLLMModel(_ modelId: String) {
        _selectedLLMModelId = modelId
        host?.setUserDefault(modelId, forKey: Self.selectedLLMModelKey)
    }

    var selectedLLMModelId: String? { _selectedLLMModelId }
    @objc var preferredModelId: String? { _selectedLLMModelId }
    @objc var defaultModelId: String? { defaultLLMModelId }
    var llmTemperatureMode: PluginLLMTemperatureMode {
        PluginLLMTemperatureMode(rawValue: _llmTemperatureModeRaw) ?? .providerDefault
    }
    var llmTemperatureValue: Double { _llmTemperatureValue }
    fileprivate var providerTemperatureDirective: PluginLLMTemperatureDirective {
        PluginLLMTemperatureDirective(mode: llmTemperatureMode, value: _llmTemperatureValue)
    }

    func setLLMTemperatureMode(_ mode: PluginLLMTemperatureMode) {
        _llmTemperatureModeRaw = mode.rawValue
        host?.setUserDefault(mode.rawValue, forKey: "llmTemperatureMode")
    }

    func setLLMTemperatureValue(_ value: Double) {
        let clamped = min(max(value, 0.0), 2.0)
        _llmTemperatureValue = clamped
        host?.setUserDefault(clamped, forKey: "llmTemperatureValue")
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "gemini" }
    var providerDisplayName: String { "Gemini" }

    var isConfigured: Bool { isAvailable }

    /// The first entry is the default for users without a stored selection.
    fileprivate static let fallbackTranscriptionModels: [GeminiFetchedTranscriptionModel] = [
        GeminiFetchedTranscriptionModel(
            id: "gemini-transcribe-1",
            displayName: "Gemini Transcribe 1",
            liveModelId: "gemini-transcribe-live-1"
        ),
        GeminiFetchedTranscriptionModel(
            id: "gemini-3.5-transcribe",
            displayName: "Gemini 3.5 Transcribe",
            liveModelId: "gemini-3.5-transcribe-live"
        ),
    ]

    private static var defaultTranscriptionModelId: String {
        fallbackTranscriptionModels[0].id
    }

    /// A model the catalog lists without its Live model has none. The
    /// fallback models fill in only what the catalog does not list.
    fileprivate var resolvedTranscriptionModels: [GeminiFetchedTranscriptionModel] {
        let fetchedModels = Self.compatibleTranscriptionModels(from: _fetchedTranscriptionModels)
        var seenIds = Set<String>()
        return (fetchedModels + Self.fallbackTranscriptionModels)
            .filter { seenIds.insert($0.id).inserted }
            .sorted { lhs, rhs in
                if lhs.id == Self.defaultTranscriptionModelId { return true }
                if rhs.id == Self.defaultTranscriptionModelId { return false }
                return lhs.id < rhs.id
            }
    }

    var transcriptionModels: [PluginModelInfo] {
        resolvedTranscriptionModels.map {
            PluginModelInfo(id: $0.id, displayName: $0.displayName ?? $0.id)
        }
    }

    var selectedModelId: String? {
        _selectedTranscriptionModelId ?? Self.defaultTranscriptionModelId
    }

    func selectModel(_ modelId: String) {
        let trimmedModelId = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        let supportedIds = Set(resolvedTranscriptionModels.map(\.id))
        let resolvedModelId = supportedIds.contains(trimmedModelId)
            ? trimmedModelId
            : Self.defaultTranscriptionModelId
        let modelChanged = selectedModelId != resolvedModelId
        _selectedTranscriptionModelId = resolvedModelId
        if modelChanged { resetLiveSessionPool() }
        host?.setUserDefault(resolvedModelId, forKey: Self.selectedTranscriptionModelKey)
        host?.notifyCapabilitiesChanged()
    }

    var supportsTranslation: Bool { false }

    var transcriptionMode: GeminiTranscriptionMode {
        state.withLock { $0.transcriptionMode }
    }

    func setTranscriptionMode(_ mode: GeminiTranscriptionMode) {
        let changed = state.withLock {
            let changed = $0.transcriptionMode != mode
            $0.transcriptionMode = mode
            return changed
        }
        if changed { resetLiveSessionPool() }
        host?.setUserDefault(mode.rawValue, forKey: Self.transcriptionModeKey)
    }

    var supportsStreaming: Bool {
        supportsLiveTranscriptionSession(forModelId: nil)
    }

    /// A model without a Live model transcribes in batches. TypeWhisper then
    /// transcribes the whole recording when it stops instead of using the
    /// preview, which covers only the audio up to the last preview request.
    func supportsLiveTranscriptionSession(forModelId modelId: String?) -> Bool {
        liveTranscriptionModelId(for: modelId ?? selectedModelId) != nil
    }
    var dictionaryTermsSupport: DictionaryTermsSupport { .supported }
    var dictionaryTermsBudget: DictionaryTermsBudget {
        DictionaryTermsBudget(maxTerms: Self.dictionaryTermsMaxCount)
    }

    var supportedLanguages: [String] {
        [
            "ar", "cs", "da", "de", "el", "en", "es", "fi", "fr", "he",
            "hi", "hu", "id", "it", "ja", "ko", "nl", "no", "pl", "pt",
            "ro", "ru", "sv", "th", "tr", "uk", "vi", "zh",
        ]
    }

    private static let transcriptionLanguageCodeOverrides: [String: String] = [
        "ar": "ar-EG",
        "cs": "cs-CZ",
        "da": "da-DK",
        "de": "de-DE",
        "el": "el-GR",
        "en": "en-US",
        "es": "es-419",
        "fi": "fi-FI",
        "fr": "fr-FR",
        "he": "he-IL",
        "hi": "hi-IN",
        "hu": "hu-HU",
        "id": "id-ID",
        "it": "it-IT",
        "ja": "ja-JP",
        "ko": "ko-KR",
        "nl": "nl-NL",
        "no": "nb-NO",
        "pl": "pl-PL",
        "pt": "pt-BR",
        "ro": "ro-RO",
        "ru": "ru-RU",
        "sv": "sv-SE",
        "th": "th-TH",
        "tr": "tr-TR",
        "uk": "uk-UA",
        "vi": "vi-VN",
        "zh": "cmn-Hans-CN",
    ]

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        guard !translate else {
            throw PluginTranscriptionError.apiError("Gemini speech transcription does not support translation yet.")
        }
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        guard let modelId = selectedModelId?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isDedicatedTranscriptionModelId(modelId),
              resolvedTranscriptionModels.contains(where: { $0.id == modelId }) else {
            throw PluginTranscriptionError.noModelSelected
        }

        return try await transcribeDedicated(
            audio: audio,
            apiKey: apiKey,
            modelId: modelId,
            mode: transcriptionMode,
            language: language,
            prompt: prompt
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let result = try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt
        )
        _ = onProgress(result.text)
        return result
    }

    /// Every update holds the whole transcript, and Smart may shorten it after a
    /// spoken edit, so the preview must not keep text that is no longer in it.
    var liveTranscriptionProgressMode: LiveTranscriptionProgressMode { .completeSnapshot }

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
            dictionaryTermHints: PluginDictionaryTerms.termHints(fromPrompt: prompt),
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
            dictionaryTermHints: PluginDictionaryTerms.termHints(fromPrompt: prompt),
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
        guard !translate else {
            throw PluginTranscriptionError.apiError("Gemini speech transcription does not support translation yet.")
        }
        let snapshot = state.withLock {
            (apiKey: $0.apiKey, modelId: $0.selectedTranscriptionModelId ?? Self.defaultTranscriptionModelId,
             mode: $0.transcriptionMode, pool: $0.liveSessionPool)
        }
        guard let apiKey = snapshot.apiKey, !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        guard let liveModelId = liveTranscriptionModelId(for: snapshot.modelId) else {
            throw PluginTranscriptionError.apiError("The selected Gemini model does not support live transcription.")
        }

        let promptHints = PluginDictionaryTerms.termHints(fromPrompt: prompt)
        let vocabulary = PluginDictionaryTerms.clippedTermHints(
            from: dictionaryTermHints + promptHints,
            budget: dictionaryTermsBudget
        ).map(\.text)

        let configuration = GeminiLiveConfiguration(
            apiKey: apiKey,
            modelId: liveModelId,
            mode: snapshot.mode,
            languageCodes: Self.resolvedLanguageCodes(from: languageSelection),
            customVocabulary: vocabulary
        )
        guard let pool = snapshot.pool else {
            throw CancellationError()
        }
        let session = try await liveSessionCheckout(pool, configuration, onProgress)
        guard state.withLock({ $0.liveSessionPool === pool }) else {
            await session.cancel()
            throw CancellationError()
        }
        return session
    }

    nonisolated static func resolvedLanguageCodes(
        from selection: PluginLanguageSelection
    ) -> [String] {
        var seen = Set<String>()
        return ([selection.requestedLanguage] + selection.languageHints.map(Optional.some))
            .compactMap(resolvedTranscriptionLanguageCode)
            .filter { seen.insert($0.lowercased()).inserted }
    }

    nonisolated static func resolvedTranscriptionLanguageCode(_ language: String?) -> String? {
        guard let language else { return nil }
        let normalized = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty,
              normalized.caseInsensitiveCompare("auto") != .orderedSame else {
            return nil
        }
        guard !normalized.contains("-") else { return normalized }
        return transcriptionLanguageCodeOverrides[normalized.lowercased()] ?? normalized
    }

    private func transcribeDedicated(
        audio: AudioData,
        apiKey: String,
        modelId: String,
        mode: GeminiTranscriptionMode,
        language: String?,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        // Dedicated transcription takes recordings of up to one hour.
        try await PluginAudioChunking.transcribe(audio, maximumChunkDuration: Self.dedicatedTranscriptionChunkDuration) { chunk in
            try await transcribeDedicatedChunk(
                audio: chunk,
                apiKey: apiKey,
                modelId: modelId,
                mode: mode,
                language: language,
                prompt: prompt
            )
        }
    }

    private func transcribeDedicatedChunk(
        audio: AudioData,
        apiKey: String,
        modelId: String,
        mode: GeminiTranscriptionMode,
        language: String?,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        let inlineLimit = inlineAudioByteLimit
        return try await PluginAudioUploadEncoder.withCompressedM4AUploadWavFallback(from: audio) { uploadFile in
            try Self.stopIfCancelled()
            let input: GeminiAudioInput
            if uploadFile.data.count <= inlineLimit {
                // Inline audio needs no upload and no delete.
                input = .inline(uploadFile)
            } else {
                let uploadedFile = try await Self.uploadFile(uploadFile, apiKey: apiKey)
                input = .uploaded(uploadedFile)
            }
            defer {
                if case .uploaded(let uploadedFile) = input {
                    Self.deleteUploadedFileInBackground(uploadedFile, apiKey: apiKey)
                }
            }

            try Self.stopIfCancelled()
            let request = try Self.makeDedicatedTranscriptionRequest(
                audio: input,
                apiKey: apiKey,
                modelId: modelId,
                mode: mode,
                language: language,
                prompt: prompt,
                timeout: Self.dedicatedTranscriptionRequestTimeout
            )
            let (data, response) = try await PluginHTTPClient.data(
                for: request,
                resourceTimeout: Self.dedicatedTranscriptionRequestTimeout
            )
            try Self.validateTranscriptionResponse(
                data: data,
                response: response,
                preservesRawResponseForUploadRetry: true
            )
            let text = try Self.parseDedicatedTranscriptionResponse(data)
            return PluginTranscriptionResult(text: text, detectedLanguage: language)
        }
    }

    /// TypeWhisper's HTTP client invalidates a request's URLSession when its task is
    /// cancelled. In a task that is already cancelled this happens before the request
    /// starts, and starting a request on an invalidated session raises an exception
    /// that ends the app. A live preview cancelled when the dictation stops is such a
    /// task, so a cancelled transcription stops before each request.
    private static func stopIfCancelled() throws {
        try Task.checkCancellation()
    }

    private static func uploadFile(
        _ uploadFile: PluginAudioUploadFile,
        apiKey: String
    ) async throws -> GeminiUploadedFile {
        let startRequest = try makeFileUploadStartRequest(uploadFile: uploadFile, apiKey: apiKey)
        let (startData, startResponse) = try await PluginHTTPClient.data(for: startRequest)
        try validateTranscriptionResponse(
            data: startData,
            response: startResponse,
            preservesRawResponseForUploadRetry: true
        )

        guard let httpResponse = startResponse as? HTTPURLResponse,
              let uploadURLValue = httpResponse.value(forHTTPHeaderField: "x-goog-upload-url"),
              let uploadURL = URL(string: uploadURLValue) else {
            throw PluginTranscriptionError.apiError("Gemini Files API did not return an upload URL.")
        }

        try stopIfCancelled()
        let uploadRequest = makeFileUploadRequest(
            uploadFile: uploadFile,
            uploadURL: uploadURL
        )
        let (data, response) = try await PluginHTTPClient.data(
            for: uploadRequest,
            resourceTimeout: Self.dedicatedTranscriptionRequestTimeout
        )
        try validateTranscriptionResponse(
            data: data,
            response: response,
            preservesRawResponseForUploadRetry: true
        )

        do {
            let decoded = try JSONDecoder().decode(GeminiFileUploadResponse.self, from: data)
            return GeminiUploadedFile(
                name: decoded.file.name,
                uri: decoded.file.uri,
                mimeType: decoded.file.mimeType ?? uploadFile.contentType
            )
        } catch {
            throw PluginTranscriptionError.apiError(
                "Failed to parse Gemini file upload response: \(error.localizedDescription)"
            )
        }
    }

    static func makeFileUploadStartRequest(
        uploadFile: PluginAudioUploadFile,
        apiKey: String
    ) throws -> URLRequest {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/upload/v1beta/files") else {
            throw PluginTranscriptionError.apiError("Invalid Gemini Files API URL.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        request.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        request.setValue(String(uploadFile.data.count), forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        request.setValue(uploadFile.contentType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = Self.transcriptionRequestTimeout
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "file": ["display_name": uploadFile.filename],
        ])
        return request
    }

    static func makeFileUploadRequest(
        uploadFile: PluginAudioUploadFile,
        uploadURL: URL
    ) -> URLRequest {
        var request = URLRequest(url: uploadURL)
        request.httpMethod = "POST"
        request.setValue(String(uploadFile.data.count), forHTTPHeaderField: "Content-Length")
        request.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
        request.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
        request.setValue(uploadFile.contentType, forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = Self.transcriptionRequestTimeout
        request.httpBody = uploadFile.data
        return request
    }

    static func makeDedicatedTranscriptionRequest(
        audio: GeminiAudioInput,
        apiKey: String,
        modelId: String,
        mode: GeminiTranscriptionMode,
        language: String?,
        prompt: String?,
        timeout: TimeInterval
    ) throws -> URLRequest {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions") else {
            throw PluginTranscriptionError.apiError("Invalid Gemini Interactions API URL.")
        }

        let modeConfig: Any = mode == .smart ? "smart" : ["type": "verbatim"]
        var transcriptionConfig: [String: Any] = ["mode": modeConfig]
        if let languageCode = resolvedTranscriptionLanguageCode(language) {
            transcriptionConfig["language_codes"] = [languageCode]
        }

        let dictionaryTerms = PluginDictionaryTerms.clippedTerms(
            from: PluginDictionaryTerms.terms(fromPrompt: prompt),
            budget: DictionaryTermsBudget(maxTerms: Self.dictionaryTermsMaxCount)
        )
        if !dictionaryTerms.isEmpty {
            transcriptionConfig["custom_vocabulary"] = dictionaryTerms
        }

        let audioInput: [String: Any] = switch audio {
        case .uploaded(let file):
            ["type": "audio", "uri": file.uri, "mime_type": file.mimeType]
        case .inline(let file):
            ["type": "audio", "data": file.data.base64EncodedString(), "mime_type": file.contentType]
        }
        let body: [String: Any] = [
            "model": modelId,
            "input": [audioInput],
            "generation_config": [
                "transcription_config": transcriptionConfig,
            ],
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func parseDedicatedTranscriptionResponse(_ data: Data) throws -> String {
        do {
            let response = try JSONDecoder().decode(GeminiInteractionResponse.self, from: data)
            let responseSteps = response.steps ?? response.outputs ?? []
            let modelOutputSteps = responseSteps.filter { step in
                step.type == nil || step.type == "model_output"
            }
            let outputContent = modelOutputSteps.flatMap { $0.content ?? [] }
            let textBlocks = outputContent.compactMap { content -> String? in
                guard content.type == nil || content.type == "text" else { return nil }
                return content.text
            }
            let text = (response.outputText ?? textBlocks.joined(separator: ""))
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !text.isEmpty else {
                let detail = response.error?.message ?? response.status ?? "empty response"
                throw PluginTranscriptionError.apiError("Gemini transcription failed: \(detail)")
            }
            return text
        } catch let error as PluginTranscriptionError {
            throw error
        } catch {
            throw PluginTranscriptionError.apiError(
                "Failed to parse Gemini transcription response: \(error.localizedDescription)"
            )
        }
    }

    /// The transcript does not wait for the delete. A file the delete misses,
    /// for example while the Mac is offline, Gemini removes after 48 hours.
    private static func deleteUploadedFileInBackground(_ uploadedFile: GeminiUploadedFile, apiKey: String) {
        Task.detached(priority: .utility) {
            await deleteUploadedFile(uploadedFile, apiKey: apiKey)
        }
    }

    private static func deleteUploadedFile(
        _ uploadedFile: GeminiUploadedFile,
        apiKey: String
    ) async {
        let escapedName = uploadedFile.name
            .split(separator: "/")
            .map(String.init)
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0 }
            .joined(separator: "/")
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(escapedName)") else {
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 15
        _ = try? await PluginHTTPClient.data(for: request)
    }

    static func validateTranscriptionResponse(
        data: Data,
        response: URLResponse,
        preservesRawResponseForUploadRetry: Bool = false
    ) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.networkError("Invalid Gemini response.")
        }

        switch httpResponse.statusCode {
        case 200..<300:
            if let htmlPageSummary = PluginHTTPErrorBodyFormatter.htmlPageSummary(
                from: data,
                response: httpResponse
            ) {
                let error = PluginTranscriptionError.apiError(
                    "Failed to parse Gemini response: \(htmlPageSummary)"
                )
                if preservesRawResponseForUploadRetry {
                    throw PluginAudioUploadHTTPFailure(
                        statusCode: httpResponse.statusCode,
                        responseData: data,
                        underlyingError: error
                    )
                }
                throw error
            }
            return
        case 401, 403:
            throw PluginTranscriptionError.invalidApiKey
        case 413:
            throw PluginTranscriptionError.fileTooLarge
        case 429:
            throw PluginTranscriptionError.rateLimited
        default:
            let message = "HTTP \(httpResponse.statusCode): \(transcriptionErrorMessage(from: data, response: httpResponse))"
            let error = PluginTranscriptionError.apiError(message)
            if preservesRawResponseForUploadRetry {
                throw PluginAudioUploadHTTPFailure(
                    statusCode: httpResponse.statusCode,
                    responseData: data,
                    underlyingError: error
                )
            }
            throw error
        }
    }

    private static func transcriptionErrorMessage(from data: Data, response: HTTPURLResponse) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = json["error"] as? [String: Any],
           let message = error["message"] as? String,
           !message.isEmpty {
            return PluginHTTPErrorBodyFormatter.summary(from: message)
        }
        return PluginHTTPErrorBodyFormatter.summary(from: data, response: response)
    }

    private static func resolvedTranscriptionModelId(
        _ storedModelId: String?,
        availableModels: [GeminiFetchedTranscriptionModel],
        host: HostServices
    ) -> String {
        let trimmedModelId = storedModelId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let supportedIds = Set(availableModels.map(\.id))
        let modelId = trimmedModelId.flatMap { supportedIds.contains($0) ? $0 : nil }
            ?? defaultTranscriptionModelId

        if modelId != storedModelId {
            host.setUserDefault(modelId, forKey: selectedTranscriptionModelKey)
        }

        return modelId
    }

    private func liveTranscriptionModelId(for modelId: String?) -> String? {
        guard let modelId else { return nil }
        return resolvedTranscriptionModels.first(where: { $0.id == modelId })?.liveModelId
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(GeminiSettingsView(plugin: self))
    }

    // Internal methods for settings
    func setApiKey(_ key: String) {
        let changed = _apiKey != key
        _apiKey = key
        if changed {
            resetLiveSessionPool()
            // A refresh still loading with the previous key must not apply its catalog.
            cancelModelCatalogRefresh()
            startModelCatalogRechecks()
        }
        if let host {
            do {
                try host.storeSecret(key: "api-key", value: key)
            } catch {
                print("[GeminiPlugin] Failed to store API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func removeApiKey() {
        _apiKey = nil
        stopModelCatalogRechecks()
        cancelModelCatalogRefresh()
        resetLiveSessionPool()
        if let host {
            do {
                try host.storeSecret(key: "api-key", value: "")
            } catch {
                print("[GeminiPlugin] Failed to delete API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func validateApiKey(_ key: String) async -> Bool {
        guard !key.isEmpty,
              let request = Self.makeModelsRequest(apiKey: key, pageSize: 1) else { return false }

        do {
            let (_, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { return false }
            return httpResponse.statusCode == 200
        } catch {
            return false
        }
    }

    private func resetLiveSessionPool() {
        let previous = state.withLock {
            let previous = $0.liveSessionPool
            $0.liveSessionPool = $0.host == nil ? nil : GeminiLiveSessionPool()
            return previous
        }
        Task { await previous?.shutdown() }
    }

    fileprivate func setFetchedLLMModels(_ models: [GeminiFetchedModel]) {
        _fetchedLLMModels = models
        if let data = try? JSONEncoder().encode(models) {
            host?.setUserDefault(data, forKey: Self.cachedLLMModelsKey)
        }
        host?.setUserDefault(nil, forKey: Self.legacyCachedLLMModelsKey)
        normalizeSelectedModel()
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func setFetchedTranscriptionModels(_ models: [GeminiFetchedTranscriptionModel]) {
        let compatibleModels = Self.compatibleTranscriptionModels(from: models)
        _fetchedTranscriptionModels = compatibleModels
        if let data = try? JSONEncoder().encode(compatibleModels) {
            host?.setUserDefault(data, forKey: Self.cachedTranscriptionModelsKey)
        }
        host?.setUserDefault(nil, forKey: Self.legacyCachedTranscriptionModelsKey)

        if let selectedModelId,
           !resolvedTranscriptionModels.contains(where: { $0.id == selectedModelId }) {
            selectModel(Self.defaultTranscriptionModelId)
        }
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func setFetchedModelCatalog(_ catalog: GeminiModelCatalog) {
        setFetchedLLMModels(catalog.llmModels)
        setFetchedTranscriptionModels(catalog.transcriptionModels)
        host?.setUserDefault(now(), forKey: Self.modelCatalogRefreshDateKey)
    }

    func fetchModelCatalog() async -> GeminiModelCatalog {
        guard let apiKey = _apiKey, !apiKey.isEmpty else { return .empty }
        return await modelCatalogFetch(apiKey)
    }

    nonisolated private static func fetchModelCatalog(apiKey: String) async -> GeminiModelCatalog {
        var apiModels: [GeminiAPIModel] = []
        var nextPageToken: String?
        var requestedPageTokens = Set<String>()
        var pageCount = 0

        do {
            repeat {
                try Task.checkCancellation()
                guard pageCount < Self.maxModelCatalogPages else { return .empty }
                if let nextPageToken,
                   !requestedPageTokens.insert(nextPageToken).inserted {
                    return .empty
                }
                pageCount += 1

                guard let request = Self.makeModelsRequest(
                    apiKey: apiKey,
                    pageSize: 1_000,
                    pageToken: nextPageToken
                ) else { return .empty }

                let (data, response) = try await PluginHTTPClient.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse,
                      httpResponse.statusCode == 200 else { return .empty }

                let page = try JSONDecoder().decode(GeminiModelsPage.self, from: data)
                apiModels.append(contentsOf: page.models)
                nextPageToken = page.nextPageToken?.trimmingCharacters(in: .whitespacesAndNewlines)
                if nextPageToken?.isEmpty == true {
                    nextPageToken = nil
                }
            } while nextPageToken != nil

            return Self.makeModelCatalog(from: apiModels)
        } catch {
            return .empty
        }
    }

    fileprivate func fetchLLMModels() async -> [GeminiFetchedModel] {
        (await fetchModelCatalog()).llmModels
    }

    fileprivate func fetchTranscriptionModels() async -> [GeminiFetchedTranscriptionModel] {
        (await fetchModelCatalog()).transcriptionModels
    }

    nonisolated static func decodeModelCatalog(from data: Data) throws -> GeminiModelCatalog {
        let page = try JSONDecoder().decode(GeminiModelsPage.self, from: data)
        return makeModelCatalog(from: page.models)
    }

    nonisolated private static func makeModelCatalog(from models: [GeminiAPIModel]) -> GeminiModelCatalog {
        var seenLLMIds = Set<String>()
        let llmModels = models
            .compactMap { model -> GeminiFetchedModel? in
                let id = normalizedModelId(model.name)
                guard isCompatibleChatModel(model, normalizedId: id),
                      seenLLMIds.insert(id).inserted else { return nil }
                return GeminiFetchedModel(id: id, displayName: model.displayName)
            }
            .sorted { $0.id < $1.id }

        let availableIds = Set(models.map { normalizedModelId($0.name) })
        var seenTranscriptionIds = Set<String>()
        let transcriptionModels = models
            .compactMap { model -> GeminiFetchedTranscriptionModel? in
                let id = normalizedModelId(model.name)
                guard isDedicatedTranscriptionModelId(id),
                      seenTranscriptionIds.insert(id).inserted else { return nil }

                return GeminiFetchedTranscriptionModel(
                    id: id,
                    displayName: model.displayName,
                    liveModelId: liveModelId(forTranscriptionModelId: id, availableModelIds: availableIds)
                )
            }
            .sorted { $0.id < $1.id }

        return GeminiModelCatalog(
            llmModels: llmModels,
            transcriptionModels: transcriptionModels
        )
    }

    nonisolated private static func normalizedModelId(_ id: String) -> String {
        guard id.hasPrefix(modelIdPrefix) else { return id }
        return String(id.dropFirst(modelIdPrefix.count))
    }

    nonisolated private static func isCompatibleChatModel(
        _ model: GeminiAPIModel,
        normalizedId id: String
    ) -> Bool {
        guard id.hasPrefix("gemini-") else { return false }
        guard model.supportedGenerationMethods.contains(where: {
            $0.caseInsensitiveCompare("generateContent") == .orderedSame
        }) else { return false }
        return !excludedCompatibleModelTokens.contains { id.localizedCaseInsensitiveContains($0) }
    }

    nonisolated private static func isDedicatedTranscriptionModelId(_ id: String) -> Bool {
        id.hasPrefix("gemini-")
            && id.localizedCaseInsensitiveContains("-transcribe")
            && !id.localizedCaseInsensitiveContains("-transcribe-live")
    }

    /// Finds the Live model that belongs to a transcription model, among the
    /// models the API lists. Google names them in two ways:
    /// `gemini-3.5-transcribe` → `gemini-3.5-transcribe-live` and
    /// `gemini-transcribe-1` → `gemini-transcribe-live-1`.
    nonisolated private static func liveModelId(
        forTranscriptionModelId id: String,
        availableModelIds: Set<String>
    ) -> String? {
        var candidates: [String] = []
        if let range = id.range(of: "-transcribe") {
            var infixed = id
            infixed.insert(contentsOf: "-live", at: range.upperBound)
            candidates.append(infixed)
        }
        candidates.append("\(id)-live")
        return candidates.first { availableModelIds.contains($0) }
    }

    /// Gives the models of a cache from plugin 1.1.9 the Live models of the
    /// fallback list, which that version could not find.
    private static func addingFallbackLiveModels(
        to models: [GeminiFetchedTranscriptionModel]
    ) -> [GeminiFetchedTranscriptionModel] {
        let fallbackById = Dictionary(
            uniqueKeysWithValues: fallbackTranscriptionModels.map { ($0.id, $0) }
        )
        return models.map { model in
            guard model.liveModelId == nil,
                  let fallbackLiveModelId = fallbackById[model.id]?.liveModelId else {
                return model
            }
            return GeminiFetchedTranscriptionModel(
                id: model.id,
                displayName: model.displayName,
                liveModelId: fallbackLiveModelId
            )
        }
    }

    nonisolated private static func compatibleTranscriptionModels(
        from models: [GeminiFetchedTranscriptionModel]
    ) -> [GeminiFetchedTranscriptionModel] {
        var seenIds = Set<String>()
        return models.filter {
            isDedicatedTranscriptionModelId($0.id) && seenIds.insert($0.id).inserted
        }
    }

    nonisolated private static func makeModelsRequest(
        apiKey: String,
        pageSize: Int,
        pageToken: String? = nil
    ) -> URLRequest? {
        guard var components = URLComponents(string: modelsEndpoint) else { return nil }
        var queryItems = [URLQueryItem(name: "pageSize", value: String(pageSize))]
        if let pageToken, !pageToken.isEmpty {
            queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        components.queryItems = queryItems
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = 15
        return request
    }

    /// Validates the persisted selection against the current model list.
    /// `_selectedLLMModelId` (and thus `preferredModelId`) only ever holds an
    /// explicit, still-valid user selection — a fallback is never seeded into
    /// it or persisted, so the host cannot mistake the alphabetically-oldest
    /// fetched model for a deliberate choice. The stored value is kept even
    /// while invalid so it re-validates if the model reappears after a fetch.
    private func normalizeSelectedModel() {
        let storedModelId = host?.userDefault(forKey: Self.selectedLLMModelKey) as? String
        let supportedIds = Set(supportedModels.map(\.id))
        if let storedModelId, supportedIds.contains(storedModelId) {
            _selectedLLMModelId = storedModelId
        } else {
            _selectedLLMModelId = nil
        }
    }

    /// Reloads the catalog in the background when it is a day old, or when no
    /// catalog was loaded yet. Returns the running refresh, which the settings
    /// view awaits to show the new models. A refresh already running is
    /// returned instead of starting a second one.
    @discardableResult
    func refreshModelCatalogIfNeeded() -> Task<Void, Never>? {
        guard _apiKey?.isEmpty == false, host != nil else { return nil }

        let lastRefreshDate = host?.userDefault(forKey: Self.modelCatalogRefreshDateKey) as? Date
        // A date in the future, after the clock was set back, counts as stale.
        let cacheIsFresh = lastRefreshDate.map {
            let age = now().timeIntervalSince($0)
            return age >= 0 && age < Self.modelCatalogRefreshInterval
        } ?? false
        let hasCatalog = !_fetchedLLMModels.isEmpty || !_fetchedTranscriptionModels.isEmpty
        let fetch = modelCatalogFetch

        return state.withLock { state -> Task<Void, Never>? in
            if let running = state.modelCatalogRefreshTask { return running }
            guard !cacheIsFresh || !hasCatalog else { return nil }
            // Read with the registration: a key change or deactivation either
            // comes first or invalidates this refresh through
            // `cancelModelCatalogRefresh`.
            guard state.host != nil, let apiKey = state.apiKey, !apiKey.isEmpty else { return nil }

            state.modelCatalogRefreshGeneration += 1
            let generation = state.modelCatalogRefreshGeneration
            let task = Task { [weak self] in
                let catalog = await fetch(apiKey)
                await MainActor.run {
                    guard let self else { return }
                    let isCurrent = self.state.withLock { state in
                        guard state.modelCatalogRefreshGeneration == generation else { return false }
                        state.modelCatalogRefreshTask = nil
                        return true
                    }
                    guard isCurrent, !Task.isCancelled, !catalog.isEmpty else { return }
                    self.setFetchedModelCatalog(catalog)
                }
            }
            state.modelCatalogRefreshTask = task
            return task
        }
    }

    /// With `clearingHost`, a refresh that registers later finds no host,
    /// because both happen in one locked step.
    private func cancelModelCatalogRefresh(clearingHost: Bool = false) {
        let running = state.withLock { state in
            let running = state.modelCatalogRefreshTask
            state.modelCatalogRefreshTask = nil
            state.modelCatalogRefreshGeneration += 1
            if clearingHost { state.host = nil }
            return running
        }
        running?.cancel()
    }

    /// Checks every hour while the plugin is active and has a key. A failed
    /// refresh leaves the catalog date unchanged, so the next check tries again.
    private func startModelCatalogRechecks() {
        guard host != nil, _apiKey?.isEmpty == false else {
            stopModelCatalogRechecks()
            return
        }
        let interval = modelCatalogRecheckInterval
        let recheck = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.refreshModelCatalogIfNeeded()
            }
        }
        let previous = state.withLock { state in
            let previous = state.modelCatalogRecheckTask
            state.modelCatalogRecheckTask = recheck
            return previous
        }
        previous?.cancel()
    }

    private func stopModelCatalogRechecks() {
        let recheck = state.withLock { state in
            let recheck = state.modelCatalogRecheckTask
            state.modelCatalogRecheckTask = nil
            return recheck
        }
        recheck?.cancel()
    }

    var runsModelCatalogRechecks: Bool {
        state.withLock { $0.modelCatalogRecheckTask != nil }
    }
}

// MARK: - Gemini Live Transcription

protocol GeminiLiveWebSocket: Sendable {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func close(code: URLSessionWebSocketTask.CloseCode)
}

private final class GeminiURLSessionWebSocket: GeminiLiveWebSocket, @unchecked Sendable {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask

    init(url: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = GeminiLiveTranscriptionSession.connectionLifetimeSeconds
        session = URLSession(configuration: configuration)
        socket = session.webSocketTask(with: url)
    }

    func resume() { socket.resume() }
    func send(_ message: URLSessionWebSocketTask.Message) async throws { try await socket.send(message) }
    func receive() async throws -> URLSessionWebSocketTask.Message { try await socket.receive() }
    func close(code: URLSessionWebSocketTask.CloseCode) {
        socket.cancel(with: code, reason: nil)
        session.invalidateAndCancel()
    }
}

struct GeminiLiveConfiguration: Equatable, Sendable {
    let apiKey: String
    let modelId: String
    let mode: GeminiTranscriptionMode
    let languageCodes: [String]
    let customVocabulary: [String]
}

/// Keeps one unused connection ready. A consumed session is never reused: its
/// server-side transcript must not become context for the next dictation.
///
/// Gemini closes a session with code 1008, without a `goAway`, when the client
/// sends nothing after setup. Its documentation names 120 seconds, but both
/// transcription Live models closed idle sessions after 60 seconds, and
/// WebSocket pings did not delay that. So the ready connection is closed after
/// `standbyLifetime` instead of kept alive, and the next dictation connects anew.
actor GeminiLiveSessionPool {
    typealias Factory = @Sendable (GeminiLiveConfiguration) async throws -> GeminiLiveTranscriptionSession
    private struct Standby {
        let configuration: GeminiLiveConfiguration
        let task: Task<GeminiLiveTranscriptionSession, Error>
    }

    private let factory: Factory
    private let standbyLifetime: Duration
    private var standby: Standby?
    private var stopped = false

    init(
        standbyLifetime: Duration = .seconds(45),
        factory: @escaping Factory = { configuration in
            try await GeminiLiveTranscriptionSession.connect(
                apiKey: configuration.apiKey, modelId: configuration.modelId,
                mode: configuration.mode, languageCodes: configuration.languageCodes,
                customVocabulary: configuration.customVocabulary
            )
        }
    ) {
        self.factory = factory
        self.standbyLifetime = standbyLifetime
    }

    func checkout(
        configuration: GeminiLiveConfiguration,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> GeminiLiveTranscriptionSession {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        // Claim before suspending so concurrent dictations cannot share a socket.
        let candidate = standby
        standby = nil
        if let candidate {
            if candidate.configuration == configuration {
                do {
                    let session = try await withTaskCancellationHandler {
                        try await candidate.task.value
                    } onCancel: {
                        Self.discard(candidate)
                    }
                    if try await claim(session, configuration: configuration, onProgress: onProgress) {
                        return session
                    }
                } catch {
                    try Task.checkCancellation()
                    guard !stopped else { throw CancellationError() }
                    // A failed or expired warm connection must not fail a new dictation.
                }
            } else {
                Self.discard(candidate)
            }
        }

        let session = try await factory(configuration)
        guard try await claim(session, configuration: configuration, onProgress: onProgress) else {
            throw PluginTranscriptionError.networkError("Gemini Live connection closed before dictation started.")
        }
        return session
    }

    private func claim(
        _ session: GeminiLiveTranscriptionSession,
        configuration: GeminiLiveConfiguration,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> Bool {
        guard !stopped, !Task.isCancelled else {
            await session.cancel()
            throw CancellationError()
        }
        let claimed = await session.claim(onProgress: onProgress, onFinished: { [weak self] in
            await self?.prewarm(configuration: configuration)
        })
        guard !stopped, !Task.isCancelled else {
            await session.cancel()
            throw CancellationError()
        }
        return claimed
    }

    func prewarm(configuration: GeminiLiveConfiguration) {
        guard !stopped else { return }
        if standby?.configuration == configuration { return }
        if let standby { Self.discard(standby) }
        let factory = factory
        let standbyLifetime = standbyLifetime
        standby = Standby(configuration: configuration, task: Task {
            let session = try await factory(configuration)
            guard !Task.isCancelled else {
                await session.cancel()
                throw CancellationError()
            }
            await session.prepareStandby(lifetime: standbyLifetime)
            return session
        })
    }

    func shutdown() {
        stopped = true
        if let standby { Self.discard(standby) }
        standby = nil
    }

    private nonisolated static func discard(_ standby: Standby) {
        standby.task.cancel()
        Task {
            if let session = try? await standby.task.value { await session.cancel() }
        }
    }
}

actor GeminiLiveTranscriptionSession: LiveTranscriptionSession {
    // Gemini's nominal connection lifetime is about ten minutes. Reserve nine
    // minutes of recording plus finalization when handing over a warm socket;
    // this is not session resumption for recordings beyond the provider limit.
    nonisolated static let connectionLifetimeSeconds: TimeInterval = 600
    private static let minimumRecordingLifetime: Duration = .seconds(540)
    private static let webSocketEndpoint =
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    private static let pcmChunkSampleCount = 1_600
    private static let setupTimeout: Duration = .seconds(10)
    // A completion is not an acknowledgement of audio sent around a turn
    // boundary. Leave near-send events uncredited and use the bounded fallback.
    // This conservative VAD/network allowance is not a server ordering guarantee.
    private static let completionAttributionDelay: Duration = .seconds(1)
    // Text that is still arriving after release extends the wait by this much,
    // up to maximumFinishTime, so a slow final transcript is not cut off.
    private static let transcriptIdleExtension: Duration = .seconds(1)
    private let finishTimeout: Duration
    private let maximumFinishTime: Duration
    private let completionSettleTime: Duration
    private let speechResumeGrace: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private let connectionOpenedAt: ContinuousClock.Instant
    private let socket: any GeminiLiveWebSocket
    private var onProgress: (@Sendable (String) -> Bool)?
    private var onFinished: (@Sendable () async -> Void)?
    private var receiveTask: Task<Void, Never>?
    private var finishTask: Task<PluginTranscriptionResult, Error>?
    private var expiryTask: Task<Void, Never>?
    private var standbyDeadline: ContinuousClock.Instant?
    /// The connection waits for a dictation and its closing time is set.
    var isStandby: Bool { standbyDeadline != nil }
    private var collector: GeminiLiveTranscriptCollector
    private var longestPreviewLength = 0
    private var setupComplete = false
    private var claimed = false
    private var audioRevision = 0
    private var lastNonSilentAudioRevision = 0
    private var lastNonSilentAudioSentAt: ContinuousClock.Instant?
    private var nonSilentSendsInFlight = 0
    private var completionAudioRevision: Int?
    private var completionReceivedAt: ContinuousClock.Instant?
    private var lastTranscriptAt: ContinuousClock.Instant?
    // Gemini's server VAD reports ACTIVITY_START and ACTIVITY_END. A final
    // transcript and a completion after the latest start, followed by an end,
    // cover everything the server heard as speech, even when the microphone
    // keeps sending room noise.
    private var serverSpeechEnded = false
    private var serverTurnCompletedAt: ContinuousClock.Instant?
    private var serverTurnHasFinalTranscript = false
    // Transcripts and completions carry no turn reference. Once a new turn
    // starts before the previous one delivered its final transcript and its
    // completion, later events cannot be assigned to a turn, so the dictation
    // falls back to the bounded wait instead of settling early.
    private var serverTurnStarted = false
    private var serverTurnAttributionAmbiguous = false
    // An interrupted turn ends with interrupted, then turnComplete, and a
    // generationComplete may be followed by a delayed turnComplete. Either
    // turnComplete belongs to the earlier turn, not to resumed speech.
    private var interruptedTurnCompletesAwaited = 0
    private var turnCompletesAwaitedAfterGeneration = 0
    private var latestError: String?
    private var socketClosed = false
    private var serverClosing = false
    private var cancelled = false
    private var endSignalSentAt: ContinuousClock.Instant?

    private init(
        socket: any GeminiLiveWebSocket,
        mode: GeminiTranscriptionMode,
        finishTimeout: Duration,
        maximumFinishTime: Duration,
        completionSettleTime: Duration,
        speechResumeGrace: Duration,
        now: @Sendable @escaping () -> ContinuousClock.Instant,
        onProgress: (@Sendable (String) -> Bool)?
    ) {
        self.socket = socket
        self.collector = GeminiLiveTranscriptCollector(mode: mode)
        self.finishTimeout = finishTimeout
        self.maximumFinishTime = max(finishTimeout, maximumFinishTime)
        self.completionSettleTime = completionSettleTime
        self.speechResumeGrace = speechResumeGrace
        self.now = now
        self.connectionOpenedAt = now()
        self.onProgress = onProgress
    }

    static func connect(
        apiKey: String,
        modelId: String,
        mode: GeminiTranscriptionMode,
        languageCodes: [String],
        customVocabulary: [String],
        socket suppliedSocket: (any GeminiLiveWebSocket)? = nil,
        finishTimeout: Duration = .seconds(3),
        maximumFinishTime: Duration = .seconds(5),
        completionSettleTime: Duration = .milliseconds(200),
        speechResumeGrace: Duration = .milliseconds(800),
        now: @Sendable @escaping () -> ContinuousClock.Instant = { .now },
        onProgress: (@Sendable (String) -> Bool)? = nil
    ) async throws -> GeminiLiveTranscriptionSession {
        try ensureNetworkAccessIsAllowed()
        guard var components = URLComponents(string: webSocketEndpoint) else {
            throw PluginTranscriptionError.apiError("Invalid Gemini Live API URL.")
        }
        components.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        guard let url = components.url else {
            throw PluginTranscriptionError.apiError("Invalid Gemini Live API URL.")
        }

        let session = GeminiLiveTranscriptionSession(
            socket: suppliedSocket ?? GeminiURLSessionWebSocket(url: url),
            mode: mode,
            finishTimeout: finishTimeout,
            maximumFinishTime: maximumFinishTime,
            completionSettleTime: completionSettleTime,
            speechResumeGrace: speechResumeGrace,
            now: now,
            onProgress: onProgress
        )
        return try await withTaskCancellationHandler {
            do {
                try await session.start(
                    modelId: modelId, mode: mode,
                    languageCodes: languageCodes, customVocabulary: customVocabulary
                )
                try Task.checkCancellation()
                return session
            } catch {
                await session.cancel()
                throw error
            }
        } onCancel: {
            Task { await session.cancel() }
        }
    }

    private func start(
        modelId: String,
        mode: GeminiTranscriptionMode,
        languageCodes: [String],
        customVocabulary: [String]
    ) async throws {
        socket.resume()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
        let setupMessage = try Self.makeSetupMessage(
            modelId: modelId, mode: mode,
            languageCodes: languageCodes, customVocabulary: customVocabulary
        )
        try await socket.send(.string(setupMessage))
        try await waitForSetup()
    }

    /// Closes the unclaimed connection after `lifetime`, or sooner when its age
    /// leaves too little time for a recording, which is 55 seconds after
    /// connecting. The pool's 45 seconds end it well before Gemini closes an
    /// idle session after 60 seconds.
    func prepareStandby(lifetime: Duration) {
        guard !claimed, !socketClosed else { return }
        let currentTime = now()
        let deadline = min(currentTime.advanced(by: lifetime), latestSafeClaimTime)
        guard currentTime < deadline else {
            closeSocket(code: .goingAway)
            return
        }
        standbyDeadline = deadline
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: currentTime.duration(to: deadline)) } catch { return }
            await self?.expireStandby()
        }
    }

    func claim(
        onProgress: @Sendable @escaping (String) -> Bool,
        onFinished: @Sendable @escaping () async -> Void
    ) -> Bool {
        guard !claimed, !socketClosed, !serverClosing, !cancelled, latestError == nil,
              finishTask == nil, audioRevision == 0,
              now() < latestSafeClaimTime,
              standbyDeadline.map({ now() < $0 }) ?? true else {
            closeSocket(code: .goingAway)
            return false
        }
        claimed = true
        stopStandbyMaintenance()
        self.onProgress = onProgress
        self.onFinished = onFinished
        return true
    }

    private var latestSafeClaimTime: ContinuousClock.Instant {
        connectionOpenedAt.advanced(
            by: .seconds(Self.connectionLifetimeSeconds) - Self.minimumRecordingLifetime - maximumFinishTime
        )
    }

    private func expireStandby() {
        guard standbyDeadline != nil else { return }
        closeSocket(code: .goingAway)
    }

    private func stopStandbyMaintenance() {
        standbyDeadline = nil
        expiryTask?.cancel()
        expiryTask = nil
    }

    func appendAudio(samples: [Float]) async throws {
        try Task.checkCancellation()
        guard finishTask == nil, !cancelled else { return }
        if let latestError { throw PluginTranscriptionError.apiError(latestError) }
        guard !socketClosed else { throw PluginTranscriptionError.networkError("Gemini Live connection closed.") }
        guard !samples.isEmpty else { return }
        var offset = 0
        while offset < samples.count {
            try Task.checkCancellation()
            guard finishTask == nil, !cancelled else { return }
            let end = min(offset + Self.pcmChunkSampleCount, samples.count)
            let pcmData = Self.pcm16Data(from: samples[offset..<end])
            let message = try Self.makeRealtimeAudioMessage(pcmData)
            audioRevision += 1
            // Digital silence cannot add words to a completed turn. Still send
            // it for server VAD, but preserve completion. Any nonzero PCM sample
            // invalidates completion, including between chunks of this append;
            // do not classify quiet speech as silence with an amplitude cutoff.
            let containsNonSilentAudio = pcmData.contains(where: { $0 != 0 })
            if containsNonSilentAudio {
                lastNonSilentAudioRevision = audioRevision
                nonSilentSendsInFlight += 1
            }
            defer {
                if containsNonSilentAudio { nonSilentSendsInFlight -= 1 }
            }
            do {
                try await socket.send(.string(message))
                if containsNonSilentAudio { lastNonSilentAudioSentAt = now() }
            } catch {
                latestError = error.localizedDescription
                throw PluginTranscriptionError.networkError(error.localizedDescription)
            }
            offset = end
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        let task: Task<PluginTranscriptionResult, Error>
        if let finishTask {
            task = finishTask
        } else {
            task = Task { try await self.performFinish() }
            finishTask = task
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
            Task { await self.cancel() }
        }
    }

    private func performFinish() async throws -> PluginTranscriptionResult {
        let finishStartedAt = now()
        // Include a stalled audioStreamEnd send in the total release budget.
        let deadline = finishStartedAt.advanced(by: finishTimeout)
        let limit = finishStartedAt.advanced(by: maximumFinishTime)
        let endSignal = Task {
            do {
                try await socket.send(.string(Self.audioStreamEndMessage))
                endSignalSentAt = now()
            } catch {
                if !socketClosed { latestError = error.localizedDescription }
            }
        }
        defer {
            endSignal.cancel()
            closeSocket(code: .normalClosure)
        }
        while latestError == nil, !socketClosed,
              now() < finishDeadline(base: deadline, limit: limit, finishStartedAt: finishStartedAt) {
            try Task.checkCancellation()
            if endSignalSentAt != nil, hasSettledCompletion { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        // After goAway, Gemini ends the connection shortly. Unless the end of the
        // recording settled before that, its text may stop short, so TypeWhisper
        // transcribes the whole recording instead.
        if serverClosing, !(endSignalSentAt != nil && hasSettledCompletion) {
            throw PluginTranscriptionError.apiError(
                "Gemini Live ended the connection before the end of the recording was transcribed."
            )
        }
        // Final text alone ends the dictation. When only interim text came for the
        // end of the recording, because Gemini omitted its final transcript or the
        // connection dropped, the error makes TypeWhisper transcribe the whole
        // recording instead, as TypeWhisper for iOS does.
        let result = try finalResult()
        closeSocket(code: .normalClosure)
        let callback = onFinished
        onFinished = nil
        await callback?()
        try Task.checkCancellation()
        return result
    }

    /// Waits past the base budget only while Gemini still delivers text for the
    /// released audio, and never past the hard limit.
    private func finishDeadline(
        base: ContinuousClock.Instant,
        limit: ContinuousClock.Instant,
        finishStartedAt: ContinuousClock.Instant
    ) -> ContinuousClock.Instant {
        guard let lastTranscriptAt, lastTranscriptAt > finishStartedAt else { return base }
        return min(limit, max(base, lastTranscriptAt.advanced(by: Self.transcriptIdleExtension)))
    }

    var hasSettledCompletion: Bool {
        guard !serverTurnAttributionAmbiguous,
              !collector.hasUncommittedInterimText, !collector.resultText.isEmpty else { return false }
        return hasSettledAttributedCompletion || hasSettledServerTurn
    }

    private var hasSettledAttributedCompletion: Bool {
        guard completionAudioRevision == lastNonSilentAudioRevision,
              let completionReceivedAt else { return false }
        return isSettled(after: completionReceivedAt)
    }

    // A real microphone keeps sending room noise after a completed turn, which
    // the audio revision check above never credits. Gemini's VAD still reports
    // that no speech followed. The grace after audioStreamEnd lets speech that
    // resumed just before release report ACTIVITY_START first. Gemini's flush
    // after audioStreamEnd arrived 0.22-0.47 s after release in live tests, so
    // the default leaves margin for a late start.
    private var hasSettledServerTurn: Bool {
        guard serverSpeechEnded, serverTurnHasFinalTranscript,
              let serverTurnCompletedAt, let endSignalSentAt,
              now() >= endSignalSentAt.advanced(by: speechResumeGrace) else { return false }
        return isSettled(after: serverTurnCompletedAt)
    }

    private func isSettled(after completionAt: ContinuousClock.Instant) -> Bool {
        // Input transcription and generation completion have no guaranteed order.
        let lastUpdate = max(completionAt, lastTranscriptAt ?? completionAt)
        return now() >= lastUpdate.advanced(by: completionSettleTime)
    }

    func cancel() async {
        guard !cancelled else { return }
        cancelled = true
        finishTask?.cancel()
        onFinished = nil
        closeSocket(code: .goingAway)
    }

    private func waitForSetup() async throws {
        let deadline = ContinuousClock.now.advanced(by: Self.setupTimeout)
        while !setupComplete, latestError == nil, !socketClosed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
        if let latestError { throw PluginTranscriptionError.apiError(latestError) }
        guard setupComplete, !socketClosed else {
            throw PluginTranscriptionError.networkError("Timed out while connecting to Gemini Live transcription.")
        }
    }

    private func receiveLoop() async {
        while !Task.isCancelled {
            do {
                try handle(try await socket.receive())
            } catch {
                guard !socketClosed, !cancelled else { return }
                latestError = error.localizedDescription
                closeSocket(code: .abnormalClosure)
                return
            }
        }
    }

    func handle(_ message: URLSessionWebSocketTask.Message) throws {
        guard !socketClosed else { return }
        let data: Data
        switch message {
        case .data(let messageData): data = messageData
        case .string(let text): data = Data(text.utf8)
        @unknown default: return
        }
        let response = try JSONDecoder().decode(GeminiLiveResponse.self, from: data)
        if response.setupComplete != nil { setupComplete = true }
        if let message = response.error?.message, !message.isEmpty {
            latestError = message
            closeSocket(code: .abnormalClosure)
            return
        }
        if response.goAway != nil {
            serverClosing = true
            if !claimed {
                closeSocket(code: .goingAway)
                return
            }
        }
        switch response.voiceActivity?.type {
        case "ACTIVITY_START":
            if serverTurnStarted, !serverTurnHasFinalTranscript || serverTurnCompletedAt == nil {
                serverTurnAttributionAmbiguous = true
            }
            serverTurnStarted = true
            serverSpeechEnded = false
            serverTurnCompletedAt = nil
            serverTurnHasFinalTranscript = false
        case "ACTIVITY_END":
            serverSpeechEnded = true
        default:
            break
        }
        guard let content = response.serverContent else { return }
        // Smart leaves the text out when a spoken edit such as "Delete everything"
        // cleared the transcript.
        let finalText = collector.mode == .smart
            ? content.inputTranscription.map { $0.text ?? "" }
            : content.inputTranscription?.text
        let preview = collector.apply(
            interimText: content.interimInputTranscription?.text,
            finalText: finalText
        )
        if let preview {
            lastTranscriptAt = now()
            longestPreviewLength = max(longestPreviewLength, Self.contentLength(preview))
        }
        let receivedAt = now()
        let canAttributeCompletion = nonSilentSendsInFlight == 0
            && (lastNonSilentAudioSentAt.map {
                receivedAt >= $0.advanced(by: Self.completionAttributionDelay)
            } ?? true)
        if let finalText, collector.mode == .smart || finalText.contains(where: { !$0.isWhitespace }) {
            serverTurnHasFinalTranscript = true
        }
        if content.interrupted == true { interruptedTurnCompletesAwaited += 1 }
        var isCompletion = content.generationComplete == true
        // A combined generationComplete + turnComplete completes its own turn
        // and leaves earlier pending turnCompletes untouched.
        if content.turnComplete == true, content.generationComplete != true {
            if interruptedTurnCompletesAwaited > 0 {
                interruptedTurnCompletesAwaited -= 1
            } else if turnCompletesAwaitedAfterGeneration > 0 {
                turnCompletesAwaitedAfterGeneration -= 1
            } else {
                isCompletion = true
            }
        }
        if content.generationComplete == true, content.turnComplete != true {
            turnCompletesAwaitedAfterGeneration += 1
        }
        if isCompletion { serverTurnCompletedAt = receivedAt }
        if isCompletion, canAttributeCompletion {
            completionAudioRevision = lastNonSilentAudioRevision
            completionReceivedAt = receivedAt
        }
        // Empty after "Delete everything", so the app can clear its preview.
        if let preview { _ = onProgress?(preview) }
    }

    private func finalResult() throws -> PluginTranscriptionResult {
        let text = collector.resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty, let latestError { throw PluginTranscriptionError.apiError(latestError) }
        guard !text.isEmpty else {
            throw PluginTranscriptionError.apiError("Gemini Live transcription returned no text.")
        }
        guard !collector.hasUncommittedInterimText else {
            throw PluginTranscriptionError.apiError("Gemini Live returned only interim text for the end of the recording.")
        }
        // TypeWhisper inserts the live preview instead of a final text of up to eight
        // characters when the preview is at least four times as long. After a spoken edit,
        // that preview can still hold the deleted text.
        let length = Self.contentLength(text)
        if collector.mode == .smart, length <= 8, longestPreviewLength >= max(12, 4 * length) {
            throw PluginTranscriptionError.apiError("Gemini Live shortened the transcript to a few characters.")
        }
        return PluginTranscriptionResult(text: text)
    }

    private static func contentLength(_ text: String) -> Int {
        text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
    }

    private func closeSocket(code: URLSessionWebSocketTask.CloseCode) {
        guard !socketClosed else { return }
        socketClosed = true
        stopStandbyMaintenance()
        receiveTask?.cancel()
        receiveTask = nil
        socket.close(code: code)
    }

    static func makeSetupMessage(
        modelId: String,
        mode: GeminiTranscriptionMode,
        languageCodes: [String],
        customVocabulary: [String]
    ) throws -> String {
        var transcriptionConfig: [String: Any] = ["mode": mode.rawValue.uppercased()]
        if !languageCodes.isEmpty {
            transcriptionConfig["languageCodes"] = languageCodes
        }
        if !customVocabulary.isEmpty {
            transcriptionConfig["customVocabulary"] = Array(
                customVocabulary.prefix(GeminiPlugin.dictionaryTermsMaxCount)
            )
        }

        let body: [String: Any] = [
            "setup": [
                "model": "models/\(modelId)",
                "generationConfig": ["responseModalities": ["TEXT"]],
                "inputAudioTranscription": transcriptionConfig,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else {
            throw PluginTranscriptionError.apiError("Failed to encode Gemini Live setup message.")
        }
        return text
    }

    static func makeRealtimeAudioMessage(_ pcmData: Data) throws -> String {
        let body: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "data": pcmData.base64EncodedString(),
                    "mimeType": "audio/pcm;rate=16000",
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        guard let text = String(data: data, encoding: .utf8) else {
            throw PluginTranscriptionError.apiError("Failed to encode Gemini Live audio message.")
        }
        return text
    }

    static let audioStreamEndMessage = #"{"realtimeInput":{"audioStreamEnd":true}}"#

    static func pcm16Data(from samples: ArraySlice<Float>) -> Data {
        var data = Data(capacity: samples.count * MemoryLayout<Int16>.size)
        for sample in samples {
            let clamped = max(-1, min(1, sample))
            var value = Int16(clamped * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func ensureNetworkAccessIsAllowed() throws {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--store-screenshots") {
            throw URLError(.notConnectedToInternet)
        }
        #endif
    }
}

/// Verbatim finals hold only the latest speech segment. A Smart final holds the
/// whole transcript so far, in which Gemini may have changed earlier sentences,
/// for example after "no, four people", so it replaces everything before it.
/// Interim text is the current segment in both modes.
struct GeminiLiveTranscriptCollector: Sendable {
    let mode: GeminiTranscriptionMode
    private var committedText = ""
    private var interimText = ""

    init(mode: GeminiTranscriptionMode) {
        self.mode = mode
    }

    var resultText: String {
        Self.combined(committed: committedText, interim: interimText)
    }

    var hasUncommittedInterimText: Bool {
        !interimText.isEmpty
    }

    mutating func apply(interimText newInterim: String?, finalText newFinal: String?) -> String? {
        if mode == .smart, let final = Self.normalized(newFinal) {
            committedText = final
            interimText = ""
            return resultText
        }

        if let final = Self.normalized(newFinal), !final.isEmpty {
            if committedText.isEmpty || final.hasPrefix(committedText) {
                committedText = final
            } else if !committedText.hasSuffix(final) {
                committedText = Self.joined(committedText, final)
            }
            interimText = ""
            return resultText
        }

        if let interim = Self.normalized(newInterim), !interim.isEmpty {
            interimText = interim
            return resultText
        }
        return nil
    }

    private static func combined(committed: String, interim: String) -> String {
        guard !committed.isEmpty else { return interim }
        guard !interim.isEmpty else { return committed }
        if interim.hasPrefix(committed) { return interim }
        if committed.hasSuffix(interim) { return committed }
        return joined(committed, interim)
    }

    private static func joined(_ lhs: String, _ rhs: String) -> String {
        guard !lhs.isEmpty else { return rhs }
        guard !rhs.isEmpty else { return lhs }
        if lhs.last?.isWhitespace == true || rhs.first?.isWhitespace == true {
            return lhs + rhs
        }
        return lhs + " " + rhs
    }

    private static func normalized(_ text: String?) -> String? {
        text?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct GeminiLiveResponse: Decodable, Sendable {
    let setupComplete: EmptyObject?
    let goAway: EmptyObject?
    let serverContent: ServerContent?
    let voiceActivity: VoiceActivity?
    let error: APIError?

    struct EmptyObject: Decodable, Sendable {}

    struct VoiceActivity: Decodable, Sendable {
        let type: String?

        // Live responses use type; the published SDK types name it voiceActivityType.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = try container.decodeIfPresent(String.self, forKey: .type)
                ?? container.decodeIfPresent(String.self, forKey: .voiceActivityType)
        }

        private enum CodingKeys: String, CodingKey {
            case type
            case voiceActivityType
        }
    }

    struct ServerContent: Decodable, Sendable {
        let interimInputTranscription: Transcription?
        let inputTranscription: Transcription?
        let turnComplete: Bool?
        let interrupted: Bool?
        let generationComplete: Bool?
    }

    struct Transcription: Decodable, Sendable {
        let text: String?
    }

    struct APIError: Decodable, Sendable {
        let message: String?
    }
}

// MARK: - Native Models API

private struct GeminiModelsPage: Decodable, Sendable {
    let models: [GeminiAPIModel]
    let nextPageToken: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        models = try container.decodeIfPresent([GeminiAPIModel].self, forKey: .models) ?? []
        nextPageToken = try container.decodeIfPresent(String.self, forKey: .nextPageToken)
    }

    private enum CodingKeys: String, CodingKey {
        case models
        case nextPageToken
    }
}

private struct GeminiAPIModel: Decodable, Sendable {
    let name: String
    let displayName: String?
    let supportedGenerationMethods: [String]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        supportedGenerationMethods = try container.decodeIfPresent(
            [String].self,
            forKey: .supportedGenerationMethods
        ) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case displayName
        case supportedGenerationMethods
    }
}

// MARK: - Fetched Model

struct GeminiFetchedModel: Codable, Sendable {
    let id: String
    let displayName: String?
}

struct GeminiFetchedTranscriptionModel: Codable, Sendable {
    let id: String
    let displayName: String?
    let liveModelId: String?

    init(id: String, displayName: String?, liveModelId: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.liveModelId = liveModelId
    }
}

struct GeminiModelCatalog: Sendable {
    let llmModels: [GeminiFetchedModel]
    let transcriptionModels: [GeminiFetchedTranscriptionModel]

    static let empty = GeminiModelCatalog(llmModels: [], transcriptionModels: [])

    var isEmpty: Bool {
        llmModels.isEmpty && transcriptionModels.isEmpty
    }
}

enum GeminiAudioInput: Sendable {
    case uploaded(GeminiUploadedFile)
    case inline(PluginAudioUploadFile)
}

struct GeminiUploadedFile: Sendable, Equatable {
    let name: String
    let uri: String
    let mimeType: String
}

private struct GeminiFileUploadResponse: Decodable, Sendable {
    let file: File

    struct File: Decodable, Sendable {
        let name: String
        let uri: String
        let mimeType: String?
    }
}

private struct GeminiInteractionResponse: Decodable, Sendable {
    let status: String?
    let outputText: String?
    let steps: [Step]?
    let outputs: [Step]?
    let error: APIError?

    enum CodingKeys: String, CodingKey {
        case status
        case outputText = "output_text"
        case steps
        case outputs
        case error
    }

    struct Step: Decodable, Sendable {
        let type: String?
        let content: [Content]?
    }

    struct Content: Decodable, Sendable {
        let type: String?
        let text: String?
    }

    struct APIError: Decodable, Sendable {
        let message: String?
    }
}

// MARK: - Settings View

private struct GeminiSettingsView: View {
    let plugin: GeminiPlugin
    @State private var apiKeyInput = ""
    @State private var isValidating = false
    @State private var validationResult: Bool?
    @State private var showApiKey = false
    @State private var selectedLLMModel: String = ""
    @State private var selectedTranscriptionModel: String = ""
    @State private var transcriptionMode: GeminiTranscriptionMode = .verbatim
    @State private var llmTemperatureMode: PluginLLMTemperatureMode = .providerDefault
    @State private var llmTemperatureValue: Double = 0.3
    @State private var fetchedLLMModels: [GeminiFetchedModel] = []
    @State private var fetchedTranscriptionModels: [GeminiFetchedTranscriptionModel] = []
    private let bundle = Bundle(for: GeminiPlugin.self)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // API Key Section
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

                    if plugin.isAvailable {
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
            }

            if plugin.isAvailable {
                Divider()

                // LLM Model Selection
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("LLM Model", bundle: bundle)
                            .font(.headline)

                        Spacer()

                        Button {
                            refreshModels()
                        } label: {
                            Label(String(localized: "Refresh", bundle: bundle), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(Text("Refresh LLM models", bundle: bundle))
                    }

                    Picker(String(localized: "Model", bundle: bundle), selection: $selectedLLMModel) {
                        ForEach(plugin.supportedModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedLLMModel) {
                        plugin.selectLLMModel(selectedLLMModel)
                    }

                    if fetchedLLMModels.isEmpty {
                        Text("Using default models. Press Refresh to fetch all available models.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Transcription Model", bundle: bundle)
                            .font(.headline)

                        Spacer()

                        Button {
                            refreshModels()
                        } label: {
                            Label(String(localized: "Refresh", bundle: bundle), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(Text("Refresh transcription models", bundle: bundle))
                    }

                    Picker(String(localized: "Transcription Model", bundle: bundle), selection: $selectedTranscriptionModel) {
                        ForEach(plugin.transcriptionModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedTranscriptionModel) {
                        plugin.selectModel(selectedTranscriptionModel)
                    }

                    if fetchedTranscriptionModels.isEmpty {
                        Text("Using built-in transcription models until the Gemini catalog is available.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Picker(selection: $transcriptionMode) {
                        Text("Verbatim", bundle: bundle).tag(GeminiTranscriptionMode.verbatim)
                        Text("Smart", bundle: bundle).tag(GeminiTranscriptionMode.smart)
                    } label: {
                        Text("Transcription Mode", bundle: bundle)
                    }
                    .onChange(of: transcriptionMode) {
                        plugin.setTranscriptionMode(transcriptionMode)
                    }

                    Text("Verbatim preserves fillers, repetitions, and self-corrections. Smart cleans up and formats the text.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Temperature", bundle: bundle)
                        .font(.headline)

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
                }
            }

            Text("API keys are stored securely in the Keychain", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .onAppear {
            if let key = plugin._apiKey, !key.isEmpty {
                apiKeyInput = key
            }
            selectedLLMModel = plugin.selectedLLMModelId ?? plugin.defaultLLMModelId ?? ""
            selectedTranscriptionModel = plugin.selectedModelId ?? ""
            transcriptionMode = plugin.transcriptionMode
            llmTemperatureMode = plugin.llmTemperatureMode
            llmTemperatureValue = plugin.llmTemperatureValue
            fetchedLLMModels = plugin._fetchedLLMModels
            fetchedTranscriptionModels = plugin._fetchedTranscriptionModels
        }
        .task {
            // A catalog that is a day old reloads when the settings open, so the
            // pickers offer models Google added since.
            guard let refresh = plugin.refreshModelCatalogIfNeeded() else { return }
            await refresh.value
            fetchedLLMModels = plugin._fetchedLLMModels
            fetchedTranscriptionModels = plugin._fetchedTranscriptionModels
            selectedTranscriptionModel = plugin.selectedModelId ?? ""
            if !plugin.supportedModels.contains(where: { $0.id == selectedLLMModel }) {
                selectedLLMModel = plugin.selectedLLMModelId ?? plugin.defaultLLMModelId ?? ""
            }
        }
    }

    private func saveApiKey() {
        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }

        plugin.setApiKey(trimmedKey)

        isValidating = true
        validationResult = nil
        Task {
            let isValid = await plugin.validateApiKey(trimmedKey)
            if isValid {
                let catalog = await plugin.fetchModelCatalog()
                await MainActor.run {
                    isValidating = false
                    validationResult = true
                    applyModelCatalog(catalog)
                }
            } else {
                await MainActor.run {
                    isValidating = false
                    validationResult = false
                }
            }
        }
    }

    private func refreshModels() {
        Task {
            let catalog = await plugin.fetchModelCatalog()
            await MainActor.run {
                applyModelCatalog(catalog)
            }
        }
    }

    private func applyModelCatalog(_ catalog: GeminiModelCatalog) {
        guard !catalog.isEmpty else { return }
        plugin.setFetchedModelCatalog(catalog)

        fetchedLLMModels = catalog.llmModels
        if !plugin.supportedModels.contains(where: { $0.id == selectedLLMModel }),
           let fallback = plugin.defaultLLMModelId {
            selectedLLMModel = fallback
            plugin.selectLLMModel(fallback)
        }

        fetchedTranscriptionModels = catalog.transcriptionModels
        if !plugin.transcriptionModels.contains(where: { $0.id == selectedTranscriptionModel }),
           let fallback = plugin.selectedModelId ?? plugin.transcriptionModels.first?.id {
            selectedTranscriptionModel = fallback
            plugin.selectModel(fallback)
        }
    }
}
