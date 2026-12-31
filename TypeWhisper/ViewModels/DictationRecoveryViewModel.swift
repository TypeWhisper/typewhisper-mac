import Combine
import Foundation
import TypeWhisperPluginSDK

struct DictationRecoveryFallbackConfiguration: Equatable, Sendable {
    let engineId: String
    let modelId: String?
}

@MainActor
final class DictationRecoveryViewModel: ObservableObject {
    typealias AudioSamplesLoader = @MainActor (URL) async throws -> [Float]
    typealias TranscriptionRunner = @MainActor (
        [Float],
        LanguageSelection,
        TranscriptionTask,
        String?,
        String?
    ) async throws -> TranscriptionResult
    typealias EngineReadinessChecker = @MainActor (String?) -> Bool

    nonisolated(unsafe) static var _shared: DictationRecoveryViewModel?
    static var shared: DictationRecoveryViewModel {
        guard let instance = _shared else {
            fatalError("DictationRecoveryViewModel not initialized")
        }
        return instance
    }

    enum RecoveryState: Equatable {
        case idle
        case loading
        case transcribing
        case error
    }

    struct RecoveryItem: Identifiable {
        let url: URL
        var state: RecoveryState = .idle
        var errorMessage: String?

        var id: String { url.path }
        var fileName: String { url.lastPathComponent }

        var isProcessing: Bool {
            state == .loading || state == .transcribing
        }
    }

    @Published private(set) var recoveries: [RecoveryItem]
    @Published var selectedRecoveryID: RecoveryItem.ID?
    @Published private(set) var lastSavedRecoveryFileName: String?
    @Published private(set) var lastSavedHistoryRecordID: UUID?
    @Published var languageSelection: LanguageSelection = .auto {
        didSet {
            defaults.set(
                languageSelection.storedValue(nilBehavior: .auto),
                forKey: UserDefaultsKeys.dictationRecoveryLanguage
            )
        }
    }
    @Published var selectedTask: TranscriptionTask = .transcribe
    /// The language to translate into, for engines with a choice of target.
    @Published var translationTarget: String = "en" {
        didSet { defaults.set(translationTarget, forKey: UserDefaultsKeys.dictationRecoveryTranslationTarget) }
    }
    @Published var selectedEngine: String? {
        didSet {
            defaults.set(selectedEngine, forKey: UserDefaultsKeys.dictationRecoveryEngine)
            guard isInitialized, oldValue != selectedEngine else { return }
            selectedModel = nil
            normalizeLanguageSelectionForResolvedEngine()
        }
    }
    @Published var selectedModel: String? {
        didSet {
            defaults.set(selectedModel, forKey: UserDefaultsKeys.dictationRecoveryModel)
            guard isInitialized, oldValue != selectedModel else { return }
            normalizeLanguageSelectionForResolvedEngine()
        }
    }
    @Published var automaticFallbackEnabled: Bool {
        didSet {
            defaults.set(automaticFallbackEnabled, forKey: UserDefaultsKeys.dictationRecoveryAutomaticFallbackEnabled)
        }
    }
    @Published var hedgeEnabled: Bool {
        didSet {
            defaults.set(hedgeEnabled, forKey: UserDefaultsKeys.dictationRecoveryHedgeEnabled)
        }
    }
    @Published var hedgeThresholdSeconds: Double {
        didSet {
            defaults.set(hedgeThresholdSeconds, forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds)
        }
    }

    /// Threshold after which a still-running primary transcription should race the
    /// recovery fallback engine, or nil when hedging is off. The engine/licensing
    /// gates live in `automaticFallbackConfiguration` — hedging only activates when
    /// that returns a configuration.
    /// Bounds of the hedge threshold the settings UI offers; stored values
    /// (including ones restored from a settings backup) are clamped into it so
    /// an out-of-range or non-finite value can never reach the race timer.
    static let hedgeThresholdRange: ClosedRange<TimeInterval> = 1.0...15.0
    static let defaultHedgeThresholdSeconds: TimeInterval = 3.0

    static func clampedHedgeThreshold(_ value: Double?) -> TimeInterval {
        guard let value, value.isFinite else { return defaultHedgeThresholdSeconds }
        return min(max(value, hedgeThresholdRange.lowerBound), hedgeThresholdRange.upperBound)
    }

    var automaticHedgeThreshold: TimeInterval? {
        guard hedgeEnabled, automaticFallbackEnabled else { return nil }
        return Self.clampedHedgeThreshold(hedgeThresholdSeconds)
    }
    @Published var retentionPolicy: DictationRecoveryRetentionPolicy {
        didSet {
            defaults.set(retentionPolicy.rawValue, forKey: UserDefaultsKeys.dictationRecoveryRetentionDays)
            guard isInitialized, oldValue != retentionPolicy else { return }
            updateRecoveryURLs(audioRecordingService.updateRecoveryRetentionPolicy(retentionPolicy))
        }
    }

    private let audioRecordingService: AudioRecordingService
    private let modelManager: ModelManagerService
    private let historyService: HistoryService
    private let usageStatisticsRecorder: UsageStatisticsRecording?
    private let licenseService: LicenseService?
    private let premiumAccountService: PremiumAccountService?
    private let audioSamplesLoader: AudioSamplesLoader
    private let transcriptionRunner: TranscriptionRunner
    private let engineReadinessChecker: EngineReadinessChecker?
    private let defaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()
    private var isInitialized = false

    init(
        audioRecordingService: AudioRecordingService,
        modelManager: ModelManagerService,
        historyService: HistoryService,
        audioFileService: AudioFileService,
        usageStatisticsRecorder: UsageStatisticsRecording? = nil,
        licenseService: LicenseService? = nil,
        premiumAccountService: PremiumAccountService? = nil,
        defaults: UserDefaults = .standard,
        audioSamplesLoader: AudioSamplesLoader? = nil,
        transcriptionRunner: TranscriptionRunner? = nil,
        engineReadinessChecker: EngineReadinessChecker? = nil
    ) {
        self.audioRecordingService = audioRecordingService
        self.modelManager = modelManager
        self.historyService = historyService
        self.usageStatisticsRecorder = usageStatisticsRecorder
        self.licenseService = licenseService
        self.premiumAccountService = premiumAccountService
        self.defaults = defaults
        self.audioSamplesLoader = audioSamplesLoader ?? { [audioFileService] url in
            try await audioFileService.loadAudioSamples(from: url)
        }
        self.transcriptionRunner = transcriptionRunner ?? { [modelManager] samples, languageSelection, task, engineOverrideId, cloudModelOverride in
            // A recovered dictation is saved as plain text, without speaker labels.
            try await PluginSpeakerLabels.$areRequested.withValue(false) {
                try await modelManager.transcribe(
                    audioSamples: samples,
                    languageSelection: languageSelection,
                    task: task,
                    engineOverrideId: engineOverrideId,
                    cloudModelOverride: cloudModelOverride
                )
            }
        }
        self.engineReadinessChecker = engineReadinessChecker
        let retentionPolicy = DictationRecoveryRetentionPolicy.load(from: defaults)
        let initialRecoveryURLs = audioRecordingService.updateRecoveryRetentionPolicy(retentionPolicy)
        self.recoveries = initialRecoveryURLs.map { RecoveryItem(url: $0) }
        self.selectedRecoveryID = initialRecoveryURLs.first?.path
        self.languageSelection = LanguageSelection(
            storedValue: defaults.string(forKey: UserDefaultsKeys.dictationRecoveryLanguage),
            nilBehavior: .auto
        )
        self.selectedEngine = defaults.string(forKey: UserDefaultsKeys.dictationRecoveryEngine)
        self.selectedModel = defaults.string(forKey: UserDefaultsKeys.dictationRecoveryModel)
        self.translationTarget = defaults.string(forKey: UserDefaultsKeys.dictationRecoveryTranslationTarget) ?? "en"
        self.automaticFallbackEnabled = defaults.bool(forKey: UserDefaultsKeys.dictationRecoveryAutomaticFallbackEnabled)
        self.hedgeEnabled = defaults.bool(forKey: UserDefaultsKeys.dictationRecoveryHedgeEnabled)
        self.hedgeThresholdSeconds = Self.clampedHedgeThreshold(
            defaults.object(forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds) as? Double
        )
        self.retentionPolicy = retentionPolicy
        self.isInitialized = true

        audioRecordingService.$recoverableRecordingURLs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] urls in
                self?.updateRecoveryURLs(urls)
            }
            .store(in: &cancellables)

        licenseService?.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        premiumAccountService?.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        reconcileSelectionWithAvailablePlugins()
    }

    var hasRecovery: Bool {
        !recoveries.isEmpty
    }

    var hasRecoveryContent: Bool {
        hasRecovery || lastSavedHistoryRecordID != nil
    }

    var isRecoveryStorageDisabled: Bool {
        retentionPolicy == .immediately
    }

    var selectedRecovery: RecoveryItem? {
        if let selectedRecoveryID,
           let selectedRecovery = recoveries.first(where: { $0.id == selectedRecoveryID }) {
            return selectedRecovery
        }
        return recoveries.first
    }

    var recoveryURL: URL? {
        selectedRecovery?.url
    }

    var state: RecoveryState {
        selectedRecovery?.state ?? .idle
    }

    var errorMessage: String? {
        selectedRecovery?.errorMessage
    }

    var fileName: String {
        selectedRecovery?.fileName ?? localizedAppText("No recording", de: "Keine Aufnahme")
    }

    var isProcessing: Bool {
        recoveries.contains { $0.isProcessing }
    }

    var canTranscribe: Bool {
        selectedRecovery != nil && selectedEngineIsReady && !isProcessing
    }

    var supportsTranslation: Bool {
        resolvedEngine?.supportsTranslation(forModel: modelManager.effectiveModelOverride(selectedModel)) ?? false
    }

    var translationTargets: [String] {
        resolvedEngine?.translationTargetLanguages(forModel: modelManager.effectiveModelOverride(selectedModel)) ?? []
    }

    var availableEngines: [TranscriptionEnginePlugin] {
        guard let pluginManager = PluginManager.shared else { return [] }
        return pluginManager.transcriptionEngines
    }

    var resolvedEngine: TranscriptionEnginePlugin? {
        // An enforced pair replaces the chosen engine, as it does when the recording is transcribed.
        guard let engineId = modelManager.effectiveEngineId(selectedEngine) else { return nil }
        guard let pluginManager = PluginManager.shared else { return nil }
        return pluginManager.transcriptionEngine(for: engineId)
    }

    var selectedEngineSupportedLanguages: [String] {
        resolvedEngine?.supportedLanguages(forModel: selectedModel).sorted() ?? []
    }

    /// A Commercial license, Supporter status or an active Premium account. Without them the
    /// fallback and the race do not start; their settings stay as they are.
    var canUseAutomaticFallback: Bool {
        (licenseService?.canUseProTranscriptionFallback ?? false)
            || (premiumAccountService?.hasPremiumEntitlement ?? false)
    }

    var automaticFallbackUnavailableMessage: String? {
        guard !canUseAutomaticFallback else { return nil }
        #if APPSTORE
        return localizedAppText(
            "Automatic fallback requires TypeWhisper Premium.",
            de: "Automatischer Fallback benötigt TypeWhisper Premium."
        )
        #else
        return localizedAppText(
            "Automatic fallback requires a commercial license, an active Premium account or active supporter status.",
            de: "Automatischer Fallback benötigt eine kommerzielle Lizenz, ein aktives Premium-Konto oder aktiven Supporter-Status."
        )
        #endif
    }

    /// Re-reads the recovery preferences after a settings-backup import wrote
    /// them to UserDefaults. The view model is initialized once at launch and is
    /// what ServiceContainer consults for the live fallback and hedge values, so
    /// without this the imported values stayed invisible until a restart.
    func reloadPreferencesFromDefaults() {
        isInitialized = false
        defer { isInitialized = true }
        selectedEngine = defaults.string(forKey: UserDefaultsKeys.dictationRecoveryEngine)
        selectedModel = defaults.string(forKey: UserDefaultsKeys.dictationRecoveryModel)
        languageSelection = LanguageSelection(
            storedValue: defaults.string(forKey: UserDefaultsKeys.dictationRecoveryLanguage),
            nilBehavior: .auto
        )
        automaticFallbackEnabled = defaults.bool(forKey: UserDefaultsKeys.dictationRecoveryAutomaticFallbackEnabled)
        hedgeEnabled = defaults.bool(forKey: UserDefaultsKeys.dictationRecoveryHedgeEnabled)
        hedgeThresholdSeconds = Self.clampedHedgeThreshold(
            defaults.object(forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds) as? Double
        )
        retentionPolicy = DictationRecoveryRetentionPolicy.load(from: defaults)
        normalizeLanguageSelectionForResolvedEngine()
    }

    func observePluginManager() {
        guard let pluginManager = PluginManager.shared else { return }
        pluginManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reconcileSelectionWithAvailablePlugins()
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    func canUseForTranscription(_ engine: TranscriptionEnginePlugin) -> Bool {
        modelManager.canUseForTranscription(engine)
    }

    func automaticFallbackConfiguration(
        excluding primaryEngineId: String?,
        task: TranscriptionTask
    ) -> DictationRecoveryFallbackConfiguration? {
        guard automaticFallbackEnabled, canUseAutomaticFallback else { return nil }
        // An enforced pair decides the engine, so a fallback would only run the same engine again.
        guard PluginManager.shared?.enforcedTranscriptionResolution == nil else { return nil }
        guard let selectedEngine, !selectedEngine.isEmpty else { return nil }
        guard selectedEngine != primaryEngineId else { return nil }
        guard let engine = resolvedEngine else { return nil }
        // An auto-unloaded local model counts: the transcription loads it again (#2324).
        guard modelManager.canPrepareWithoutDownload(engine, modelId: selectedModel) else { return nil }
        guard task != .translate || engine.supportsTranslation(forModel: selectedModel) else { return nil }

        if let selectedModel {
            let modelIds = Set((engine.modelCatalog + engine.transcriptionModels).map(\.id))
            guard modelIds.contains(selectedModel) else { return nil }
        }

        return DictationRecoveryFallbackConfiguration(
            engineId: selectedEngine,
            modelId: selectedModel
        )
    }

    func transcribe() {
        guard canTranscribe, let recovery = selectedRecovery else { return }

        let recoveryID = recovery.id
        let url = recovery.url
        updateRecovery(id: recoveryID) { item in
            item.state = .loading
            item.errorMessage = nil
        }

        Task {
            do {
                let samples = try await audioSamplesLoader(url)
                updateRecovery(id: recoveryID) { item in
                    item.state = .transcribing
                }
                // Translate is hidden for a model that cannot translate; a choice made for
                // an earlier model must not make the recovery fail.
                let task = resolvedEngine?.supportsTranslation(forModel: modelManager.effectiveModelOverride(selectedModel)) == false
                    ? TranscriptionTask.transcribe : selectedTask
                let result = try await TranscriptionTranslationTarget.$requested.withValue(translationTarget) {
                    try await transcriptionRunner(samples, languageSelection, task, selectedEngine, selectedModel)
                }

                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    updateRecovery(id: recoveryID) { item in
                        item.state = .error
                        item.errorMessage = localizedAppText("No speech recognized", de: "Keine Sprache erkannt")
                    }
                    return
                }

                usageStatisticsRecorder?.recordTranscription(
                    timestamp: Date(),
                    wordsCount: WordCount.count(in: text),
                    durationSeconds: result.duration,
                    appBundleIdentifier: Bundle.main.bundleIdentifier,
                    appName: localizedAppText("Dictation Recovery", de: "Dictation-Recovery"),
                    engineUsed: result.engineUsed,
                    modelUsed: historyModelDisplayName(result: result)
                )

                let historyID = UUID()
                let historyAudioSamples = defaults.bool(forKey: UserDefaultsKeys.saveAudioWithHistory) ? samples : nil
                historyService.addRecord(
                    id: historyID,
                    rawText: result.text,
                    finalText: text,
                    appName: localizedAppText("Dictation Recovery", de: "Dictation-Recovery"),
                    appBundleIdentifier: Bundle.main.bundleIdentifier,
                    durationSeconds: result.duration,
                    language: result.detectedLanguage ?? languageSelection.requestedLanguage,
                    engineUsed: result.engineUsed,
                    modelUsed: historyModelDisplayName(result: result),
                    audioSamples: historyAudioSamples,
                    pipelineSteps: [localizedAppText("Recovered recording", de: "Wiederhergestellte Aufnahme")]
                )
                lastSavedRecoveryFileName = url.lastPathComponent
                lastSavedHistoryRecordID = historyID
                if DictationRecoveryAudioStore.isRecentSuccessfulRecording(url) {
                    // A retry can also return incomplete nonempty text. Keep the
                    // original buffer entry without extending its count/age limits.
                    updateRecovery(id: recoveryID) { item in
                        item.state = .idle
                    }
                } else {
                    audioRecordingService.discardRecoveryRecording(at: url)
                }
                updateRecoveryURLs(audioRecordingService.recoveryRecordingURLs)
            } catch {
                updateRecovery(id: recoveryID) { item in
                    item.state = .error
                    item.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func discardRecovery() {
        discardSelectedRecovery()
    }

    func discardSelectedRecovery() {
        guard let recovery = selectedRecovery else { return }
        discardRecovery(recovery)
    }

    func discardRecovery(_ recovery: RecoveryItem) {
        audioRecordingService.discardRecoveryRecording(at: recovery.url)
        updateRecoveryURLs(audioRecordingService.recoveryRecordingURLs)
    }

    func discardAllRecoveries() {
        guard !isProcessing else { return }
        audioRecordingService.discardAllRecoveryRecordings()
        updateRecoveryURLs(audioRecordingService.recoveryRecordingURLs)
    }

    func refreshRecoveries() {
        updateRecoveryURLs(audioRecordingService.refreshRecoveryRecordings())
    }

    private func updateRecoveryURLs(_ urls: [URL]) {
        let previousRecoveries = Dictionary(uniqueKeysWithValues: recoveries.map { ($0.id, $0) })
        let updatedRecoveries = urls.map { url in
            previousRecoveries[url.path] ?? RecoveryItem(url: url)
        }
        let selectedID = selectedRecoveryID

        recoveries = updatedRecoveries

        if let selectedID,
           recoveries.contains(where: { $0.id == selectedID }) {
            selectedRecoveryID = selectedID
        } else {
            selectedRecoveryID = recoveries.first?.id
        }
    }

    private func updateRecovery(id: RecoveryItem.ID, _ update: (inout RecoveryItem) -> Void) {
        guard let index = recoveries.firstIndex(where: { $0.id == id }) else { return }
        update(&recoveries[index])
    }

    private func historyModelDisplayName(result: TranscriptionResult) -> String {
        guard PluginManager.shared != nil else {
            return selectedModel ?? selectedEngine ?? result.engineUsed
        }

        return modelManager.resolvedModelDisplayName(
            engineOverrideId: selectedEngine,
            cloudModelOverride: selectedModel
        ) ?? selectedModel ?? selectedEngine ?? result.engineUsed
    }

    private var selectedEngineIsReady: Bool {
        if let engineReadinessChecker {
            return engineReadinessChecker(selectedEngine)
        }

        guard let engine = resolvedEngine else { return false }
        guard modelManager.canUseForTranscription(engine) else { return false }
        // An auto-unloaded local model counts: the transcription loads it again (#2324).
        return engine.isConfigured || modelManager.canPrepareWithoutDownload(
            engine,
            modelId: modelManager.effectiveModelOverride(selectedModel)
        )
    }

    private func reconcileSelectionWithAvailablePlugins() {
        // Deliberately keeps the stored engine selection even when the plugin
        // manager cannot resolve it right now. This runs on every plugin-manager
        // change, including the transient states while plugin bundles are still
        // loading at launch or being reloaded, and clearing the selection there
        // silently erased the user's fallback engine for good (observed in the
        // field: the recovery engine keys vanished after a relaunch and the
        // hedge race stopped dispatching). An unresolved selection already
        // degrades safely: `resolvedEngine` is nil, so the automatic fallback
        // configuration is withheld until the plugin is available again.
        normalizeLanguageSelectionForResolvedEngine()
    }

    private func normalizeLanguageSelectionForResolvedEngine() {
        guard let engine = resolvedEngine else { return }
        let normalized = languageSelection.normalizedForSupportedLanguages(
            engine.supportedLanguages(forModel: selectedModel)
        )
        if normalized != languageSelection {
            languageSelection = normalized
        }
    }
}
