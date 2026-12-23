import Combine
import Foundation
import SwiftUI
import TypeWhisperPluginSDK
import os

// Keep this policy plugin-local because the SDK network guard was added after TypeWhisper 1.6.0.
enum CohereLocalNetworkAccessPolicy {
    static func ensureAccessIsAllowed(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) throws {
        guard !arguments.contains("--store-screenshots") else {
            throw URLError(.notConnectedToInternet)
        }
    }
}

// MARK: - Plugin Entry Point

#if APPSTORE
/// The App Sandbox does not let the plugin launch the downloaded CrispASR server.
typealias CohereLocalBackend = CrispAsrInProcess
#else
typealias CohereLocalBackend = CrispAsrServer
#endif

@objc(CohereLocalPlugin)
final class CohereLocalPlugin: NSObject, TranscriptionEnginePlugin, TranscriptionModelCatalogProviding, DictionaryTermHintTranscriptionEnginePlugin, DictionaryTermsSettingEnabling, DictionaryTermsBudgetProviding, PluginSettingsActivityReporting, PluginDownloadedModelManaging, HostModelLifecyclePolicyAwarePlugin, PluginSettingsWindowLayoutProviding, PassiveModelRestoreProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.cohere-transcribe"
    static let pluginName = "Cohere Transcribe (Local)"
    static let providerIdentifier = "cohere-transcribe"

    static var localizationBundle: Bundle {
#if SWIFT_PACKAGE
        .module
#else
        Bundle(for: CohereLocalPlugin.self)
#endif
    }

    static func localizedString(_ key: String, bundle: Bundle? = nil) -> String {
        let bundle = bundle ?? localizationBundle
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }

    static let compactModel = CohereLocalModelDefinition(
        id: "cohere-transcribe-03-2026-q4_k",
        family: .transcribe032026,
        displayName: "03-2026 Compact (Q4_K)",
        sizeDescription: "1.51 GB",
        ramRequirement: "8 GB+ Mac",
        detail: "Smallest download and memory footprint",
        fileName: "cohere-transcribe-q4_k.gguf",
        fileSize: 1_510_362_752,
        sha256: "2931fc0ac6d6708eef5389aadf1ebd5eec7b8e764bac385be585e910c0e7b410",
        repositoryId: CohereLocalModelAssets.modelRepositoryId,
        revision: CohereLocalModelAssets.modelRevision
    )

    static let fastModel = CohereLocalModelDefinition(
        id: "cohere-transcribe-03-2026-q5_0",
        family: .transcribe032026,
        displayName: "03-2026 Fast (Q5_0)",
        sizeDescription: "1.74 GB",
        ramRequirement: "8 GB+ Mac",
        detail: "The previous default; best balance among the 03-2026 files",
        fileName: "cohere-transcribe-q5_0.gguf",
        fileSize: 1_738_722_944,
        sha256: "a09696c5cc2ed5052bf290c4f2beb35abc69c0d6986842042d92bebb22c9184e",
        repositoryId: CohereLocalModelAssets.modelRepositoryId,
        revision: CohereLocalModelAssets.modelRevision
    )

    static let q6Model = CohereLocalModelDefinition(
        id: "cohere-transcribe-03-2026-q6_k",
        family: .transcribe032026,
        displayName: "03-2026 Higher precision (Q6_K)",
        sizeDescription: "1.98 GB",
        ramRequirement: "8 GB+ Mac",
        detail: "Intermediate quantization between Q5_0 and Q8_0",
        fileName: "cohere-transcribe-q6_k.gguf",
        fileSize: 1_981_355_648,
        sha256: "0ad2634e0ba34efa38a47d4fd4cf34d7a2d738d8486d83b8d5a178f823109c52",
        repositoryId: CohereLocalModelAssets.modelRepositoryId,
        revision: CohereLocalModelAssets.modelRevision
    )

    static let q8Model = CohereLocalModelDefinition(
        id: "cohere-transcribe-03-2026-q8_0",
        family: .transcribe032026,
        displayName: "03-2026 Maximum precision (Q8_0)",
        sizeDescription: "2.42 GB",
        ramRequirement: "16 GB+ recommended",
        detail: "Largest quantization; no overall accuracy gain measured yet",
        fileName: "cohere-transcribe-q8_0.gguf",
        fileSize: 2_423_803_520,
        sha256: "c8620cb182a7c04e311e6c24e478b94f7ecd7f1b5230bf39fffa8daf94644f51",
        repositoryId: CohereLocalModelAssets.modelRepositoryId,
        revision: CohereLocalModelAssets.modelRevision
    )

    static let transcribe2RepositoryId = "cstr/cohere-transcribe-2.0-GGUF"
    static let transcribe2Revision = "2965d8452a2b9f951439f66bc287ec469a4118af"
    static let transcribe2NanoRepositoryId = "cstr/cohere-transcribe-2.0-nano-GGUF"
    static let transcribe2NanoRevision = "9a191d6b52e9f34aeb69411cb801c0ec4931f857"

    static let transcribe2Model = CohereLocalModelDefinition(
        id: "cohere-transcribe-2-q5_k",
        family: .transcribe2,
        displayName: "Transcribe 2 (Q5_K · Recommended)",
        sizeDescription: "1.52 GB",
        ramRequirement: "8 GB+ Mac",
        detail: "Most accurate in the TypeWhisper benchmark; detects the spoken language",
        fileName: "cohere-transcribe-2-q5_k.gguf",
        fileSize: 1_517_371_360,
        sha256: "f13ebce25f139a2cff7055b185a54238bc63f47f849ca41cedc5592a9761bb41",
        repositoryId: transcribe2RepositoryId,
        revision: transcribe2Revision
    )

    static let transcribe2Q8Model = CohereLocalModelDefinition(
        id: "cohere-transcribe-2-q8_0",
        family: .transcribe2,
        displayName: "Transcribe 2 (Q8_0)",
        sizeDescription: "2.31 GB",
        ramRequirement: "16 GB+ recommended",
        detail: "Same accuracy as Q5_K in the benchmark, larger download",
        fileName: "cohere-transcribe-2-q8_0.gguf",
        fileSize: 2_313_732_064,
        sha256: "4f9e7fa9b5af1f4f993d6984f2218ffa38502a8578dc821f99aecefbea561820",
        repositoryId: transcribe2RepositoryId,
        revision: transcribe2Revision
    )

    static let transcribe2NanoModel = CohereLocalModelDefinition(
        id: "cohere-transcribe-2-nano-q8_0",
        family: .transcribe2,
        displayName: "Transcribe 2 Nano (Q8_0)",
        sizeDescription: "505 MB",
        ramRequirement: "8 GB+ Mac",
        detail: "Smallest and fastest; less accurate than Transcribe 2",
        fileName: "cohere-transcribe-2-nano-q8_0.gguf",
        fileSize: 504_498_240,
        sha256: "190d17c4cc5eb57cea55d4b8dae41ec1c033c6f7e8a7bd1efcd526d0cc4e9037",
        repositoryId: transcribe2NanoRepositoryId,
        revision: transcribe2NanoRevision
    )

    #if APPSTORE
    /// Without 03-2026, which stays for users of older plugin versions; this edition has none.
    static let models = [transcribe2Model, transcribe2Q8Model, transcribe2NanoModel]
    #else
    static let models = [
        transcribe2Model, transcribe2Q8Model, transcribe2NanoModel,
        compactModel, fastModel, q6Model, q8Model,
    ]
    #endif
    /// The model for a new install. Plugin 1.1.0 saved its selection, so its users keep their 03-2026 model.
    static let defaultModel = transcribe2Model

    static let supportedLanguageCodes = [
        "en", "fr", "de", "es", "it", "pt", "nl",
        "pl", "el", "ar", "ja", "zh", "vi", "ko",
    ]

    private struct Runtime: Sendable {
        let server: CohereLocalBackend
    }

    private struct State {
        var host: (any HostServices)?
        var selectedModelId: String?
        var loadedModelId: String?
        var runtime: Runtime?
        var startingServer: CohereLocalBackend?
        var modelState: CohereLocalModelState = .notLoaded
        var loadGeneration = 0
        var huggingFaceToken: String?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    private static let logger = Logger(subsystem: pluginId, category: "Transcription")

    private let passiveRestoreController = PluginPassiveModelRestoreController()
    private let modelLoadGate = PluginLocalInferenceGate()
    /// Rescores dictionary terms in Transcribe 2's transcripts.
    let vocabularyModel = CohereVocabularyModel()

    func requestPassiveModelRestore() {
        passiveRestoreController.request { [weak self] in
            guard let self else { return }
            await self.restoreLoadedModel(allowDownloads: false, passively: true)
        }
    }

    required override init() {
        super.init()
    }

    func activate(host: any HostServices) {
        let persistedSelection = host.userDefault(forKey: "selectedModel") as? String
        let persistedLoadedModel = host.userDefault(forKey: "loadedModel") as? String
        let selectedModelId =
            Self.model(for: persistedSelection) != nil
            ? persistedSelection
            : Self.model(for: persistedLoadedModel)?.id ?? Self.defaultModel.id
        let shouldRestore =
            host.shouldRestoreLoadedModelsPassively
            && Self.model(for: persistedLoadedModel) != nil
        let huggingFaceToken = PluginHuggingFaceTokenHelper.loadToken(from: host)

        state.withLock { state in
            state.host = host
            state.selectedModelId = selectedModelId
            state.huggingFaceToken = huggingFaceToken
        }

        if persistedSelection != selectedModelId {
            host.setUserDefault(selectedModelId, forKey: "selectedModel")
        }
        if shouldRestore {
            requestPassiveModelRestore()
        }
    }

    func deactivate() {
        passiveRestoreController.cancel()
        let servers = state.withLock { state -> (Runtime?, CohereLocalBackend?) in
            let runtime = state.runtime
            let startingServer = state.startingServer
            state.loadGeneration += 1
            state.host = nil
            state.loadedModelId = nil
            state.runtime = nil
            state.startingServer = nil
            state.modelState = .notLoaded
            state.huggingFaceToken = nil
            return (runtime, startingServer)
        }
        servers.0?.server.stop()
        servers.1?.stop()
        vocabularyModel.unload()
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { Self.providerIdentifier }
    var providerDisplayName: String { Self.localizedString(Self.pluginName) }

    var isConfigured: Bool {
        state.withLock {
            $0.runtime?.server.isRunning == true
                && $0.loadedModelId != nil
        }
    }

    var transcriptionModels: [PluginModelInfo] {
        availableModels
    }

    var availableModels: [PluginModelInfo] {
        let snapshot = state.withLock { state in
            (host: state.host, loadedModelId: state.loadedModelId)
        }
        return Self.models.map { model in
            let isDownloaded = snapshot.host.map {
                CohereLocalModelAssets(
                    pluginDataDirectory: $0.pluginDataDirectory,
                    model: model
                ).isInstalled
            } ?? false
            return PluginModelInfo(
                id: model.id,
                displayName: Self.localizedString(model.displayName),
                sizeDescription: Self.localizedString(model.sizeDescription),
                languageCount: Self.supportedLanguageCodes.count,
                downloaded: isDownloaded,
                loaded: snapshot.loadedModelId == model.id
            )
        }
    }

    var downloadedModels: [PluginModelInfo] {
        availableModels.filter { $0.downloaded == true }
    }

    var selectedModelId: String? {
        state.withLock { $0.selectedModelId }
    }

    var modelIdLoadedOnDemand: String? {
        state.withLock { $0.host }?.modelIdLoadedOnDemand
    }

    func selectModel(_ modelId: String) {
        guard let model = Self.model(for: modelId) else { return }
        let context = state.withLock {
            state -> (
                host: (any HostServices)?,
                runtime: Runtime?,
                startingServer: CohereLocalBackend?,
                shouldClearLoadedPersistence: Bool
            ) in
            let shouldClearLoadedPersistence = state.loadedModelId != modelId
            let shouldInvalidateLoad =
                state.selectedModelId != modelId
                || (state.loadedModelId != nil && state.loadedModelId != modelId)
            let runtime = shouldInvalidateLoad ? state.runtime : nil
            let startingServer = shouldInvalidateLoad ? state.startingServer : nil
            if shouldInvalidateLoad {
                state.loadGeneration += 1
                state.runtime = nil
                state.startingServer = nil
                state.loadedModelId = nil
                state.modelState = .notLoaded
            }
            state.selectedModelId = modelId
            return (
                state.host,
                runtime,
                startingServer,
                shouldClearLoadedPersistence
            )
        }

        context.runtime?.server.stop()
        context.startingServer?.stop()
        // Transcribe 2 and Nano share the vocabulary model, and the HTTP API may switch between
        // them for every request.
        if !model.family.returnsWordTimes {
            vocabularyModel.unload()
        }
        let isInstalled = context.host.map {
            CohereLocalModelAssets(
                pluginDataDirectory: $0.pluginDataDirectory,
                model: model
            ).isInstalled
        } == true
        let shouldRestore = isInstalled && state.withLock {
            $0.selectedModelId == modelId
                && $0.runtime == nil
                && $0.startingServer == nil
        }
        context.host?.setUserDefault(modelId, forKey: "selectedModel")
        if context.shouldClearLoadedPersistence {
            context.host?.setUserDefault(nil, forKey: "loadedModel")
        }
        context.host?.notifyCapabilitiesChanged()
        if shouldRestore {
            Task { [weak self] in
                await self?.loadModel(allowDownloads: false)
            }
        }
    }

    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }
    var supportedLanguages: [String] { Self.supportedLanguageCodes }

    // MARK: - Dictionary Terms

    var dictionaryTermsSupport: DictionaryTermsSupport {
        Self.dictionaryTermsSupport(
            for: Self.model(for: selectedModelId),
            vocabularyModelIsDownloaded: CohereVocabularyModel.isDownloaded
        )
    }

    @objc(supportsDictionaryTermsForModelId:)
    func supportsDictionaryTerms(forModelId modelId: String?) -> NSNumber {
        let support = Self.dictionaryTermsSupport(
            for: Self.model(for: modelId ?? selectedModelId),
            vocabularyModelIsDownloaded: CohereVocabularyModel.isDownloaded
        )
        return NSNumber(value: support == .supported)
    }

    /// Transcribe 2 and Nano take terms once Parakeet's CTC vocabulary model is downloaded.
    /// 03-2026 writes no word times, which the rescoring needs.
    static func dictionaryTermsSupport(
        for model: CohereLocalModelDefinition?,
        vocabularyModelIsDownloaded: Bool
    ) -> DictionaryTermsSupport {
        guard model?.family.returnsWordTimes == true else { return .unsupported }
        return vocabularyModelIsDownloaded ? .supported : .requiresPluginSetting
    }

    /// As many terms as the rescoring checks; without a budget the host would cut the
    /// dictionary at 600 characters.
    var dictionaryTermsBudget: DictionaryTermsBudget {
        DictionaryTermsBudget(maxTerms: CohereVocabularyRescoring.maximumTermCount)
    }

    var dictionaryTermsSettingSummary: String {
        Self.localizedString(
            "Transcribe 2 and Nano recognize your terms with Parakeet's vocabulary model (about 100 MB download)."
        )
    }

    /// Downloads the vocabulary model, which the Parakeet plugin may have downloaded already,
    /// and loads it when Transcribe 2 is loaded, so the next dictation does not wait for it.
    func enableDictionaryTermsSetting() async throws {
        let host = state.withLock { $0.host }
        guard let host else { return }
        if !CohereVocabularyModel.isDownloaded {
            try host.requireModelDownloadAllowed()
            try await vocabularyModel.download(huggingFaceToken: state.withLock { $0.huggingFaceToken })
        }
        host.notifyCapabilitiesChanged()
        // Read before the loaded model, as in `transcribe`: an unload in between keeps the
        // vocabulary model unloaded.
        let vocabularyGeneration = vocabularyModel.generation
        if Self.model(for: state.withLock({ $0.loadedModelId }))?.family.returnsWordTimes == true {
            try? await vocabularyModel.prepare(generation: vocabularyGeneration)
        }
    }

    static let termsInUseKey = "vocabularyTermsInUse"

    /// Whether loading `model` loads the vocabulary model too. Transcribe 2 and Nano load it
    /// once their last transcription had terms. Otherwise the first dictation after a load,
    /// such as after the host unloaded an unused model, waited about 0.15 seconds for it at the
    /// end. Without terms the model is not held in memory for nothing.
    static func loadsVocabularyModel(with model: CohereLocalModelDefinition, host: any HostServices) -> Bool {
        model.family.returnsWordTimes && host.userDefault(forKey: termsInUseKey) as? Bool == true
    }

    /// Records whether a transcription by Transcribe 2 or Nano had terms, for the next load.
    static func rememberTermsInUse(_ inUse: Bool, host: any HostServices) {
        guard (host.userDefault(forKey: termsInUseKey) as? Bool ?? false) != inUse else { return }
        host.setUserDefault(inUse, forKey: termsInUseKey)
    }

    /// The host's hints or, for callers that send only a prompt, the terms of its comma list,
    /// as for Parakeet.
    static func vocabularyTerms(
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) -> [CohereVocabularyRescoring.Term] {
        let hints = dictionaryTermHints.isEmpty
            ? PluginDictionaryTerms.termHints(fromPrompt: prompt)
            : PluginDictionaryTerms.normalizedTermHints(from: dictionaryTermHints)
        return hints.map { CohereVocabularyRescoring.Term(text: $0.text, minSimilarity: $0.ctcMinSimilarity) }
    }

    // MARK: - Transcription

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
        try await transcribe(
            audio: audio,
            language: language,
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
        try await transcribe(
            audio: audio,
            language: language,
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
        if translate {
            throw CohereLocalPluginError.translationUnsupported
        }
        // Read before the runtime: an unload clears the runtime and then raises the generation,
        // so a request that still holds the runtime after an unload cannot load the vocabulary
        // model again.
        let vocabularyGeneration = vocabularyModel.generation
        let loaded = state.withLock { state in
            (runtime: state.runtime, model: Self.model(for: state.loadedModelId), host: state.host)
        }
        guard let runtime = loaded.runtime, let loadedModel = loaded.model else {
            throw CohereLocalPluginError.modelNotLoaded
        }
        guard let cohereLanguage = Self.requestLanguage(for: language, family: loadedModel.family) else {
            throw CohereLocalPluginError.explicitLanguageRequired(
                supportedLanguages: Self.supportedLanguageCodes
            )
        }
        // With `auto` CrispASR answers "auto", not the language it heard.
        let reportedLanguage = cohereLanguage == "auto" ? nil : cohereLanguage

        guard !audio.samples.isEmpty, !Self.isDigitalSilence(audio.samples) else {
            return PluginTranscriptionResult(
                text: "",
                detectedLanguage: reportedLanguage
            )
        }

        // The host sends terms to every engine that takes hints. 03-2026 ignores them, and
        // Transcribe 2 and Nano take them once the vocabulary model is downloaded, as Settings says.
        let takesTerms = loadedModel.family.returnsWordTimes && CohereVocabularyModel.isDownloaded
        let terms = takesTerms
            ? Self.vocabularyTerms(prompt: prompt, dictionaryTermHints: dictionaryTermHints)
            : []
        if takesTerms, let host = loaded.host {
            Self.rememberTermsInUse(!terms.isEmpty, host: host)
        }

        return try await PluginLocalInferenceGate.shared.withLock {
            try Task.checkCancellation()
            let _ = onProgress(Self.localizedString("Running Cohere locally with Metal…"))
            // The CTC model needs only the audio, so it runs on the Neural Engine and the CPU
            // while CrispASR transcribes on the GPU.
            let vocabularyModel = self.vocabularyModel
            let spotting = terms.isEmpty ? nil : Task {
                try await vocabularyModel.spot(audio.samples, terms: terms, generation: vocabularyGeneration)
            }
            defer { spotting?.cancel() }

            // The rescoring maps the terms onto Cohere's word times. The host may ask for
            // them too, so they are passed on with the corrections.
            let collector = PluginWordTimingCollector()
            let result = try await PluginWordTimings.$collector.withValue(collector) {
                try await runtime.server.transcribe(
                    audio: audio,
                    language: cohereLanguage
                )
            }
            let words = collector.words

            let detectedLanguage = result.detectedLanguage == "auto" ? nil : result.detectedLanguage
            let language = detectedLanguage ?? reportedLanguage
            let original = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            var transcript = CorrectedTranscript(text: original, segments: result.segments, words: words)
            if !terms.isEmpty {
                var candidate: String?
                if let spotting {
                    candidate = await Self.rescoredCandidate(original, words: words, spotting: spotting)
                }
                let termTexts = terms.map(\.text)
                transcript = await MainActor.run { [candidate] in
                    let languages = CohereVocabularyGuard.spellCheckLanguages(for: language)
                    return Self.corrected(
                        original,
                        rescored: candidate,
                        segments: result.segments,
                        words: words,
                        terms: termTexts,
                        personalNames: candidate == nil
                            ? []
                            : CohereVocabularyGuard.personalNames(in: original, language: language)
                    ) {
                        CohereVocabularyGuard.isKnownWord($0, languages: languages)
                    }
                }
            }
            PluginWordTimings.report(transcript.words)
            let _ = onProgress(transcript.text)
            return PluginTranscriptionResult(
                text: transcript.text,
                detectedLanguage: language,
                segments: transcript.segments
            )
        }
    }

    struct CorrectedTranscript: Sendable {
        let text: String
        let segments: [PluginTranscriptionSegment]
        let words: [PluginWordTiming]
    }

    /// The transcript with the terms that the CTC model hears better than Cohere's words, nil
    /// when the rescoring fails or changes nothing. `corrected` applies the guards.
    private static func rescoredCandidate(
        _ text: String,
        words: [PluginWordTiming],
        spotting: Task<CohereVocabularyModel.Spotting?, Error>
    ) async -> String? {
        guard let tokenTimings = CohereVocabularyRescoring.tokenTimings(
            text: text,
            words: words.map { (text: $0.text, start: $0.start, end: $0.end) }
        ) else {
            return nil
        }
        let spot: CohereVocabularyModel.Spotting?
        do {
            spot = try await withTaskCancellationHandler {
                try await spotting.value
            } onCancel: {
                spotting.cancel()
            }
        } catch {
            logger.warning("Vocabulary rescoring failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let spot else { return nil }
        return CohereVocabularyRescoring.rescoredCandidate(
            transcript: text,
            tokenTimings: tokenTimings,
            logProbs: spot.logProbs,
            frameDuration: spot.frameDuration,
            rescorer: spot.resources.rescorer,
            vocabulary: spot.resources.vocabulary
        )
    }

    /// The transcript, its timed segments and its words with the rescoring changes the guards
    /// accept and the joined terms. Segments and words take the same changes as the transcript,
    /// so subtitle exports, timestamps and the API spell the terms the same way.
    static func corrected(
        _ text: String,
        rescored candidate: String?,
        segments: [PluginTranscriptionSegment],
        words: [PluginWordTiming],
        terms: [String],
        personalNames: Set<String> = [],
        isKnownWord: (String) -> Bool
    ) -> CorrectedTranscript {
        var corrected = text
        if let candidate {
            corrected = CohereVocabularyGuard.filter(
                original: text,
                rescored: candidate,
                personalNames: personalNames,
                isKnownWord: isKnownWord
            )
        }
        corrected = CohereTermJoining.join(corrected, terms: terms, isKnownWord: isKnownWord)
        let correctedSegments = CohereSegmentCorrections.apply(from: text, to: corrected, in: segments)
            ?? segments.map { segment in
                PluginTranscriptionSegment(
                    text: CohereTermJoining.join(segment.text, terms: terms, isKnownWord: isKnownWord),
                    start: segment.start,
                    end: segment.end
                )
            }
        // Cohere times no word of punctuation alone, such as a dash, so the words take the changes
        // without them. Words that do not spell the transcript keep Cohere's spelling.
        let timedWords = words.map { PluginTranscriptionSegment(text: $0.text, start: $0.start, end: $0.end) }
        let correctedWords = (
            CohereSegmentCorrections.apply(from: text, to: corrected, in: timedWords)
                ?? CohereSegmentCorrections.apply(
                    from: withoutPunctuationWords(text),
                    to: withoutPunctuationWords(corrected),
                    in: timedWords
                )
        )?.map { PluginWordTiming(text: $0.text, start: $0.start, end: $0.end) } ?? words
        return CorrectedTranscript(text: corrected, segments: correctedSegments, words: correctedWords)
    }

    private static func withoutPunctuationWords(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
            .joined(separator: " ")
    }

    // MARK: - Model Management

    func loadModel(allowDownloads: Bool = true, passively: Bool = false, restoredModelId: String? = nil) async {
        try? await modelLoadGate.withLock { [self] in
            let host = state.withLock { $0.host }
            guard let host else { return }
            if passively {
                guard host.shouldRestoreLoadedModelsPassively, !isConfigured else { return }
            }
            if !allowDownloads || passively {
                guard let model = Self.model(for: restoredModelId ?? selectedModelId),
                      CohereLocalModelAssets(
                        pluginDataDirectory: host.pluginDataDirectory, model: model
                      ).isInstalled else { return }
            }
            if let restoredModelId {
                state.withLock { $0.selectedModelId = restoredModelId }
            }
            await performModelLoad(allowDownloads: allowDownloads && !passively)
        }
    }

    private func performModelLoad(allowDownloads: Bool) async {
        guard let context = beginModelLoad() else { return }
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: context.host.pluginDataDirectory,
            model: context.model
        )
        var pendingServer: CohereLocalBackend?

        do {
            if !assets.isInstalled {
                guard allowDownloads else {
                    throw CohereLocalPluginError.modelNotDownloaded
                }
                // Refuse before the download touches the asset directory.
                try context.host.requireModelDownloadAllowed()
                try await assets.download(bearerToken: context.huggingFaceToken) { [weak self] fraction in
                    self?.updateDownloadProgress(
                        fraction,
                        generation: context.generation
                    )
                }
            }

            try Task.checkCancellation()
            guard transitionToPreparing(generation: context.generation) else { return }

            let server = CohereLocalBackend()
            pendingServer = server
            let didRegisterServer = state.withLock { state -> Bool in
                guard state.loadGeneration == context.generation else { return false }
                state.startingServer = server
                return true
            }
            guard didRegisterServer else { return }

            // Read before the install, as in `transcribe`: an unload after it keeps the
            // vocabulary model unloaded.
            let vocabularyGeneration = vocabularyModel.generation
            let runtime = try await PluginLocalInferenceGate.shared.withLock {
                try Task.checkCancellation()
                let isCurrent = state.withLock {
                    $0.loadGeneration == context.generation
                        && $0.startingServer === server
                }
                guard isCurrent else { throw CancellationError() }
                try await server.start(assets: assets)
                return Runtime(server: server)
            }

            let didInstall = state.withLock { state -> Bool in
                guard state.loadGeneration == context.generation,
                      state.startingServer === server else {
                    return false
                }
                state.startingServer = nil
                state.runtime = runtime
                state.loadedModelId = context.model.id
                state.selectedModelId = context.model.id
                state.modelState = .ready
                return true
            }
            guard didInstall else {
                server.stop()
                return
            }
            pendingServer = nil

            context.host.setUserDefault(context.model.id, forKey: "selectedModel")
            context.host.setUserDefault(context.model.id, forKey: "loadedModel")
            context.host.notifyCapabilitiesChanged()
            if Self.loadsVocabularyModel(with: context.model, host: context.host) {
                let vocabularyModel = vocabularyModel
                Task {
                    try? await vocabularyModel.prepare(generation: vocabularyGeneration)
                }
            }
        } catch is CancellationError {
            pendingServer?.stop()
            finishModelLoad(
                generation: context.generation,
                state: .notLoaded,
                host: context.host
            )
        } catch {
            pendingServer?.stop()
            finishModelLoad(
                generation: context.generation,
                state: .error(error.localizedDescription),
                host: context.host
            )
        }
    }

    func restoreLoadedModel(allowDownloads: Bool = false, passively: Bool = false) async {
        guard !Task.isCancelled else { return }
        let host = state.withLock { $0.host }
        let persistedModelId = host?.userDefault(forKey: "loadedModel") as? String
        guard host != nil,
              let loadedModelId = Self.model(for: persistedModelId)?.id else {
            return
        }
        await loadModel(allowDownloads: allowDownloads, passively: passively, restoredModelId: loadedModelId)
    }

    func unloadModel(clearPersistence: Bool = true) {
        let context = state.withLock {
            state -> (
                host: (any HostServices)?,
                runtime: Runtime?,
                startingServer: CohereLocalBackend?
            ) in
            let runtime = state.runtime
            let startingServer = state.startingServer
            state.loadGeneration += 1
            state.runtime = nil
            state.startingServer = nil
            state.loadedModelId = nil
            state.modelState = .notLoaded
            return (state.host, runtime, startingServer)
        }
        context.runtime?.server.stop()
        context.startingServer?.stop()
        vocabularyModel.unload()
        if clearPersistence {
            context.host?.setUserDefault(nil, forKey: "loadedModel")
        }
        context.host?.notifyCapabilitiesChanged()
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        guard let model = Self.model(for: modelId) else { return }
        let host = state.withLock { $0.host }
        guard let host else { return }

        if state.withLock({ $0.loadedModelId == modelId }) {
            unloadModel(clearPersistence: true)
        }
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: model
        )
        try assets.deleteModelFiles(allModels: Self.models)
        let fallbackModel = Self.models.first { candidate in
            CohereLocalModelAssets(
                pluginDataDirectory: host.pluginDataDirectory,
                model: candidate
            ).isInstalled
        } ?? Self.defaultModel

        state.withLock { state in
            if state.selectedModelId == modelId {
                state.selectedModelId = fallbackModel.id
                state.modelState = .notLoaded
            }
        }
        if selectedModelId == fallbackModel.id {
            host.setUserDefault(fallbackModel.id, forKey: "selectedModel")
        }
        host.notifyCapabilitiesChanged()
    }

    @objc func triggerAutoUnload() {
        unloadModel(clearPersistence: false)
    }

    @objc func triggerRestoreModel() {
        Task { [weak self] in
            await self?.restoreLoadedModel(allowDownloads: false)
        }
    }

    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        guard modelId == nil || modelId.map(String.init).flatMap(Self.model(for:)) != nil else {
            return
        }
        if let modelId = modelId.map(String.init) {
            selectModel(modelId)
        }
        Task { [weak self] in
            await self?.loadModel(allowDownloads: true)
        }
    }

    private func beginModelLoad() -> (
        host: any HostServices,
        model: CohereLocalModelDefinition,
        generation: Int,
        huggingFaceToken: String?
    )? {
        let snapshot = state.withLock {
            (
                host: $0.host,
                selectedModelId: $0.selectedModelId,
                generation: $0.loadGeneration
            )
        }
        guard let host = snapshot.host,
              let model = Self.model(for: snapshot.selectedModelId) else {
            return nil
        }
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: model
        )
        let isInstalled = assets.isInstalled

        return state.withLock { state -> (
            host: any HostServices,
            model: CohereLocalModelDefinition,
            generation: Int,
            huggingFaceToken: String?
        )? in
            guard state.host != nil,
                  state.selectedModelId == model.id,
                  state.loadGeneration == snapshot.generation else {
                return nil
            }
            guard state.runtime == nil else {
                state.modelState = .ready
                return nil
            }
            switch state.modelState {
            case .downloading, .preparing:
                return nil
            case .notLoaded, .ready, .error:
                break
            }

            state.loadGeneration += 1
            state.modelState = isInstalled ? .preparing : .downloading(progress: 0)
            return (host, model, state.loadGeneration, state.huggingFaceToken)
        }
    }

    private func updateDownloadProgress(_ fraction: Double, generation: Int) {
        state.withLock { state in
            guard state.loadGeneration == generation else { return }
            state.modelState = .downloading(progress: min(max(fraction, 0), 1))
        }
    }

    private func transitionToPreparing(generation: Int) -> Bool {
        state.withLock { state in
            guard state.loadGeneration == generation else { return false }
            state.modelState = .preparing
            return true
        }
    }

    private func finishModelLoad(
        generation: Int,
        state newState: CohereLocalModelState,
        host: any HostServices
    ) {
        let didFinish = state.withLock { state -> Bool in
            guard state.loadGeneration == generation else { return false }
            state.runtime = nil
            state.startingServer = nil
            state.loadedModelId = nil
            state.modelState = newState
            return true
        }
        if didFinish {
            // A switch between Transcribe 2 and Nano kept the vocabulary model for the new one.
            vocabularyModel.unload()
            host.notifyCapabilitiesChanged()
        }
    }

    // MARK: - Settings

    var currentSettingsActivity: PluginSettingsActivity? {
        switch modelState {
        case .notLoaded, .ready:
            return nil
        case .downloading(let progress):
            return PluginSettingsActivity(
                message: Self.localizedString("Downloading Cohere model"),
                progress: progress
            )
        case .preparing:
            return PluginSettingsActivity(
                message: Self.localizedString("Starting and warming up Cohere with Metal")
            )
        case .error(let message):
            return PluginSettingsActivity(message: message, isError: true)
        }
    }

    var modelState: CohereLocalModelState {
        state.withLock { $0.modelState }
    }

    var huggingFaceToken: String? {
        state.withLock { $0.huggingFaceToken }
    }

    func setHuggingFaceToken(_ token: String) {
        let host = state.withLock { $0.host }
        let savedToken = PluginHuggingFaceTokenHelper.saveToken(token, to: host)
        state.withLock { $0.huggingFaceToken = savedToken }
    }

    func clearHuggingFaceToken() {
        let host = state.withLock { $0.host }
        PluginHuggingFaceTokenHelper.clearToken(from: host)
        state.withLock { $0.huggingFaceToken = nil }
    }

    func validateHuggingFaceToken(
        _ token: String,
        dataFetcher: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)
            = PluginHTTPClient.data
    ) async -> Bool {
        await PluginHuggingFaceTokenHelper.validateToken(
            token,
            dataFetcher: dataFetcher
        )
    }

    var isModelDownloaded: Bool {
        let snapshot = state.withLock {
            (host: $0.host, selectedModelId: $0.selectedModelId)
        }
        guard let host = snapshot.host,
              let model = Self.model(for: snapshot.selectedModelId) else {
            return false
        }
        return CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: model
        ).isInstalled
    }

    var selectedModelDefinition: CohereLocalModelDefinition {
        state.withLock { Self.model(for: $0.selectedModelId) ?? Self.defaultModel }
    }

    var canDismissSettingsAfterSetup: Bool {
        if case .ready = modelState {
            return true
        }
        return false
    }

    var settingsViewManagesScrolling: Bool { true }
    var preferredSettingsWindowSize: CGSize? { CGSize(width: 620, height: 650) }
    var minimumSettingsWindowSize: CGSize? { CGSize(width: 520, height: 560) }

    @MainActor
    var settingsView: AnyView? {
        AnyView(CohereLocalSettingsView(plugin: self))
    }

    // MARK: - Language and VAD Helpers

    static func normalizedLanguageCode(for language: String?) -> String? {
        guard let language else { return nil }
        let normalized = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty, normalized != "auto", normalized != "und" else {
            return nil
        }

        let baseCode = normalized.split(separator: "-", omittingEmptySubsequences: true)
            .first
            .map(String.init)
        let canonicalCode = baseCode == "cmn" ? "zh" : baseCode
        guard let canonicalCode, supportedLanguageCodes.contains(canonicalCode) else {
            return nil
        }
        return canonicalCode
    }

    static func cohereLanguage(for language: String?) -> String? {
        normalizedLanguageCode(for: language)
    }

    /// The language to send: the Cohere code, `auto` for a family that detects the language,
    /// or nil when the family needs a language it did not get.
    static func requestLanguage(for language: String?, family: CohereLocalModelFamily) -> String? {
        if let code = cohereLanguage(for: language) {
            return code
        }
        return family.detectsLanguage ? "auto" : nil
    }

    static func model(for id: String?) -> CohereLocalModelDefinition? {
        models.first { $0.id == id }
    }

    static func isDigitalSilence(_ samples: [Float]) -> Bool {
        samples.allSatisfy { abs($0) <= 0.000_001 }
    }

}

// MARK: - Model Assets

/// The Cohere model a GGUF file belongs to; it decides the CrispASR release, backend and options.
enum CohereLocalModelFamily: Sendable, Equatable {
    case transcribe032026
    case transcribe2

    var runtime: CohereLocalRuntime {
        switch self {
        case .transcribe032026: .transcribe032026
        case .transcribe2: .transcribe2
        }
    }

    var backend: String {
        switch self {
        case .transcribe032026: "cohere"
        case .transcribe2: "cohere_v2"
        }
    }

    /// Transcribe 2 takes `language=auto`; 03-2026 needs a language.
    var detectsLanguage: Bool {
        self == .transcribe2
    }

    /// 03-2026 makes up text for silence and low noise without VAD.
    var usesVAD: Bool {
        self == .transcribe032026
    }

    /// Transcribe 2 places words with its own timing heads; CrispASR returns them per segment.
    var returnsWordTimes: Bool {
        self == .transcribe2
    }

    /// Server options after the model, port and default language.
    func serverArguments(vadModelPath: String) -> [String] {
        switch self {
        case .transcribe032026:
            [
                "--vad",
                "--vad-model", vadModelPath,
                "--strict-pipeline",
                "--require-vad",
            ]
        case .transcribe2:
            // Clean drops fillers such as "um"; the benchmark measured this mode.
            ["--transcript-mode", "clean"]
        }
    }
}

struct CohereLocalModelDefinition: Sendable, Equatable {
    let id: String
    let family: CohereLocalModelFamily
    let displayName: String
    let sizeDescription: String
    let ramRequirement: String
    let detail: String
    let fileName: String
    let fileSize: Int64
    let sha256: String
    let repositoryId: String
    let revision: String

    var localizationKeys: [String] {
        [displayName, sizeDescription, ramRequirement, detail]
    }
}

enum CohereLocalModelState: Sendable, Equatable {
    case notLoaded
    case downloading(progress: Double)
    case preparing
    case ready
    case error(String)
}

enum CohereLocalPluginError: LocalizedError, Sendable {
    case explicitLanguageRequired(supportedLanguages: [String])
    case translationUnsupported
    case modelNotDownloaded
    case modelNotLoaded
    case invalidRepositoryIdentifier
    case incompleteModelDownload
    case runtimeDownloadFailed
    case invalidRuntimeArchive
    case runtimeExtractionFailed(String)
    case assetVerificationFailed(String)
    case invalidLocalServerURL
    case localPortReservationFailed
    case runtimeExited(String)
    case runtimeStartupTimedOut(String)
    case modelLoadFailed
    case transcriptionFailed

    var errorDescription: String? {
        switch self {
        case .explicitLanguageRequired(let supportedLanguages):
            let message = CohereLocalPlugin.localizedString(
                "Cohere Transcribe 03-2026 requires an explicitly selected supported language. Automatic language detection needs Cohere Transcribe 2 or 2 Nano. Supported languages:"
            )
            return "\(message) \(supportedLanguages.joined(separator: ", "))."
        case .translationUnsupported:
            return CohereLocalPlugin.localizedString(
                "Cohere Transcribe does not support translation."
            )
        case .modelNotDownloaded:
            return CohereLocalPlugin.localizedString(
                "The Cohere Transcribe model is not downloaded."
            )
        case .modelNotLoaded:
            return CohereLocalPlugin.localizedString(
                "The Cohere Transcribe model is not loaded. Open the plugin settings and load it first."
            )
        case .invalidRepositoryIdentifier:
            return CohereLocalPlugin.localizedString(
                "The pinned Cohere model repository identifier is invalid."
            )
        case .incompleteModelDownload:
            return CohereLocalPlugin.localizedString(
                "The Cohere model download completed without all required model files."
            )
        case .runtimeDownloadFailed:
            return CohereLocalPlugin.localizedString(
                "The CrispASR runtime download failed."
            )
        case .invalidRuntimeArchive:
            return CohereLocalPlugin.localizedString(
                "The verified CrispASR runtime archive is incomplete."
            )
        case .runtimeExtractionFailed(let message):
            let description = CohereLocalPlugin.localizedString(
                "The CrispASR runtime could not be extracted."
            )
            return "\(description) \(message)"
        case .assetVerificationFailed(let fileName):
            let description = CohereLocalPlugin.localizedString(
                "Cohere asset verification failed for:"
            )
            return "\(description) \(fileName)."
        case .invalidLocalServerURL:
            return CohereLocalPlugin.localizedString(
                "The local CrispASR server URL is invalid."
            )
        case .localPortReservationFailed:
            return CohereLocalPlugin.localizedString(
                "TypeWhisper could not reserve a local port for Cohere Transcribe."
            )
        case .runtimeExited(let output):
            let description = CohereLocalPlugin.localizedString(
                "CrispASR exited while starting."
            )
            return "\(description)\(output.isEmpty ? "" : "\n\(output)")"
        case .runtimeStartupTimedOut(let output):
            let description = CohereLocalPlugin.localizedString(
                "CrispASR did not become ready within five minutes."
            )
            return "\(description)\(output.isEmpty ? "" : "\n\(output)")"
        case .modelLoadFailed:
            return CohereLocalPlugin.localizedString(
                "The Cohere Transcribe model could not be loaded."
            )
        case .transcriptionFailed:
            return CohereLocalPlugin.localizedString(
                "Cohere Transcribe could not transcribe the recording."
            )
        }
    }
}

// MARK: - Settings View

@MainActor
private struct CohereLocalSettingsView: View {
    let plugin: CohereLocalPlugin

    private let bundle = CohereLocalPlugin.localizationBundle
    private let pollTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    private var linkedModel: CohereLocalModelDefinition {
        CohereLocalPlugin.model(for: selectedModelId) ?? CohereLocalPlugin.defaultModel
    }
    private var cohereModelURL: URL {
        URL(string: "https://huggingface.co/\(linkedModel.repositoryId)")!
    }
    private var crispAsrURL: URL {
        URL(string: "https://github.com/CrispStrobe/CrispASR/tree/v\(linkedModel.family.runtime.version)")!
    }
    #if !APPSTORE
    private let vadModelURL = URL(
        string: "https://huggingface.co/ggml-org/whisper-vad"
    )!
    #endif

    @Environment(\.pluginSettingsClose) private var closeSettings
    @State private var modelState: CohereLocalModelState = .notLoaded
    @State private var selectedModelId = CohereLocalPlugin.defaultModel.id
    @State private var downloadedModelIds: Set<String> = []
    @State private var onDemandModelId: String?
    @State private var showDeleteConfirmation = false
    @State private var modelIdPendingRemoval: String?
    @State private var huggingFaceTokenInput = ""
    @State private var showHuggingFaceToken = false
    @State private var isValidatingHuggingFaceToken = false
    @State private var huggingFaceTokenValidationResult: Bool?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    huggingFaceTokenSection
                    modelCard
                    capabilityNotes
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Embedded in the host's settings page there is nothing to close.
            if let closeSettings {
                Divider()

                HStack {
                    Spacer()
                    Button(String(localized: "Done", bundle: bundle)) {
                        closeSettings()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                .padding(16)
            }
        }
        .onAppear {
            refresh()
            huggingFaceTokenInput = plugin.huggingFaceToken ?? ""
        }
        .onReceive(pollTimer) { _ in refresh() }
        .onChange(of: huggingFaceTokenInput) { _, newValue in
            let normalized = PluginHuggingFaceTokenHelper.normalizedToken(newValue)
            if normalized != plugin.huggingFaceToken {
                huggingFaceTokenValidationResult = nil
            }
        }
        .alert(
            String(localized: "Remove downloaded model?", bundle: bundle),
            isPresented: $showDeleteConfirmation,
            presenting: modelIdPendingRemoval
        ) { modelId in
            Button(String(localized: "Cancel", bundle: bundle), role: .cancel) {}
            Button(String(localized: "Remove Model", bundle: bundle), role: .destructive) {
                Task {
                    try? await plugin.deleteDownloadedModel(modelId)
                    refresh()
                }
            }
        } message: { modelId in
            let modelName = CohereLocalPlugin.model(for: modelId).map {
                CohereLocalPlugin.localizedString($0.displayName, bundle: bundle)
            } ?? modelId
            #if APPSTORE
            Text(String.localizedStringWithFormat(
                String(localized: "This removes %@ from this Mac.", bundle: bundle),
                modelName
            ))
            #else
            Text(String.localizedStringWithFormat(
                String(
                    localized: "This removes %@. Shared runtime files remain while another variant is installed.",
                    bundle: bundle
                ),
                modelName
            ))
            #endif
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The host's settings page already shows the name and the badges.
            if closeSettings != nil {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.badge.mic")
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("Cohere Transcribe (Local)", bundle: bundle)
                        .font(.title2)
                        .fontWeight(.semibold)
                    Spacer()
                    Text("LOCAL · BATCH", bundle: bundle)
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary, in: Capsule())
                }
            }

            Group {
                #if APPSTORE
                Text(
                    "A private on-device GGUF and Metal provider for Cohere Transcribe 2. Audio stays on this Mac.",
                    bundle: bundle
                )
                #else
                Text(
                    "A private on-device GGUF and Metal provider for Cohere Transcribe 2 and 03-2026. Audio stays on this Mac.",
                    bundle: bundle
                )
                #endif
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    private var modelCard: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                Text("Model", bundle: bundle)
                    .font(.headline)

                ForEach(CohereLocalPlugin.models, id: \.id) { model in
                    modelRow(for: model)
                }
            }
            .padding(4)
        }
    }

    private func modelRow(for model: CohereLocalModelDefinition) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(CohereLocalPlugin.localizedString(model.displayName, bundle: bundle))
                        .font(.body)
                    Text(
                        "\(CohereLocalPlugin.localizedString(model.sizeDescription, bundle: bundle)) · \(CohereLocalPlugin.localizedString(model.ramRequirement, bundle: bundle))"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(CohereLocalPlugin.localizedString(model.detail, bundle: bundle))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 6) {
                    modelAction(for: model)
                    if downloadedModelIds.contains(model.id), !isBusy {
                        Button(String(localized: "Remove Model", bundle: bundle), role: .destructive) {
                            modelIdPendingRemoval = model.id
                            showDeleteConfirmation = true
                        }
                        .controlSize(.small)
                        .accessibilityLabel(Text(String.localizedStringWithFormat(String(localized: "Remove %@", bundle: bundle), modelName(model))))
                    }
                }
            }

            if model.id == selectedModelId {
                if case .preparing = modelState {
                    Text(
                        "Starting CrispASR with Metal and warming up the model. Dictation is ready when this finishes.",
                        bundle: bundle
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                } else if case .error(let message) = modelState {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder
    private func modelAction(for model: CohereLocalModelDefinition) -> some View {
        // The plugin holds one model at a time; its state belongs to the selected model.
        switch model.id == selectedModelId ? modelState : .notLoaded {
        case .notLoaded:
            if model.id == onDemandModelId, downloadedModelIds.contains(model.id) {
                PluginModelLoadsOnDemandStatus(bundle: bundle)
            } else {
                loadButton(for: model)
            }

        case .downloading(let progress):
            HStack(spacing: 8) {
                ProgressView(value: progress)
                    .frame(width: 80)
                    .accessibilityLabel(Text(String.localizedStringWithFormat(String(localized: "Downloading %@", bundle: bundle), modelName(model))))
                Text("\(Int(progress * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }

        case .preparing:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(Text(String.localizedStringWithFormat(String(localized: "Loading %@", bundle: bundle), modelName(model))))

        case .ready:
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel(Text("Loaded", bundle: bundle))
                Button(String(localized: "Unload", bundle: bundle)) {
                    plugin.unloadModel()
                    refresh()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text(String.localizedStringWithFormat(String(localized: "Unload %@", bundle: bundle), modelName(model))))
            }

        case .error:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .accessibilityLabel(Text("Error", bundle: bundle))
                loadButton(for: model)
            }
        }
    }

    private func modelName(_ model: CohereLocalModelDefinition) -> String {
        CohereLocalPlugin.localizedString(model.displayName, bundle: bundle)
    }

    private func loadButton(for model: CohereLocalModelDefinition) -> some View {
        Button(
            downloadedModelIds.contains(model.id)
                ? String(localized: "Load", bundle: bundle)
                : String(localized: "Download & Load", bundle: bundle)
        ) {
            load(model)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .disabled(isBusy)
        .accessibilityLabel(
            downloadedModelIds.contains(model.id)
                ? Text(String.localizedStringWithFormat(String(localized: "Load %@", bundle: bundle), modelName(model)))
                : Text(String.localizedStringWithFormat(String(localized: "Download and load %@", bundle: bundle), modelName(model)))
        )
    }

    private func load(_ model: CohereLocalModelDefinition) {
        let needsSelection = plugin.selectedModelId != model.id
        if needsSelection {
            plugin.selectModel(model.id)
        }
        refresh()
        // Selecting a downloaded model already starts loading it.
        if needsSelection, plugin.isModelDownloaded { return }
        Task {
            await plugin.loadModel()
            refresh()
        }
    }

    private var huggingFaceTokenSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("Hugging Face Token", bundle: bundle)
                    .font(.headline)

                Text(
                    "Optional. Increases download rate limits and may speed up the model download. Free at [huggingface.co/settings/tokens](https://app.typewhisper.com/go/api-key/cohere-local). The token is stored securely in Keychain.",
                    bundle: bundle
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack {
                    if showHuggingFaceToken {
                        TextField("hf_...", text: $huggingFaceTokenInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("Hugging Face token", bundle: bundle))
                    } else {
                        SecureField("hf_...", text: $huggingFaceTokenInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("Hugging Face token", bundle: bundle))
                    }

                    Button {
                        showHuggingFaceToken.toggle()
                    } label: {
                        Image(systemName: showHuggingFaceToken ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(showHuggingFaceToken ? Text("Hide Hugging Face token", bundle: bundle) : Text("Show Hugging Face token", bundle: bundle))

                    if plugin.huggingFaceToken != nil {
                        Button(String(localized: "Remove", bundle: bundle)) {
                            huggingFaceTokenInput = ""
                            huggingFaceTokenValidationResult = nil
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
                    .disabled(
                        PluginHuggingFaceTokenHelper.normalizedToken(huggingFaceTokenInput) == nil
                            || isValidatingHuggingFaceToken
                    )
                    .accessibilityLabel(Text("Save Hugging Face token", bundle: bundle))
                }

                if isValidatingHuggingFaceToken {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Validating token…", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let huggingFaceTokenValidationResult {
                    Label(
                        huggingFaceTokenValidationResult
                            ? String(localized: "Valid Hugging Face Token", bundle: bundle)
                            : String(localized: "Invalid Hugging Face Token", bundle: bundle),
                        systemImage: huggingFaceTokenValidationResult
                            ? "checkmark.circle.fill"
                            : "xmark.circle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(huggingFaceTokenValidationResult ? .green : .red)
                }
            }
            .padding(4)
        }
    }

    private var capabilityNotes: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Capabilities and limits", bundle: bundle)
                .font(.headline)

            #if APPSTORE
            capabilityRow(
                icon: "globe",
                text: String(
                    localized: "14 languages: English, French, German, Spanish, Italian, Portuguese, Dutch, Polish, Greek, Arabic, Japanese, Chinese, Vietnamese, and Korean. The model detects the language itself.",
                    bundle: bundle
                )
            )
            capabilityRow(
                icon: "exclamationmark.circle",
                text: String(
                    localized: "Transcribe 2 and Nano return word timestamps and recognize your dictionary terms once you enable them in Settings > Dictionary. No streaming, diarization, or translation.",
                    bundle: bundle
                )
            )
            capabilityRow(
                icon: "memorychip",
                text: String(
                    localized: "Transcribe 2 Q5_K is the recommended default. Q8_0 measured the same accuracy with a larger download, and Transcribe 2 Nano is the smallest. Only the selected model is loaded.",
                    bundle: bundle
                )
            )
            #else
            capabilityRow(
                icon: "globe",
                text: String(
                    localized: "14 languages: English, French, German, Spanish, Italian, Portuguese, Dutch, Polish, Greek, Arabic, Japanese, Chinese, Vietnamese, and Korean. Transcribe 2 detects the language itself; 03-2026 needs it selected.",
                    bundle: bundle
                )
            )
            capabilityRow(
                icon: "waveform.path",
                text: String(
                    localized: "For 03-2026, voice activity detection runs before every transcription to suppress silence and low-noise hallucinations.",
                    bundle: bundle
                )
            )
            capabilityRow(
                icon: "exclamationmark.circle",
                text: String(
                    localized: "Transcribe 2 and Nano return word timestamps and recognize your dictionary terms once you enable them in Settings > Dictionary. 03-2026 ignores terms. No streaming, diarization, or translation.",
                    bundle: bundle
                )
            )
            capabilityRow(
                icon: "memorychip",
                text: String(
                    localized: "Transcribe 2 Q5_K is the recommended default. Q8_0 measured the same accuracy with a larger download, and Transcribe 2 Nano is the smallest. The 03-2026 models stay available. Only the selected model is loaded.",
                    bundle: bundle
                )
            )
            #endif
            capabilityRow(
                icon: "hourglass",
                text: String(
                    localized: "The model stays resident while loaded. Metal is warmed up before the provider becomes ready, keeping the first transcription responsive.",
                    bundle: bundle
                )
            )

            Divider()

            Group {
                #if APPSTORE
                Text(
                    "Model weights are downloaded from a pinned Apache-2.0 GGUF revision. CrispASR is MIT-licensed.",
                    bundle: bundle
                )
                #else
                Text(
                    "Model weights are downloaded from a pinned Apache-2.0 GGUF revision. CrispASR and the VAD model are MIT-licensed.",
                    bundle: bundle
                )
                #endif
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 14) {
                Link(
                    String(localized: "Cohere model license", bundle: bundle),
                    destination: cohereModelURL
                )
                Link(
                    String(localized: "CrispASR license and notices", bundle: bundle),
                    destination: crispAsrURL
                )
                #if !APPSTORE
                Link(
                    String(localized: "VAD model license", bundle: bundle),
                    destination: vadModelURL
                )
                #endif
            }
            .font(.caption)
        }
    }

    private func capabilityRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .frame(width: 18)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var isBusy: Bool {
        switch modelState {
        case .downloading, .preparing:
            return true
        case .notLoaded, .ready, .error:
            return false
        }
    }

    private func refresh() {
        modelState = plugin.modelState
        selectedModelId = plugin.selectedModelId ?? CohereLocalPlugin.defaultModel.id
        downloadedModelIds = Set(plugin.downloadedModels.map(\.id))
        onDemandModelId = plugin.modelIdLoadedOnDemand
    }

    private func validateAndSaveHuggingFaceToken() {
        guard let token = PluginHuggingFaceTokenHelper.normalizedToken(
            huggingFaceTokenInput
        ) else {
            huggingFaceTokenValidationResult = false
            return
        }

        isValidatingHuggingFaceToken = true
        huggingFaceTokenValidationResult = nil
        Task {
            let isValid = await plugin.validateHuggingFaceToken(token)
            isValidatingHuggingFaceToken = false
            huggingFaceTokenValidationResult = isValid
            if isValid {
                plugin.setHuggingFaceToken(token)
                huggingFaceTokenInput = token
            }
        }
    }
}

// 03-2026 needs a source language; with a language detection plugin the host picks it when the
// user asked for automatic detection. Transcribe 2 detects the language itself.
extension CohereLocalPlugin: HostLanguageDetectionEnginePlugin {
    var languagesForHostDetection: [String] {
        selectedModelDefinition.family.detectsLanguage ? [] : Self.supportedLanguageCodes
    }
}
