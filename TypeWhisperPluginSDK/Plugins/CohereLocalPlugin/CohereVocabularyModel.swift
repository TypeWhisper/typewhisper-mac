import FluidAudio
import Foundation
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK
import os

/// Parakeet's CTC vocabulary model (parakeet-ctc-110m), which rescores the dictionary terms in
/// Transcribe 2's transcripts. FluidAudio keeps its files in one cache for every app, so Vocabulary
/// Boosting in the Parakeet plugin and this plugin download it once.
///
/// The model loads at the first transcription with terms and stays loaded while Transcribe 2 or
/// Nano is, so users without terms keep the memory free.
final class CohereVocabularyModel: @unchecked Sendable {
    /// The loaded model and the vocabulary of the latest terms.
    struct Resources: Sendable {
        let models: CtcModels
        let spotter: CtcKeywordSpotter
        let vocabulary: CustomVocabularyContext
        let rescorer: VocabularyRescorer
    }

    struct Spotting: Sendable {
        let resources: Resources
        /// Log-probabilities per frame, `[frames][tokens]`.
        let logProbs: [[Float]]
        /// Seconds of audio per frame.
        let frameDuration: Double
    }

    private struct Loaded: Sendable {
        let models: CtcModels
        let tokenizer: CtcTokenizer
        let spotter: CtcKeywordSpotter
    }

    private struct Configured: Sendable {
        let terms: [CohereVocabularyRescoring.Term]
        let resources: Resources?
    }

    private struct State {
        var loaded: Loaded?
        var loading: Task<Loaded, Error>?
        var configured: Configured?
        /// Raised by `unload()`, so a load that finishes afterwards is dropped.
        var generation = 0
    }

    static let variant = CtcModelVariant.ctc110m

    private static let logger = Logger(subsystem: CohereLocalPlugin.pluginId, category: "VocabularyModel")

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let downloadGate = PluginLocalInferenceGate()

    static var cacheDirectory: URL {
        CtcModels.defaultCacheDirectory(for: variant)
    }

    static var isDownloaded: Bool {
        CtcModels.modelsExist(at: cacheDirectory)
    }

    /// Downloads the files unless they are there; a download in progress finishes first.
    func download(huggingFaceToken: String?) async throws {
        try await downloadGate.withLock {
            guard !Self.isDownloaded else { return }
            PluginHuggingFaceTokenHelper.applyTokenToEnvironment(huggingFaceToken)
            let reservation = try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
                repositoryID: Self.variant.repo.remotePath,
                matching: ModelNames.CTC.requiredModels.sorted().map { "\($0)/*" } + [ModelNames.CTC.vocabularyPath],
                token: huggingFaceToken,
                destination: Self.cacheDirectory,
                trackedDirectory: Self.cacheDirectory,
                localRepositoryRoot: Self.cacheDirectory,
                modelName: "Parakeet CTC 110M"
            )
            defer { reservation?.release() }
            try await CtcModels.download(variant: Self.variant)
        }
    }

    /// The model and a vocabulary for `terms`, loading the downloaded model first. Nil without
    /// downloaded files or without a term the model can spell.
    func resources(for terms: [CohereVocabularyRescoring.Term]) async throws -> Resources? {
        guard !terms.isEmpty, let loaded = try await load() else { return nil }
        if let configured = state.withLock({ $0.configured }), configured.terms == terms {
            return configured.resources
        }
        let resources: Resources?
        if let vocabulary = CohereVocabularyRescoring.vocabulary(for: terms, tokenizer: loaded.tokenizer) {
            let rescorer = try await CohereVocabularyRescoring.makeRescorer(
                spotter: loaded.spotter,
                vocabulary: vocabulary,
                ctcModelDirectory: Self.cacheDirectory
            )
            resources = Resources(
                models: loaded.models,
                spotter: loaded.spotter,
                vocabulary: vocabulary,
                rescorer: rescorer
            )
        } else {
            resources = nil
        }
        state.withLock { state in
            if state.loaded != nil {
                state.configured = Configured(terms: terms, resources: resources)
            }
        }
        return resources
    }

    /// Loads the downloaded model once; concurrent callers share the load. Nil without files.
    private func load() async throws -> Loaded? {
        enum Next {
            case ready(Loaded)
            case wait(Task<Loaded, Error>, generation: Int)
        }
        guard Self.isDownloaded else { return nil }
        let next = state.withLock { state -> Next in
            if let loaded = state.loaded { return .ready(loaded) }
            if let loading = state.loading { return .wait(loading, generation: state.generation) }
            let directory = Self.cacheDirectory
            let task = Task {
                let started = ContinuousClock.now
                let models = try await CtcModels.loadDirect(from: directory, variant: Self.variant)
                let tokenizer = try await CtcTokenizer.load(from: directory)
                Self.logger.info("Vocabulary model loaded in \(String(describing: ContinuousClock.now - started), privacy: .public)")
                return Loaded(
                    models: models,
                    tokenizer: tokenizer,
                    spotter: CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
                )
            }
            state.loading = task
            return .wait(task, generation: state.generation)
        }
        switch next {
        case .ready(let loaded):
            return loaded
        case .wait(let task, let generation):
            do {
                let loaded = try await task.value
                state.withLock { state in
                    guard state.generation == generation else { return }
                    state.loaded = loaded
                    state.loading = nil
                }
                return loaded
            } catch {
                state.withLock { state in
                    if state.generation == generation { state.loading = nil }
                }
                throw error
            }
        }
    }

    /// The CTC log-probabilities of `samples` and the vocabulary to rescore with; nil without
    /// downloaded files or without a term the model can spell.
    func spot(_ samples: [Float], terms: [CohereVocabularyRescoring.Term]) async throws -> Spotting? {
        guard let resources = try await resources(for: terms) else { return nil }
        try Task.checkCancellation()
        guard CohereCtcLogProbabilities.supports(resources.models) else {
            let result = try await resources.spotter.spotKeywordsWithLogProbs(
                audioSamples: samples,
                customVocabulary: resources.vocabulary,
                minScore: nil
            )
            return Spotting(resources: resources, logProbs: result.logProbs, frameDuration: result.frameDuration)
        }
        let result = try await CohereCtcLogProbabilities.compute(
            for: samples,
            models: resources.models,
            blankId: resources.spotter.blankId
        )
        return Spotting(resources: resources, logProbs: result.logProbs, frameDuration: result.frameDuration)
    }

    /// Loads the downloaded model ahead of the next transcription.
    func prepare() async throws {
        _ = try await load()
    }

    /// Frees the model; the next transcription with terms loads it again.
    func unload() {
        state.withLock { state in
            state.generation += 1
            state.loaded = nil
            state.loading = nil
            state.configured = nil
        }
    }

    var isLoaded: Bool {
        state.withLock { $0.loaded != nil }
    }
}
