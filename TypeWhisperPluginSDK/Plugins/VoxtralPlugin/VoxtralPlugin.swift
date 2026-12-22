import Combine
import Foundation
import SwiftUI
import HuggingFace
import MLX
import MLXAudioCore
import MLXAudioSTT
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

// MARK: - Plugin Entry Point

@objc(VoxtralPlugin)
final class VoxtralPlugin: NSObject, TranscriptionEnginePlugin, TranscriptionModelCatalogProviding, PluginCustomModelImporting, DictionaryTermsCapabilityProviding, PluginSettingsActivityReporting, PluginDownloadedModelManaging, PassiveModelRestoreProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.voxtral"
    static let pluginName = "Voxtral"

    fileprivate var host: HostServices?
    fileprivate var _selectedModelId: String?
    fileprivate var model: VoxtralRealtimeModel?
    fileprivate var loadedModelId: String?
    private let activationLock = NSRecursiveLock()
    private var _activationID = UUID()
    private var activationID: UUID {
        get { activationLock.withLock { _activationID } }
        set { activationLock.withLock { _activationID = newValue } }
    }
    @MainActor private var isImportingModel = false
    fileprivate var _hfToken: String?

    fileprivate var modelState: VoxtralModelState = .notLoaded

    private static let defaultParams = STTGenerateParameters(
        maxTokens: 4096,
        temperature: 0.0,
        language: "en",
        chunkDuration: 1200.0,
        minChunkDuration: 1.0
    )

    private static let fallbackParams = STTGenerateParameters(
        maxTokens: 2048,
        temperature: 0.0,
        language: "en",
        chunkDuration: 600.0,
        minChunkDuration: 1.0
    )

    private static let modelRequirements = PluginHuggingFaceModelStore.Requirements(
        requiredFiles: ["config.json", "tekken.json"],
        weightFileExtensions: ["safetensors"]
    )
    private static let modelDownloadPatterns = ["*.safetensors", "*.json", "*.txt", "*.wav"]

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
            self.host = host
            if let store = customModelStore {
                Task.detached(priority: .utility) { try? store.recoverAbandonedImports() }
            }
            _selectedModelId = host.userDefault(forKey: "selectedModel") as? String
                ?? allModelDefinitions.first?.id
            _hfToken = PluginHuggingFaceTokenHelper.loadToken(from: host)
            cleanupRedundantModelCopies()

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
            activationID = UUID()
            model = nil
            loadedModelId = nil
            modelState = .notLoaded
            host = nil
        }
    }

    // Imported files are owned by this plugin, separate from the built-in model cache.
    fileprivate var customModelStore: PluginCustomModelStore? {
        host.map { PluginCustomModelStore(directory: $0.pluginDataDirectory.appendingPathComponent("custom-models")) }
    }

    fileprivate var allModelDefinitions: [VoxtralModelDef] {
        Self.availableModels + (customModelStore?.models() ?? []).map(Self.importedDefinition)
    }

    private static func importedDefinition(_ model: PluginCustomModelStore.Model) -> VoxtralModelDef {
        VoxtralModelDef(id: model.id, displayName: model.displayName, repoId: model.id,
            sizeDescription: model.sizeDescription, ramRequirement: "—")
    }

    var supportedImportModelTypes: Set<String> { ["voxtral_realtime"] }

    @MainActor
    func importModel(_ candidate: PluginModelImportCandidate, token: String?) async throws -> PluginModelInfo {
        guard !isImportingModel, modelState != .loading else { throw PluginModelImportError.busy }
        guard let store = customModelStore else { throw PluginTranscriptionError.notConfigured }
        if case .huggingFace = candidate.source { try host?.requireModelDownloadAllowed() }
        isImportingModel = true
        let previousState = modelState
        let previousLoadedModelID = loadedModelId
        let previousSelectedModelID = _selectedModelId
        let previousPersistedLoadedID = host?.userDefault(forKey: "loadedModel") as? String
        let previousPersistedSelectedID = host?.userDefault(forKey: "selectedModel") as? String
        let generation = activationID
        modelState = .loading
        defer { isImportingModel = false }
        var importedID: String?
        do {
            let imported = try await store.add(candidate, supportedTypes: supportedImportModelTypes,
                requirements: Self.modelRequirements, token: token ?? _hfToken,
                validation: { [self] imported in
                    try await validateImportedModel(imported, generation: generation)
                })
            importedID = imported.id
            host?.notifyCapabilitiesChanged()
            try Task.checkCancellation()
            guard generation == activationID, host != nil else { throw CancellationError() }
            return PluginModelInfo(id: imported.id, displayName: imported.displayName,
                sizeDescription: imported.sizeDescription, downloaded: true, loaded: true)
        } catch {
            if let importedID { try? store.remove(importedID) }
            if generation == activationID {
                if loadedModelId != previousLoadedModelID {
                    // Validation released the old runtime or loaded a model
                    // whose files rolled back. Leave the engine unloaded.
                    model = nil
                    loadedModelId = nil
                    host?.setUserDefault(nil, forKey: "loadedModel")
                    modelState = .notLoaded
                } else {
                    host?.setUserDefault(previousPersistedLoadedID, forKey: "loadedModel")
                    modelState = previousState
                }
                _selectedModelId = previousSelectedModelID
                host?.setUserDefault(previousPersistedSelectedID, forKey: "selectedModel")
                host?.notifyCapabilitiesChanged()
            }
            throw error
        }
    }

    @MainActor
    private func validateImportedModel(_ imported: PluginCustomModelStore.Model, generation: UUID) async throws {
        try Task.checkCancellation()
        guard generation == activationID, host != nil else { throw CancellationError() }
        try await loadModel(Self.importedDefinition(imported), notifyHost: false, expectedGeneration: generation)
        guard generation == activationID, host != nil else { throw CancellationError() }
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "voxtral" }
    var providerDisplayName: String { "Voxtral (MLX)" }

    var isConfigured: Bool {
        model != nil && loadedModelId != nil
    }

    var shouldRestoreLoadedModelsPassively: Bool {
        host?.shouldRestoreLoadedModelsPassively ?? true
    }

    var transcriptionModels: [PluginModelInfo] {
        guard let loadedModelId else { return [] }
        return allModelDefinitions
            .filter { $0.id == loadedModelId }
            .map { PluginModelInfo(id: $0.id, displayName: $0.displayName) }
    }

    var availableModels: [PluginModelInfo] {
        allModelDefinitions.map { def in
            PluginModelInfo(
                id: def.id,
                displayName: def.displayName,
                sizeDescription: def.sizeDescription,
                downloaded: hasDownloadedModel(def),
                loaded: def.id == loadedModelId
            )
        }
    }

    var downloadedModels: [PluginModelInfo] {
        allModelDefinitions
            .filter { $0.id.hasPrefix("custom-") || hasDownloadedModel($0) }
            .map { def in
                PluginModelInfo(
                    id: def.id,
                    displayName: def.displayName,
                    sizeDescription: def.sizeDescription,
                    downloaded: true,
                    loaded: def.id == loadedModelId
                )
            }
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        try activationLock.withLock {
            guard modelState != .loading else { throw PluginModelImportError.busy }
            guard let modelDef = allModelDefinitions.first(where: { $0.id == modelId }) else { return }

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
        [
            "en", "fr", "es", "pt", "de", "nl", "it", "hi",
            "pl", "tr", "ru", "ar", "zh", "ja", "ko",
        ]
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
                  let definition = allModelDefinitions.first(where: { $0.id == modelId }),
                  hasDownloadedModel(definition) else { return }
            // Override cleanup restores selection synchronously. Advertise the
            // cached restore immediately so a generic request cannot replace it.
            modelState = .loading
            let generation = activationID
            genericModelLoadTask = Task {
                guard !Task.isCancelled, generation == activationID, host != nil else { return }
                try? await loadModel(definition, expectedGeneration: generation)
            }
        }
    }

    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var dictionaryTermsSupport: DictionaryTermsSupport { .unsupported }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await PluginLocalInferenceGate.shared.withLock { [self] in
            guard let model else {
                throw PluginTranscriptionError.notConfigured
            }

            let audioArray = MLXArray(audio.samples)
            let params = Self.makeParams(Self.defaultParams, language: language ?? "en")

            let output = model.generate(audio: audioArray, generationParameters: params)
            let text = Self.normalizeTranscript(output.text)

            return PluginTranscriptionResult(text: text, detectedLanguage: language)
        }
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await PluginLocalInferenceGate.shared.withLock { [self] in
            guard let model else {
                throw PluginTranscriptionError.notConfigured
            }

            let audioArray = MLXArray(audio.samples)
            let params = Self.makeParams(Self.defaultParams, language: language ?? "en")

            var accumulated = ""
            let stream = model.generateStream(audio: audioArray, generationParameters: params)

            generationLoop: for try await generation in stream {
                switch generation {
                case .token(let token):
                    accumulated += token
                    let shouldContinue = onProgress(Self.normalizeTranscript(accumulated))
                    if !shouldContinue { break generationLoop }
                case .info:
                    break
                case .result(let output):
                    accumulated = output.text
                }
            }

            let text = Self.normalizeTranscript(accumulated)
            return PluginTranscriptionResult(text: text, detectedLanguage: language)
        }
    }

    // MARK: - Model Management

    fileprivate func loadModel(_ modelDef: VoxtralModelDef, passively: Bool = false,
                               notifyHost: Bool = true, expectedGeneration: UUID? = nil) async throws {
        let generation = expectedGeneration ?? activationID
        try await modelLoadGate.withLock { [self] in
            try Task.checkCancellation()
            guard generation == activationID, host != nil else { throw CancellationError() }
            if passively {
                guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
            }
            guard !(isConfigured && loadedModelId == modelDef.id) else { return }
            try await performModelLoad(modelDef, allowDownloads: !passively, notifyHost: notifyHost, generation: generation)
        }
    }

    private func performModelLoad(_ modelDef: VoxtralModelDef, allowDownloads: Bool,
                                  notifyHost: Bool, generation: UUID) async throws {
        try activationLock.withLock {
            try Task.checkCancellation()
            guard generation == activationID, host != nil else { throw CancellationError() }
            modelState = .loading
        }
        do {
            let modelsDir = host?.pluginDataDirectory.appendingPathComponent("models")
                ?? FileManager.default.temporaryDirectory
            try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)

            let modelDirectory: URL
            if let existing = usableModelDirectory(for: modelDef, modelsDirectory: modelsDir) {
                modelDirectory = existing
            } else {
                guard allowDownloads else {
                    modelState = .notLoaded
                    return
                }
                guard !modelDef.id.hasPrefix("custom-") else {
                    throw PluginModelImportError.invalidModel("Imported files are missing. Remove and import the model again.")
                }
                // Refuse before the size lookup, and keep any partial cache untouched.
                try host?.requireModelDownloadAllowed()
                removeIncompleteModelIfNeeded(modelDef, modelsDirectory: modelsDir)
                guard let repoID = Repo.ID(rawValue: modelDef.repoId) else {
                    throw NSError(
                        domain: "VoxtralPlugin", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Invalid repository ID: \(modelDef.repoId)"]
                    )
                }
                let spaceReservation = try await PluginDownloadDiskSpace.reserveHuggingFaceDownload(
                    repositoryID: modelDef.repoId,
                    matching: Self.modelDownloadPatterns,
                    token: _hfToken,
                    destination: modelsDir,
                    trackedDirectory: PluginHuggingFaceModelStore(modelsDirectory: modelsDir)
                        .repositoryCacheDirectory(for: modelDef.repoId),
                    // HubClient downloads through URLSession's temporary directory.
                    stagingDirectory: FileManager.default.temporaryDirectory,
                    modelName: modelDef.displayName
                )
                defer { spaceReservation?.release() }
                let client = HubClient(
                    host: HubClient.defaultHost,
                    bearerToken: PluginHuggingFaceTokenHelper.normalizedToken(_hfToken),
                    cache: HubCache(cacheDirectory: modelsDir)
                )
                do {
                    modelDirectory = try await client.downloadSnapshot(
                        of: repoID,
                        matching: Self.modelDownloadPatterns
                    )
                    guard PluginHuggingFaceModelStore(modelsDirectory: modelsDir).isUsableModelDirectory(
                        modelDirectory,
                        requirements: Self.modelRequirements
                    ) else {
                        throw NSError(
                            domain: "VoxtralPlugin", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Downloaded model is incomplete: \(modelDef.repoId)"]
                        )
                    }
                } catch {
                    removeIncompleteModelIfNeeded(modelDef, modelsDirectory: modelsDir)
                    throw error
                }
            }

            // Release the previous runtime before constructing its replacement.
            // Keep its files and selection so a failed import can be retried.
            try activationLock.withLock {
                try Task.checkCancellation()
                guard generation == activationID, host != nil else { throw CancellationError() }
                model = nil
                loadedModelId = nil
            }
            try await PluginLocalInferenceGate.shared.withLock {
                try Task.checkCancellation()
                Stream.gpu.synchronize()
                Memory.clearCache()
            }
            try Task.checkCancellation()
            guard generation == activationID, host != nil else { throw CancellationError() }
            let loaded = try VoxtralRealtimeModel.fromDirectory(modelDirectory)

            try activationLock.withLock {
                try Task.checkCancellation()
                guard generation == activationID, host != nil else { throw CancellationError() }
                model = loaded
                loadedModelId = modelDef.id
                _selectedModelId = modelDef.id
                host?.setUserDefault(modelDef.id, forKey: "selectedModel")
                host?.setUserDefault(modelDef.id, forKey: "loadedModel")
                modelState = .ready(modelDef.id)
                if notifyHost { host?.notifyCapabilitiesChanged() }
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
                  let modelDef = allModelDefinitions.first(where: { $0.id == modelId }) else {
                return
            }
            if loadedModelId != nil, loadedModelId != modelId {
                unloadModel(clearPersistence: true)
            }
            if loadedModelId == nil,
               host?.userDefault(forKey: "loadedModel") as? String != modelId {
                host?.setUserDefault(nil, forKey: "loadedModel")
            }
            _selectedModelId = modelId
            host?.setUserDefault(modelId, forKey: "selectedModel")
            // Supersede the previous request synchronously, before either task runs.
            genericModelLoadTask?.cancel()
            genericModelLoadTask = nil
            explicitModelLoadTask?.cancel()
            activationID = UUID()
            if isConfigured, loadedModelId == modelId {
                // Superseding an import can keep this already-loaded runtime.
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

    func unloadModel(clearPersistence: Bool = true) {
        activationLock.withLock {
            // Reject pending imports and loads before they can repopulate an unloaded engine.
            activationID = UUID()
            genericModelLoadTask?.cancel()
            genericModelLoadTask = nil
            explicitModelLoadTask?.cancel()
            explicitModelLoadTask = nil
            model = nil
            loadedModelId = nil
            modelState = .notLoaded
            if clearPersistence {
                host?.setUserDefault(nil, forKey: "loadedModel")
            }
            host?.notifyCapabilitiesChanged()
        }
    }

    fileprivate func deleteModelFiles(_ modelDef: VoxtralModelDef) throws {
        if modelDef.id.hasPrefix("custom-") {
            try customModelStore?.remove(modelDef.id)
            return
        }
        guard let modelsDir = host?.pluginDataDirectory.appendingPathComponent("models") else { return }
        try PluginHuggingFaceModelStore(modelsDirectory: modelsDir).deleteModelFiles(
            for: modelDef.repoId,
            legacyDirectories: [legacyModelDirectory(for: modelDef, modelsDirectory: modelsDir)],
            additionalCacheRoots: [historicalCacheRoot(modelsDirectory: modelsDir)]
        )
    }

    func restoreLoadedModel(allowDownloads: Bool = true, passively: Bool = false, expectedGeneration: UUID? = nil) async {
        let generation = expectedGeneration ?? activationID
        guard !Task.isCancelled, generation == activationID else { return }
        if passively {
            guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
        }
        guard let savedId = host?.userDefault(forKey: "loadedModel") as? String,
              let modelDef = allModelDefinitions.first(where: { $0.id == savedId }) else {
            return
        }
        guard allowDownloads || hasDownloadedModel(modelDef) else { return }
        try? await loadModel(modelDef, passively: passively, expectedGeneration: generation)
    }

    /// The downloaded model the host loads on demand, see `HostServices.modelIdLoadedOnDemand`.
    fileprivate var modelIdLoadedOnDemand: String? {
        guard let modelId = host?.modelIdLoadedOnDemand,
              let modelDef = allModelDefinitions.first(where: { $0.id == modelId }),
              hasDownloadedModel(modelDef) else { return nil }
        return modelId
    }

    private func hasDownloadedModel(_ modelDef: VoxtralModelDef) -> Bool {
        guard let modelsDir = host?.pluginDataDirectory.appendingPathComponent("models") else { return false }
        return usableModelDirectory(for: modelDef, modelsDirectory: modelsDir) != nil
    }

    private func usableModelDirectory(for modelDef: VoxtralModelDef, modelsDirectory: URL) -> URL? {
        if modelDef.id.hasPrefix("custom-") {
            guard let directory = customModelStore?.modelDirectory(for: modelDef.id),
                  PluginHuggingFaceModelStore(modelsDirectory: directory).isUsableModelDirectory(
                    directory, requirements: Self.modelRequirements) else { return nil }
            return directory
        }
        let store = PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory)
        if let current = store.usableModelDirectory(
            for: modelDef.repoId,
            legacyDirectories: [legacyModelDirectory(for: modelDef, modelsDirectory: modelsDirectory)],
            requirements: Self.modelRequirements
        ) {
            return current
        }
        return store.snapshotDirectory(
            for: modelDef.repoId,
            cacheRoot: historicalCacheRoot(modelsDirectory: modelsDirectory),
            requirements: Self.modelRequirements
        )
    }

    private func legacyModelDirectory(for modelDef: VoxtralModelDef, modelsDirectory: URL) -> URL {
        modelsDirectory
            .appendingPathComponent("mlx-audio")
            .appendingPathComponent(modelDef.repoId.replacingOccurrences(of: "/", with: "_"))
    }

    private func historicalCacheRoot(modelsDirectory: URL) -> URL {
        modelsDirectory
            .appendingPathComponent("huggingface", isDirectory: true)
            .appendingPathComponent("hub", isDirectory: true)
    }

    private func removeIncompleteModelIfNeeded(_ modelDef: VoxtralModelDef, modelsDirectory: URL) {
        let store = PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory)
        let legacyDirectories = [legacyModelDirectory(for: modelDef, modelsDirectory: modelsDirectory)]
        let additionalCacheRoots = [historicalCacheRoot(modelsDirectory: modelsDirectory)]
        guard usableModelDirectory(for: modelDef, modelsDirectory: modelsDirectory) == nil,
              store.hasCachedModelFiles(
                for: modelDef.repoId,
                legacyDirectories: legacyDirectories,
                additionalCacheRoots: additionalCacheRoots
              ) else {
            return
        }
        try? store.deleteModelFiles(
            for: modelDef.repoId,
            legacyDirectories: legacyDirectories,
            additionalCacheRoots: additionalCacheRoots
        )
    }

    private func cleanupRedundantModelCopies() {
        guard let modelsDirectory = host?.pluginDataDirectory.appendingPathComponent("models") else { return }
        let store = PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory)
        for modelDef in Self.availableModels {
            _ = try? store.removeRedundantLegacyDirectories(
                for: modelDef.repoId,
                legacyDirectories: [legacyModelDirectory(for: modelDef, modelsDirectory: modelsDirectory)],
                requirements: Self.modelRequirements
            )
        }
    }

    // MARK: - Settings View

    var currentSettingsActivity: PluginSettingsActivity? {
        switch modelState {
        case .notLoaded, .ready:
            return nil
        case .loading:
            return PluginSettingsActivity(message: String(localized: "Preparing model", bundle: Bundle(for: Self.self)))
        case .error(let message):
            return PluginSettingsActivity(message: message, isError: true)
        }
    }

    var settingsView: AnyView? {
        AnyView(VoxtralSettingsView(plugin: self))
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

    static let availableModels: [VoxtralModelDef] = [
        VoxtralModelDef(
            id: "voxtral-mini-4b-2602-4bit",
            displayName: "Mini 4B (4-bit)",
            repoId: "mlx-community/Voxtral-Mini-4B-Realtime-2602-4bit",
            sizeDescription: String(localized: "~2.5 GB", bundle: Bundle(for: VoxtralPlugin.self)),
            ramRequirement: String(localized: "8 GB+", bundle: Bundle(for: VoxtralPlugin.self))
        ),
        VoxtralModelDef(
            id: "voxtral-mini-4b-2602-fp16",
            displayName: "Mini 4B (fp16)",
            repoId: "mlx-community/Voxtral-Mini-4B-Realtime-2602-fp16",
            sizeDescription: String(localized: "~8 GB", bundle: Bundle(for: VoxtralPlugin.self)),
            ramRequirement: String(localized: "16 GB+", bundle: Bundle(for: VoxtralPlugin.self))
        ),
    ]

    // MARK: - Helpers

    private static func makeParams(_ base: STTGenerateParameters, language: String) -> STTGenerateParameters {
        STTGenerateParameters(
            maxTokens: base.maxTokens,
            temperature: base.temperature,
            language: language,
            chunkDuration: base.chunkDuration,
            minChunkDuration: base.minChunkDuration
        )
    }

    fileprivate static func normalizeTranscript(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Model Types

struct VoxtralModelDef: Identifiable {
    let id: String
    let displayName: String
    let repoId: String
    let sizeDescription: String
    let ramRequirement: String
}

enum VoxtralModelState: Equatable {
    case notLoaded
    case loading
    case ready(String)
    case error(String)

    static func == (lhs: VoxtralModelState, rhs: VoxtralModelState) -> Bool {
        switch (lhs, rhs) {
        case (.notLoaded, .notLoaded): true
        case (.loading, .loading): true
        case let (.ready(a), .ready(b)): a == b
        case let (.error(a), .error(b)): a == b
        default: false
        }
    }
}

// MARK: - Settings View

private struct VoxtralSettingsView: View {
    let plugin: VoxtralPlugin
    private let bundle = Bundle(for: VoxtralPlugin.self)
    @State private var modelState: VoxtralModelState = .notLoaded
    @State private var selectedModelId: String = ""
    @State private var isPolling = false
    @State private var onDemandModelId: String?
    @State private var hfTokenInput = ""
    @State private var showHfToken = false
    @State private var isValidatingToken = false
    @State private var tokenValidationResult: Bool?

    private let pollTimer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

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
        VStack(alignment: .leading, spacing: 16) {
            Text("Voxtral (MLX)")
                .font(.headline)

            Text("Local speech-to-text by Mistral, powered by MLX on Apple Silicon. 15 languages, no API key required.", bundle: bundle)
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()

            // HuggingFace Token
            VStack(alignment: .leading, spacing: 8) {
                Text("HuggingFace Token", bundle: bundle)
                    .font(.subheadline)
                    .fontWeight(.medium)

                Text("Optional. Increases download rate limits. Free at [huggingface.co/settings/tokens](https://app.typewhisper.com/go/api-key/voxtral)", bundle: bundle)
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
                    Text("Model", bundle: bundle)
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Spacer()
                    PluginModelImportButton(importer: plugin, bundle: bundle)
                        .disabled(modelState == .loading)
                }

                ForEach(plugin.allModelDefinitions) { modelDef in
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
                }
            }
        }
        .padding()
        .onAppear {
            modelState = plugin.modelState
            selectedModelId = plugin.selectedModelId ?? plugin.allModelDefinitions.first?.id ?? ""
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
            onDemandModelId = plugin.modelIdLoadedOnDemand
            guard isPolling else {
                modelState = plugin.modelState
                selectedModelId = plugin.selectedModelId ?? selectedModelId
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
            let trimmedValue = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedValue != storedHfToken {
                tokenValidationResult = nil
            }
        }
    }

    @ViewBuilder
    private func modelRow(_ modelDef: VoxtralModelDef) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(modelDef.displayName)
                    .font(.body)
                Text("\(modelDef.sizeDescription) - RAM: \(modelDef.ramRequirement)", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if case .loading = modelState, selectedModelId == modelDef.id {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Loading \(modelDef.displayName)", bundle: bundle))
            } else if case .ready(let loadedId) = modelState, loadedId == modelDef.id {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel(Text("Loaded", bundle: bundle))
                    Button(String(localized: "Unload", bundle: bundle)) {
                        plugin.unloadModel()
                        if !modelDef.id.hasPrefix("custom-") {
                            try? plugin.deleteModelFiles(modelDef)
                        }
                        modelState = plugin.modelState
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Unload \(modelDef.displayName)", bundle: bundle))
                }
            } else if modelDef.id == onDemandModelId, modelState == .notLoaded {
                PluginModelLoadsOnDemandStatus(bundle: bundle)
            } else {
                Button(modelDef.id.hasPrefix("custom-") ? String(localized: "Load", bundle: bundle) : String(localized: "Download & Load", bundle: bundle)) {
                    selectedModelId = modelDef.id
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
                .accessibilityLabel(modelDef.id.hasPrefix("custom-") ? Text("Load \(modelDef.displayName)", bundle: bundle) : Text("Download and load \(modelDef.displayName)", bundle: bundle))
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
