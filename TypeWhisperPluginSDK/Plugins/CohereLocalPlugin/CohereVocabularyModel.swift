import CoreML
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
        /// The `generation` the model was loaded in.
        let generation: Int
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

    private static let tokenizerFile = "tokenizer.json"

    /// FluidAudio's own check skips `tokenizer.json`, which the vocabulary needs too.
    static var isDownloaded: Bool {
        CtcModels.modelsExist(at: cacheDirectory)
            && FileManager.default.fileExists(atPath: cacheDirectory.appendingPathComponent(tokenizerFile).path)
    }

    /// Downloads the files unless they are there; a download in progress finishes first. FluidAudio
    /// skips `tokenizer.json` when the models are there, so a cache without it gets only that file.
    func download(huggingFaceToken: String?) async throws {
        try await downloadGate.withLock {
            guard !Self.isDownloaded else { return }
            PluginHuggingFaceTokenHelper.applyTokenToEnvironment(huggingFaceToken)
            // A forced download would delete the models that Parakeet's Vocabulary Boosting uses.
            if CtcModels.modelsExist(at: Self.cacheDirectory) {
                try await Self.downloadTokenizer()
                return
            }
            let reservation = try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
                repositoryID: Self.variant.repo.remotePath,
                matching: ModelNames.CTC.requiredModels.sorted().map { "\($0)/*" }
                    + [ModelNames.CTC.vocabularyPath, Self.tokenizerFile],
                token: huggingFaceToken,
                destination: Self.cacheDirectory,
                trackedDirectory: Self.cacheDirectory,
                localRepositoryRoot: Self.cacheDirectory,
                modelName: "Parakeet CTC 110M"
            )
            defer { reservation?.release() }
            try await CtcModels.download(variant: Self.variant)
            if !Self.isDownloaded {
                try await Self.downloadTokenizer()
            }
        }
    }

    /// Fetches `tokenizer.json` and writes it only when it parses, so a failed fetch leaves the
    /// cache as it was.
    private static func downloadTokenizer() async throws {
        let url = try ModelRegistry.resolveModel(variant.repo.remotePath, tokenizerFile, revision: variant.repo.revision)
        let data = try await ModelHub.fetchFile(from: url, description: tokenizerFile)
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try data.write(to: cacheDirectory.appendingPathComponent(tokenizerFile), options: .atomic)
    }

    /// Raised by every unload. A transcription reads it before it takes the Cohere model, so a
    /// request that outlives an unload does not load the vocabulary model again.
    var generation: Int {
        state.withLock { $0.generation }
    }

    /// The model and a vocabulary for `terms`, loading the downloaded model first. Nil without
    /// downloaded files, without a term the model can spell or after an unload since `generation`.
    func resources(for terms: [CohereVocabularyRescoring.Term], generation: Int? = nil) async throws -> Resources? {
        guard !terms.isEmpty, let loaded = try await load(generation: generation) else { return nil }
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
            // An unload while the rescorer was built drops it.
            if state.loaded != nil, state.generation == loaded.generation {
                state.configured = Configured(terms: terms, resources: resources)
            }
        }
        return resources
    }

    /// Loads the downloaded model once; concurrent callers share the load. Nil without files, or
    /// when the model was unloaded since `generation`.
    private func load(generation requested: Int? = nil) async throws -> Loaded? {
        enum Next {
            case ready(Loaded)
            case wait(Task<Loaded, Error>)
            case stale
        }
        guard Self.isDownloaded else { return nil }
        let next = state.withLock { state -> Next in
            if let requested, requested != state.generation { return .stale }
            if let loaded = state.loaded { return .ready(loaded) }
            if let loading = state.loading { return .wait(loading) }
            let directory = Self.cacheDirectory
            let generation = state.generation
            let task = Task {
                let started = ContinuousClock.now
                let defaultModels = try await CtcModels.loadDirect(from: directory, variant: Self.variant)
                let models = try Self.withMelSpectrogramOnCPU(defaultModels, directory: directory)
                let tokenizer = try await CtcTokenizer.load(from: directory)
                Self.logger.info("Vocabulary model loaded in \(String(describing: ContinuousClock.now - started), privacy: .public)")
                return Loaded(
                    generation: generation,
                    models: models,
                    tokenizer: tokenizer,
                    spotter: CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
                )
            }
            state.loading = task
            return .wait(task)
        }
        switch next {
        case .stale:
            return nil
        case .ready(let loaded):
            return loaded
        case .wait(let task):
            // Only the load still in `loading` may change it: an unload clears it, and a retry
            // after a failed load puts a new one there.
            do {
                let loaded = try await task.value
                state.withLock { state in
                    guard state.loading == task else { return }
                    state.loaded = loaded
                    state.loading = nil
                }
                return loaded
            } catch {
                state.withLock { state in
                    if state.loading == task { state.loading = nil }
                }
                throw error
            }
        }
    }

    /// FluidAudio 0.17.5 loads the MelSpectrogram with the encoder's `.cpuAndNeuralEngine`. On
    /// macOS 27.0.1 Core ML then puts part of it on the Neural Engine of M1 Pro and M4 Max Macs,
    /// and the encoder writes blank on every frame (FluidAudio #1074, fixed in 0.18.1 by running
    /// it on the CPU). This loads it on the CPU the same way.
    private static func withMelSpectrogramOnCPU(_ models: CtcModels, directory: URL) throws -> CtcModels {
        let configuration = MLModelConfigurationUtils.defaultConfiguration(computeUnits: .cpuOnly)
        let melSpectrogram = try MLModel(
            contentsOf: directory.appendingPathComponent(ModelNames.CTC.melSpectrogramPath),
            configuration: configuration
        )
        return CtcModels(
            melSpectrogram: melSpectrogram,
            encoder: models.encoder,
            configuration: models.configuration,
            vocabulary: models.vocabulary,
            variant: models.variant
        )
    }

    /// The CTC log-probabilities of `samples` and the vocabulary to rescore with; nil without
    /// downloaded files, without a term the model can spell or after an unload since `generation`.
    func spot(_ samples: [Float], terms: [CohereVocabularyRescoring.Term], generation: Int) async throws -> Spotting? {
        guard let resources = try await resources(for: terms, generation: generation) else { return nil }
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

    /// Loads the downloaded model ahead of the next transcription, unless it was unloaded since
    /// `generation`.
    func prepare(generation: Int) async throws {
        _ = try await load(generation: generation)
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
