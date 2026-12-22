import AppKit
import Combine
import Foundation
import CoreML
import OSLog
import os
import SwiftUI
import FluidAudio
import NaturalLanguage
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

actor AsyncTranscriptionGate {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Callers queued behind the current holder.
    var waitingCount: Int { waiters.count }

    func withLock<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async {
        guard isLocked else {
            isLocked = true
            return
        }

        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        guard !waiters.isEmpty else {
            isLocked = false
            return
        }

        let next = waiters.removeFirst()
        next.resume()
    }
}

/// Publishes preparation synchronously, joins repeated requests, and prevents an
/// old model's completion from clearing a newer model's preparation activity.
final class ParakeetModelPrewarm: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: (id: UUID, task: Task<Void, Never>)?

    var isRunning: Bool { lock.withLock { pending != nil } }
    var task: Task<Void, Never>? { lock.withLock { pending?.task } }

    func start(_ operation: @Sendable @escaping () async throws -> Void) {
        lock.withLock {
            guard pending == nil else { return }
            let id = UUID()
            let task = Task { [weak self] in
                defer { self?.finish(id) }
                do {
                    try Task.checkCancellation()
                    try await operation()
                } catch {
                    // Preparation is best-effort. A real transcription retries
                    // inference and reports its own error if it still fails.
                }
            }
            pending = (id, task)
        }
    }

    func wait() async {
        await task?.value
    }

    func cancel() {
        let task = lock.withLock {
            let task = pending?.task
            pending = nil
            return task
        }
        task?.cancel()
    }

    private func finish(_ id: UUID) {
        lock.withLock {
            if pending?.id == id { pending = nil }
        }
    }
}

// MARK: - Plugin Entry Point

// Parakeet keeps the host's default transcript preview policy (allowed) instead of declaring it:
// a host reads a declared policy for a model override by selecting that model, which reloads
// Parakeet models.
@objc(ParakeetPlugin)
final class ParakeetPlugin: NSObject, DictionaryTermHintSourceProgressTranscriptionEnginePlugin, DictionaryTermsSettingEnabling, DictionaryTermsBudgetProviding, LiveTranscriptionCapablePlugin, LiveTranscriptionModelSupportProviding, LiveTranscriptionProgressModeProviding, PluginSettingsActivityReporting, PassiveModelRestoreProviding, TransientModelSelectionProviding, PluginCustomModelImportInspecting, @unchecked Sendable {
    static let pluginId = "com.typewhisper.parakeet"
    static let pluginName = "Parakeet"
    static let vocabularyAssetFileName = "parakeet_vocab.json"
    private static let logger = Logger(subsystem: "com.typewhisper.plugin.parakeet", category: "Transcription")
    private static let shortClipConfidenceThreshold: Float = 0.55
    private static let shortClipConfidenceGateDuration: TimeInterval = 1.0
    private static let fluidAudioProgressMinimumSampleCount = 240_000
    // Share the configuration so warmup scales with the actual worker pool.
    private static let asrConfiguration = ASRConfig(melChunkContext: true)
    typealias VocabularyAssetFetcher = @Sendable (_ url: URL, _ description: String) async throws -> Data

    fileprivate var host: HostServices?
    fileprivate var asrManager: AsrManager?
    fileprivate var loadedAsrModels: AsrModels?
    /// Opens decode streams on the loaded Nemotron model; nil while a Parakeet TDT model, or none, is loaded.
    fileprivate var nemotronStreams: ParakeetNemotronStreamFactory?
    fileprivate(set) var loadedModelId: String?
    fileprivate var _selectedModelId: String?
    var modelState: ParakeetModelState = .notLoaded
    fileprivate var downloadProgress: Double = 0
    fileprivate var selectedVersion: ParakeetVersion = .ultra
    fileprivate var _hfToken: String?
    var restoresModelOnActivate = true

    // Vocabulary Boosting
    var ctcModels: CtcModels? {
        didSet { ctcPrewarmInference = ctcModels.map(Self.makeCtcPrewarmInference) }
    }
    /// Captures only the loaded CTC models, independently of dictionary terms.
    var ctcPrewarmInference: (@Sendable ([Float]) async throws -> Void)?
    var ctcTokenizer: CtcTokenizer?
    fileprivate var ctcSpotter: CtcKeywordSpotter?
    fileprivate var customVocabulary: CustomVocabularyContext?
    fileprivate var vocabularyRescorer: VocabularyRescorer?
    fileprivate var vocabSizeConfig: ContextBiasingConstants.VocabSizeConfig?
    fileprivate var vocabularyBoostingEnabled: Bool = false
    private let transcriptionGate = AsyncTranscriptionGate()
    private let modelPrewarm = ParakeetModelPrewarm()
    /// Replaces only inference, preserving preparation, serialization and result handling.
    var asrTranscriptionOverrideForTests: (@Sendable ([Float]) async throws -> ASRResult)?
    /// Serializes every CTC model download, so file-only and in-memory downloads
    /// never overlap or overwrite each other's state.
    let ctcDownloadGate = AsyncTranscriptionGate()
    var ctcModelState: CtcModelState = .notDownloaded
    /// Test hook replacing the CTC download I/O while keeping `ctcDownloadGate`.
    /// Receives whether the model would also be loaded into memory.
    var ctcModelDownloadOverrideForTests: (@Sendable (_ loadIntoMemory: Bool) async -> Void)?
    /// Test hook replacing the Parakeet model download and Core ML load while
    /// keeping `modelLoadGate` and the state updates around them.
    var asrModelLoadOverrideForTests: (@Sendable (_ version: ParakeetVersion) async throws -> Void)?
    /// Test hook: the decode streams a Nemotron load installs while `asrModelLoadOverrideForTests` replaces the load.
    var nemotronStreamFactoryForTests: ParakeetNemotronStreamFactory?
    var lastConfiguredPrompt: String?
    var lastBoostingTermCount: Int = 0

    private let passiveRestoreController = PluginPassiveModelRestoreController()
    private let modelLoadGate = PluginLocalInferenceGate()
    /// A model the host uses in place of the user's selection, which is never saved.
    /// `_selectedModelId` and `selectedVersion` follow it while it lasts.
    let transientSelection = PluginTransientModelSelection()
    private var versionBeforeTransientSelection: ParakeetVersion?
    /// The newest explicit model request: a selection, a restore of a model or a load from the
    /// settings. A load for an older request, or a passive load while this one is pending, of
    /// another model is dropped when it finishes: the host would otherwise see that model as
    /// ready, with the newer selection, and fail the request it waits for.
    private var latestModelRequest: (id: Int, modelId: String, isPending: Bool)?
    private var modelRequestCount = 0
    /// Changes with every explicit model request, transient selection and explicit unload. An
    /// import compares it to decide whether it may still select and load the imported model.
    private(set) var modelChoiceGeneration = 0

    func requestPassiveModelRestore() {
        passiveRestoreController.request { [weak self] in
            guard let self, self.restoresModelOnActivate else { return }
            await self.restoreLoadedModel(allowDownloads: false, passively: true)
        }
    }

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        if let store = customModelStore {
            Task.detached(priority: .utility) { try? store.recoverAbandonedImports() }
        }
        _selectedModelId = host.userDefault(forKey: "selectedModel") as? String
        _hfToken = PluginHuggingFaceTokenHelper.loadToken(from: host)
        vocabularyBoostingEnabled = host.userDefault(forKey: "vocabularyBoostingEnabled") as? Bool ?? false
        if let versionString = host.userDefault(forKey: "selectedVersion") as? String,
           let version = ParakeetVersion(rawValue: versionString) {
            selectedVersion = version
        }
        if let selectedModelId = _selectedModelId,
           let version = self.version(forModelId: selectedModelId) {
            selectedVersion = version
        } else if let persistedLoadedModel = host.userDefault(forKey: "loadedModel") as? String,
                  !persistedLoadedModel.isEmpty {
            _selectedModelId = persistedLoadedModel
            host.setUserDefault(persistedLoadedModel, forKey: "selectedModel")
            if let version = self.version(forModelId: persistedLoadedModel) {
                selectedVersion = version
            }
        }
        if restoresModelOnActivate, host.shouldRestoreLoadedModelsPassively {
            requestPassiveModelRestore()
        }
    }

    func deactivate() {
        modelChoiceGeneration += 1
        transientSelection.end()
        versionBeforeTransientSelection = nil
        latestModelRequest = nil
        passiveRestoreController.cancel()
        modelPrewarm.cancel()
        clearVocabularyBoostingState(resetModelState: true)
        asrManager = nil
        loadedAsrModels = nil
        nemotronStreams = nil
        loadedModelId = nil
        _selectedModelId = nil
        modelState = .notLoaded
        _hfToken = nil
        host = nil
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "parakeet" }
    var providerDisplayName: String { "Parakeet" }

    var isConfigured: Bool {
        (asrManager != nil || nemotronStreams != nil) && loadedModelId != nil
    }

    var canDismissSettingsAfterSetup: Bool {
        if case .ready = modelState {
            return true
        }
        return false
    }

    var transcriptionModels: [PluginModelInfo] {
        availableVersions.map { version in
            let def = version.modelDef
            return PluginModelInfo(
                id: def.id,
                displayName: def.displayName,
                sizeDescription: def.sizeDescription,
                languageCount: version.languageCount
            )
        }
    }

    var selectedModelId: String? { transientSelection.modelId ?? _selectedModelId }
    var supportsStreaming: Bool { true }

    // MARK: - Live Transcription

    /// Only Nemotron streams. The Parakeet TDT models transcribe in batches, so the host
    /// previews them by transcribing the growing recording and transcribes it again at the end.
    func supportsLiveTranscriptionSession(forModelId modelId: String?) -> Bool {
        guard let modelId else { return selectedVersion.streamsLive }
        return self.version(forModelId: modelId)?.streamsLive ?? false
    }

    /// Nemotron reports the transcript of all audio so far, not a recent window.
    var liveTranscriptionProgressMode: LiveTranscriptionProgressMode { .completeSnapshot }

    /// Nemotron ignores the prompt: it takes no dictionary terms (see `dictionaryTermsSupport`).
    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        if translate {
            throw PluginTranscriptionError.apiError("Parakeet does not support translation")
        }
        guard let nemotronStreams, isConfigured else {
            throw PluginTranscriptionError.notConfigured
        }
        let relay = ParakeetNemotronProgressRelay(onProgress)
        let stream = try await nemotronStreams.open(
            Self.nemotronLanguagePrompt(for: language),
            { relay.forward($0) }
        )
        return ParakeetNemotronLiveSession(stream: stream, relay: relay)
    }

    func selectModel(_ modelId: String) {
        guard let version = self.version(forModelId: modelId) else { return }
        if transientSelection.modelId != nil {
            saveUserSelection(version)
            return
        }
        let revision = transientSelection.revision
        _selectedModelId = modelId
        host?.setUserDefault(modelId, forKey: "selectedModel")
        if version == selectedVersion && loadedModelId == modelId { return }
        // Unload at once: while the previous model stayed loaded, the host saw the new
        // selection as configured, transcribed without waiting for the load and failed
        // once the previous model was gone.
        if loadedModelId != nil, loadedModelId != modelId {
            unloadModel(clearPersistence: false)
        }
        selectedVersion = version
        host?.setUserDefault(version.rawValue, forKey: "selectedVersion")
        let request = beginModelRequest(modelId)
        Task {
            // A transient selection that began meanwhile keeps its model in use.
            guard transientSelection.revision == revision else {
                endModelRequest(request)
                saveUserSelection(version)
                return
            }
            await loadModel(version: version, requestedAt: revision, request: request)
        }
    }

    // MARK: - Transient Model Selection

    var transientModelId: String? { transientSelection.modelId }

    func beginTransientModelSelection(_ modelId: String) {
        guard host != nil, let version = self.version(forModelId: modelId) else { return }
        modelChoiceGeneration += 1
        let wasTransient = transientSelection.modelId != nil
        guard transientSelection.begin(version.modelDef.id) else { return }
        if !wasTransient {
            versionBeforeTransientSelection = selectedVersion
        }
        _selectedModelId = version.modelDef.id
        selectedVersion = version
        if loadedModelId != nil, loadedModelId != version.modelDef.id {
            unloadModel(clearPersistence: false)
        } else {
            host?.notifyCapabilitiesChanged()
        }
        requestPassiveRestoreOfSelection()
    }

    func endTransientModelSelection() {
        guard let host, transientSelection.end() != nil else { return }
        _selectedModelId = host.userDefault(forKey: "selectedModel") as? String
        selectedVersion = _selectedModelId.flatMap(self.version(forModelId:))
            ?? (host.userDefault(forKey: "selectedVersion") as? String).flatMap(ParakeetVersion.init(rawValue:))
            ?? versionBeforeTransientSelection
            ?? selectedVersion
        versionBeforeTransientSelection = nil
        // Only the model the user loaded last stays loaded, as after a relaunch.
        if loadedModelId != nil, loadedModelId != host.userDefault(forKey: "loadedModel") as? String {
            unloadModel(clearPersistence: false)
        } else {
            host.notifyCapabilitiesChanged()
        }
        requestPassiveRestoreOfSelection()
    }

    /// Saves a model the user chose while a transient model is in use; it applies once that ends.
    private func saveUserSelection(_ version: ParakeetVersion) {
        host?.setUserDefault(version.modelDef.id, forKey: "selectedModel")
        host?.setUserDefault(version.rawValue, forKey: "selectedVersion")
    }

    /// Loads the model now in use from installed files, if the host keeps models loaded.
    private func requestPassiveRestoreOfSelection() {
        guard host?.shouldRestoreLoadedModelsPassively == true else { return }
        requestPassiveModelRestore()
    }

    var supportsTranslation: Bool { false }
    /// The Parakeet TDT models use dictionary terms through Vocabulary Boosting and its CTC
    /// model. Nemotron takes none: FluidAudio's decode-time biasing changed unrelated words
    /// when tested with an ordinary dictionary.
    var dictionaryTermsSupport: DictionaryTermsSupport {
        guard selectedVersion.supportsVocabularyBoosting else { return .unsupported }
        return vocabularyBoostingEnabled ? .supported : .requiresPluginSetting
    }

    /// The most terms Vocabulary Boosting checks; each term adds work to every dictation.
    static let maximumVocabularyTermCount = 256

    /// As many terms as Vocabulary Boosting checks; without a budget the host would cut the
    /// dictionary at 600 characters, about 40 to 60 terms.
    var dictionaryTermsBudget: DictionaryTermsBudget {
        DictionaryTermsBudget(maxTerms: Self.maximumVocabularyTermCount)
    }

    var dictionaryTermsSettingSummary: String {
        String(
            localized: "Parakeet recognizes your terms better with Vocabulary Boosting (about 100 MB download).",
            bundle: Bundle(for: ParakeetPlugin.self)
        )
    }

    /// Turns on Vocabulary Boosting and fetches its CTC model, so the first dictation
    /// after enabling does not wait for the download.
    func enableDictionaryTermsSetting() async throws {
        setBoostingEnabled(true)
        try await prepareVocabularyBoostingModel()
        host?.notifyCapabilitiesChanged()
    }

    var supportedLanguages: [String] {
        selectedVersion.supportedLanguages
    }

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
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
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
        // Join the synchronously published task before acquiring the gate: the
        // warmup task may not have been scheduled yet when recording stops.
        await modelPrewarm.wait()
        return try await transcriptionGate.withLock {
            try await transcribeSerially(
                audio: audio,
                language: language,
                translate: translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                onProgress: onProgress,
                onSourceProgress: onSourceProgress
            )
        }
    }

    private func transcribeSerially(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        if let nemotronStreams, loadedModelId != nil {
            if translate {
                throw PluginTranscriptionError.apiError("Parakeet does not support translation")
            }
            return try await transcribeWithNemotron(
                audio: audio,
                streams: nemotronStreams,
                language: language,
                onProgress: onProgress,
                onSourceProgress: onSourceProgress
            )
        }
        guard let asrManager else {
            throw PluginTranscriptionError.notConfigured
        }

        if translate {
            throw PluginTranscriptionError.apiError("Parakeet does not support translation")
        }

        if vocabularyBoostingEnabled {
            await configureBoostingIfNeeded(prompt: prompt, dictionaryTermHints: dictionaryTermHints)
        }

        let normalizedSamples = PluginAudioUtils.paddedSamples(
            audio.samples,
            minimumDuration: 1.0,
            sampleRate: 16_000
        )
        let loadedVersion = loadedModelId.flatMap(self.version(forModelId:)) ?? selectedVersion
        let fluidLanguage = loadedVersion.acceptsLanguageHint ? Self.fluidAudioLanguage(for: language) : nil
        let progressTask: Task<Void, Never>? = if Self.shouldObserveSourceProgress(sampleCount: normalizedSamples.count) {
            Task { [asrManager, duration = audio.duration, onSourceProgress] in
                let stream = await asrManager.transcriptionProgressStream
                do {
                    for try await fraction in stream {
                        guard !Task.isCancelled else { break }
                        guard let progress = Self.sourceProgress(fromFraction: fraction, totalDuration: duration) else {
                            continue
                        }
                        if !onSourceProgress(progress) {
                            break
                        }
                    }
                } catch {
                    // The transcription task reports the underlying error; progress is best-effort.
                }
            }
        } else {
            nil
        }
        defer { progressTask?.cancel() }

        let keywordSpotting = startKeywordSpotting(in: normalizedSamples)
        defer { keywordSpotting?.task.cancel() }
        let result = try await runInference(
            normalizedSamples,
            manager: asrManager,
            language: fluidLanguage
        )
        let finalResult = await applyVocabularyRescoringIfNeeded(
            to: result,
            keywordSpotting: keywordSpotting,
            language: language
        )
        let text = Self.removingUnknownTokens(from: finalResult.text)
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if audio.duration < Self.shortClipConfidenceGateDuration {
            Self.logger.info(
                "Short clip transcription: rawDuration=\(String(format: "%.3f", audio.duration), privacy: .public)s, confidence=\(String(format: "%.3f", finalResult.confidence), privacy: .public), textLength=\(trimmedText.count, privacy: .public)"
            )
        }

        guard PluginAudioUtils.shouldAcceptShortClipTranscription(
            audioDuration: audio.duration,
            confidence: finalResult.confidence,
            minimumDuration: Self.shortClipConfidenceGateDuration,
            minimumConfidence: Self.shortClipConfidenceThreshold
        ) else {
            Self.logger.info(
                "Discarding low-confidence short clip: rawDuration=\(String(format: "%.3f", audio.duration), privacy: .public)s, confidence=\(String(format: "%.3f", finalResult.confidence), privacy: .public)"
            )
            return PluginTranscriptionResult(text: "", detectedLanguage: nil, segments: [])
        }

        let segments: [PluginTranscriptionSegment]
        if let tokenTimings = finalResult.tokenTimings, !tokenTimings.isEmpty {
            let words = Self.groupTokensIntoWords(tokenTimings)
            segments = Self.groupWordsIntoSegments(words)
            PluginWordTimings.report(words)
        } else {
            segments = []
        }

        _ = onProgress(trimmedText)
        return PluginTranscriptionResult(text: trimmedText, detectedLanguage: nil, segments: segments)
    }

    /// Feeds the recording through a fresh Nemotron stream, in blocks so a long file
    /// reports its progress and stops soon after cancellation. FluidAudio reports no token
    /// confidence for Nemotron, so the short-clip confidence gate does not apply.
    ///
    /// The stream drops the first word and the last syllables of a tightly cut clip, so the
    /// recording is surrounded by `nemotronBatchPaddingSamples` of silence on each side. Word
    /// timings are moved back to the recording. Live sessions get no padding.
    private func transcribeWithNemotron(
        audio: AudioData,
        streams: ParakeetNemotronStreamFactory,
        language: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let stream = try await streams.open(Self.nemotronLanguagePrompt(for: language), { _ in })
        let samples = audio.samples
        let totalDuration = Double(samples.count) / 16_000
        var reportsSourceProgress = Self.shouldObserveSourceProgress(sampleCount: samples.count)
        let silence = [Float](repeating: 0, count: Self.nemotronBatchPaddingSamples)
        try await stream.process(silence)
        var offset = 0
        while offset < samples.count {
            try Task.checkCancellation()
            let end = min(offset + Self.nemotronBlockSampleCount, samples.count)
            try await stream.process(Array(samples[offset..<end]))
            offset = end
            if reportsSourceProgress,
               let progress = Self.sourceProgress(
                   fromFraction: Double(offset) / Double(samples.count),
                   totalDuration: totalDuration
               ) {
                reportsSourceProgress = onSourceProgress(progress)
            }
        }
        try Task.checkCancellation()
        try await stream.process(silence)
        try Task.checkCancellation()
        let result = Self.nemotronResult(
            from: try await stream.finish(),
            leadingPadding: Double(Self.nemotronBatchPaddingSamples) / 16_000,
            duration: totalDuration
        )
        _ = onProgress(result.text)
        return result
    }

    /// 10 seconds of 16 kHz audio per Nemotron call during batch transcription.
    private static let nemotronBlockSampleCount = 160_000

    /// One second of 16 kHz silence before and after a batch transcription. In the ASR
    /// benchmark it brought back the words at the edges of tightly cut clips and lowered
    /// the word error rate from 19.0 to 17.6 % in English and from 29.6 to 26.9 % in German.
    static let nemotronBatchPaddingSamples = 16_000

    /// Builds the transcription result of a finished Nemotron stream and reports its word timings.
    /// With `leadingPadding`, the stream decoded that much silence before the recording; word
    /// timings move back by it and stay within the recording's `duration`.
    static func nemotronResult(
        from output: ParakeetNemotronStreamOutput,
        leadingPadding: TimeInterval = 0,
        duration: TimeInterval? = nil
    ) -> PluginTranscriptionResult {
        let text = removingUnknownTokens(from: output.text).trimmingCharacters(in: .whitespacesAndNewlines)
        var words = groupTokensIntoWords(output.tokenTimings)
        if leadingPadding > 0 || duration != nil {
            let upperBound = duration ?? .infinity
            func shifted(_ time: Double) -> Double { min(max(time - leadingPadding, 0), upperBound) }
            words = words.map { PluginWordTiming(text: $0.text, start: shifted($0.start), end: shifted($0.end)) }
        }
        if !words.isEmpty {
            PluginWordTimings.report(words)
        }
        return PluginTranscriptionResult(
            text: text,
            detectedLanguage: output.detectedLanguage.flatMap(nemotronLanguageCode(forTag:)),
            segments: groupWordsIntoSegments(words)
        )
    }

    /// Parakeet's vocabulary has no token for a few characters: "&", brackets, dashes, typographic
    /// quotes and apostrophes, and the Greek final sigma "ς". v3 leaves them out, but Ultra and
    /// Fluid Speech Pro learned to write them and emit "<unk>" in their place. The context tells
    /// which character it stands for most of the time:
    /// - between capitals "&" (M&A, P&L, R&D);
    /// - at the end of a lowercase Greek word "ς" ("τη<unk> εποχή<unk>" is "της εποχής");
    /// - before a capital an opening quote, so a space keeps the words apart ("film<unk>Il mistero");
    /// - between lowercase letters an apostrophe (Maltese "f<unk>żewġ" is "f'żewġ").
    /// Anywhere else it is dropped, so the marker never reaches the user's text. The Windows
    /// sherpa-onnx plugin applies the same rules in `UnknownTokens.cs`.
    static func removingUnknownTokens(from text: String) -> String {
        let marker = "<unk>"
        let text = text.replacingOccurrences(of: keptUnknownToken, with: marker)
        guard text.contains(marker) else { return text }
        var cleaned = text
            .replacingOccurrences(of: "(?<=\\p{Lu})<unk>(?=\\p{Lu})", with: "&", options: .regularExpression)
            // Lowercase Greek and Greek Extended, then the end of the word.
            .replacingOccurrences(of: "(?<=[\\u03AC-\\u03CE\\u1F00-\\u1FFF])<unk>(?![\\p{L}\\p{N}])", with: "ς", options: .regularExpression)
            .replacingOccurrences(of: "(?<=[\\p{L}\\p{N}])<unk>(?=\\p{Lu})", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "(?<=\\p{Ll})<unk>(?=\\p{Ll})", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "(?<=\\w)<unk>(?=\\w)", with: "", options: .regularExpression)
            .replacingOccurrences(of: marker, with: " ")
        cleaned = cleaned
            .replacingOccurrences(of: " {2,}", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " +([,.;:!?)\\]}…])", with: "$1", options: .regularExpression)
        return cleaned.trimmingCharacters(in: .whitespaces)
    }

    /// What the TDT models' unknown token reads as in the vocabulary the plugin hands FluidAudio.
    /// Since 0.18 FluidAudio drops every "<unk>" from the text and the word timings before
    /// returning them, which left the rules of `removingUnknownTokens(from:)` nothing to work on:
    /// Ultra's "M<unk>A" came back as "MA" and v3's "nach <unk> 280 BGB" with two spaces.
    /// FluidAudio keeps a token under any other name, and the cleanup reads this one as "<unk>".
    /// The name keeps the characters of "<unk>", because the decoder also judges tokens by them:
    /// with a language set it only picks tokens in that language's script, and a name such as
    /// "\u{FFFD}" was never picked, so v3 wrote "nach . 280" instead.
    static let keptUnknownToken = "<UNK>"

    /// `models` with the unknown token renamed to `keptUnknownToken`, everything else unchanged.
    static func keepingUnknownTokens(_ models: AsrModels) -> AsrModels {
        guard models.vocabulary.values.contains(ASRConstants.sentencePieceUnknownToken) else { return models }
        return AsrModels(
            encoder: models.encoder,
            preprocessor: models.preprocessor,
            decoder: models.decoder,
            joint: models.joint,
            ctcHead: models.ctcHead,
            encoderLadder: models.encoderLadder,
            configuration: models.configuration,
            vocabulary: keepingUnknownTokens(models.vocabulary),
            version: models.version
        )
    }

    static func keepingUnknownTokens(_ vocabulary: [Int: String]) -> [Int: String] {
        vocabulary.mapValues { $0 == ASRConstants.sentencePieceUnknownToken ? keptUnknownToken : $0 }
    }

    private func runInference(_ samples: [Float], manager: AsrManager, language: Language?) async throws -> ASRResult {
        if let asrTranscriptionOverrideForTests {
            return try await asrTranscriptionOverrideForTests(samples)
        }
        var decoderState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        return try await manager.transcribe(samples, decoderState: &decoderState, language: language)
    }

    /// Optional host selector, so older hosts/plugins remain compatible. A loaded
    /// MLModel can lose its device-specialized cache under disk pressure (#1605).
    /// Exercise the real inference path while the user speaks, without depending
    /// on Apple's private cache layout or publishing a synthetic transcript.
    @objc func triggerPrewarmModel() {
        guard let manager = asrManager, isConfigured else { return }
        let prepareCtc = vocabularyBoostingEnabled ? ctcPrewarmInference : nil
        modelPrewarm.start { [self] in
            try await transcriptionGate.withLock { [self] in
                let started = ContinuousClock.now
                do {
                    // A single short prediction may reuse a surviving execution
                    // stream. Exercise ChunkProcessor and its full worker pool,
                    // which share the loaded MLModels but predict concurrently.
                    // All-silent input is kept in full by FluidAudio's chunker.
                    let sampleCount = ASRConstants.maxModelSamples * max(2, Self.asrConfiguration.parallelChunkConcurrency)
                    _ = try await runInference([Float](repeating: 0, count: sampleCount), manager: manager, language: nil)
                    try Task.checkCancellation()
                    if vocabularyBoostingEnabled, let prepareCtc {
                        try await prepareCtc([Float](repeating: 0, count: ASRConstants.sampleRate))
                    }
                    Self.logger.info("Model preparation finished in \(String(describing: ContinuousClock.now - started), privacy: .public)")
                } catch {
                    Self.logger.notice("Model preparation did not finish; the next transcription will retry")
                    throw error
                }
            }
        }
    }

    func waitForModelPrewarm() async {
        await modelPrewarm.wait()
    }

    private static func makeCtcPrewarmInference(models: CtcModels) -> @Sendable ([Float]) async throws -> Void {
        let spotter = CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
        return { samples in
            // Empty terms still run mel + encoder inference, without configuring
            // vocabulary, rescoring synthetic text, or downloading any assets.
            _ = try await spotter.spotKeywordsWithLogProbs(
                audioSamples: samples,
                customVocabulary: CustomVocabularyContext(terms: []),
                minScore: nil
            )
        }
    }

    static func sourceProgress(
        fromFraction fraction: Double,
        totalDuration: TimeInterval
    ) -> PluginTranscriptionSourceProgress? {
        guard fraction.isFinite,
              totalDuration.isFinite,
              totalDuration > 0 else {
            return nil
        }
        let clampedFraction = min(max(fraction, 0), 1)
        return PluginTranscriptionSourceProgress(
            processedDuration: totalDuration * clampedFraction,
            totalDuration: totalDuration
        )
    }

    static func shouldObserveSourceProgress(sampleCount: Int) -> Bool {
        sampleCount > fluidAudioProgressMinimumSampleCount
    }

    private static func fluidAudioLanguage(for language: String?) -> Language? {
        guard let language else { return nil }
        let primaryCode = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map(String.init)

        guard let primaryCode, !primaryCode.isEmpty else { return nil }
        return Language(rawValue: primaryCode)
    }

    /// Nemotron's language prompt: the requested locale when the model card lists it, otherwise
    /// the first locale it lists for the language. Nil, which detects the language, without a
    /// language or for one the model does not transcribe.
    static func nemotronLanguagePrompt(for language: String?) -> String? {
        guard let language else { return nil }
        let parts = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-", maxSplits: 1)
            .map(String.init)
        guard let primary = parts.first?.lowercased(), !primary.isEmpty,
              let locales = NemotronStreaming.promptLocales[primary == "nb" ? "no" : primary] else {
            return nil
        }
        if parts.count == 2 {
            let requested = "\(primary)-\(parts[1].uppercased())"
            if locales.contains(requested) { return requested }
        }
        return locales.first
    }

    /// TypeWhisper's language code for a language tag Nemotron emits, such as "de-DE".
    static func nemotronLanguageCode(forTag tag: String) -> String? {
        let primary = tag
            .trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            .split(separator: "-")
            .first
            .map { $0.lowercased() }
        guard let primary, !primary.isEmpty else { return nil }
        return primary == "nb" ? "no" : primary
    }

    // MARK: - Token-to-Segment Grouping

    static func groupTokensIntoWords(_ tokenTimings: [TokenTiming]) -> [PluginWordTiming] {
        var words: [PluginWordTiming] = []
        var currentWord = ""
        var wordStart: Double = 0
        var wordEnd: Double = 0

        for timing in tokenTimings {
            let token = timing.token.replacingOccurrences(of: keptUnknownToken, with: unknownTokenMarker)
            if token.isEmpty || token == "<blank>" || token == "<pad>" { continue }

            let markerSplit = markerSeparatesWords(currentWord, nextToken: token)
            let startsNewWord = isWordBoundary(token) || currentWord.isEmpty || markerSplit

            if markerSplit {
                // In the full text this marker is the space between the words ("film<unk>Il" reads
                // "film Il"). Cleaned on its own, "ταινία<unk>" would end in a Greek final sigma.
                currentWord.removeLast(unknownTokenMarker.count)
            }

            if startsNewWord && !currentWord.isEmpty {
                let trimmed = currentWord.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    words.append(PluginWordTiming(text: trimmed, start: wordStart, end: wordEnd))
                }
                currentWord = ""
            }

            if startsNewWord {
                currentWord = stripWordBoundaryPrefix(token)
                wordStart = timing.startTime
            } else {
                currentWord += token
            }
            wordEnd = timing.endTime
        }

        let lastTrimmed = currentWord.trimmingCharacters(in: .whitespaces)
        if !lastTrimmed.isEmpty {
            words.append(PluginWordTiming(text: lastTrimmed, start: wordStart, end: wordEnd))
        }
        // A dropped marker can leave punctuation on its own ("hello <unk>, world", "<unk>(note").
        // Closing punctuation joins the previous word and opening punctuation the next one, so
        // the words do not read "hello , world" or "hello( note".
        var cleaned: [PluginWordTiming] = []
        var opening: PluginWordTiming?
        for word in words {
            var text = removingUnknownTokens(from: word.text)
            guard !text.isEmpty else { continue }
            let leftByMarker = text != word.text
            if leftByMarker, text.allSatisfy(closingPunctuation.contains), let previous = cleaned.popLast() {
                cleaned.append(PluginWordTiming(text: previous.text + text, start: previous.start, end: word.end))
                continue
            }
            if leftByMarker, text.allSatisfy(openingPunctuation.contains) {
                opening = PluginWordTiming(text: (opening?.text ?? "") + text, start: opening?.start ?? word.start, end: word.end)
                continue
            }
            var start = word.start
            if let pending = opening {
                text = pending.text + text
                start = pending.start
                opening = nil
            }
            cleaned.append(text == word.text ? word : PluginWordTiming(text: text, start: start, end: word.end))
        }
        if let opening { cleaned.append(opening) }
        return cleaned
    }

    /// The "<unk>" token never carries a word boundary, so it joins the word before it. That
    /// keeps a marker that becomes "ς" or "'" on its word. Before a capital it becomes a space
    /// ("film<unk>Il" is "film Il"), so the capital starts a new word. Between two capitals it
    /// is "&" and the word stays whole (M&A).
    private static func markerSeparatesWords(_ currentWord: String, nextToken: String) -> Bool {
        guard currentWord.hasSuffix(unknownTokenMarker), nextToken.first?.isUppercase == true,
              let before = currentWord.dropLast(unknownTokenMarker.count).last else { return false }
        return (before.isLetter || before.isNumber) && !before.isUppercase
    }

    private static let unknownTokenMarker = "<unk>"

    /// Same characters as the spacing rule in `removingUnknownTokens(from:)`.
    private static let closingPunctuation: Set<Character> = [",", ".", ";", ":", "!", "?", ")", "]", "}", "…"]
    private static let openingPunctuation: Set<Character> = ["(", "[", "{"]

    /// Groups words into sentence segments (split at sentence-ending punctuation or pause > 0.8s).
    static func groupWordsIntoSegments(_ words: [PluginWordTiming]) -> [PluginTranscriptionSegment] {
        guard !words.isEmpty else { return [] }

        let sentenceEndings: Set<Character> = [".", "?", "!"]
        let pauseThreshold: Double = 0.8

        var segments: [PluginTranscriptionSegment] = []
        var segmentWords: [String] = []
        var segmentStart: Double = words[0].start
        var segmentEnd: Double = words[0].end

        for i in 0..<words.count {
            let word = words[i]
            segmentWords.append(word.text)
            segmentEnd = word.end

            let isSentenceEnd = word.text.last.map { sentenceEndings.contains($0) } ?? false
            let hasLongPause = i + 1 < words.count && (words[i + 1].start - word.end) > pauseThreshold
            let isLast = i == words.count - 1

            if isSentenceEnd || hasLongPause || isLast {
                let text = segmentWords.joined(separator: " ")
                segments.append(PluginTranscriptionSegment(text: text, start: segmentStart, end: segmentEnd))
                segmentWords = []
                if i + 1 < words.count {
                    segmentStart = words[i + 1].start
                }
            }
        }

        return segments
    }

    // MARK: - Vocabulary Boosting

    /// Downloads and loads the CTC model, waiting for any CTC download in progress.
    func downloadCtcModel() async {
        _ = try? await ctcDownloadGate.withLock { [self] in
            await performCtcModelDownload(loadIntoMemory: true)
        }
    }

    /// Loads already downloaded CTC files after a model load. Skipped when the
    /// model was unloaded while waiting for a CTC download in progress.
    private func loadDownloadedCtcModel() async {
        _ = try? await ctcDownloadGate.withLock { [self] in
            guard isConfigured else { return ctcModelState }
            return await performCtcModelDownload(loadIntoMemory: true, onlyIfDownloaded: true)
        }
    }

    /// Loads the CTC model when Parakeet is loaded. Otherwise only its files are
    /// downloaded; the next model load picks them up without holding memory now.
    /// A download already running from the settings view or a first transcription
    /// finishes first, and the decision is made again afterwards.
    func prepareVocabularyBoostingModel() async throws {
        let state = try await ctcDownloadGate.withLock { [self] in
            await performCtcModelDownload(loadIntoMemory: isConfigured)
        }
        if case .error(let message) = state {
            throw ParakeetVocabularyBoostingError(message: message)
        }
    }

    /// Call only while holding `ctcDownloadGate`. Returns the resulting state.
    private func performCtcModelDownload(loadIntoMemory: Bool, onlyIfDownloaded: Bool = false) async -> CtcModelState {
        guard ctcModels == nil else { return ctcModelState }

        let cacheDir = CtcModels.defaultCacheDirectory(for: .ctc110m)
        let downloadRefusal = host?.modelDownloadRefusal
        if let downloadRefusal, !onlyIfDownloaded, !CtcModels.modelsExist(at: cacheDir) {
            ctcModelState = .error(downloadRefusal)
            return ctcModelState
        }

        if let ctcModelDownloadOverrideForTests {
            await ctcModelDownloadOverrideForTests(loadIntoMemory)
            return ctcModelState
        }

        if onlyIfDownloaded, !CtcModels.modelsExist(at: cacheDir) {
            return ctcModelState
        }

        ctcModelState = .downloading
        do {
            applyHuggingFaceTokenToEnvironment()
            let spaceReservation = try await reserveCtcDownloadSpace()
            defer { spaceReservation?.release() }
            if loadIntoMemory {
                // FluidAudio's loader may repair the cache by downloading; while downloads
                // are refused, load the installed files directly.
                let models = try await (downloadRefusal == nil
                    ? CtcModels.downloadAndLoad(variant: .ctc110m)
                    : CtcModels.loadDirect(from: cacheDir, variant: .ctc110m))
                let tokenizer = try await CtcTokenizer.load(from: cacheDir)
                ctcModels = models
                ctcTokenizer = tokenizer
                ctcModelState = .ready
            } else {
                try await CtcModels.download(variant: .ctc110m)
                // Only the files are cached. Never replace a state another path
                // set meanwhile, such as an unload resetting it.
                if ctcModelState == .downloading {
                    ctcModelState = .notDownloaded
                }
            }
        } catch {
            ctcModelState = .error(error.localizedDescription)
        }
        return ctcModelState
    }

    static func vocabularyHints(
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) -> [PluginDictionaryTermHint] {
        if !dictionaryTermHints.isEmpty {
            return PluginDictionaryTerms.normalizedTermHints(from: dictionaryTermHints)
        }
        return PluginDictionaryTerms.termHints(fromPrompt: prompt)
    }

    static func vocabularySignature(from hints: [PluginDictionaryTermHint]) -> String? {
        guard !hints.isEmpty else { return nil }
        return hints.map {
            let threshold = $0.ctcMinSimilarity.map { String(format: "%.4f", Double($0)) } ?? "auto"
            return "\($0.text)|\(threshold)"
        }.joined(separator: "\u{1F}")
    }

    private func configureBoostingIfNeeded(
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint] = []
    ) async {
        guard vocabularyBoostingEnabled else { return }

        let termHints = Self.vocabularyHints(prompt: prompt, dictionaryTermHints: dictionaryTermHints)
        let signature = Self.vocabularySignature(from: termHints)
        if signature == lastConfiguredPrompt && (signature != nil || customVocabulary == nil) { return }
        lastConfiguredPrompt = signature

        guard !termHints.isEmpty else {
            clearConfiguredVocabulary()
            return
        }

        if ctcModels == nil {
            await downloadCtcModel()
        }
        guard let ctcModels, let ctcTokenizer else {
            lastConfiguredPrompt = nil
            return
        }

        let terms = termHints.compactMap { hint -> CustomVocabularyTerm? in
            let text = hint.text
            let ids = ctcTokenizer.encode(text)
            guard !ids.isEmpty else { return nil }
            return Self.customVocabularyTerm(
                from: hint,
                ctcTokenIds: ids
            )
        }

        guard !terms.isEmpty else {
            clearConfiguredVocabulary()
            return
        }

        let cappedTerms = Array(terms.prefix(Self.maximumVocabularyTermCount))
        let vocab = CustomVocabularyContext(terms: cappedTerms)
        let blankId = ctcModels.vocabulary.count
        let spotter = CtcKeywordSpotter(models: ctcModels, blankId: blankId)
        let ctcModelDir = CtcModels.defaultCacheDirectory(for: ctcModels.variant)
        do {
            let rescorer = try await VocabularyRescorer.create(
                spotter: spotter,
                vocabulary: vocab,
                // Acoustic-only rescue can inject unrelated short dictionary words.
                // Keep the text-similarity gate, including per-term overrides.
                config: VocabularyRescorer.Config(spotterRescueEnabled: false),
                ctcModelDirectory: ctcModelDir
            )
            customVocabulary = vocab
            ctcSpotter = spotter
            vocabularyRescorer = rescorer
            vocabSizeConfig = ContextBiasingConstants.rescorerConfig(forVocabSize: cappedTerms.count)
            lastBoostingTermCount = cappedTerms.count
        } catch {
            clearConfiguredVocabulary()
            lastBoostingTermCount = 0
            lastConfiguredPrompt = nil
        }
    }

    static func customVocabularyTerm(
        from hint: PluginDictionaryTermHint,
        ctcTokenIds: [Int]
    ) -> CustomVocabularyTerm {
        CustomVocabularyTerm(
            text: hint.text,
            weight: 10.0,
            ctcTokenIds: ctcTokenIds,
            minSimilarity: hint.ctcMinSimilarity
        )
    }

    /// CTC keyword spotting for one transcription, with the vocabulary it searches for.
    private struct KeywordSpotting {
        let task: Task<CtcKeywordSpotter.SpotKeywordsResult, Error>
        let rescorer: VocabularyRescorer
        let vocabulary: CustomVocabularyContext
        let vocabConfig: ContextBiasingConstants.VocabSizeConfig
    }

    /// Starts the keyword spotting for vocabulary rescoring, or nil without a vocabulary.
    /// It needs only the audio, so the CTC model runs on the CPU while the TDT model
    /// transcribes the same audio, instead of after it.
    private func startKeywordSpotting(in audioSamples: [Float]) -> KeywordSpotting? {
        guard vocabularyBoostingEnabled,
              let spotter = ctcSpotter,
              let rescorer = vocabularyRescorer,
              let vocab = customVocabulary
        else {
            return nil
        }
        return KeywordSpotting(
            task: Task {
                try await spotter.spotKeywordsWithLogProbs(audioSamples: audioSamples, customVocabulary: vocab, minScore: nil)
            },
            rescorer: rescorer,
            vocabulary: vocab,
            vocabConfig: vocabSizeConfig ?? ContextBiasingConstants.rescorerConfig(forVocabSize: vocab.terms.count)
        )
    }

    private func applyVocabularyRescoringIfNeeded(
        to result: ASRResult,
        keywordSpotting: KeywordSpotting?,
        language: String?
    ) async -> ASRResult {
        guard let keywordSpotting,
              let tokenTimings = result.tokenTimings,
              !tokenTimings.isEmpty
        else {
            return result
        }
        let rescorer = keywordSpotting.rescorer
        let vocab = keywordSpotting.vocabulary

        do {
            let spotResult = try await keywordSpotting.task.value
            guard !spotResult.logProbs.isEmpty else { return result }

            let vocabConfig = keywordSpotting.vocabConfig
            let rescoreOutput = rescorer.ctcTokenRescore(
                transcript: result.text,
                tokenTimings: tokenTimings,
                logProbs: spotResult.logProbs,
                frameDuration: spotResult.frameDuration,
                cbw: vocabConfig.cbw,
                marginSeconds: 0.5,
                minSimilarity: max(vocabConfig.minSimilarity, vocab.minSimilarity)
            )

            guard rescoreOutput.wasModified else { return result }
            // The upstream span search can shorten an already-correct phrase,
            // e.g. "uses GitHub Actions" to "GitHub Actions". Its public output
            // has no replacement ranges, so preserve the original transcript if
            // any applied replacement would delete text around an existing term.
            guard !rescoreOutput.replacements.contains(where: { replacement in
                replacement.shouldReplace && replacement.replacementWord.map {
                    Self.removesTextAroundExistingTerm(original: replacement.originalWord, replacement: $0)
                } == true
            }) else { return result }

            let guardedText = await MainActor.run {
                let languages = ParakeetVocabularyGuard.spellCheckLanguages(for: language)
                return ParakeetVocabularyGuard.filter(
                    original: result.text,
                    rescored: rescoreOutput.text,
                    personalNames: ParakeetVocabularyGuard.personalNames(in: result.text, language: language)
                ) {
                    ParakeetVocabularyGuard.isKnownWord($0, languages: languages)
                }
            }
            guard guardedText != result.text else {
                Self.logger.info("Vocabulary rescoring refused: every change rewrote known words")
                return result
            }

            let detectedTerms = spotResult.detections.map(\.term.text)
            let appliedTerms = rescoreOutput.replacements.compactMap { replacement in
                replacement.shouldReplace ? replacement.replacementWord : nil
            }.filter { guardedText.contains($0) }
            Self.logger.info(
                "Vocabulary rescoring applied \(appliedTerms.count) of \(rescoreOutput.replacements.count) replacement(s)"
            )
            return result.withRescoring(
                text: guardedText,
                detected: detectedTerms,
                applied: appliedTerms
            )
        } catch {
            Self.logger.warning("Vocabulary rescoring failed: \(error.localizedDescription)")
            return result
        }
    }

    static func removesTextAroundExistingTerm(original: String, replacement: String) -> Bool {
        // Ignore spelling separators so compounds and split names are protected
        // too, while capitalization/spacing-only corrections remain possible.
        func lettersAndNumbers(_ text: String) -> String {
            String(text.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "en_US_POSIX")
            ).filter { $0.isLetter || $0.isNumber })
        }
        let source = lettersAndNumbers(original)
        let term = lettersAndNumbers(replacement)
        return !term.isEmpty && source != term && source.contains(term)
    }

    func setBoostingEnabled(_ enabled: Bool) {
        guard vocabularyBoostingEnabled != enabled else { return }
        vocabularyBoostingEnabled = enabled
        host?.setUserDefault(enabled, forKey: "vocabularyBoostingEnabled")
        if !enabled {
            clearConfiguredVocabulary()
        }
        host?.notifyCapabilitiesChanged()
    }

    private func clearConfiguredVocabulary() {
        ctcSpotter = nil
        customVocabulary = nil
        vocabularyRescorer = nil
        vocabSizeConfig = nil
        lastConfiguredPrompt = nil
        lastBoostingTermCount = 0
    }

    private func clearVocabularyBoostingState(resetModelState: Bool = false) {
        clearConfiguredVocabulary()
        ctcModels = nil
        ctcTokenizer = nil
        if resetModelState {
            ctcModelState = .notDownloaded
        }
    }

    // MARK: - Model Management

    /// `request` is the model request this load serves; an explicit load without one starts its own.
    func loadModel(
        version: ParakeetVersion? = nil,
        passively: Bool = false,
        requestedAt revision: Int? = nil,
        request: Int? = nil
    ) async {
        let revision = revision ?? transientSelection.revision
        let version = version ?? selectedVersion
        if !passively, let transientModelId = transientSelection.modelId, version.modelDef.id != transientModelId {
            // Chosen in the settings while a transient model is in use: saved for later, not loaded.
            endModelRequest(request)
            saveUserSelection(version)
            selectedVersion = self.version(forModelId: transientModelId) ?? selectedVersion
            requestPassiveRestoreOfSelection()
            return
        }
        let request = request ?? (passively || transientSelection.modelId != nil
            ? nil
            : beginModelRequest(version.modelDef.id))
        let didLoad = (try? await modelLoadGate.withLock { [self] () -> Bool in
            guard host != nil else { return false }
            guard transientSelection.permitsLoad(of: version.modelDef.id, requestedAt: revision) else { return false }
            if passively {
                guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured,
                      isModelInstalled(version: version) else { return false }
            }
            guard !(isConfigured && loadedModelId == version.modelDef.id) else { return false }
            return await performModelLoad(
                version: version,
                allowDownloads: !passively,
                requestedAt: revision,
                request: request
            )
        }) ?? false
        endModelRequest(request)

        // Optional vocabulary preparation remains on the explicit/first-use path;
        // FluidAudio's CTC loader may repair its cache by downloading assets.
        // It runs outside `modelLoadGate`, so switching models meanwhile does not
        // wait for it with no model loaded.
        if didLoad, !passively, vocabularyBoostingEnabled, version.supportsVocabularyBoosting {
            await loadDownloadedCtcModel()
        }
    }

    private func beginModelRequest(_ modelId: String) -> Int {
        modelChoiceGeneration += 1
        modelRequestCount += 1
        latestModelRequest = (modelRequestCount, modelId, true)
        return modelRequestCount
    }

    private func endModelRequest(_ request: Int?) {
        guard let request, latestModelRequest?.id == request else { return }
        latestModelRequest?.isPending = false
    }

    private var hasPendingModelRequest: Bool { latestModelRequest?.isPending == true }

    /// Whether a newer request asked for another model than this load of `modelId`.
    private func isSuperseded(_ modelId: String, request: Int?) -> Bool {
        guard transientSelection.modelId == nil, let latest = latestModelRequest,
              latest.modelId != modelId else { return false }
        guard let request else { return latest.isPending }
        return latest.id != request
    }

    /// Returns whether the model was loaded.
    private func performModelLoad(
        version: ParakeetVersion,
        allowDownloads: Bool,
        requestedAt revision: Int,
        request: Int?
    ) async -> Bool {
        modelState = .downloading
        downloadProgress = 0.1

        do {
            applyHuggingFaceTokenToEnvironment()
            // While downloads are refused, installed files still load locally, as in a passive restore.
            let downloadRefusal = allowDownloads ? host?.modelDownloadRefusal : nil
            if let downloadRefusal, !isModelInstalled(version: version) {
                throw PluginModelDownloadRefusedError(reason: downloadRefusal)
            }
            let models: AsrModels?
            var nemotron: ParakeetNemotronStreamFactory?
            if let asrModelLoadOverrideForTests {
                try await asrModelLoadOverrideForTests(version)
                models = nil
                nemotron = version == .nemotronStreaming ? nemotronStreamFactoryForTests : nil
            } else if let importedModel = version.importedModel {
                // Imported models load from their own folder and never download.
                models = try ParakeetModelImport.loadModels(importedModel)
            } else if allowDownloads, downloadRefusal == nil {
                let spaceReservation = isModelDownloaded(version: version)
                    ? nil
                    : try await reserveDownloadSpace(for: version)
                defer { spaceReservation?.release() }
                if let fluidSpeechModel = version.fluidSpeechModel {
                    try await installFluidSpeech(fluidSpeechModel)
                    models = try Self.loadInstalledModels(version: version)
                } else if version == .nemotronStreaming {
                    try await installNemotronStreaming()
                    downloadProgress = 0.7
                    nemotron = try await NemotronStreaming.loadInstalledModels()
                    models = nil
                } else {
                    try await ensureVocabularyAsset(for: version)
                    models = try await AsrModels.downloadAndLoad(
                        version: try version.requiredAsrModelVersion(),
                        progressHandler: { [weak self] progress in
                            guard let self, self.modelState == .downloading,
                                  case .downloading = progress.phase else { return }
                            self.downloadProgress = Self.downloadProgress(
                                after: self.downloadProgress,
                                downloadFraction: progress.fractionCompleted
                            )
                        }
                    )
                }
            } else if version == .nemotronStreaming {
                // Local Core ML loading only, as for the other models.
                nemotron = try await NemotronStreaming.loadInstalledModels()
                models = nil
            } else {
                models = try Self.loadInstalledModels(version: version)
            }
            downloadProgress = 0.7

            // Keep the pre-0.15.7 chunk context: the new v3 default changes
            // punctuation at chunk boundaries in paired long-form recordings.
            // Nemotron decodes with its own streams instead.
            let manager: AsrManager? = version == .nemotronStreaming ? nil : AsrManager(config: Self.asrConfiguration)
            if let manager, let models {
                try await manager.loadModels(Self.keepingUnknownTokens(models))
            }
            downloadProgress = 1.0

            try Task.checkCancellation()
            guard host != nil else { return false }
            if isSuperseded(version.modelDef.id, request: request) {
                // Another model was requested while this one loaded; its load follows.
                modelState = isConfigured ? .ready : .notLoaded
                downloadProgress = 0
                return false
            }
            var isTransient = false
            let installed = transientSelection.installIfPermitted(version.modelDef.id, requestedAt: revision) { transient in
                isTransient = transient
                selectedVersion = version
                asrManager = manager
                loadedAsrModels = models
                nemotronStreams = nemotron
                loadedModelId = version.modelDef.id
                _selectedModelId = version.modelDef.id
                modelState = .ready
            }
            guard installed else {
                // The transient selection changed while loading, so another model is in use now.
                modelState = isConfigured ? .ready : .notLoaded
                downloadProgress = 0
                return false
            }

            // A transient model is never saved as the user's selection or as the model to restore.
            if !isTransient {
                host?.setUserDefault(version.modelDef.id, forKey: "selectedModel")
                host?.setUserDefault(version.modelDef.id, forKey: "loadedModel")
                host?.setUserDefault(version.rawValue, forKey: "selectedVersion")
            }
            host?.notifyCapabilitiesChanged()
            return true
        } catch is CancellationError {
            if host != nil { modelState = isConfigured ? .ready : .notLoaded }
            return false
        } catch {
            modelState = .error(error.localizedDescription)
            downloadProgress = 0
            return false
        }
    }

    /// Maps a FluidAudio download-phase fraction onto the 10-70% band that precedes model
    /// loading. FluidAudio spends the first half of each operation on the download and
    /// restarts its fraction for every model file it loads, so the value never moves backwards.
    static func downloadProgress(after current: Double, downloadFraction: Double) -> Double {
        guard downloadFraction.isFinite else { return current }
        let fraction = min(max(downloadFraction * 2, 0), 1)
        return max(current, 0.1 + fraction * 0.6)
    }

    private func installFluidSpeech(_ model: FluidSpeechModel) async throws {
        let token = Self.currentHuggingFaceToken()
        let listFiles: FluidSpeechModel.FileLister = {
            try await model.listRemoteFiles(token: token)
        }
        let downloadFile: FluidSpeechModel.FileDownloader = { remotePath, destination in
            try await model.downloadRemoteFile(remotePath, to: destination, token: token)
        }
        try await model.install(listFiles: listFiles, downloadFile: downloadFile) { [weak self] fraction in
            self?.reportPinnedDownloadProgress(fraction)
        }
    }

    private func installNemotronStreaming() async throws {
        let token = Self.currentHuggingFaceToken()
        let download = NemotronStreaming.download
        try await download.install(
            listFiles: { try await download.listRemoteFiles(token: token) },
            downloadFile: { remotePath, destination in
                try await download.downloadRemoteFile(remotePath, to: destination, token: token)
            },
            progress: { [weak self] fraction in self?.reportPinnedDownloadProgress(fraction) }
        )
    }

    /// The download fills the 10-70% band that precedes model loading.
    private func reportPinnedDownloadProgress(_ fraction: Double) {
        guard modelState == .downloading else { return }
        downloadProgress = max(downloadProgress, 0.1 + min(max(fraction, 0), 1) * 0.6)
    }

    /// FluidAudio's high-level loaders can delete and re-download a corrupt cache,
    /// even when every file exists. Passive restore must use local Core ML loading.
    static func loadInstalledModels(version: ParakeetVersion, directory: URL? = nil) throws -> AsrModels {
        let directory = directory ?? version.installDirectory
        let vocabularyURL = directory.appendingPathComponent(ModelNames.ASR.vocabularyFile)
        let tokens = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: vocabularyURL))
        var vocabulary: [Int: String] = [:]
        for (key, token) in tokens {
            if let id = Int(key) { vocabulary[id] = token }
        }
        guard !vocabulary.isEmpty else {
            throw AsrModelsError.loadingFailed("Installed vocabulary is empty")
        }
        let configuration = AsrModels.defaultConfiguration()
        let preprocessorConfiguration = MLModelConfiguration()
        preprocessorConfiguration.computeUnits = .cpuOnly
        preprocessorConfiguration.allowLowPrecisionAccumulationOnGPU = true
        let jointFile = version.jointFileName
        return try AsrModels(
            encoder: MLModel(contentsOf: directory.appendingPathComponent(ModelNames.ASR.encoderFile), configuration: configuration),
            preprocessor: MLModel(contentsOf: directory.appendingPathComponent(ModelNames.ASR.preprocessorFile), configuration: preprocessorConfiguration),
            decoder: MLModel(contentsOf: directory.appendingPathComponent(ModelNames.ASR.decoderFile), configuration: configuration),
            joint: MLModel(contentsOf: directory.appendingPathComponent(jointFile), configuration: configuration),
            configuration: configuration,
            vocabulary: vocabulary,
            version: try version.requiredAsrModelVersion()
        )
    }

    static func vocabularyAssetURL(for version: ParakeetVersion) -> URL {
        let revision = version.fluidSpeechModel?.revision ?? "main"
        return URL(string: "https://huggingface.co/\(version.huggingFaceRepository)/resolve/\(revision)/\(vocabularyAssetFileName)")!
    }

    static func vocabularyAssetDirectory(for version: ParakeetVersion) -> URL {
        version.installDirectory
    }

    func ensureVocabularyAsset(
        for version: ParakeetVersion,
        targetDirectory: URL? = nil,
        fetcher: VocabularyAssetFetcher = { url, description in
            try await ParakeetPlugin.downloadVocabularyAsset(from: url, description: description)
        }
    ) async throws {
        let directory = targetDirectory ?? Self.vocabularyAssetDirectory(for: version)
        let targetURL = directory.appendingPathComponent(Self.vocabularyAssetFileName, isDirectory: false)
        guard !Self.vocabularyAssetExists(at: targetURL) else { return }

        let vocabularyURL = Self.vocabularyAssetURL(for: version)
        let description = "\(version.modelDef.displayName) vocabulary"
        let data: Data
        do {
            data = try await fetcher(vocabularyURL, description)
        } catch {
            throw ParakeetVocabularyAssetError.downloadFailed(version: version, underlying: error)
        }
        guard !data.isEmpty else {
            throw ParakeetVocabularyAssetError.emptyDownload(version: version)
        }

        let fileManager = FileManager.default
        var installFailureURL = directory
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let temporaryURL = directory.appendingPathComponent(
                ".\(Self.vocabularyAssetFileName).\(UUID().uuidString).tmp",
                isDirectory: false
            )
            installFailureURL = temporaryURL
            do {
                try data.write(to: temporaryURL, options: .atomic)
                if Self.vocabularyAssetExists(at: targetURL) {
                    try? fileManager.removeItem(at: temporaryURL)
                    return
                }
                installFailureURL = targetURL
                if fileManager.fileExists(atPath: targetURL.path) {
                    try fileManager.removeItem(at: targetURL)
                }
                try fileManager.moveItem(at: temporaryURL, to: targetURL)
            } catch {
                try? fileManager.removeItem(at: temporaryURL)
                throw error
            }
        } catch {
            throw ParakeetVocabularyAssetError.installFailed(
                version: version,
                path: installFailureURL,
                underlying: error
            )
        }
    }

    private static func vocabularyAssetExists(at url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.intValue > 0
    }

    private static func downloadVocabularyAsset(from url: URL, description: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 600
        if let token = currentHuggingFaceToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await PluginHTTPClient.data(for: request, resourceTimeout: 600)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ParakeetVocabularyAssetHTTPError(description: description, statusCode: nil)
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw ParakeetVocabularyAssetHTTPError(
                description: description,
                statusCode: httpResponse.statusCode
            )
        }
        return data
    }

    private static func currentHuggingFaceToken() -> String? {
        for key in PluginHuggingFaceTokenHelper.environmentKeys {
            if let token = PluginHuggingFaceTokenHelper.normalizedToken(ProcessInfo.processInfo.environment[key]) {
                return token
            }
        }
        return nil
    }

    @objc func triggerAutoUnload() { unloadModel(clearPersistence: false) }

    /// Test hook: when true, restore triggers publish the synchronous in-flight
    /// mark without spawning the async restore task, so tests can assert on the
    /// mark deterministically instead of racing the task's completion.
    var suppressAsyncRestoreForTests = false

    @objc func triggerRestoreModel() {
        markRestoreInFlight()
        guard !suppressAsyncRestoreForTests else { return }
        Task {
            await restoreLoadedModel(allowDownloads: true)
            finishRestoreTrigger()
        }
    }

    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        guard let modelId = modelId.map(String.init),
              let version = self.version(forModelId: modelId) else {
            return
        }
        let revision = transientSelection.revision
        let transientModelId = transientSelection.modelId
        if let transientModelId, transientModelId != modelId {
            saveUserSelection(version)
            return
        }
        if loadedModelId != nil, loadedModelId != modelId {
            unloadModel(clearPersistence: false)
        }
        _selectedModelId = modelId
        selectedVersion = version
        if transientModelId == nil {
            host?.setUserDefault(modelId, forKey: "selectedModel")
            host?.setUserDefault(version.rawValue, forKey: "selectedVersion")
        }
        markRestoreInFlight()
        guard !suppressAsyncRestoreForTests else { return }
        let request = transientModelId == nil ? beginModelRequest(modelId) : nil
        Task {
            await loadModel(version: version, requestedAt: revision, request: request)
            finishRestoreTrigger()
        }
    }

    /// Marks a restore as in-flight synchronously. The host extends its restore
    /// wait past the base window only while the plugin reports an activity, and
    /// task scheduling can delay the unstructured task above before it publishes
    /// its first state update. Without this mark, the host can time out and
    /// report "no model loaded" for a restore that is still starting.
    private func markRestoreInFlight() {
        guard !isConfigured else { return }
        modelState = .downloading
        downloadProgress = 0
    }

    /// Resolves the in-flight restore mark once the restore task finishes. A
    /// successful load already recorded `.ready` and a failed load already
    /// recorded the underlying `.error`. Only a restore that produced nothing
    /// (e.g. nothing was persisted to restore) needs an explicit error, so the
    /// host surfaces it instead of polling a stale activity until its wait
    /// expires.
    private func finishRestoreTrigger() {
        // A newer model request owns the state while its load is pending.
        guard host != nil, !hasPendingModelRequest else { return }
        switch modelState {
        case .ready, .error:
            return
        case .notLoaded, .downloading:
            break
        }
        modelState = isConfigured ? .ready : .error("No previously loaded model to restore.")
    }

    func unloadModel(clearPersistence: Bool = true) {
        if clearPersistence { modelChoiceGeneration += 1 }
        modelPrewarm.cancel()
        clearVocabularyBoostingState(resetModelState: true)
        asrManager = nil
        loadedAsrModels = nil
        // A live session still open keeps its own stream until it ends.
        nemotronStreams = nil
        loadedModelId = nil
        modelState = .notLoaded
        downloadProgress = 0
        // The saved model to restore is the user's, not the transient one in use.
        if clearPersistence, transientSelection.modelId == nil {
            host?.setUserDefault(nil, forKey: "loadedModel")
        }
        host?.notifyCapabilitiesChanged()
    }

    func restoreLoadedModel(allowDownloads: Bool = true, passively: Bool = false) async {
        guard !Task.isCancelled else { return }
        let revision = transientSelection.revision
        if passively {
            guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
        }
        // A transient model replaces the model the user loaded last.
        guard let savedModelId = transientSelection.modelId
            ?? host?.userDefault(forKey: "loadedModel") as? String else { return }
        let version = self.version(forModelId: savedModelId) ?? selectedVersion
        guard allowDownloads || isModelDownloaded(version: version) else { return }
        await loadModel(version: version, passively: passively, requestedAt: revision)
    }

    /// FluidAudio skips complete files and resumes `.partial` files in the cache
    /// directory, so those bytes count toward the download instead of being deleted.
    private func reserveDownloadSpace(for version: ParakeetVersion) async throws -> PluginDownloadSpaceReservation? {
        let cacheDir = version.installDirectory
        if let fluidSpeechModel = version.fluidSpeechModel {
            return try await fluidSpeechModel.download.reserveDiskSpace(token: _hfToken)
        }
        if version == .nemotronStreaming {
            return try await NemotronStreaming.download.reserveDiskSpace(token: _hfToken)
        }
        return try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
            repositoryID: version.huggingFaceRepository,
            matching: version.requiredModelFiles.sorted().map { "\($0)/*" } + ["*vocab*.json"],
            token: _hfToken,
            destination: cacheDir,
            trackedDirectory: cacheDir,
            localRepositoryRoot: cacheDir,
            modelName: version.modelDef.displayName
        )
    }

    private func reserveCtcDownloadSpace() async throws -> PluginDownloadSpaceReservation? {
        let cacheDir = CtcModels.defaultCacheDirectory(for: .ctc110m)
        guard !CtcModels.modelsExist(at: cacheDir) else { return nil }
        return try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
            repositoryID: CtcModelVariant.ctc110m.repo.remotePath,
            matching: ModelNames.CTC.requiredModels.sorted().map { "\($0)/*" } + [ModelNames.CTC.vocabularyPath],
            token: _hfToken,
            destination: cacheDir,
            trackedDirectory: cacheDir,
            localRepositoryRoot: cacheDir,
            modelName: "Parakeet CTC 110M"
        )
    }

    fileprivate func isModelDownloaded(version: ParakeetVersion) -> Bool {
        switch version {
        case .fluidSpeechMini, .fluidSpeechPro:
            return FluidSpeechModel.isInstalled(at: version.installDirectory)
        case .nemotronStreaming:
            return NemotronStreaming.isInstalled(at: version.installDirectory)
        case .ultra, .v3, .v2:
            guard let asrModelVersion = version.asrModelVersion else { return false }
            return AsrModels.modelsExist(at: version.installDirectory, version: asrModelVersion)
        case .imported(let model):
            return ParakeetModelImport.isInstalled(at: model.directory)
        }
    }

    /// Whether the model loads from its installed files without downloading.
    private func isModelInstalled(version: ParakeetVersion) -> Bool {
        // Nemotron has no separate vocabulary file to fetch; its tokenizer is part of the model folder.
        guard version != .nemotronStreaming else { return isModelDownloaded(version: version) }
        let vocabularyURL = Self.vocabularyAssetDirectory(for: version)
            .appendingPathComponent(Self.vocabularyAssetFileName)
        return isModelDownloaded(version: version) && Self.vocabularyAssetExists(at: vocabularyURL)
    }

    // MARK: - Imported Models

    /// Imported files are owned by this plugin, separate from FluidAudio's model cache.
    var customModelStore: PluginCustomModelStore? {
        host.map { PluginCustomModelStore(directory: $0.pluginDataDirectory.appendingPathComponent("custom-models")) }
    }

    var importedModels: [ParakeetImportedModel] {
        guard let store = customModelStore else { return [] }
        return store.models().compactMap { model in
            guard model.modelType == ParakeetModelImport.modelType,
                  let directory = store.modelDirectory(for: model.id),
                  let settings = ParakeetModelImport.settings(in: directory) else { return nil }
            return ParakeetImportedModel(model, directory: directory, settings: settings)
        }
    }

    /// The built-in models followed by the imported ones.
    var availableVersions: [ParakeetVersion] {
        ParakeetVersion.allCases + importedModels.map(ParakeetVersion.imported)
    }

    func version(forModelId modelId: String) -> ParakeetVersion? {
        if let version = ParakeetVersion.from(modelId: modelId) { return version }
        guard modelId.hasPrefix("custom-") else { return nil }
        return importedModels.first { $0.id == modelId }.map(ParakeetVersion.imported)
    }

    private(set) var isImportingModel = false

    var supportedImportModelTypes: Set<String> { [ParakeetModelImport.modelType] }

    var importFolderDescription: String {
        String(
            localized: "Choose a folder with a Parakeet TDT model converted to Core ML: Preprocessor, Encoder, Decoder and JointDecision as .mlmodelc or .mlpackage, plus the vocabulary (parakeet_vocab.json, vocab.json or vocab.txt). TypeWhisper keeps its own copy; your original files are not changed.",
            bundle: Bundle(for: ParakeetPlugin.self)
        )
    }

    func inspectImportSource(_ source: PluginModelImportSource, token: String?) async throws -> PluginModelImportCandidate {
        switch source {
        case .folder(let folder):
            guard folder.isFileURL else { throw PluginModelImportError.invalidSource }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            let layout = try ParakeetModelImport.layout(of: Set(names))
            try ParakeetModelImport.checkVocabulary(in: folder, layout: layout)
            return PluginModelImportCandidate(
                source: source, modelType: ParakeetModelImport.modelType,
                displayName: folder.lastPathComponent, revision: nil, files: []
            )
        case .huggingFace(let repository):
            let token = PluginHuggingFaceTokenHelper.normalizedToken(token) ?? _hfToken
            let snapshot = try await PluginModelImportCandidate.huggingFaceRepositoryFiles(repository, token: token)
            let layout = try ParakeetModelImport.layout(of: ParakeetModelImport.topLevelNames(snapshot.files))
            // A model with a missing or unusable vocabulary fails here, before its weights download.
            let metadata = try await layout.converterMetadata.asyncMap { name in
                try await PluginModelImportCandidate.huggingFaceMetadataFile(
                    name, repository: repository, revision: snapshot.revision, token: token
                )
            }
            if let name = layout.vocabulary {
                let data = try await PluginModelImportCandidate.huggingFaceMetadataFile(
                    name, repository: repository, revision: snapshot.revision, token: token
                )
                try ParakeetModelImport.checkTokenCount(
                    ParakeetModelImport.parseVocabulary(data, fileName: name).count,
                    expectedSize: metadata.flatMap(ParakeetModelImport.converterVocabularySize)
                )
            } else {
                try ParakeetModelImport.checkVocabulary(converterMetadata: metadata, layout: layout)
            }
            let files = snapshot.files.filter { path in
                path.split(separator: "/").first.map { layout.entries.contains(String($0)) } ?? false
            }
            return PluginModelImportCandidate(
                source: source, modelType: ParakeetModelImport.modelType,
                displayName: repository.split(separator: "/").last.map(String.init) ?? repository,
                revision: snapshot.revision, files: files
            )
        }
    }

    /// Copies the model, compiles and checks it, then loads it as the selected model.
    /// A model that fails to load or transcribe is removed again.
    @MainActor
    func importModel(_ candidate: PluginModelImportCandidate, token: String?) async throws -> PluginModelInfo {
        guard !isImportingModel, modelState != .downloading else { throw PluginModelImportError.busy }
        guard let store = customModelStore else { throw PluginTranscriptionError.notConfigured }
        if case .huggingFace = candidate.source { try host?.requireModelDownloadAllowed() }
        let layout = try ParakeetModelImport.layout(of: candidate)
        isImportingModel = true
        defer { isImportingModel = false }
        let previousSelectedModelId = host?.userDefault(forKey: "selectedModel") as? String
        let previousLoadedModelId = host?.userDefault(forKey: "loadedModel") as? String
        let previousVersion = selectedVersion
        let token = PluginHuggingFaceTokenHelper.normalizedToken(token) ?? _hfToken
        // Set by the validation, which runs off this function's isolation: the imported model, and
        // the generation after the validation's own load, while no newer choice superseded it.
        let importedModelId = OSAllocatedUnfairLock<String?>(initialState: nil)
        let ownGeneration = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let generation = modelChoiceGeneration
        do {
            let imported = try await store.add(
                candidate, supportedTypes: supportedImportModelTypes, entries: layout.entries, token: token,
                validation: { [self] model in
                    guard let directory = store.modelDirectory(for: model.id) else { throw PluginModelImportError.invalidSource }
                    let settings = try await ParakeetModelImport.prepare(
                        directory: directory, layout: layout,
                        stockVocabulary: { size in try await self.stockVocabulary(tokenCount: size) }
                    )
                    let version = ParakeetVersion.imported(ParakeetImportedModel(model, directory: directory, settings: settings))
                    importedModelId.withLock { $0 = model.id }
                    try await validateImportedModel(version, generation: generation, ownGeneration: ownGeneration)
                }
            )
            host?.notifyCapabilitiesChanged()
            return PluginModelInfo(
                id: imported.id, displayName: imported.displayName,
                sizeDescription: imported.sizeDescription, downloaded: true, loaded: loadedModelId == imported.id
            )
        } catch {
            let importedId = importedModelId.withLock { $0 }
            // Only an import that changed the selection, with nothing newer since, rolls it back.
            let ownsSelection = ownGeneration.withLock { $0 } == modelChoiceGeneration
            if let importedId, loadedModelId == importedId {
                unloadModel(clearPersistence: true)
            }
            if ownsSelection, host != nil {
                selectedVersion = previousVersion
                _selectedModelId = previousSelectedModelId
                host?.setUserDefault(previousSelectedModelId, forKey: "selectedModel")
                host?.setUserDefault(previousVersion.rawValue, forKey: "selectedVersion")
                // The import's load replaced the previous model; it loads again from its files.
                host?.setUserDefault(previousLoadedModelId, forKey: "loadedModel")
                if case .error = modelState { modelState = isConfigured ? .ready : .notLoaded }
                host?.notifyCapabilitiesChanged()
                requestPassiveRestoreOfSelection()
            }
            throw error
        }
    }

    /// Loads the imported model like a model chosen in the settings and transcribes a second of
    /// silence, so files that load but do not fit FluidAudio fail the import. When another model
    /// was chosen or the engine unloaded since the import began (`generation`), or a transient
    /// model is in use, the model is only checked on its own and the current choice stays. `ownGeneration` records the generation after
    /// the import's own load, so a failed import rolls back only a selection it made itself.
    @MainActor
    private func validateImportedModel(
        _ version: ParakeetVersion,
        generation: Int,
        ownGeneration: OSAllocatedUnfairLock<Int?>
    ) async throws {
        try Task.checkCancellation()
        guard let importedModel = version.importedModel else { throw PluginModelImportError.invalidSource }
        // A transient (enforced) model stays in use; `loadModel` would only save the import for later.
        guard modelChoiceGeneration == generation, transientSelection.modelId == nil else {
            try await validateSeparately(importedModel)
            return
        }
        _selectedModelId = version.modelDef.id
        selectedVersion = version
        await loadModel(version: version)
        ownGeneration.withLock { $0 = modelChoiceGeneration }
        try Task.checkCancellation()
        guard loadedModelId == version.modelDef.id, let asrManager else {
            if case .error(let message) = modelState {
                throw PluginModelImportError.invalidModel(message)
            }
            throw PluginModelImportError.invalidModel("The model could not be loaded")
        }
        try await transcriptionGate.withLock { [self] in
            _ = try await runInference([Float](repeating: 0, count: 16_000), manager: asrManager, language: nil)
        }
    }

    /// Loads the imported model into its own manager and transcribes a second of silence,
    /// leaving the loaded model and the selection unchanged.
    private func validateSeparately(_ model: ParakeetImportedModel) async throws {
        let models = try ParakeetModelImport.loadModels(model)
        let manager = AsrManager(config: Self.asrConfiguration)
        try await manager.loadModels(models)
        try Task.checkCancellation()
        _ = try await runInference([Float](repeating: 0, count: 16_000), manager: manager, language: nil)
    }

    /// The stock vocabulary for models that bring none: v3's for 8,192 tokens, v2's for 1,024.
    private func stockVocabulary(tokenCount: Int) async throws -> Data? {
        let version: ParakeetVersion
        switch tokenCount {
        case 8192: version = .v3
        case 1024: version = .v2
        default: return nil
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("parakeet-vocabulary-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let installed = version.installDirectory.appendingPathComponent(Self.vocabularyAssetFileName)
        if Self.vocabularyAssetExists(at: installed) {
            return try Data(contentsOf: installed)
        }
        try host?.requireModelDownloadAllowed()
        try await ensureVocabularyAsset(for: version, targetDirectory: directory)
        return try Data(contentsOf: directory.appendingPathComponent(Self.vocabularyAssetFileName))
    }

    /// Removes an imported model, unloading it first; the selection falls back to the default model.
    func deleteImportedModel(_ modelId: String) throws {
        guard modelId.hasPrefix("custom-"), let store = customModelStore else { return }
        guard !isImportingModel, modelState != .downloading else { throw PluginModelImportError.busy }
        if loadedModelId == modelId {
            unloadModel(clearPersistence: true)
        }
        if _selectedModelId == modelId || selectedVersion.modelDef.id == modelId {
            _selectedModelId = nil
            selectedVersion = .ultra
            host?.setUserDefault(nil, forKey: "selectedModel")
            host?.setUserDefault(ParakeetVersion.ultra.rawValue, forKey: "selectedVersion")
        }
        if host?.userDefault(forKey: "loadedModel") as? String == modelId {
            host?.setUserDefault(nil, forKey: "loadedModel")
        }
        try store.remove(modelId)
        host?.notifyCapabilitiesChanged()
    }

    // MARK: - Settings View

    var currentSettingsActivity: PluginSettingsActivity? {
        switch modelState {
        case .notLoaded, .ready:
            break
        case .downloading:
            return PluginSettingsActivity(
                message: String(localized: "Downloading model", bundle: Bundle(for: Self.self)),
                progress: downloadProgress
            )
        case .error(let message):
            return PluginSettingsActivity(message: message, isError: true)
        }

        if modelPrewarm.isRunning {
            return PluginSettingsActivity(message: String(localized: "Preparing model", bundle: Bundle(for: Self.self)))
        }

        guard vocabularyBoostingEnabled else { return nil }

        switch ctcModelState {
        case .notDownloaded, .ready:
            return nil
        case .downloading:
            return PluginSettingsActivity(message: String(localized: "Downloading vocabulary model", bundle: Bundle(for: Self.self)))
        case .error(let message):
            return PluginSettingsActivity(message: message, isError: true)
        }
    }

    var settingsView: AnyView? {
        AnyView(ParakeetSettingsView(plugin: self))
    }

    var huggingFaceToken: String? { _hfToken }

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

    func applyHuggingFaceTokenToEnvironment() {
        PluginHuggingFaceTokenHelper.applyTokenToEnvironment(_hfToken)
    }
}

// MARK: - Model Version

/// Ordered as offered: Ultra is the default because it is more accurate than v3 and keeps
/// transcribing the person dictating when someone else talks in the background. Fluid Speech
/// Pro is a little more accurate in English and a little less in other languages, so it stays
/// an option. Nemotron comes last: it transcribes while the user speaks, but less accurately
/// than the TDT models.
enum ParakeetVersion: Hashable, CaseIterable {
    case ultra
    case v3
    case fluidSpeechPro
    case fluidSpeechMini
    case v2
    case nemotronStreaming
    /// A model the user imported; listed after the built-in models.
    case imported(ParakeetImportedModel)

    /// The built-in models, in the order they are offered.
    static let allCases: [ParakeetVersion] = [.ultra, .v3, .fluidSpeechPro, .fluidSpeechMini, .v2, .nemotronStreaming]

    /// Saved as the selected version; an imported model saves its model ID.
    var rawValue: String {
        switch self {
        case .ultra: "ultra"
        case .v3: "v3"
        case .fluidSpeechPro: "fluidSpeechPro"
        case .fluidSpeechMini: "fluidSpeechMini"
        case .v2: "v2"
        case .nemotronStreaming: "nemotronStreaming"
        case .imported(let model): model.id
        }
    }

    /// Built-in models only; imported ones are found through the plugin's model store.
    init?(rawValue: String) {
        guard let version = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = version
    }

    var importedModel: ParakeetImportedModel? {
        if case .imported(let model) = self { return model }
        return nil
    }

    /// The Fluid Speech model the plugin downloads itself; nil for every other model.
    var fluidSpeechModel: FluidSpeechModel? {
        switch self {
        case .fluidSpeechMini: return .mini
        case .fluidSpeechPro: return .pro
        default: return nil
        }
    }

    /// The Parakeet TDT decode contract; nil for Nemotron, which decodes in FluidAudio streams.
    var asrModelVersion: AsrModelVersion? {
        switch self {
        case .v2: return .v2
        case .v3: return .v3
        // Fluid Speech keeps Ultra's decoder, joint network and decode contract.
        case .ultra, .fluidSpeechMini, .fluidSpeechPro: return .ultra
        case .nemotronStreaming: return nil
        case .imported(let model): return model.asrModelVersion
        }
    }

    func requiredAsrModelVersion() throws -> AsrModelVersion {
        guard let asrModelVersion else {
            throw AsrModelsError.loadingFailed("\(modelDef.displayName) is not a Parakeet TDT model")
        }
        return asrModelVersion
    }

    /// Whether the host gets live sessions for this model: only Nemotron is a streaming model.
    var streamsLive: Bool {
        self == .nemotronStreaming
    }

    /// Whether Vocabulary Boosting and its CTC model work with this model's output.
    var supportsVocabularyBoosting: Bool {
        self != .nemotronStreaming
    }

    /// Hugging Face repository the model files come from.
    var huggingFaceRepository: String {
        switch self {
        case .v2: return Repo.parakeetV2.remotePath
        case .v3: return Repo.parakeetV3.remotePath
        case .ultra: return Repo.parakeetUltra.remotePath
        case .fluidSpeechMini: return FluidSpeechModel.mini.repository
        case .fluidSpeechPro: return FluidSpeechModel.pro.repository
        case .nemotronStreaming: return NemotronStreaming.repository
        // Imported models load from their own folder and never download.
        case .imported(let model): return model.origin
        }
    }

    /// Folder the model is installed in.
    var installDirectory: URL {
        switch self {
        case .v2: return AsrModels.defaultCacheDirectory(for: .v2)
        case .v3: return AsrModels.defaultCacheDirectory(for: .v3)
        case .ultra: return AsrModels.defaultCacheDirectory(for: .ultra)
        case .fluidSpeechMini: return FluidSpeechModel.mini.directory
        case .fluidSpeechPro: return FluidSpeechModel.pro.directory
        case .nemotronStreaming: return NemotronStreaming.directory
        case .imported(let model): return model.directory
        }
    }

    /// Model folders `AsrModels.download` fetches with its default int8 encoder, or that
    /// the plugin downloads itself for Fluid Speech and Nemotron.
    var requiredModelFiles: Set<String> {
        switch self {
        case .v2: return ModelNames.ASR.requiredModels
        case .v3, .ultra: return ModelNames.ASR.requiredModelsV3()
        case .fluidSpeechMini, .fluidSpeechPro: return FluidSpeechModel.modelFolders
        case .nemotronStreaming: return NemotronStreaming.modelFolders
        case .imported: return Set(ParakeetModelImport.Role.allCases.map(\.installedName))
        }
    }

    /// Fluid Speech's joint network has no top-K outputs, so it keeps the plain name.
    var jointFileName: String {
        switch self {
        case .v2, .fluidSpeechMini, .fluidSpeechPro: return ModelNames.ASR.jointFile
        case .v3, .ultra: return ModelNames.ASR.jointV3File
        case .nemotronStreaming: return ModelNames.NemotronMultilingualStreaming.jointFile
        case .imported: return ParakeetModelImport.jointFileName
        }
    }

    /// FluidAudio filters tokens by a language's script through the joint network's top-K
    /// outputs, which Fluid Speech does not have; Fluid Speech Pro detects the language itself
    /// and v2 ignores the hint. Nemotron takes the language as its prompt.
    var acceptsLanguageHint: Bool {
        if case .imported(let model) = self { return model.settings.hasTopK }
        return fluidSpeechModel == nil
    }

    var modelDef: ParakeetModelDef {
        switch self {
        case .v2:
            return ParakeetModelDef(
                id: "parakeet-tdt-0.6b-v2",
                displayName: "Parakeet TDT v2",
                sizeDescription: String(localized: "~600 MB", bundle: Bundle(for: ParakeetPlugin.self)),
                ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: ParakeetPlugin.self))
            )
        case .v3:
            return ParakeetModelDef(
                id: "parakeet-tdt-0.6b-v3",
                displayName: "Parakeet TDT v3",
                sizeDescription: String(localized: "~600 MB", bundle: Bundle(for: ParakeetPlugin.self)),
                ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: ParakeetPlugin.self))
            )
        case .ultra:
            return ParakeetModelDef(
                id: "parakeet-ultra",
                displayName: "Parakeet Ultra",
                sizeDescription: String(localized: "~630 MB", bundle: Bundle(for: ParakeetPlugin.self)),
                ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: ParakeetPlugin.self))
            )
        case .fluidSpeechPro:
            return ParakeetModelDef(
                id: "fluid-speech-pro",
                displayName: "Fluid Speech Pro",
                sizeDescription: String(localized: "~650 MB", bundle: Bundle(for: ParakeetPlugin.self)),
                ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: ParakeetPlugin.self))
            )
        case .fluidSpeechMini:
            return ParakeetModelDef(
                id: "fluid-speech-mini",
                displayName: "Fluid Speech Mini",
                sizeDescription: String(localized: "~250 MB", bundle: Bundle(for: ParakeetPlugin.self)),
                ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: ParakeetPlugin.self))
            )
        case .nemotronStreaming:
            return ParakeetModelDef(
                id: "nemotron-3.5-asr-streaming-0.6b",
                displayName: "Nemotron 3.5 ASR Streaming",
                sizeDescription: String(localized: "~665 MB", bundle: Bundle(for: ParakeetPlugin.self)),
                ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: ParakeetPlugin.self))
            )
        case .imported(let model):
            return ParakeetModelDef(
                id: model.id,
                displayName: model.displayName,
                sizeDescription: model.sizeDescription,
                ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: ParakeetPlugin.self))
            )
        }
    }

    var supportedLanguages: [String] {
        switch self {
        case .v2, .fluidSpeechMini:
            return ["en"]
        case .imported(let model) where model.asrModelVersion == .v2:
            return ["en"]
        case .v3, .ultra, .fluidSpeechPro, .imported:
            return ["bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk"]
        case .nemotronStreaming:
            return NemotronStreaming.supportedLanguages
        }
    }

    var languageCount: Int {
        supportedLanguages.count
    }

    func settingsDescription(bundle: Bundle) -> String {
        switch self {
        case .v2:
            return String(localized: "NVIDIA Parakeet TDT V2 - extremely fast on Apple Silicon. English only, highest recall. No API key required.", bundle: bundle)
        case .v3:
            return String(localized: "NVIDIA Parakeet TDT - extremely fast on Apple Silicon. 25 European languages, no API key required.", bundle: bundle)
        case .ultra:
            return String(localized: "Moondream Parakeet Ultra - Parakeet TDT v3 trained further for higher accuracy. 25 European languages, no API key required.", bundle: bundle)
        case .fluidSpeechPro:
            // CC BY 4.0 asks for this attribution wherever the model is offered.
            return String(localized: "Fluid Speech Pro by FluidVoice, built on NVIDIA Parakeet TDT 0.6B v3 and Moondream Parakeet Ultra. Most accurate in English, 25 European languages, no API key required.", bundle: bundle)
        case .fluidSpeechMini:
            // CC BY 4.0 asks for this attribution wherever the model is offered.
            return String(localized: "Fluid Speech Mini by FluidVoice, built on NVIDIA Parakeet TDT 0.6B v3 and Moondream Parakeet Ultra. Smallest download, English only, no API key required.", bundle: bundle)
        case .nemotronStreaming:
            return String(localized: "NVIDIA Nemotron 3.5 ASR Streaming - streams as you speak, so the text is ready when you stop. 28 languages, no API key required.", bundle: bundle)
        case .imported(let model):
            return String(localized: "Imported model from \(model.origin)", bundle: bundle)
        }
    }

    /// Built-in models only; `ParakeetPlugin.version(forModelId:)` also finds imported ones.
    static func from(modelId: String) -> ParakeetVersion? {
        allCases.first { $0.modelDef.id == modelId }
    }
}

// MARK: - Pinned Downloads

/// A model the plugin downloads itself from a reviewed Hugging Face revision. Files land in a
/// staging folder that mirrors the repository, so an interrupted download resumes, and the
/// model moves into place only once every file has the size the repository lists.
struct PinnedModelDownload: Sendable {
    typealias FileLister = @Sendable () async throws -> [PluginHuggingFaceDownloadSize.RemoteFile]
    typealias FileDownloader = @Sendable (_ remotePath: String, _ destination: URL) async throws -> Void

    struct DownloadError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    let modelName: String
    let repository: String
    let revision: String
    /// Folder inside the repository that holds the model; nil for the repository root.
    let repositoryFolder: String?
    /// `fnmatch` globs matched against full repository paths.
    let filePatterns: [String]
    let directory: URL
    let isInstalled: @Sendable (URL) -> Bool

    var stagingDirectory: URL {
        Self.stagingDirectory(for: directory)
    }

    static func stagingDirectory(for directory: URL) -> URL {
        directory.deletingLastPathComponent()
            .appendingPathComponent(".\(directory.lastPathComponent).download", isDirectory: true)
    }

    /// Downloads the pinned revision into `directory`, skipping files a previous attempt finished.
    func install(
        listFiles: FileLister,
        downloadFile: FileDownloader,
        progress: @Sendable (Double) -> Void
    ) async throws {
        guard !isInstalled(directory) else { return }
        let files = try await listFiles()
        guard !files.isEmpty else {
            throw DownloadError(message: "\(modelName) has no files at revision \(revision)")
        }
        let staging = stagingDirectory
        let fileManager = FileManager.default
        let total = max(1, files.reduce(Int64(0)) { $0 + $1.size })
        var completed: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            guard Self.isSafeRelativePath(file.path), isInsideModelFolder(file.path) else {
                throw DownloadError(message: "Unexpected file path in \(modelName): \(file.path)")
            }
            let target = staging.appendingPathComponent(file.path, isDirectory: false)
            if Self.fileSize(of: target) != file.size {
                try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await downloadFile(file.path, target)
                guard Self.fileSize(of: target) == file.size else {
                    try? fileManager.removeItem(at: target)
                    throw DownloadError(message: "Incomplete download of \(file.path)")
                }
            }
            completed += file.size
            progress(Double(completed) / Double(total))
        }
        let stagedModel = repositoryFolder.map { staging.appendingPathComponent($0, isDirectory: true) } ?? staging
        guard isInstalled(stagedModel) else {
            throw DownloadError(message: "\(modelName) is missing model files after the download")
        }
        if fileManager.fileExists(atPath: directory.path) {
            try fileManager.removeItem(at: directory)
        }
        try fileManager.moveItem(at: stagedModel, to: directory)
        if repositoryFolder != nil {
            // Only the emptied folders of the repository layout remain.
            try? fileManager.removeItem(at: staging)
        }
    }

    func listRemoteFiles(token: String?) async throws -> [PluginHuggingFaceDownloadSize.RemoteFile] {
        try await PluginHuggingFaceDownloadSize.files(
            repositoryID: repository,
            revision: revision,
            path: repositoryFolder,
            matching: filePatterns,
            token: token
        )
    }

    func downloadRemoteFile(_ remotePath: String, to destination: URL, token: String?) async throws {
        try PluginHTTPClient.ensureNetworkAccessIsAllowed()
        guard let url = URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(remotePath)") else {
            throw DownloadError(message: "Invalid \(modelName) file path: \(remotePath)")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 600
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (temporaryFile, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporaryFile) }
        guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode
            throw DownloadError(message: "HTTP \(status.map(String.init) ?? "error") while downloading \(remotePath)")
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: temporaryFile, to: destination)
    }

    /// Files download into the staging folder and move into place when complete, so the
    /// staging folder holds the bytes a previous attempt already fetched.
    func reserveDiskSpace(token: String?) async throws -> PluginDownloadSpaceReservation? {
        try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
            repositoryID: repository,
            revision: revision,
            path: repositoryFolder,
            matching: filePatterns,
            token: token,
            destination: directory,
            trackedDirectory: stagingDirectory,
            localRepositoryRoot: stagingDirectory,
            modelName: modelName
        )
    }

    private func isInsideModelFolder(_ path: String) -> Bool {
        guard let repositoryFolder else { return true }
        return path.hasPrefix(repositoryFolder + "/")
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.hasPrefix("/") && !components.isEmpty
            && components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func fileSize(of url: URL) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = attributes[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }
}

// MARK: - Fluid Speech

/// Fluid Speech Mini and Pro (FluidVoice-Labs, CC BY 4.0) are Parakeet fine-tunes that FluidAudio's
/// model registry does not list, so the plugin downloads their Core ML folders itself, pinned to
/// a reviewed revision, next to FluidAudio's own Parakeet folders. Both share Ultra's decoder and
/// decode contract and the same folder layout.
struct FluidSpeechModel: Sendable, Equatable {
    let name: String
    let repository: String
    let revision: String

    static let mini = FluidSpeechModel(
        name: "Fluid Speech Mini",
        repository: "FluidVoice-Labs/fluid-speech-mini-coreml",
        revision: "d81c3160dfe5a5e1f8f7267164a07d30617a3a1a"
    )
    static let pro = FluidSpeechModel(
        name: "Fluid Speech Pro",
        repository: "FluidVoice-Labs/fluid-speech-pro-coreml",
        revision: "3b9d38a93d606f84011e5a0a669b7ea146375a22"
    )

    static let modelFolders: Set<String> = [
        ModelNames.ASR.preprocessorFile,
        ModelNames.ASR.encoderFile,
        ModelNames.ASR.decoderFile,
        ModelNames.ASR.jointFile,
    ]
    static let filePatterns = modelFolders.sorted().map { "\($0)/*" } + [ModelNames.ASR.vocabularyFile]

    /// Named after the repository, such as "fluid-speech-mini-coreml".
    var directory: URL {
        AsrModels.defaultCacheDirectory(for: .v3)
            .deletingLastPathComponent()
            .appendingPathComponent(String(repository.split(separator: "/").last!), isDirectory: true)
    }

    var download: PinnedModelDownload {
        download(into: directory)
    }

    func download(into directory: URL) -> PinnedModelDownload {
        PinnedModelDownload(
            modelName: name,
            repository: repository,
            revision: revision,
            repositoryFolder: nil,
            filePatterns: Self.filePatterns,
            directory: directory,
            isInstalled: { FluidSpeechModel.isInstalled(at: $0) }
        )
    }

    /// Files land here first and move into place once all of them are complete, so an
    /// interrupted download resumes instead of leaving a broken model folder.
    static func stagingDirectory(for directory: URL) -> URL {
        PinnedModelDownload.stagingDirectory(for: directory)
    }

    static func isInstalled(at directory: URL) -> Bool {
        let fileManager = FileManager.default
        let foldersExist = modelFolders.allSatisfy {
            fileManager.fileExists(atPath: directory.appendingPathComponent($0).appendingPathComponent("coremldata.bin").path)
        }
        let vocabulary = directory.appendingPathComponent(ModelNames.ASR.vocabularyFile)
        return foldersExist && (PinnedModelDownload.fileSize(of: vocabulary) ?? 0) > 0
    }

    typealias FileLister = PinnedModelDownload.FileLister
    typealias FileDownloader = PinnedModelDownload.FileDownloader
    typealias DownloadError = PinnedModelDownload.DownloadError

    /// Downloads the pinned revision into `directory`, skipping files a previous attempt finished.
    func install(
        into directory: URL? = nil,
        listFiles: FileLister,
        downloadFile: FileDownloader,
        progress: @Sendable (Double) -> Void
    ) async throws {
        try await download(into: directory ?? self.directory)
            .install(listFiles: listFiles, downloadFile: downloadFile, progress: progress)
    }

    func listRemoteFiles(token: String?) async throws -> [PluginHuggingFaceDownloadSize.RemoteFile] {
        try await download.listRemoteFiles(token: token)
    }

    func downloadRemoteFile(_ remotePath: String, to destination: URL, token: String?) async throws {
        try await download.downloadRemoteFile(remotePath, to: destination, token: token)
    }
}

// MARK: - Nemotron Streaming

/// NVIDIA Nemotron 3.5 ASR Streaming 0.6B (OpenMDW-1.1), in the Core ML build from FluidAudio's
/// model registry. FluidAudio downloads it from the repository's main branch, so the plugin
/// downloads it itself, pinned to a reviewed revision, next to FluidAudio's Parakeet folders.
enum NemotronStreaming {
    static let repository = Repo.nemotronMultilingual.remotePath
    static let revision = "1a41b75758b0337ff67db7d5408280aaaf23074e"
    /// The full-vocabulary model serves every language below; the repository's smaller Latin
    /// model only six. 1120 ms chunks keep the live text about a second behind the speech and
    /// had the lowest error rates of the four chunk sizes in the repository's benchmarks.
    static let variantFolder = "multilingual/1120ms"
    static let decoderJointFile = "decoder_joint.mlmodelc"
    /// The Core ML models FluidAudio loads; its mel front end replaced the preprocessor model.
    static let modelFolders: Set<String> = [
        ModelNames.NemotronMultilingualStreaming.encoderFile,
        ModelNames.NemotronMultilingualStreaming.decoderFile,
        ModelNames.NemotronMultilingualStreaming.jointFile,
        decoderJointFile,
    ]
    static let configurationFiles = [
        ModelNames.NemotronMultilingualStreaming.metadata,
        ModelNames.NemotronMultilingualStreaming.tokenizer,
    ]
    static let filePatterns = modelFolders.sorted().map { "\(variantFolder)/\($0)/*" }
        + configurationFiles.map { "\(variantFolder)/\($0)" }

    static var directory: URL {
        AsrModels.defaultCacheDirectory(for: .v3)
            .deletingLastPathComponent()
            .appendingPathComponent("nemotron-3.5-asr-streaming-multilingual-1120ms", isDirectory: true)
    }

    static var download: PinnedModelDownload {
        download(into: directory)
    }

    static func download(into directory: URL) -> PinnedModelDownload {
        PinnedModelDownload(
            modelName: "Nemotron 3.5 ASR Streaming",
            repository: repository,
            revision: revision,
            repositoryFolder: variantFolder,
            filePatterns: filePatterns,
            directory: directory,
            isInstalled: { NemotronStreaming.isInstalled(at: $0) }
        )
    }

    static func isInstalled(at directory: URL) -> Bool {
        let fileManager = FileManager.default
        let foldersExist = modelFolders.allSatisfy {
            fileManager.fileExists(atPath: directory.appendingPathComponent($0).appendingPathComponent("coremldata.bin").path)
        }
        return foldersExist && configurationFiles.allSatisfy {
            (PinnedModelDownload.fileSize(of: directory.appendingPathComponent($0)) ?? 0) > 0
        }
    }

    /// Loads the installed Core ML models once; every stream shares them.
    static func loadInstalledModels(from directory: URL = NemotronStreaming.directory) async throws -> ParakeetNemotronStreamFactory {
        .fluidAudio(try await StreamingNemotronMultilingualAsrManager.preloadShared(from: directory))
    }

    /// The 32 locales NVIDIA's model card lists as transcribing out of the box, by TypeWhisper
    /// language code. The first is the prompt when only the language is known. The card's
    /// eight adaptation-ready locales need fine-tuning first, so they are not offered.
    static let promptLocales: [String: [String]] = [
        "ar": ["ar-AR"], "bg": ["bg-BG"], "cs": ["cs-CZ"], "da": ["da-DK"], "de": ["de-DE"],
        "en": ["en-US", "en-GB"], "es": ["es-US", "es-ES"], "et": ["et-EE"], "fi": ["fi-FI"],
        "fr": ["fr-FR", "fr-CA"], "hi": ["hi-IN"], "hr": ["hr-HR"], "hu": ["hu-HU"], "it": ["it-IT"],
        "ja": ["ja-JP"], "ko": ["ko-KR"], "nl": ["nl-NL"], "no": ["nb-NO"], "pl": ["pl-PL"],
        "pt": ["pt-BR", "pt-PT"], "ro": ["ro-RO"], "ru": ["ru-RU"], "sk": ["sk-SK"], "sv": ["sv-SE"],
        "tr": ["tr-TR"], "uk": ["uk-UA"], "vi": ["vi-VN"], "zh": ["zh-CN"],
    ]

    static let supportedLanguages = promptLocales.keys.sorted()
}

// MARK: - Nemotron Streams

struct ParakeetNemotronStreamOutput: Sendable {
    let text: String
    let tokenTimings: [TokenTiming]
    /// Language tag the model emitted, such as "de-DE".
    let detectedLanguage: String?
}

/// One decode stream on the loaded Nemotron model, with its own caches and decoder state.
protocol ParakeetNemotronStream: AnyObject, Sendable {
    /// Decodes every complete chunk of the audio so far; the rest waits for more audio.
    func process(_ samples: [Float]) async throws
    /// Decodes the remaining audio and returns the transcript of the whole stream.
    func finish() async throws -> ParakeetNemotronStreamOutput
}

/// Opens decode streams on the loaded Nemotron model, prompted with a locale such as "de-DE"
/// or, with nil, detecting the language. A stream reports its running transcript to
/// `onPartial` as chunks decode.
struct ParakeetNemotronStreamFactory: Sendable {
    let open: @Sendable (
        _ languagePrompt: String?,
        _ onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> any ParakeetNemotronStream

    static func fluidAudio(_ models: SharedNemotronMultilingualModels) -> ParakeetNemotronStreamFactory {
        ParakeetNemotronStreamFactory { languagePrompt, onPartial in
            try await FluidAudioNemotronStream(models: models, languagePrompt: languagePrompt, onPartial: onPartial)
        }
    }
}

/// The 5,000 most frequent words of German, English, Spanish, French, Italian and Dutch
/// (`common-words.txt`, from the Leipzig Corpora Collection, see THIRD_PARTY_LICENSE.txt). Past
/// this rank a word appears only a few times even in an hour of speech.
enum ParakeetCommonWords {
    private static let words: Set<String> = {
        guard let url = parakeetPluginBundle.url(forResource: "common-words", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map(String.init))
    }()

    static var isEmpty: Bool { words.isEmpty }

    /// Ignores case and the punctuation at either end: "Und," and "und" are the same word.
    static func contains(_ word: String) -> Bool {
        words.contains(word.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased())
    }
}

private let parakeetPluginBundle: Bundle = {
#if SWIFT_PACKAGE
    Bundle.module
#else
    Bundle(for: ParakeetPlugin.self)
#endif
}()

/// Vocabulary Boosting may only rewrite words the spell checker does not know or that are rare.
/// Without this, Automatic terms turned 15 of 352 English and 20 of 261 German benchmark clips
/// without any term into worse text ("Sie hat" -> "Siobhan", "my grandpa" -> "my Grafana").
enum ParakeetVocabularyGuard {
    /// Keeps each change between `original` and `rescored` that `accepts` allows, and the
    /// original words everywhere else.
    ///
    /// `personalNames` are the words of `original` that `personalNames(in:language:)` takes for
    /// names of people; without them every known word outside the rules of `isSettled` is settled.
    static func filter(
        original: String,
        rescored: String,
        personalNames: Set<String> = [],
        isKnownWord: (String) -> Bool
    ) -> String {
        guard original != rescored else { return original }
        let before = original.split(whereSeparator: \.isWhitespace).map(String.init)
        let after = rescored.split(whereSeparator: \.isWhitespace).map(String.init)
        var removed = Set<Int>()
        var inserted = Set<Int>()
        // Compared without sentence punctuation: a word that only lost its comma is no change, so
        // it cannot vouch for the word after it ("Zorvanek, I" -> "Zorvanek Media").
        for change in after.map(withoutDelimiters).difference(from: before.map(withoutDelimiters)) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): inserted.insert(offset)
            }
        }

        var output: [String] = []
        var acceptedAny = false
        var i = 0
        var j = 0
        while i < before.count || j < after.count {
            if i < before.count, j < after.count, !removed.contains(i), !inserted.contains(j) {
                output.append(before[i])
                i += 1
                j += 1
                continue
            }
            var replaced: [String] = []
            var replacement: [String] = []
            while (i < before.count && removed.contains(i)) || (j < after.count && inserted.contains(j)) {
                while i < before.count, removed.contains(i) { replaced.append(before[i]); i += 1 }
                while j < after.count, inserted.contains(j) { replacement.append(after[j]); j += 1 }
            }
            if accepts(replaced: replaced, replacement: replacement, personalNames: personalNames, isKnownWord: isKnownWord) {
                acceptedAny = true
                output += carryingDelimiters(from: replaced, to: replacement)
            } else {
                output += replaced
            }
        }
        return acceptedAny ? output.joined(separator: " ") : original
    }

    /// A change is kept when it only joins, recases or adds symbols to words ("type whisper" ->
    /// "TypeWhisper", "C" -> "C++"), or when it rewrites at least one word that is not
    /// `isSettled` and every settled word it removes is spelled inside the term ("PostGur SQL" ->
    /// "PostgreSQL", but not "Tasmine sent" -> "Tasmeen"). A word of one or two letters is spelled
    /// inside almost any term, so it does not count there: "Ask Tasmine, a friend" stays. A
    /// settled word may also go when the change draws it into fewer words with no punctuation
    /// between them and the term is about as long as those words, as with a name heard in pieces
    /// ("Corbin Jan" -> "Korbinian"). With a comma between them ("Corbin, Jan") or a term much
    /// shorter than the words ("Tasmine sent"), the term would swallow a word of the sentence.
    static func accepts(
        replaced: [String],
        replacement: [String],
        personalNames: Set<String> = [],
        isKnownWord: (String) -> Bool
    ) -> Bool {
        guard !replaced.isEmpty, !replacement.isEmpty else { return false }
        if joiningKey(replaced) == joiningKey(replacement) {
            return edgeSymbols(replaced).isSubset(of: edgeSymbols(replacement))
        }
        // Only the punctuation around the whole run is carried over, so a change in the number of
        // words may not cross punctuation inside it: "Kay, Mana", "Kay— Mana" and "Kay—+ Mana"
        // stay even when neither word is settled. Symbols next to the punctuation do not hide it.
        if replaced.count > 1, replaced.count != replacement.count {
            let isEdge: (Character) -> Bool = { $0.isPunctuation || $0.isSymbol }
            let inner = replaced.dropLast().contains { word in
                word.reversed().prefix(while: isEdge).contains(where: \.isPunctuation)
            } || replaced.dropFirst().contains { word in
                word.prefix(while: isEdge).contains(where: \.isPunctuation)
            }
            guard !inner else { return false }
        }
        let term = letters(replacement.joined())
        let settled = replaced.map { isSettled(bare($0), personalNames: personalNames, isKnownWord: isKnownWord) }
        let joinsPieces = replaced.count > replacement.count
            && term.count * 5 >= letters(replaced.joined()).count * 4
            && replaced.dropLast().allSatisfy { $0.last.map { $0.isLetter || $0.isNumber } ?? false }
        return settled.contains(false) && zip(replaced, settled).allSatisfy { word, isSettled in
            let spelled = letters(word)
            return !isSettled || joinsPieces || (spelled.count > 2 && term.contains(spelled))
        }
    }

    /// A word the rescoring may not take on its own: one without letters, or one the spell
    /// checker knows that is short ("I"), among the most frequent words (`ParakeetCommonWords`:
    /// "morgen", "keine", "soon"), starts in lower case ("maximalen") or is no name of a person
    /// in the sentence (`personalNames`: "Die Rendite", "Postgres"). A rare known name stays
    /// open, because the model often hears a rare name as another name ("Kristof" for
    /// "Krzysztof", "Annalise" for "Anneliese"), and the CTC model has already compared both on
    /// the audio. Without the word list every known word is settled.
    ///
    /// The iOS app leaves every rare known word open for Cohere. Here that rule turned 10 instead
    /// of 2 of 3,140 benchmark clips of ordinary speech into worse text with a dictionary of
    /// names ("Parameter" -> "Parakeet", "in die Knie, Die Mutter" -> "in Dietlinde Mutter").
    static func isSettled(_ word: String, personalNames: Set<String> = [], isKnownWord: (String) -> Bool) -> Bool {
        guard word.contains(where: \.isLetter) else { return true }
        guard isKnownWord(word) else { return false }
        return word.count <= 2
            || word.first?.isLowercase == true
            || ParakeetCommonWords.isEmpty
            || ParakeetCommonWords.contains(word)
            || !personalNames.contains(word)
    }

    /// The words of `text` that the system's name tagger takes for names of people in their
    /// sentence ("Thanks, Kristof." but not "Die Rendite stieg."), in the dictation `language`
    /// or, when it is detected, in the language the tagger recognizes.
    static func personalNames(in text: String, language: String?) -> Set<String> {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        let code = language?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init)
        if let code, !["", "auto", "und"].contains(code) {
            tagger.setLanguage(NLLanguage(rawValue: code), range: text.startIndex..<text.endIndex)
        }
        var names = Set<String>()
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitPunctuation, .omitWhitespace]
        ) { tag, range in
            if tag == .personalName { names.insert(String(text[range])) }
            return true
        }
        return names
    }

    /// The word without the sentence punctuation around it.
    private static func withoutDelimiters(_ word: String) -> String {
        String(word.drop { openingDelimiters.contains($0) }
            .reversed().drop { trailingDelimiters.contains($0) }.reversed())
    }

    /// Symbols such as "+" and "#" belong to terms ("C++", "C#"), so only sentence punctuation
    /// and closing quotes and brackets are carried over.
    private static let trailingDelimiters: Set<Character> = [
        ".", ",", ";", ":", "!", "?", "…", "\"", "'", "”", "’", "»", ")", "]", "}",
    ]

    private static let openingDelimiters: Set<Character> = ["\"", "'", "“", "‘", "„", "«", "(", "[", "{"]

    /// The rescorer drops the punctuation around a word it replaces: "to Tasmine." becomes
    /// "to Tasmeen", and "(C.)" becomes "C++".
    static func carryingDelimiters(from replaced: [String], to replacement: [String]) -> [String] {
        guard let first = replaced.first, let last = replaced.last, !replacement.isEmpty else { return replacement }
        var words = replacement
        let leading = String(first.prefix { openingDelimiters.contains($0) })
        if !leading.isEmpty {
            words[0] = leading + String(words[0].drop { openingDelimiters.contains($0) })
        }
        let trailing = String(last.reversed().prefix { trailingDelimiters.contains($0) }.reversed())
        if !trailing.isEmpty {
            let end = words.count - 1
            words[end] = String(words[end].reversed().drop { trailingDelimiters.contains($0) }.reversed()) + trailing
        }
        return words
    }

    /// Symbols at the outer edges that belong to the word, not the sentence, such as "++" in C++.
    private static func edgeSymbols(_ words: [String]) -> Set<Character> {
        let text = words.joined()
        let isEdge: (Character) -> Bool = { $0.isPunctuation || $0.isSymbol }
        let leading = text.prefix(while: isEdge).filter { !openingDelimiters.contains($0) }
        let trailing = text.reversed().prefix(while: isEdge).filter { !trailingDelimiters.contains($0) }
        return Set(leading).union(trailing)
    }

    /// The dictation language, or the user's languages when it is detected ("auto" or "und"
    /// name none, as an API request may send), plus English, which users mix into every language.
    @MainActor
    static func spellCheckLanguages(
        for language: String?,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> [String] {
        let available = NSSpellChecker.shared.availableLanguages
        let named = language.flatMap { ["", "auto", "und"].contains($0.lowercased()) ? nil : $0 }
        let requested = (named.map { [$0] } ?? preferredLanguages) + ["en"]
        var languages: [String] = []
        for code in requested {
            let primary = code.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            guard let match = available.first(where: { $0 == primary })
                ?? available.first(where: { $0.hasPrefix(primary + "_") }),
                !languages.contains(match) else { continue }
            languages.append(match)
        }
        return languages
    }

    @MainActor
    static func isKnownWord(_ word: String, languages: [String]) -> Bool {
        let checker = NSSpellChecker.shared
        return languages.contains { language in
            checker.checkSpelling(
                of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
            ).location == NSNotFound
        }
    }

    private static func bare(_ word: String) -> String {
        word.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    /// Ignores case, spaces and the symbols at the outer edges ("C" -> "C++", "NET" -> ".NET"),
    /// but not punctuation inside a word or accents, so "can't" -> "cant" and "schon" -> "schön"
    /// are not a mere recasing.
    private static func joiningKey(_ words: [String]) -> String {
        words.joined()
            .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    private static func letters(_ text: String) -> String {
        String(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber })
    }
}

/// A FluidAudio streaming manager on the shared Core ML models. Releasing the stream frees
/// its state; the shared models stay loaded.
final class FluidAudioNemotronStream: ParakeetNemotronStream {
    private let manager = StreamingNemotronMultilingualAsrManager()

    init(
        models: SharedNemotronMultilingualModels,
        languagePrompt: String?,
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws {
        try await manager.loadFromShared(models)
        await manager.setLanguage(languagePrompt)
        await manager.setPartialCallback(onPartial)
    }

    func process(_ samples: [Float]) async throws {
        _ = try await manager.process(samples: samples)
    }

    func finish() async throws -> ParakeetNemotronStreamOutput {
        let (text, tokenTimings) = try await manager.finishWithTokenTimings()
        return ParakeetNemotronStreamOutput(
            text: text,
            tokenTimings: tokenTimings,
            detectedLanguage: await manager.detectedLanguage()
        )
    }
}

/// Passes a stream's running transcript to the host until the session finishes, is
/// cancelled, or the host stops asking, so it holds no host callback afterwards.
final class ParakeetNemotronProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var onProgress: (@Sendable (String) -> Bool)?

    init(_ onProgress: @escaping @Sendable (String) -> Bool) {
        self.onProgress = onProgress
    }

    func forward(_ text: String) {
        let text = ParakeetPlugin.removingUnknownTokens(from: text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let onProgress = lock.withLock({ self.onProgress }) else { return }
        if !onProgress(text) {
            close()
        }
    }

    func close() {
        lock.withLock { onProgress = nil }
    }
}

/// A live transcription on the loaded Nemotron model: audio decodes as it arrives, and
/// `finish` decodes the rest and returns the transcript of the whole session.
final class ParakeetNemotronLiveSession: LiveTranscriptionSession, @unchecked Sendable {
    private let lock = NSLock()
    private var stream: (any ParakeetNemotronStream)?
    private let relay: ParakeetNemotronProgressRelay
    /// Keeps appended audio in order and lets `finish` wait for audio still decoding.
    private let gate = AsyncTranscriptionGate()

    init(stream: any ParakeetNemotronStream, relay: ParakeetNemotronProgressRelay) {
        self.stream = stream
        self.relay = relay
    }

    func appendAudio(samples: [Float]) async throws {
        try await gate.withLock { [self] in
            guard let stream = lock.withLock({ self.stream }) else { throw CancellationError() }
            try await stream.process(samples)
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        try await gate.withLock { [self] in
            guard let stream = takeStream() else { throw CancellationError() }
            defer { relay.close() }
            return ParakeetPlugin.nemotronResult(from: try await stream.finish())
        }
    }

    /// Ends the session at once: progress stops and the stream is released, after any
    /// audio still decoding.
    func cancel() async {
        _ = takeStream()
        relay.close()
    }

    private func takeStream() -> (any ParakeetNemotronStream)? {
        lock.withLock {
            let stream = self.stream
            self.stream = nil
            return stream
        }
    }
}

// MARK: - Model Types

struct ParakeetModelDef {
    let id: String
    let displayName: String
    let sizeDescription: String
    let ramRequirement: String
}

enum ParakeetModelState: Equatable {
    case notLoaded
    case downloading
    case ready
    case error(String)
}

enum CtcModelState: Equatable {
    case notDownloaded
    case downloading
    case ready
    case error(String)
}

struct ParakeetVocabularyBoostingError: LocalizedError, Equatable, Sendable {
    let message: String

    var errorDescription: String? { message }
}

private struct ParakeetVocabularyAssetHTTPError: LocalizedError, Sendable {
    let description: String
    let statusCode: Int?

    var errorDescription: String? {
        guard let statusCode else {
            return "Invalid HTTP response while downloading \(description)"
        }
        return "HTTP \(statusCode) while downloading \(description)"
    }
}

private enum ParakeetVocabularyAssetError: LocalizedError {
    case downloadFailed(version: ParakeetVersion, underlying: Error)
    case emptyDownload(version: ParakeetVersion)
    case installFailed(version: ParakeetVersion, path: URL, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let version, let underlying):
            return "Failed to download Parakeet vocabulary file for \(version.modelDef.displayName): \(underlying.localizedDescription)"
        case .emptyDownload(let version):
            return "Failed to download Parakeet vocabulary file for \(version.modelDef.displayName): downloaded file was empty"
        case .installFailed(let version, let path, let underlying):
            return "Failed to install Parakeet vocabulary file for \(version.modelDef.displayName) at \(path.path): \(underlying.localizedDescription)"
        }
    }
}

// MARK: - Settings View

private struct ParakeetSettingsView: View {
    let plugin: ParakeetPlugin
    private let bundle = Bundle(for: ParakeetPlugin.self)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.pluginSettingsClose) private var closeSettings
    @State private var selectedVersion: ParakeetVersion = .ultra
    @State private var modelState: ParakeetModelState = .notLoaded
    @State private var downloadProgress: Double = 0
    @State private var downloadedVersions: Set<ParakeetVersion> = []
    @State private var versions: [ParakeetVersion] = ParakeetVersion.allCases
    @State private var pendingDeletion: ParakeetImportedModel?
    @State private var deletionError: String?
    @State private var onDemandModelId: String?
    @State private var hfTokenInput = ""
    @State private var showHfToken = false
    @State private var isValidatingToken = false
    @State private var tokenValidationResult: Bool?
    @State private var boostingEnabled: Bool = false
    @State private var ctcModelState: CtcModelState = .notDownloaded
    @State private var boostingTermCount: Int = 0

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

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Hugging Face Token", bundle: bundle)
                        .font(.subheadline)
                        .fontWeight(.medium)

                    Text("Optional. Increases download rate limits. Free at [huggingface.co/settings/tokens](https://app.typewhisper.com/go/api-key/parakeet)", bundle: bundle)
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
                            ProgressView()
                                .controlSize(.small)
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
                                    ? String(localized: "Valid Hugging Face Token", bundle: bundle)
                                    : String(localized: "Invalid Hugging Face Token", bundle: bundle)
                            )
                            .font(.caption)
                            .foregroundStyle(tokenValidationResult ? .green : .red)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Model Version", bundle: bundle)
                            .font(.subheadline)
                            .fontWeight(.medium)
                        Spacer()
                        PluginModelImportButton(importer: plugin, bundle: bundle)
                    }

                    ForEach(versions, id: \.self) { version in
                        modelRow(for: version)
                    }

                    if let deletionError {
                        Text(deletionError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .confirmationDialog(
                    Text("Delete \(pendingDeletion?.displayName ?? "")?", bundle: bundle),
                    isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })
                ) {
                    Button(String(localized: "Delete", bundle: bundle), role: .destructive) {
                        if let pendingDeletion { delete(pendingDeletion) }
                    }
                } message: {
                    Text("The imported model files are removed from TypeWhisper. Your original files are not changed.", bundle: bundle)
                }

                // Nemotron takes no dictionary terms, so Vocabulary Boosting does not apply.
                if case .ready = modelState, selectedVersion.supportsVocabularyBoosting {
                    Divider()
                    vocabularyBoostingSection
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()

            // Embedded in the host's settings page there is nothing to close.
            if plugin.canDismissSettingsAfterSetup, closeSettings != nil {
                Divider()

                HStack {
                    Spacer()

                    Button(String(localized: "Done", bundle: bundle)) {
                        finishSetupAndClose()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
                .padding()
                .background(.bar)
            }
        }
        .onAppear {
            syncViewStateFromPlugin()
            if let token = plugin._hfToken, !token.isEmpty {
                hfTokenInput = token
            }
        }
        .onReceive(pollTimer) { _ in
            syncViewStateFromPlugin()
        }
        .onChange(of: hfTokenInput) { _, newValue in
            let trimmedValue = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedValue != storedHfToken {
                tokenValidationResult = nil
            }
        }
    }

    private func modelRow(for version: ParakeetVersion) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(version.modelDef.displayName)
                    .font(.body)
                Text("\(version.modelDef.sizeDescription) - RAM: \(version.modelDef.ramRequirement)", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(version.settingsDescription(bundle: bundle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            HStack(spacing: 6) {
                modelAction(for: version)
                if let model = version.importedModel {
                    Button {
                        pendingDeletion = model
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(modelState == .downloading)
                    .help(Text("Delete \(model.displayName)", bundle: bundle))
                    .accessibilityLabel(Text("Delete \(model.displayName)", bundle: bundle))
                }
            }
        }
    }

    private func delete(_ model: ParakeetImportedModel) {
        do {
            try plugin.deleteImportedModel(model.id)
            deletionError = nil
        } catch {
            deletionError = error.localizedDescription
        }
        pendingDeletion = nil
        syncViewStateFromPlugin()
    }

    @ViewBuilder
    private func modelAction(for version: ParakeetVersion) -> some View {
        // The plugin holds one model at a time; its state belongs to the selected version.
        switch version == selectedVersion ? modelState : .notLoaded {
        case .notLoaded:
            if version.modelDef.id == onDemandModelId, downloadedVersions.contains(version) {
                PluginModelLoadsOnDemandStatus(bundle: bundle)
            } else {
                Button(
                    downloadedVersions.contains(version)
                        ? String(localized: "Load", bundle: bundle)
                        : String(localized: "Download & Load", bundle: bundle)
                ) {
                    load(version)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(modelState == .downloading)
                .accessibilityLabel(
                    downloadedVersions.contains(version)
                        ? Text("Load \(version.modelDef.displayName)", bundle: bundle)
                        : Text("Download and load \(version.modelDef.displayName)", bundle: bundle)
                )
            }

        case .downloading:
            HStack(spacing: 8) {
                ProgressView(value: downloadProgress)
                    .frame(width: 80)
                    .accessibilityLabel(Text("Downloading \(version.modelDef.displayName)", bundle: bundle))
                Text("\(Int(downloadProgress * 100))%")
                    .font(.caption)
                    .monospacedDigit()
                    .accessibilityHidden(true)
            }

        case .ready:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel(Text("Loaded", bundle: bundle))
                Button(String(localized: "Unload", bundle: bundle)) {
                    plugin.unloadModel()
                    modelState = plugin.modelState
                    ctcModelState = plugin.ctcModelState
                    boostingTermCount = 0
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Unload \(version.modelDef.displayName)", bundle: bundle))
            }

        case .error(let message):
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(Text("Error", bundle: bundle))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button(String(localized: "Retry", bundle: bundle)) {
                    load(version)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityLabel(Text("Retry \(version.modelDef.displayName)", bundle: bundle))
            }
        }
    }

    private func load(_ version: ParakeetVersion) {
        selectedVersion = version
        modelState = .downloading
        downloadProgress = 0.05
        if plugin.loadedModelId != nil, plugin.selectedVersion != version {
            plugin.unloadModel(clearPersistence: false)
        }
        plugin.selectedVersion = version
        plugin.host?.setUserDefault(version.rawValue, forKey: "selectedVersion")
        Task {
            await plugin.loadModel(version: version)
            syncViewStateFromPlugin()
        }
    }

    @ViewBuilder
    private var vocabularyBoostingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Vocabulary Boosting", bundle: bundle)
                .font(.subheadline)
                .fontWeight(.medium)

            Text("Improves recognition of custom terms from your Dictionary using a secondary CTC model.", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(isOn: $boostingEnabled) {
                Text("Enable Vocabulary Boosting", bundle: bundle)
            }
            .onChange(of: boostingEnabled) { _, newValue in
                plugin.setBoostingEnabled(newValue)
                ctcModelState = plugin.ctcModelState
            }

            if boostingEnabled {
                HStack(spacing: 6) {
                    switch ctcModelState {
                    case .notDownloaded:
                        Image(systemName: "arrow.down.circle")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                            .accessibilityHidden(true)
                        Text("CTC model (~100 MB) - downloads automatically on first use, or:", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(String(localized: "Download Now", bundle: bundle)) {
                            Task {
                                await plugin.downloadCtcModel()
                                syncViewStateFromPlugin()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                    case .downloading:
                        ProgressView()
                            .controlSize(.small)
                        Text("Downloading CTC model...", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                    case .ready:
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                            .accessibilityHidden(true)
                        if boostingTermCount > 0 {
                            Text("Ready - \(boostingTermCount) terms loaded", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Ready - add terms in Dictionary settings", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                    case .error(let message):
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.caption)
                            .accessibilityLabel(Text("Error", bundle: bundle))
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button(String(localized: "Retry", bundle: bundle)) {
                            Task {
                                await plugin.downloadCtcModel()
                                syncViewStateFromPlugin()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .accessibilityLabel(Text("Retry CTC model download", bundle: bundle))
                    }
                }
            }
        }
    }

    private func syncViewStateFromPlugin() {
        selectedVersion = plugin.selectedVersion
        modelState = plugin.modelState
        downloadProgress = plugin.downloadProgress
        versions = plugin.availableVersions
        downloadedVersions = Set(versions.filter(plugin.isModelDownloaded(version:)))
        onDemandModelId = plugin.host?.modelIdLoadedOnDemand
        boostingEnabled = plugin.vocabularyBoostingEnabled
        ctcModelState = plugin.ctcModelState
        boostingTermCount = plugin.lastBoostingTermCount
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

    private func finishSetupAndClose() {
        plugin.host?.notifyCapabilitiesChanged()
        if let closeSettings {
            closeSettings()
        } else {
            dismiss()
        }
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }
        return try await transform(self)
    }
}
