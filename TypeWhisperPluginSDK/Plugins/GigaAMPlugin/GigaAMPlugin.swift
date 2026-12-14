import Combine
import Foundation
import HuggingFace
import SwiftUI
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

// MARK: - Plugin Entry Point

@objc(GigaAMPlugin)
final class GigaAMPlugin: NSObject, TranscriptionEnginePlugin, TranscriptionModelCatalogProviding,
    DictionaryTermsCapabilityProviding, PluginSettingsActivityReporting, PluginDownloadedModelManaging,
    PassiveModelRestoreProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.gigaam"
    static let pluginName = "GigaAM"

    fileprivate var host: HostServices?
    fileprivate var _selectedModelId: String?
    fileprivate var runtime: GigaAMRuntime?
    fileprivate var loadedModelId: String?
    private let activationLock = NSRecursiveLock()
    private var _activationID = UUID()
    private var activationID: UUID {
        get { activationLock.withLock { _activationID } }
        set { activationLock.withLock { _activationID = newValue } }
    }
    fileprivate var _hfToken: String?

    fileprivate var modelState: GigaAMModelState = .notLoaded

    // Type erasure at the property keeps the plugin loadable on macOS 14.
    private let adaptivePreparation = GigaAMAdaptivePreparation<@Sendable (ArraySlice<Float>) throws -> String>()
    private var _processingMode = GigaAMProcessingMode.neuralEngine
    private var accelerationTask: Task<Void, Never>?
    private var pendingCleanup: Task<Void, Never>?
    private var assetIdentity: [GigaAMAdaptiveAssets.Identity]?
    private var preparationIdentity: [GigaAMAdaptiveAssets.Identity]?
    private var accelerationProgress: Progress?
    private var assetState: GigaAMAccelerationState = .hidden

    private let passiveRestoreController = PluginPassiveModelRestoreController()
    let modelLoadGate = PluginLocalInferenceGate()
    private var _explicitModelLoadTask: Task<Void, Never>?
    private(set) var explicitModelLoadTask: Task<Void, Never>? {
        get { activationLock.withLock { _explicitModelLoadTask } }
        set { activationLock.withLock { _explicitModelLoadTask = newValue } }
    }
    private var _genericModelLoadTask: Task<Void, Never>?
    private(set) var genericModelLoadTask: Task<Void, Never>? {
        get { activationLock.withLock { _genericModelLoadTask } }
        set { activationLock.withLock { _genericModelLoadTask = newValue } }
    }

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
        activationLock.withLock {
            activationID = UUID()
            adaptivePreparation.reset()
            cancelAccelerationDownload()
            self.host = host
            // Preserve automatic acceleration for existing installations with the optional asset.
            _processingMode = (host.userDefault(forKey: "processingMode") as? String)
                .flatMap(GigaAMProcessingMode.init(rawValue:)) ?? .neuralEngine
            _selectedModelId = host.userDefault(forKey: "selectedModel") as? String
                ?? Self.availableModels.first?.id
            _hfToken = PluginHuggingFaceTokenHelper.loadToken(from: host)

            if shouldRestoreLoadedModelsPassively {
                requestPassiveModelRestore()
            }
        }
    }

    func deactivate() {
        activationLock.withLock {
            genericModelLoadTask?.cancel()
            genericModelLoadTask = nil
            explicitModelLoadTask?.cancel()
            explicitModelLoadTask = nil
            passiveRestoreController.cancel()
            adaptivePreparation.reset()
            activationID = UUID()
            runtime = nil
            loadedModelId = nil
            modelState = .notLoaded
            cancelAccelerationDownload()
            host = nil
        }
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "gigaam" }
    var providerDisplayName: String { "GigaAM" }

    var isConfigured: Bool {
        activationLock.withLock { runtime != nil && loadedModelId != nil }
    }

    /// Older hosts use the same unload selector for timers and explicit commands.
    /// Only expose the override when the host can distinguish them.
    var supportsModelRetention: Bool {
        activationLock.withLock {
            (host as? NSObjectProtocol)?.responds(to: NSSelectorFromString("keepsModelLoaded")) == true
        }
    }

    private static let retentionKey = "typeWhisper.keepModelLoaded"

    var keepModelLoaded: Bool {
        get { activationLock.withLock { host?.userDefault(forKey: Self.retentionKey) as? Bool ?? false } }
        set {
            activationLock.withLock {
                guard let host, supportsModelRetention, newValue != keepModelLoaded else { return }
                host.setUserDefault(newValue ? true : nil, forKey: Self.retentionKey)
                if newValue, host.shouldRestoreLoadedModelsPassively, !isConfigured {
                    requestPassiveModelRestore()
                }
                // Cancel or re-arm the host's idle timer even for a loaded model.
                host.notifyCapabilitiesChanged()
            }
        }
    }

    var shouldRestoreLoadedModelsPassively: Bool {
        host?.shouldRestoreLoadedModelsPassively ?? true
    }

    var transcriptionModels: [PluginModelInfo] {
        guard let loadedModelId else { return [] }
        return Self.availableModels
            .filter { $0.id == loadedModelId }
            .map { PluginModelInfo(id: $0.id, displayName: $0.localizedDisplayName, languageCount: $0.files.languages.count) }
    }

    var availableModels: [PluginModelInfo] {
        Self.availableModels.map { def in
            PluginModelInfo(
                id: def.id,
                displayName: def.localizedDisplayName,
                sizeDescription: def.sizeDescription,
                languageCount: def.files.languages.count,
                downloaded: hasDownloadedModel(def),
                loaded: def.id == loadedModelId
            )
        }
    }

    var downloadedModels: [PluginModelInfo] {
        availableModels.filter { $0.downloaded == true }
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        try activationLock.withLock {
            guard modelState != .loading else { throw PluginModelImportError.busy }
            guard let modelDef = Self.availableModels.first(where: { $0.id == modelId }) else { return }

            if modelDef.files == .v4 { cancelAccelerationDownload() }
            if _selectedModelId == modelId || host?.userDefault(forKey: "loadedModel") as? String == modelId {
                // A task queued on modelLoadGate has not set .loading yet.
                // Invalidate it before removing files it could redownload.
                activationID = UUID()
                genericModelLoadTask?.cancel()
                genericModelLoadTask = nil
                explicitModelLoadTask?.cancel()
                explicitModelLoadTask = nil
                passiveRestoreController.cancel()
            }
            if loadedModelId == modelId {
                unloadModel(clearPersistence: true)
            }
            if _selectedModelId == modelId {
                _selectedModelId = nil
                host?.setUserDefault(nil, forKey: "selectedModel")
            }
            if host?.userDefault(forKey: "loadedModel") as? String == modelId {
                host?.setUserDefault(nil, forKey: "loadedModel")
            }

            try deleteModelFiles(modelDef)
            host?.notifyCapabilitiesChanged()
        }
    }

    var supportedLanguages: [String] {
        (Self.availableModels.first { $0.id == selectedModelId } ?? Self.availableModels[0]).files.languages
    }

    var selectedModelId: String? { _selectedModelId }

    func selectModel(_ modelId: String) {
        activationLock.withLock {
            if _selectedModelId != modelId || (loadedModelId != nil && loadedModelId != modelId) {
                unloadModel(clearPersistence: true)
            }
            _selectedModelId = modelId
            host?.setUserDefault(modelId, forKey: "selectedModel")
            guard loadedModelId != modelId, modelState != .loading,
                  let definition = Self.availableModels.first(where: { $0.id == modelId }),
                  hasDownloadedModel(definition) else { return }
            // Advertise the cached restore immediately so a generic request cannot replace it.
            modelState = .loading
            let generation = activationID
            genericModelLoadTask = Task {
                guard !Task.isCancelled, generation == activationID, host != nil else { return }
                try? await loadModel(definition, expectedGeneration: generation)
            }
        }
    }

    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }
    var dictionaryTermsSupport: DictionaryTermsSupport { .unsupported }

    func transcribe(
        audio: AudioData, language: String?, translate: Bool, prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await transcribeAudio(audio, language: language, translate: translate, onProgress: nil)
    }

    func transcribe(
        audio: AudioData, language: String?, translate: Bool, prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribeAudio(audio, language: language, translate: translate, onProgress: onProgress)
    }

    private func transcribeAudio(
        _ audio: AudioData, language: String?, translate: Bool,
        onProgress: (@Sendable (String) -> Bool)?
    ) async throws -> PluginTranscriptionResult {
        try await PluginLocalInferenceGate.shared.withLock { [self] in
            // Keep this request on the same backend across chunks, even if the user switches.
            let (runtime, accelerated) = activationLock.withLock {
                (runtime, _processingMode == .neuralEngine && runtime?.files == .v4 ? adaptivePreparation.ready : nil)
            }
            guard let runtime else { throw PluginTranscriptionError.notConfigured }
            guard !translate else {
                throw PluginTranscriptionError.apiError(String(localized: "GigaAM cannot translate.", bundle: gigaAMPluginBundle))
            }
            let detected = runtime.files.transcriptLanguage(for: language)
            do {
                if let accelerated, !audio.samples.isEmpty {
                    let progress = GigaAMTranscriptProgress()
                    var transcript = ""
                    let finished = try GigaAMAdaptivePolicy.transcribe(
                        audio.samples,
                        progressIsObservable: onProgress != nil,
                        recognize: accelerated.value,
                        publish: { raw in
                            let text = GigaAMVocabulary.normalizeSpacing(raw)
                            transcript = progress.append(progress.continuing(text))
                            if onProgress?(transcript) == false { throw CancellationError() }
                        },
                        failed: { adaptivePreparation.reject(accelerated) }
                    )
                    if finished {
                        return PluginTranscriptionResult(text: transcript, detectedLanguage: detected)
                    }
                }
                // Retry from the start without carrying over the accelerated draft.
                let progress = GigaAMTranscriptProgress()
                return try await PluginAudioChunking.transcribe(
                    audio, maximumChunkDuration: GigaAMRuntime.maximumChunkDuration
                ) { chunk in
                    try Task.checkCancellation()
                    let text = progress.continuing(try runtime.transcribe(chunk.samples, language: language))
                    try Task.checkCancellation()
                    let transcript = progress.append(text)
                    if onProgress?(transcript) == false { throw CancellationError() }
                    return PluginTranscriptionResult(text: text, detectedLanguage: detected)
                }
            } catch let error as CancellationError {
                throw error
            } catch let error as PluginTranscriptionError {
                throw error
            } catch {
                // ONNX Runtime and model errors are unknown to the host; report them as engine errors.
                let message = String(localized: "GigaAM transcription failed: \(error.localizedDescription)", bundle: gigaAMPluginBundle)
                throw PluginTranscriptionError.apiError(message)
            }
        }
    }
}

// MARK: - Optional Core ML download

extension GigaAMPlugin {
    private var accelerationDirectory: URL? {
        #if !APPSTORE && arch(arm64)
        guard #available(macOS 15, *), let host,
              let selected = Self.availableModels.first(where: { $0.id == _selectedModelId }),
              selected.files == .v4, hasDownloadedModel(selected) else { return nil }
        return host.pluginDataDirectory.appendingPathComponent("accelerators", isDirectory: true)
        #else
        return nil
        #endif
    }

    /// Only settings ask for this state. Local discovery must never start a download or load ONNX.
    var accelerationState: GigaAMAccelerationState {
        activationLock.withLock {
            guard modelState != .loading, let directory = accelerationDirectory else { return .hidden }
            if let progress = accelerationProgress { return .downloading(progress.fractionCompleted) }
            let assets = GigaAMAdaptiveAssets(root: directory.appendingPathComponent(GigaAMAdaptiveAssets.directoryName))
            let identity = assets.identity
            if assetIdentity != identity {
                cancelAccelerationDownload()
                assetIdentity = identity
            }
            if preparationIdentity != identity, adaptivePreparation.state == .ready {
                // In-flight requests own their runtime; the next request must use ONNX.
                adaptivePreparation.reset()
            }
            guard assetState == .hidden else { return assetState }
            guard let identity else { return .available }
            if preparationIdentity == identity {
                // Warm-up verifies this exact set of files before loading either profile.
                switch adaptivePreparation.state {
                case .ready:
                    assetState = .installed
                    return .installed
                case .preparing: return .checking
                case .idle, .failed: break
                }
            }
            assetState = .checking
            accelerationTask = Task.detached(priority: .utility) { [weak self] in
                let valid = (try? assets.validate()) != nil
                self?.finishAcceleration(valid ? .installed : .available)
            }
            return .checking
        }
    }

    @discardableResult
    func startAccelerationDownload() -> Task<Void, Never>? {
        #if !APPSTORE && arch(arm64)
        if #available(macOS 15, *) { return downloadAcceleration() }
        #endif
        return nil
    }

    #if !APPSTORE && arch(arm64)
    @available(macOS 15, *)
    func downloadAcceleration(using installer: GigaAMAccelerationInstaller = .init()) -> Task<Void, Never>? {
        activationLock.withLock {
            guard modelState != .loading, let directory = accelerationDirectory, let host,
                  accelerationTask == nil, assetState != .installed else { return nil }
            let progress = Progress(totalUnitCount: 0)
            accelerationProgress = progress
            let previous = pendingCleanup
            pendingCleanup = nil
            let task = Task.detached(priority: .utility) { [weak self] in
                // A cancelled transfer may still be unwinding its staging-directory lease.
                await previous?.value
                do {
                    try Task.checkCancellation()
                    try await installer.install(in: directory, host: host, progress: progress) { [weak self] stage, destination in
                        guard let self else { throw CancellationError() }
                        try self.activationLock.withLock {
                            try Task.checkCancellation()
                            guard self.accelerationDirectory == directory else { throw CancellationError() }
                            if let stage { try GigaAMAccelerationInstaller.publish(stage, to: destination) }
                            // The swap, UI verdict and prewarm are one operation with respect to Cancel.
                            self.assetIdentity = GigaAMAdaptiveAssets(root: destination).identity
                            self.finishAcceleration(.installed, prewarm: true)
                        }
                    }
                } catch let error as PluginModelDownloadRefusedError {
                    self?.finishAcceleration(.failed(error.localizedDescription))
                } catch let error as PluginInsufficientDiskSpaceError {
                    self?.finishAcceleration(.failed(error.localizedDescription))
                } catch is GigaAMAdaptiveError {
                    self?.finishAcceleration(.failed(String(
                        localized: "Core ML files failed verification. Download them again.", bundle: gigaAMPluginBundle
                    )))
                } catch {
                    self?.finishAcceleration(.failed(String(
                        localized: "Could not install Core ML acceleration. Check your connection and available disk space.",
                        bundle: gigaAMPluginBundle
                    )))
                }
            }
            accelerationTask = task
            return task
        }
    }
    #endif

    func cancelAccelerationDownload() {
        activationLock.withLock {
            if let task = accelerationTask {
                task.cancel()
                if accelerationProgress != nil { pendingCleanup = task }
            }
            accelerationTask = nil
            accelerationProgress = nil
            assetState = .hidden
        }
    }

    private func finishAcceleration(_ state: GigaAMAccelerationState, prewarm: Bool = false) {
        activationLock.withLock {
            // Cancellation and completion share this lock. A late task cannot affect a newer selection.
            guard !Task.isCancelled else { return }
            accelerationTask = nil
            accelerationProgress = nil
            assetState = state
            guard state == .installed else { return }
            if prewarm || preparationIdentity != assetIdentity { adaptivePreparation.reset() }
            if adaptivePreparation.state == .idle { triggerPrewarmModel() }
        }
    }
}

// MARK: - Model Management

extension GigaAMPlugin {
    fileprivate func loadModel(_ modelDef: GigaAMModelDef, passively: Bool = false,
                               expectedGeneration: UUID? = nil) async throws {
        let generation = expectedGeneration ?? activationID
        try await modelLoadGate.withLock { [self] in
            try Task.checkCancellation()
            guard generation == activationID, host != nil else { throw CancellationError() }
            if passively {
                guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
            }
            guard !(isConfigured && loadedModelId == modelDef.id) else { return }
            try await performModelLoad(modelDef, allowDownloads: !passively, generation: generation)
        }
    }

    private func performModelLoad(_ modelDef: GigaAMModelDef, allowDownloads: Bool, generation: UUID) async throws {
        try activationLock.withLock {
            try Task.checkCancellation()
            guard generation == activationID, host != nil else { throw CancellationError() }
            if modelDef.files != .v4 { cancelAccelerationDownload() }
            modelState = .loading
        }
        do {
            let modelsDir = modelsDirectory ?? FileManager.default.temporaryDirectory
            try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

            let modelDirectory: URL
            if let existing = usableModelDirectory(for: modelDef, modelsDirectory: modelsDir) {
                modelDirectory = existing
            } else {
                guard allowDownloads else {
                    modelState = .notLoaded
                    return
                }
                // Refuse before the size lookup, and keep any partial cache untouched.
                try host?.requireModelDownloadAllowed()
                modelDirectory = try await downloadModel(modelDef, modelsDirectory: modelsDir)
            }
            guard let preprocessorURL = Self.preprocessorURL else {
                throw GigaAMRuntimeError.missingOutput("preprocessor")
            }
            try activationLock.withLock {
                try Task.checkCancellation()
                guard generation == activationID, host != nil else { throw CancellationError() }
                // Settings can replace the model without first calling selectModel.
                adaptivePreparation.reset()
                runtime = nil
                loadedModelId = nil
            }
            let loaded = try GigaAMRuntime(
                modelDirectory: modelDirectory, files: modelDef.files, preprocessorURL: preprocessorURL
            )

            try activationLock.withLock {
                try Task.checkCancellation()
                guard generation == activationID, host != nil else { throw CancellationError() }
                runtime = loaded
                loadedModelId = modelDef.id
                _selectedModelId = modelDef.id
                host?.setUserDefault(modelDef.id, forKey: "selectedModel")
                host?.setUserDefault(modelDef.id, forKey: "loadedModel")
                modelState = .ready(modelDef.id)
                triggerPrewarmModel()
                host?.notifyCapabilitiesChanged()
            }
        } catch is CancellationError {
            if generation == activationID, host != nil {
                modelState = loadedModelId.map { .ready($0) } ?? .notLoaded
            }
            throw CancellationError()
        } catch {
            if generation == activationID { modelState = .error(error.localizedDescription) }
            throw error
        }
    }

    private func downloadModel(_ modelDef: GigaAMModelDef, modelsDirectory: URL) async throws -> URL {
        removeIncompleteModelIfNeeded(modelDef, modelsDirectory: modelsDirectory)
        guard let repoID = Repo.ID(rawValue: modelDef.repoId) else {
            let message = String(localized: "Invalid repository ID: \(modelDef.repoId)", bundle: gigaAMPluginBundle)
            throw NSError(domain: "GigaAMPlugin", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        let spaceReservation = try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
            repositoryID: modelDef.repoId,
            revision: modelDef.revision ?? "main",
            matching: modelDef.files.all,
            token: _hfToken,
            destination: modelsDirectory,
            trackedDirectory: PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory)
                .repositoryCacheDirectory(for: modelDef.repoId),
            // HubClient downloads through URLSession's temporary directory.
            stagingDirectory: FileManager.default.temporaryDirectory,
            modelName: modelDef.localizedDisplayName
        )
        defer { spaceReservation?.release() }
        let client = HubClient(
            host: HubClient.defaultHost,
            bearerToken: PluginHuggingFaceTokenHelper.normalizedToken(_hfToken),
            cache: HubCache(cacheDirectory: modelsDirectory)
        )
        do {
            let directory = try await client.downloadSnapshot(
                of: repoID, revision: modelDef.revision ?? "main", matching: modelDef.files.all
            )
            guard PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory)
                .isUsableModelDirectory(directory, requirements: modelDef.requirements) else {
                let message = String(localized: "Downloaded model is incomplete: \(modelDef.repoId)", bundle: gigaAMPluginBundle)
                throw NSError(domain: "GigaAMPlugin", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
            }
            return directory
        } catch {
            removeIncompleteModelIfNeeded(modelDef, modelsDirectory: modelsDirectory)
            throw error
        }
    }

    /// The feature extractor ships with the plugin; only the model weights are downloaded.
    static var preprocessorURL: URL? {
        gigaAMPluginBundle.url(forResource: "gigaam_v3_preprocessor", withExtension: "onnx")
    }

    var processingMode: GigaAMProcessingMode {
        get { activationLock.withLock { _processingMode } }
        set {
            activationLock.withLock {
                guard let host, processingStatus.mode != nil, _processingMode != newValue else { return }
                _processingMode = newValue
                host.setUserDefault(newValue.rawValue, forKey: "processingMode")
                // Invalidate only the optional graph. ONNX stays loaded for recognition and fallback.
                adaptivePreparation.reset()
                if newValue == .neuralEngine { triggerPrewarmModel() }
            }
        }
    }

    /// Readiness for the next request, not hardware telemetry for the last one.
    var processingStatus: GigaAMProcessingStatus {
        #if !APPSTORE && arch(arm64)
        guard #available(macOS 15, *) else { return .unsupported }
        return activationLock.withLock {
            let files = runtime?.files ?? Self.availableModels.first { $0.id == _selectedModelId }?.files
            guard files == .v4 else { return .otherModel }
            guard _processingMode == .neuralEngine else { return .cpu }
            guard runtime != nil else { return .unloaded }
            switch adaptivePreparation.state {
            case .idle: return .missingAssets
            case .preparing: return .preparing
            case .ready: return .ready
            case .failed: return .fallback
            }
        }
        #else
        return .unsupported
        #endif
    }

    /// Optional host selector. Only an explicitly installed asset can enable this path.
    @objc func triggerPrewarmModel() {
        #if !APPSTORE && arch(arm64)
        guard #available(macOS 15, *) else { return }
        activationLock.withLock {
            guard _processingMode == .neuralEngine, runtime?.files == .v4, adaptivePreparation.state == .idle,
                  let directory = host?.pluginDataDirectory.appendingPathComponent("accelerators", isDirectory: true) else { return }
            let root = directory.appendingPathComponent(GigaAMAdaptiveAssets.directoryName, isDirectory: true)
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent("runtime.json").path) else { return }
            let assets = GigaAMAdaptiveAssets(root: root)
            let identity = assets.identity
            let started = adaptivePreparation.start {
                let accelerated = try await GigaAMAdaptiveRuntime.prepare(
                    assets: assets,
                    cache: directory.appendingPathComponent("compiled-v1", isDirectory: true)
                )
                return { try accelerated.transcribe($0) }
            }
            if started != nil { preparationIdentity = identity }
        }
        #endif
    }

    #if SWIFT_PACKAGE
    func waitForAccelerationCheck() async {
        let pending = activationLock.withLock { accelerationTask }
        await pending?.value
    }

    func waitForAdaptivePreparation() async -> Bool {
        await adaptivePreparation.wait()
    }
    #endif

    @objc func triggerAutoUnload() { unloadModel(clearPersistence: false) }
    @objc func triggerRestoreModel() {
        activationLock.withLock {
            guard !isConfigured, modelState != .loading, explicitModelLoadTask == nil else { return }
            genericModelLoadTask?.cancel()
            let generation = activationID
            genericModelLoadTask = Task {
                guard !Task.isCancelled, generation == activationID, host != nil else { return }
                await restoreLoadedModel(allowDownloads: true, expectedGeneration: generation)
            }
        }
    }

    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        activationLock.withLock {
            guard let modelId = modelId.map(String.init),
                  let modelDef = Self.availableModels.first(where: { $0.id == modelId }) else {
                return
            }
            if loadedModelId != nil, loadedModelId != modelId {
                unloadModel(clearPersistence: true)
            }
            if loadedModelId == nil,
               host?.userDefault(forKey: "loadedModel") as? String != modelId {
                host?.setUserDefault(nil, forKey: "loadedModel")
            }
            if modelDef.files != .v4 { cancelAccelerationDownload() }
            _selectedModelId = modelId
            host?.setUserDefault(modelId, forKey: "selectedModel")
            // Supersede the previous request synchronously, before either task runs.
            genericModelLoadTask?.cancel()
            genericModelLoadTask = nil
            explicitModelLoadTask?.cancel()
            activationID = UUID()
            if isConfigured, loadedModelId == modelId {
                modelState = .ready(modelId)
            }
            let generation = activationID
            explicitModelLoadTask = Task {
                defer {
                    activationLock.withLock {
                        if generation == activationID { explicitModelLoadTask = nil }
                    }
                }
                guard !Task.isCancelled, generation == activationID, host != nil else { return }
                try? await loadModel(modelDef, expectedGeneration: generation)
            }
        }
    }

    private func unloadModel(clearPersistence: Bool) {
        activationLock.withLock {
            // Reject pending loads before they can repopulate an unloaded engine.
            activationID = UUID()
            genericModelLoadTask?.cancel()
            genericModelLoadTask = nil
            explicitModelLoadTask?.cancel()
            explicitModelLoadTask = nil
            passiveRestoreController.cancel()
            adaptivePreparation.reset()
            runtime = nil
            loadedModelId = nil
            modelState = .notLoaded
            if clearPersistence {
                cancelAccelerationDownload()
                host?.setUserDefault(nil, forKey: "loadedModel")
            }
            host?.notifyCapabilitiesChanged()
        }
    }

    func restoreLoadedModel(allowDownloads: Bool = true, passively: Bool = false, expectedGeneration: UUID? = nil) async {
        let generation = expectedGeneration ?? activationID
        guard !Task.isCancelled, generation == activationID else { return }
        if passively {
            guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
        }
        guard let savedId = host?.userDefault(forKey: "loadedModel") as? String,
              let modelDef = Self.availableModels.first(where: { $0.id == savedId }) else {
            return
        }
        guard allowDownloads || hasDownloadedModel(modelDef) else { return }
        try? await loadModel(modelDef, passively: passively, expectedGeneration: generation)
    }

    /// The downloaded model the host loads on demand, see `HostServices.modelIdLoadedOnDemand`.
    fileprivate var modelIdLoadedOnDemand: String? {
        guard let modelId = host?.modelIdLoadedOnDemand,
              let modelDef = Self.availableModels.first(where: { $0.id == modelId }),
              hasDownloadedModel(modelDef) else { return nil }
        return modelId
    }

    private var modelsDirectory: URL? {
        host?.pluginDataDirectory.appendingPathComponent("models")
    }

    private func hasDownloadedModel(_ modelDef: GigaAMModelDef) -> Bool {
        guard let modelsDirectory else { return false }
        return usableModelDirectory(for: modelDef, modelsDirectory: modelsDirectory) != nil
    }

    private func usableModelDirectory(for modelDef: GigaAMModelDef, modelsDirectory: URL) -> URL? {
        let store = PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory)
        if let revision = modelDef.revision {
            // Pinned downloads have a snapshot directory, but no branch ref in the cache.
            guard let repoID = Repo.ID(rawValue: modelDef.repoId),
                  let snapshot = try? HubCache(cacheDirectory: modelsDirectory).snapshotPath(
                    repo: repoID, kind: .model, commitHash: revision
                  ), store.isUsableModelDirectory(snapshot, requirements: modelDef.requirements) else { return nil }
            return snapshot
        }
        return store.snapshotDirectory(for: modelDef.repoId, requirements: modelDef.requirements)
    }

    private func removeIncompleteModelIfNeeded(_ modelDef: GigaAMModelDef, modelsDirectory: URL) {
        let store = PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory)
        guard usableModelDirectory(for: modelDef, modelsDirectory: modelsDirectory) == nil,
              store.hasCachedModelFiles(for: modelDef.repoId, legacyDirectories: []) else {
            return
        }
        try? store.deleteModelFiles(for: modelDef.repoId, legacyDirectories: [])
    }

    private func deleteModelFiles(_ modelDef: GigaAMModelDef) throws {
        guard let modelsDirectory else { return }
        try PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory)
            .deleteModelFiles(for: modelDef.repoId, legacyDirectories: [])
    }

    // MARK: - Settings View

    var currentSettingsActivity: PluginSettingsActivity? {
        switch modelState {
        case .notLoaded, .ready:
            return nil
        case .loading:
            return PluginSettingsActivity(message: String(localized: "Preparing model", bundle: gigaAMPluginBundle))
        case .error(let message):
            return PluginSettingsActivity(message: message, isError: true)
        }
    }

    @MainActor
    var settingsView: AnyView? {
        AnyView(GigaAMSettingsView(plugin: self))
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

    static let availableModels: [GigaAMModelDef] = [
        GigaAMModelDef(
            id: "gigaam-v3-e2e-rnnt",
            displayName: "GigaAM v3 (Russian, with punctuation)",
            repoId: "istupakov/gigaam-v3-onnx",
            files: .v3,
            sizeMegabytes: 230,
            minimumRAMGigabytes: 2
        ),
        GigaAMModelDef(
            id: "gigaam-v4-rnnt",
            displayName: "GigaAM v4 (Russian and English, with punctuation)",
            repoId: "TypeWhisper/gigaam-v4-onnx",
            revision: "9ae7c36c908bf7386913b447f6d9d6d2e856d3f8",
            files: .v4,
            sizeMegabytes: 255,
            minimumRAMGigabytes: 2
        ),
        GigaAMModelDef(
            id: "gigaam-multilingual-v2-rnnt",
            displayName: "GigaAM Multilingual v2 (21 languages, with punctuation)",
            repoId: "TypeWhisper/gigaam-multilingual-v2-onnx",
            revision: "6d6976b2e2cd53290f822501b3d68ebcdf5c9bb6",
            files: .multilingualV2,
            sizeMegabytes: 805,
            minimumRAMGigabytes: 4
        ),
    ]
}

let gigaAMPluginBundle: Bundle = {
#if SWIFT_PACKAGE
    Bundle.module
#else
    Bundle(for: GigaAMPlugin.self)
#endif
}()

/// Collects chunk transcripts for progress updates while a long recording is transcribed.
final class GigaAMTranscriptProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String] = []

    func append(_ text: String) -> String {
        lock.withLock {
            if !text.isEmpty { parts.append(text) }
            return parts.joined(separator: " ")
        }
    }

    /// GigaAM capitalizes the first word of every chunk. When the previous chunk ended without
    /// closing a sentence, the cut fell mid-sentence, so that word is lowercased. A proper noun
    /// right after such a cut loses its capital, which is rarer than an ordinary word there.
    func continuing(_ text: String) -> String {
        let previous = lock.withLock { parts.last }
        guard let last = previous?.last, !".!?…".contains(last),
              let first = text.first, first.isUppercase,
              let second = text.dropFirst().first, second.isLowercase else { return text }
        return first.lowercased() + text.dropFirst()
    }
}

// MARK: - Model Types

struct GigaAMModelDef: Identifiable {
    let id: String
    let displayName: String
    let repoId: String
    var revision: String? = nil
    let files: GigaAMModelFiles
    let sizeMegabytes: Int
    let minimumRAMGigabytes: Int

    var localizedDisplayName: String {
        gigaAMPluginBundle.localizedString(forKey: displayName, value: nil, table: nil)
    }

    var sizeDescription: String {
        String(localized: "~\(sizeMegabytes) MB", bundle: gigaAMPluginBundle)
    }

    var requirements: PluginHuggingFaceModelStore.Requirements {
        .init(requiredFiles: Set(files.all), weightFileExtensions: ["onnx"])
    }
}

enum GigaAMProcessingMode: String, Sendable {
    case cpu, neuralEngine
}

enum GigaAMProcessingStatus: Sendable {
    case unsupported, otherModel, cpu, unloaded, missingAssets, preparing, ready, fallback

    var mode: GigaAMProcessingMode? {
        switch self {
        case .unsupported, .otherModel: nil
        case .cpu: .cpu
        case .unloaded, .missingAssets, .preparing, .ready, .fallback: .neuralEngine
        }
    }
}

enum GigaAMModelState: Equatable {
    case notLoaded
    case loading
    case ready(String)
    case error(String)
}

// MARK: - Settings View

private struct GigaAMSettingsView: View {
    let plugin: GigaAMPlugin
    private let bundle = gigaAMPluginBundle
    @State private var modelState: GigaAMModelState = .notLoaded
    @State private var isPolling = false
    @State private var onDemandModelId: String?
    @State private var keepModelLoaded = false
    @State private var processingStatus: GigaAMProcessingStatus
    @State private var accelerationState = GigaAMAccelerationState.hidden
    @State private var hfTokenInput = ""
    @State private var showHfToken = false
    @State private var isValidatingToken = false
    @State private var tokenValidationResult: Bool?

    private let pollTimer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    init(plugin: GigaAMPlugin) {
        self.plugin = plugin
        _processingStatus = State(initialValue: plugin.processingStatus)
    }

    private var trimmedHfTokenInput: String {
        hfTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var storedHfToken: String {
        plugin._hfToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("GigaAM", bundle: bundle)
                .font(.headline)

            Text(
                "GigaAM by Sber transcribes locally with punctuation and capitalization. Choose v3 for Russian, v4 for Russian and English, or Multilingual v2 for 21 languages.",
                bundle: bundle
            )
            .font(.callout)
            .foregroundStyle(.secondary)

            Divider()

            tokenSection

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Model", bundle: bundle)
                    .font(.subheadline)
                    .fontWeight(.medium)

                ForEach(GigaAMPlugin.availableModels) { modelDef in
                    modelRow(modelDef)
                }
            }

            processingSection

            if plugin.supportsModelRetention {
                retentionSection
            }

            previewHelp

            if case .error(let message) = modelState {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(Text("Error", bundle: bundle))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .onAppear {
            modelState = plugin.modelState
            keepModelLoaded = plugin.keepModelLoaded
            processingStatus = plugin.processingStatus
            accelerationState = plugin.accelerationState
            onDemandModelId = plugin.modelIdLoadedOnDemand
            if let token = plugin._hfToken, !token.isEmpty {
                hfTokenInput = token
            }
        }
        .task {
            if case .notLoaded = plugin.modelState, plugin.shouldRestoreLoadedModelsPassively {
                isPolling = true
                await plugin.restoreLoadedModel(allowDownloads: false, passively: true)
                isPolling = false
                modelState = plugin.modelState
            }
        }
        .onReceive(pollTimer) { _ in
            processingStatus = plugin.processingStatus
            accelerationState = plugin.accelerationState
            onDemandModelId = plugin.modelIdLoadedOnDemand
            guard isPolling else {
                modelState = plugin.modelState
                return
            }
            let pluginState = plugin.modelState
            if pluginState != .notLoaded {
                modelState = pluginState
            }
            if case .ready = pluginState { isPolling = false }
            else if case .error = pluginState { isPolling = false }
        }
        .onChange(of: hfTokenInput) { _, newValue in
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines) != storedHfToken {
                tokenValidationResult = nil
            }
        }
    }

    private var retentionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(selection: Binding(
                get: { keepModelLoaded },
                set: { value in
                    plugin.keepModelLoaded = value
                    keepModelLoaded = plugin.keepModelLoaded
                    onDemandModelId = plugin.modelIdLoadedOnDemand
                }
            )) {
                Text("Follow TypeWhisper", bundle: bundle).tag(false)
                Text("Never unload GigaAM", bundle: bundle).tag(true)
            } label: {
                Text("Model auto-unload", bundle: bundle)
            }

            Text("“Follow TypeWhisper” uses the app’s auto-unload setting (10 minutes of inactivity by default). “Never unload GigaAM” keeps the selected model in memory between recordings.", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if accelerationState == .installed, processingStatus.mode == .neuralEngine {
                Text("For Neural Engine, we recommend “Never unload GigaAM”. This avoids preparing Core ML again after a pause but uses more memory while idle.", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var previewHelp: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Preview and live insertion", bundle: bundle)
                .font(.subheadline)
                .fontWeight(.medium)

            VStack(alignment: .leading, spacing: 6) {
                Text("GigaAM does not support streaming recognition. When selected as the preview engine in TypeWhisper, it reprocesses up to the last 10 seconds of audio about every 3 seconds. The preview may change. The selected dictation engine produces the final transcript after recording.", bundle: bundle)
                Text("Hide the draft in Appearance → Indicator → Show live transcript preview. If you do not see the preview setting, choose an indicator style that shows text.", bundle: bundle)
#if !APPSTORE
                Text("To insert only the final transcript, turn off Advanced → Recording → Show live transcript in the active text field in TypeWhisper. The indicator preview is independent and can stay enabled.", bundle: bundle)
#endif
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var processingSection: some View {
        switch accelerationState {
        case .hidden:
            EmptyView()
        case .checking:
            ProgressView {
                Text("Checking Core ML files…", bundle: bundle)
            }
            .controlSize(.small)
        case .installed:
            processingPicker
        case .downloading(let fraction):
            HStack {
                ProgressView(value: fraction) {
                    Text("Downloading Core ML acceleration…", bundle: bundle)
                }
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                Button(String(localized: "Cancel", bundle: bundle)) {
                    plugin.cancelAccelerationDownload()
                    accelerationState = plugin.accelerationState
                }
            }
            .controlSize(.small)
        case .available, .failed:
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    plugin.startAccelerationDownload()
                    accelerationState = plugin.accelerationState
                } label: {
                    if case .failed = accelerationState {
                        Text("Retry", bundle: bundle)
                    } else {
                        Text("Download Core ML acceleration", bundle: bundle)
                    }
                }
                .accessibilityIdentifier("gigaam.downloadAcceleration")
                .controlSize(.small)
                if case .failed(let reason) = accelerationState {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Optional download from Hugging Face (484 MB). GigaAM v4 can use the CPU without it.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var processingPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let mode = processingStatus.mode {
                Picker(selection: Binding(
                    get: { mode },
                    set: { value in
                        plugin.processingMode = value
                        processingStatus = plugin.processingStatus
                    }
                )) {
                    Text(verbatim: "CPU").tag(GigaAMProcessingMode.cpu)
                    Text(verbatim: "Neural Engine").tag(GigaAMProcessingMode.neuralEngine)
                } label: {
                    Text("Speech recognition", bundle: bundle)
                }
                .pickerStyle(.segmented)
            }
            processingExplanation
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var processingExplanation: some View {
        switch processingStatus {
        case .unsupported, .otherModel, .missingAssets:
            EmptyView()
        case .cpu:
            Text("Uses only the CPU (ONNX). No Core ML warm-up is needed.", bundle: bundle)
        case .unloaded:
            Text("Core ML prepares when GigaAM v4 loads. Until then, recognition uses the CPU.", bundle: bundle)
        case .preparing:
            Text("Preparing Core ML. Recognition uses the CPU until it is ready.", bundle: bundle)
        case .ready:
            Text("Core ML is ready. It can use the Neural Engine for the encoder. Other steps use the CPU.", bundle: bundle)
        case .fallback:
            Text("Core ML failed. Using the CPU. Switch to CPU and back to retry.", bundle: bundle)
        }
    }

    private var tokenSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("HuggingFace Token", bundle: bundle)
                .font(.subheadline)
                .fontWeight(.medium)

            Text("Optional. Increases download rate limits. Free at huggingface.co/settings/tokens", bundle: bundle)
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

                if !storedHfToken.isEmpty {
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
    }

    @ViewBuilder
    private func modelRow(_ modelDef: GigaAMModelDef) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(modelDef.localizedDisplayName)
                    .font(.body)
                Text("\(modelDef.sizeDescription) · RAM: \(modelDef.minimumRAMGigabytes) GB+", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if case .loading = modelState {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Loading \(modelDef.localizedDisplayName)", bundle: bundle))
            } else if case .ready(let loadedId) = modelState, loadedId == modelDef.id {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel(Text("Loaded", bundle: bundle))
                    Button(String(localized: "Unload", bundle: bundle)) {
                        // Keep the offline model restorable. File removal has its own confirmation in the host.
                        plugin.triggerAutoUnload()
                        modelState = plugin.modelState
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Unload \(modelDef.localizedDisplayName)", bundle: bundle))
                }
            } else if modelDef.id == onDemandModelId, modelState == .notLoaded {
                PluginModelLoadsOnDemandStatus(bundle: bundle)
            } else {
                Button(String(localized: "Download & Load", bundle: bundle)) {
                    modelState = .loading
                    isPolling = true
                    Task {
                        try? await plugin.loadModel(modelDef)
                        isPolling = false
                        modelState = plugin.modelState
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(modelState == .loading)
                .accessibilityLabel(Text("Download and load \(modelDef.localizedDisplayName)", bundle: bundle))
            }
        }
        .padding(.vertical, 4)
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
