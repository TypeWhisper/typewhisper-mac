import Foundation
import Combine
@_spi(Host) import TypeWhisperPluginSDK

enum TranscriptionEngineError: LocalizedError {
    case noEngineSelected
    case engineUnavailable(engineName: String?, reason: String?)
    /// The managed settings refuse this engine; `reason` is localized.
    case managedPolicyRefused(engineName: String?, reason: String)
    case modelNotLoaded
    case appleSpeechModelNotLoaded
    case transcriptionFailed(String)
    case modelLoadFailed(String)
    case modelDownloadFailed(String)
    /// The saved spoken language is one the engine doesn't offer (#2012). Both lists hold codes.
    case languageNotOffered(engineName: String, languages: [String], engineLanguages: [String])

    // These reach the indicator and the menu bar, so they are localized and name the
    // pages as the sidebar does: "Dictation" and "Discover plugins", plus each engine's
    // own settings page.
    var errorDescription: String? {
        switch self {
        case .noEngineSelected:
            String(localized: "No transcription engine selected. Choose one under Settings > Dictation, or install one under Discover plugins.")
        case .engineUnavailable(let engineName, let reason):
            [
                String(localized: "\(engineName ?? Self.defaultEngineName) is not available."),
                Self.sentence(reason),
                String(localized: "Check its settings page in the sidebar or choose another engine under Settings > Dictation."),
            ].compactMap { $0 }.joined(separator: " ")
        case .managedPolicyRefused(let engineName, let reason):
            [String(localized: "\(engineName ?? Self.defaultEngineName) is not available."), Self.sentence(reason)]
                .compactMap { $0 }.joined(separator: " ")
        case .modelNotLoaded:
            String(localized: "The selected model is not ready yet. Download or load it on the engine's settings page, or choose another model under Settings > Dictation.")
        case .appleSpeechModelNotLoaded:
            String(localized: "Apple Speech needs a language model. Open Apple Speech in the settings sidebar and select a language model, or choose a specific transcription language.")
        case .transcriptionFailed(let detail):
            [String(localized: "Transcription failed."), Self.sentence(detail), String(localized: "Please try again.")]
                .compactMap { $0 }.joined(separator: " ")
        case .modelLoadFailed(let detail):
            [
                String(localized: "Failed to load the selected model."),
                Self.sentence(detail),
                String(localized: "Try again, or choose another model under Settings > Dictation."),
            ].compactMap { $0 }.joined(separator: " ")
        case .modelDownloadFailed(let detail):
            [String(localized: "Failed to download the model."), Self.sentence(detail), String(localized: "Check your connection and try again.")]
                .compactMap { $0 }.joined(separator: " ")
        case .languageNotOffered(let engineName, let languages, let engineLanguages):
            String(localized: "\(engineName) can't transcribe \(Self.languageNames(languages)). Choose one of its languages or automatic detection instead: \(Self.languageNames(engineLanguages, limit: 12)).")
        }
    }

    /// Language names in the app language, such as "Russian" or "Russian and Ukrainian". Past
    /// `limit` names the list ends with "…".
    private static func languageNames(_ codes: [String], limit: Int = .max) -> String {
        let names = codes.map(localizedAppLanguageName(for:))
        guard names.count <= limit else {
            return (names.prefix(limit) + ["…"]).joined(separator: ", ")
        }
        let formatter = ListFormatter()
        formatter.locale = Locale(identifier: preferredAppLanguageCode())
        return formatter.string(from: names) ?? names.joined(separator: ", ")
    }

    private static var defaultEngineName: String {
        String(localized: "The selected transcription engine")
    }

    private static func sentence(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        guard let last = trimmed.last, !last.endsSentence else { return trimmed }
        return trimmed + "."
    }
}

extension Character {
    /// Sentence-ending punctuation in any script, such as "." or "。".
    var endsSentence: Bool {
        unicodeScalars.last?.properties.isSentenceTerminal ?? false
    }
}

enum ModelLifecycleError: LocalizedError {
    case engineNotFound(String)
    case modelNotFound(engineId: String, modelId: String)
    case loadUnsupported(String)
    case unloadUnsupported(String)
    case unloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .engineNotFound(let engineId):
            "Unknown engine '\(engineId)'."
        case .modelNotFound(let engineId, let modelId):
            "Model '\(modelId)' is not offered by engine '\(engineId)'."
        case .loadUnsupported(let engineId):
            "Engine '\(engineId)' does not support explicit model loading."
        case .unloadUnsupported(let engineId):
            "Engine '\(engineId)' does not support unloading its active model."
        case .unloadFailed(let engineId):
            "Engine '\(engineId)' did not unload its active model because it is currently in use."
        }
    }
}

private let supportedLanguagesForModelSelector = NSSelectorFromString("supportedLanguagesForModelId:")
private let supportsTranslationForModelSelector = NSSelectorFromString("supportsTranslationForModelId:")
private let supportsDictionaryTermsForModelSelector = NSSelectorFromString("supportsDictionaryTermsForModelId:")
private let translationTargetLanguagesForModelSelector = NSSelectorFromString("translationTargetLanguagesForModelId:")
private let setLiveTranscriptionTurnEndHandlerSelector = NSSelectorFromString("setLiveTranscriptionTurnEndHandler:")
private let reportsLiveTranscriptionTurnEndsSelector = NSSelectorFromString("reportsLiveTranscriptionTurnEndsForModelId:")
private let setLiveTranscriptionDictationContextAllowedSelector = NSSelectorFromString("setLiveTranscriptionDictationContextAllowed:")
private let currentModelIdForModelSelector = NSSelectorFromString("currentModelIdForModelId:")

/// The language the user picked to translate into, for engines that translate into more
/// than English. The Recorder, file transcription, recovery and the local API set it
/// around a transcription; without it such an engine translates to English.
enum TranscriptionTranslationTarget {
    @TaskLocal static var requested: String?

    /// The requested target when the model offers it, otherwise English.
    static func resolve(_ requested: String?, among targets: [String]) -> String? {
        guard !targets.isEmpty else { return nil }
        if let requested = requested?.lowercased(), targets.contains(requested) {
            return requested
        }
        return targets.contains("en") ? "en" : targets.first
    }
}

extension TranscriptionEnginePlugin {
    var acceptsLanguageHints: Bool {
        self is LanguageHintTranscriptionEnginePlugin
            || self is StructuredLanguageHintTranscriptionEnginePlugin
            || self is LiveLanguageHintTranscriptionCapablePlugin
    }

    /// The model a saved model ID stands for now, after a plugin renamed or replaced it.
    /// Plugins opt in through the Objective-C selector `currentModelIdForModelId:`, which
    /// returns an ID from their model list, or nil for an ID they do not know; otherwise
    /// the saved ID stays.
    func currentModelId(for modelId: String) -> String {
        guard let object = self as? NSObject,
              object.responds(to: currentModelIdForModelSelector),
              let current = object.perform(currentModelIdForModelSelector, with: modelId)?
                .takeUnretainedValue() as? String,
              !current.isEmpty else {
            return modelId
        }
        return current
    }

    /// Languages of a specific model, for flows that override the plugin's selected model.
    /// Plugins opt in through the Objective-C selector `supportedLanguagesForModelId:`;
    /// otherwise, and without a model override, the plugin's current list applies.
    func supportedLanguages(forModel modelId: String?) -> [String] {
        guard let modelId,
              let object = self as? NSObject,
              object.responds(to: supportedLanguagesForModelSelector),
              let languages = object.perform(supportedLanguagesForModelSelector, with: modelId)?
                .takeUnretainedValue() as? [String] else {
            return supportedLanguages
        }
        return languages
    }

    /// Whether a specific model translates, for flows that override the plugin's selected model.
    /// Plugins opt in through the Objective-C selector `supportsTranslationForModelId:` returning
    /// an `NSNumber`; otherwise, and without a model override, the plugin's current answer applies.
    func supportsTranslation(forModel modelId: String?) -> Bool {
        guard let modelId,
              let object = self as? NSObject,
              object.responds(to: supportsTranslationForModelSelector),
              let value = object.perform(supportsTranslationForModelSelector, with: modelId)?
                .takeUnretainedValue() as? NSNumber else {
            return supportsTranslation
        }
        return value.boolValue
    }

    /// Whether a specific model takes dictionary terms, for flows that override the plugin's
    /// selected model. Plugins opt in through the Objective-C selector
    /// `supportsDictionaryTermsForModelId:` returning an `NSNumber`; nil means the plugin's
    /// current dictionary terms support applies.
    func supportsDictionaryTerms(forModel modelId: String?) -> Bool? {
        guard let modelId,
              let object = self as? NSObject,
              object.responds(to: supportsDictionaryTermsForModelSelector),
              let value = object.perform(supportsDictionaryTermsForModelSelector, with: modelId)?
                .takeUnretainedValue() as? NSNumber else {
            return nil
        }
        return value.boolValue
    }

    /// Languages a model translates into, for engines where the user picks the target.
    /// Plugins opt in through the Objective-C selector `translationTargetLanguagesForModelId:`
    /// and then receive the target as `language` when translating. Empty means the engine
    /// translates to English and receives the spoken language, as before.
    func translationTargetLanguages(forModel modelId: String?) -> [String] {
        guard let object = self as? NSObject,
              object.responds(to: translationTargetLanguagesForModelSelector),
              let languages = object.perform(translationTargetLanguagesForModelSelector, with: modelId)?
                .takeUnretainedValue() as? [String] else {
            return []
        }
        return languages
    }

    /// Hands the engine a handler for the end of each speaker turn in the live session it creates
    /// next, or removes it with nil. Plugins opt in through the Objective-C selector
    /// `setLiveTranscriptionTurnEndHandler:`, which takes a block or nil, so they stay loadable
    /// by older hosts. Returns whether the engine takes a handler.
    @discardableResult
    func setLiveTranscriptionTurnEndHandler(_ handler: (@Sendable () -> Void)?) -> Bool {
        guard let object = self as? NSObject,
              object.responds(to: setLiveTranscriptionTurnEndHandlerSelector) else {
            return false
        }
        guard let handler else {
            object.perform(setLiveTranscriptionTurnEndHandlerSelector, with: nil)
            return true
        }
        // A block in a local constant is a heap block that the plugin can keep; one made
        // inside a closure crashed in _Block_copy.
        let block: @convention(block) () -> Void = { handler() }
        object.perform(setLiveTranscriptionTurnEndHandlerSelector, with: unsafeBitCast(block, to: AnyObject.self))
        return true
    }

    /// Tells the engine whether the live session it creates next is a dictation into the focused
    /// app, which may read the text field the dictation goes into, or removes the permission with
    /// false. Plugins opt in through the Objective-C selector `setLiveTranscriptionDictationContextAllowed:`,
    /// which takes an `NSNumber`, so they stay loadable by older hosts. Returns whether the engine
    /// takes it.
    @discardableResult
    func setLiveTranscriptionDictationContextAllowed(_ allowed: Bool) -> Bool {
        guard let object = self as? NSObject,
              object.responds(to: setLiveTranscriptionDictationContextAllowedSelector) else {
            return false
        }
        object.perform(setLiveTranscriptionDictationContextAllowedSelector, with: NSNumber(value: allowed))
        return true
    }

    /// Whether the engine's live sessions with a model report turn ends once they get a handler.
    /// Plugins opt in through the Objective-C selector `reportsLiveTranscriptionTurnEndsForModelId:`
    /// returning an `NSNumber`; nil asks about the selected model.
    func reportsLiveTranscriptionTurnEnds(forModel modelId: String?) -> Bool {
        guard let object = self as? NSObject,
              object.responds(to: reportsLiveTranscriptionTurnEndsSelector),
              let value = object.perform(reportsLiveTranscriptionTurnEndsSelector, with: modelId)?
                .takeUnretainedValue() as? NSNumber else {
            return false
        }
        return value.boolValue
    }

    /// The language a model translates into for the requested target: the request when the
    /// model offers it, otherwise English. Nil for engines without a choice of target.
    func translationTarget(for requested: String?, forModel modelId: String?) -> String? {
        TranscriptionTranslationTarget.resolve(requested, among: translationTargetLanguages(forModel: modelId))
    }
}

/// Tells the caller of a transcription when the engine prepares its model, which can include a
/// slow load, so a deadline can bound the transcription alone.
enum TranscriptionModelPreparation {
    /// Called with true when a preparation starts and with false when it ends.
    @TaskLocal static var observer: (@MainActor @Sendable (_ isPreparing: Bool) -> Void)?
}

enum ModelAutoUnloadPolicy {
    static let defaultSeconds = 600

    static func effectiveSeconds(defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds) != nil else {
            return defaultSeconds
        }
        return defaults.integer(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
    }

    static func shouldRestoreLoadedModelsPassively(defaults: UserDefaults = .standard) -> Bool {
        effectiveSeconds(defaults: defaults) == 0
    }

    static func unloadsModelsImmediatelyAfterUse(defaults: UserDefaults = .standard) -> Bool {
        effectiveSeconds(defaults: defaults) == -1
    }

    static func policyName(seconds: Int) -> String {
        switch seconds {
        case 0:
            return "never"
        case -1:
            return "immediate"
        default:
            return "afterSeconds"
        }
    }
}

enum TranscriptionEngineReadiness {
    /// Whether the plugin has the persisted model state consumed by
    /// `triggerRestoreModel`. The key is scoped by the plugin manifest ID, not
    /// by an engine provider ID; the two identifiers may differ.
    static func hasPersistedRestorableModel(
        pluginId: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        defaults.object(forKey: "plugin.\(pluginId).loadedModel") != nil
    }

    /// The model ID local plugins persist after a successful load and restore from.
    static func persistedRestorableModelId(
        pluginId: String,
        defaults: UserDefaults = .standard
    ) -> String? {
        defaults.string(forKey: "plugin.\(pluginId).loadedModel")
    }

    /// A selected engine is actionable when authentication is available and it
    /// is already configured, can restore persisted model state, or has a
    /// provider-specific preparation fallback such as Apple Speech's catalog.
    static func engineIsReadyOrRestorable(
        authAvailable: Bool,
        isConfigured: Bool,
        hasPersistedRestorableModel: Bool,
        hasPreparationFallback: Bool
    ) -> Bool {
        guard authAvailable else { return false }
        return isConfigured || hasPersistedRestorableModel || hasPreparationFallback
    }
}

struct ModelAutoUnloadDiagnosticsSnapshot: Encodable, Equatable, Sendable {
    struct Entry: Encodable, Equatable, Sendable {
        let pluginClassName: String
        let pluginObjectIdentifier: String
        let policySeconds: Int
        let scheduledAt: Date?
        let dueAt: Date?
        let lastFiredAt: Date?
        let lastSelectorResponded: Bool?
    }

    let policySeconds: Int
    let policyName: String
    let entries: [Entry]
}

private final class AutoUnloadProtectionLease: @unchecked Sendable {
    private let lock = NSLock()
    private let plugin: any TranscriptionEnginePlugin
    private var isReleased = false

    init(plugin: any TranscriptionEnginePlugin) {
        self.plugin = plugin
    }

    func takePluginForRelease() -> (any TranscriptionEnginePlugin)? {
        lock.withLock {
            guard !isReleased else { return nil }
            isReleased = true
            return plugin
        }
    }
}

@MainActor
final class ModelManagerService: ObservableObject {
    struct LiveTranscriptionSessionHandle: Sendable {
        let providerId: String
        let session: any LiveTranscriptionSession
        fileprivate let autoUnloadProtectionLease: AutoUnloadProtectionLease
        fileprivate let cloudModelOverridePlugin: (any TranscriptionEnginePlugin)?
        fileprivate let cloudModelOverrideRestoreId: String?
        /// The language the session translates into, for engines with a choice of target.
        fileprivate var translationTarget: String? = nil
    }

    private final class AutoUnloadTarget {
        weak var plugin: NSObject?

        init(plugin: NSObject) {
            self.plugin = plugin
        }
    }

    private enum PluginRestoreResult {
        case unavailable
        case configured
        case failed(String)
    }

    private enum PluginRestoreWaitResult {
        case configured
        case failed(String)
        case timedOut(activity: PluginSettingsActivity?)
    }

    @Published private(set) var selectedProviderId: String?
    /// True while the dictation engine is still loading its model during a recording or
    /// its transcription, so the indicator can say why nothing happens yet.
    @Published private(set) var isDictationModelLoading = false

    @Published var autoUnloadSeconds: Int {
        didSet {
            UserDefaults.standard.set(autoUnloadSeconds, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
            cancelAutoUnloadTimer()
            scheduleAutoUnloadIfNeeded()
        }
    }

    private var autoUnloadTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var autoUnloadTargets: [ObjectIdentifier: AutoUnloadTarget] = [:]
    private var autoUnloadDiagnostics: [ObjectIdentifier: ModelAutoUnloadDiagnosticsSnapshot.Entry] = [:]
    private var autoUnloadUsageCounts: [ObjectIdentifier: Int] = [:]
    var hasProtectedEngineUse: Bool { autoUnloadUsageCounts.values.contains { $0 > 0 } }
    private var cancellables = Set<AnyCancellable>()
    private var pluginConfiguredWaitAttempts = 300
    private var pluginRestoreBusyWaitAttempts = 5_700
    private var pluginConfiguredPollInterval: Duration = .milliseconds(100)
    /// A warm model loads in well under a second; reporting that would only flash a label.
    private var dictationModelLoadingRevealDelay: Duration = .milliseconds(750)
    /// The user's preferred macOS languages in order; see `spokenLanguageSelection`.
    var preferredLanguages: () -> [String] = { Locale.preferredLanguages }

    private var passiveRestoreSelection: (providerId: String, instance: ObjectIdentifier)?
    private var dictationPrewarm: (key: ObjectIdentifier, plugin: any TranscriptionEnginePlugin)? {
        didSet { dictationEngineId.send(dictationPrewarm?.plugin.providerId) }
    }
    /// The engine of the dictation that records or transcribes, from its start until its
    /// transcript is done. Not published, so a dictation does not redraw views of this object.
    private let dictationEngineId = CurrentValueSubject<String?, Never>(nil)
    /// The model override of that dictation, if it has one.
    private var dictationModelOverride: String?
    /// Keeps a local engine on one model while a transcription uses it; see `EngineModelUseLock`.
    private let engineModelUse = EngineModelUseLock()
    /// The latest model picked per engine and how many picks there were, so a restore after a
    /// switch asks for a model picked since instead of the previous one.
    private var modelSelections: [String: (count: Int, modelId: String)] = [:]
    /// The switches that holds keep, by hold; see `EngineModelHold`.
    private var heldSwitches: [ObjectIdentifier: HeldSwitch] = [:]
    private var dictationModelLoadMonitor: Task<Void, Never>?
    private let providerKey = UserDefaultsKeys.selectedEngine
    private let modelKey = UserDefaultsKeys.selectedModelId

    init() {
        self.autoUnloadSeconds = ModelAutoUnloadPolicy.effectiveSeconds()
        self.selectedProviderId = UserDefaults.standard.string(forKey: providerKey)
        // A temporary fallback belongs to the session that chose it.
        PluginManager.temporaryFallbackEngine.withLock { $0 = nil }
    }

    #if DEBUG
    func setPluginRestoreWaitConfigurationForTesting(
        initialAttempts: Int,
        busyAttempts: Int,
        pollInterval: Duration
    ) {
        pluginConfiguredWaitAttempts = max(0, initialAttempts)
        pluginRestoreBusyWaitAttempts = max(0, busyAttempts)
        pluginConfiguredPollInterval = pollInterval
    }

    func setDictationModelLoadingRevealDelayForTesting(_ delay: Duration) {
        dictationModelLoadingRevealDelay = delay
    }
    #endif

    // MARK: - Managed settings

    /// The engine a transcription uses: the enforced pair's engine, otherwise the requested engine or
    /// the selected one. An enforced pair that cannot be used yields nil, and the readiness check
    /// names the reason; it never falls back to another engine.
    func effectiveEngineId(_ requested: String?) -> String? {
        if let enforced = PluginManager.shared?.enforcedTranscriptionResolution {
            return enforced.resolvedProviderId
        }
        return requested ?? selectedProviderId
    }

    /// A workflow's or request's model override, which an enforced pair replaces with its model.
    func effectiveModelOverride(_ requested: String?) -> String? {
        PluginManager.shared?.enforcedTranscriptionResolution == nil ? requested : nil
    }

    // MARK: - Public API

    var isModelReady: Bool {
        isTranscriptionEngineReady(engineOverrideId: nil)
    }

    /// Whether the engine a dictation uses is ready without restoring its model first.
    func isTranscriptionEngineReady(engineOverrideId: String?) -> Bool {
        guard let providerId = effectiveEngineId(engineOverrideId) else { return false }
        return PluginManager.shared.transcriptionEngine(for: providerId)?.isConfigured ?? false
    }

    /// True when the selected engine plugin exists. The actual model readiness check
    /// happens in transcribe() which handles restoration via triggerRestoreModel().
    var canTranscribe: Bool {
        transcriptionReadinessError(providerId: selectedProviderId) == nil
    }

    /// Explains why the given engine cannot start a transcription, before any model preparation.
    /// Returns nil when the engine exists and is usable; model readiness is checked in transcribe().
    func transcriptionReadinessError(providerId: String?) -> TranscriptionEngineError? {
        if let reason = PluginManager.shared?.enforcedTranscriptionResolution?.unavailableReason {
            return .managedPolicyRefused(engineName: nil, reason: reason)
        }
        guard let providerId else { return .noEngineSelected }
        if let refusal = PluginManager.shared.transcriptionPolicyRefusal(forProviderId: providerId) {
            let name = PluginManager.shared.installedTranscriptionPlugin(for: providerId)?.manifest.name
            return .managedPolicyRefused(engineName: name, reason: refusal)
        }
        guard let engine = PluginManager.shared.transcriptionEngine(for: providerId) else {
            return .engineUnavailable(engineName: nil, reason: String(localized: "It is not installed or is disabled."))
        }
        let authStatus = transcriptionAuthStatus(for: engine)
        guard authStatus.isAvailable else {
            return .engineUnavailable(engineName: engine.providerDisplayName, reason: authStatus.unavailableReason)
        }
        if lacksDownloadedModel(engine) {
            return .engineUnavailable(engineName: engine.providerDisplayName, reason: String(localized: "It has no downloaded model."))
        }
        return nil
    }

    var activeEngineName: String? {
        guard let providerId = selectedProviderId else { return nil }
        return PluginManager.shared.transcriptionEngine(for: providerId)?.providerDisplayName
    }

    /// The saved default engine while dictation cannot use it.
    struct UnavailableSavedEngine: Equatable {
        let providerId: String
        /// Nil while the engine's plugin is not loaded, as during an update.
        let displayName: String?
    }

    /// The engine that file transcription, Recovery, the Recorder, watch folders and
    /// the Speakers page use when they have no engine of their own: the engine
    /// dictation uses right now. That is a temporary fallback while the saved engine
    /// is unavailable (#1533), and the enforced engine under managed settings.
    /// Nil while that engine cannot start a transcription, as when the saved engine
    /// stays selected without a downloaded model and no other engine can stand in.
    /// An engine that is still loading its model counts as available.
    var defaultEngine: TranscriptionEnginePlugin? {
        guard let manager = PluginManager.shared,
              let providerId = effectiveEngineId(nil),
              let engine = manager.transcriptionEngine(for: providerId),
              transcriptionReadinessError(providerId: providerId) == nil else { return nil }
        return engine
    }

    /// The saved default engine while dictation runs on a temporary fallback or on no
    /// engine because the saved one is unavailable (#1533). Nil while dictation uses
    /// the saved engine, when none is saved, and while managed settings decide.
    var unavailableSavedEngine: UnavailableSavedEngine? {
        guard PluginManager.shared?.enforcedTranscriptionResolution == nil,
              let savedProviderId = UserDefaults.standard.string(forKey: providerKey),
              !savedProviderId.isEmpty,
              savedProviderId != selectedProviderId else { return nil }
        return UnavailableSavedEngine(
            providerId: savedProviderId,
            displayName: PluginManager.shared?.transcriptionEngine(for: savedProviderId)?.providerDisplayName
        )
    }

    var selectedModelId: String? {
        guard let providerId = selectedProviderId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else { return nil }
        return plugin.selectedModelId
    }

    func selectedModelId(for providerId: String?) -> String? {
        guard let providerId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else { return nil }
        return plugin.selectedModelId
    }

    func resolvedModelId(engineOverrideId: String? = nil, cloudModelOverride: String? = nil) -> String? {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        if let cloudModelOverride {
            return cloudModelOverride
        }
        let providerId = effectiveEngineId(engineOverrideId)
        return selectedModelId(for: providerId)
    }

    var activeModelName: String? {
        guard let providerId = selectedProviderId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else { return nil }
        return Self.activeModelName(for: plugin)
    }

    static func activeModelName(for plugin: any TranscriptionEnginePlugin) -> String? {
        if let selectedId = plugin.selectedModelId {
            if let model = plugin.modelCatalog.first(where: { $0.id == selectedId }) {
                return model.displayName
            }
            return plugin.providerDisplayName
        }

        if plugin.isConfigured {
            return plugin.providerDisplayName
        }

        return nil
    }

    func selectProvider(_ providerId: String) {
        PluginManager.temporaryFallbackEngine.withLock { $0 = nil }
        // The user's choice is saved as usual; an enforced pair keeps deciding the engine in use.
        selectedProviderId = PluginManager.shared?.enforcedTranscriptionResolution == nil ? providerId : effectiveEngineId(nil)
        UserDefaults.standard.set(providerId, forKey: providerKey)
        reconcilePassiveModelRestore()
    }

    func clearProviderSelection() {
        PluginManager.temporaryFallbackEngine.withLock { $0 = nil }
        selectedProviderId = nil
        UserDefaults.standard.removeObject(forKey: providerKey)
        passiveRestoreSelection = nil
    }

    func selectModel(_ providerId: String, modelId: String) {
        selectProvider(providerId)
        noteModelSelection(modelId, of: providerId)
        PluginManager.shared.transcriptionEngine(for: providerId)?.selectModel(modelId)
    }

    /// Picks a model for an engine without making that engine the saved
    /// choice, for the engine that is in use, which may be a temporary fallback.
    func selectModel(_ modelId: String, of providerId: String) {
        noteModelSelection(modelId, of: providerId)
        PluginManager.shared.transcriptionEngine(for: providerId)?.selectModel(modelId)
        objectWillChange.send()
    }

    func loadModel(_ providerId: String, modelId: String) async throws {
        guard let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else {
            throw ModelLifecycleError.engineNotFound(providerId)
        }
        let catalog = plugin.modelCatalog
        guard catalog.isEmpty || catalog.contains(where: { $0.id == modelId }) else {
            throw ModelLifecycleError.modelNotFound(engineId: providerId, modelId: modelId)
        }
        noteModelSelection(modelId, of: providerId)

        // A configured runtime can coexist with an import. Still deliver an
        // explicit request so the plugin can supersede that pending operation.
        if pluginSettingsActivity(plugin) == nil, pluginConfiguredState(
            plugin,
            selectedModelId: modelId,
            stopOnMismatchedSelection: true
        ) == true {
            selectProvider(providerId)
            PluginManager.shared.notifyPluginStateChanged()
            return
        }

        let preferredRestoreSelector = NSSelectorFromString("triggerRestoreModelForModel:")
        let genericRestoreSelector = NSSelectorFromString("triggerRestoreModel")
        let object = plugin as? NSObject
        var initiatedLoad = false
        var requiresRequestedModelIdentity = false

        if let object, object.responds(to: preferredRestoreSelector) {
            _ = object.perform(preferredRestoreSelector, with: modelId as NSString)
            initiatedLoad = true
            requiresRequestedModelIdentity = true
        } else {
            plugin.selectModel(modelId)
            await Task.yield()

            if pluginConfiguredState(
                plugin,
                selectedModelId: plugin.selectedModelId == nil ? nil : modelId,
                stopOnMismatchedSelection: true
            ) == true {
                selectProvider(providerId)
                PluginManager.shared.notifyPluginStateChanged()
                return
            }

            if pluginSettingsActivity(plugin) != nil {
                initiatedLoad = true
            } else if let object, object.responds(to: genericRestoreSelector) {
                _ = object.perform(genericRestoreSelector)
                initiatedLoad = true
            }
        }

        guard initiatedLoad else {
            throw ModelLifecycleError.loadUnsupported(providerId)
        }

        let identityCheckModelId = requiresRequestedModelIdentity || plugin.selectedModelId != nil
            ? modelId
            : nil
        switch await waitForPluginRestoreConfigured(
            plugin,
            selectedModelId: identityCheckModelId
        ) {
        case .configured:
            selectProvider(providerId)
            PluginManager.shared.notifyPluginStateChanged()
        case .failed(let message):
            throw TranscriptionEngineError.modelLoadFailed(message)
        case .timedOut(let activity):
            if let activity {
                throw TranscriptionEngineError.modelLoadFailed(
                    Self.restoreTimeoutMessage(activity: activity)
                )
            }
            throw ModelLifecycleError.loadUnsupported(providerId)
        }
    }

    /// Starts loading `modelId`, downloading it when needed, without waiting for the
    /// load and without selecting the engine, unlike `loadModel(_:modelId:)`. Callers that
    /// show progress follow the plugin's settings activity. Returns false when the plugin
    /// cannot load a model on request.
    @discardableResult
    func startModelLoad(_ modelId: String, of engine: TranscriptionEnginePlugin) -> Bool {
        let selector = NSSelectorFromString("triggerRestoreModelForModel:")
        guard let object = engine as? NSObject, object.responds(to: selector) else { return false }
        _ = object.perform(selector, with: modelId as NSString)
        return true
    }

    @discardableResult
    func unloadModel(_ providerId: String) throws -> String? {
        guard let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else {
            throw ModelLifecycleError.engineNotFound(providerId)
        }
        guard let object = plugin as? NSObject else {
            throw ModelLifecycleError.unloadUnsupported(providerId)
        }
        let unloadSelector = NSSelectorFromString("triggerAutoUnload")
        guard object.responds(to: unloadSelector) else {
            throw ModelLifecycleError.unloadUnsupported(providerId)
        }

        let modelId = plugin.modelCatalog.first(where: { $0.loaded == true })?.id
            ?? plugin.selectedModelId
        _ = object.perform(unloadSelector)
        guard !plugin.isConfigured else {
            throw ModelLifecycleError.unloadFailed(providerId)
        }
        PluginManager.shared.notifyPluginStateChanged()
        return modelId
    }

    func observePluginManager() {
        PluginManager.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.restoreProviderSelection()
                self.scheduleAutoUnloadIfNeeded()
                self.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    var supportsTranslation: Bool {
        guard let providerId = selectedProviderId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else { return false }
        return plugin.supportsTranslation
    }

    var supportsStreaming: Bool {
        guard let providerId = selectedProviderId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else { return false }
        return plugin.supportsStreaming
    }

    func supportsLiveTranscriptionSession(engineOverrideId: String? = nil, cloudModelOverride: String? = nil) -> Bool {
        guard let providerId = effectiveEngineId(engineOverrideId),
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else {
            return false
        }
        return plugin.liveTranscriptionPlugin(forModelId: effectiveModelOverride(cloudModelOverride)) != nil
    }

    /// Whether the engine sends audio to its vendor's service, as its manifest declares.
    /// Engines with a user-configured endpoint do not count.
    func isCloudTranscriptionEngine(_ providerId: String) -> Bool {
        guard let manifest = PluginManager.shared?.loadedTranscriptionPlugin(for: providerId)?.manifest else {
            return false
        }
        if let locality = manifest.resolvedLocality {
            return locality == .cloud
        }
        return manifest.resolvedHosting == .cloud
    }

    /// Whether the engine declares that no audio it receives leaves the Mac.
    func isLocalTranscriptionEngine(_ providerId: String) -> Bool {
        PluginManager.shared?.loadedTranscriptionPlugin(for: providerId)?.manifest.resolvedLocality == .local
    }

    /// Whether a live preview that follows this engine would upload the last seconds of audio
    /// to a cloud service again every few seconds, because the model has no live session.
    func livePreviewReuploadsCloudAudio(engineOverrideId: String? = nil, cloudModelOverride: String? = nil) -> Bool {
        guard let providerId = effectiveEngineId(engineOverrideId) else { return false }
        return isCloudTranscriptionEngine(providerId)
            && !supportsLiveTranscriptionSession(engineOverrideId: providerId, cloudModelOverride: cloudModelOverride)
    }

    func usesMeteredStreamingFallback(engineOverrideId: String? = nil) -> Bool {
        guard let providerId = effectiveEngineId(engineOverrideId),
              let loadedPlugin = PluginManager.shared.loadedTranscriptionPlugin(for: providerId) else {
            return false
        }
        return loadedPlugin.manifest.requiresAPIKey == true
    }

    func allowsTranscriptPreviewFallback(
        engineOverrideId: String? = nil,
        selectedProviderId: String? = nil,
        cloudModelOverride: String? = nil
    ) -> Bool {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        guard let providerId = effectiveEngineId(engineOverrideId ?? selectedProviderId),
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else {
            return false
        }
        guard let policy = plugin as? any TranscriptPreviewFallbackPolicyProviding else {
            return true
        }
        guard plugin.liveTranscriptionPlugin(forModelId: cloudModelOverride) != nil else {
            // Keep batch-only engines' and models' policy checks free of model-load side effects.
            return policy.allowsTranscriptPreviewFallback
        }

        // A failed live session already restored the default model. Evaluate the
        // preview policy for the model that fallback transcription would use.
        let modelOverride = applyCloudModelOverride(plugin: plugin, override: cloudModelOverride)
        defer { restoreCloudModelOverride(plugin: plugin, previousId: modelOverride.restoreId) }
        return policy.allowsTranscriptPreviewFallback
    }

    /// Whether the dictation engine opted in to delivering its final result through a
    /// live session, so dictation should stream even when no transcript preview is shown.
    /// Whether the dictation engine's live session reports turn ends, so a dictation that stops
    /// after silence keeps it open even when no transcript preview is shown.
    func reportsLiveTranscriptionTurnEnds(
        engineOverrideId: String? = nil,
        selectedProviderId: String? = nil,
        cloudModelOverride: String? = nil
    ) -> Bool {
        let modelId = effectiveModelOverride(cloudModelOverride)
        guard let providerId = effectiveEngineId(engineOverrideId ?? selectedProviderId),
              let engine = PluginManager.shared.transcriptionEngine(for: providerId),
              engine.liveTranscriptionPlugin(forModelId: modelId) != nil else {
            return false
        }
        return engine.reportsLiveTranscriptionTurnEnds(forModel: modelId)
    }

    func prefersLiveSessionForDictation(engineOverrideId: String? = nil, selectedProviderId: String? = nil) -> Bool {
        guard let providerId = effectiveEngineId(engineOverrideId ?? selectedProviderId),
              PluginManager.shared.transcriptionEngine(for: providerId)?.liveTranscriptionPlugin(forModelId: nil) != nil,
              let loadedPlugin = PluginManager.shared.loadedTranscriptionPlugin(for: providerId) else {
            return false
        }
        return loadedPlugin.manifest.supportsCapability(.liveDictation)
    }

    func transcriptionAuthStatus(for engine: TranscriptionEnginePlugin) -> PluginAuthRoleStatus {
        // Legacy plugins may use isConfigured for loaded-model state, so absence of the
        // optional auth-role protocol should not make auto-unloaded local engines unselectable.
        PluginAuthRoleStatusResolver.status(
            for: engine,
            role: .transcription,
            legacyIsConfigured: true
        )
    }

    func transcriptionAuthStatus(for providerId: String?) -> PluginAuthRoleStatus? {
        guard let providerId,
              let engine = PluginManager.shared.transcriptionEngine(for: providerId) else {
            return nil
        }
        return transcriptionAuthStatus(for: engine)
    }

    func canUseForTranscription(_ engine: TranscriptionEnginePlugin) -> Bool {
        transcriptionAuthStatus(for: engine).isAvailable
    }

    /// A local engine whose plugin has no downloaded model left, and none
    /// loaded, cannot transcribe until a model is downloaded again (#1559).
    /// Its plugin stays enabled, so authentication alone still reports it
    /// as available. An engine a bundle exposes next to its main one has its
    /// models managed by that bundle, unless it manages them itself.
    func lacksDownloadedModel(_ engine: TranscriptionEnginePlugin) -> Bool {
        guard !engine.isConfigured, let modelManager = downloadedModelManager(for: engine) else { return false }
        return modelManager.downloadedModels.isEmpty
    }

    /// Models of the engine whose files are on disk, as its plugin reports them. Empty
    /// when the plugin does not report downloaded models.
    func downloadedModelIds(of engine: TranscriptionEnginePlugin) -> Set<String> {
        Set(downloadedModelManager(for: engine)?.downloadedModels.map(\.id) ?? [])
    }

    private func downloadedModelManager(for engine: TranscriptionEnginePlugin) -> (any PluginDownloadedModelManaging)? {
        (engine as? any PluginDownloadedModelManaging)
            ?? (PluginManager.shared?.loadedTranscriptionPlugin(for: engine.providerId)?.instance
                as? any PluginDownloadedModelManaging)
    }

    func canPrepareForTranscription(_ engine: TranscriptionEnginePlugin) -> Bool {
        guard !lacksDownloadedModel(engine) else { return false }
        let isAppleSpeech = engine.providerId == AppleSpeechModelSelection.providerId
        let hasPreparationFallback = isAppleSpeech
            && (engine.selectedModelId != nil || !engine.modelCatalog.isEmpty)
        let pluginId = isAppleSpeech
            ? nil
            : PluginManager.shared?.loadedTranscriptionPlugin(for: engine.providerId)?.manifest.id
        let hasPersistedRestorableModel = pluginId.map {
            TranscriptionEngineReadiness.hasPersistedRestorableModel(pluginId: $0)
        } ?? false
        // A transient model is not persisted; the plugin restores it on first use all the same.
        let hasTransientModel = (engine as? any TransientModelSelectionProviding)?.transientModelId != nil

        return TranscriptionEngineReadiness.engineIsReadyOrRestorable(
            authAvailable: canUseForTranscription(engine),
            isConfigured: engine.isConfigured,
            hasPersistedRestorableModel: hasPersistedRestorableModel || hasTransientModel,
            hasPreparationFallback: hasPreparationFallback
        )
    }

    /// Whether a transcription can run on this model, or without one on the engine's own model,
    /// with nothing to download first. An unloaded local model counts when it is on this Mac.
    /// Plugins load a requested model with downloads allowed, so an engine that does not report
    /// which models are downloaded only counts for the model it loaded last.
    func canPrepareWithoutDownload(_ engine: TranscriptionEnginePlugin, modelId: String?) -> Bool {
        guard canUseForTranscription(engine), !lacksDownloadedModel(engine) else { return false }
        if let modelId, let isDownloaded = engine.modelCatalog.first(where: { $0.id == modelId })?.downloaded {
            return isDownloaded
        }
        if engine.isConfigured { return true }
        if modelId == nil, (engine as? any TransientModelSelectionProviding)?.transientModelId != nil { return true }
        guard let pluginId = PluginManager.shared?.loadedTranscriptionPlugin(for: engine.providerId)?.manifest.id,
              let loadedModelId = TranscriptionEngineReadiness.persistedRestorableModelId(pluginId: pluginId) else {
            return false
        }
        let restoredModelId = engine.currentModelId(for: loadedModelId)
        if let modelId { return engine.currentModelId(for: modelId) == restoredModelId }
        // Without a requested model the engine loads this one, and downloads it if its files are gone.
        return engine.modelCatalog.first { $0.id == restoredModelId }?.downloaded ?? true
    }

    /// Resolve display name for a given engine/model override combination
    func resolvedModelDisplayName(engineOverrideId: String? = nil, cloudModelOverride: String? = nil) -> String? {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        let providerId = effectiveEngineId(engineOverrideId)
        guard let providerId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else { return nil }

        if let modelId = cloudModelOverride,
           let model = plugin.modelCatalog.first(where: { $0.id == modelId })
            ?? plugin.transcriptionModels.first(where: { $0.id == modelId }) {
            return model.displayName
        }
        if let selectedId = plugin.selectedModelId,
           let model = plugin.modelCatalog.first(where: { $0.id == selectedId })
            ?? plugin.transcriptionModels.first(where: { $0.id == selectedId }) {
            return model.displayName
        }
        return plugin.providerDisplayName
    }

    /// Re-validate provider selection after plugins have been loaded.
    /// If the selected plugin is missing, fall back to the first available engine.
    /// Runs at launch and on every plugin manager change, including the moments
    /// while a plugin is being installed or reloaded. A fallback chosen then only
    /// lasts until the saved engine is usable again; it never replaces the saved
    /// choice, which used to switch dictation to another engine for good (#1533).
    /// Only another local engine stands in for a local one, so audio that the user
    /// keeps on this Mac never goes to a cloud service instead.
    func restoreProviderSelection() {
        defer { reconcilePassiveModelRestore() }
        if applyEnforcedTranscriptionPair() {
            return
        }
        endTransientModelSelections()
        restoreModelsRetainedFromEnforcedPair()
        applyRecommendedTranscriptionPairIfNeeded()
        let savedProviderId = UserDefaults.standard.string(forKey: providerKey)
        let needsLocalEngine = savedProviderId.map(savedEngineIsLocal) ?? false

        if let savedProviderId, isUsableForTranscription(savedProviderId) {
            PluginManager.temporaryFallbackEngine.withLock { $0 = nil }
            if selectedProviderId != savedProviderId {
                selectedProviderId = savedProviderId
            }
            return
        }
        if let providerId = selectedProviderId, isUsableForTranscription(providerId),
           !needsLocalEngine || isLocalTranscriptionEngine(providerId) {
            return
        }

        let engines = PluginManager.shared.transcriptionEngines.filter {
            !needsLocalEngine || isLocalTranscriptionEngine($0.providerId)
        }
        let fallback = engines.first(where: { $0.isConfigured && canUseForTranscription($0) })
            ?? engines.first(where: { canUseForTranscription($0) && !lacksDownloadedModel($0) })
        guard let fallback else {
            PluginManager.temporaryFallbackEngine.withLock { $0 = nil }
            // A saved engine that only lacks a downloaded model stays in use, so
            // dictation can tell that its model is missing. So does a local engine
            // without a local stand-in, so dictation can tell why it is unavailable.
            if let savedProviderId,
               let savedEngine = PluginManager.shared.transcriptionEngine(for: savedProviderId),
               needsLocalEngine || lacksDownloadedModel(savedEngine) {
                selectedProviderId = savedProviderId
            } else {
                selectedProviderId = nil
            }
            passiveRestoreSelection = nil
            return
        }

        // While a recommended pair waits to become ready, the fallback stays temporary: saving it
        // would count as the user's choice and keep the recommendation from ever applying.
        if savedProviderId == nil, !isTranscriptionRecommendationPending {
            selectProvider(fallback.providerId)
        } else {
            PluginManager.temporaryFallbackEngine.withLock { $0 = fallback.providerId }
            selectedProviderId = fallback.providerId
        }
    }

    /// Whether the saved engine keeps audio on this Mac. An engine whose plugin is
    /// not loaded, as during an update, cannot tell, so the last known answer counts.
    private func savedEngineIsLocal(_ providerId: String) -> Bool {
        let defaults = UserDefaults.standard
        let wasLocal = defaults.string(forKey: UserDefaultsKeys.selectedLocalEngine) == providerId
        guard PluginManager.shared.loadedTranscriptionPlugin(for: providerId) != nil else { return wasLocal }
        let isLocal = isLocalTranscriptionEngine(providerId)
        if isLocal != wasLocal {
            defaults.set(isLocal ? providerId : nil, forKey: UserDefaultsKeys.selectedLocalEngine)
        }
        return isLocal
    }

    private var isTranscriptionRecommendationPending: Bool {
        UserDefaults.standard.string(forKey: providerKey) == nil
            && !UserDefaults.standard.bool(forKey: UserDefaultsKeys.managedTranscriptionRecommendationApplied)
            && PluginManager.shared?.selectionPolicy.recommendedTranscription != nil
    }

    /// Selects the enforced pair's engine in memory and its model in the plugin. Returns false when
    /// no pair is enforced. Never falls back to another engine.
    private func applyEnforcedTranscriptionPair() -> Bool {
        guard let enforced = PluginManager.shared?.enforcedTranscriptionResolution else { return false }
        PluginManager.temporaryFallbackEngine.withLock { $0 = nil }
        guard case .resolved(let providerId, let modelId) = enforced else {
            endTransientModelSelections()
            if selectedProviderId != nil {
                selectedProviderId = nil
            }
            passiveRestoreSelection = nil
            return true
        }
        endTransientModelSelections(except: providerId)
        if selectedProviderId != providerId {
            selectedProviderId = providerId
        }
        guard let engine = PluginManager.shared.transcriptionEngine(for: providerId) else { return true }
        if let transientEngine = engine as? any TransientModelSelectionProviding {
            // The plugin uses the model without saving it and returns to the user's selection
            // when the selection ends, so nothing is retained here.
            if transientEngine.transientModelId?.caseInsensitiveCompare(modelId) != .orderedSame {
                transientEngine.beginTransientModelSelection(modelId)
            }
            resolveRetainedModel(of: transientEngine)
        } else if engine.selectedModelId?.caseInsensitiveCompare(modelId) != .orderedSame {
            var retained = Self.retainedModels()
            if retained[providerId] == nil {
                // Retained before changing anything; an empty value means the plugin had none selected.
                retained[providerId] = engine.selectedModelId ?? ""
                UserDefaults.standard.set(retained, forKey: UserDefaultsKeys.managedTranscriptionModelRetention)
            }
            engine.selectModel(modelId)
        }
        return true
    }

    /// Ends the transient selections of engines the enforced pair no longer names. Engines of
    /// plugins that were turned off or reloaded lost theirs when they were deactivated.
    private func endTransientModelSelections(except providerId: String? = nil) {
        guard let manager = PluginManager.shared else { return }
        for plugin in manager.loadedPlugins where plugin.isEnabled {
            var engines: [TranscriptionEnginePlugin] = []
            if let engine = plugin.instance as? TranscriptionEnginePlugin {
                engines.append(engine)
            }
            if let expanded = plugin.instance as? AdditionalTranscriptionEnginesProviding {
                engines.append(contentsOf: expanded.additionalTranscriptionEngines)
            }
            for case let engine as any TransientModelSelectionProviding in engines
            where engine.providerId != providerId && engine.transientModelId != nil {
                engine.endTransientModelSelection()
            }
        }
    }

    /// An engine that now uses a transient selection may still have a model retained by the
    /// earlier approach, which saved the enforced model as the user's selection. Selecting the
    /// retained model during the transient selection saves it again without using it. An empty
    /// entry meant no model was selected; that saved state cannot be cleared, as before.
    private func resolveRetainedModel(of engine: any TransientModelSelectionProviding) {
        var retained = Self.retainedModels()
        guard engine.transientModelId != nil,
              let modelId = retained.removeValue(forKey: engine.providerId) else { return }
        if !modelId.isEmpty {
            engine.selectModel(modelId)
        }
        UserDefaults.standard.set(retained, forKey: UserDefaultsKeys.managedTranscriptionModelRetention)
    }

    /// Gives each engine back the model the user had before an enforced pair, once the engine is
    /// available again. Entries for unavailable engines wait for a later pass.
    private func restoreModelsRetainedFromEnforcedPair() {
        var retained = Self.retainedModels()
        guard !retained.isEmpty else { return }
        for (providerId, modelId) in retained {
            guard let engine = PluginManager.shared.transcriptionEngine(for: providerId) else { continue }
            // An empty value means the engine had no model selected. Without a transient
            // selection plugins cannot clear a selection, so the enforced model stays selected then.
            if !modelId.isEmpty {
                engine.selectModel(modelId)
            }
            retained.removeValue(forKey: providerId)
        }
        UserDefaults.standard.set(retained, forKey: UserDefaultsKeys.managedTranscriptionModelRetention)
    }

    private static func retainedModels() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: UserDefaultsKeys.managedTranscriptionModelRetention) as? [String: String] ?? [:]
    }

    /// A recommended pair becomes the initial selection of a profile that never chose an engine,
    /// once, and only when its engine and model are ready.
    private func applyRecommendedTranscriptionPairIfNeeded() {
        guard UserDefaults.standard.string(forKey: providerKey) == nil,
              !UserDefaults.standard.bool(forKey: UserDefaultsKeys.managedTranscriptionRecommendationApplied),
              let manager = PluginManager.shared,
              let recommended = manager.selectionPolicy.recommendedTranscription,
              case .resolved(let providerId, let modelId) = manager.resolveTranscriptionPair(recommended),
              let engine = manager.transcriptionEngine(for: providerId),
              // Not ready yet: leave the plugin's selection alone and try again on a later pass.
              isReadyForRecommendation(engine, modelId: modelId) else { return }
        UserDefaults.standard.set(true, forKey: UserDefaultsKeys.managedTranscriptionRecommendationApplied)
        if engine.selectedModelId != modelId {
            engine.selectModel(modelId)
        }
        selectProvider(providerId)
    }

    /// Whether a recommended model can be used as it is, judged without selecting it: selecting a
    /// local model loads it, which a check repeated on every plugin change must not do.
    private func isReadyForRecommendation(_ engine: TranscriptionEnginePlugin, modelId: String) -> Bool {
        guard canUseForTranscription(engine) else { return false }
        let modelManager = (engine as? any PluginDownloadedModelManaging)
            ?? (PluginManager.shared?.loadedTranscriptionPlugin(for: engine.providerId)?.instance
                as? any PluginDownloadedModelManaging)
        guard let modelManager else { return true }
        return modelManager.downloadedModels.contains { $0.id.caseInsensitiveCompare(modelId) == .orderedSame }
    }

    private func isUsableForTranscription(_ providerId: String) -> Bool {
        guard let engine = PluginManager.shared.transcriptionEngine(for: providerId) else { return false }
        return canUseForTranscription(engine) && !lacksDownloadedModel(engine)
    }

    /// Activation hydrates auth and profiles before selection can be reconciled.
    /// Notify the selected runtime afterwards, including in-session fallback and reloads.
    /// Readiness notifications for the same selection must not retry a failed restore.
    private func reconcilePassiveModelRestore() {
        guard let providerId = selectedProviderId,
              let manager = PluginManager.shared,
              let engine = manager.transcriptionEngine(for: providerId),
              let plugin = manager.loadedPlugins.first(where: {
                  $0.isEnabled && $0.isRuntimeLoaded
                      && manager.transcriptionProviderIds(exposedBy: $0.instance).contains(providerId)
              }) else {
            passiveRestoreSelection = nil
            return
        }
        let identity = ObjectIdentifier(plugin.instance)
        guard passiveRestoreSelection?.providerId != providerId
                || passiveRestoreSelection?.instance != identity else { return }
        guard canUseForTranscription(engine), !lacksDownloadedModel(engine) else { return }
        passiveRestoreSelection = (providerId, identity)
        if let restoreProvider = plugin.instance as? any PassiveModelRestoreProviding {
            LaunchSignposts.signposter.emitEvent("Model.passiveRestoreRequested")
            restoreProvider.requestPassiveModelRestore()
        }
    }

    // MARK: - Transcription

    /// Apply a one-shot cloud model override without persisting the default.
    ///
    /// Returns the previous selection plus the model id that should be restored after the
    /// transcription call completes. A nil restore id means either no override was applied or
    /// the plugin had no previous selection to restore to. Callers must pair this with
    /// `restoreCloudModelOverride` inside a `defer` so the original selection is restored even
    /// on throw.
    private func applyCloudModelOverride(
        plugin: any TranscriptionEnginePlugin,
        override: String?
    ) -> (restoreId: String?, previousId: String?) {
        guard let override else { return (nil, nil) }
        let previousId = plugin.selectedModelId
        if previousId != override || !plugin.isConfigured {
            plugin.selectModel(override)
        }
        // If the plugin had no previous selection we can't express "unselect" through the SDK,
        // so the override stays in place. For configured plugins selectedModelId is normally set.
        guard let previousId, previousId != override else {
            return (nil, previousId)
        }
        return (previousId, previousId)
    }

    private func restoreCloudModelOverride(
        plugin: any TranscriptionEnginePlugin,
        previousId: String?
    ) {
        guard let previousId else { return }
        plugin.selectModel(previousId)
    }

    private func restoreCloudModelOverride(for handle: LiveTranscriptionSessionHandle) {
        guard let plugin = handle.cloudModelOverridePlugin else { return }
        restoreCloudModelOverride(plugin: plugin, previousId: handle.cloudModelOverrideRestoreId)
    }

    nonisolated private static func makeAudioData(from audioSamples: [Float]) async -> AudioData {
        let wavData = await Task.detached(priority: .userInitiated) {
            WavEncoder.encode(audioSamples)
        }.value

        return AudioData(
            samples: audioSamples,
            wavData: wavData,
            duration: Double(audioSamples.count) / 16000.0
        )
    }

    func createLiveTranscriptionSession(
        language: String?,
        task: TranscriptionTask,
        engineOverrideId: String? = nil,
        cloudModelOverride: String? = nil,
        prompt: String? = nil,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        turnEndHandler: (@Sendable () -> Void)? = nil,
        allowsDictationContext: Bool = false,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> LiveTranscriptionSessionHandle? {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        return try await createLiveTranscriptionSession(
            languageSelection: language.map(LanguageSelection.exact) ?? .auto,
            task: task,
            engineOverrideId: engineOverrideId,
            cloudModelOverride: cloudModelOverride,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            turnEndHandler: turnEndHandler,
            allowsDictationContext: allowsDictationContext,
            onProgress: onProgress
        )
    }

    /// `turnEndHandler` is called when the session's engine heard the speaker finish a turn;
    /// engines that cannot tell never call it. `allowsDictationContext` marks a dictation into
    /// the focused app, for which an engine may read the text field it goes into; it does not
    /// apply under a cloud text restriction.
    func createLiveTranscriptionSession(
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        engineOverrideId: String? = nil,
        cloudModelOverride: String? = nil,
        prompt: String? = nil,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        turnEndHandler: (@Sendable () -> Void)? = nil,
        allowsDictationContext: Bool = false,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> LiveTranscriptionSessionHandle? {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        try await HistoryRetranscriptionActivity.waitForEngineAvailability()
        let providerId = effectiveEngineId(engineOverrideId)
        guard let providerId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId),
              canUseForTranscription(plugin), !lacksDownloadedModel(plugin) else {
            throw transcriptionReadinessError(providerId: providerId) ?? TranscriptionEngineError.noEngineSelected
        }
        // Dictionary terms are text: under a cloud text restriction they stay off engines that are not local.
        let promptTextAllowed = PluginManager.shared.allowsPromptText(forTranscriptionProviderId: providerId)
        let prompt = promptTextAllowed ? prompt : nil
        let dictionaryTermHints = promptTextAllowed ? dictionaryTermHints : []

        beginAutoUnloadProtectedUse(of: plugin)
        var transfersAutoUnloadProtection = false
        defer {
            if !transfersAutoUnloadProtection {
                endAutoUnloadProtectedUse(of: plugin)
            }
        }

        let preparationSelection = runtimeLanguageSelection(for: languageSelection, plugin: plugin)
        let preparationLanguage = preparationRequestedLanguage(
            for: languageSelection,
            runtimeSelection: preparationSelection,
            plugin: plugin
        )
        let overrideRestoreId = try await prepareEngineForTranscription(
            plugin,
            requestedLanguage: preparationLanguage,
            cloudModelOverride: cloudModelOverride
        )

        guard plugin.isConfigured else {
            restoreCloudModelOverride(plugin: plugin, previousId: overrideRestoreId)
            throw modelNotLoadedError(for: plugin)
        }
        // As for recordings: a saved language the engine does not offer fails instead of
        // reaching the engine as no language, which an English-only engine answers in English.
        do {
            try throwIfSavedLanguageIsNotOffered(languageSelection, by: plugin)
        } catch {
            restoreCloudModelOverride(plugin: plugin, previousId: overrideRestoreId)
            throw error
        }

        // A cloud model override can change the supported languages, so normalize
        // against the model that will actually transcribe.
        let translationTarget = resolvedTranslationTarget(for: task, plugin: plugin)
        let runtimeSelection = translationTarget.map { PluginLanguageSelection(requestedLanguage: $0) }
            ?? runtimeLanguageSelection(for: languageSelection, plugin: plugin)

        // Preparation selected the model that transcribes, so nil asks about that model.
        guard let livePlugin = plugin.liveTranscriptionPlugin(forModelId: nil) else {
            restoreCloudModelOverride(plugin: plugin, previousId: overrideRestoreId)
            return nil
        }

        // The engine reads the handler while it creates the session.
        let takesTurnEndHandler = turnEndHandler.map { livePlugin.setLiveTranscriptionTurnEndHandler($0) } ?? false
        defer {
            if takesTurnEndHandler {
                livePlugin.setLiveTranscriptionTurnEndHandler(nil)
            }
        }
        // The field around the cursor is text too, so a cloud text restriction keeps it local.
        let takesDictationContext = allowsDictationContext && promptTextAllowed
            && livePlugin.setLiveTranscriptionDictationContextAllowed(true)
        defer {
            if takesDictationContext {
                livePlugin.setLiveTranscriptionDictationContextAllowed(false)
            }
        }

        let session: any LiveTranscriptionSession
        do {
            if !runtimeSelection.languageHints.isEmpty,
               !dictionaryTermHints.isEmpty,
               let hintTermPlugin = livePlugin as? LiveLanguageHintDictionaryTermHintTranscriptionCapablePlugin {
                session = try await hintTermPlugin.createLiveTranscriptionSession(
                    languageSelection: runtimeSelection,
                    translate: task == .translate,
                    prompt: prompt,
                    dictionaryTermHints: dictionaryTermHints,
                    onProgress: onProgress
                )
            } else if !runtimeSelection.languageHints.isEmpty,
               let hintPlugin = livePlugin as? LiveLanguageHintTranscriptionCapablePlugin {
                session = try await hintPlugin.createLiveTranscriptionSession(
                    languageSelection: runtimeSelection,
                    translate: task == .translate,
                    prompt: prompt,
                    onProgress: onProgress
                )
            } else if !dictionaryTermHints.isEmpty,
                      let termHintPlugin = livePlugin as? LiveDictionaryTermHintTranscriptionCapablePlugin {
                session = try await termHintPlugin.createLiveTranscriptionSession(
                    language: runtimeSelection.requestedLanguage,
                    translate: task == .translate,
                    prompt: prompt,
                    dictionaryTermHints: dictionaryTermHints,
                    onProgress: onProgress
                )
            } else {
                session = try await livePlugin.createLiveTranscriptionSession(
                    language: runtimeSelection.requestedLanguage,
                    translate: task == .translate,
                    prompt: prompt,
                    onProgress: onProgress
                )
            }
        } catch {
            restoreCloudModelOverride(plugin: plugin, previousId: overrideRestoreId)
            throw error
        }

        let handle = LiveTranscriptionSessionHandle(
            providerId: providerId,
            session: session,
            autoUnloadProtectionLease: AutoUnloadProtectionLease(plugin: plugin),
            cloudModelOverridePlugin: overrideRestoreId == nil ? nil : plugin,
            cloudModelOverrideRestoreId: overrideRestoreId,
            translationTarget: translationTarget
        )
        transfersAutoUnloadProtection = true
        return handle
    }

    func finishLiveTranscriptionSession(
        _ handle: LiveTranscriptionSessionHandle,
        bufferedDuration: Double,
        language: String? = nil,
        languageCandidates: [String] = [],
        task: TranscriptionTask = .transcribe,
        normalizeNumbers: Bool? = nil
    ) async throws -> TranscriptionResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        defer {
            restoreCloudModelOverride(for: handle)
            releaseAutoUnloadProtection(for: handle)
        }

        let result = try await handle.session.finish()
        let processingTime = CFAbsoluteTimeGetCurrent() - startTime

        return TranscriptionNormalizationService.normalizeResult(
            text: result.text,
            detectedLanguage: result.detectedLanguage,
            configuredLanguage: language,
            configuredLanguageCandidates: languageCandidates,
            duration: bufferedDuration,
            processingTime: processingTime,
            engineUsed: handle.providerId,
            segments: Self.transcriptionSegments(from: result.segments),
            task: task,
            translationTarget: handle.translationTarget,
            normalizeNumbers: normalizeNumbers
        )
    }

    func cancelLiveTranscriptionSession(_ handle: LiveTranscriptionSessionHandle) async {
        defer {
            restoreCloudModelOverride(for: handle)
            releaseAutoUnloadProtection(for: handle)
        }
        await handle.session.cancel()
    }

    private func releaseAutoUnloadProtection(for handle: LiveTranscriptionSessionHandle) {
        guard let plugin = handle.autoUnloadProtectionLease.takePluginForRelease() else { return }
        endAutoUnloadProtectedUse(of: plugin)
    }

    func transcribe(
        audioSamples: [Float],
        language: String?,
        task: TranscriptionTask,
        engineOverrideId: String? = nil,
        cloudModelOverride: String? = nil,
        prompt: String? = nil,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        normalizeNumbers: Bool? = nil
    ) async throws -> TranscriptionResult {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        return try await transcribe(
            audioSamples: audioSamples,
            languageSelection: language.map(LanguageSelection.exact) ?? .auto,
            task: task,
            engineOverrideId: engineOverrideId,
            cloudModelOverride: cloudModelOverride,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            normalizeNumbers: normalizeNumbers
        )
    }

    func transcribe(
        audioSamples: [Float],
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        engineOverrideId: String? = nil,
        cloudModelOverride: String? = nil,
        prompt: String? = nil,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        normalizeNumbers: Bool? = nil
    ) async throws -> TranscriptionResult {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        try await HistoryRetranscriptionActivity.waitForEngineAvailability()
        let providerId = effectiveEngineId(engineOverrideId)
        guard let providerId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId),
              canUseForTranscription(plugin), !lacksDownloadedModel(plugin) else {
            throw transcriptionReadinessError(providerId: providerId) ?? TranscriptionEngineError.noEngineSelected
        }
        // Ends after the override below is restored: the defers run in reverse order.
        let engineUse = try await beginEngineModelUse(
            providerId: providerId,
            plugin: plugin,
            modelOverride: cloudModelOverride
        )
        defer { endEngineModelUse(engineUse, plugin: plugin) }
        // Dictionary terms are text: under a cloud text restriction they stay off engines that are not local.
        let promptTextAllowed = PluginManager.shared.allowsPromptText(forTranscriptionProviderId: providerId)
        let prompt = promptTextAllowed ? prompt : nil
        let dictionaryTermHints = promptTextAllowed ? dictionaryTermHints : []
        let requestedLanguageSelection = languageSelection
        let languagesBeforePreparation = Self.languageLists(of: plugin)
        var languageSelection = await spokenLanguageSelection(
            for: requestedLanguageSelection,
            plugin: plugin,
            audioSamples: audioSamples
        )

        beginAutoUnloadProtectedUse(of: plugin)
        var overrideRestoreId: String?
        defer {
            restoreCloudModelOverride(plugin: plugin, previousId: overrideRestoreId)
            endAutoUnloadProtectedUse(of: plugin)
        }

        let preparationSelection = runtimeLanguageSelection(for: languageSelection, plugin: plugin)
        let preparationLanguage = preparationRequestedLanguage(
            for: languageSelection,
            runtimeSelection: preparationSelection,
            plugin: plugin
        )
        let restoreId = try await prepareEngineForTranscription(
            plugin,
            requestedLanguage: preparationLanguage,
            cloudModelOverride: cloudModelOverride
        )
        // A hold keeps the engine on the override's model for its next transcription.
        overrideRestoreId = engineUse?.isHeld == true ? nil : restoreId
        if Self.languageLists(of: plugin) != languagesBeforePreparation {
            // The override model speaks other languages, or detects the language itself while the
            // selected model doesn't (or the other way round); pick for the model that will transcribe.
            languageSelection = await spokenLanguageSelection(
                for: requestedLanguageSelection,
                plugin: plugin,
                audioSamples: audioSamples
            )
        }

        guard plugin.isConfigured else {
            throw modelNotLoadedError(for: plugin)
        }
        // Checked against the model that will transcribe: an override model may offer the language.
        try throwIfSavedLanguageIsNotOffered(requestedLanguageSelection, by: plugin)

        // A cloud model override can change the supported languages, so normalize
        // against the model that will actually transcribe.
        let translationTarget = resolvedTranslationTarget(for: task, plugin: plugin)
        let runtimeSelection = translationTarget.map { PluginLanguageSelection(requestedLanguage: $0) }
            ?? runtimeLanguageSelection(for: languageSelection, plugin: plugin)

        let startTime = CFAbsoluteTimeGetCurrent()
        let audio = await Self.makeAudioData(from: audioSamples)
        let normalizationLanguageCandidates = normalizationLanguageCandidates(
            for: languageSelection,
            plugin: plugin
        )

        // Speaker detection for the API and watch folders needs the word times too.
        let wordTimings = PluginWordTimingCollector()
        let result = try await PluginWordTimings.$collector.withValue(wordTimings) {
            try await PluginHTTPClient.$connectionPurpose.withValue(Self.connectionPurpose(of: plugin)) {
                try await transcribeWithResolvedLanguageSelection(
                    plugin: plugin,
                    audio: audio,
                    languageSelection: runtimeSelection,
                    task: task,
                    prompt: prompt,
                    dictionaryTermHints: dictionaryTermHints
                )
            }
        }

        let processingTime = CFAbsoluteTimeGetCurrent() - startTime

        var normalized = TranscriptionNormalizationService.normalizeResult(
            text: result.text,
            detectedLanguage: result.detectedLanguage,
            configuredLanguage: runtimeSelection.requestedLanguage,
            configuredLanguageCandidates: normalizationLanguageCandidates,
            duration: audio.duration,
            processingTime: processingTime,
            engineUsed: providerId,
            segments: Self.transcriptionSegments(from: result.segments),
            task: task,
            translationTarget: translationTarget,
            normalizeNumbers: normalizeNumbers
        )
        normalized.words = wordTimings.words.map {
            TranscriptionWord(text: $0.text, start: $0.start, end: $0.end)
        }
        return normalized
    }

    func transcribe(
        audioSamples: [Float],
        language: String?,
        task: TranscriptionTask,
        engineOverrideId: String? = nil,
        cloudModelOverride: String? = nil,
        prompt: String? = nil,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        normalizeNumbers: Bool? = nil,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> TranscriptionResult {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        return try await transcribe(
            audioSamples: audioSamples,
            languageSelection: language.map(LanguageSelection.exact) ?? .auto,
            task: task,
            engineOverrideId: engineOverrideId,
            cloudModelOverride: cloudModelOverride,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            normalizeNumbers: normalizeNumbers,
            onProgress: onProgress,
            onSourceProgress: { _ in true }
        )
    }

    func transcribe(
        audioSamples: [Float],
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        engineOverrideId: String? = nil,
        cloudModelOverride: String? = nil,
        prompt: String? = nil,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        normalizeNumbers: Bool? = nil,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> TranscriptionResult {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        return try await transcribe(
            audioSamples: audioSamples,
            languageSelection: languageSelection,
            task: task,
            engineOverrideId: engineOverrideId,
            cloudModelOverride: cloudModelOverride,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            normalizeNumbers: normalizeNumbers,
            onProgress: onProgress,
            onSourceProgress: { _ in true }
        )
    }

    func transcribe(
        audioSamples: [Float],
        language: String?,
        task: TranscriptionTask,
        engineOverrideId: String? = nil,
        cloudModelOverride: String? = nil,
        prompt: String? = nil,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        normalizeNumbers: Bool? = nil,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> TranscriptionResult {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        return try await transcribe(
            audioSamples: audioSamples,
            languageSelection: language.map(LanguageSelection.exact) ?? .auto,
            task: task,
            engineOverrideId: engineOverrideId,
            cloudModelOverride: cloudModelOverride,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            normalizeNumbers: normalizeNumbers,
            onProgress: onProgress,
            onSourceProgress: onSourceProgress
        )
    }

    func transcribe(
        audioSamples: [Float],
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        engineOverrideId: String? = nil,
        cloudModelOverride: String? = nil,
        prompt: String? = nil,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        normalizeNumbers: Bool? = nil,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> TranscriptionResult {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        try await HistoryRetranscriptionActivity.waitForEngineAvailability()
        let providerId = effectiveEngineId(engineOverrideId)
        guard let providerId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId),
              canUseForTranscription(plugin), !lacksDownloadedModel(plugin) else {
            throw transcriptionReadinessError(providerId: providerId) ?? TranscriptionEngineError.noEngineSelected
        }
        // Ends after the override below is restored: the defers run in reverse order.
        let engineUse = try await beginEngineModelUse(
            providerId: providerId,
            plugin: plugin,
            modelOverride: cloudModelOverride
        )
        defer { endEngineModelUse(engineUse, plugin: plugin) }
        // Dictionary terms are text: under a cloud text restriction they stay off engines that are not local.
        let promptTextAllowed = PluginManager.shared.allowsPromptText(forTranscriptionProviderId: providerId)
        let prompt = promptTextAllowed ? prompt : nil
        let dictionaryTermHints = promptTextAllowed ? dictionaryTermHints : []
        let requestedLanguageSelection = languageSelection
        let languagesBeforePreparation = Self.languageLists(of: plugin)
        var languageSelection = await spokenLanguageSelection(
            for: requestedLanguageSelection,
            plugin: plugin,
            audioSamples: audioSamples
        )

        beginAutoUnloadProtectedUse(of: plugin)
        var overrideRestoreId: String?
        defer {
            restoreCloudModelOverride(plugin: plugin, previousId: overrideRestoreId)
            endAutoUnloadProtectedUse(of: plugin)
        }

        let preparationSelection = runtimeLanguageSelection(for: languageSelection, plugin: plugin)
        let preparationLanguage = preparationRequestedLanguage(
            for: languageSelection,
            runtimeSelection: preparationSelection,
            plugin: plugin
        )
        let restoreId = try await prepareEngineForTranscription(
            plugin,
            requestedLanguage: preparationLanguage,
            cloudModelOverride: cloudModelOverride
        )
        // A hold keeps the engine on the override's model for its next transcription.
        overrideRestoreId = engineUse?.isHeld == true ? nil : restoreId
        if Self.languageLists(of: plugin) != languagesBeforePreparation {
            // The override model speaks other languages, or detects the language itself while the
            // selected model doesn't (or the other way round); pick for the model that will transcribe.
            languageSelection = await spokenLanguageSelection(
                for: requestedLanguageSelection,
                plugin: plugin,
                audioSamples: audioSamples
            )
        }

        guard plugin.isConfigured else {
            throw modelNotLoadedError(for: plugin)
        }
        // Checked against the model that will transcribe: an override model may offer the language.
        try throwIfSavedLanguageIsNotOffered(requestedLanguageSelection, by: plugin)

        // A cloud model override can change the supported languages, so normalize
        // against the model that will actually transcribe.
        let translationTarget = resolvedTranslationTarget(for: task, plugin: plugin)
        let runtimeSelection = translationTarget.map { PluginLanguageSelection(requestedLanguage: $0) }
            ?? runtimeLanguageSelection(for: languageSelection, plugin: plugin)

        let startTime = CFAbsoluteTimeGetCurrent()
        let audio = await Self.makeAudioData(from: audioSamples)
        let normalizationLanguageCandidates = normalizationLanguageCandidates(
            for: languageSelection,
            plugin: plugin
        )

        let wordTimings = PluginWordTimingCollector()
        let result = try await PluginWordTimings.$collector.withValue(wordTimings) {
            try await PluginHTTPClient.$connectionPurpose.withValue(Self.connectionPurpose(of: plugin)) {
                try await transcribeWithResolvedLanguageSelection(
                    plugin: plugin,
                    audio: audio,
                    languageSelection: runtimeSelection,
                    task: task,
                    prompt: prompt,
                    dictionaryTermHints: dictionaryTermHints,
                    onProgress: onProgress,
                    onSourceProgress: onSourceProgress
                )
            }
        }

        let processingTime = CFAbsoluteTimeGetCurrent() - startTime

        var normalized = TranscriptionNormalizationService.normalizeResult(
            text: result.text,
            detectedLanguage: result.detectedLanguage,
            configuredLanguage: runtimeSelection.requestedLanguage,
            configuredLanguageCandidates: normalizationLanguageCandidates,
            duration: audio.duration,
            processingTime: processingTime,
            engineUsed: providerId,
            segments: Self.transcriptionSegments(from: result.segments),
            task: task,
            translationTarget: translationTarget,
            normalizeNumbers: normalizeNumbers
        )
        normalized.words = wordTimings.words.map {
            TranscriptionWord(text: $0.text, start: $0.start, end: $0.end)
        }
        return normalized
    }

    // MARK: - Dictation Prewarm

    /// Protects the dictation engine from auto-unload for the whole recording and starts
    /// restoring an auto-unloaded local model right away, so the load overlaps with speaking
    /// instead of delaying the transcript after the stop. Ends with `endDictationModelPrewarm()`.
    func beginDictationModelPrewarm(engineOverrideId: String? = nil, cloudModelOverride: String? = nil) {
        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        guard let providerId = effectiveEngineId(engineOverrideId),
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId),
              let nsPlugin = plugin as? NSObject else {
            endDictationModelPrewarm()
            return
        }
        let key = ObjectIdentifier(nsPlugin)
        guard dictationPrewarm?.key != key else {
            guard dictationModelOverride != cloudModelOverride else { return }
            dictationModelOverride = cloudModelOverride
            // A workflow can change the dictation's model on the same engine; see
            // `waitUntilDictationNeedsEngine(of:)`.
            dictationEngineId.send(dictationEngineId.value)
            return
        }
        endDictationModelPrewarm()

        beginAutoUnloadProtectedUse(of: plugin)
        dictationModelOverride = cloudModelOverride
        dictationPrewarm = (key, plugin)
        // The dictation's model loads while the dictation records, and a cloud engine connects.
        yieldIdleEngineModelHold(on: plugin.providerId)
        PluginHTTPClient.prepareConnection(for: Self.connectionPurpose(of: plugin))

        // A model override goes through selectModel() at transcription time, and Apple
        // Speech prepares per language; both keep their existing on-demand path.
        let restoreSelector = NSSelectorFromString("triggerRestoreModel")
        if cloudModelOverride == nil,
           plugin.providerId != AppleSpeechModelSelection.providerId,
           !plugin.isConfigured,
           canPrepareForTranscription(plugin),
           pluginSettingsActivity(plugin) == nil,
           nsPlugin.responds(to: restoreSelector) {
            _ = nsPlugin.perform(restoreSelector)
        }

        // A loaded Core ML model can lose its device-specialized cache (#1605).
        // Opt-in plugins exercise inference during recording, so recompilation
        // can finish before stop. The selector preserves compatibility with
        // installed plugins built against an older SDK.
        let prewarmSelector = NSSelectorFromString("triggerPrewarmModel")
        let preparesConfiguredModel = cloudModelOverride == nil
            && plugin.isConfigured && nsPlugin.responds(to: prewarmSelector)
        if preparesConfiguredModel {
            _ = nsPlugin.perform(prewarmSelector)
        }

        monitorDictationModelLoad(
            of: plugin, key: key,
            followsModelOverride: cloudModelOverride != nil,
            followsConfiguredPreparation: preparesConfiguredModel
        )
    }

    private static func connectionPurpose(of plugin: TranscriptionEnginePlugin) -> String {
        "transcription:\(plugin.providerId)"
    }

    func endDictationModelPrewarm() {
        dictationModelLoadMonitor?.cancel()
        dictationModelLoadMonitor = nil
        isDictationModelLoading = false
        guard let prewarm = dictationPrewarm else { return }
        dictationModelOverride = nil
        dictationPrewarm = nil
        endAutoUnloadProtectedUse(of: prewarm.plugin)
    }

    /// Whether a dictation records or transcribes with this engine right now.
    func dictationUsesEngine(_ providerId: String) -> Bool {
        dictationEngineId.value == providerId
    }

    /// Returns once no dictation records or transcribes with the engine. A long Recorder
    /// transcription waits here between its parts, so a dictation on the same local engine
    /// goes first instead of waiting for the whole recording (#2144).
    func waitWhileDictationUsesEngine(_ providerId: String) async throws {
        for await _ in dictationEngineId.values {
            try Task.checkCancellation()
            // The current value decides: one sent while this task was busy may be skipped.
            if dictationEngineId.value != providerId { return }
        }
        try Task.checkCancellation()
    }

    /// Returns once a dictation on the hold's engine uses a model other than the hold's, from its
    /// start or after a workflow changed it. The dictation's model then has to load, which ends the
    /// hold's running transcription anyway. On the dictation's own model a stopped transcription
    /// would not free the engine sooner: Cohere's server finishes a request whose client has gone.
    func waitUntilDictationNeedsEngine(of hold: EngineModelHold) async throws {
        let key = ObjectIdentifier(hold)
        for await _ in dictationEngineId.values {
            try Task.checkCancellation()
            guard dictationEngineId.value == hold.providerId, let plugin = dictationPrewarm?.plugin else { continue }
            // Without a switch of its own the hold runs on the model the engine has selected.
            let engineModelId = if let held = heldSwitches[key] {
                restoreModelId(of: held)
            } else {
                plugin.selectedModelId
            }
            // A saved ID of a renamed model stands for its replacement, on either side.
            let holdModelId = plugin.currentModelId(for: hold.modelId)
            let usesHoldModel = (dictationModelOverride ?? engineModelId).map {
                plugin.currentModelId(for: $0).caseInsensitiveCompare(holdModelId) == .orderedSame
            } ?? false
            if !usesHoldModel { return }
        }
        try Task.checkCancellation()
    }

    /// One transcription's hold on a local engine; see `beginEngineModelUse`.
    private struct EngineModelUse {
        let providerId: String
        let switchesModel: Bool
        /// The model selected before the switch, which the transcription selects again at its end.
        let previousModelId: String?
        /// Runs in a hold, which keeps the switch: the transcription neither selects the previous
        /// model again nor ends the switch.
        var isHeld = false
    }

    /// The switch of a hold that keeps the engine on its model; see `EngineModelHold`.
    private struct HeldSwitch {
        /// Kept alive while it has a switch, so its identifier names no other hold.
        let hold: EngineModelHold
        let plugin: any TranscriptionEnginePlugin
        /// The model selected before the switch.
        let previousModelId: String?
        /// The number of model picks for the engine at the switch, to tell a pick made since.
        let selectionCount: Int
    }

    /// Takes a local engine for one transcription; nil for other engines. A transcription with a
    /// model override that switches the engine to another model has it to itself until it
    /// switches back, so another transcription never runs on that model or finds it unloaded.
    private func beginEngineModelUse(
        providerId: String,
        plugin: any TranscriptionEnginePlugin,
        modelOverride: String?
    ) async throws -> EngineModelUse? {
        guard isLocalTranscriptionEngine(providerId) else { return nil }
        if let hold = EngineModelHold.current, hold.holds(modelOverride, of: providerId) {
            return try await beginHeldEngineModelUse(hold, plugin: plugin)
        }
        yieldIdleEngineModelHold(on: providerId)
        // While another switch holds or awaits the engine, the selection may be that switch's
        // model and not the user's, so any override then counts as a switch.
        let switchesModel = modelOverride.map { modelOverride in
            engineModelUse.hasSwitch(providerId)
                || !Self.pluginSelects(plugin, modelOverride)
        } ?? false
        try await engineModelUse.acquire(providerId, switchesModel: switchesModel)
        return EngineModelUse(
            providerId: providerId,
            switchesModel: switchesModel,
            previousModelId: switchesModel ? plugin.selectedModelId : nil
        )
    }

    /// Takes the engine for a transcription in a hold. The hold's first transcription that needs
    /// the switch makes it; the ones after it find the engine on the hold's model.
    private func beginHeldEngineModelUse(
        _ hold: EngineModelHold,
        plugin: any TranscriptionEnginePlugin
    ) async throws -> EngineModelUse {
        let providerId = hold.providerId
        let key = ObjectIdentifier(hold)
        // Another transcription waits for the engine, or a dictation records on it: the engine
        // switches back before the hold goes on, so the dictation's model loads while it records.
        if heldSwitches[key] != nil,
           dictationUsesEngine(providerId) || engineModelUse.hasWaiters(providerId) {
            switchBackEngineModel(of: hold)
        }
        if heldSwitches[key] == nil {
            yieldIdleEngineModelHold(on: providerId, except: hold)
            let switchesModel = engineModelUse.hasSwitch(providerId)
                || !Self.pluginSelects(plugin, hold.modelId)
            guard switchesModel else {
                try await engineModelUse.acquire(providerId, switchesModel: false)
                return EngineModelUse(providerId: providerId, switchesModel: false, previousModelId: nil)
            }
            // A switch now would unload the model of the dictation, also of one that started
            // while this transcription waited for the engine.
            while true {
                if dictationUsesEngine(providerId) {
                    try await waitWhileDictationUsesEngine(providerId)
                }
                try await engineModelUse.acquire(providerId, switchesModel: true, hold: key)
                guard dictationUsesEngine(providerId) else { break }
                engineModelUse.release(providerId, switchesModel: true)
            }
            heldSwitches[key] = HeldSwitch(
                hold: hold,
                plugin: plugin,
                previousModelId: plugin.selectedModelId,
                selectionCount: modelSelections[providerId]?.count ?? 0
            )
            // Between two transcriptions the model would otherwise unload after its idle time.
            beginAutoUnloadProtectedUse(of: plugin)
        }
        // Admitted at once: the hold's switch lets its transcriptions in.
        try await engineModelUse.acquire(providerId, switchesModel: false, hold: key)
        return EngineModelUse(providerId: providerId, switchesModel: false, previousModelId: nil, isHeld: true)
    }

    /// Starts a hold for transcriptions with this model override; see `EngineModelHold`. Nil when
    /// they would not switch a local engine's model. End it with `switchBackEngineModel(of:)`.
    func beginEngineModelHold(engineOverrideId: String?, cloudModelOverride: String?) -> EngineModelHold? {
        guard let modelId = effectiveModelOverride(cloudModelOverride),
              let providerId = effectiveEngineId(engineOverrideId),
              isLocalTranscriptionEngine(providerId) else { return nil }
        return EngineModelHold(providerId: providerId, modelId: modelId)
    }

    /// The model the engine goes back to after the hold: one picked since the switch, or the one
    /// selected before it.
    private func restoreModelId(of held: HeldSwitch) -> String? {
        let pickedModelId = modelSelections[held.hold.providerId].flatMap {
            $0.count != held.selectionCount ? $0.modelId : nil
        }
        return pickedModelId ?? held.previousModelId
    }

    /// Switches the engine back from a hold that keeps its model selected while none of the hold's
    /// transcriptions runs, so other work on the engine does not wait for the hold's next one. The
    /// Recorder's live preview skips its transcriptions for as long as nobody speaks.
    private func yieldIdleEngineModelHold(on providerId: String, except hold: EngineModelHold? = nil) {
        guard engineModelUse.isIdleHold(providerId),
              let held = heldSwitches.values.first(where: {
                  $0.hold.providerId == providerId && $0.hold !== hold
              }) else { return }
        switchBackEngineModel(of: held.hold)
    }

    /// Selects the model the engine had before the hold switched it, or a model picked since,
    /// and lets other transcriptions use the engine again. A later transcription in the hold
    /// switches again. Does nothing while the hold has no switch.
    func switchBackEngineModel(of hold: EngineModelHold?) {
        guard let hold, let held = heldSwitches.removeValue(forKey: ObjectIdentifier(hold)) else { return }
        let plugin = held.plugin
        let wantedModelId = restoreModelId(of: held)
        if let wantedModelId, !Self.pluginSelects(plugin, wantedModelId) {
            plugin.selectModel(wantedModelId)
        }
        endEngineModelUse(
            EngineModelUse(providerId: hold.providerId, switchesModel: true, previousModelId: wantedModelId),
            plugin: plugin
        )
        endAutoUnloadProtectedUse(of: plugin)
    }

    /// Releases the engine. After a switch it first waits until the plugin reports the previous
    /// model again, within the usual model wait: Apple Speech keeps reporting the switch's model
    /// until the previous one has loaded, and a transcription let in before would run on it. If the
    /// previous model doesn't come back in time, it asks for it explicitly, which makes Apple
    /// Speech unload the switch's model first; the next transcription then loads or fails itself.
    /// A model picked in the meantime replaces the previous one there: the engine waits for that
    /// model and asks for it at the end of the wait, so a pick that failed to load leaves neither
    /// the switch's model nor the previous one in use.
    private func endEngineModelUse(_ use: EngineModelUse?, plugin: any TranscriptionEnginePlugin) {
        guard let use else { return }
        let lock = engineModelUse
        guard !use.isHeld else {
            lock.release(use.providerId, switchesModel: false)
            if dictationUsesEngine(use.providerId) || lock.hasWaiters(use.providerId) {
                yieldIdleEngineModelHold(on: use.providerId)
            }
            return
        }
        guard use.switchesModel, let previousModelId = use.previousModelId,
              !Self.pluginSelects(plugin, previousModelId) else {
            lock.release(use.providerId, switchesModel: use.switchesModel)
            return
        }
        let switchedModelId = plugin.selectedModelId
        let selectionCount = modelSelections[use.providerId]?.count ?? 0
        let attempts = pluginConfiguredWaitAttempts
        let pollInterval = pluginConfiguredPollInterval
        Task { @MainActor [weak self] in
            @MainActor func pickedModelId() -> String? {
                guard let selection = self?.modelSelections[use.providerId],
                      selection.count != selectionCount else { return nil }
                return selection.modelId
            }
            @MainActor func wantedModelId() -> String {
                pickedModelId() ?? previousModelId
            }
            // A picked model must come back itself. Without a pick, a model other than the
            // switch's was picked elsewhere and counts as well.
            @MainActor func awaitsWantedModel() -> Bool {
                !Self.pluginSelects(plugin, wantedModelId())
                    && (pickedModelId() != nil
                        || Self.pluginReportsSwitchOrNone(plugin, switchedModelId: switchedModelId))
            }
            var attempt = 0
            while attempt < attempts, awaitsWantedModel() {
                attempt += 1
                try? await Task.sleep(for: pollInterval)
            }
            if awaitsWantedModel(), let nsPlugin = plugin as? NSObject {
                _ = Self.performRestore(nsPlugin, preferredModelId: wantedModelId())
            }
            lock.release(use.providerId, switchesModel: true)
        }
    }

    private func noteModelSelection(_ modelId: String, of providerId: String) {
        modelSelections[providerId] = ((modelSelections[providerId]?.count ?? 0) + 1, modelId)
    }

    /// Whether the plugin still reports the switch's model, or none.
    private static func pluginReportsSwitchOrNone(
        _ plugin: any TranscriptionEnginePlugin,
        switchedModelId: String?
    ) -> Bool {
        guard let selectedModelId = plugin.selectedModelId, let switchedModelId else { return true }
        return selectedModelId.caseInsensitiveCompare(switchedModelId) == .orderedSame
    }

    private static func pluginSelects(_ plugin: any TranscriptionEnginePlugin, _ modelId: String) -> Bool {
        plugin.selectedModelId?.caseInsensitiveCompare(modelId) == .orderedSame
    }

    /// Follows the protected engine until its model is ready. A load can start with the
    /// prewarm above or later with the transcription, and plugins only report it through
    /// their settings activity, which has no change notification. Loads that finish within
    /// the reveal delay are never reported. A model override switches models at transcription
    /// time while the engine still reports the previous model as configured, so its monitor
    /// follows the whole session.
    private func monitorDictationModelLoad(
        of plugin: any TranscriptionEnginePlugin,
        key: ObjectIdentifier,
        followsModelOverride: Bool,
        followsConfiguredPreparation: Bool
    ) {
        guard followsModelOverride || followsConfiguredPreparation || !plugin.isConfigured else { return }
        dictationModelLoadMonitor = Task { @MainActor [weak self] in
            var loadingSince: ContinuousClock.Instant?
            while !Task.isCancelled {
                guard let self, self.dictationPrewarm?.key == key else { return }
                let isPreparing = self.isDictationPrewarmInFlight(for: plugin)
                    && (followsModelOverride || followsConfiguredPreparation || !plugin.isConfigured)
                if isPreparing {
                    loadingSince = loadingSince ?? .now
                } else {
                    loadingSince = nil
                }
                let isLoading = loadingSince.map {
                    ContinuousClock.now - $0 >= self.dictationModelLoadingRevealDelay
                } ?? false
                if self.isDictationModelLoading != isLoading {
                    self.isDictationModelLoading = isLoading
                }
                if plugin.isConfigured && !followsModelOverride && !isPreparing { return }
                do {
                    try await Task.sleep(for: self.pluginConfiguredPollInterval)
                } catch {
                    return
                }
            }
        }
    }

    /// True while a restore for the protected engine is visibly running, so the
    /// transcription can wait for it instead of asking the plugin to restore a second time.
    private func isDictationPrewarmInFlight(for plugin: TranscriptionEnginePlugin) -> Bool {
        guard let nsPlugin = plugin as? NSObject,
              dictationPrewarm?.key == ObjectIdentifier(nsPlugin),
              let activity = pluginSettingsActivity(plugin) else {
            return false
        }
        return !activity.isError
    }

    /// Waits until the dictation engine's auto-unloaded model is loaded again, joining the
    /// restore that the recording started. A cold reload can take longer than the final
    /// transcription's deadline, so the dictation waits here first and the deadline then
    /// bounds only the transcription. Returns right away when the model is ready or the
    /// transcription prepares its model itself (a model override, Apple Speech).
    func waitForDictationModelLoad(engineOverrideId: String?, cloudModelOverride: String?) async throws {
        guard effectiveModelOverride(cloudModelOverride) == nil,
              let providerId = effectiveEngineId(engineOverrideId),
              providerId != AppleSpeechModelSelection.providerId,
              let plugin = PluginManager.shared?.transcriptionEngine(for: providerId),
              !plugin.isConfigured,
              canPrepareForTranscription(plugin) else {
            return
        }
        let restoreResult = await triggerRestoreModel(
            plugin,
            joiningInFlightRestore: isDictationPrewarmInFlight(for: plugin)
        )
        if case .failed(let message) = restoreResult {
            throw TranscriptionEngineError.modelLoadFailed(message)
        }
    }

    // MARK: - Auto-Unload

    func scheduleAutoUnloadIfNeeded() {
        var scheduledKeys = Set<ObjectIdentifier>()

        for plugin in PluginManager.shared.transcriptionEngines where plugin.isConfigured {
            scheduleAutoUnloadIfNeeded(for: plugin, scheduledKeys: &scheduledKeys)
        }

        for plugin in PluginManager.shared.llmProviders
            where plugin.isAvailable && Self.shouldAutoUnloadLocalLLMProvider(plugin) {
            scheduleAutoUnloadIfNeeded(for: plugin, scheduledKeys: &scheduledKeys)
        }

        let existingKeys = Set(autoUnloadTasks.keys)
            .union(autoUnloadTargets.keys)
            .union(autoUnloadDiagnostics.keys)
        for key in existingKeys.subtracting(scheduledKeys) {
            autoUnloadTasks[key]?.cancel()
            autoUnloadTasks[key] = nil
            autoUnloadTargets[key] = nil
            autoUnloadDiagnostics[key] = nil
        }
    }

    func scheduleAutoUnloadIfNeeded(for plugin: any TypeWhisperPlugin) {
        guard let nsPlugin = plugin as? NSObject else { return }
        var scheduledKeys = Set<ObjectIdentifier>()
        scheduleAutoUnloadIfNeeded(for: nsPlugin, scheduledKeys: &scheduledKeys)
    }

    func beginAutoUnloadProtectedUse(of plugin: any TypeWhisperPlugin) {
        guard let nsPlugin = plugin as? NSObject else { return }
        let key = ObjectIdentifier(nsPlugin)
        autoUnloadUsageCounts[key, default: 0] += 1
        clearAutoUnloadSchedule(for: key)
    }

    func endAutoUnloadProtectedUse(of plugin: any TypeWhisperPlugin) {
        guard let nsPlugin = plugin as? NSObject else { return }
        let key = ObjectIdentifier(nsPlugin)
        guard let currentUses = autoUnloadUsageCounts[key], currentUses > 0 else { return }
        let remainingUses = currentUses - 1
        if remainingUses > 0 {
            autoUnloadUsageCounts[key] = remainingUses
            return
        }

        autoUnloadUsageCounts[key] = nil
        var scheduledKeys = Set<ObjectIdentifier>()
        scheduleAutoUnloadIfNeeded(for: nsPlugin, scheduledKeys: &scheduledKeys)
    }

    private static func shouldAutoUnloadLocalLLMProvider(_ plugin: any LLMProviderPlugin) -> Bool {
        guard let setupStatus = plugin as? any LLMProviderSetupStatusProviding else {
            return false
        }
        return !setupStatus.requiresExternalCredentials
    }

    private func scheduleAutoUnloadIfNeeded(
        for plugin: any TypeWhisperPlugin,
        scheduledKeys: inout Set<ObjectIdentifier>
    ) {
        guard let nsPlugin = plugin as? NSObject else { return }
        scheduleAutoUnloadIfNeeded(for: nsPlugin, scheduledKeys: &scheduledKeys)
    }

    private func scheduleAutoUnloadIfNeeded(
        for nsPlugin: NSObject,
        scheduledKeys: inout Set<ObjectIdentifier>
    ) {
        let key = ObjectIdentifier(nsPlugin)
        guard scheduledKeys.insert(key).inserted else { return }

        clearAutoUnloadSchedule(for: key)
        guard autoUnloadUsageCounts[key] == nil else { return }

        let seconds = autoUnloadSeconds
        guard seconds != 0 else { return }

        let scheduledAt = Date()
        let dueAt = seconds == -1
            ? scheduledAt.addingTimeInterval(0.1)
            : scheduledAt.addingTimeInterval(TimeInterval(seconds))
        autoUnloadDiagnostics[key] = ModelAutoUnloadDiagnosticsSnapshot.Entry(
            pluginClassName: String(describing: type(of: nsPlugin)),
            pluginObjectIdentifier: Self.diagnosticIdentifier(for: key),
            policySeconds: seconds,
            scheduledAt: scheduledAt,
            dueAt: dueAt,
            lastFiredAt: nil,
            lastSelectorResponded: nil
        )
        autoUnloadTargets[key] = AutoUnloadTarget(plugin: nsPlugin)
        autoUnloadTasks[key] = Task { [weak self] in
            // Small delay to let transcription call stack fully unwind
            // before releasing the model (avoids EXC_BAD_ACCESS from MLX cleanup)
            var delay: Duration = seconds == -1 ? .milliseconds(100) : .seconds(seconds)
            repeat {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                delay = .seconds(max(seconds, 1))
                // A cancelled transcription can leave a model load behind. Some plugins cannot
                // stop it, and an unload now would leave the model in memory once it has loaded.
            } while self?.isModelLoadInFlight(for: key) == true
            self?.performAutoUnload(for: key)
        }
    }

    private func isModelLoadInFlight(for key: ObjectIdentifier) -> Bool {
        guard let engine = autoUnloadTargets[key]?.plugin as? any TranscriptionEnginePlugin,
              !engine.isConfigured,
              let activity = pluginSettingsActivity(engine) else { return false }
        return !activity.isError
    }

    private func clearAutoUnloadSchedule(for key: ObjectIdentifier) {
        autoUnloadTasks[key]?.cancel()
        autoUnloadTasks[key] = nil
        autoUnloadTargets[key] = nil
        autoUnloadDiagnostics[key] = nil
    }

    func cancelAutoUnloadTimer() {
        for task in autoUnloadTasks.values {
            task.cancel()
        }
        autoUnloadTasks.removeAll()
        autoUnloadTargets.removeAll()
        autoUnloadDiagnostics.removeAll()
    }

    private func performAutoUnload(for key: ObjectIdentifier) {
        defer {
            autoUnloadTasks[key] = nil
            autoUnloadTargets[key] = nil
        }

        guard let nsPlugin = autoUnloadTargets[key]?.plugin else {
            recordAutoUnloadFired(for: key, plugin: nil, selectorResponded: false)
            return
        }
        let sel = NSSelectorFromString("triggerAutoUnload")
        let selectorResponded = nsPlugin.responds(to: sel)
        recordAutoUnloadFired(for: key, plugin: nsPlugin, selectorResponded: selectorResponded)
        guard selectorResponded else { return }
        nsPlugin.perform(sel)
    }

    private func recordAutoUnloadFired(
        for key: ObjectIdentifier,
        plugin: NSObject?,
        selectorResponded: Bool
    ) {
        let previous = autoUnloadDiagnostics[key]
        autoUnloadDiagnostics[key] = ModelAutoUnloadDiagnosticsSnapshot.Entry(
            pluginClassName: plugin.map { String(describing: type(of: $0)) } ?? previous?.pluginClassName ?? "unknown",
            pluginObjectIdentifier: previous?.pluginObjectIdentifier ?? Self.diagnosticIdentifier(for: key),
            policySeconds: previous?.policySeconds ?? autoUnloadSeconds,
            scheduledAt: nil,
            dueAt: nil,
            lastFiredAt: Date(),
            lastSelectorResponded: selectorResponded
        )
    }

    func autoUnloadDiagnosticsSnapshot() -> ModelAutoUnloadDiagnosticsSnapshot {
        ModelAutoUnloadDiagnosticsSnapshot(
            policySeconds: autoUnloadSeconds,
            policyName: ModelAutoUnloadPolicy.policyName(seconds: autoUnloadSeconds),
            entries: autoUnloadDiagnostics.values.sorted {
                if $0.pluginClassName == $1.pluginClassName {
                    return $0.pluginObjectIdentifier < $1.pluginObjectIdentifier
                }
                return $0.pluginClassName < $1.pluginClassName
            }
        )
    }

    private static func diagnosticIdentifier(for key: ObjectIdentifier) -> String {
        String(describing: key)
    }

    /// The smallest probability gap to the runner-up for which an engine that cannot detect
    /// languages gets the detected one when the user asked for automatic detection. The detector
    /// chooses among all languages it knows, and only an engine language counts. Measured on
    /// held-out speech with 0.25: whole utterances get a language 89 % (Cohere Transcribe, 14
    /// languages) and 83 % (Canary, 25) of the time, 98.9 % to 99.8 % of them correct; speech in a
    /// language the engine lacks gets one 0.2 % to 0.4 % of the time. Short dictations get one less
    /// often (58 % of short Common Voice clips in English), so instead of a likely wrong language the
    /// engine then gets the first of the user's preferred macOS languages it supports, as without a
    /// detector. An engine with a default language of its own
    /// (`PluginCapability.defaultSpokenLanguage`) or without any of the user's languages gets none
    /// and keeps its old behavior.
    static let hostLanguageDetectionMinimumMargin = 0.25

    /// The smallest probability gap to the runner-up for which an engine without language hints
    /// gets the detected one of the user's selected languages; below it the engine gets the first
    /// selected language, as without a detector. Measured on held-out speech for all pairs of 20
    /// common languages: overall accuracy stays the same when both languages are spoken equally
    /// often (1 s clips 82.6 % to 82.5 %, 2 s and longer unchanged) and rises when the first is
    /// spoken more often; speech in the second language gets it 2.9 points less often in 1 s
    /// clips and 0.2 points less often from 5 s on. Unclear answers, such as speech in loud
    /// noise, then follow the order the user chose.
    static let selectedLanguagesDetectionMinimumMargin = 0.25

    private static let allLanguageCodes = Locale.LanguageCode.isoLanguageCodes.map(\.identifier)

    /// Whether an engine that cannot detect languages gets the user's preferred macOS language
    /// when nothing else picks one. Engines with a default language of their own keep it.
    /// The lists the spoken-language selection depends on. A model override that changes either
    /// one needs a new selection, as when Cohere Transcribe 2, which detects the language itself,
    /// is overridden by 03-2026, which needs one.
    private static func languageLists(of plugin: TranscriptionEnginePlugin) -> [[String]] {
        [
            plugin.supportedLanguages,
            (plugin as? HostLanguageDetectionEnginePlugin)?.languagesForHostDetection ?? [],
        ]
    }

    static func fallsBackToPreferredLanguage(_ engine: TranscriptionEnginePlugin) -> Bool {
        PluginManager.shared?.loadedTranscriptionPlugin(for: engine.providerId)?
            .manifest.supportsCapability(.defaultSpokenLanguage) != true
    }

    /// The engine's code for the first of `preferredLanguages` it lists, compared by language, so
    /// "de-DE" finds "de" and "zh-Hans-CN" finds "zh".
    private static func firstPreferredLanguage(_ preferredLanguages: [String], in engineLanguages: [String]) -> String? {
        for preferred in preferredLanguages {
            let language = baseLanguageCode(preferred)
            if let match = engineLanguages.first(where: { baseLanguageCode($0) == language }) {
                return match
            }
        }
        return nil
    }

    /// Codes that name the same language, as the Language Detection plugin compares them.
    private static let languageCodeAliases = [
        "nb": "no", "nn": "no", "iw": "he", "tl": "fil", "jw": "jv", "in": "id",
    ]

    private static func baseLanguageCode(_ code: String) -> String {
        let lowered = code.lowercased()
        let base = lowered.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lowered
        return languageCodeAliases[base] ?? base
    }

    /// An engine that relies on TypeWhisper's language detection gets one of the user's macOS
    /// languages when detection is unclear. A saved language the engine doesn't offer took the
    /// same path, so Russian speech reached the engine as English without an error (#2012). It
    /// fails instead, naming the engine's languages: exactly when the normalization would turn
    /// the saved selection into automatic detection. A language the engine lists under another
    /// spelling or region, such as "de" for "de-DE", is sent in the engine's spelling; automatic
    /// detection is unchanged.
    private func throwIfSavedLanguageIsNotOffered(
        _ selection: LanguageSelection,
        by plugin: TranscriptionEnginePlugin
    ) throws {
        guard let engine = plugin as? HostLanguageDetectionEnginePlugin,
              !engine.languagesForHostDetection.isEmpty else { return }
        let savedLanguages = selection.selectedCodes
        guard !savedLanguages.isEmpty, !plugin.supportedLanguages.isEmpty,
              selection.normalizedForSupportedLanguages(plugin.supportedLanguages) == .auto else {
            return
        }
        throw TranscriptionEngineError.languageNotOffered(
            engineName: plugin.providerDisplayName,
            languages: savedLanguages,
            engineLanguages: engine.languagesForHostDetection
        )
    }

    /// A language detection plugin, when enabled, picks the spoken language for engines that would
    /// otherwise get the wrong one or none: among the user's selected languages for engines without
    /// language hints (they get the first one when the answer is unclear or the plugin hears no
    /// speech), and among the engine's languages when the user asked for automatic detection but the
    /// engine cannot detect languages itself. When nothing picks a language for such an engine, it
    /// gets the first of the user's preferred macOS languages it supports.
    private func spokenLanguageSelection(
        for languageSelection: LanguageSelection,
        plugin: TranscriptionEnginePlugin,
        audioSamples: [Float]
    ) async -> LanguageSelection {
        let accepted: [String]
        let candidates: [String]
        let minimumMargin: Double
        var undetected = languageSelection
        switch languageSelection.normalizedForSupportedLanguages(plugin.supportedLanguages) {
        case .hints(let codes) where !plugin.acceptsLanguageHints:
            accepted = codes
            candidates = codes
            minimumMargin = Self.selectedLanguagesDetectionMinimumMargin
        case .auto, .inheritGlobal:
            guard let engine = plugin as? HostLanguageDetectionEnginePlugin else { return languageSelection }
            let supported = Set(plugin.supportedLanguages)
            accepted = engine.languagesForHostDetection.filter { supported.contains($0) }
            // Every other language as a rival, so speech in a language the engine lacks is not
            // forced onto the closest engine language. Engine codes come first: a detector keeps
            // the first code per language, so the engine's spelling (such as "de-DE") wins.
            candidates = accepted + Self.allLanguageCodes
            minimumMargin = Self.hostLanguageDetectionMinimumMargin
            if Self.fallsBackToPreferredLanguage(plugin),
               let preferred = Self.firstPreferredLanguage(preferredLanguages(), in: accepted) {
                undetected = .exact(preferred)
            }
        default:
            return languageSelection
        }
        guard accepted.count > 1,
              let provider = PluginManager.shared?.spokenLanguageIdentificationProviders.first else {
            return undetected
        }
        do {
            guard let identification = try await provider.identifySpokenLanguage(samples: audioSamples, among: candidates),
                  accepted.contains(identification.language),
                  identification.margin >= minimumMargin else {
                return undetected
            }
            return .exact(identification.language)
        } catch {
            // Detection is an improvement on top; any failure falls back like an unclear answer.
            return undetected
        }
    }

    /// An engine with a choice of translation target receives the target as its language.
    private func resolvedTranslationTarget(for task: TranscriptionTask, plugin: TranscriptionEnginePlugin) -> String? {
        guard task == .translate else { return nil }
        // Preparation selected the model that transcribes, so nil asks about that model.
        return plugin.translationTarget(for: TranscriptionTranslationTarget.requested, forModel: nil)
    }

    private func runtimeLanguageSelection(
        for languageSelection: LanguageSelection,
        plugin: TranscriptionEnginePlugin
    ) -> PluginLanguageSelection {
        let normalizedSelection = languageSelection.normalizedForSupportedLanguages(plugin.supportedLanguages)
        switch normalizedSelection {
        case .exact(let code):
            return PluginLanguageSelection(requestedLanguage: code)
        case .hints(let codes):
            if plugin.acceptsLanguageHints {
                return PluginLanguageSelection(languageHints: codes)
            }
            return PluginLanguageSelection(requestedLanguage: codes.first)
        case .inheritGlobal, .auto:
            return PluginLanguageSelection()
        }
    }

    /// The language a session with `languageSelection` asks `plugin` to prepare, as transcription does.
    func preparationLanguage(for languageSelection: LanguageSelection, plugin: TranscriptionEnginePlugin) -> String? {
        preparationRequestedLanguage(
            for: languageSelection,
            runtimeSelection: runtimeLanguageSelection(for: languageSelection, plugin: plugin),
            plugin: plugin
        )
    }

    private func preparationRequestedLanguage(
        for languageSelection: LanguageSelection,
        runtimeSelection: PluginLanguageSelection,
        plugin: TranscriptionEnginePlugin
    ) -> String? {
        guard plugin.providerId == AppleSpeechModelSelection.providerId else {
            return runtimeSelection.requestedLanguage
        }
        return languageSelection.requestedLanguage ?? runtimeSelection.requestedLanguage
    }

    private func normalizationLanguageCandidates(
        for languageSelection: LanguageSelection,
        plugin: TranscriptionEnginePlugin
    ) -> [String] {
        languageSelection
            .normalizedForSupportedLanguages(plugin.supportedLanguages)
            .selectedCodes
    }

    private func transcribeWithResolvedLanguageSelection(
        plugin: TranscriptionEnginePlugin,
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        task: TranscriptionTask,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginStructuredTranscriptionResult {
        if !languageSelection.languageHints.isEmpty,
           !dictionaryTermHints.isEmpty,
           let structuredCombinedPlugin = plugin as? StructuredLanguageHintDictionaryTermHintTranscriptionEnginePlugin {
            return try await structuredCombinedPlugin.transcribeStructured(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            )
        }

        if !languageSelection.languageHints.isEmpty,
           !dictionaryTermHints.isEmpty,
           let combinedPlugin = plugin as? LanguageHintDictionaryTermHintTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await combinedPlugin.transcribe(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            ))
        }

        if !languageSelection.languageHints.isEmpty,
           let structuredHintPlugin = plugin as? StructuredLanguageHintTranscriptionEnginePlugin {
            return try await structuredHintPlugin.transcribeStructured(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt
            )
        }

        if !languageSelection.languageHints.isEmpty,
           let hintPlugin = plugin as? LanguageHintTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await hintPlugin.transcribe(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt
            ))
        }

        if !dictionaryTermHints.isEmpty,
           let structuredTermHintPlugin = plugin as? StructuredDictionaryTermHintTranscriptionEnginePlugin {
            return try await structuredTermHintPlugin.transcribeStructured(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            )
        }

        if !dictionaryTermHints.isEmpty,
           let termHintPlugin = plugin as? DictionaryTermHintTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await termHintPlugin.transcribe(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            ))
        }

        if let structuredPlugin = plugin as? StructuredTranscriptionEnginePlugin {
            return try await structuredPlugin.transcribeStructured(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt
            )
        }

        return Self.structuredResult(from: try await plugin.transcribe(
            audio: audio,
            language: languageSelection.requestedLanguage,
            translate: task == .translate,
            prompt: prompt
        ))
    }

    private func transcribeWithResolvedLanguageSelection(
        plugin: TranscriptionEnginePlugin,
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        task: TranscriptionTask,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginStructuredTranscriptionResult {
        if !languageSelection.languageHints.isEmpty,
           !dictionaryTermHints.isEmpty,
           let structuredCombinedPlugin = plugin as? StructuredLanguageHintDictionaryTermHintTranscriptionEnginePlugin {
            let result = try await structuredCombinedPlugin.transcribeStructured(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            )
            let _ = onProgress(result.text)
            return result
        }

        if !languageSelection.languageHints.isEmpty,
           !dictionaryTermHints.isEmpty,
           let combinedPlugin = plugin as? LanguageHintDictionaryTermHintTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await combinedPlugin.transcribe(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                onProgress: onProgress
            ))
        }

        if !languageSelection.languageHints.isEmpty,
           let structuredHintPlugin = plugin as? StructuredLanguageHintTranscriptionEnginePlugin,
           !plugin.supportsStreaming {
            let result = try await structuredHintPlugin.transcribeStructured(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt
            )
            let _ = onProgress(result.text)
            return result
        }

        if !languageSelection.languageHints.isEmpty,
           let hintPlugin = plugin as? LanguageHintTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await hintPlugin.transcribe(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt,
                onProgress: onProgress
            ))
        }

        if !dictionaryTermHints.isEmpty,
           let structuredTermHintPlugin = plugin as? StructuredDictionaryTermHintTranscriptionEnginePlugin {
            let result = try await structuredTermHintPlugin.transcribeStructured(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            )
            let _ = onProgress(result.text)
            return result
        }

        if !dictionaryTermHints.isEmpty,
           let termHintPlugin = plugin as? DictionaryTermHintTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await termHintPlugin.transcribe(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                onProgress: onProgress
            ))
        }

        if plugin.supportsStreaming {
            return Self.structuredResult(from: try await plugin.transcribe(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                onProgress: onProgress
            ))
        }

        if let structuredPlugin = plugin as? StructuredTranscriptionEnginePlugin {
            let result = try await structuredPlugin.transcribeStructured(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt
            )
            let _ = onProgress(result.text)
            return result
        }

        let result = try await plugin.transcribe(
            audio: audio,
            language: languageSelection.requestedLanguage,
            translate: task == .translate,
            prompt: prompt
        )
        let _ = onProgress(result.text)
        return Self.structuredResult(from: result)
    }

    private func transcribeWithResolvedLanguageSelection(
        plugin: TranscriptionEnginePlugin,
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        task: TranscriptionTask,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginStructuredTranscriptionResult {
        if !languageSelection.languageHints.isEmpty,
           !dictionaryTermHints.isEmpty,
           let sourceCombinedPlugin = plugin as? LanguageHintDictionaryTermHintSourceProgressTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await sourceCombinedPlugin.transcribe(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                onProgress: onProgress,
                onSourceProgress: onSourceProgress
            ))
        }

        if !languageSelection.languageHints.isEmpty,
           let sourceHintPlugin = plugin as? SourceProgressLanguageHintTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await sourceHintPlugin.transcribe(
                audio: audio,
                languageSelection: languageSelection,
                translate: task == .translate,
                prompt: prompt,
                onProgress: onProgress,
                onSourceProgress: onSourceProgress
            ))
        }

        if languageSelection.languageHints.isEmpty,
           !dictionaryTermHints.isEmpty,
           let sourceTermPlugin = plugin as? DictionaryTermHintSourceProgressTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await sourceTermPlugin.transcribe(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                onProgress: onProgress,
                onSourceProgress: onSourceProgress
            ))
        }

        if languageSelection.languageHints.isEmpty,
           !dictionaryTermHints.isEmpty,
           let structuredTermHintPlugin = plugin as? StructuredDictionaryTermHintTranscriptionEnginePlugin {
            let result = try await structuredTermHintPlugin.transcribeStructured(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            )
            let _ = onProgress(result.text)
            return result
        }

        if languageSelection.languageHints.isEmpty,
           !dictionaryTermHints.isEmpty,
           let termHintPlugin = plugin as? DictionaryTermHintTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await termHintPlugin.transcribe(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                onProgress: onProgress
            ))
        }

        if languageSelection.languageHints.isEmpty,
           let sourcePlugin = plugin as? SourceProgressTranscriptionEnginePlugin {
            return Self.structuredResult(from: try await sourcePlugin.transcribe(
                audio: audio,
                language: languageSelection.requestedLanguage,
                translate: task == .translate,
                prompt: prompt,
                onProgress: onProgress,
                onSourceProgress: onSourceProgress
            ))
        }

        return try await transcribeWithResolvedLanguageSelection(
            plugin: plugin,
            audio: audio,
            languageSelection: languageSelection,
            task: task,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress
        )
    }

    nonisolated private static func structuredResult(
        from result: PluginTranscriptionResult
    ) -> PluginStructuredTranscriptionResult {
        PluginStructuredTranscriptionResult(
            text: result.text,
            detectedLanguage: result.detectedLanguage,
            segments: result.segments.map {
                PluginStructuredTranscriptionSegment(text: $0.text, start: $0.start, end: $0.end)
            }
        )
    }

    nonisolated private static func transcriptionSegments(
        from segments: [PluginStructuredTranscriptionSegment]
    ) -> [TranscriptionSegment] {
        segments.map {
            TranscriptionSegment(
                text: $0.text,
                start: $0.start,
                end: $0.end,
                speakerLabel: $0.speakerLabel,
                speakerConfidence: $0.speakerConfidence
            )
        }
    }

    nonisolated private static func transcriptionSegments(
        from segments: [PluginTranscriptionSegment]
    ) -> [TranscriptionSegment] {
        segments.map { TranscriptionSegment(text: $0.text, start: $0.start, end: $0.end) }
    }

    private func prepareEngineForTranscription(
        _ plugin: TranscriptionEnginePlugin,
        requestedLanguage: String?,
        cloudModelOverride: String?
    ) async throws -> String? {
        let preparationObserver = TranscriptionModelPreparation.observer
        preparationObserver?(true)
        defer { preparationObserver?(false) }

        let cloudModelOverride = effectiveModelOverride(cloudModelOverride)
        let modelOverride = applyCloudModelOverride(plugin: plugin, override: cloudModelOverride)
        let previousModelId = modelOverride.previousId
        let overrideRestoreId = modelOverride.restoreId

        do {
            if let cloudModelOverride {
                let selectedModelId = plugin.selectedModelId
                let expectedModelId: String
                if let selectedModelId,
                   selectedModelId != previousModelId || cloudModelOverride == previousModelId {
                    // Plugins may normalize legacy aliases during selectModel(). In that
                    // case the canonical selected ID is the model that must become ready.
                    expectedModelId = selectedModelId
                } else {
                    // If selection was rejected and the old ID remained unchanged, keep
                    // checking the requested ID so a different loaded model is not accepted.
                    // A replaced model counts as its replacement, which may already be selected.
                    expectedModelId = plugin.currentModelId(for: cloudModelOverride)
                }

                if pluginConfiguredState(
                    plugin,
                    selectedModelId: expectedModelId,
                    stopOnMismatchedSelection: true
                ) == true {
                    return overrideRestoreId
                }

                let restoreResult = await triggerRestoreModel(
                    plugin,
                    preferredModelId: expectedModelId
                )
                switch restoreResult {
                case .configured:
                    return overrideRestoreId
                case .failed(let message):
                    throw TranscriptionEngineError.modelLoadFailed(message)
                case .unavailable:
                    // Cloud plugins may not expose a local restore selector or a readable
                    // selected-model identifier. Their selectModel implementation is the
                    // source of truth, so preserve the existing configured behavior.
                    if plugin.isConfigured, plugin.selectedModelId == nil {
                        return overrideRestoreId
                    }
                    let prepared = await waitForPluginConfigured(
                        plugin,
                        selectedModelId: expectedModelId,
                        stopOnMismatchedSelection: true
                    )
                    guard prepared else {
                        throw modelNotLoadedError(for: plugin)
                    }
                    return overrideRestoreId
                }
            }

            if plugin.providerId == AppleSpeechModelSelection.providerId {
                let prepared = await triggerAppleSpeechModelPreparation(
                    plugin,
                    requestedLanguage: requestedLanguage
                )
                guard prepared else {
                    throw modelNotLoadedError(for: plugin)
                }
            } else if !plugin.isConfigured {
                let restoreResult = await triggerRestoreModel(
                    plugin,
                    joiningInFlightRestore: isDictationPrewarmInFlight(for: plugin)
                )
                if case .failed(let message) = restoreResult {
                    throw TranscriptionEngineError.modelLoadFailed(message)
                }
            }

            return overrideRestoreId
        } catch {
            restoreCloudModelOverride(plugin: plugin, previousId: overrideRestoreId)
            throw error
        }
    }

    private func modelNotLoadedError(for plugin: TranscriptionEnginePlugin) -> TranscriptionEngineError {
        plugin.providerId == AppleSpeechModelSelection.providerId
            ? .appleSpeechModelNotLoaded
            : .modelNotLoaded
    }

    private func triggerAppleSpeechModelPreparation(
        _ plugin: TranscriptionEnginePlugin,
        requestedLanguage: String?
    ) async -> Bool {
        let expectedModelId = requestedLanguage.flatMap {
            AppleSpeechModelSelection.preferredModelId(
                from: plugin.modelCatalog,
                localeIdentifier: $0,
                languageCode: $0,
                preferredModelId: plugin.selectedModelId,
                fallbackLocaleIdentifier: Locale.current.identifier,
                fallbackToFirst: false
            )
        }

        if requestedLanguage != nil, expectedModelId == nil, !plugin.modelCatalog.isEmpty {
            return false
        }

        guard let nsPlugin = plugin as? NSObject else {
            return plugin.isConfigured
                && expectedModelId.map { plugin.selectedModelId == $0 } != false
        }

        let languageSelector = NSSelectorFromString("triggerRestoreModelForLanguage:")
        if nsPlugin.responds(to: languageSelector) {
            let languageObject = requestedLanguage.map { $0 as NSString }
            _ = nsPlugin.perform(languageSelector, with: languageObject)
        } else if !plugin.isConfigured {
            let restoreSelector = NSSelectorFromString("triggerRestoreModel")
            if nsPlugin.responds(to: restoreSelector) {
                _ = nsPlugin.perform(restoreSelector)
            }
        }

        return await waitForPluginConfigured(
            plugin,
            selectedModelId: expectedModelId,
            stopOnMismatchedSelection: expectedModelId != nil
        )
    }

    /// Trigger model restore via ObjC dispatch (avoids Swift protocol witness table issues
    /// with dynamically loaded plugin bundles) and poll until ready.
    private func triggerRestoreModel(
        _ plugin: TranscriptionEnginePlugin,
        preferredModelId: String? = nil,
        joiningInFlightRestore: Bool = false
    ) async -> PluginRestoreResult {
        guard let nsPlugin = plugin as? NSObject else {
            return .unavailable
        }

        if !joiningInFlightRestore,
           !Self.performRestore(nsPlugin, preferredModelId: preferredModelId) {
            return .unavailable
        }

        let identityCheckModelId = plugin.selectedModelId == nil ? nil : preferredModelId
        switch await waitForPluginRestoreConfigured(
            plugin,
            selectedModelId: identityCheckModelId
        ) {
        case .configured:
            return .configured
        case .failed(let message):
            return .failed(message)
        case .timedOut(let activity):
            guard let activity else { return .unavailable }
            return .failed(Self.restoreTimeoutMessage(activity: activity))
        }
    }

    /// Asks the plugin to load `preferredModelId`, or its selection without a model-specific
    /// restore. Returns false when the plugin has no restore at all.
    private static func performRestore(_ nsPlugin: NSObject, preferredModelId: String?) -> Bool {
        let preferredRestoreSelector = NSSelectorFromString("triggerRestoreModelForModel:")
        let genericRestoreSelector = NSSelectorFromString("triggerRestoreModel")
        if let preferredModelId, nsPlugin.responds(to: preferredRestoreSelector) {
            _ = nsPlugin.perform(preferredRestoreSelector, with: preferredModelId as NSString)
        } else if nsPlugin.responds(to: genericRestoreSelector) {
            _ = nsPlugin.perform(genericRestoreSelector)
        } else {
            return false
        }
        return true
    }

    private func waitForPluginConfigured(
        _ plugin: TranscriptionEnginePlugin,
        selectedModelId: String? = nil,
        stopOnMismatchedSelection: Bool = false
    ) async -> Bool {
        for _ in 0..<pluginConfiguredWaitAttempts {
            if let configured = pluginConfiguredState(
                plugin,
                selectedModelId: selectedModelId,
                stopOnMismatchedSelection: stopOnMismatchedSelection
            ) {
                return configured
            }
            try? await Task.sleep(for: pluginConfiguredPollInterval)
        }

        return pluginConfiguredState(
            plugin,
            selectedModelId: selectedModelId,
            stopOnMismatchedSelection: stopOnMismatchedSelection
        ) ?? false
    }

    private func waitForPluginRestoreConfigured(
        _ plugin: TranscriptionEnginePlugin,
        selectedModelId: String? = nil
    ) async -> PluginRestoreWaitResult {
        var latestActivity: PluginSettingsActivity?

        for _ in 0..<pluginConfiguredWaitAttempts {
            if let configured = pluginConfiguredState(
                plugin,
                selectedModelId: selectedModelId,
                stopOnMismatchedSelection: selectedModelId != nil
            ) {
                return configured
                    ? .configured
                    : .failed(Self.mismatchedRestoreMessage(selectedModelId: selectedModelId))
            }
            if let activity = pluginSettingsActivity(plugin) {
                latestActivity = activity
                if activity.isError {
                    return .failed(activity.message)
                }
            }
            try? await Task.sleep(for: pluginConfiguredPollInterval)
            // Without this, the remaining attempts would run through without a pause.
            if Task.isCancelled { return .timedOut(activity: latestActivity) }
        }

        if let configured = pluginConfiguredState(
            plugin,
            selectedModelId: selectedModelId,
            stopOnMismatchedSelection: selectedModelId != nil
        ) {
            return configured
                ? .configured
                : .failed(Self.mismatchedRestoreMessage(selectedModelId: selectedModelId))
        }

        guard latestActivity != nil else {
            return .timedOut(activity: nil)
        }

        for _ in 0..<pluginRestoreBusyWaitAttempts {
            if let configured = pluginConfiguredState(
                plugin,
                selectedModelId: selectedModelId,
                stopOnMismatchedSelection: selectedModelId != nil
            ) {
                return configured
                    ? .configured
                    : .failed(Self.mismatchedRestoreMessage(selectedModelId: selectedModelId))
            }
            // The load may have finished since the check above, so the check below decides.
            guard let activity = pluginSettingsActivity(plugin) else { break }
            latestActivity = activity
            if activity.isError {
                return .failed(activity.message)
            }
            try? await Task.sleep(for: pluginConfiguredPollInterval)
            if Task.isCancelled { return .timedOut(activity: latestActivity) }
        }

        if let configured = pluginConfiguredState(
            plugin,
            selectedModelId: selectedModelId,
            stopOnMismatchedSelection: selectedModelId != nil
        ) {
            return configured
                ? .configured
                : .failed(Self.mismatchedRestoreMessage(selectedModelId: selectedModelId))
        }
        return .timedOut(activity: latestActivity)
    }

    private func pluginConfiguredState(
        _ plugin: TranscriptionEnginePlugin,
        selectedModelId: String?,
        stopOnMismatchedSelection: Bool
    ) -> Bool? {
        guard plugin.isConfigured else { return nil }
        guard let selectedModelId else { return true }
        let currentModelId = plugin.selectedModelId
        if currentModelId == selectedModelId { return true }
        if stopOnMismatchedSelection, currentModelId != nil { return false }
        return nil
    }

    private func pluginSettingsActivity(_ plugin: TranscriptionEnginePlugin) -> PluginSettingsActivity? {
        (plugin as? any PluginSettingsActivityReporting)?.currentSettingsActivity
    }

    private static func restoreTimeoutMessage(activity: PluginSettingsActivity) -> String {
        let message = activity.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            return "Timed out while restoring the selected model."
        }
        return "Timed out while restoring the selected model: \(message)."
    }

    private static func mismatchedRestoreMessage(selectedModelId: String?) -> String {
        guard let selectedModelId else {
            return "The plugin restored a different model than requested."
        }
        return "The plugin restored a different model than the requested model \"\(selectedModelId)\"."
    }
}

/// Keeps a local engine on one model while a transcription uses it (#2144). The Recorder
/// transcribes with its own model through a model override, which switches the engine to that
/// model and back for each part. Parakeet unloads a model as soon as another is selected, so a
/// dictation that queued behind a part ran on the Recorder's model, or failed with no model
/// loaded when the Recorder switched back. A transcription that switches the model now has the
/// engine to itself from the switch until it switches back: earlier transcriptions finish first
/// and later ones wait. Transcriptions that keep the model share the engine as before, so
/// engines that transcribe in parallel keep doing so. Waiters go in order of arrival.
@MainActor
final class EngineModelUseLock {
    private struct Waiter {
        let id: UUID
        let switchesModel: Bool
        let hold: ObjectIdentifier?
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct EngineUse {
        var users = 0
        var switching = false
        /// The hold whose switch this is; its transcriptions share the engine during the switch.
        var hold: ObjectIdentifier?
        var waiters: [Waiter] = []
    }

    private var engines: [String: EngineUse] = [:]

    /// Whether a transcription that switches the engine's model holds it or waits for it.
    func hasSwitch(_ providerId: String) -> Bool {
        guard let use = engines[providerId] else { return false }
        return use.switching || use.waiters.contains(where: \.switchesModel)
    }

    /// Whether a transcription waits for the engine.
    func hasWaiters(_ providerId: String) -> Bool {
        engines[providerId]?.waiters.isEmpty == false
    }

    /// Whether a hold's switch has the engine while none of the hold's transcriptions runs.
    func isIdleHold(_ providerId: String) -> Bool {
        guard let use = engines[providerId] else { return false }
        return use.switching && use.hold != nil && use.users == 1
    }

    /// Returns once the transcription may use the engine. Pair it with `release`. A task
    /// cancelled while it waits leaves the queue and gets a `CancellationError`. A switch with a
    /// hold lets the hold's transcriptions in until it is released; see `EngineModelHold`.
    func acquire(_ providerId: String, switchesModel: Bool, hold: ObjectIdentifier? = nil) async throws {
        var use = engines[providerId] ?? EngineUse()
        // The hold's own transcriptions don't queue: the transcriptions waiting behind its switch
        // could never go first.
        let isHoldsTranscription = hold != nil && use.hold == hold && !switchesModel
        if use.waiters.isEmpty || isHoldsTranscription,
           Self.admits(use, switchesModel: switchesModel, hold: hold) {
            Self.enter(&use, switchesModel: switchesModel, hold: hold)
            engines[providerId] = use
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                engines[providerId, default: EngineUse()].waiters.append(
                    Waiter(id: id, switchesModel: switchesModel, hold: hold, continuation: continuation)
                )
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiter(id, of: providerId) }
        }
        // A release can let this waiter in before the cancellation above reaches the queue.
        if Task.isCancelled {
            release(providerId, switchesModel: switchesModel)
            throw CancellationError()
        }
    }

    func release(_ providerId: String, switchesModel: Bool) {
        guard var use = engines[providerId] else { return }
        use.users -= 1
        if switchesModel {
            use.switching = false
            use.hold = nil
        }
        admitWaiters(&use)
        store(use, for: providerId)
    }

    private func cancelWaiter(_ id: UUID, of providerId: String) {
        // A waiter let in before the cancellation arrived keeps the engine; its caller releases it.
        guard var use = engines[providerId],
              let index = use.waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = use.waiters.remove(at: index)
        // A switch that waited at the head may have held back the transcriptions behind it.
        admitWaiters(&use)
        store(use, for: providerId)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func admitWaiters(_ use: inout EngineUse) {
        while let next = use.waiters.first,
              Self.admits(use, switchesModel: next.switchesModel, hold: next.hold) {
            use.waiters.removeFirst()
            Self.enter(&use, switchesModel: next.switchesModel, hold: next.hold)
            next.continuation.resume()
        }
    }

    private func store(_ use: EngineUse, for providerId: String) {
        engines[providerId] = use.users == 0 && use.waiters.isEmpty ? nil : use
    }

    private static func admits(_ use: EngineUse, switchesModel: Bool, hold: ObjectIdentifier?) -> Bool {
        if switchesModel { return use.users == 0 }
        return !use.switching || (hold != nil && use.hold == hold)
    }

    private static func enter(_ use: inout EngineUse, switchesModel: Bool, hold: ObjectIdentifier?) {
        use.users += 1
        if switchesModel {
            use.switching = true
            use.hold = hold
        }
    }
}

/// Keeps a local engine on the model of a model override across the transcriptions that run in
/// it, one after another. The Recorder transcribes a long recording in parts with its own model
/// (#2147), and each part switched the engine to that model and back. Cohere Transcribe (Local)
/// and Parakeet load a model again whenever another one is selected, so every part loaded the
/// Recorder's model and then the dictation's model in the background, and a dictation in between
/// often found its model still loading. In a hold the first transcription that needs the switch
/// makes it, and the engine stays on the hold's model until `switchBackEngineModel(of:)`. Other
/// transcriptions wait during that time as during one switch. When one waits, or a dictation
/// records on the engine, the engine switches back as soon as none of the hold's transcriptions
/// runs, so they go first.
/// Transcriptions run in the hold through `EngineModelHold.$current`.
final class EngineModelHold: Sendable {
    /// The hold the transcriptions of the current task run in.
    @TaskLocal static var current: EngineModelHold?

    let providerId: String
    let modelId: String

    fileprivate init(providerId: String, modelId: String) {
        self.providerId = providerId
        self.modelId = modelId
    }

    func holds(_ modelId: String?, of providerId: String) -> Bool {
        guard let modelId else { return false }
        return providerId == self.providerId
            && modelId.caseInsensitiveCompare(self.modelId) == .orderedSame
    }
}
