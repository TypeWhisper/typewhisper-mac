import Foundation
import Combine
import SwiftUI
import MLX
import MLXLLM
import MLXLMCommon
import HuggingFace
import Hub
import Tokenizers
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK
import os

// Keep this policy plugin-local because the SDK network guard was added after TypeWhisper 1.6.0.
enum LocalLLMNetworkAccessPolicy {
    static func ensureAccessIsAllowed(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) throws {
        guard !arguments.contains("--store-screenshots") else {
            throw URLError(.notConnectedToInternet)
        }
    }
}

private struct LocalLLMDownloadProgressReport: Equatable {
    let completedUnitCount: Int64
    let totalUnitCount: Int64
    let isSnapshotComplete: Bool
}

private struct LocalLLMDownloadProgressAccumulator {
    private var snapshotCompletedUnitCount: Int64 = 0
    private var snapshotTotalUnitCount: Int64 = 0
    private var snapshotFraction: Double = 0
    private var isSnapshotComplete = false
    private var receivedBytesByTask: [Int: Int64] = [:]
    private var lastReport: LocalLLMDownloadProgressReport?

    mutating func observeSnapshot(
        completedUnitCount: Int64,
        totalUnitCount: Int64,
        fraction: Double
    ) -> LocalLLMDownloadProgressReport? {
        let normalizedFraction = fraction.isFinite
            ? max(0.0, min(fraction, 1.0))
            : 0.0
        snapshotCompletedUnitCount = max(snapshotCompletedUnitCount, max(completedUnitCount, 0))
        snapshotTotalUnitCount = max(snapshotTotalUnitCount, max(totalUnitCount, 0))
        snapshotFraction = max(snapshotFraction, normalizedFraction)
        if snapshotTotalUnitCount > 0,
           snapshotCompletedUnitCount >= snapshotTotalUnitCount || snapshotFraction >= 1.0 {
            isSnapshotComplete = true
        }
        return makeReport()
    }

    mutating func observeNetworkTasks(
        receivedBytes: [Int: Int64]
    ) -> LocalLLMDownloadProgressReport? {
        for (taskIdentifier, byteCount) in receivedBytes {
            receivedBytesByTask[taskIdentifier] = max(
                receivedBytesByTask[taskIdentifier] ?? 0,
                max(byteCount, 0)
            )
        }
        return makeReport()
    }

    private mutating func makeReport() -> LocalLLMDownloadProgressReport? {
        guard snapshotTotalUnitCount > 0 else { return nil }

        let fractionCompletedUnitCount = Int64(
            (Double(snapshotTotalUnitCount) * snapshotFraction).rounded(.down)
        )
        let receivedByteCount = receivedBytesByTask.values.reduce(Int64(0)) { partial, byteCount in
            partial.addingReportingOverflow(byteCount).overflow
                ? Int64.max
                : partial + byteCount
        }
        var completedUnitCount = max(
            snapshotCompletedUnitCount,
            max(fractionCompletedUnitCount, receivedByteCount)
        )

        if isSnapshotComplete {
            completedUnitCount = snapshotTotalUnitCount
        } else {
            completedUnitCount = min(completedUnitCount, max(snapshotTotalUnitCount - 1, 0))
        }

        let report = LocalLLMDownloadProgressReport(
            completedUnitCount: completedUnitCount,
            totalUnitCount: snapshotTotalUnitCount,
            isSnapshotComplete: isSnapshotComplete
        )
        guard report != lastReport else { return nil }
        lastReport = report
        return report
    }
}

private final class LocalLLMDownloadProgressSampler: @unchecked Sendable {
    private let session: URLSession
    private let progressHandler: @Sendable (Progress) -> Void
    private let state = OSAllocatedUnfairLock(initialState: LocalLLMDownloadProgressAccumulator())

    init(
        session: URLSession,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) {
        self.session = session
        self.progressHandler = progressHandler
    }

    func start() -> Task<Void, Never> {
        let session = session
        return Task { [weak self, session] in
            while !Task.isCancelled {
                let tasks = await session.allTasks
                self?.observeNetworkTasks(tasks)
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
            }
        }
    }

    func observeSnapshot(_ progress: Progress) {
        let report = state.withLock { accumulator in
            accumulator.observeSnapshot(
                completedUnitCount: progress.completedUnitCount,
                totalUnitCount: progress.totalUnitCount,
                fraction: progress.fractionCompleted
            )
        }
        emit(report)
    }

    private func observeNetworkTasks(_ tasks: [URLSessionTask]) {
        let receivedBytes = tasks.reduce(into: [Int: Int64]()) { result, task in
            guard Self.isModelFileTask(task) else { return }
            result[task.taskIdentifier] = max(task.countOfBytesReceived, 0)
        }
        let report = state.withLock { accumulator in
            accumulator.observeNetworkTasks(receivedBytes: receivedBytes)
        }
        emit(report)
    }

    private func emit(_ report: LocalLLMDownloadProgressReport?) {
        guard let report else { return }
        let progress = Progress(totalUnitCount: report.totalUnitCount)
        progress.completedUnitCount = report.completedUnitCount
        progressHandler(progress)
    }

    private static func isModelFileTask(_ task: URLSessionTask) -> Bool {
        let path = task.originalRequest?.url?.path
            ?? task.currentRequest?.url?.path
            ?? ""
        return path.contains("/resolve/")
    }
}

private struct LocalLLMHubDownloader: Downloader {
    let client: HubClient
    let session: URLSession

    func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest _: Bool,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws -> URL {
        guard let repoID = Repo.ID(rawValue: id) else {
            throw LocalLLMPlugin.DownloadError.invalidRepositoryID(id)
        }

        let progressSampler = LocalLLMDownloadProgressSampler(
            session: session,
            progressHandler: progressHandler
        )
        let samplingTask = progressSampler.start()
        defer { samplingTask.cancel() }

        return try await client.downloadSnapshot(
            of: repoID,
            revision: revision ?? "main",
            matching: patterns,
            progressHandler: { @MainActor progress in
                progressSampler.observeSnapshot(progress)
            }
        )
    }
}

private struct LocalLLMTokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        upstream.convertIdToToken(id)
    }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages,
                tools: tools,
                additionalContext: additionalContext
            )
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

private struct LocalLLMTokenizerLoader: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let tokenizer = try await AutoTokenizer.from(modelFolder: directory)
        return LocalLLMTokenizerBridge(upstream: tokenizer)
    }
}

// MARK: - Plugin Entry Point

@objc(LocalLLMPlugin)
final class LocalLLMPlugin: NSObject, ObservableObject, LLMProviderPlugin, LLMProviderIdentityProviding, LLMTemperatureControllableProvider, LLMProviderSetupStatusProviding, LLMModelSelectable, PluginSettingsActivityReporting, PluginDownloadedModelManaging, PluginRuntimeMemoryDiagnosticsReporting, @unchecked Sendable {
    static let pluginId = "com.typewhisper.local-llm-mlx"
    static let pluginName = "Local LLM (MLX)"
    /// Provider ID of the former Gemma 4 plugin, so stored workflows and prompt
    /// actions resolve here once that plugin is removed.
    static let legacyProviderId = "Gemma 4 (MLX)"
    static let defaultGenerationTemperature = 0.1
    static let experimentalModelWarning = "Experimental. You can try it at your own risk."
    static let promptMaxTokens = 2048
    private static let initialDownloadProgress = 0.0
    private static let downloadedModelLoadProgress = 0.8
    private static let loadedModelPreparationProgress = 0.9
    private static let minimumVisibleDownloadProgress = 0.01
    private static let minimumVisibleProgressAdvance = 0.001
    private static let modelRequirements = PluginHuggingFaceModelStore.Requirements(
        requiredFiles: ["config.json", "tokenizer.json"],
        weightFileExtensions: ["safetensors"]
    )

    private enum ModelLoadPhase: Equatable {
        case downloading
        case preparing
    }

    enum DownloadError: LocalizedError {
        case invalidRepositoryID(String)

        var errorDescription: String? {
            switch self {
            case .invalidRepositoryID(let id):
                return "Invalid Hugging Face repository ID: '\(id)'. Expected format 'namespace/name'."
            }
        }
    }

    fileprivate var host: HostServices?
    fileprivate var _selectedLLMModelId: String?
    fileprivate var modelContainer: ModelContainer?
    fileprivate var loadedModelId: String?
    fileprivate var _generationTemperature: Double = 0.1
    fileprivate var _llmTemperatureModeRaw: String = PluginLLMTemperatureMode.custom.rawValue
    fileprivate var _hfToken: String?
    private var modelLoadGeneration = 0
    private var downloadInactivityTimeoutDuration: Duration = .seconds(300)
    private var modelPreparationTimeoutDuration: Duration = .seconds(900)
    private let modelLoadClock = ContinuousClock()
    private var modelLoadPhase: ModelLoadPhase?
    private var lastModelLoadActivityInstant = ContinuousClock().now
    private var lastDownloadCompletedUnitCount: Int64 = 0
    private var lastObservedDownloadFraction = 0.0
    private var lastVisibleDownloadFraction = 0.0
    private var activeModelLoadTask: (generation: Int, task: Task<ModelContainer, Error>)?
    private var modelLoadTimeoutTask: Task<Void, Never>?
    private var restoreModelTask: Task<Void, Never>?
    /// MLX creates its Metal device lazily, so clearing the cache can be the
    /// first MLX call in this process. Set before this plugin first enters MLX
    /// and never reset: the runtime outlives deactivation.
    static let runtimeUsage = OSAllocatedUnfairLock(initialState: false)
    private(set) var runtimeCacheClearTask: Task<Void, Never>?

    private func modelsDirectory() -> URL {
        host?.pluginDataDirectory.appendingPathComponent("models")
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("local-llm-models")
    }

    private func localModelDirectory(for repoId: String) -> URL {
        modelsDirectory().appendingPathComponent(repoId, isDirectory: true)
    }

    private func modelStore() -> PluginHuggingFaceModelStore {
        PluginHuggingFaceModelStore(modelsDirectory: modelsDirectory())
    }
    @Published var downloadProgress: Double = 0

    @Published var modelState: LocalLLMModelState = .notLoaded

    /// Whether the current load error points at a broken model cache, so that
    /// deleting the cached files can help. Set together with every `.error` state.
    private(set) var loadErrorSuggestsCacheReset = false

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        let persistedSelection = host.userDefault(forKey: "selectedLLMModel") as? String
        let sanitizedSelection = Self.sanitizedSelectedModelId(persistedSelection)
        _selectedLLMModelId = sanitizedSelection
        if sanitizedSelection != persistedSelection {
            host.setUserDefault(sanitizedSelection, forKey: "selectedLLMModel")
        }
        cleanupRedundantModelCopies()

        let shouldAutoRestoreLoadedModel: Bool
        if host.shouldRestoreLoadedModelsPassively,
           let persistedLoadedModel = host.userDefault(forKey: "loadedModel") as? String {
            if Self.canRestoreLoadedModel(persistedLoadedModel),
               let modelDef = Self.modelDefinition(for: persistedLoadedModel) {
                shouldAutoRestoreLoadedModel = isModelDownloaded(modelDef)
            } else {
                host.setUserDefault(nil, forKey: "loadedModel")
                shouldAutoRestoreLoadedModel = false
            }
        } else {
            shouldAutoRestoreLoadedModel = false
        }

        _generationTemperature = host.userDefault(forKey: "generationTemperature") as? Double
            ?? Self.defaultGenerationTemperature
        _llmTemperatureModeRaw = host.userDefault(forKey: "llmTemperatureMode") as? String
            ?? PluginLLMTemperatureMode.custom.rawValue
        _hfToken = PluginHuggingFaceTokenHelper.loadToken(from: host)

        restoreModelTask?.cancel()
        if shouldAutoRestoreLoadedModel {
            restoreModelTask = Task { [weak self] in
                await self?.restoreLoadedModel(allowDownloads: false)
            }
        } else {
            restoreModelTask = nil
        }
    }

    func deactivate() {
        invalidateModelLoad()
        modelContainer = nil
        loadedModelId = nil
        downloadProgress = 0
        modelState = .notLoaded
        scheduleRuntimeCacheClearWhenInferenceIsIdle()
        host = nil
    }

    // MARK: - LLMProviderPlugin

    var providerName: String { Self.pluginName }
    var providerId: String { Self.pluginName }
    var providerDisplayName: String { Self.pluginName }
    var providerLegacyAliases: [String] { [Self.legacyProviderId] }

    var isAvailable: Bool {
        modelContainer != nil && loadedModelId != nil
    }

    var shouldRestoreLoadedModelsPassively: Bool {
        host?.shouldRestoreLoadedModelsPassively ?? true
    }

    var modelIdLoadedOnDemand: String? {
        host?.modelIdLoadedOnDemand
    }

    var supportedModels: [PluginModelInfo] {
        guard let loadedModelId else { return [] }
        return Self.availableModels
            .filter { $0.id == loadedModelId }
            .map { PluginModelInfo(id: $0.id, displayName: $0.displayName) }
    }

    var downloadedModels: [PluginModelInfo] {
        Self.availableModels
            .filter { isModelDownloaded($0) }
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

    @MainActor
    func deleteDownloadedModel(_ modelId: String) async throws {
        guard let modelDef = Self.modelDefinition(for: modelId) else { return }

        if loadedModelId == modelId {
            modelContainer = nil
            loadedModelId = nil
            downloadProgress = 0
            modelState = .notLoaded
            await Self.clearRuntimeCacheWhenInferenceIsIdle()
        }
        if _selectedLLMModelId == modelId {
            _selectedLLMModelId = nil
            host?.setUserDefault(nil, forKey: "selectedLLMModel")
        }
        if host?.userDefault(forKey: "loadedModel") as? String == modelId {
            host?.setUserDefault(nil, forKey: "loadedModel")
        }

        try deleteModelFiles(modelDef)
        objectWillChange.send()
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
        let trimmedUserText = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUserText.isEmpty else {
            throw LocalLLMPluginError.noInputText
        }

        let resolvedTemperature = providerTemperatureDirective
            .resolvedTemperature(applying: temperatureDirective) ?? Self.defaultGenerationTemperature

        return try await PluginLocalInferenceGate.shared.withLock { [self] in
            guard let modelContainer else {
                throw PluginChatError.notConfigured
            }
            defer { Self.clearRuntimeCache() }

            let userInput = UserInput(
                chat: Self.promptMessages(systemPrompt: systemPrompt, userText: trimmedUserText),
                additionalContext: Self.promptChatTemplateContext
            )
            let input = try await modelContainer.prepare(input: userInput)

            let parameters = Self.promptGenerationParameters(
                temperature: resolvedTemperature,
                modelId: model ?? loadedModelId
            )

            let stream = try await modelContainer.generate(input: input, parameters: parameters)
            var result = ""
            for await generation in stream {
                switch generation {
                case .chunk(let text):
                    result += text
                case .info, .toolCall:
                    break
                }
            }

            return Self.finalPromptOutput(result)
        }
    }

    /// Instructions go into the system turn and the text to transform into the
    /// user turn. Small models leak or execute instructions when both share one
    /// user message.
    static func promptMessages(systemPrompt: String, userText: String) -> [Chat.Message] {
        [
            .system(systemPrompt),
            .user(userText),
        ]
    }

    /// Hybrid reasoning models (Qwen3, Qwen3.5) must not think for text
    /// transformations; Gemma 4 and LFM2.5 ignore the flag.
    static let promptChatTemplateContext: [String: any Sendable] = ["enable_thinking": false]

    static func finalPromptOutput(_ output: String) -> String {
        var result = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Templates that open the reasoning block themselves only leave the closing tag.
        if let end = result.range(of: "</think>", options: [.caseInsensitive, .backwards]),
           result.range(of: "<think>", options: .caseInsensitive, range: result.startIndex..<end.lowerBound) == nil {
            result = String(result[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while let start = result.range(of: "<think>", options: .caseInsensitive) {
            if let end = result.range(of: "</think>", options: .caseInsensitive, range: start.upperBound..<result.endIndex) {
                result.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                // Unterminated reasoning never contains the requested text.
                result.removeSubrange(start.lowerBound..<result.endIndex)
            }
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    // MARK: - LLMModelSelectable

    func selectLLMModel(_ modelId: String) {
        let sanitizedModelId = Self.sanitizedSelectedModelId(modelId)
        _selectedLLMModelId = sanitizedModelId
        host?.setUserDefault(sanitizedModelId, forKey: "selectedLLMModel")
    }

    var selectedLLMModelId: String? { _selectedLLMModelId }
    var preferredModelId: String? { _selectedLLMModelId }
    var huggingFaceToken: String? { _hfToken }
    var currentDownloadProgress: Double { downloadProgress }
    var hasVisibleDownloadProgress: Bool { downloadProgress >= Self.minimumVisibleDownloadProgress }

    var generationTemperature: Double { _generationTemperature }
    var llmTemperatureMode: PluginLLMTemperatureMode {
        PluginLLMTemperatureMode(rawValue: _llmTemperatureModeRaw) ?? .custom
    }
    fileprivate var providerTemperatureDirective: PluginLLMTemperatureDirective {
        switch llmTemperatureMode {
        case .providerDefault:
            return .custom(Self.defaultGenerationTemperature)
        case .custom, .inheritProviderSetting:
            return .custom(_generationTemperature)
        }
    }

    var requiresExternalCredentials: Bool { false }

    var unavailableReason: String? {
        if isAvailable { return nil }

        if case .error(let message) = modelState,
           !message.isEmpty {
            return message
        }

        let bundle = Bundle(for: LocalLLMPlugin.self)
        return String(
            localized: "Load a local model in Integrations before using it for prompts.",
            bundle: bundle
        )
    }

    var runtimeMemorySnapshot: PluginRuntimeMemorySnapshot? {
        let snapshot = Memory.snapshot()
        return PluginRuntimeMemorySnapshot(
            activeMemoryBytes: snapshot.activeMemory,
            cacheMemoryBytes: snapshot.cacheMemory,
            peakMemoryBytes: snapshot.peakMemory
        )
    }

    func setGenerationTemperature(_ temperature: Double) {
        let clamped = min(max(temperature, 0.0), 1.0)
        _generationTemperature = clamped
        host?.setUserDefault(clamped, forKey: "generationTemperature")
    }

    func setLLMTemperatureMode(_ mode: PluginLLMTemperatureMode) {
        let storedMode: PluginLLMTemperatureMode
        switch mode {
        case .providerDefault:
            storedMode = .providerDefault
        case .custom, .inheritProviderSetting:
            storedMode = .custom
        }
        _llmTemperatureModeRaw = storedMode.rawValue
        host?.setUserDefault(storedMode.rawValue, forKey: "llmTemperatureMode")
    }

    func saveHuggingFaceToken(_ token: String) {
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

    func isModelDownloaded(_ modelDef: LocalLLMModelDef) -> Bool {
        isUsableDownloadedModel(modelDef)
    }

    func hasCachedModelFiles(_ modelDef: LocalLLMModelDef) -> Bool {
        modelStore().hasCachedModelFiles(
            for: modelDef.repoId,
            legacyDirectories: [localModelDirectory(for: modelDef.repoId)]
        )
    }

    @discardableResult
    func beginModelLoad(for modelDef: LocalLLMModelDef, isAlreadyDownloaded: Bool) -> Int {
        let generation = beginModelLoad(
            phase: isAlreadyDownloaded ? .preparing : .downloading,
            initialDownloadFraction: isAlreadyDownloaded ? 1.0 : 0.0
        )
        _selectedLLMModelId = modelDef.id
        modelState = isAlreadyDownloaded ? .loading : .downloading
        downloadProgress = isAlreadyDownloaded ? Self.downloadedModelLoadProgress : Self.initialDownloadProgress
        host?.notifyCapabilitiesChanged()
        return generation
    }

    func cancelModelLoad() {
        invalidateModelLoad()
        downloadProgress = 0
        modelState = .notLoaded
        host?.notifyCapabilitiesChanged()
    }

    // MARK: - Model Management

    // Published changes synchronously reach SwiftUI's settings view, including
    // after suspension and on failure. Keep the entire state transition on main.
    @MainActor
    func loadModel(_ modelDef: LocalLLMModelDef) async throws {
        try Task.checkCancellation()
        let downloadedDirectory = usableModelDirectory(for: modelDef)
        let isAlreadyDownloaded = downloadedDirectory != nil
        if !isAlreadyDownloaded {
            try LocalLLMNetworkAccessPolicy.ensureAccessIsAllowed()
        }
        let loadGeneration = beginModelLoad(for: modelDef, isAlreadyDownloaded: isAlreadyDownloaded)
        startModelLoadTimeout(generation: loadGeneration, modelName: modelDef.displayName)
        do {
            let token = _hfToken?.trimmingCharacters(in: .whitespacesAndNewlines)
            let modelsDir = modelsDirectory()
            try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
            if !isAlreadyDownloaded {
                // Refuse before clearing an incomplete cache or reaching the Hub.
                try host?.requireModelDownloadAllowed()
                removeIncompleteModelIfNeeded(modelDef)
            }

            let hubSession = URLSession(configuration: .default)
            defer { hubSession.invalidateAndCancel() }
            let hubClient = HubClient(
                session: hubSession,
                host: HubClient.defaultHost,
                bearerToken: token?.isEmpty == false ? token : nil,
                cache: HubCache(cacheDirectory: modelsDir)
            )
            let downloader = LocalLLMHubDownloader(
                client: hubClient,
                session: hubSession
            )
            let configuration: ModelConfiguration
            if let downloadedDirectory {
                configuration = ModelConfiguration(
                    directory: downloadedDirectory,
                    extraEOSTokens: modelDef.extraEOSTokens
                )
            } else {
                configuration = ModelConfiguration(
                    id: modelDef.repoId,
                    extraEOSTokens: modelDef.extraEOSTokens
                )
            }
            // Native model/tokenizer work must not inherit the UI executor.
            let loadTask = Task.detached(priority: Task.currentPriority) {
                // Download before entering MLX, so a load cancelled or failed
                // during the download leaves runtime cleanup cold.
                let resolved = try await MLXLMCommon.resolve(
                    configuration: configuration,
                    from: downloader,
                    useLatest: false
                ) { progress in
                    guard !Task.isCancelled else { return }
                    let rawFraction = progress.fractionCompleted
                    let fraction = rawFraction.isFinite ? max(0.0, min(rawFraction, 1.0)) : 0.0
                    let completedUnitCount = Self.effectiveCompletedUnitCount(
                        completedUnitCount: progress.completedUnitCount,
                        totalUnitCount: progress.totalUnitCount,
                        fraction: fraction
                    )
                    Task { @MainActor in
                        self.recordModelLoadProgress(
                            completedUnitCount: completedUnitCount,
                            fraction: fraction,
                            generation: loadGeneration
                        )
                    }
                }
                try Task.checkCancellation()
                Self.runtimeUsage.withLock { $0 = true }
                return try await LLMModelFactory.shared.loadContainer(
                    from: downloader,
                    using: LocalLLMTokenizerLoader(),
                    configuration: ModelConfiguration(
                        directory: resolved.modelDirectory,
                        extraEOSTokens: modelDef.extraEOSTokens
                    )
                )
            }
            activeModelLoadTask = (generation: loadGeneration, task: loadTask)
            defer {
                if activeModelLoadTask?.generation == loadGeneration {
                    activeModelLoadTask = nil
                }
            }
            let container = try await loadTask.value

            try Task.checkCancellation()
            guard isCurrentModelLoad(loadGeneration) else { return }
            stopModelLoadTimeout(generation: loadGeneration)
            modelState = .loading
            downloadProgress = Self.loadedModelPreparationProgress
            modelContainer = container
            loadedModelId = modelDef.id
            _selectedLLMModelId = modelDef.id
            host?.setUserDefault(modelDef.id, forKey: "selectedLLMModel")
            host?.setUserDefault(modelDef.id, forKey: "loadedModel")
            downloadProgress = 1.0
            modelState = .ready(modelDef.id)
            host?.notifyCapabilitiesChanged()
        } catch {
            if error is CancellationError {
                if isCurrentModelLoad(loadGeneration) {
                    cancelModelLoad()
                }
                throw error
            }
            guard isCurrentModelLoad(loadGeneration) else { return }
            stopModelLoadTimeout(generation: loadGeneration)
            modelContainer = nil
            loadedModelId = nil
            downloadProgress = 0
            loadErrorSuggestsCacheReset = Self.isRecoverableCacheLoadError(error)
            modelState = .error(Self.userFacingLoadErrorMessage(for: error, modelDef: modelDef))
            host?.setUserDefault(nil, forKey: "loadedModel")
            host?.notifyCapabilitiesChanged()
            throw error
        }
    }

    @objc func triggerAutoUnload() { unloadModel(clearPersistence: false) }
    @objc func triggerRestoreModel() { Task { await restoreLoadedModel(allowDownloads: true) } }

    func unloadModel(clearPersistence: Bool = true) {
        invalidateModelLoad()
        modelContainer = nil
        loadedModelId = nil
        downloadProgress = 0
        modelState = .notLoaded
        scheduleRuntimeCacheClearWhenInferenceIsIdle()
        if clearPersistence {
            host?.setUserDefault(nil, forKey: "loadedModel")
        }
        host?.notifyCapabilitiesChanged()
    }

    func deleteModelFiles(_ modelDef: LocalLLMModelDef) throws {
        try modelStore().deleteModelFiles(
            for: modelDef.repoId,
            legacyDirectories: [localModelDirectory(for: modelDef.repoId)]
        )
    }

    func resetCachedModel(_ modelDef: LocalLLMModelDef) {
        invalidateModelLoad()
        modelContainer = nil
        loadedModelId = nil
        downloadProgress = 0
        modelState = .notLoaded
        scheduleRuntimeCacheClearWhenInferenceIsIdle()
        host?.setUserDefault(nil, forKey: "loadedModel")
        try? deleteModelFiles(modelDef)
        host?.notifyCapabilitiesChanged()
    }

    private static var hasUsedRuntime: Bool { runtimeUsage.withLock { $0 } }

    private static func clearRuntimeCache() {
        guard hasUsedRuntime else { return }
        Memory.clearCache()
    }

    private static func clearRuntimeCacheWhenInferenceIsIdle() async {
        guard hasUsedRuntime else { return }
        try? await PluginLocalInferenceGate.shared.withLock {
            Memory.clearCache()
        }
    }

    private func scheduleRuntimeCacheClearWhenInferenceIsIdle() {
        guard Self.hasUsedRuntime else { return }
        runtimeCacheClearTask = Task {
            await Self.clearRuntimeCacheWhenInferenceIsIdle()
        }
    }

    @MainActor
    func restoreLoadedModel(allowDownloads: Bool = true) async {
        guard let savedId = host?.userDefault(forKey: "loadedModel") as? String,
              let modelDef = Self.modelDefinition(for: savedId) else {
            host?.setUserDefault(nil, forKey: "loadedModel")
            return
        }
        guard allowDownloads || isModelDownloaded(modelDef) else {
            host?.setUserDefault(nil, forKey: "loadedModel")
            return
        }
        try? await loadModel(modelDef)
    }

    @discardableResult
    private func beginModelLoad(
        phase: ModelLoadPhase,
        initialDownloadFraction: Double
    ) -> Int {
        modelLoadGeneration += 1
        modelLoadTimeoutTask?.cancel()
        modelLoadTimeoutTask = nil
        modelLoadPhase = phase
        lastModelLoadActivityInstant = modelLoadClock.now
        lastDownloadCompletedUnitCount = 0
        lastObservedDownloadFraction = max(0.0, min(initialDownloadFraction, 1.0))
        lastVisibleDownloadFraction = 0
        return modelLoadGeneration
    }

    private func invalidateModelLoad() {
        modelLoadGeneration += 1
        modelLoadTimeoutTask?.cancel()
        modelLoadTimeoutTask = nil
        modelLoadPhase = nil
        restoreModelTask?.cancel()
        restoreModelTask = nil
        activeModelLoadTask?.task.cancel()
        activeModelLoadTask = nil
    }

    private func isCurrentModelLoad(_ generation: Int) -> Bool {
        generation == modelLoadGeneration
    }

    private static func effectiveCompletedUnitCount(
        completedUnitCount: Int64,
        totalUnitCount: Int64,
        fraction: Double
    ) -> Int64 {
        let normalizedCompletedUnitCount = max(completedUnitCount, 0)
        guard totalUnitCount > 0 else {
            return normalizedCompletedUnitCount
        }

        // Snapshot Progress reports in-flight child bytes through fractionCompleted,
        // while its parent completedUnitCount may not advance until the file finishes.
        let fractionCompletedUnitCount = Int64(
            (Double(totalUnitCount) * max(0.0, min(fraction, 1.0))).rounded(.down)
        )
        return max(normalizedCompletedUnitCount, fractionCompletedUnitCount)
    }

    private func recordModelLoadProgress(
        completedUnitCount: Int64,
        fraction: Double,
        generation: Int
    ) {
        guard isCurrentModelLoad(generation),
              modelLoadPhase == .downloading else {
            return
        }

        let normalized = max(0.0, min(fraction, 1.0))
        lastObservedDownloadFraction = max(lastObservedDownloadFraction, normalized)

        if completedUnitCount > lastDownloadCompletedUnitCount {
            lastDownloadCompletedUnitCount = completedUnitCount
            lastModelLoadActivityInstant = modelLoadClock.now
        }

        if normalized >= 1.0 {
            enterModelPreparation(generation: generation)
            return
        }

        guard normalized - lastVisibleDownloadFraction >= Self.minimumVisibleProgressAdvance else {
            return
        }

        lastVisibleDownloadFraction = normalized
        let mapped = Self.initialDownloadProgress + normalized * 0.78
        downloadProgress = max(downloadProgress, mapped)
        host?.notifyCapabilitiesChanged()
    }

    private func enterModelPreparation(generation: Int) {
        guard isCurrentModelLoad(generation),
              modelLoadPhase == .downloading else {
            return
        }

        modelLoadPhase = .preparing
        lastModelLoadActivityInstant = modelLoadClock.now
        lastObservedDownloadFraction = 1.0
        modelState = .loading
        downloadProgress = max(downloadProgress, Self.loadedModelPreparationProgress)
        host?.notifyCapabilitiesChanged()
    }

    private func stopModelLoadTimeout(generation: Int) {
        guard isCurrentModelLoad(generation) else { return }
        modelLoadTimeoutTask?.cancel()
        modelLoadTimeoutTask = nil
        modelLoadPhase = nil
    }

    private func timeoutDuration(for phase: ModelLoadPhase) -> Duration {
        switch phase {
        case .downloading:
            downloadInactivityTimeoutDuration
        case .preparing:
            modelPreparationTimeoutDuration
        }
    }

    private func startModelLoadTimeout(generation: Int, modelName: String) {
        modelLoadTimeoutTask?.cancel()
        modelLoadTimeoutTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self,
                      self.isCurrentModelLoad(generation),
                      let phase = self.modelLoadPhase else {
                    return
                }

                guard (phase == .downloading && self.modelState == .downloading)
                        || (phase == .preparing && self.modelState == .loading) else {
                    return
                }

                let timeout = self.timeoutDuration(for: phase)
                let elapsed = self.lastModelLoadActivityInstant.duration(to: self.modelLoadClock.now)
                guard elapsed >= timeout else {
                    do {
                        try await Task.sleep(for: timeout - elapsed)
                    } catch {
                        return
                    }
                    continue
                }

                guard self.modelLoadPhase == phase else { continue }
                if self.applyModelLoadTimeout(
                    generation: generation,
                    modelName: modelName,
                    phase: phase
                ) {
                    return
                }
            }
        }
    }

    @discardableResult
    private func applyModelLoadTimeout(
        generation: Int,
        modelName: String,
        phase: ModelLoadPhase
    ) -> Bool {
        guard isCurrentModelLoad(generation),
              modelLoadPhase == phase else {
            return false
        }

        let lastProgress = lastObservedDownloadFraction
        invalidateModelLoad()
        modelContainer = nil
        loadedModelId = nil
        downloadProgress = 0
        // A stalled download leaves partial files behind; a slow preparation keeps a good download.
        loadErrorSuggestsCacheReset = phase == .downloading
        modelState = .error(
            Self.modelLoadTimeoutMessage(
                for: phase,
                modelName: modelName,
                lastDownloadFraction: lastProgress
            )
        )
        host?.setUserDefault(nil, forKey: "loadedModel")
        host?.notifyCapabilitiesChanged()
        return true
    }

    private func isUsableDownloadedModel(_ modelDef: LocalLLMModelDef) -> Bool {
        usableModelDirectory(for: modelDef) != nil
    }

    static func isUsableDownloadedModel(at repoDir: URL) -> Bool {
        PluginHuggingFaceModelStore(modelsDirectory: repoDir.deletingLastPathComponent())
            .isUsableModelDirectory(repoDir, requirements: modelRequirements)
    }

    private func removeIncompleteModelIfNeeded(_ modelDef: LocalLLMModelDef) {
        guard hasCachedModelFiles(modelDef), !isModelDownloaded(modelDef) else { return }
        try? deleteModelFiles(modelDef)
    }

    private func usableModelDirectory(for modelDef: LocalLLMModelDef) -> URL? {
        modelStore().usableModelDirectory(
            for: modelDef.repoId,
            legacyDirectories: [localModelDirectory(for: modelDef.repoId)],
            requirements: Self.modelRequirements
        )
    }

    private func cleanupRedundantModelCopies() {
        let store = modelStore()
        for modelDef in Self.availableModels {
            _ = try? store.removeRedundantLegacyDirectories(
                for: modelDef.repoId,
                legacyDirectories: [localModelDirectory(for: modelDef.repoId)],
                requirements: Self.modelRequirements
            )
        }
    }

    #if DEBUG
    func setModelLoadTimeoutForTesting(_ timeout: Duration) {
        downloadInactivityTimeoutDuration = timeout
        modelPreparationTimeoutDuration = timeout
    }

    func setModelLoadTimeoutsForTesting(
        downloadInactivity: Duration,
        preparation: Duration
    ) {
        downloadInactivityTimeoutDuration = downloadInactivity
        modelPreparationTimeoutDuration = preparation
    }

    @discardableResult
    func startModelLoadTimeoutForTesting(
        modelName: String,
        scheduleWatchdog: Bool = true
    ) -> Int {
        let generation = beginModelLoad(phase: .downloading, initialDownloadFraction: 0)
        modelState = .downloading
        downloadProgress = Self.initialDownloadProgress
        if scheduleWatchdog {
            startModelLoadTimeout(generation: generation, modelName: modelName)
        }
        return generation
    }

    func recordModelLoadProgressForTesting(
        completedUnitCount: Int64,
        totalUnitCount: Int64 = 1_000_000,
        fraction: Double,
        generation: Int? = nil
    ) {
        let resolvedGeneration = generation ?? modelLoadGeneration
        let effectiveCompletedUnitCount = Self.effectiveCompletedUnitCount(
            completedUnitCount: completedUnitCount,
            totalUnitCount: totalUnitCount,
            fraction: fraction
        )
        recordModelLoadProgress(
            completedUnitCount: effectiveCompletedUnitCount,
            fraction: fraction,
            generation: resolvedGeneration
        )
    }

    static func effectiveCompletedUnitCountForTesting(
        completedUnitCount: Int64,
        totalUnitCount: Int64,
        fraction: Double
    ) -> Int64 {
        effectiveCompletedUnitCount(
            completedUnitCount: completedUnitCount,
            totalUnitCount: totalUnitCount,
            fraction: fraction
        )
    }

    static func sampledDownloadProgressForTesting(
        snapshotCompletedUnitCount: Int64,
        snapshotTotalUnitCount: Int64,
        snapshotFraction: Double,
        receivedBytesByTask: [Int: Int64]
    ) -> (completedUnitCount: Int64, totalUnitCount: Int64, isSnapshotComplete: Bool)? {
        var accumulator = LocalLLMDownloadProgressAccumulator()
        let snapshotReport = accumulator.observeSnapshot(
            completedUnitCount: snapshotCompletedUnitCount,
            totalUnitCount: snapshotTotalUnitCount,
            fraction: snapshotFraction
        )
        guard let report = accumulator.observeNetworkTasks(receivedBytes: receivedBytesByTask)
            ?? snapshotReport else {
            return nil
        }
        return (
            completedUnitCount: report.completedUnitCount,
            totalUnitCount: report.totalUnitCount,
            isSnapshotComplete: report.isSnapshotComplete
        )
    }

    func invalidateModelLoadForTesting() {
        invalidateModelLoad()
    }

    func currentModelLoadTimeoutForTesting() -> Duration? {
        guard let phase = modelLoadPhase else { return nil }
        return timeoutDuration(for: phase)
    }

    @discardableResult
    func applyModelLoadTimeoutForTesting(generation: Int, modelName: String) -> Bool {
        guard let phase = modelLoadPhase else { return false }
        return applyModelLoadTimeout(
            generation: generation,
            modelName: modelName,
            phase: phase
        )
    }

    func setLoadedModelIdForTesting(_ modelId: String?) {
        loadedModelId = modelId
    }

    func isCurrentModelLoadForTesting(_ generation: Int) -> Bool {
        isCurrentModelLoad(generation)
    }
    #endif

    // MARK: - Settings Activity

    var currentSettingsActivity: PluginSettingsActivity? {
        switch modelState {
        case .notLoaded, .ready:
            return nil
        case .downloading:
            return PluginSettingsActivity(
                message: String(localized: "Downloading model", bundle: Bundle(for: LocalLLMPlugin.self)),
                progress: hasVisibleDownloadProgress ? downloadProgress : nil
            )
        case .loading:
            return PluginSettingsActivity(message: String(localized: "Preparing model", bundle: Bundle(for: LocalLLMPlugin.self)))
        case .error(let message):
            return PluginSettingsActivity(message: message, isError: true)
        }
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(LocalLLMSettingsView(plugin: self))
    }

    // MARK: - Model Definitions

    static let gemmaEOSTokens: Set<String> = ["<turn|>"]
    static let qwen35ModelWarning = "Experimental. Uses less memory than Gemma 4 but translates and restructures text less reliably."
    static let qwen35SmallModelWarning = "Experimental. Needs less than 1 GB of memory, but makes mistakes even in plain cleanup and often fails to translate, rewrite or follow custom prompts."
    static let lfm25ModelWarning = "Experimental. Reasons before answering, so results take several seconds. LFM Open License: commercial use is free only below USD 10M annual revenue."

    static let availableModels: [LocalLLMModelDef] = [
        LocalLLMModelDef(
            id: "gemma-4-e2b-it-4bit",
            displayName: "Gemma 4 E2B (4-bit)",
            repoId: "mlx-community/gemma-4-e2b-it-4bit",
            sizeDescription: "~3.6 GB",
            minimumMemoryGB: 8,
            availability: .supported,
            usageHint: "Fastest. Good for cleanup and short texts, less reliable with inline commands and notes.",
            extraEOSTokens: gemmaEOSTokens
        ),
        LocalLLMModelDef(
            id: "gemma-4-e4b-it-4bit",
            displayName: "Gemma 4 E4B (4-bit)",
            repoId: "mlx-community/gemma-4-e4b-it-4bit",
            sizeDescription: "~5.2 GB",
            minimumMemoryGB: 16,
            availability: .supported,
            usageHint: "Balanced speed and quality for every workflow.",
            extraEOSTokens: gemmaEOSTokens
        ),
        LocalLLMModelDef(
            id: "gemma-4-e4b-it-8bit",
            displayName: "Gemma 4 E4B (8-bit)",
            repoId: "mlx-community/gemma-4-e4b-it-8bit",
            sizeDescription: "~8 GB",
            minimumMemoryGB: 16,
            availability: .supported,
            usageHint: "Slightly more accurate than the 4-bit version, but needs more memory and runs slower.",
            extraEOSTokens: gemmaEOSTokens
        ),
        LocalLLMModelDef(
            id: "gemma-4-26b-a4b-it-4bit",
            displayName: "Gemma 4 26B-A4B (4-bit, MoE)",
            repoId: "mlx-community/gemma-4-26b-a4b-it-4bit",
            sizeDescription: "~15.6 GB",
            minimumMemoryGB: 32,
            // mlx-swift-lm 3.31 cannot load the Gemma 4 MoE weights yet ("Unhandled keys [experts, router, ...]").
            availability: .experimental(warning: experimentalModelWarning),
            extraEOSTokens: gemmaEOSTokens
        ),
        LocalLLMModelDef(
            id: "qwen3.5-2b-4bit",
            displayName: "Qwen3.5 2B (4-bit)",
            repoId: "mlx-community/Qwen3.5-2B-4bit",
            sizeDescription: "~1.8 GB",
            minimumMemoryGB: 8,
            availability: .experimental(warning: qwen35ModelWarning)
        ),
        LocalLLMModelDef(
            id: "qwen3.5-0.8b-6bit",
            displayName: "Qwen3.5 0.8B (6-bit)",
            repoId: "mlx-community/Qwen3.5-0.8B-6bit",
            sizeDescription: "~0.8 GB",
            minimumMemoryGB: 8,
            availability: .experimental(warning: qwen35SmallModelWarning)
        ),
        LocalLLMModelDef(
            id: "lfm2.5-2.6b-4bit",
            displayName: "LFM2.5 2.6B (4-bit)",
            repoId: "LiquidAI/LFM2.5-2.6B-MLX-4bit",
            sizeDescription: "~1.6 GB",
            minimumMemoryGB: 8,
            availability: .experimental(warning: lfm25ModelWarning)
        ),
    ]

    static var supportedModelDefinitions: [LocalLLMModelDef] {
        availableModels.filter(\.isSupported)
    }

    /// Installed memory of this Mac in GB, rounded the way Apple advertises it.
    static var hostMemoryGB: Int {
        Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded())
    }

    /// The largest supported model this Mac has enough memory for. On a tie the
    /// model listed first wins, so a 4-bit variant beats its 8-bit sibling.
    /// Macs below every requirement get the smallest supported model.
    static func recommendedModel(forMemoryGB memoryGB: Int = hostMemoryGB) -> LocalLLMModelDef? {
        let supported = supportedModelDefinitions
        let fitting = supported.filter { $0.minimumMemoryGB <= memoryGB }
        guard let largest = fitting.map(\.minimumMemoryGB).max() else {
            return supported.min { $0.minimumMemoryGB < $1.minimumMemoryGB }
        }
        return fitting.first { $0.minimumMemoryGB == largest }
    }

    static func modelDefinition(for id: String?) -> LocalLLMModelDef? {
        guard let id else { return nil }
        return availableModels.first(where: { $0.id == id })
    }

    static func sanitizedSelectedModelId(_ id: String?) -> String? {
        guard let modelDef = modelDefinition(for: id) else {
            return recommendedModel()?.id
        }
        return modelDef.id
    }

    static func canRestoreLoadedModel(_ id: String) -> Bool {
        modelDefinition(for: id) != nil
    }

    static func userFacingLoadErrorMessage(for error: Error, modelDef: LocalLLMModelDef) -> String {
        if let pluginError = error as? LocalLLMPluginError,
           let description = pluginError.errorDescription {
            return description
        }

        // Show the organization's reason as the host words it.
        if let refusal = error as? PluginModelDownloadRefusedError {
            return refusal.reason
        }

        if let urlError = error as? URLError,
           urlError.code == .timedOut {
            let bundle = Bundle(for: LocalLLMPlugin.self)
            return String(
                localized: "Download timed out while fetching the model from Hugging Face. Please retry. Adding an optional HuggingFace token in this plugin can also increase download rate limits.",
                bundle: bundle
            )
        }

        let rawMessage = rawLoadErrorMessage(error)
        if isUnsupportedArchitectureError(rawMessage) {
            return unsupportedModelMessage(for: modelDef)
        }

        if isRecoverableCacheError(rawMessage) {
            let bundle = Bundle(for: LocalLLMPlugin.self)
            return String(
                localized: "The downloaded model cache appears incomplete or incompatible. Delete the cached model and download it again.",
                bundle: bundle
            )
        }

        return error.localizedDescription
    }

    /// Whether deleting the cached model files can fix this load error. Weights the
    /// model code does not know (for example a newer architecture) load the same way
    /// after a fresh download, so they do not count.
    static func isRecoverableCacheLoadError(_ error: Error) -> Bool {
        guard !(error is LocalLLMPluginError),
              !(error is PluginModelDownloadRefusedError),
              !(error is URLError) else {
            return false
        }
        let rawMessage = rawLoadErrorMessage(error)
        return !isUnsupportedArchitectureError(rawMessage) && isRecoverableCacheError(rawMessage)
    }

    private static func rawLoadErrorMessage(_ error: Error) -> String {
        "\(String(describing: error))\n\(error.localizedDescription)".lowercased()
    }

    private static func isUnsupportedArchitectureError(_ rawMessage: String) -> Bool {
        rawMessage.contains("unsupported model type")
            || rawMessage.contains("model type gemma4 not supported")
            // MLX reports checkpoint weights the model code has no parameter for.
            || rawMessage.contains("unhandled keys")
    }

    private static func modelLoadTimeoutMessage(
        for phase: ModelLoadPhase,
        modelName: String,
        lastDownloadFraction: Double
    ) -> String {
        let progress = String(
            format: "%.2f%%",
            locale: Locale(identifier: "en_US_POSIX"),
            max(0.0, min(lastDownloadFraction, 1.0)) * 100
        )
        let bundle = Bundle(for: LocalLLMPlugin.self)
        switch phase {
        case .downloading:
            let format = String(
                localized: "Downloading %1$@ stalled at %2$@ because no additional bytes were received for five minutes. Try again. If the issue persists, delete the cached model and download it again.",
                bundle: bundle
            )
            return String(format: format, modelName, progress)
        case .preparing:
            let format = String(
                localized: "Preparing %1$@ timed out after 15 minutes (last download progress: %2$@). The downloaded model was kept; try loading it again.",
                bundle: bundle
            )
            return String(format: format, modelName, progress)
        }
    }

    private static func isRecoverableCacheError(_ rawMessage: String) -> Bool {
        (rawMessage.contains("key ") && rawMessage.contains(" not found"))
            || rawMessage.contains("missing key")
            || rawMessage.contains("missing weight")
            || rawMessage.contains("shape mismatch")
            || rawMessage.contains("size mismatch")
            || (rawMessage.contains("mismatched parameter") && rawMessage.contains("shape"))
            || (rawMessage.contains("checkpoint")
                && (rawMessage.contains("not found")
                    || rawMessage.contains("missing")
                    || rawMessage.contains("shape")
                    || rawMessage.contains("mismatch")))
    }

    static func promptPrefillStepSize(for modelId: String?) -> Int {
        switch modelId {
        case "gemma-4-e2b-it-4bit":
            return 256
        case "gemma-4-e4b-it-4bit", "gemma-4-e4b-it-8bit":
            return 128
        case "gemma-4-26b-a4b-it-4bit":
            return 64
        default:
            return 128
        }
    }

    static func promptGenerationParameters(temperature: Double, modelId: String?) -> GenerateParameters {
        GenerateParameters(
            maxTokens: promptMaxTokens,
            temperature: Float(temperature),
            prefillStepSize: promptPrefillStepSize(for: modelId)
        )
    }

    private static func unsupportedModelMessage(for modelDef: LocalLLMModelDef) -> String {
        let supportedModels = supportedModelDefinitions.map(\.displayName).joined(separator: ", ")
        if modelDef.isSupported {
            return "Local model loading in this TypeWhisper release is limited to \(supportedModels). If loading still fails, update to the latest app build and try again."
        }
        return "\(modelDef.displayName) is experimental in this TypeWhisper release and may still fail to load. Recommended models: \(supportedModels)."
    }
}

// MARK: - Model Types

struct LocalLLMModelDef: Identifiable {
    let id: String
    let displayName: String
    let repoId: String
    let sizeDescription: String
    /// Installed memory a Mac needs for this model, in GB as Apple advertises it.
    let minimumMemoryGB: Int
    let availability: LocalLLMModelAvailability
    /// Short guidance shown under the model name; empty for models with a warning instead.
    var usageHint: String = ""
    var extraEOSTokens: Set<String> = []

    var ramRequirement: String { "\(minimumMemoryGB) GB+" }

    var isSupported: Bool {
        if case .supported = availability {
            return true
        }
        return false
    }

    var experimentalWarning: String? {
        if case .experimental(let warning) = availability {
            return warning
        }
        return nil
    }
}

enum LocalLLMModelAvailability: Equatable {
    case supported
    case experimental(warning: String)
}

enum LocalLLMPluginError: LocalizedError {
    case noInputText

    var errorDescription: String? {
        switch self {
        case .noInputText:
            return "Please select or copy some text first."
        }
    }
}

enum LocalLLMModelState: Equatable {
    case notLoaded
    case downloading
    case loading
    case ready(String)
    case error(String)

    static func == (lhs: LocalLLMModelState, rhs: LocalLLMModelState) -> Bool {
        switch (lhs, rhs) {
        case (.notLoaded, .notLoaded): true
        case (.downloading, .downloading): true
        case (.loading, .loading): true
        case let (.ready(a), .ready(b)): a == b
        case let (.error(a), .error(b)): a == b
        default: false
        }
    }
}
