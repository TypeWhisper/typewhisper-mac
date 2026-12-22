import AVFoundation
import Foundation
import SwiftUI
import TypeWhisperPluginSDK

// MARK: - Plugin Entry Point

@objc(OpenRouterPlugin)
final class OpenRouterPlugin: NSObject,
    TranscriptionEnginePlugin,
    DictionaryTermsCapabilityProviding,
    LLMProviderPlugin,
    LLMTemperatureAndEffortControllableProvider,
    LLMModelSelectable,
    @unchecked Sendable
{
    static let pluginId = "com.typewhisper.openrouter"
    static let pluginName = "OpenRouter"

    fileprivate var host: HostServices?
    fileprivate var _apiKey: String?
    fileprivate var _selectedModelId: String?
    fileprivate var _selectedLLMModelId: String?
    fileprivate var _llmTemperatureModeRaw: String = PluginLLMTemperatureMode.providerDefault.rawValue
    fileprivate var _llmTemperatureValue: Double = 0.3
    /// The LLM catalog. The settings and the background refresh replace it on
    /// the main thread while requests read it, so every access goes through
    /// `fetchedLLMModelsLock`.
    private let fetchedLLMModelsLock = NSLock()
    private var fetchedLLMModelsStorage: [OpenRouterFetchedModel] = []
    fileprivate var _fetchedLLMModels: [OpenRouterFetchedModel] {
        get { fetchedLLMModelsLock.withLock { fetchedLLMModelsStorage } }
        set { fetchedLLMModelsLock.withLock { fetchedLLMModelsStorage = newValue } }
    }
    fileprivate var _fetchedTranscriptionModels: [OpenRouterFetchedModel] = []
    /// LLM model IDs typed into the settings, such as a model with a routing
    /// variant (`openai/gpt-oss-120b:nitro`) that OpenRouter's list never
    /// contains. The settings write them on the main thread while requests
    /// read `supportedModels`, so every access goes through the lock.
    private let customLLMModelIdsLock = NSLock()
    private var customLLMModelIdsStorage: [String] = []
    fileprivate var _customLLMModelIds: [String] {
        get { customLLMModelIdsLock.withLock { customLLMModelIdsStorage } }
        set { customLLMModelIdsLock.withLock { customLLMModelIdsStorage = newValue } }
    }
    fileprivate var _elevenLabsCleanTranscript = true
    /// The Reasoning Effort picked in the plugin settings, per model ID. The
    /// settings write it on the main thread while requests read it, so every
    /// access goes through `reasoningEffortsLock`.
    private var _reasoningEfforts: [String: String] = [:]
    private let reasoningEffortsLock = NSLock()
    /// Background refresh of a model list cached before it carried reasoning levels.
    private(set) var llmModelRefreshTask: Task<Void, Never>?

    private static let chatRequestTimeout: TimeInterval = 30
    private static let transcriptionRequestTimeout: TimeInterval = 120

    private enum StorageKeys {
        static let apiKey = "api-key"
        static let selectedModel = "selectedModel"
        static let selectedLLMModel = "selectedLLMModel"
        static let llmTemperatureMode = "llmTemperatureMode"
        static let llmTemperatureValue = "llmTemperatureValue"
        static let fetchedModels = "fetchedModels"
        static let fetchedTranscriptionModels = "fetchedTranscriptionModels"
        static let customLLMModels = "customLLMModels"
        static let elevenLabsCleanTranscript = "elevenLabsCleanTranscript"
        static let reasoningEfforts = "reasoningEfforts"
        /// Set once the cached LLM list carries each model's reasoning levels.
        static let fetchedModelsIncludeReasoning = "fetchedModelsIncludeReasoning"
    }

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        _apiKey = host.loadSecret(key: Self.StorageKeys.apiKey)
        if let data = host.userDefault(forKey: Self.StorageKeys.fetchedModels) as? Data,
           let models = try? JSONDecoder().decode([OpenRouterFetchedModel].self, from: data) {
            _fetchedLLMModels = models
        }
        if let data = host.userDefault(forKey: Self.StorageKeys.fetchedTranscriptionModels) as? Data,
           let models = try? JSONDecoder().decode([OpenRouterFetchedModel].self, from: data) {
            _fetchedTranscriptionModels = models
        }
        // Loaded before the selection is checked, so a custom model stays selected.
        _customLLMModelIds = (host.userDefault(forKey: Self.StorageKeys.customLLMModels) as? [String] ?? [])
            .compactMap(Self.normalizedCustomModelId)
        _selectedModelId = Self.resolvedStoredModelId(
            host.userDefault(forKey: Self.StorageKeys.selectedModel) as? String,
            availableModels: transcriptionModels,
            storageKey: Self.StorageKeys.selectedModel,
            host: host
        )
        _selectedLLMModelId = Self.resolvedStoredModelId(
            host.userDefault(forKey: Self.StorageKeys.selectedLLMModel) as? String,
            availableModels: supportedModels,
            storageKey: Self.StorageKeys.selectedLLMModel,
            host: host
        )
        _llmTemperatureModeRaw = host.userDefault(forKey: Self.StorageKeys.llmTemperatureMode) as? String
            ?? PluginLLMTemperatureMode.providerDefault.rawValue
        _llmTemperatureValue = host.userDefault(forKey: Self.StorageKeys.llmTemperatureValue) as? Double
            ?? 0.3
        _elevenLabsCleanTranscript = host.userDefault(forKey: Self.StorageKeys.elevenLabsCleanTranscript) as? Bool
            ?? true
        let savedEfforts = host.userDefault(forKey: Self.StorageKeys.reasoningEfforts) as? [String: String] ?? [:]
        reasoningEffortsLock.withLock { _reasoningEfforts = savedEfforts }
        refreshLLMModelsWithoutReasoningLevels()
    }

    /// A list cached by an earlier plugin version lacks the reasoning levels, so
    /// no model would offer a Reasoning Effort until the user pressed Refresh.
    /// Fetch it once in the background instead.
    private func refreshLLMModelsWithoutReasoningLevels() {
        guard let host, isConfigured, !_fetchedLLMModels.isEmpty,
              host.userDefault(forKey: Self.StorageKeys.fetchedModelsIncludeReasoning) as? Bool != true
        else { return }
        llmModelRefreshTask?.cancel()
        llmModelRefreshTask = Task { [weak self] in
            guard let models = await self?.fetchLLMModels(), !models.isEmpty, !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.host != nil else { return }
                self.setFetchedLLMModels(models)
            }
        }
    }

    private static func resolvedStoredModelId(
        _ storedModelId: String?,
        availableModels: [PluginModelInfo],
        storageKey: String,
        host: HostServices
    ) -> String? {
        let trimmedModelId = storedModelId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedModelId = trimmedModelId.flatMap { modelId in
            availableModels.contains(where: { $0.id == modelId }) ? modelId : nil
        } ?? availableModels.first?.id

        if selectedModelId != storedModelId {
            host.setUserDefault(selectedModelId, forKey: storageKey)
        }

        return selectedModelId
    }

    func deactivate() {
        llmModelRefreshTask?.cancel()
        llmModelRefreshTask = nil
        host = nil
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "openrouter" }
    var providerDisplayName: String { "OpenRouter" }

    var isConfigured: Bool {
        guard let key = _apiKey else { return false }
        return !key.isEmpty
    }

    fileprivate static let fallbackTranscriptionModels: [OpenRouterFetchedModel] = [
        OpenRouterFetchedModel(id: "openai/whisper-1", name: "OpenAI: Whisper 1", promptPrice: "0", completionPrice: "0"),
        OpenRouterFetchedModel(id: "openai/gpt-4o-mini-transcribe", name: "OpenAI: GPT-4o Mini Transcribe", promptPrice: "0", completionPrice: "0"),
        OpenRouterFetchedModel(id: "openai/gpt-4o-transcribe", name: "OpenAI: GPT-4o Transcribe", promptPrice: "0", completionPrice: "0"),
        OpenRouterFetchedModel(id: "openai/whisper-large-v3", name: "OpenAI: Whisper Large V3", promptPrice: "0", completionPrice: "0"),
    ]

    var transcriptionModels: [PluginModelInfo] {
        let models = _fetchedTranscriptionModels.isEmpty
            ? Self.fallbackTranscriptionModels
            : _fetchedTranscriptionModels
        return models.map {
            PluginModelInfo(id: $0.id, displayName: $0.name)
        }
    }

    var selectedModelId: String? { _selectedModelId }

    func selectModel(_ modelId: String) {
        _selectedModelId = modelId
        host?.setUserDefault(modelId, forKey: Self.StorageKeys.selectedModel)
    }

    var supportsTranslation: Bool { false }
    var dictionaryTermsSupport: DictionaryTermsSupport { .unsupported }

    /// ElevenLabs' non-verbatim mode, on by default as in the ElevenLabs plugin.
    var elevenLabsCleanTranscript: Bool { _elevenLabsCleanTranscript }

    func setElevenLabsCleanTranscript(_ enabled: Bool) {
        _elevenLabsCleanTranscript = enabled
        host?.setUserDefault(enabled, forKey: Self.StorageKeys.elevenLabsCleanTranscript)
    }

    static func isElevenLabsModel(_ modelId: String) -> Bool {
        modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("elevenlabs/")
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        guard let modelId = _selectedModelId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !modelId.isEmpty else {
            throw PluginTranscriptionError.noModelSelected
        }
        guard !translate else {
            throw PluginTranscriptionError.apiError("OpenRouter speech-to-text does not support translation.")
        }

        return try await PluginAudioChunking.transcribe(
            audio,
            maximumChunkDuration: Self.maximumChunkDuration(modelId: modelId)
        ) { chunk in
            let (data, response) = try await requestTranscription(
                audio: chunk,
                apiKey: apiKey,
                modelId: modelId,
                language: language
            )
            try Self.validateTranscriptionResponse(data: data, response: response)
            return Self.removingFishAudioTags(
                from: try Self.parseTranscriptionResponse(data),
                modelId: modelId
            )
        }
    }

    /// Microsoft's speech-to-text models, such as MAI-Transcribe 2.5 and Azure
    /// LLM Speech, which OpenRouter serves through Azure Speech.
    static func isMicrosoftModel(_ modelId: String) -> Bool {
        modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("microsoft/")
    }

    static func isFishAudioModel(_ modelId: String) -> Bool {
        modelId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("fish-audio/")
    }

    /// Fish Audio's Pro models start every transcript with a `<|speaker:N|>`
    /// tag and sometimes add sound or emotion cues such as `[typing sound]`.
    /// Other models' text stays as it is, brackets included. Same cleanup as
    /// the Vercel AI Gateway plugin; plugins built for TypeWhisper 1.8 cannot
    /// share it through the SDK.
    static func removingFishAudioTags(
        from result: PluginTranscriptionResult,
        modelId: String
    ) -> PluginTranscriptionResult {
        guard isFishAudioModel(modelId) else { return result }
        return PluginTranscriptionResult(
            text: removingFishAudioTags(from: result.text),
            detectedLanguage: result.detectedLanguage,
            segments: result.segments.compactMap { segment in
                let text = removingFishAudioTags(from: segment.text)
                guard !text.isEmpty else { return nil }
                return PluginTranscriptionSegment(text: text, start: segment.start, end: segment.end)
            }
        )
    }

    /// Removes the speaker tags and the cues in square, full-width (`［…］`)
    /// or lenticular (`【…】`) brackets, then collapses the whitespace.
    static func removingFishAudioTags(from text: String) -> String {
        text
            .replacingOccurrences(of: #"<\|speaker:\d+\|>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\[[^\[\]]*\]|［[^［］]*］|【[^【】]*】"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// OpenRouter gives the upstream provider 60 seconds per request, and a
    /// timeout surfaces as a 504, a 524 or a lost connection rather than a
    /// size error. Five minutes of audio stay well inside that and the 25 MB
    /// cap. Some providers take less per request.
    static func maximumChunkDuration(modelId: String) -> TimeInterval {
        let model = modelId.lowercased()
        // Google's synchronous Recognize takes at most one minute.
        if model.hasPrefix("google/chirp") { return 55 }
        // AssemblyAI's Sync API takes at most 120 seconds.
        if model.hasPrefix("assemblyai/") { return 115 }
        // Fish Audio sends recordings longer than a few minutes to transcribe-1-pro.
        if model == "fish-audio/transcribe-1" { return 180 }
        // Qwen3-ASR-Flash takes 5 minutes or 10 MB after base64 encoding,
        // which 230 seconds stay below even as the WAV fallback.
        if model.hasPrefix("qwen/qwen3-asr-flash") { return 230 }
        return min(300, PluginOpenAITranscriptionHelper.maximumChunkDuration(forModel: modelId))
    }

    private func requestTranscription(
        audio: AudioData,
        apiKey: String,
        modelId: String,
        language: String?
    ) async throws -> (Data, URLResponse) {
        let uploadAudio = PluginAudioUploadEncoder.normalizedAudioForUpload(audio)
        let preferredUpload: PluginAudioUploadFile
        if Self.requiresLosslessUpload(modelId: modelId) {
            preferredUpload = (try? Self.flacUpload(from: uploadAudio.samples))
                ?? PluginAudioUploadEncoder.wavUpload(from: uploadAudio)
        } else {
            preferredUpload = (try? PluginAudioUploadEncoder.compressedM4AUpload(from: uploadAudio))
                ?? PluginAudioUploadEncoder.wavUpload(from: uploadAudio)
        }
        var request = try Self.makeTranscriptionRequest(
            uploadFile: preferredUpload,
            apiKey: apiKey,
            modelId: modelId,
            language: language,
            cleanTranscript: _elevenLabsCleanTranscript,
            timeout: Self.transcriptionRequestTimeout
        )
        var (data, response) = try await PluginHTTPClient.data(for: request)
        if let httpResponse = response as? HTTPURLResponse,
           preferredUpload.format != "wav",
           Self.shouldRetryTranscriptionWithWav(
            statusCode: httpResponse.statusCode,
            responseData: data
           ) {
            request = try Self.makeTranscriptionRequest(
                uploadFile: PluginAudioUploadEncoder.wavUpload(from: uploadAudio),
                apiKey: apiKey,
                modelId: modelId,
                language: language,
                cleanTranscript: _elevenLabsCleanTranscript,
                timeout: Self.transcriptionRequestTimeout
            )
            (data, response) = try await PluginHTTPClient.data(for: request)
        }
        return (data, response)
    }

    /// MAI-Transcribe accepts only WAV, MP3 and FLAC, so it gets no M4A attempt.
    /// FLAC instead of WAV keeps the request small: OpenRouter answers bodies
    /// above about 5 MB several seconds later (#1880).
    static func requiresLosslessUpload(modelId: String) -> Bool {
        modelId.lowercased().hasPrefix("microsoft/mai-transcribe")
    }

    /// FLAC is about half the size of WAV for speech. Same encoder as the
    /// Vercel AI Gateway plugin; plugins built for TypeWhisper 1.8 cannot
    /// share it through the SDK.
    static func flacUpload(from samples: [Float]) throws -> PluginAudioUploadFile {
        guard !samples.isEmpty else {
            throw PluginTranscriptionError.apiError("Cannot encode empty audio upload")
        }

        let sampleRate = Double(PluginAudioUploadEncoder.sampleRate)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("typewhisper-upload-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        // Writing Int16 buffers makes the encoder use a 16-bit source; Float32
        // buffers produce 24-bit FLAC that is larger than the 16-bit WAV.
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw PluginTranscriptionError.apiError("Failed to create FLAC upload format")
        }

        do {
            // The file is finalized when it goes out of scope, before it is read back.
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatInt16,
                interleaved: false
            )

            let chunkFrames = PluginAudioUploadEncoder.sampleRate * 30
            var offset = 0
            while offset < samples.count {
                let count = min(chunkFrames, samples.count - offset)
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(count)
                ), let channel = buffer.int16ChannelData?[0] else {
                    throw PluginTranscriptionError.apiError("Failed to create FLAC upload buffer")
                }
                buffer.frameLength = AVAudioFrameCount(count)
                for index in 0..<count {
                    let clamped = max(-1.0, min(1.0, samples[offset + index]))
                    channel[index] = Int16(clamped * 32767)
                }
                try file.write(from: buffer)
                offset += count
            }
        }

        return PluginAudioUploadFile(
            data: try Data(contentsOf: url),
            filename: "audio.flac",
            contentType: "audio/flac",
            format: "flac"
        )
    }

    private static func shouldRetryTranscriptionWithWav(statusCode: Int, responseData: Data) -> Bool {
        if PluginAudioUploadEncoder.shouldRetryWithWavUpload(statusCode: statusCode, responseData: responseData) {
            return true
        }

        // OpenRouter can hide the upstream format rejection behind this generic
        // error. Try WAV once for any model; explicit request errors stay errors.
        guard statusCode == 400,
              let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let error = json["error"] as? [String: Any],
              let message = error["message"] as? String else { return false }
        return message == "Provider returned 400"
    }

    static func makeTranscriptionRequest(
        uploadFile: PluginAudioUploadFile,
        apiKey: String,
        modelId: String,
        language: String?,
        cleanTranscript: Bool = true,
        timeout: TimeInterval
    ) throws -> URLRequest {
        guard let url = URL(string: "https://openrouter.ai/api/v1/audio/transcriptions") else {
            throw PluginTranscriptionError.apiError("Invalid OpenRouter transcription URL.")
        }

        var body: [String: Any] = [
            "model": modelId,
            "input_audio": [
                "data": uploadFile.data.base64EncodedString(),
                "format": uploadFile.format,
            ],
        ]
        if Self.supportsVerboseTimestamps(modelId: modelId) {
            body["response_format"] = "verbose_json"
            body["timestamp_granularities"] = ["segment"]
        }
        let trimmedLanguage = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedLanguage, !trimmedLanguage.isEmpty {
            body["language"] = trimmedLanguage
        }
        // OpenRouter forwards provider options only to the provider they are
        // keyed by, so other models never see these.
        if Self.isElevenLabsModel(modelId) {
            body["provider"] = ["options": ["elevenlabs": ["no_verbatim": cleanTranscript]]]
        } else if Self.isMicrosoftModel(modelId) {
            // Azure replaces swear words with asterisks unless told otherwise.
            // The Microsoft AI plugin keeps them the same way.
            body["provider"] = ["options": ["azure": ["profanityFilterMode": "None"]]]
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        // Base64 contains many "/" characters. Escaping each as "\/" adds about 14%
        // to the body, and OpenRouter answers large bodies noticeably later.
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: .withoutEscapingSlashes)
        return request
    }

    private static func supportsVerboseTimestamps(modelId: String) -> Bool {
        let provider = modelId.split(separator: "/", maxSplits: 1).first?.lowercased()
        return provider == "openai" || provider == "groq" || provider == "together"
    }

    static func validateTranscriptionResponse(data: Data, response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.networkError("Invalid response")
        }

        switch httpResponse.statusCode {
        case 200:
            if let htmlPageSummary = PluginHTTPErrorBodyFormatter.htmlPageSummary(
                from: data,
                response: httpResponse
            ) {
                throw PluginTranscriptionError.apiError(
                    "Failed to parse transcription response: \(htmlPageSummary)"
                )
            }
            return
        case 401:
            throw PluginTranscriptionError.invalidApiKey
        case 429:
            throw PluginTranscriptionError.rateLimited
        case 413:
            throw PluginTranscriptionError.fileTooLarge
        default:
            let errorMessage = Self.apiErrorMessage(from: data, response: httpResponse)
            throw PluginTranscriptionError.apiError("HTTP \(httpResponse.statusCode): \(errorMessage)")
        }
    }

    static func parseTranscriptionResponse(_ data: Data) throws -> PluginTranscriptionResult {
        struct Segment: Decodable {
            let text: String
            let start: Double
            let end: Double
        }

        struct Response: Decodable {
            let text: String
            let language: String?
            let segments: [Segment]?
        }

        do {
            let response = try JSONDecoder().decode(Response.self, from: data)
            let segments = (response.segments ?? []).map {
                PluginTranscriptionSegment(text: $0.text, start: $0.start, end: $0.end)
            }
            return PluginTranscriptionResult(
                text: response.text,
                detectedLanguage: response.language,
                segments: segments
            )
        } catch {
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let text = json["text"] as? String {
                return PluginTranscriptionResult(text: text)
            }
            throw PluginTranscriptionError.apiError("Failed to parse transcription response")
        }
    }

    private static func apiErrorMessage(from data: Data, response: HTTPURLResponse) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = json["error"] as? [String: Any],
               let message = error["message"] as? String {
                return PluginHTTPErrorBodyFormatter.summary(from: message)
            }
            if let message = json["message"] as? String {
                return PluginHTTPErrorBodyFormatter.summary(from: message)
            }
        }
        return PluginHTTPErrorBodyFormatter.summary(from: data, response: response)
    }

    // MARK: - LLMProviderPlugin

    var providerName: String { "OpenRouter" }

    var isAvailable: Bool { isConfigured }

    fileprivate static let fallbackLLMModels: [OpenRouterFetchedModel] = [
        OpenRouterFetchedModel(id: "openai/gpt-4o", name: "OpenAI: GPT-4o", promptPrice: "0", completionPrice: "0"),
        OpenRouterFetchedModel(id: "anthropic/claude-sonnet-4", name: "Anthropic: Claude Sonnet 4", promptPrice: "0", completionPrice: "0"),
        OpenRouterFetchedModel(id: "google/gemini-2.5-flash-preview", name: "Google: Gemini 2.5 Flash", promptPrice: "0", completionPrice: "0"),
        OpenRouterFetchedModel(id: "meta-llama/llama-3.3-70b-instruct", name: "Meta: Llama 3.3 70B", promptPrice: "0", completionPrice: "0"),
    ]

    /// The models OpenRouter lists, or the built-in ones before the first fetch.
    fileprivate var llmCatalog: [OpenRouterFetchedModel] {
        let models = _fetchedLLMModels
        return models.isEmpty ? Self.fallbackLLMModels : models
    }

    /// Custom models first, under their ID, then the catalog. A custom ID that
    /// the catalog has since gained appears once, under the catalog's name.
    var supportedModels: [PluginModelInfo] {
        let catalog = llmCatalog
        let customModels = Self.customModelIds(_customLLMModelIds, notIn: catalog).map {
            PluginModelInfo(id: $0, displayName: $0)
        }
        return customModels + catalog.map {
            PluginModelInfo(id: $0.id, displayName: $0.name)
        }
    }

    /// The custom model IDs the catalog does not have, as the settings list them.
    var customLLMModelIds: [String] {
        Self.customModelIds(_customLLMModelIds, notIn: llmCatalog)
    }

    private static func customModelIds(_ ids: [String], notIn catalog: [OpenRouterFetchedModel]) -> [String] {
        let catalogIds = Set(catalog.map(\.id))
        return ids.filter { !catalogIds.contains($0) }
    }

    /// A typed model ID without surrounding whitespace, or nil when it is empty
    /// or contains whitespace, which no OpenRouter model ID does.
    static func normalizedCustomModelId(_ modelId: String) -> String? {
        let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return trimmed
    }

    /// Selects a model ID typed into the settings. An ID the catalog lacks is
    /// kept as a custom model, so it stays selectable after a restart and in
    /// workflows. Returns the stored ID, or nil when the text is no model ID.
    @discardableResult
    func addCustomLLMModel(_ modelId: String) -> String? {
        guard let modelId = Self.normalizedCustomModelId(modelId) else { return nil }
        if !llmCatalog.contains(where: { $0.id == modelId }) {
            let ids = _customLLMModelIds
            if !ids.contains(modelId) {
                _customLLMModelIds = ids + [modelId]
                host?.setUserDefault(_customLLMModelIds, forKey: Self.StorageKeys.customLLMModels)
            }
        }
        selectLLMModel(modelId)
        host?.notifyCapabilitiesChanged()
        return modelId
    }

    /// Removes a custom model and its Reasoning Effort. When it was selected,
    /// the model it is a variant of takes its place, else the first model.
    func removeCustomLLMModel(_ modelId: String) {
        _customLLMModelIds = _customLLMModelIds.filter { $0 != modelId }
        host?.setUserDefault(_customLLMModelIds, forKey: Self.StorageKeys.customLLMModels)
        let efforts = reasoningEffortsLock.withLock {
            _reasoningEfforts[modelId] = nil
            return _reasoningEfforts
        }
        host?.setUserDefault(efforts, forKey: Self.StorageKeys.reasoningEfforts)
        if _selectedLLMModelId == modelId {
            let catalogId = Self.catalogModelId(for: modelId)
            let replacement = llmCatalog.contains(where: { $0.id == catalogId })
                ? catalogId
                : supportedModels.first!.id
            selectLLMModel(replacement)
        }
        host?.notifyCapabilitiesChanged()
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
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: temperatureDirective,
            effort: nil
        )
    }

    func process(systemPrompt: String, userText: String, model: String?, effort: String?) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: .inheritProviderSetting,
            effort: effort
        )
    }

    func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        temperatureDirective: PluginLLMTemperatureDirective,
        effort: String?
    ) async throws -> String {
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginChatError.notConfigured
        }
        let modelId = llmModelId(for: model)
        let request = try Self.makeChatRequest(
            apiKey: apiKey,
            model: modelId,
            systemPrompt: systemPrompt,
            userText: userText,
            temperature: providerTemperatureDirective.resolvedTemperature(applying: temperatureDirective),
            reasoningEffort: requestReasoningEffort(effort, forModelId: modelId),
            timeout: Self.chatRequestTimeout
        )
        let (data, response) = try await PluginHTTPClient.data(for: request)
        try Self.validateChatResponse(data: data, response: response)
        // Reported before parsing: a reply cut off at the token limit still used the tokens.
        PluginLLMUsageReporting.report(.openAICompatible(from: data))
        return try Self.parseChatResponse(data)
    }

    private func llmModelId(for model: String?) -> String {
        model ?? _selectedLLMModelId ?? supportedModels.first!.id
    }

    // MARK: - Reasoning Effort

    /// The effort levels OpenRouter lists for a model, lowest first. Models
    /// without levels, and lists cached before they carried them, offer none.
    func reasoningEffortLevels(forModelId modelId: String) -> [String] {
        llmModelInfo(forId: modelId)?.reasoningEffortLevels ?? []
    }

    /// The catalog entry a model ID's metadata comes from. A routing variant
    /// such as `:nitro` is not in the catalog and uses its base model's entry.
    private func llmModelInfo(forId modelId: String) -> OpenRouterFetchedModel? {
        let models = llmCatalog
        if let model = models.first(where: { $0.id == modelId }) {
            return model
        }
        let catalogId = Self.catalogModelId(for: modelId)
        guard catalogId != modelId else { return nil }
        return models.first(where: { $0.id == catalogId })
    }

    /// Suffixes OpenRouter accepts on any model ID. They change only which
    /// providers serve a request, so the model's metadata is the base model's.
    static let routingVariants: Set<String> = ["nitro", "floor", "exacto", "online"]

    /// The catalog ID for a requested model ID, as OpenRouter resolves it: the
    /// routing variants are dropped and a catalog variant such as `:free` stays,
    /// because it is its own entry with its own metadata.
    /// `openai/gpt-oss-120b:nitro` becomes `openai/gpt-oss-120b`, and
    /// `vendor/model:free:nitro` becomes `vendor/model:free`.
    static func catalogModelId(for modelId: String) -> String {
        let parts = modelId.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count > 1 else { return modelId }
        let suffixes = parts.dropFirst().filter { !routingVariants.contains($0.lowercased()) }
        return ([parts[0]] + suffixes).joined(separator: ":")
    }

    func supportedEfforts(for model: String?) -> [PluginLLMEffortInfo] {
        let bundle = Bundle(for: OpenRouterPlugin.self)
        return reasoningEffortLevels(forModelId: llmModelId(for: model)).map { effort in
            PluginLLMEffortInfo(id: effort, displayName: Self.effortDisplayName(effort, bundle: bundle))
        }
    }

    /// The level a request without an explicit effort uses: the one picked in the
    /// plugin settings for that model, otherwise the model's own default.
    func defaultEffortId(for model: String?) -> String? {
        savedReasoningEffort(forModelId: llmModelId(for: model))
    }

    func savedReasoningEffort(forModelId modelId: String) -> String? {
        let supported = reasoningEffortLevels(forModelId: modelId)
        guard !supported.isEmpty else { return nil }
        if let saved = storedReasoningEffort(forModelId: modelId), supported.contains(saved) {
            return saved
        }
        return llmModelInfo(forId: modelId)?.defaultReasoningEffort.flatMap { supported.contains($0) ? $0 : nil }
    }

    func setReasoningEffort(_ effort: String, forModelId modelId: String) {
        let efforts = reasoningEffortsLock.withLock {
            _reasoningEfforts[modelId] = effort
            return _reasoningEfforts
        }
        host?.setUserDefault(efforts, forKey: Self.StorageKeys.reasoningEfforts)
    }

    private func storedReasoningEffort(forModelId modelId: String) -> String? {
        reasoningEffortsLock.withLock { _reasoningEfforts[modelId] }
    }

    /// The effort a request sends: the workflow's level, else the one picked in
    /// the plugin settings. Nil leaves `reasoning` out, so a model keeps its
    /// default until a level is picked, and models without levels never get it.
    func requestReasoningEffort(_ requested: String?, forModelId modelId: String) -> String? {
        let supported = reasoningEffortLevels(forModelId: modelId)
        if let requested, supported.contains(requested) {
            return requested
        }
        if let saved = storedReasoningEffort(forModelId: modelId), supported.contains(saved) {
            return saved
        }
        return nil
    }

    static func effortDisplayName(_ effort: String, bundle: Bundle) -> String {
        switch effort {
        case "none": String(localized: "Off", bundle: bundle)
        case "minimal": String(localized: "Minimal", bundle: bundle)
        case "low": String(localized: "Low", bundle: bundle)
        case "medium": String(localized: "Medium", bundle: bundle)
        case "high": String(localized: "High", bundle: bundle)
        case "xhigh": String(localized: "Extra High", bundle: bundle)
        case "max": String(localized: "Max", bundle: bundle)
        default: effort
        }
    }

    func selectLLMModel(_ modelId: String) {
        _selectedLLMModelId = modelId
        host?.setUserDefault(modelId, forKey: Self.StorageKeys.selectedLLMModel)
    }

    var selectedLLMModelId: String? { _selectedLLMModelId }
    @objc var preferredModelId: String? { _selectedLLMModelId }
    var llmTemperatureMode: PluginLLMTemperatureMode {
        PluginLLMTemperatureMode(rawValue: _llmTemperatureModeRaw) ?? .providerDefault
    }
    var llmTemperatureValue: Double { _llmTemperatureValue }
    fileprivate var providerTemperatureDirective: PluginLLMTemperatureDirective {
        PluginLLMTemperatureDirective(mode: llmTemperatureMode, value: _llmTemperatureValue)
    }

    func setLLMTemperatureMode(_ mode: PluginLLMTemperatureMode) {
        _llmTemperatureModeRaw = mode.rawValue
        host?.setUserDefault(mode.rawValue, forKey: Self.StorageKeys.llmTemperatureMode)
    }

    func setLLMTemperatureValue(_ value: Double) {
        let clamped = min(max(value, 0.0), 2.0)
        _llmTemperatureValue = clamped
        host?.setUserDefault(clamped, forKey: Self.StorageKeys.llmTemperatureValue)
    }

    static func makeChatRequest(
        apiKey: String,
        model: String,
        systemPrompt: String,
        userText: String,
        temperature: Double?,
        reasoningEffort: String? = nil,
        timeout: TimeInterval
    ) throws -> URLRequest {
        guard let url = URL(string: "https://openrouter.ai/api/v1/chat/completions") else {
            throw PluginChatError.apiError("Invalid OpenRouter chat URL.")
        }

        var body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userText],
            ],
            "max_tokens": 4096,
        ]
        if let temperature {
            body["temperature"] = temperature
        }
        // OpenRouter's unified reasoning object; it translates the level for
        // each provider. The reasoning text comes back in `message.reasoning`,
        // which parseChatResponse ignores.
        if let reasoningEffort, !reasoningEffort.isEmpty {
            body["reasoning"] = ["effort": reasoningEffort]
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func validateChatResponse(data: Data, response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginChatError.networkError("Invalid response")
        }

        switch httpResponse.statusCode {
        case 200:
            return
        case 401:
            throw PluginChatError.invalidApiKey
        case 429:
            throw PluginChatError.rateLimited
        default:
            throw PluginChatError.apiError(Self.apiErrorMessage(from: data, response: httpResponse))
        }
    }

    static func parseChatResponse(_ data: Data) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw PluginChatError.apiError("Failed to parse response")
        }

        // A reply stopped at max_tokens is incomplete; fail instead of returning it.
        if (first["finish_reason"] as? String) == "length" {
            throw PluginChatError.apiError("The reply was cut off at the output token limit (4096 tokens), so the text is incomplete.")
        }

        // Reasoning models on OpenRouter (gpt-5.x, gpt-oss) return `content: null`
        // or an array of typed parts; the shared helper treats those as valid.
        return PluginOpenAIChatHelper.chatMessageContent(from: message)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(OpenRouterSettingsView(plugin: self))
    }

    // MARK: - API Key Management

    func setApiKey(_ key: String) {
        _apiKey = key
        if let host {
            do {
                try host.storeSecret(key: Self.StorageKeys.apiKey, value: key)
            } catch {
                print("[OpenRouterPlugin] Failed to store API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func removeApiKey() {
        _apiKey = nil
        if let host {
            do {
                try host.storeSecret(key: Self.StorageKeys.apiKey, value: "")
            } catch {
                print("[OpenRouterPlugin] Failed to delete API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func validateApiKey(_ key: String) async -> Bool {
        guard !key.isEmpty,
              let url = URL(string: "https://openrouter.ai/api/v1/auth/key") else { return false }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        do {
            let (_, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { return false }
            return httpResponse.statusCode == 200
        } catch {
            return false
        }
    }

    // MARK: - Model Fetching

    func setFetchedLLMModels(_ models: [OpenRouterFetchedModel]) {
        _fetchedLLMModels = models
        if let data = try? JSONEncoder().encode(models) {
            host?.setUserDefault(data, forKey: Self.StorageKeys.fetchedModels)
            host?.setUserDefault(true, forKey: Self.StorageKeys.fetchedModelsIncludeReasoning)
        }
        host?.notifyCapabilitiesChanged()
    }

    func setFetchedTranscriptionModels(_ models: [OpenRouterFetchedModel]) {
        _fetchedTranscriptionModels = models
        if let data = try? JSONEncoder().encode(models) {
            host?.setUserDefault(data, forKey: Self.StorageKeys.fetchedTranscriptionModels)
        }
        host?.notifyCapabilitiesChanged()
    }

    func fetchLLMModels() async -> [OpenRouterFetchedModel] {
        guard let url = URL(string: "https://openrouter.ai/api/v1/models") else { return [] }

        var request = URLRequest(url: url)
        if let apiKey = _apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 15

        do {
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return [] }

            let decoded = try JSONDecoder().decode(OpenRouterModelsResponse.self, from: data)
            return decoded.data
                .filter { Self.isTextLLM($0) }
                .map { model in
                    OpenRouterFetchedModel(
                        id: model.id,
                        name: model.name,
                        promptPrice: model.pricing?.prompt ?? "0",
                        completionPrice: model.pricing?.completion ?? "0",
                        reasoningEfforts: model.reasoning?.supported_efforts,
                        defaultReasoningEffort: model.reasoning?.default_effort
                    )
                }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            return []
        }
    }

    func fetchTranscriptionModels() async -> [OpenRouterFetchedModel] {
        guard let url = URL(string: "https://openrouter.ai/api/v1/models?output_modalities=transcription") else { return [] }

        var request = URLRequest(url: url)
        if let apiKey = _apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 15

        do {
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return [] }

            let decoded = try JSONDecoder().decode(OpenRouterModelsResponse.self, from: data)
            return decoded.data
                .map { model in
                    OpenRouterFetchedModel(
                        id: model.id,
                        name: model.name,
                        promptPrice: model.pricing?.prompt ?? "0",
                        completionPrice: model.pricing?.completion ?? "0"
                    )
                }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            return []
        }
    }

    private static func isTextLLM(_ model: OpenRouterAPIModel) -> Bool {
        let modality = model.architecture?.modality ?? ""
        if !modality.isEmpty {
            return modality.hasSuffix("->text")
        }
        let lowered = model.id.lowercased()
        let excluded = ["embed", "tts", "audio", "image-gen", "dall-e", "stable-diffusion",
                        "midjourney", "whisper", "moderation"]
        return !excluded.contains(where: { lowered.contains($0) })
    }

    // MARK: - Credits

    fileprivate func fetchCredits() async -> Double? {
        guard let apiKey = _apiKey, !apiKey.isEmpty,
              let url = URL(string: "https://openrouter.ai/api/v1/auth/key") else { return nil }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return nil }

            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dataObj = json["data"] as? [String: Any] else { return nil }

            if let limit = dataObj["limit"] as? Double,
               let usage = dataObj["usage"] as? Double {
                return limit - usage
            }
            if let limitCredits = dataObj["limit_remaining"] as? Double {
                return limitCredits
            }
            return nil
        } catch {
            return nil
        }
    }
}

// MARK: - API Response Models

private struct OpenRouterModelsResponse: Decodable {
    let data: [OpenRouterAPIModel]
}

private struct OpenRouterAPIModel: Decodable {
    let id: String
    let name: String
    let pricing: OpenRouterPricing?
    let architecture: OpenRouterArchitecture?
    let reasoning: OpenRouterReasoning?
}

/// A model's reasoning controls. Only models that list `supported_efforts`
/// take an effort level; the others omit the list or the whole object.
private struct OpenRouterReasoning: Decodable {
    let supported_efforts: [String]?
    let default_effort: String?
}

private struct OpenRouterPricing: Decodable {
    let prompt: String?
    let completion: String?
}

private struct OpenRouterArchitecture: Decodable {
    let modality: String?
}

// MARK: - Fetched Model (persisted)

struct OpenRouterFetchedModel: Codable, Sendable {
    let id: String
    let name: String
    let promptPrice: String
    let completionPrice: String
    /// The effort levels OpenRouter lists for the model, nil when it offers none.
    var reasoningEfforts: [String]? = nil
    var defaultReasoningEffort: String? = nil

    /// The known effort levels from lowest to highest, as the settings list them.
    static let reasoningEffortOrder = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]

    /// The model's effort levels, lowest first. Levels this version does not
    /// name are left out rather than shown as raw IDs.
    var reasoningEffortLevels: [String] {
        guard let reasoningEfforts else { return [] }
        return Self.reasoningEffortOrder.filter(reasoningEfforts.contains)
    }

    var formattedPricing: String {
        let promptPer1M = (Double(promptPrice) ?? 0) * 1_000_000
        let completionPer1M = (Double(completionPrice) ?? 0) * 1_000_000
        if promptPer1M == 0 && completionPer1M == 0 {
            return String(localized: "Free", bundle: Bundle(for: OpenRouterPlugin.self))
        }
        return String(format: String(localized: "$%.2f/$%.2f per 1M", bundle: Bundle(for: OpenRouterPlugin.self)), locale: .current, promptPer1M, completionPer1M)
    }
}

// MARK: - Settings View

private struct OpenRouterSettingsView: View {
    let plugin: OpenRouterPlugin
    @State private var apiKeyInput = ""
    @State private var isValidating = false
    @State private var validationResult: Bool?
    @State private var showApiKey = false
    @State private var selectedLLMModel = ""
    @State private var selectedTranscriptionModel = ""
    @State private var elevenLabsCleanTranscript = true
    @State private var llmTemperatureMode: PluginLLMTemperatureMode = .providerDefault
    @State private var llmTemperatureValue: Double = 0.3
    @State private var fetchedLLMModels: [OpenRouterFetchedModel] = []
    @State private var fetchedTranscriptionModels: [OpenRouterFetchedModel] = []
    @State private var llmSearchText = ""
    @State private var transcriptionSearchText = ""
    @State private var remainingCredits: Double?
    @State private var reasoningEffort: String = ""
    @State private var customLLMModelIds: [String] = []
    @State private var customLLMModelInput = ""
    private let bundle = Bundle(for: OpenRouterPlugin.self)

    private var llmModels: [OpenRouterFetchedModel] {
        fetchedLLMModels.isEmpty ? OpenRouterPlugin.fallbackLLMModels : fetchedLLMModels
    }

    private var transcriptionModels: [OpenRouterFetchedModel] {
        fetchedTranscriptionModels.isEmpty
            ? OpenRouterPlugin.fallbackTranscriptionModels
            : fetchedTranscriptionModels
    }

    private var filteredLLMModels: [OpenRouterFetchedModel] {
        filtered(models: llmModels, searchText: llmSearchText)
    }

    /// Custom models the catalog lacks, matched by the search like the others.
    private var filteredCustomLLMModelIds: [String] {
        let catalogIds = Set(llmModels.map(\.id))
        let ids = customLLMModelIds.filter { !catalogIds.contains($0) }
        guard !llmSearchText.isEmpty else { return ids }
        let query = llmSearchText.lowercased()
        return ids.filter { $0.lowercased().contains(query) }
    }

    private var isCustomLLMModelSelected: Bool {
        customLLMModelIds.contains(selectedLLMModel)
            && !llmModels.contains(where: { $0.id == selectedLLMModel })
    }

    private var customLLMModelInputIsValid: Bool {
        OpenRouterPlugin.normalizedCustomModelId(customLLMModelInput) != nil
    }

    private var filteredTranscriptionModels: [OpenRouterFetchedModel] {
        filtered(models: transcriptionModels, searchText: transcriptionSearchText)
    }

    private func filtered(models: [OpenRouterFetchedModel], searchText: String) -> [OpenRouterFetchedModel] {
        if searchText.isEmpty { return models }
        let query = searchText.lowercased()
        return models.filter {
            $0.name.lowercased().contains(query) || $0.id.lowercased().contains(query)
        }
    }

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
                            remainingCredits = nil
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

                if let credits = remainingCredits {
                    HStack(spacing: 4) {
                        Image(systemName: "creditcard")
                            .foregroundStyle(.secondary)
                        Text("Remaining: $\(String(format: "%.2f", credits))", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Link(String(localized: "Get API Key", bundle: bundle),
                     destination: URL(string: "https://app.typewhisper.com/go/api-key/openrouter")!)
                    .font(.caption)
            }

            if plugin.isAvailable {
                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Transcription Model", bundle: bundle)
                            .font(.headline)

                        Spacer()

                        Button {
                            refreshTranscriptionModels()
                        } label: {
                            Label(String(localized: "Refresh", bundle: bundle), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(Text("Refresh transcription models", bundle: bundle))
                    }

                    TextField(String(localized: "Search models...", bundle: bundle), text: $transcriptionSearchText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("Search transcription models", bundle: bundle))

                    let models = filteredTranscriptionModels
                    Picker(String(localized: "Transcription Model", bundle: bundle), selection: $selectedTranscriptionModel) {
                        ForEach(models, id: \.id) { model in
                            Text(model.name).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedTranscriptionModel) {
                        guard !selectedTranscriptionModel.isEmpty else { return }
                        plugin.selectModel(selectedTranscriptionModel)
                    }

                    if OpenRouterPlugin.isElevenLabsModel(selectedTranscriptionModel) {
                        Toggle(isOn: $elevenLabsCleanTranscript) {
                            Text("Clean transcript", bundle: bundle)
                        }
                        .onChange(of: elevenLabsCleanTranscript) {
                            plugin.setElevenLabsCleanTranscript(elevenLabsCleanTranscript)
                        }

                        Text("Removes filler words, false starts, and other speech disfluencies using ElevenLabs' native non-verbatim mode.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if fetchedTranscriptionModels.isEmpty {
                        Text("Using default models. Press Refresh to fetch all available models.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("LLM Model", bundle: bundle)
                            .font(.headline)

                        Spacer()

                        Button {
                            refreshLLMModels()
                        } label: {
                            Label(String(localized: "Refresh", bundle: bundle), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(Text("Refresh LLM models", bundle: bundle))
                    }

                    TextField(String(localized: "Search models...", bundle: bundle), text: $llmSearchText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("Search LLM models", bundle: bundle))

                    let models = filteredLLMModels
                    let customModelIds = filteredCustomLLMModelIds
                    HStack(spacing: 8) {
                        Picker(String(localized: "LLM Model", bundle: bundle), selection: $selectedLLMModel) {
                            // A variant can cost more than the base model's listed price, so custom models show none.
                            ForEach(customModelIds, id: \.self) { modelId in
                                Text(modelId).tag(modelId)
                            }
                            if !customModelIds.isEmpty, !models.isEmpty {
                                Divider()
                            }
                            ForEach(models, id: \.id) { model in
                                Text("\(model.name) - \(model.formattedPricing)").tag(model.id)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: selectedLLMModel) {
                            showReasoningEffort()
                            guard !selectedLLMModel.isEmpty else { return }
                            plugin.selectLLMModel(selectedLLMModel)
                        }

                        if isCustomLLMModelSelected {
                            Button(String(localized: "Remove", bundle: bundle)) {
                                removeCustomLLMModel(selectedLLMModel)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel(Text("Remove custom model ID", bundle: bundle))
                        }
                    }

                    HStack(spacing: 8) {
                        TextField(String(localized: "Custom model ID", bundle: bundle), text: $customLLMModelInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("Custom model ID", bundle: bundle))
                            .onSubmit(addCustomLLMModel)

                        Button(String(localized: "Use", bundle: bundle), action: addCustomLLMModel)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!customLLMModelInputIsValid)
                            .accessibilityLabel(Text("Use custom model ID", bundle: bundle))
                    }

                    Text("Type a model ID that is not in the list, or a variant such as openai/gpt-oss-120b:nitro, which OpenRouter routes to the fastest providers.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if fetchedLLMModels.isEmpty {
                        Text("Using default models. Press Refresh to fetch all available models.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !reasoningEfforts.isEmpty {
                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Reasoning Effort", bundle: bundle)
                            .font(.headline)

                        Picker(selection: Binding(
                            get: { reasoningEffort },
                            set: { effort in
                                reasoningEffort = effort
                                plugin.setReasoningEffort(effort, forModelId: selectedLLMModel)
                            }
                        )) {
                            ForEach(reasoningEfforts, id: \.self) { effort in
                                Text(OpenRouterPlugin.effortDisplayName(effort, bundle: bundle)).tag(effort)
                            }
                        } label: {
                            Text("Reasoning Effort", bundle: bundle)
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()

                        Text("Lower levels answer faster and use fewer tokens. Workflows can pick their own level.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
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
            fetchedLLMModels = plugin._fetchedLLMModels
            fetchedTranscriptionModels = plugin._fetchedTranscriptionModels
            customLLMModelIds = plugin.customLLMModelIds
            selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
            selectedTranscriptionModel = plugin.selectedModelId ?? plugin.transcriptionModels.first?.id ?? ""
            elevenLabsCleanTranscript = plugin.elevenLabsCleanTranscript
            llmTemperatureMode = plugin.llmTemperatureMode
            llmTemperatureValue = plugin.llmTemperatureValue
            showReasoningEffort()

            if plugin.isAvailable {
                Task {
                    if let credits = await plugin.fetchCredits() {
                        await MainActor.run {
                            remainingCredits = credits
                        }
                    }
                }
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
                async let llmModelsTask = plugin.fetchLLMModels()
                async let transcriptionModelsTask = plugin.fetchTranscriptionModels()
                async let creditsTask = plugin.fetchCredits()
                let (llmModels, transcriptionModels, credits) = await (
                    llmModelsTask,
                    transcriptionModelsTask,
                    creditsTask
                )
                await MainActor.run {
                    isValidating = false
                    validationResult = true
                    remainingCredits = credits
                    applyLLMModels(llmModels)
                    applyTranscriptionModels(transcriptionModels)
                }
            } else {
                await MainActor.run {
                    isValidating = false
                    validationResult = false
                }
            }
        }
    }

    private func refreshLLMModels() {
        Task {
            let models = await plugin.fetchLLMModels()
            await MainActor.run {
                applyLLMModels(models)
            }
        }
    }

    private func refreshTranscriptionModels() {
        Task {
            let models = await plugin.fetchTranscriptionModels()
            await MainActor.run {
                applyTranscriptionModels(models)
            }
        }
    }

    private func applyLLMModels(_ models: [OpenRouterFetchedModel]) {
        guard !models.isEmpty else { return }
        fetchedLLMModels = models
        plugin.setFetchedLLMModels(models)
        customLLMModelIds = plugin.customLLMModelIds
        if !models.contains(where: { $0.id == selectedLLMModel }),
           !customLLMModelIds.contains(selectedLLMModel),
           let first = models.first {
            selectedLLMModel = first.id
            plugin.selectLLMModel(first.id)
        }
        showReasoningEffort()
    }

    private func addCustomLLMModel() {
        guard let modelId = plugin.addCustomLLMModel(customLLMModelInput) else { return }
        customLLMModelIds = plugin.customLLMModelIds
        customLLMModelInput = ""
        // The new model would be hidden by a search it does not match.
        llmSearchText = ""
        selectedLLMModel = modelId
        showReasoningEffort()
    }

    private func removeCustomLLMModel(_ modelId: String) {
        plugin.removeCustomLLMModel(modelId)
        customLLMModelIds = plugin.customLLMModelIds
        // The model that takes its place would be hidden by a search it does not match.
        llmSearchText = ""
        selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
        showReasoningEffort()
    }

    private var reasoningEfforts: [String] {
        guard !selectedLLMModel.isEmpty else { return [] }
        return plugin.reasoningEffortLevels(forModelId: selectedLLMModel)
    }

    private func showReasoningEffort() {
        reasoningEffort = selectedLLMModel.isEmpty
            ? ""
            : plugin.savedReasoningEffort(forModelId: selectedLLMModel) ?? ""
    }

    private func applyTranscriptionModels(_ models: [OpenRouterFetchedModel]) {
        guard !models.isEmpty else { return }
        fetchedTranscriptionModels = models
        plugin.setFetchedTranscriptionModels(models)
        if !models.contains(where: { $0.id == selectedTranscriptionModel }),
           let first = models.first {
            selectedTranscriptionModel = first.id
            plugin.selectModel(first.id)
        }
    }
}
