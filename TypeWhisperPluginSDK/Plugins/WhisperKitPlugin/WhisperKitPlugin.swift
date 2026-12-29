import Combine
import CoreML
import Foundation
import os
import SwiftUI
import WhisperKit
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

private let transcriptionLogger = Logger(subsystem: "com.typewhisper.whisperkit", category: "Transcription")

// Keep this policy plugin-local because the SDK network guard was added after TypeWhisper 1.6.0.
enum WhisperKitNetworkAccessPolicy {
    static func ensureAccessIsAllowed(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) throws {
        guard !arguments.contains("--store-screenshots") else {
            throw URLError(.notConnectedToInternet)
        }
    }
}

// MARK: - Plugin Entry Point

@objc(WhisperKitPlugin)
final class WhisperKitPlugin: NSObject, DictionaryTermHintSourceProgressTranscriptionEnginePlugin, TranscriptionModelCatalogProviding, DictionaryTermsCapabilityProviding, DictionaryTermsBudgetProviding, PluginSettingsActivityReporting, PluginDownloadedModelManaging, HostModelLifecyclePolicyAwarePlugin, PassiveModelRestoreProviding, TransientModelSelectionProviding, PluginCustomModelImportFolderInspecting, @unchecked Sendable {
    static let pluginId = "com.typewhisper.whisperkit"
    static let pluginName = "WhisperKit"
    private static let maxConditioningPromptChars = 500
    private static let modelRepo = "argmaxinc/whisperkit-coreml"
    private static let modelEndpoint = "https://huggingface.co"
    private static let defaultSlowModelLoadWarningDuration: Duration = .seconds(600)

    fileprivate var host: HostServices?
    fileprivate var whisperKit: WhisperKit?
    fileprivate var loadedModelId: String?
    /// The model whose failed load cleared the saved model to restore, until something else
    /// changes that marker. Lets a failed import tell its own clearing from an explicit unload.
    private var loadedMarkerClearedByFailedLoad: String?
    fileprivate var loadingModelId: String?
    fileprivate var _selectedModelId: String?
    fileprivate var _hfToken: String?
    fileprivate var modelState: WhisperModelState = .notLoaded
    fileprivate var downloadProgress: Double = 0
    private var modelLoadGeneration = 0
    private let modelUseCondition = NSCondition()
    private var activeModelUseCount = 0
    private var isAutoUnloading = false
    fileprivate var slowModelLoadWarningDuration = WhisperKitPlugin.defaultSlowModelLoadWarningDuration
    #if DEBUG
    private(set) var restoreLoadedModelInvocationCountForTesting = 0
    #endif

    private let passiveRestoreController = PluginPassiveModelRestoreController()
    private let modelLoadGate = PluginLocalInferenceGate()
    /// Replaced in tests, which have no real model to load.
    var makeWhisperKit: (sending WhisperKitConfig) async throws -> WhisperKit = { try await WhisperKit($0) }
    /// A model the host uses in place of the user's selection, which is never saved.
    /// `_selectedModelId` follows it while it lasts.
    let transientSelection = PluginTransientModelSelection()

    func requestPassiveModelRestore() {
        passiveRestoreController.request { [weak self] in
            guard let self else { return }
            await self.restoreLoadedModel(allowDownloads: false, passively: true)
        }
    }

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        _selectedModelId = host.userDefault(forKey: "selectedModel") as? String
        _hfToken = PluginHuggingFaceTokenHelper.loadToken(from: host)
        if let persistedLoadedModel = host.userDefault(forKey: "loadedModel") as? String,
           !persistedLoadedModel.isEmpty {
            if _selectedModelId == nil {
                _selectedModelId = persistedLoadedModel
                host.setUserDefault(persistedLoadedModel, forKey: "selectedModel")
            }
        }
        if let store = customModelStore {
            Task.detached(priority: .utility) { try? store.recoverAbandonedImports() }
        }
        if shouldRestoreLoadedModelsPassively {
            requestPassiveModelRestore()
        }
    }

    func deactivate() {
        transientSelection.end()
        passiveRestoreController.cancel()
        invalidateModelLoad()
        releaseWhisperKitResources()
        whisperKit = nil
        loadedModelId = nil
        loadingModelId = nil
        modelState = .notLoaded
        downloadProgress = 0
        _hfToken = nil
        host = nil
    }

    private func releaseWhisperKitResources() {
        guard let whisperKit else { return }
        releaseWhisperKitResources(whisperKit)
    }

    private func releaseWhisperKitResources(_ whisperKit: WhisperKit) {
        // Release Core ML submodels and callbacks explicitly instead of relying
        // solely on WhisperKit deallocation to eventually tear them down.
        autoreleasepool {
            whisperKit.modelStateCallback = nil
            whisperKit.segmentDiscoveryCallback = nil
            whisperKit.transcriptionStateCallback = nil
            whisperKit.tokenizer = nil
            whisperKit.voiceActivityDetector = nil
            whisperKit.clearState()
            (whisperKit.featureExtractor as? WhisperMLModel)?.unloadModel()
            (whisperKit.audioEncoder as? WhisperMLModel)?.unloadModel()
            (whisperKit.textDecoder as? WhisperMLModel)?.unloadModel()
        }
    }

    @discardableResult
    private func beginModelLoad() -> Int {
        modelLoadGeneration += 1
        return modelLoadGeneration
    }

    private func invalidateModelLoad() {
        modelLoadGeneration += 1
    }

    private func beginModelUse() {
        modelUseCondition.lock()
        while isAutoUnloading {
            modelUseCondition.wait()
        }
        activeModelUseCount += 1
        modelUseCondition.unlock()
    }

    private func endModelUse() {
        modelUseCondition.withLock {
            guard activeModelUseCount > 0 else { return }
            activeModelUseCount -= 1
        }
    }

    /// Unloads the model unless a transcription or load is using it. A use that starts meanwhile
    /// waits until the unload finished. Returns false when the model is in use.
    @discardableResult
    private func unloadModelIfIdle() -> Bool {
        let claimedUnload = modelUseCondition.withLock {
            guard activeModelUseCount == 0, !isAutoUnloading else { return false }
            isAutoUnloading = true
            return true
        }
        guard claimedUnload else { return false }

        unloadModel(clearPersistence: false)

        modelUseCondition.lock()
        isAutoUnloading = false
        modelUseCondition.broadcast()
        modelUseCondition.unlock()
        return true
    }

    private func isCurrentModelLoad(_ generation: Int) -> Bool {
        generation == modelLoadGeneration
    }

    private func isModelLoadInProgress(for modelId: String) -> Bool {
        loadingModelId == modelId
    }

    private func clearLoadingModelIfCurrent(_ modelId: String, generation: Int) {
        guard isCurrentModelLoad(generation), loadingModelId == modelId else { return }
        loadingModelId = nil
    }

    private func startSlowModelLoadWarning(generation: Int) {
        let warningDelay = slowModelLoadWarningDuration
        Task { [weak self] in
            try? await Task.sleep(for: warningDelay)
            guard let self,
                  self.isCurrentModelLoad(generation),
                  self.loadedModelId == nil else {
                return
            }

            switch self.modelState {
            case .loading:
                self.modelState = .loading(phase: "slow")
                self.host?.notifyCapabilitiesChanged()
            default:
                break
            }
        }
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "whisper" }
    var providerDisplayName: String { "WhisperKit" }

    var isConfigured: Bool {
        whisperKit != nil && loadedModelId != nil
    }

    var shouldRestoreLoadedModelsPassively: Bool {
        host?.shouldRestoreLoadedModelsPassively ?? true
    }

    var settingsModelState: WhisperModelState {
        guard let loadedModelId else { return modelState }

        switch modelState {
        case .loading, .ready:
            return .ready(loadedModelId)
        case .notLoaded, .downloading, .error:
            return modelState
        }
    }

    var transcriptionModels: [PluginModelInfo] {
        guard let loadedModelId else { return [] }
        return modelDefinitions
            .filter { $0.id == loadedModelId }
            .map { PluginModelInfo(id: $0.id, displayName: $0.displayName, sizeDescription: $0.listDescription, languageCount: $0.languageCount) }
    }

    var availableModels: [PluginModelInfo] {
        modelDefinitions.map { def in
            PluginModelInfo(
                id: def.id,
                displayName: def.displayName,
                sizeDescription: def.listDescription,
                languageCount: def.languageCount,
                downloaded: isModelDownloaded(def),
                loaded: def.id == loadedModelId
            )
        }
    }

    var downloadedModels: [PluginModelInfo] {
        modelDefinitions
            .filter { isModelDownloaded($0) }
            .map { def in
                PluginModelInfo(
                    id: def.id,
                    displayName: def.displayName,
                    sizeDescription: def.listDescription,
                    languageCount: def.languageCount,
                    downloaded: true,
                    loaded: def.id == loadedModelId
                )
            }
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        guard let modelDef = modelDefinition(for: modelId) else { return }
        guard modelDef.importedModel == nil || !isImportingModel else { throw PluginModelImportError.busy }

        if loadedModelId == modelId {
            unloadModel(clearPersistence: true)
        }
        // A transient model stays in use; only the user's saved selection forgets the model.
        if _selectedModelId == modelId, transientSelection.modelId == nil {
            _selectedModelId = nil
        }
        if host?.userDefault(forKey: "selectedModel") as? String == modelId {
            host?.setUserDefault(nil, forKey: "selectedModel")
        }
        if host?.userDefault(forKey: "loadedModel") as? String == modelId {
            host?.setUserDefault(nil, forKey: "loadedModel")
        }

        try deleteModelFiles(modelDef)
        host?.notifyCapabilitiesChanged()
    }

    var selectedModelId: String? { transientSelection.modelId ?? _selectedModelId }

    func selectModel(_ modelId: String) {
        guard modelDefinition(for: modelId) != nil else { return }
        if transientSelection.modelId != nil {
            // Saved as the user's choice; the transient model stays in use until it ends.
            host?.setUserDefault(modelId, forKey: "selectedModel")
            return
        }

        let previousLoadedModelId = loadedModelId
        let shouldUnloadCurrentModel = previousLoadedModelId != nil && previousLoadedModelId != modelId
        _selectedModelId = modelId
        host?.setUserDefault(modelId, forKey: "selectedModel")

        if shouldUnloadCurrentModel {
            unloadModel(clearPersistence: true)
        }

        guard shouldRestoreDownloadedSelection(
            modelId,
            previousLoadedModelId: previousLoadedModelId
        ) else {
            return
        }

        Task { await restoreLoadedModel(allowDownloads: false, preferredModelId: modelId) }
    }

    // MARK: - Transient Model Selection

    var transientModelId: String? { transientSelection.modelId }

    func beginTransientModelSelection(_ modelId: String) {
        guard host != nil, let modelDef = modelDefinition(for: modelId) else { return }
        guard transientSelection.begin(modelDef.id) else { return }
        _selectedModelId = modelDef.id
        if let current = loadedModelId ?? loadingModelId, current != modelDef.id {
            unloadModel(clearPersistence: false)
        } else {
            host?.notifyCapabilitiesChanged()
        }
        requestPassiveRestoreOfSelection()
    }

    func endTransientModelSelection() {
        guard let host, transientSelection.end() != nil else { return }
        _selectedModelId = host.userDefault(forKey: "selectedModel") as? String
        // Only the model the user loaded last stays loaded, as after a relaunch.
        if let current = loadedModelId ?? loadingModelId,
           current != host.userDefault(forKey: "loadedModel") as? String {
            unloadModel(clearPersistence: false)
        } else {
            host.notifyCapabilitiesChanged()
        }
        requestPassiveRestoreOfSelection()
    }

    /// Loads the model now in use from installed files, if the host keeps models loaded.
    private func requestPassiveRestoreOfSelection() {
        guard shouldRestoreLoadedModelsPassively else { return }
        requestPassiveModelRestore()
    }

    var supportsTranslation: Bool { true }
    var supportsStreaming: Bool { true }
    var dictionaryTermsSupport: DictionaryTermsSupport { .supported }
    var dictionaryTermsBudget: DictionaryTermsBudget { DictionaryTermsBudget(maxTotalChars: Self.maxConditioningPromptChars) }

    var supportedLanguages: [String] { Self.supportedLanguages(ofModel: selectedModelId) }

    // Lets the host resolve the languages of a per-flow model override, such as the Recorder's.
    // Looked up through the Objective-C runtime, so hosts that do not know it still load the plugin.
    @objc(supportedLanguagesForModelId:)
    func supportedLanguages(forModelId modelId: String?) -> [String] {
        Self.supportedLanguages(ofModel: modelId ?? selectedModelId)
    }

    static func supportedLanguages(ofModel modelId: String?) -> [String] {
        isEnglishOnly(modelId) ? ["en"] : whisperLanguages
    }

    /// Distil-Whisper large-v3 keeps Whisper's multilingual vocabulary, but was trained on English
    /// alone: speech in another language comes out as made-up English.
    static func isEnglishOnly(_ modelId: String?) -> Bool {
        modelId?.hasPrefix("distil-whisper_") == true
    }

    private static let whisperLanguages = [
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

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: []
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        beginModelUse()
        defer { endModelUse() }

        guard let whisperKit else {
            throw PluginTranscriptionError.notConfigured
        }

        return try await Self.transcribe(
            with: whisperKit,
            samples: audio.samples,
            options: Self.decodingOptions(language: language, translate: translate, modelId: loadedModelId),
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress,
            onSourceProgress: { _ in true }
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
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress,
            onSourceProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress,
            onSourceProgress: onSourceProgress
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        beginModelUse()
        defer { endModelUse() }

        guard let whisperKit else {
            throw PluginTranscriptionError.notConfigured
        }

        whisperKit.segmentDiscoveryCallback = Self.makeSourceProgressCallback(
            totalDuration: audio.duration,
            onSourceProgress: onSourceProgress
        )
        defer { whisperKit.segmentDiscoveryCallback = nil }

        return try await Self.transcribe(
            with: whisperKit,
            samples: audio.samples,
            options: Self.decodingOptions(language: language, translate: translate, modelId: loadedModelId),
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress
        )
    }

    /// Transcribes `samples`, conditioned on `prompt`.
    ///
    /// WhisperKit feeds a prompt through the decoder one token at a time before every
    /// window, which takes about as long as writing as many tokens. 30 dictionary terms made
    /// each dictation about 4 s slower on an M5 Pro and about 10 s on an M1 (#2230). Audio
    /// that fits one window is therefore transcribed without the terms first. Only when its
    /// words come close to some terms is it transcribed again, conditioned on those terms
    /// alone. Longer audio keeps one pass with every term that fits.
    static func transcribe(
        with whisperKit: WhisperKit,
        samples: [Float],
        options: DecodingOptions,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        onProgress: (@Sendable (String) -> Bool)? = nil
    ) async throws -> PluginTranscriptionResult {
        guard let tokenizer = whisperKit.tokenizer else {
            return try await transcribeAudio(
                with: whisperKit,
                samples: samples,
                options: options,
                callback: progressCallback(onProgress, conditioningPrompt: nil)
            )
        }

        let windowSamples = whisperKit.featureExtractor.windowSamples ?? 30 * WhisperKit.sampleRate
        if samples.count <= windowSamples,
           let terms = dictionaryTerms(fromPrompt: prompt, hints: dictionaryTermHints) {
            let first = try await transcribeAudio(
                with: whisperKit,
                samples: samples,
                options: options,
                callback: progressCallback(onProgress, conditioningPrompt: nil)
            )
            let selectedTerms = WhisperKitTermSelection.termsToCondition(terms, transcript: first.text)
            guard let conditioning = termConditioning(selectedTerms, tokenizer: tokenizer) else {
                return first
            }
            transcriptionLogger.info(
                "Transcribing again with the dictionary terms the first pass came close to [selected=\(selectedTerms.count, privacy: .public), terms=\(terms.count, privacy: .public)]"
            )
            // The first pass already heard words, so the retry skips WhisperKit's guess from
            // its first token that a window holds no speech. On borderline audio that guess
            // otherwise sends the retry through every temperature fallback to an empty window.
            var retryOptions = conditioning.applied(to: options)
            retryOptions.firstTokenLogProbThreshold = nil
            // The second pass starts from nothing, so the preview keeps the first pass's text.
            let firstText = first.text
            let second: PluginTranscriptionResult
            do {
                second = try await transcribeAudio(
                    with: whisperKit,
                    samples: samples,
                    options: retryOptions,
                    callback: onProgress.map { onProgress -> @Sendable (TranscriptionProgress) -> Bool? in
                        { _ in onProgress(firstText) ? nil : false }
                    }
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The first pass already has a transcript, so a failed retry must not lose it.
                try Task.checkCancellation()
                transcriptionLogger.error(
                    "Transcribing again with dictionary terms failed, keeping the first pass [error=\(error.localizedDescription, privacy: .public)]"
                )
                return first
            }
            // A window can still end before its first word. The first pass heard more.
            return second.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? first : second
        }

        let conditioning = conditioning(for: prompt, hints: dictionaryTermHints, tokenizer: tokenizer)
        return try await transcribeAudio(
            with: whisperKit,
            samples: samples,
            options: conditioning?.applied(to: options) ?? options,
            callback: progressCallback(onProgress, conditioningPrompt: conditioning?.text)
        )
    }

    private static func progressCallback(
        _ onProgress: (@Sendable (String) -> Bool)?,
        conditioningPrompt: String?
    ) -> (@Sendable (TranscriptionProgress) -> Bool?)? {
        guard let onProgress else { return nil }
        return { progress in
            let shouldContinue = onProgress(
                sanitizedStreamingText(progress.text, conditioningPrompt: conditioningPrompt)
            )
            return shouldContinue ? nil : false
        }
    }

    static func transcribeAudio(
        with whisperKit: WhisperKit,
        samples: [Float],
        options: DecodingOptions,
        callback: (@Sendable (TranscriptionProgress) -> Bool?)? = nil
    ) async throws -> PluginTranscriptionResult {
        let cancelledByCallback = OSAllocatedUnfairLock(initialState: false)
        let checkedCallback: TranscriptionCallback = { progress in
            guard !cancelledByCallback.withLock({ $0 }) else { return false }
            let shouldContinue = callback?(progress)
            if shouldContinue == false {
                cancelledByCallback.withLock { $0 = true }
            }
            return shouldContinue
        }
        func checkCancellation() throws {
            try Task.checkCancellation()
            if cancelledByCallback.withLock({ $0 }) { throw CancellationError() }
        }

        try checkCancellation()
        let results = try await {
            let windowSamples = whisperKit.featureExtractor.windowSamples ?? 30 * WhisperKit.sampleRate
            guard samples.count > windowSamples, options.chunkingStrategy == .vad else {
                return try await whisperKit.transcribe(
                    audioArray: samples, decodeOptions: options, callback: checkedCallback
                )
            }

            // WhisperKit's VAD convenience path drops failed chunk results when
            // stitching, returning an apparently successful partial transcript (#1091).
            // Keep its chunking and parallel inference, but inspect every result first.
            let chunker = VADAudioChunker(vad: whisperKit.voiceActivityDetector ?? EnergyVAD())
            let chunks = try await chunker.chunkAll(
                audioArray: samples, maxChunkLength: windowSamples, decodeOptions: options
            )
            // Match WhisperKit's batch total before its per-chunk tasks attach progress.
            whisperKit.progress.totalUnitCount = max(whisperKit.progress.totalUnitCount, Int64(chunks.count))
            var chunkOptions = options
            chunkOptions.clipTimestamps = []
            chunkOptions.chunkingStrategy = nil
            var chunkResults = await whisperKit.transcribeWithOptions(
                audioArrays: chunks.map(\.audioSamples),
                decodeOptionsArray: Array(repeating: chunkOptions, count: chunks.count),
                seekOffsets: chunks.map(\.seekOffsetIndex),
                callback: checkedCallback
            )
            try checkCancellation()
            guard !chunks.isEmpty, chunkResults.count == chunks.count else {
                throw PluginTranscriptionError.apiError("WhisperKit returned an incomplete set of audio segments.")
            }
            // A cancelled chunk is not an inference failure and must never be retried.
            for case .failure(let error) in chunkResults where error is CancellationError {
                throw CancellationError()
            }

            var retryCount = 0
            for index in chunkResults.indices {
                guard case .failure = chunkResults[index] else { continue }
                try checkCancellation()
                let chunk = chunks[index]
                let start = Double(chunk.seekOffsetIndex) / Double(WhisperKit.sampleRate)
                let end = start + Double(chunk.audioSamples.count) / Double(WhisperKit.sampleRate)
                transcriptionLogger.warning(
                    "Retrying failed audio segment [segment=\(index + 1, privacy: .public), total=\(chunks.count, privacy: .public), inputStart=\(start, privacy: .public), inputEnd=\(end, privacy: .public)]"
                )
                // Retry failed chunks serially after the batch has finished, with the
                // same language, task and conditioning and no recursive VAD batching.
                do {
                    let sourceCallback = whisperKit.segmentDiscoveryCallback
                    let seekTime = Float(chunk.seekOffsetIndex) / Float(WhisperKit.sampleRate)
                    let recovered = try await whisperKit.transcribe(
                        audioArray: chunk.audioSamples, decodeOptions: chunkOptions, callback: checkedCallback,
                        segmentCallback: { segments in
                            // The retry decodes a chunk-local buffer. Report progress in
                            // the full input's timeline, leaving returned results local
                            // for the final stitching step below.
                            sourceCallback?(segments.map {
                                TranscriptionUtilities.updateSegmentTimings(segment: $0, seekTime: seekTime)
                            })
                        }
                    )
                    try checkCancellation()
                    chunkResults[index] = .success(recovered)
                    retryCount += 1
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try checkCancellation()
                    throw PluginTranscriptionError.apiError(
                        "WhisperKit could not transcribe audio segment \(index + 1) of \(chunks.count) after retrying: \(error.localizedDescription)"
                    )
                }
            }
            transcriptionLogger.info(
                "Transcribed all audio segments [total=\(chunks.count, privacy: .public), retried=\(retryCount, privacy: .public)]"
            )
            return chunker.updateSeekOffsetsForResults(chunkedResults: chunkResults, audioChunks: chunks)
        }()
        try checkCancellation()
        return PluginTranscriptionResult(
            text: results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
            detectedLanguage: results.first?.language,
            segments: results.flatMap(\.segments).map {
                PluginTranscriptionSegment(text: $0.text, start: Double($0.start), end: Double($0.end))
            }
        )
    }

    /// Without a language, WhisperKit detects one with the decoder cache already filled. The Turbo
    /// models ship a precomputed prefill cache, with which Large v3 Turbo often settles on a wrong
    /// language and sometimes writes the whole text in it, so detection starts from an empty cache.
    static func decodingOptions(language: String?, translate: Bool, modelId: String? = nil) -> DecodingOptions {
        let englishOnly = isEnglishOnly(modelId)
        let language = englishOnly ? "en" : language
        return DecodingOptions(
            verbose: false,
            task: translate && !englishOnly ? .translate : .transcribe,
            language: language,
            temperature: 0.0,
            temperatureFallbackCount: 3,
            usePrefillPrompt: true,
            usePrefillCache: language != nil,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            chunkingStrategy: .vad
        )
    }

    static func makeSourceProgressCallback(
        totalDuration: TimeInterval,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) -> @Sendable ([TranscriptionSegment]) -> Void {
        let latestDuration = OSAllocatedUnfairLock(initialState: 0.0)
        return { segments in
            guard let progress = Self.sourceProgress(
                fromDiscoveredSegments: segments,
                totalDuration: totalDuration
            ) else {
                return
            }
            latestDuration.withLock { latest in
                // Parallel chunks and serial retries may discover earlier positions.
                // Forward under the same lock so concurrent callbacks stay ordered.
                guard progress.processedDuration > latest else { return }
                latest = progress.processedDuration
                _ = onSourceProgress(progress)
            }
        }
    }

    static func sourceProgress(
        fromDiscoveredSegments segments: [TranscriptionSegment],
        totalDuration: TimeInterval
    ) -> PluginTranscriptionSourceProgress? {
        sourceProgress(
            fromSegmentEnds: segments.map { Double($0.end) },
            totalDuration: totalDuration
        )
    }

    static func sourceProgress(
        fromSegmentEnds segmentEnds: [Double],
        totalDuration: TimeInterval
    ) -> PluginTranscriptionSourceProgress? {
        guard totalDuration.isFinite, totalDuration > 0 else { return nil }
        let latestSegmentEnd = segmentEnds
            .filter { $0.isFinite }
            .max() ?? 0
        guard latestSegmentEnd > 0 else { return nil }
        return PluginTranscriptionSourceProgress(
            processedDuration: min(latestSegmentEnd, totalDuration),
            totalDuration: totalDuration
        )
    }

    private static func promptTokens(from prompt: String?, tokenizer: WhisperTokenizer) -> [Int]? {
        guard let prompt, !prompt.isEmpty else { return nil }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return nil }

        let encoded = tokenizer.encode(text: " " + trimmedPrompt)
            .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        return encoded.isEmpty ? nil : encoded
    }

    /// A prompt for WhisperKit and its tokens.
    struct Conditioning: Equatable {
        let text: String
        let tokens: [Int]

        func applied(to options: DecodingOptions) -> DecodingOptions {
            var options = options
            options.promptTokens = tokens
            options.usePrefillPrompt = true
            return options
        }
    }

    /// The most prompt tokens WhisperKit keeps. It drops the ones before them, which cut
    /// the instruction and the first terms off a long dictionary, sometimes mid-word.
    static let maxPromptTokens = Constants.maxTokenContext / 2 - 1
    private static let termPromptPrefix = "The audio may contain these names or technical terms: "
    private static let termPromptSuffix = "."

    /// The dictionary terms in `prompt`, when it is the host's list of terms. When the
    /// host's term hints hold the same list, their terms come whole, so a term with a comma
    /// such as "Smith, Jones & Co" stays one term.
    static func dictionaryTerms(fromPrompt prompt: String?, hints: [PluginDictionaryTermHint] = []) -> [String]? {
        guard let prompt = clampedPrompt(prompt, maxLength: maxConditioningPromptChars) else { return nil }
        let terms = PluginDictionaryTerms.terms(fromPrompt: prompt)
        guard !terms.isEmpty else { return nil }
        let hintTerms = PluginDictionaryTerms.normalizedTermHints(from: hints).map(\.text)
        if !hintTerms.isEmpty,
           PluginDictionaryTerms.terms(fromPrompt: hintTerms.joined(separator: ", ")) == terms {
            return hintTerms
        }
        guard looksLikePlainTermList(prompt, terms: terms) else { return nil }
        return terms
    }

    /// The prompt WhisperKit gets for `prompt`: a list of terms as `termConditioning`
    /// makes it, any other prompt as it is.
    static func conditioning(
        for prompt: String?,
        hints: [PluginDictionaryTermHint] = [],
        tokenizer: WhisperTokenizer
    ) -> Conditioning? {
        if let terms = dictionaryTerms(fromPrompt: prompt, hints: hints) {
            return termConditioning(terms, tokenizer: tokenizer)
        }
        guard let text = conditioningPrompt(from: prompt),
              let tokens = promptTokens(from: text, tokenizer: tokenizer) else { return nil }
        return Conditioning(text: text, tokens: tokens)
    }

    /// The prompt for `terms`, with as many of them, in their order, as fit the tokens
    /// WhisperKit keeps.
    static func termConditioning(_ terms: [String], tokenizer: WhisperTokenizer) -> Conditioning? {
        let terms = PluginDictionaryTerms.normalizedTerms(from: terms)
        // As many terms as fit the characters, then fewer until the tokens fit too.
        let availableTermChars = max(0, maxConditioningPromptChars - termPromptPrefix.count - termPromptSuffix.count)
        var count = 0
        var termChars = 0
        for term in terms {
            let nextTermChars = termChars + (count == 0 ? 0 : 2) + term.count
            guard nextTermChars <= availableTermChars else { break }
            termChars = nextTermChars
            count += 1
        }
        while count > 0 {
            let text = termPromptPrefix + terms.prefix(count).joined(separator: ", ") + termPromptSuffix
            if let tokens = promptTokens(from: text, tokenizer: tokenizer), tokens.count <= maxPromptTokens {
                return Conditioning(text: text, tokens: tokens)
            }
            count -= 1
        }
        return nil
    }

    static func conditioningPrompt(from prompt: String?) -> String? {
        // WhisperKit reacts badly to a bare comma-separated term list as decoder prompt.
        // Convert the legacy transport format into a softer natural-language context line.
        if let terms = dictionaryTerms(fromPrompt: prompt) {
            return termPrompt(terms)
        }
        return clampedPrompt(prompt, maxLength: maxConditioningPromptChars)
    }

    /// The instruction with as many of `terms` as fit `maxConditioningPromptChars`.
    private static func termPrompt(_ terms: [String]) -> String? {
        let availableTermChars = max(0, maxConditioningPromptChars - termPromptPrefix.count - termPromptSuffix.count)
        guard let termList = PluginDictionaryTerms.prompt(from: terms, maxLength: availableTermChars) else {
            return nil
        }
        return termPromptPrefix + termList + termPromptSuffix
    }

    static func sanitizedStreamingText(_ text: String, conditioningPrompt: String?) -> String {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return "" }

        guard let conditioningPrompt = conditioningPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !conditioningPrompt.isEmpty,
              let promptRange = trimmedText.range(
                  of: conditioningPrompt,
                  options: [.anchored, .caseInsensitive, .diacriticInsensitive]
              ) else {
            return trimmedText
        }

        return String(trimmedText[promptRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clampedPrompt(_ prompt: String?, maxLength: Int) -> String? {
        guard let prompt else { return nil }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maxLength))
    }

    private static func looksLikePlainTermList(_ prompt: String, terms: [String]) -> Bool {
        let normalizedPrompt = prompt
            .replacingOccurrences(of: "\n", with: ",")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !normalizedPrompt.isEmpty, normalizedPrompt.count == terms.count else { return false }

        return zip(normalizedPrompt, terms).allSatisfy { raw, parsed in
            raw.compare(parsed, options: [.caseInsensitive, .diacriticInsensitive], range: nil, locale: .current) == .orderedSame
        }
    }

    // MARK: - Imported Models

    /// Imported files are owned by this plugin, separate from the models downloaded from argmaxinc.
    var customModelStore: PluginCustomModelStore? {
        host.map { PluginCustomModelStore(directory: $0.pluginDataDirectory.appendingPathComponent("custom-models")) }
    }

    var importedModels: [WhisperKitImportedModel] {
        guard let store = customModelStore else { return [] }
        return store.models().compactMap { model in
            // Listed even when files went missing, so the copy can still be removed; such a model
            // counts as not downloaded and does not load.
            guard model.modelType == WhisperKitModelImport.modelType,
                  let directory = store.modelDirectory(for: model.id) else { return nil }
            return WhisperKitImportedModel(model, directory: directory)
        }
    }

    /// The built-in models followed by the imported ones. English-only models are no longer
    /// offered for download; whoever already has one keeps it.
    var modelDefinitions: [WhisperModelDef] {
        Self.availableModels.filter {
            !Self.isEnglishOnly($0.id) || $0.id == loadedModelId || isModelDownloaded($0) || legacyModelPath(for: $0) != nil
        }
            + importedModels.map(WhisperModelDef.init(imported:))
    }

    func modelDefinition(for modelId: String) -> WhisperModelDef? {
        if let modelDef = Self.availableModels.first(where: { $0.id == modelId }) { return modelDef }
        guard modelId.hasPrefix("custom-") else { return nil }
        return importedModels.first { $0.id == modelId }.map(WhisperModelDef.init(imported:))
    }

    private(set) var isImportingModel = false

    var supportedImportModelTypes: Set<String> { [WhisperKitModelImport.modelType] }

    var importFolderDescription: String {
        String(
            localized: "Choose a folder with a Whisper model converted for WhisperKit: MelSpectrogram, AudioEncoder and TextDecoder as .mlmodelc or .mlpackage, or a folder that holds one such model. TypeWhisper keeps its own copy; your original files are not changed.",
            bundle: Bundle(for: WhisperKitPlugin.self)
        )
    }

    func inspectImportSource(_ source: PluginModelImportSource, token: String?) async throws -> PluginModelImportCandidate {
        switch source {
        case .folder(let folder):
            guard folder.isFileURL else { throw PluginModelImportError.invalidSource }
            let layout = try WhisperKitModelImport.layout(ofFolder: folder)
            let modelFolder = layout.folder.isEmpty ? folder : folder.appendingPathComponent(layout.folder)
            return PluginModelImportCandidate(
                source: .folder(modelFolder), modelType: WhisperKitModelImport.modelType,
                displayName: modelFolder.lastPathComponent, revision: nil, files: []
            )
        case .huggingFace(let repository):
            return try await inspectRepository(repository, revision: nil, folder: "", token: token)
        }
    }

    func inspectImportFolder(_ link: PluginModelImportFolderLink, token: String?) async throws -> PluginModelImportCandidate {
        try await inspectRepository(link.repository, revision: link.revision, folder: link.folder, token: token)
    }

    /// Finds the model at or below `folder` of the repository and lists the files it downloads.
    private func inspectRepository(
        _ repository: String,
        revision: String?,
        folder: String,
        token: String?
    ) async throws -> PluginModelImportCandidate {
        let token = PluginHuggingFaceTokenHelper.normalizedToken(token) ?? _hfToken
        let snapshot = if let revision {
            try await PluginModelImportCandidate.huggingFaceRepositoryFiles(repository, revision: revision, token: token)
        } else {
            try await PluginModelImportCandidate.huggingFaceRepositoryFiles(repository, token: token)
        }
        let link = PluginModelImportFolderLink(repository: repository, revision: revision ?? "main", folder: folder)
        let found = try WhisperKitModelImport.layout(ofRepositoryPaths: link.pathsInFolder(snapshot.files)) { name in
            "https://huggingface.co/\(repository)/tree/\(link.revision)/\(WhisperKitModelImport.joined(folder, name))"
        }
        let layout = WhisperKitModelImport.Layout(
            folder: WhisperKitModelImport.joined(folder, found.folder), entries: found.entries
        )
        guard layout.folder.split(separator: "/").count <= WhisperKitModelImport.maxSearchDepth else {
            throw PluginModelImportError.invalidModel("The model folder is nested too deeply in the repository.")
        }
        let repositoryName = repository.split(separator: "/").last.map(String.init) ?? repository
        return PluginModelImportCandidate(
            source: .huggingFace(repository), modelType: WhisperKitModelImport.modelType,
            displayName: WhisperKitModelImport.displayName(folder: layout.folder, fallback: repositoryName),
            revision: snapshot.revision, files: WhisperKitModelImport.files(snapshot.files, in: layout)
        )
    }

    /// Copies the model, compiles it if needed, then loads it as the selected model and transcribes
    /// a second of silence. A model that fails is removed and the previous model comes back.
    @MainActor
    func importModel(_ candidate: PluginModelImportCandidate, token: String?) async throws -> PluginModelInfo {
        guard !isImportingModel, modelState != .downloading else { throw PluginModelImportError.busy }
        guard let store = customModelStore else { throw PluginTranscriptionError.notConfigured }
        let layout: WhisperKitModelImport.Layout
        switch candidate.source {
        case .folder(let folder):
            layout = try WhisperKitModelImport.layout(ofFolder: folder)
        case .huggingFace:
            try host?.requireModelDownloadAllowed()
            // The inspection listed only the files of one model folder.
            layout = try WhisperKitModelImport.layout(ofRepositoryPaths: candidate.repositoryFiles) { $0 }
        }
        isImportingModel = true
        defer { isImportingModel = false }
        let token = PluginHuggingFaceTokenHelper.normalizedToken(token) ?? _hfToken
        // Set by the validation, which runs off this function's isolation.
        let importedModelId = OSAllocatedUnfairLock<String?>(initialState: nil)
        // The choice the validation replaced, saved the moment it took the selection.
        let replacedSelection = OSAllocatedUnfairLock<ImportReplacedSelection?>(initialState: nil)
        do {
            let imported = try await store.add(
                candidate, supportedTypes: supportedImportModelTypes, entries: layout.entries,
                inFolder: layout.folder, token: token,
                validation: { [self] model in
                    guard let directory = store.modelDirectory(for: model.id) else { throw PluginModelImportError.invalidSource }
                    try await WhisperKitModelImport.prepare(directory: directory)
                    importedModelId.withLock { $0 = model.id }
                    try await validateImportedModel(
                        WhisperKitImportedModel(model, directory: directory), replacedSelection: replacedSelection
                    )
                }
            )
            host?.notifyCapabilitiesChanged()
            return PluginModelInfo(
                id: imported.id, displayName: imported.displayName, sizeDescription: imported.sizeDescription,
                languageCount: 99, downloaded: true, loaded: loadedModelId == imported.id
            )
        } catch {
            let importedId = importedModelId.withLock { $0 }
            if let importedId {
                await unloadModelWhenIdle(importedId)
            }
            // Gives back only what still names the rejected import: a newer choice, or a transient
            // model that took over meanwhile, stays.
            if let replaced = replacedSelection.withLock({ $0 }), let importedId, let host {
                var restored = false
                if _selectedModelId == importedId {
                    _selectedModelId = replaced.selection
                    restored = true
                }
                if host.userDefault(forKey: "selectedModel") as? String == importedId {
                    host.setUserDefault(replaced.selectedModelDefault, forKey: "selectedModel")
                    restored = true
                }
                if host.userDefault(forKey: "loadedModel") as? String == importedId {
                    host.setUserDefault(replaced.loadedModelDefault, forKey: "loadedModel")
                    restored = true
                }
                if restored {
                    if case .error = modelState { modelState = .notLoaded }
                    host.notifyCapabilitiesChanged()
                    // Only a model saved to be loaded comes back: after an explicit unload during
                    // the import, or with nothing loaded before, the selection stays unloaded.
                    if host.userDefault(forKey: "loadedModel") != nil {
                        requestPassiveRestoreOfSelection()
                    }
                }
            }
            throw error
        }
    }

    /// Loads the imported model like a model chosen in the settings and transcribes a second of
    /// silence, so files that load but do not fit WhisperKit fail the import. While a transient
    /// model is in use, the import is only checked on its own and the transient model stays.
    @MainActor
    private func validateImportedModel(
        _ model: WhisperKitImportedModel,
        replacedSelection: OSAllocatedUnfairLock<ImportReplacedSelection?>
    ) async throws {
        try Task.checkCancellation()
        let modelDef = WhisperModelDef(imported: model)
        guard transientSelection.modelId == nil else {
            try await validateSeparately(model)
            return
        }
        // Saved now, not when the import started: a model chosen during the download comes back.
        let replaced = ImportReplacedSelection(
            selection: _selectedModelId,
            selectedModelDefault: host?.userDefault(forKey: "selectedModel") as? String,
            loadedModelDefault: host?.userDefault(forKey: "loadedModel") as? String
        )
        // Two large Whisper models do not fit in memory side by side. A model that is transcribing
        // stays loaded and the import waits for another try.
        if loadedModelId != nil || loadingModelId != nil {
            guard unloadModelIfIdle() else { throw PluginModelImportError.busy }
        }
        _selectedModelId = model.id
        replacedSelection.withLock { $0 = replaced }
        loadedMarkerClearedByFailedLoad = nil
        await loadModel(modelDef)
        // When the failed load itself cleared the saved model to restore, the marker is set to the
        // import's, so the rollback puts back the model saved before. Done before any throw, also
        // a cancellation; an explicit unload meanwhile stays.
        if loadedModelId != model.id, loadedMarkerClearedByFailedLoad == model.id,
           host?.userDefault(forKey: "loadedModel") == nil {
            host?.setUserDefault(model.id, forKey: "loadedModel")
        }
        loadedMarkerClearedByFailedLoad = nil
        try Task.checkCancellation()
        guard loadedModelId == model.id, let whisperKit else {
            if case .error(let message) = modelState {
                throw PluginModelImportError.invalidModel(message)
            }
            throw PluginModelImportError.invalidModel("The model could not be loaded")
        }
        beginModelUse()
        defer { endModelUse() }
        _ = try await Self.transcribeAudio(
            with: whisperKit,
            samples: [Float](repeating: 0, count: 16_000),
            options: Self.decodingOptions(language: nil, translate: false)
        )
    }

    /// Loads the imported model into its own WhisperKit and transcribes a second of silence,
    /// leaving the loaded model and the selection unchanged.
    private func validateSeparately(_ model: WhisperKitImportedModel) async throws {
        let modelDef = WhisperModelDef(imported: model)
        if !hasLocalTokenizer(for: modelDef, modelFolder: model.directory) {
            try host?.requireModelDownloadAllowed()
        }
        let kit = try await WhisperKit(WhisperKitConfig(
            downloadBase: downloadBase,
            modelToken: _hfToken,
            modelFolder: model.directory.path,
            audioEncoder: WhisperKitReusingAudioEncoder(),
            textDecoder: WhisperKitPromptPrefillingDecoder(),
            verbose: false,
            logLevel: .error,
            prewarm: false,
            load: true,
            download: false
        ))
        defer { releaseWhisperKitResources(kit) }
        try Task.checkCancellation()
        recordTokenizer(of: kit, for: model)
        _ = try await Self.transcribeAudio(
            with: kit,
            samples: [Float](repeating: 0, count: 16_000),
            options: Self.decodingOptions(language: nil, translate: false)
        )
    }

    /// Unloads a rejected import once nothing uses it: a transcription that started with the
    /// imported model meanwhile keeps it until that transcription ends.
    @MainActor
    private func unloadModelWhenIdle(_ modelId: String) async {
        while loadedModelId == modelId || loadingModelId == modelId {
            if unloadModelIfIdle() { return }
            // Not Task.sleep: a cancelled import must still wait instead of spinning.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
            }
        }
    }

    /// The model choice an import's validation replaced, given back when the import fails.
    struct ImportReplacedSelection: Sendable {
        let selection: String?
        let selectedModelDefault: String?
        let loadedModelDefault: String?
    }

    /// Saves which tokenizer WhisperKit picked, so later loads know whether it is already on disk.
    private func recordTokenizer(of kit: WhisperKit, for model: WhisperKitImportedModel) {
        let repository = WhisperKitModelImport.tokenizerRepository(for: kit.modelVariant)
        guard model.tokenizerRepository != repository else { return }
        try? WhisperKitModelImport.saveSettings(.init(tokenizerRepository: repository), in: model.directory)
    }

    // MARK: - Model Management

    fileprivate var downloadBase: URL {
        host?.pluginDataDirectory.appendingPathComponent("models")
            ?? FileManager.default.temporaryDirectory
    }

    /// Holds the TypeWhisper folders of old versions. A property for tests.
    var applicationSupportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!

    private var modelStorageRoots: [URL] {
        [
            downloadBase
                .appendingPathComponent("models")
                .appendingPathComponent("argmaxinc")
                .appendingPathComponent("whisperkit-coreml"),
            downloadBase
                .appendingPathComponent("argmaxinc")
                .appendingPathComponent("whisperkit-coreml"),
        ]
    }

    private func resolvedModelPath(for modelDef: WhisperModelDef) -> URL {
        if let importedModel = modelDef.importedModel { return importedModel.directory }
        let fileManager = FileManager.default
        for root in modelStorageRoots {
            let candidate = root.appendingPathComponent(modelDef.id)
            if fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return modelStorageRoots[0].appendingPathComponent(modelDef.id)
    }

    fileprivate func loadModel(
        _ modelDef: WhisperModelDef,
        passively: Bool = false,
        requestedAt revision: Int? = nil
    ) async {
        let revision = revision ?? transientSelection.revision
        if !passively, let transientModelId = transientSelection.modelId, modelDef.id != transientModelId {
            // Chosen in the settings while a transient model is in use: saved for later, not loaded.
            host?.setUserDefault(modelDef.id, forKey: "selectedModel")
            return
        }
        try? await modelLoadGate.withLock { [self] in
            guard host != nil else { return }
            guard transientSelection.permitsLoad(of: modelDef.id, requestedAt: revision) else { return }
            if passively {
                guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
            }
            guard !(isConfigured && loadedModelId == modelDef.id) else { return }
            await performModelLoad(modelDef, allowDownloads: !passively, requestedAt: revision)
        }
    }

    private func performModelLoad(_ modelDef: WhisperModelDef, allowDownloads: Bool, requestedAt revision: Int) async {
        beginModelUse()
        defer { endModelUse() }

        guard !(isConfigured && loadedModelId == modelDef.id) else { return }
        guard !isModelLoadInProgress(for: modelDef.id) else { return }

        loadingModelId = modelDef.id
        let loadGeneration = beginModelLoad()
        // Held until compilation finishes: the headroom covers Core ML caches.
        var downloadSpaceReservation: PluginDownloadSpaceReservation?
        var repairSpaceReservation: PluginDownloadSpaceReservation?
        defer {
            downloadSpaceReservation?.release()
            repairSpaceReservation?.release()
        }
        do {
            // Migrate old models if they exist
            if modelDef.importedModel == nil { migrateOldModels(for: modelDef) }
            let modelPath = resolvedModelPath(for: modelDef)

            let modelFolder: URL
            if modelDef.importedModel != nil {
                // Imported files are never downloaded or repaired; only a missing tokenizer is.
                guard WhisperKitModelImport.isInstalled(at: modelPath) else { throw WhisperKitModelImport.noModel }
                if !hasLocalTokenizer(for: modelDef, modelFolder: modelPath) {
                    try host?.requireModelDownloadAllowed()
                }
                modelState = .loading(phase: "loading")
                downloadProgress = 0.80
                modelFolder = modelPath
            } else if isUsableDownloadedModel(at: modelPath) {
                // WhisperKit fetches a missing tokenizer from the Hub while loading the model.
                if !hasLocalTokenizer(for: modelDef, modelFolder: modelPath) {
                    try host?.requireModelDownloadAllowed()
                }
                modelState = .loading(phase: "loading")
                downloadProgress = 0.80
                modelFolder = modelPath
            } else {
                guard allowDownloads else {
                    clearLoadingModelIfCurrent(modelDef.id, generation: loadGeneration)
                    modelState = .notLoaded
                    return
                }
                try host?.requireModelDownloadAllowed()
                removeIncompleteModelIfNeeded(at: modelPath)
                removeStaleDownloadCache(for: modelDef)
                modelState = .downloading
                downloadProgress = 0.05

                var lastProgress = 0.0
                try WhisperKitNetworkAccessPolicy.ensureAccessIsAllowed()
                downloadSpaceReservation = try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
                    repositoryID: Self.modelRepo,
                    path: modelDef.id,
                    token: _hfToken,
                    destination: downloadBase,
                    trackedDirectory: modelStorageRoots[0],
                    // swift-transformers downloads through URLSession's temporary directory.
                    stagingDirectory: FileManager.default.temporaryDirectory,
                    modelName: modelDef.displayName
                )
                modelFolder = try await WhisperKit.download(
                    variant: modelDef.id,
                    downloadBase: downloadBase,
                    token: _hfToken
                ) { progress in
                    let fraction = progress.fractionCompleted
                    let mapped = 0.05 + fraction * 0.75
                    guard mapped - lastProgress >= 0.01 else { return }
                    lastProgress = mapped
                    self.downloadProgress = mapped
                }
            }
            guard isCurrentModelLoad(loadGeneration) else { return }
            // While downloads are refused, load the files as they are, as a passive restore does.
            if allowDownloads, host?.modelDownloadRefusal == nil, modelDef.importedModel == nil {
                repairSpaceReservation = try await repairDownloadedModelIfNeeded(at: modelFolder, variant: modelDef.id)
            }
            guard isCurrentModelLoad(loadGeneration) else { return }

            // Load
            modelState = .loading(phase: "compiling")
            downloadProgress = 0.80
            startSlowModelLoadWarning(generation: loadGeneration)

            let config = WhisperKitConfig(
                downloadBase: downloadBase,
                modelToken: _hfToken,
                modelFolder: modelFolder.path,
                audioEncoder: WhisperKitReusingAudioEncoder(),
                textDecoder: WhisperKitPromptPrefillingDecoder(),
                verbose: false,
                logLevel: .error,
                prewarm: false,
                load: false,
                download: false
            )

            let kit = try await makeWhisperKit(config)
            guard isCurrentModelLoad(loadGeneration) else {
                releaseWhisperKitResources(kit)
                return
            }

            kit.modelStateCallback = { [weak self] _, newState in
                guard let self, self.isCurrentModelLoad(loadGeneration) else { return }
                switch newState {
                case .loading:
                    guard self.loadedModelId == nil else { return }
                    self.modelState = .loading(phase: "compiling")
                case .prewarming:
                    guard self.loadedModelId == nil else { return }
                    self.modelState = .loading(phase: "prewarming")
                case .loaded, .prewarmed:
                    guard self.loadedModelId == nil else { return }
                    self.modelState = .loading(phase: "prewarming")
                case .unloaded:
                    self.modelState = .notLoaded
                default:
                    break
                }
            }

            // Without `prewarmModels()` afterwards: it loads every model a second time and leaves
            // the kit marked as not loaded, so the first transcription would load them once more.
            try await kit.loadModels()
            guard isCurrentModelLoad(loadGeneration) else {
                releaseWhisperKitResources(kit)
                return
            }

            if let importedModel = modelDef.importedModel {
                recordTokenizer(of: kit, for: importedModel)
            }

            var isTransient = false
            let installed = transientSelection.installIfPermitted(modelDef.id, requestedAt: revision) { transient in
                isTransient = transient
                whisperKit = kit
                loadedModelId = modelDef.id
                loadingModelId = nil
                _selectedModelId = modelDef.id
                downloadProgress = 1.0
                modelState = .ready(modelDef.id)
            }
            guard installed else {
                // The transient selection changed while loading, so another model is in use now.
                releaseWhisperKitResources(kit)
                clearLoadingModelIfCurrent(modelDef.id, generation: loadGeneration)
                modelState = loadedModelId.map { .ready($0) } ?? .notLoaded
                downloadProgress = 0
                return
            }

            // A transient model is never saved as the user's selection or as the model to restore.
            if !isTransient {
                host?.setUserDefault(modelDef.id, forKey: "selectedModel")
                host?.setUserDefault(modelDef.id, forKey: "loadedModel")
                loadedMarkerClearedByFailedLoad = nil
            }
            host?.notifyCapabilitiesChanged()
        } catch {
            guard isCurrentModelLoad(loadGeneration) else { return }
            releaseWhisperKitResources()
            whisperKit = nil
            loadedModelId = nil
            clearLoadingModelIfCurrent(modelDef.id, generation: loadGeneration)
            downloadProgress = 0
            guard allowDownloads else {
                modelState = .notLoaded
                return
            }
            modelState = .error(error.localizedDescription)
            if transientSelection.modelId == nil {
                host?.setUserDefault(nil, forKey: "loadedModel")
                loadedMarkerClearedByFailedLoad = modelDef.id
            }
            host?.notifyCapabilitiesChanged()
        }
    }

    @objc func triggerAutoUnload() { unloadModelIfIdle() }
    @objc func triggerRestoreModel() { Task { await restoreLoadedModel(allowDownloads: true) } }
    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        guard let preferredModelId = modelId.map(String.init),
              modelDefinition(for: preferredModelId) != nil else {
            return
        }
        let revision = transientSelection.revision
        let transientModelId = transientSelection.modelId
        if let transientModelId, transientModelId != preferredModelId {
            host?.setUserDefault(preferredModelId, forKey: "selectedModel")
            return
        }
        if loadedModelId != nil, loadedModelId != preferredModelId {
            unloadModel(clearPersistence: true)
        }
        _selectedModelId = preferredModelId
        if transientModelId == nil {
            host?.setUserDefault(preferredModelId, forKey: "selectedModel")
        }
        Task {
            await restoreLoadedModel(allowDownloads: true, preferredModelId: preferredModelId, requestedAt: revision)
        }
    }

    func unloadModel(clearPersistence: Bool = true) {
        invalidateModelLoad()
        releaseWhisperKitResources()
        whisperKit = nil
        loadedModelId = nil
        loadingModelId = nil
        modelState = .notLoaded
        downloadProgress = 0
        // The saved model to restore is the user's, not the transient one in use.
        if clearPersistence, transientSelection.modelId == nil {
            host?.setUserDefault(nil, forKey: "loadedModel")
            loadedMarkerClearedByFailedLoad = nil
        }
        host?.notifyCapabilitiesChanged()
    }

    #if DEBUG
    var modelLoadGenerationForTesting: Int {
        modelLoadGeneration
    }

    var loadingModelIdForTesting: String? {
        loadingModelId
    }

    var loadedModelIdForTesting: String? {
        loadedModelId
    }

    var activeModelUseCountForTesting: Int {
        modelUseCondition.withLock { activeModelUseCount }
    }

    func beginModelUseForTesting() {
        beginModelUse()
    }

    func endModelUseForTesting() {
        endModelUse()
    }

    @MainActor
    func unloadModelWhenIdleForTesting(_ modelId: String) async {
        await unloadModelWhenIdle(modelId)
    }

    func setModelStateForTesting(_ state: WhisperModelState, loadedModelId: String? = nil) {
        self.loadedModelId = loadedModelId
        modelState = state
    }

    func setLoadingModelForTesting(_ modelId: String, phase: String = "compiling") {
        whisperKit = nil
        loadedModelId = nil
        loadingModelId = modelId
        _selectedModelId = modelId
        downloadProgress = 0.80
        modelState = .loading(phase: phase)
    }

    func setSlowModelLoadWarningDurationForTesting(_ duration: Duration) {
        slowModelLoadWarningDuration = duration
    }

    func startSlowModelLoadWarningForTesting() {
        let generation = beginModelLoad()
        loadingModelId = selectedModelId
        modelState = .loading(phase: "compiling")
        startSlowModelLoadWarning(generation: generation)
    }

    func restoreTargetModelIdForTesting(
        allowDownloads: Bool = true,
        preferredModelId: String? = nil
    ) -> String? {
        modelDefinitionForRestore(
            allowDownloads: allowDownloads,
            preferredModelId: preferredModelId
        )?.id
    }
    #endif

    fileprivate func deleteModelFiles(_ modelDef: WhisperModelDef) throws {
        if let importedModel = modelDef.importedModel {
            try customModelStore?.remove(importedModel.id)
            return
        }
        let modelPath = resolvedModelPath(for: modelDef)
        if FileManager.default.fileExists(atPath: modelPath.path) {
            try FileManager.default.removeItem(at: modelPath)
        }
    }

    func restoreLoadedModel(allowDownloads: Bool = true, passively: Bool = false) async {
        guard !Task.isCancelled else { return }
        if passively {
            guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
        }
        await restoreLoadedModel(allowDownloads: allowDownloads, preferredModelId: nil, passively: passively)
    }

    func restoreLoadedModel(
        allowDownloads: Bool = true,
        preferredModelId: String?,
        passively: Bool = false,
        requestedAt revision: Int? = nil
    ) async {
        guard !Task.isCancelled else { return }
        #if DEBUG
        restoreLoadedModelInvocationCountForTesting += 1
        #endif

        let revision = revision ?? transientSelection.revision
        guard let modelDef = modelDefinitionForRestore(
            allowDownloads: allowDownloads,
            preferredModelId: preferredModelId
        ) else { return }
        await loadModel(modelDef, passively: passively, requestedAt: revision)
    }

    private func modelDefinitionForRestore(
        allowDownloads: Bool,
        preferredModelId: String? = nil
    ) -> WhisperModelDef? {
        let preferredModelId = preferredModelId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let transientModelId = transientSelection.modelId {
            // A transient model replaces the user's models; another requested model waits until it ends.
            if let preferredModelId, !preferredModelId.isEmpty, preferredModelId != transientModelId {
                return nil
            }
            guard let modelDef = modelDefinition(for: transientModelId),
                  allowDownloads || isModelDownloaded(modelDef) else {
                return nil
            }
            return modelDef
        }
        if let preferredModelId, !preferredModelId.isEmpty {
            guard let modelDef = modelDefinition(for: preferredModelId),
                  allowDownloads || isModelDownloaded(modelDef) else {
                return nil
            }
            return modelDef
        }

        let persistedLoadedId = host?.userDefault(forKey: "loadedModel") as? String
        let candidateIds = [persistedLoadedId, _selectedModelId]

        var seen = Set<String>()
        for candidateId in candidateIds {
            guard let modelId = candidateId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !modelId.isEmpty,
                  seen.insert(modelId).inserted,
                  let modelDef = modelDefinition(for: modelId),
                  allowDownloads || isModelDownloaded(modelDef) else {
                continue
            }
            return modelDef
        }

        return nil
    }

    private func shouldRestoreDownloadedSelection(
        _ modelId: String,
        previousLoadedModelId: String?
    ) -> Bool {
        guard previousLoadedModelId != modelId else { return false }
        guard let modelDef = modelDefinition(for: modelId) else {
            return false
        }
        return isModelDownloaded(modelDef)
    }

    fileprivate func isModelDownloaded(_ modelDef: WhisperModelDef) -> Bool {
        if let importedModel = modelDef.importedModel {
            return WhisperKitModelImport.isInstalled(at: importedModel.directory)
        }
        let modelPath = resolvedModelPath(for: modelDef)
        return isUsableDownloadedModel(at: modelPath)
    }

    private func isUsableDownloadedModel(at modelPath: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: modelPath.path) else { return false }

        let requiredRootFiles = [
            "config.json",
            "generation_config.json",
        ]
        guard requiredRootFiles.allSatisfy({ fileManager.fileExists(atPath: modelPath.appendingPathComponent($0).path) }) else {
            return false
        }

        let requiredModelNames = [
            "MelSpectrogram",
            "AudioEncoder",
            "TextDecoder",
        ]

        return requiredModelNames.allSatisfy { name in
            let compiled = modelPath.appendingPathComponent("\(name).mlmodelc")
            let package = modelPath.appendingPathComponent("\(name).mlpackage")
            return isUsableCompiledModel(at: compiled) || fileManager.fileExists(atPath: package.path)
        }
    }

    private func isUsableCompiledModel(at compiledPath: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: compiledPath.path) else { return false }

        let componentName = compiledPath.deletingPathExtension().lastPathComponent
        let requiredCompiledFiles = requiredCompiledFiles(for: componentName)

        return requiredCompiledFiles.allSatisfy {
            fileManager.fileExists(atPath: compiledPath.appendingPathComponent($0).path)
        }
    }

    /// Searches the folders WhisperKit checks before it downloads a tokenizer.
    private func hasLocalTokenizer(for modelDef: WhisperModelDef, modelFolder: URL) -> Bool {
        if let importedModel = modelDef.importedModel {
            // The tokenizer WhisperKit picks is recorded after the first load or read from the model.
            if WhisperKitModelImport.hasTokenizer(at: modelFolder) { return true }
            guard importedModel.tokenizerRepository != nil else { return false }
        }
        let repository = modelDef.tokenizerRepository
        return [
            downloadBase.appendingPathComponent("models").appendingPathComponent(repository),
            downloadBase,
            modelFolder,
            modelFolder.appendingPathComponent("models").appendingPathComponent(repository),
        ].contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("tokenizer.json").path) }
    }

    /// Returns the space reservation for the repaired files. The caller keeps it
    /// until compilation finishes so the headroom stays reserved.
    private func repairDownloadedModelIfNeeded(
        at modelPath: URL,
        variant: String
    ) async throws -> PluginDownloadSpaceReservation? {
        let missingFiles = requiredModelFiles(at: modelPath)
            .filter { !FileManager.default.fileExists(atPath: modelPath.appendingPathComponent($0).path) }

        guard !missingFiles.isEmpty else { return nil }

        try WhisperKitNetworkAccessPolicy.ensureAccessIsAllowed()
        let spaceReservation = try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
            repositoryID: Self.modelRepo,
            path: variant,
            matching: missingFiles.map { "\(variant)/\($0)" },
            token: _hfToken,
            destination: modelPath,
            trackedDirectory: modelPath,
            // URLSession downloads each file to its temporary directory first.
            stagingDirectory: FileManager.default.temporaryDirectory,
            modelName: Self.availableModels.first { $0.id == variant }?.displayName ?? variant
        )

        do {
            for relativePath in missingFiles {
                try await downloadModelFile(
                    variant: variant,
                    relativePath: relativePath,
                    destination: modelPath.appendingPathComponent(relativePath)
                )
            }
        } catch {
            spaceReservation?.release()
            throw error
        }
        return spaceReservation
    }

    private func requiredModelFiles(at modelPath: URL) -> [String] {
        let requiredComponents = Set(["MelSpectrogram", "AudioEncoder", "TextDecoder"])
        let existingComponents = (try? FileManager.default.contentsOfDirectory(at: modelPath, includingPropertiesForKeys: nil))
            .map { urls in
                urls
                    .filter { $0.pathExtension == "mlmodelc" }
                    .map { $0.deletingPathExtension().lastPathComponent }
            } ?? []

        let componentNames = Array(requiredComponents.union(existingComponents)).sorted()

        var files = [
            "config.json",
            "generation_config.json",
        ]

        for componentName in componentNames {
            for suffix in requiredCompiledFiles(for: componentName) {
                files.append("\(componentName).mlmodelc/\(suffix)")
            }
        }

        return files
    }

    private func requiredCompiledFiles(for componentName: String) -> [String] {
        var files = [
            "metadata.json",
            "model.mil",
            "coremldata.bin",
            "analytics/coremldata.bin",
            "weights/weight.bin",
        ]

        if componentName == "AudioEncoder" || componentName == "TextDecoder" {
            files.append("model.mlmodel")
        }

        return files
    }

    private func downloadModelFile(
        variant: String,
        relativePath: String,
        destination: URL
    ) async throws {
        try WhisperKitNetworkAccessPolicy.ensureAccessIsAllowed()
        var url = URL(string: Self.modelEndpoint)!
        for component in Self.modelRepo.split(separator: "/") {
            url.append(path: String(component))
        }
        url.append(path: "resolve")
        url.append(path: "main")
        url.append(path: variant)
        for component in relativePath.split(separator: "/") {
            url.append(path: String(component))
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 300
        if let token = _hfToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (temporaryFile, response) = try await URLSession.shared.download(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: temporaryFile, to: destination)
    }

    private func removeIncompleteModelIfNeeded(at modelPath: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: modelPath.path), !isUsableDownloadedModel(at: modelPath) else { return }
        try? fileManager.removeItem(at: modelPath)
    }

    /// swift-transformers keeps `.incomplete` files and per-file metadata for a
    /// variant under the repository's `.cache` folder. An interrupted download
    /// leaves them behind, and they are stale once the variant folder is gone.
    private func removeStaleDownloadCache(for modelDef: WhisperModelDef) {
        let cache = modelStorageRoots[0]
            .appendingPathComponent(".cache")
            .appendingPathComponent("huggingface")
            .appendingPathComponent("download")
            .appendingPathComponent(modelDef.id)
        try? FileManager.default.removeItem(at: cache)
    }

    /// The installed model in the old location (TypeWhisper/models/), from which loading it
    /// moves it to the plugin data directory.
    private func legacyModelPath(for modelDef: WhisperModelDef) -> URL? {
        // Check both production and dev paths
        for dirName in ["TypeWhisper", "TypeWhisper-Dev"] {
            let models = applicationSupportDirectory
                .appendingPathComponent(dirName)
                .appendingPathComponent("models")
            for parent in [models, models.appendingPathComponent("models")] {
                let path = parent
                    .appendingPathComponent("argmaxinc")
                    .appendingPathComponent("whisperkit-coreml")
                    .appendingPathComponent(modelDef.id)
                if isUsableDownloadedModel(at: path) { return path }
            }
        }
        return nil
    }

    /// Migrate models from old location (TypeWhisper/models/) to plugin data directory
    private func migrateOldModels(for modelDef: WhisperModelDef) {
        let fm = FileManager.default
        let destination = resolvedModelPath(for: modelDef)
        if isUsableDownloadedModel(at: destination) {
            return
        }
        removeIncompleteModelIfNeeded(at: destination)

        guard let oldPath = legacyModelPath(for: modelDef) else { return }
        try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.moveItem(at: oldPath, to: destination)
    }

    // MARK: - Settings View

    var currentSettingsActivity: PluginSettingsActivity? {
        switch modelState {
        case .notLoaded, .ready:
            return nil
        case .downloading:
            return PluginSettingsActivity(
                message: String(localized: "Downloading model", bundle: Bundle(for: Self.self)),
                progress: downloadProgress
            )
        case .loading(let phase):
            guard loadedModelId == nil else { return nil }
            let message: String
            switch phase {
            case "compiling", "prewarming":
                message = String(localized: "Optimizing model", bundle: Bundle(for: Self.self))
            case "slow":
                message = String(localized: "Model optimization is taking longer than expected", bundle: Bundle(for: Self.self))
            case "loading":
                message = String(localized: "Loading model", bundle: Bundle(for: Self.self))
            default:
                message = String(localized: "Preparing model", bundle: Bundle(for: Self.self))
            }
            return PluginSettingsActivity(message: message)
        case .error(let message):
            return PluginSettingsActivity(message: message, isError: true)
        }
    }

    var settingsView: AnyView? {
        AnyView(WhisperKitSettingsView(plugin: self))
    }

    func setHuggingFaceToken(_ token: String) {
        _hfToken = PluginHuggingFaceTokenHelper.saveToken(token, to: host)
    }

    func clearHuggingFaceToken() {
        _hfToken = nil
        PluginHuggingFaceTokenHelper.clearToken(from: host)
    }

    func validateHuggingFaceToken(
        _ token: String,
        dataFetcher: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = PluginHTTPClient.data
    ) async -> Bool {
        await PluginHuggingFaceTokenHelper.validateToken(token, dataFetcher: dataFetcher)
    }

    // MARK: - Model Definitions

    static let availableModels: [WhisperModelDef] = {
        let models = [
        WhisperModelDef(
            id: "openai_whisper-tiny",
            displayName: "Tiny",
            sizeDescription: String(localized: "~77 MB", bundle: Bundle(for: WhisperKitPlugin.self)),
            ramRequirement: String(localized: "4 GB+", bundle: Bundle(for: WhisperKitPlugin.self))
        ),
        WhisperModelDef(
            id: "openai_whisper-base",
            displayName: "Base",
            sizeDescription: String(localized: "~147 MB", bundle: Bundle(for: WhisperKitPlugin.self)),
            ramRequirement: String(localized: "4 GB+", bundle: Bundle(for: WhisperKitPlugin.self))
        ),
        WhisperModelDef(
            id: "openai_whisper-small",
            displayName: "Small",
            sizeDescription: String(localized: "~486 MB", bundle: Bundle(for: WhisperKitPlugin.self)),
            ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: WhisperKitPlugin.self))
        ),
        WhisperModelDef(
            id: "openai_whisper-medium",
            displayName: "Medium",
            sizeDescription: String(localized: "~1.5 GB", bundle: Bundle(for: WhisperKitPlugin.self)),
            ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: WhisperKitPlugin.self))
        ),
        WhisperModelDef(
            id: "openai_whisper-large-v3",
            displayName: "Large v3",
            sizeDescription: String(localized: "~3.1 GB", bundle: Bundle(for: WhisperKitPlugin.self)),
            ramRequirement: String(localized: "16 GB+", bundle: Bundle(for: WhisperKitPlugin.self))
        ),
        WhisperModelDef(
            id: "openai_whisper-large-v3_turbo",
            displayName: "Large v3 Turbo",
            sizeDescription: String(localized: "~3.2 GB", bundle: Bundle(for: WhisperKitPlugin.self)),
            ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: WhisperKitPlugin.self))
        ),
        WhisperModelDef(
            id: "distil-whisper_distil-large-v3_turbo",
            displayName: "Distil Large v3 Turbo",
            sizeDescription: String(localized: "~1.5 GB", bundle: Bundle(for: WhisperKitPlugin.self)),
            ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: WhisperKitPlugin.self))
        ),
        WhisperModelDef(
            id: "distil-whisper_distil-large-v3",
            displayName: "Distil Large v3",
            sizeDescription: String(localized: "~1.5 GB", bundle: Bundle(for: WhisperKitPlugin.self)),
            ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: WhisperKitPlugin.self))
        ),
        ]
        #if APPSTORE
        return models.filter { $0.id != "openai_whisper-medium" }
        #else
        return models
        #endif
    }()
}

// MARK: - Dictionary Terms

/// WhisperKit's text decoder, with the conditioning prompt fed in before its decoding loop.
///
/// With a prompt, WhisperKit 80d96762 feeds `<|startofprev|>`, the prompt and the
/// `<|startoftranscript|>`, language and task tokens through its decoding loop and samples
/// a token after each of them. An end-of-text token sampled there, or a first sample under
/// the log-probability threshold, ends the window before its first word, so a prompt
/// sometimes left a dictation empty, a short prompt more often than a long one. This
/// decoder makes the same predictions for every forced token but the last first, without
/// sampling, and hands WhisperKit a cache that already holds them. Its loop then starts at
/// the last forced token, as it does without a prompt, and both checks apply to the first
/// token it writes. The cache holds what WhisperKit's loop computes for the same window.
/// WhisperKit fixed both checks in argmax-oss-swift#514; once the package includes it, this
/// decoder can go.
final class WhisperKitPromptPrefillingDecoder: TextDecoding, WhisperMLModel, @unchecked Sendable {
    let base = TextDecoder()

    var model: MLModel? {
        get { base.model }
        set { base.model = newValue }
    }

    func loadModel(at modelPath: URL, computeUnits: MLComputeUnits, prewarmMode: Bool) async throws {
        try await base.loadModel(at: modelPath, computeUnits: computeUnits, prewarmMode: prewarmMode)
    }

    func unloadModel() {
        base.unloadModel()
    }

    var tokenizer: WhisperTokenizer? {
        get { base.tokenizer }
        set { base.tokenizer = newValue }
    }

    var prefillData: WhisperMLModel? {
        get { base.prefillData }
        set { base.prefillData = newValue }
    }

    var isModelMultilingual: Bool {
        get { base.isModelMultilingual }
        set { base.isModelMultilingual = newValue }
    }

    var logitsFilters: [any LogitsFiltering]? {
        get { base.logitsFilters }
        set { base.logitsFilters = newValue }
    }

    var supportsWordTimestamps: Bool { base.supportsWordTimestamps }
    var logitsSize: Int? { base.logitsSize }
    var kvCacheEmbedDim: Int? { base.kvCacheEmbedDim }
    var kvCacheMaxSequenceLength: Int? { base.kvCacheMaxSequenceLength }
    var windowSize: Int? { base.windowSize }
    var embedSize: Int? { base.embedSize }

    func predictLogits(_ inputs: any TextDecoderInputType) async throws -> TextDecoderOutputType? {
        try await base.predictLogits(inputs)
    }

    func prepareDecoderInputs(withPrompt initialPrompt: [Int]) throws -> any DecodingInputsType {
        try base.prepareDecoderInputs(withPrompt: initialPrompt)
    }

    func prefillDecoderInputs(
        _ decoderInputs: any DecodingInputsType,
        withOptions options: DecodingOptions?
    ) async throws -> any DecodingInputsType {
        try await base.prefillDecoderInputs(decoderInputs, withOptions: options)
    }

    func prefillKVCache(withTask task: MLMultiArray, andLanguage language: MLMultiArray) async throws -> DecodingCache? {
        try await base.prefillKVCache(withTask: task, andLanguage: language)
    }

    func detectLanguage(
        from encoderOutput: any AudioEncoderOutputType,
        using decoderInputs: any DecodingInputsType,
        sampler tokenSampler: TokenSampling,
        options: DecodingOptions,
        temperature: FloatType
    ) async throws -> DecodingResult {
        try await base.detectLanguage(
            from: encoderOutput,
            using: decoderInputs,
            sampler: tokenSampler,
            options: options,
            temperature: temperature
        )
    }

    func decodeText(
        from encoderOutput: any AudioEncoderOutputType,
        using decoderInputs: any DecodingInputsType,
        sampler tokenSampler: TokenSampling,
        options decoderOptions: DecodingOptions,
        callback: ((TranscriptionProgress) -> Bool?)?
    ) async throws -> DecodingResult {
        if let inputs = decoderInputs as? DecodingInputs,
           inputs.cacheLength[0].intValue == 0,
           let encoderOutput = encoderOutput as? MLMultiArray,
           let tokens = Self.tokensToPrefill(of: inputs.initialPrompt, tokenizer: tokenizer) {
            try await prefill(tokens, into: inputs, encoderOutput: encoderOutput)
        }
        return try await base.decodeText(
            from: encoderOutput,
            using: decoderInputs,
            sampler: tokenSampler,
            options: decoderOptions,
            callback: callback
        )
    }

    /// Every token WhisperKit forces before a window with a prompt but the last one:
    /// `<|startofprev|>`, the prompt, `<|startoftranscript|>`, language and task.
    static func tokensToPrefill(of initialPrompt: [Int], tokenizer: WhisperTokenizer?) -> [Int]? {
        guard let tokenizer,
              initialPrompt.first == tokenizer.specialTokens.startOfPreviousToken,
              initialPrompt.count > 2 else {
            return nil
        }
        return Array(initialPrompt.dropLast())
    }

    /// Writes the cache for `tokens` as WhisperKit's loop does for tokens it forces.
    private func prefill(_ tokens: [Int], into inputs: DecodingInputs, encoderOutput: MLMultiArray) async throws {
        for (index, token) in tokens.enumerated() {
            try Task.checkCancellation()
            inputs.inputIds[0] = NSNumber(value: token)
            inputs.cacheLength[0] = NSNumber(value: index)
            let output = try await base.predictLogits(
                TextDecoderMLMultiArrayInputType(
                    inputIds: inputs.inputIds,
                    cacheLength: inputs.cacheLength,
                    keyCache: inputs.keyCache,
                    valueCache: inputs.valueCache,
                    kvCacheUpdateMask: inputs.kvCacheUpdateMask,
                    encoderOutputEmbeds: encoderOutput,
                    decoderKeyPaddingMask: inputs.decoderKeyPaddingMask
                )
            ) as? TextDecoderMLMultiArrayOutputType
            guard let keySlice = output?.cache?.keyCache, let valueSlice = output?.cache?.valueCache else {
                throw WhisperError.decodingLogitsFailed("Unable to feed the prompt to the decoder")
            }
            TextDecoder.updateKVCache(
                keyTensor: inputs.keyCache,
                keySlice: keySlice,
                valueTensor: inputs.valueCache,
                valueSlice: valueSlice,
                insertAtIndex: index
            )
            inputs.decoderKeyPaddingMask[index + 1] = 0
            inputs.kvCacheUpdateMask[index] = 0
            inputs.kvCacheUpdateMask[index + 1] = 1
            if let alignmentSlice = output?.cache?.alignmentWeights {
                TextDecoder.updateAlignmentWeights(
                    alignmentTensor: inputs.alignmentWeights,
                    alignmentSlice: alignmentSlice,
                    insertAtIndex: index
                )
            }
        }
        inputs.cacheLength[0] = NSNumber(value: tokens.count)
    }
}

/// WhisperKit's audio encoder, which hands back its last output when the same features
/// come in again.
///
/// A dictation transcribed again with its dictionary terms has the same audio, so the
/// second pass skips the encoder, which takes over a second on an M1. Only the last
/// output is kept, and only for features that match it byte for byte.
final class WhisperKitReusingAudioEncoder: AudioEncoding, WhisperMLModel, @unchecked Sendable {
    private let base: any AudioEncoding & WhisperMLModel
    private let lock = NSLock()
    private var lastFeatures: Data?
    private var lastOutput: (any AudioEncoderOutputType)?

    init(base: any AudioEncoding & WhisperMLModel = AudioEncoder()) {
        self.base = base
    }

    var model: MLModel? {
        get { base.model }
        set {
            forgetLastOutput()
            base.model = newValue
        }
    }

    var embedSize: Int? { base.embedSize }

    func loadModel(at modelPath: URL, computeUnits: MLComputeUnits, prewarmMode: Bool) async throws {
        forgetLastOutput()
        try await base.loadModel(at: modelPath, computeUnits: computeUnits, prewarmMode: prewarmMode)
    }

    func unloadModel() {
        forgetLastOutput()
        base.unloadModel()
    }

    func encodeFeatures(_ features: any FeatureExtractorOutputType) async throws -> (any AudioEncoderOutputType)? {
        guard let array = features as? MLMultiArray else {
            return try await base.encodeFeatures(features)
        }
        let key = array.withUnsafeBytes { Data($0) }
        if let output = lock.withLock({ lastFeatures == key ? lastOutput : nil }) {
            return output
        }
        let output = try await base.encodeFeatures(features)
        lock.withLock {
            lastFeatures = output == nil ? nil : key
            lastOutput = output
        }
        return output
    }

    private func forgetLastOutput() {
        lock.withLock {
            lastFeatures = nil
            lastOutput = nil
        }
    }
}

/// Picks the dictionary terms that a transcript made without them comes close to.
///
/// A run of up to two words more than the term has is compared with it by spelling and
/// by a rough sound key, ignoring case, accents, spaces and punctuation. "opp en sense"
/// comes close to "OPNsense", "Veiergard" to "WireGuard". Words are found as the system
/// segments text, so Chinese and Japanese without spaces split into words too.
enum WhisperKitTermSelection {
    /// Terms with at most this many letters and digits need a run that spells them.
    static let shortTermLength = 4
    /// The least similarity, from 0 to 1, of a run to a longer term.
    static let minimumSimilarity = 0.7
    /// How much less a sound-key similarity counts than a spelling one.
    static let soundKeyPenalty = 0.15

    /// The terms to transcribe again with: those some run of words in `transcript` comes
    /// close to, in their order. None when the transcript already writes all of them.
    static func termsToCondition(_ terms: [String], transcript: String) -> [String] {
        let words = wordRanges(in: transcript)
        let wordKeys = words.map { Array(key(String(transcript[$0]))) }.filter { !$0.isEmpty }
        let selected = terms.filter { isClose($0, to: wordKeys) }
        guard selected.contains(where: { !writes($0, in: transcript, words: words) }) else { return [] }
        return selected
    }

    /// Whether `transcript` has `term` as it is spelled, as whole words: "Xcodebuild"
    /// does not write "Xcode".
    static func writes(_ term: String, in transcript: String, words: [Range<String.Index>]) -> Bool {
        guard !term.isEmpty else { return false }
        let wordStarts = Set(words.map(\.lowerBound))
        let wordEnds = Set(words.map(\.upperBound))
        var searchRange = transcript.startIndex..<transcript.endIndex
        while let found = transcript.range(of: term, options: .literal, range: searchRange) {
            let startsWord = found.lowerBound == transcript.startIndex
                || wordStarts.contains(found.lowerBound)
                || !isWordCharacter(transcript[transcript.index(before: found.lowerBound)])
                || !isWordCharacter(transcript[found.lowerBound])
            let endsWord = found.upperBound == transcript.endIndex
                || wordEnds.contains(found.upperBound)
                || !isWordCharacter(transcript[found.upperBound])
                || !isWordCharacter(transcript[transcript.index(before: found.upperBound)])
            if startsWord && endsWord { return true }
            searchRange = transcript.index(after: found.lowerBound)..<transcript.endIndex
        }
        return false
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    static func isClose(_ term: String, to words: [[Character]]) -> Bool {
        let termKey = Array(key(term))
        guard !termKey.isEmpty, !words.isEmpty else { return false }
        let termSoundKey = soundKey(termKey)
        // A short term may come as its letters one by one: "N A S A".
        let longestRunForTerm = termKey.count <= shortTermLength
            ? max(termKey.count, keys(of: term).count + 2)
            : max(1, keys(of: term).count) + 2
        let longestRun = min(words.count, longestRunForTerm)
        for length in 1...longestRun {
            for start in 0...(words.count - length) {
                let run = Array(words[start..<(start + length)].joined())
                if termKey.count <= shortTermLength {
                    if run == termKey { return true }
                    continue
                }
                guard min(run.count, termKey.count) * 3 >= max(run.count, termKey.count) * 2 else { continue }
                if similarity(run, termKey) >= minimumSimilarity { return true }
                let runSoundKey = soundKey(run)
                if min(runSoundKey.count, termSoundKey.count) >= 3,
                   similarity(runSoundKey, termSoundKey) - soundKeyPenalty >= minimumSimilarity {
                    return true
                }
            }
        }
        return false
    }

    /// Lowercase letters and digits without accents.
    static func key(_ text: String) -> String {
        String(
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) }
                .map(Character.init)
        )
    }

    static func keys(of text: String) -> [[Character]] {
        wordRanges(in: text)
            .map { Array(key(String(text[$0]))) }
            .filter { !$0.isEmpty }
    }

    static func wordRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            ranges.append(range)
        }
        return ranges
    }

    /// The consonants after the first letter, with letters that sound alike merged.
    static func soundKey(_ key: [Character]) -> [Character] {
        var result: [Character] = []
        for (index, character) in key.enumerated() {
            var sound = character
            switch character {
            case "w": sound = "v"
            case "c", "q": sound = "k"
            case "z": sound = "s"
            case "p" where index + 1 < key.count && key[index + 1] == "h": sound = "f"
            case "a", "e", "i", "o", "u", "y", "h", "æ", "ø", "œ":
                guard index == 0 else { continue }
            default: break
            }
            if result.last != sound { result.append(sound) }
        }
        return result
    }

    static func similarity(_ lhs: [Character], _ rhs: [Character]) -> Double {
        let longer = max(lhs.count, rhs.count)
        guard longer > 0 else { return 1 }
        return 1 - Double(editDistance(lhs, rhs)) / Double(longer)
    }

    private static func editDistance(_ lhs: [Character], _ rhs: [Character]) -> Int {
        guard !lhs.isEmpty else { return rhs.count }
        guard !rhs.isEmpty else { return lhs.count }
        var previous = Array(0...rhs.count)
        var current = [Int](repeating: 0, count: rhs.count + 1)
        for i in 1...lhs.count {
            current[0] = i
            for j in 1...rhs.count {
                current[j] = min(
                    previous[j] + 1,
                    current[j - 1] + 1,
                    previous[j - 1] + (lhs[i - 1] == rhs[j - 1] ? 0 : 1)
                )
            }
            swap(&previous, &current)
        }
        return previous[rhs.count]
    }
}

// MARK: - Model Types

struct WhisperModelDef: Identifiable {
    let id: String
    let displayName: String
    let sizeDescription: String
    let ramRequirement: String
    /// Set for a model the user imported; nil for the models downloaded from argmaxinc.
    var importedModel: WhisperKitImportedModel? = nil

    /// The Hub repository of the tokenizer WhisperKit loads for this model. WhisperKit picks it
    /// from the model's vocabulary size, which every large-v3 derivative shares with large-v3.
    var tokenizerRepository: String {
        if let importedModel { return importedModel.tokenizerRepository ?? "openai/whisper-large-v3" }
        return id.contains("large-v3")
            ? "openai/whisper-large-v3"
            : id.replacingOccurrences(of: "openai_", with: "openai/")
    }

    var isEnglishOnly: Bool { WhisperKitPlugin.isEnglishOnly(id) }

    /// What the host lists for the model: it appends "<count> languages" when the count is above
    /// zero, so an English-only model says so itself instead.
    var languageCount: Int { isEnglishOnly ? 0 : 99 }
    var listDescription: String {
        guard isEnglishOnly else { return sizeDescription }
        return sizeDescription + " - " + String(localized: "English only", bundle: Bundle(for: WhisperKitPlugin.self))
    }

    var isRecommended: Bool {
        guard importedModel == nil else { return false }
        let ram = ProcessInfo.processInfo.physicalMemory
        let gb = ram / (1024 * 1024 * 1024)

        switch displayName {
        case "Tiny", "Base":
            return gb < 8
        case "Small", "Medium", "Large v3 Turbo":
            return gb >= 8 && gb <= 16
        case "Large v3":
            return gb > 16
        default:
            return false
        }
    }
}

extension WhisperModelDef {
    init(imported model: WhisperKitImportedModel) {
        self.init(
            id: model.id,
            displayName: model.displayName,
            sizeDescription: model.sizeDescription,
            ramRequirement: "",
            importedModel: model
        )
    }
}

enum WhisperModelState: Equatable {
    case notLoaded
    case downloading
    case loading(phase: String)
    case ready(String)
    case error(String)

    static func == (lhs: WhisperModelState, rhs: WhisperModelState) -> Bool {
        switch (lhs, rhs) {
        case (.notLoaded, .notLoaded): true
        case (.downloading, .downloading): true
        case let (.loading(a), .loading(b)): a == b
        case let (.ready(a), .ready(b)): a == b
        case let (.error(a), .error(b)): a == b
        default: false
        }
    }
}

struct WhisperKitSettingsPollState: Equatable {
    var modelState: WhisperModelState
    var downloadProgress: Double
    var activeModelId: String?
    var downloadedModelIds: Set<String>
    var isPolling: Bool

    var isBusy: Bool {
        switch modelState {
        case .downloading, .loading:
            return true
        case .notLoaded, .ready, .error:
            return false
        }
    }

    func applyingPolledPluginState(
        _ pluginState: WhisperModelState,
        downloadProgress: Double,
        selectedModelId: String?,
        downloadedModelIds: Set<String>
    ) -> WhisperKitSettingsPollState {
        var updated = self
        updated.modelState = pluginState
        updated.downloadProgress = downloadProgress
        updated.downloadedModelIds = downloadedModelIds

        switch pluginState {
        case .ready(let loadedModelId):
            updated.activeModelId = selectedModelId ?? loadedModelId
            updated.isPolling = false
        case .downloading, .loading:
            updated.activeModelId = selectedModelId ?? updated.activeModelId
            updated.isPolling = true
        case .notLoaded, .error:
            updated.activeModelId = selectedModelId
            updated.isPolling = false
        }

        return updated
    }
}

// MARK: - Settings View

private struct WhisperKitSettingsView: View {
    let plugin: WhisperKitPlugin
    private let bundle = Bundle(for: WhisperKitPlugin.self)
    @State private var modelState: WhisperModelState = .notLoaded
    @State private var downloadProgress: Double = 0
    @State private var activeModelId: String?
    @State private var downloadedModelIds: Set<String> = []
    @State private var isPolling = false
    @State private var onDemandModelId: String?
    @State private var hfTokenInput = ""
    @State private var showHfToken = false
    @State private var isValidatingToken = false
    @State private var tokenValidationResult: Bool?

    private let pollTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private var trimmedHfTokenInput: String {
        hfTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var storedHfToken: String {
        plugin._hfToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var hasStoredHfToken: Bool {
        !storedHfToken.isEmpty
    }

    private var normalizedPluginModelState: WhisperModelState {
        switch plugin.settingsModelState {
        case .downloading, .loading, .error:
            return plugin.settingsModelState
        case .ready:
            return (plugin.whisperKit != nil && plugin.loadedModelId != nil) ? plugin.settingsModelState : .notLoaded
        case .notLoaded:
            return .notLoaded
        }
    }

    private var persistedLoadedModelId: String? {
        plugin.host?.userDefault(forKey: "loadedModel") as? String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("WhisperKit", bundle: bundle)
                .font(.headline)

            Text("Local speech-to-text using OpenAI Whisper via CoreML. 99+ languages, streaming, translation to English.", bundle: bundle)
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("HuggingFace Token", bundle: bundle)
                    .font(.subheadline)
                    .fontWeight(.medium)

                Text("Optional. Increases download rate limits. Free at [huggingface.co/settings/tokens](https://app.typewhisper.com/go/api-key/whisperkit)", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    if showHfToken {
                        TextField("hf_...", text: $hfTokenInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("Hugging Face token", bundle: bundle))
                    } else {
                        SecureField("hf_...", text: $hfTokenInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("Hugging Face token", bundle: bundle))
                    }

                    Button {
                        showHfToken.toggle()
                    } label: {
                        Image(systemName: showHfToken ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(showHfToken ? Text("Hide Hugging Face token", bundle: bundle) : Text("Show Hugging Face token", bundle: bundle))

                    if hasStoredHfToken {
                        Button(String(localized: "Remove", bundle: bundle)) {
                            hfTokenInput = ""
                            tokenValidationResult = nil
                            isValidatingToken = false
                            plugin.clearHuggingFaceToken()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(Text("Remove Hugging Face token", bundle: bundle))
                    }

                    Button(String(localized: "Save", bundle: bundle)) {
                        validateAndSaveHuggingFaceToken()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(trimmedHfTokenInput.isEmpty || isValidatingToken)
                    .accessibilityLabel(Text("Save Hugging Face token", bundle: bundle))
                }

                if isValidatingToken {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text("Validating token...", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let tokenValidationResult {
                    HStack(spacing: 4) {
                        Image(systemName: tokenValidationResult ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(tokenValidationResult ? .green : .red)
                            .accessibilityHidden(true)
                        Text(
                            tokenValidationResult
                                ? String(localized: "Valid HuggingFace Token", bundle: bundle)
                                : String(localized: "Invalid HuggingFace Token", bundle: bundle)
                        )
                        .font(.caption)
                        .foregroundStyle(tokenValidationResult ? .green : .red)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Models", bundle: bundle)
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Spacer()
                    PluginModelImportButton(importer: plugin, bundle: bundle)
                }

                ForEach(plugin.modelDefinitions) { modelDef in
                    modelRow(modelDef)
                }
            }

            if case .error(let message) = modelState {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(Text("Error", bundle: bundle))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding()
        .onAppear {
            modelState = normalizedPluginModelState
            downloadProgress = plugin.downloadProgress
            activeModelId = plugin._selectedModelId
            if let token = plugin._hfToken, !token.isEmpty {
                hfTokenInput = token
            }
            isPolling = WhisperKitSettingsPollState(
                modelState: normalizedPluginModelState,
                downloadProgress: plugin.downloadProgress,
                activeModelId: plugin._selectedModelId,
                downloadedModelIds: Set(plugin.downloadedModels.map(\.id)),
                isPolling: false
            ).isBusy
            downloadedModelIds = Set(plugin.downloadedModels.map(\.id))

            if plugin.whisperKit == nil,
               plugin.loadedModelId == nil,
               plugin.modelState == .notLoaded,
               plugin.shouldRestoreLoadedModelsPassively,
               let persistedLoadedModelId,
               !persistedLoadedModelId.isEmpty {
                activeModelId = persistedLoadedModelId
                modelState = .loading(phase: "loading")
                isPolling = true
                Task {
                    await plugin.restoreLoadedModel(allowDownloads: false, passively: true)
                    syncViewStateFromPlugin()
                }
            }
        }
        .onReceive(pollTimer) { _ in
            onDemandModelId = plugin.host?.modelIdLoadedOnDemand
            let updatedState = WhisperKitSettingsPollState(
                modelState: modelState,
                downloadProgress: downloadProgress,
                activeModelId: activeModelId,
                downloadedModelIds: downloadedModelIds,
                isPolling: isPolling
            ).applyingPolledPluginState(
                normalizedPluginModelState,
                downloadProgress: plugin.downloadProgress,
                selectedModelId: plugin._selectedModelId,
                downloadedModelIds: Set(plugin.downloadedModels.map(\.id))
            )

            modelState = updatedState.modelState
            downloadProgress = updatedState.downloadProgress
            activeModelId = updatedState.activeModelId
            downloadedModelIds = updatedState.downloadedModelIds
            isPolling = updatedState.isPolling
        }
        .onChange(of: hfTokenInput) { _, newValue in
            let trimmedValue = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedValue != storedHfToken {
                tokenValidationResult = nil
            }
        }
    }

    @ViewBuilder
    private func modelRow(_ modelDef: WhisperModelDef) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(modelDef.displayName)
                        .font(.body)
                    if modelDef.isRecommended {
                        Text("Recommended", bundle: bundle)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.blue.opacity(0.15), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                    if modelDef.isEnglishOnly {
                        Text("English only", bundle: bundle)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.secondary.opacity(0.15), in: Capsule())
                            .foregroundStyle(.secondary)
                    }
                }
                if let importedModel = modelDef.importedModel {
                    Text("\(modelDef.sizeDescription) - Imported from \(importedModel.origin)", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(importedModel.origin)
                } else {
                    Text("\(modelDef.sizeDescription) - RAM: \(modelDef.ramRequirement)", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            modelStatusView(modelDef)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func modelStatusView(_ modelDef: WhisperModelDef) -> some View {
        let isDownloaded = downloadedModelIds.contains(modelDef.id)
        let viewState = WhisperKitSettingsPollState(
            modelState: modelState,
            downloadProgress: downloadProgress,
            activeModelId: activeModelId,
            downloadedModelIds: downloadedModelIds,
            isPolling: isPolling
        )

        if case .ready(let loadedId) = modelState, loadedId == modelDef.id {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel(Text("Loaded", bundle: bundle))
                Button(String(localized: "Unload", bundle: bundle)) {
                    plugin.unloadModel()
                    syncViewStateFromPlugin()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Unload \(modelDef.displayName)", bundle: bundle))

                Button(String(localized: "Remove", bundle: bundle), role: .destructive) {
                    removeDownloadedModel(modelDef)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Remove \(modelDef.displayName)", bundle: bundle))
            }
        } else if case .downloading = modelState, activeModelId == modelDef.id {
            HStack(spacing: 8) {
                ProgressView(value: downloadProgress)
                    .frame(width: 80)
                    .accessibilityLabel(Text("Downloading \(modelDef.displayName)", bundle: bundle))
                Text("\(Int(downloadProgress * 100))%")
                    .font(.caption)
                    .monospacedDigit()
                    .accessibilityHidden(true)
            }
        } else if case .loading(let phase) = modelState, activeModelId == modelDef.id {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
                Text(phaseText(phase))
                    .font(.caption)
                Button(String(localized: "Cancel", bundle: bundle)) {
                    plugin.unloadModel(clearPersistence: false)
                    syncViewStateFromPlugin()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Cancel loading \(modelDef.displayName)", bundle: bundle))
            }
        } else {
            HStack(spacing: 8) {
                if isDownloaded, modelDef.id == onDemandModelId, modelState == .notLoaded {
                    PluginModelLoadsOnDemandStatus(bundle: bundle)
                } else if isDownloaded || modelDef.importedModel == nil {
                    // An import with missing files cannot be downloaded again, only removed.
                    Button(
                        isDownloaded
                            ? String(localized: "Load", bundle: bundle)
                            : String(localized: "Download & Load", bundle: bundle)
                    ) {
                        activeModelId = modelDef.id
                        modelState = .downloading
                        downloadProgress = 0.05
                        isPolling = true
                        Task {
                            await plugin.loadModel(modelDef)
                            isPolling = false
                            modelState = plugin.modelState
                            downloadProgress = plugin.downloadProgress
                            activeModelId = plugin._selectedModelId
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(viewState.isBusy)
                    .accessibilityLabel(
                        isDownloaded
                            ? Text("Load \(modelDef.displayName)", bundle: bundle)
                            : Text("Download and load \(modelDef.displayName)", bundle: bundle)
                    )
                }

                if isDownloaded || modelDef.importedModel != nil {
                    Button(String(localized: "Remove", bundle: bundle), role: .destructive) {
                        removeDownloadedModel(modelDef)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewState.isBusy)
                    .accessibilityLabel(Text("Remove \(modelDef.displayName)", bundle: bundle))
                }
            }
        }
    }

    private func syncViewStateFromPlugin() {
        modelState = normalizedPluginModelState
        downloadProgress = plugin.downloadProgress
        activeModelId = plugin._selectedModelId
        downloadedModelIds = Set(plugin.downloadedModels.map(\.id))
        onDemandModelId = plugin.host?.modelIdLoadedOnDemand
        isPolling = false
    }

    private func removeDownloadedModel(_ modelDef: WhisperModelDef) {
        Task {
            try? await plugin.deleteDownloadedModel(modelDef.id)
            syncViewStateFromPlugin()
        }
    }

    private func phaseText(_ phase: String) -> String {
        switch phase {
        case "compiling", "prewarming":
            String(localized: "Optimizing for Neural Engine...", bundle: bundle)
        case "slow":
            String(localized: "Still optimizing for Neural Engine...", bundle: bundle)
        case "loading":
            String(localized: "Loading model...", bundle: bundle)
        default:
            String(localized: "Loading...", bundle: bundle)
        }
    }

    private func validateAndSaveHuggingFaceToken() {
        let trimmedToken = trimmedHfTokenInput
        guard !trimmedToken.isEmpty else { return }

        isValidatingToken = true
        tokenValidationResult = nil

        Task {
            let isValid = await plugin.validateHuggingFaceToken(trimmedToken)
            await MainActor.run {
                isValidatingToken = false
                tokenValidationResult = isValid
                if isValid {
                    plugin.setHuggingFaceToken(trimmedToken)
                    hfTokenInput = trimmedToken
                }
            }
        }
    }
}
