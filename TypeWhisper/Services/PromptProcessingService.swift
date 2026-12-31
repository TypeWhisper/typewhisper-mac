import AppKit
import Combine
import Foundation
@_spi(Host) import TypeWhisperPluginSDK
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper", category: "PromptProcessingService")

@MainActor
protocol ProcessActivityManaging {
    func withActivity<T>(
        options: ProcessInfo.ActivityOptions,
        reason: String,
        operation: () async throws -> T
    ) async rethrows -> T
}

@MainActor
protocol MemoryRetrieving: AnyObject {
    func retrieveRelevantMemories(for text: String) async -> String
}

@MainActor
struct DefaultProcessActivityManager: ProcessActivityManaging {
    func withActivity<T>(
        options: ProcessInfo.ActivityOptions,
        reason: String,
        operation: () async throws -> T
    ) async rethrows -> T {
        let activity = ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
        defer {
            ProcessInfo.processInfo.endActivity(activity)
        }

        return try await operation()
    }
}

/// A user-configured LLM attempt. This stays app-private: plugin protocols and
/// the local HTTP API continue to expose no fallback-chain surface.
struct LLMFallbackPriorityItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var providerId: String
    var modelId: String?
    var effortId: String?

    init(
        id: UUID = UUID(),
        providerId: String,
        modelId: String? = nil,
        effortId: String? = nil
    ) {
        self.id = id
        self.providerId = providerId
        self.modelId = modelId
        self.effortId = effortId
    }
}

struct LLMFallbackAttemptFailure: Equatable, Sendable {
    let providerId: String
    let modelId: String?
    let effortId: String?
    let reason: String
    /// The provider rejected the input as longer than its context window.
    var exceededContext = false
    /// The provider is missing, unavailable on this Mac or lacks its key.
    var isNotSetUp = false
}

/// Ask History skipped a provider the user has not allowed to receive excerpts.
struct AskHistoryConsentMissing: LocalizedError, Equatable {
    let providerName: String

    var errorDescription: String? {
        String(format: String(localized: "askHistory.consent.missing"), providerName)
    }
}

struct LLMFallbackExhaustedError: LocalizedError, Equatable {
    let failures: [LLMFallbackAttemptFailure]

    var errorDescription: String? {
        guard !failures.isEmpty else {
            return "No LLM fallbacks are configured."
        }

        let details = failures.map { failure in
            let selections = [failure.modelId, failure.effortId].compactMap { $0 }
            let target = selections.isEmpty
                ? failure.providerId
                : "\(failure.providerId) (\(selections.joined(separator: ", ")))"
            return "\(target): \(failure.reason)"
        }.joined(separator: " · ")
        return "No configured LLM fallback could process this text. \(details)"
    }
}

/// Another program asked through the API for a provider that answers with the user's personal plan.
struct PersonalLLMPlanRefusal: LocalizedError {
    var errorDescription: String? {
        "This provider uses a personal plan that only TypeWhisper itself may use. Choose another provider, or use an API key for it."
    }
}

private let usesPersonalLLMPlanSelector = NSSelectorFromString("usesPersonalLLMPlan")

extension LLMProviderPlugin {
    /// Whether requests go to a plan the user pays for personally, such as ChatGPT Plus, whose
    /// provider allows it for TypeWhisper but not for other programs. Plugins opt in through the
    /// Objective-C selector `usesPersonalLLMPlan` returning an `NSNumber`.
    var usesPersonalPlan: Bool {
        guard let object = self as? NSObject,
              object.responds(to: usesPersonalLLMPlanSelector),
              let value = object.perform(usesPersonalLLMPlanSelector)?.takeUnretainedValue() as? NSNumber else {
            return false
        }
        return value.boolValue
    }
}

private enum LLMFallbackAttemptError: LocalizedError {
    case emptyResult
    case modelUnavailable(String)
    case effortUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .emptyResult:
            "The LLM returned an empty result."
        case .modelUnavailable(let modelId):
            "The selected model \(modelId) is not available for this provider."
        case .effortUnavailable(let effortId):
            "The selected effort \(effortId) is not available for this provider and model."
        }
    }
}

@MainActor
class PromptProcessingService: ObservableObject {
    private enum ProcessingKind {
        case prompt
        case workflow(originalText: String)
    }

    private static let legacyPromptProviderKey = "llmProviderType"
    private static let legacyPromptModelKey = "llmCloudModel"

    private let userDefaults: UserDefaults
    private var isSynchronizingLegacySelection = false

    @Published private(set) var fallbackPriorityList: [LLMFallbackPriorityItem]

    /// Compatibility projections for the currently uninstantiated legacy prompt
    /// settings view. They always reflect the first fallback item and never write
    /// the old UserDefaults keys.
    @Published var selectedProviderId: String {
        didSet {
            guard !isSynchronizingLegacySelection else { return }
            let normalized = normalizeProviderId(selectedProviderId)
            guard normalized == selectedProviderId else {
                selectedProviderId = normalized
                return
            }
            replacePrimaryFallback(providerId: normalized, modelId: nil)
        }
    }
    @Published var selectedCloudModel: String {
        didSet {
            guard !isSynchronizingLegacySelection else { return }
            replacePrimaryFallback(
                providerId: selectedProviderId,
                modelId: Self.normalizedModelId(selectedCloudModel)
            )
        }
    }

    weak var memoryService: (any MemoryRetrieving)?
    weak var modelManagerService: ModelManagerService?
    private var appleIntelligenceProvider: LLMProvider?
    private var cancellables = Set<AnyCancellable>()
    var processActivityManager: any ProcessActivityManaging = DefaultProcessActivityManager()

    static let appleIntelligenceId = "appleIntelligence"

    var primaryFallbackItem: LLMFallbackPriorityItem? {
        fallbackPriorityList.first
    }

    var isAppleIntelligenceAvailable: Bool {
        if #available(macOS 26, *) {
            return appleIntelligenceProvider?.isAvailable ?? false
        }
        return false
    }

    /// Returns (id, displayName) pairs for all available providers.
    var availableProviders: [(id: String, displayName: String)] {
        var result: [(id: String, displayName: String)] = []

        if #available(macOS 26, *) {
            result.append((id: Self.appleIntelligenceId, displayName: "Apple Intelligence"))
        }

        for plugin in PluginManager.shared?.llmProviders ?? [] {
            result.append((id: plugin.llmProviderId, displayName: plugin.llmProviderDisplayName))
        }

        return result
    }

    var isCurrentProviderReady: Bool {
        primaryFallbackItem.map { isProviderReady($0.providerId) } ?? false
    }

    func isProviderReady(_ providerId: String) -> Bool {
        if providerId == Self.appleIntelligenceId {
            return isAppleIntelligenceAvailable
        }
        return PluginManager.shared?.llmProvider(for: providerId)?.isAvailable ?? false
    }

    /// Whether the provider answers with the user's personal plan, which other programs may not use.
    func usesPersonalPlan(_ providerId: String) -> Bool {
        PluginManager.shared?.llmProvider(for: normalizeProviderId(providerId))?.usesPersonalPlan ?? false
    }

    /// Returns supported models for a given provider.
    func modelsForProvider(_ providerId: String) -> [PluginModelInfo] {
        if providerId == Self.appleIntelligenceId {
            return []
        }
        return PluginManager.shared?.llmProvider(for: providerId)?.supportedModels ?? []
    }

    func effortsForProvider(_ providerId: String, modelId: String?) -> [PluginLLMEffortInfo] {
        guard providerId != Self.appleIntelligenceId,
              let provider = PluginManager.shared?.llmProvider(for: providerId),
              let effortProvider = provider as? any LLMEffortControllableProvider
        else { return [] }

        let resolvedModel = resolvedModelHint(
            for: provider,
            providerId: providerId,
            requestedModelId: modelId
        )
        return effortProvider.supportedEfforts(for: resolvedModel)
    }

    func defaultEffortId(for providerId: String, modelId: String?) -> String? {
        guard providerId != Self.appleIntelligenceId,
              let provider = PluginManager.shared?.llmProvider(for: providerId),
              let effortProvider = provider as? any LLMEffortControllableProvider
        else { return nil }

        let resolvedModel = resolvedModelHint(
            for: provider,
            providerId: providerId,
            requestedModelId: modelId
        )
        return effortProvider.defaultEffortId(for: resolvedModel)
    }

    /// Returns display name for a provider ID, retaining an unknown saved ID so
    /// the user can repair it rather than silently losing that fallback entry.
    func displayName(for providerId: String) -> String {
        if providerId == Self.appleIntelligenceId {
            return "Apple Intelligence"
        }
        return PluginManager.shared?.llmProvider(for: providerId)?.llmProviderDisplayName ?? providerId
    }

    /// Normalize a provider ID to match the plugin's stable runtime ID.
    /// Handles migration from old enum rawValues ("groq") to plugin IDs.
    func normalizeProviderId(_ id: String) -> String {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == Self.appleIntelligenceId { return trimmed }
        return PluginManager.shared?.llmProvider(for: trimmed)?.llmProviderId ?? trimmed
    }

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let initialList = Self.loadInitialFallbackPriorityList(from: userDefaults)
        self.fallbackPriorityList = initialList
        self.selectedProviderId = initialList.first?.providerId ?? Self.appleIntelligenceId
        self.selectedCloudModel = initialList.first?.modelId ?? ""

        setupProviders()
    }

    private func setupProviders() {
        if #available(macOS 26, *) {
            appleIntelligenceProvider = FoundationModelsProvider()
        }
    }

    func observePluginManager() {
        guard let pluginManager = PluginManager.shared else { return }
        pluginManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.validateSelectionAfterPluginLoad()
                self.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    /// Normalize migrated aliases only after plugins are loaded. Unknown items
    /// deliberately remain in the persisted order so they can become available
    /// again after an integration is reinstalled.
    func validateSelectionAfterPluginLoad() {
        setFallbackPriorityList(fallbackPriorityList, normalizeProviderIds: true)
        applyRecommendedLlmPairIfNeeded()
    }

    /// A recommended LLM pair becomes the default language model of a profile that still has the
    /// built-in default, once. The user can change it afterwards.
    func applyRecommendedLlmPairIfNeeded() {
        guard !userDefaults.bool(forKey: UserDefaultsKeys.managedLlmRecommendationApplied),
              let manager = PluginManager.shared,
              let recommended = manager.selectionPolicy.recommendedLlm,
              case .resolved(let providerId, let modelId) = manager.resolveLlmPair(recommended) else { return }
        let keepsBuiltInDefault = fallbackPriorityList.count == 1
            && fallbackPriorityList[0].providerId == Self.appleIntelligenceId
            && fallbackPriorityList[0].modelId == nil
        // A provider that is not ready yet would fail every call; a later plugin change retries.
        guard keepsBuiltInDefault, isProviderReady(providerId) else { return }
        userDefaults.set(true, forKey: UserDefaultsKeys.managedLlmRecommendationApplied)
        setFallbackPriorityList(
            [LLMFallbackPriorityItem(providerId: providerId, modelId: providerId == Self.appleIntelligenceId ? nil : modelId)],
            normalizeProviderIds: true
        )
    }

    // MARK: - Fallback list management

    /// An enforced LLM pair replaces the list for every call; the list stays as the user saved it
    /// for when the pair is removed, so it cannot be edited meanwhile.
    var isFallbackListLocked: Bool {
        PluginManager.shared?.selectionPolicy.enforcesLlm == true
    }

    func addLLMFallback(
        providerId: String,
        modelId: String? = nil,
        effortId: String? = nil
    ) {
        guard !isFallbackListLocked else { return }
        let normalizedProviderId = normalizeProviderId(providerId)
        guard !normalizedProviderId.isEmpty else { return }
        let normalizedModelId = Self.normalizedModelId(modelId)
        let normalizedEffortId = Self.normalizedEffortId(effortId)
        guard !fallbackPriorityList.contains(where: {
            $0.providerId == normalizedProviderId && $0.modelId == normalizedModelId
        }) else { return }

        setFallbackPriorityList(
            fallbackPriorityList + [
                LLMFallbackPriorityItem(
                    providerId: normalizedProviderId,
                    modelId: normalizedModelId,
                    effortId: normalizedEffortId
                )
            ],
            normalizeProviderIds: true
        )
    }

    func updateLLMFallback(
        _ item: LLMFallbackPriorityItem,
        providerId: String,
        modelId: String? = nil,
        effortId: String? = nil
    ) {
        guard !isFallbackListLocked,
              let index = fallbackPriorityList.firstIndex(where: { $0.id == item.id }) else { return }
        let normalizedProviderId = normalizeProviderId(providerId)
        guard !normalizedProviderId.isEmpty else { return }
        let normalizedModelId = Self.normalizedModelId(modelId)
        let normalizedEffortId = Self.normalizedEffortId(effortId)
        guard !fallbackPriorityList.enumerated().contains(where: { otherIndex, otherItem in
            otherIndex != index
                && otherItem.providerId == normalizedProviderId
                && otherItem.modelId == normalizedModelId
        }) else { return }

        var updated = fallbackPriorityList
        updated[index].providerId = normalizedProviderId
        updated[index].modelId = normalizedModelId
        updated[index].effortId = normalizedEffortId
        setFallbackPriorityList(updated, normalizeProviderIds: true)
    }

    func removeLLMFallback(_ item: LLMFallbackPriorityItem) {
        guard !isFallbackListLocked else { return }
        setFallbackPriorityList(
            fallbackPriorityList.filter { $0.id != item.id },
            normalizeProviderIds: false
        )
    }

    func moveLLMFallbacks(from source: IndexSet, to destination: Int) {
        guard !isFallbackListLocked, !source.isEmpty else { return }

        var items = fallbackPriorityList
        let validSource = source.filter { items.indices.contains($0) }.sorted()
        guard !validSource.isEmpty else { return }

        let movingItems = validSource.map { items[$0] }
        for index in validSource.reversed() {
            items.remove(at: index)
        }

        let removedBeforeDestination = validSource.filter { $0 < destination }.count
        let adjustedDestination = max(0, min(items.count, destination - removedBeforeDestination))
        items.insert(contentsOf: movingItems, at: adjustedDestination)
        setFallbackPriorityList(items, normalizeProviderIds: false)
    }

    /// Puts a provider and model first, for the button on a plugin's page. An entry that already
    /// names the pair moves up with its effort; every other entry stays in its order.
    func makeFirstLLMFallback(providerId: String, modelId: String?) {
        guard !isFallbackListLocked else { return }
        let normalizedProviderId = normalizeProviderId(providerId)
        guard !normalizedProviderId.isEmpty else { return }
        let normalizedModelId = Self.normalizedModelId(modelId)

        var items = fallbackPriorityList
        let item: LLMFallbackPriorityItem
        if let index = items.firstIndex(where: {
            normalizeProviderId($0.providerId) == normalizedProviderId && $0.modelId == normalizedModelId
        }) {
            item = items.remove(at: index)
        } else {
            item = LLMFallbackPriorityItem(providerId: normalizedProviderId, modelId: normalizedModelId)
        }
        items.insert(item, at: 0)
        setFallbackPriorityList(items, normalizeProviderIds: true)
    }

    /// Whether workflows that inherit the global list try this provider and model first: the
    /// enforced pair, or else the first entry. An entry without a model matches any model, because it
    /// uses the model the plugin selects; an entry with a model needs that model. An enforced pair
    /// that is unavailable or blocked stops every request, so no provider counts then.
    func isFirstLLMFallback(providerId: String, modelId: String?) -> Bool {
        let first: (providerId: String, modelId: String?)?
        switch PluginManager.shared?.enforcedLlmResolution {
        case .resolved(let enforcedProviderId, let enforcedModelId)?:
            first = (enforcedProviderId, enforcedModelId)
        case .unavailable?:
            return false
        case nil:
            first = fallbackPriorityList.first.map { ($0.providerId, $0.modelId) }
        }
        guard let first, normalizeProviderId(first.providerId) == normalizeProviderId(providerId) else {
            return false
        }
        guard let firstModelId = Self.normalizedModelId(first.modelId) else { return true }
        return Self.normalizedModelId(modelId) == firstModelId
    }

    /// Whether a plugin's page shows it as active for workflows: a request to it can run instead of
    /// failing over, and it is the enforced provider or else first with the model its page selects.
    /// An enforced pair runs on its own model, whatever the page selects.
    func isFirstLLMFallback(_ provider: any LLMProviderPlugin) -> Bool {
        guard canServeLLMRequests(provider) else { return false }
        if case .resolved(let enforcedProviderId, _)? = PluginManager.shared?.enforcedLlmResolution {
            return normalizeProviderId(enforcedProviderId) == normalizeProviderId(provider.llmProviderId)
        }
        return isFirstLLMFallback(providerId: provider.llmProviderId, modelId: modelSelectedInPlugin(provider))
    }

    /// The model a plugin's own settings select: its chosen model, else the model it recommends.
    /// Never the first catalog entry, because a page can show "None" while its catalog lists models.
    func modelSelectedInPlugin(_ provider: any LLMProviderPlugin) -> String? {
        let validIds = Set(modelsForProvider(provider.llmProviderId).map(\.id))
        let selectable = provider as? LLMModelSelectable
        let candidates = [selectable?.preferredModelId as? String, selectable?.defaultModelId as? String]
        return candidates.lazy.compactMap { Self.normalizedModelId($0) }.first { validIds.contains($0) }
    }

    /// Whether a request to this provider can run now: it is ready, or it is a local provider that
    /// loads its saved model on the first request.
    private func canServeLLMRequests(_ provider: any LLMProviderPlugin) -> Bool {
        let providerId = provider.llmProviderId
        guard let pluginManager = PluginManager.shared,
              pluginManager.llmProvider(for: providerId) != nil else { return false }
        if isProviderReady(providerId) { return true }
        guard Self.isLocalLLMProvider(provider),
              (provider as? NSObject)?.responds(to: NSSelectorFromString("triggerRestoreModel")) == true
        else { return false }
        return pluginManager.pluginId(ofLLMProvider: provider).map {
            TranscriptionEngineReadiness.hasPersistedRestorableModel(pluginId: $0)
        } == true
    }

    /// Whether the button on a plugin's page can put this provider first: a cloud provider needs
    /// its key and a model, a local one a loaded model or one it restores on the first request.
    /// A local entry follows whatever model the plugin serves, so it needs no selected model.
    func canMakeFirstLLMFallback(_ provider: any LLMProviderPlugin) -> Bool {
        guard !isFallbackListLocked, canServeLLMRequests(provider) else { return false }
        return Self.isLocalLLMProvider(provider) || modelSelectedInPlugin(provider) != nil
    }

    /// The button on a plugin's page: the provider with the model selected in it goes first. A
    /// local plugin serves only the model it has loaded, so its entry follows that model instead.
    func makeFirstLLMFallback(for provider: any LLMProviderPlugin) {
        guard canMakeFirstLLMFallback(provider) else { return }
        makeFirstLLMFallback(
            providerId: provider.llmProviderId,
            modelId: Self.isLocalLLMProvider(provider) ? nil : modelSelectedInPlugin(provider)
        )
    }

    // MARK: - Processing

    func process(
        prompt: String,
        text: String,
        providerOverride: String? = nil,
        cloudModelOverride: String? = nil,
        skipMemoryInjection: Bool = false
    ) async throws -> String {
        try await process(
            prompt: prompt,
            text: text,
            providerOverride: providerOverride,
            cloudModelOverride: cloudModelOverride,
            temperatureDirective: .inheritProviderSetting,
            effortOverride: nil,
            skipMemoryInjection: skipMemoryInjection
        )
    }

    func processWorkflow(prompt: String, text: String, behavior: WorkflowBehavior) async throws -> String {
        try await processWorkflow(
            prompt: prompt,
            text: text,
            providerOverride: behavior.providerId,
            cloudModelOverride: behavior.cloudModel,
            temperatureDirective: behavior.temperatureDirective,
            effortOverride: behavior.effortId
        )
    }

    /// - Parameter isForOtherProgram: Leaves out providers that answer with the user's personal plan.
    func processWorkflow(
        prompt: String,
        text: String,
        providerOverride: String?,
        cloudModelOverride: String?,
        temperatureDirective: PluginLLMTemperatureDirective,
        effortOverride: String? = nil,
        isForOtherProgram: Bool = false
    ) async throws -> String {
        // The plugin sees it too: the user can switch it to their plan until it sends the request.
        try await PluginLLMRequestOrigin.$isOtherProgram.withValue(isForOtherProgram) {
            try await execute(
                prompt: prompt,
                text: text,
                providerOverride: providerOverride,
                cloudModelOverride: cloudModelOverride,
                temperatureDirective: temperatureDirective,
                effortOverride: effortOverride,
                skipMemoryInjection: true,
                processingKind: .workflow(originalText: text)
            )
        }
    }

    static func requiresProcessActivityBudget(for plugin: any LLMProviderPlugin) -> Bool {
        isLocalLLMProvider(plugin)
    }

    /// Plugins that need no external credentials run their model on this Mac.
    static func isLocalLLMProvider(_ plugin: any LLMProviderPlugin) -> Bool {
        guard let setupStatus = plugin as? any LLMProviderSetupStatusProviding else {
            return false
        }
        return !setupStatus.requiresExternalCredentials
    }

    /// Set by the app from `AllowHistoryAsk`: false stops every Ask History
    /// request before it reaches a provider. Asked right before each request.
    var isHistoryAskAllowed: @MainActor () -> Bool = { true }

    /// Set by the app: Ask History then sends nothing to a provider off this Mac
    /// that the user has not allowed, whatever the panel showed.
    var requiresHistoryConsent = false

    /// Whether Ask History may send excerpts to a provider.
    func historyMaySend(to providerId: String) -> Bool {
        guard requiresHistoryConsent else { return true }
        switch historyProviderKind(of: providerId) {
        case .appleIntelligence, .local:
            return true
        case .cloud, .openAICompatible:
            return (userDefaults.stringArray(forKey: UserDefaultsKeys.askHistoryCloudConsents) ?? []).contains(providerId)
        }
    }

    /// The providers Ask History would try that send text off this Mac, by ID
    /// and name, in the order of the list. An OpenAI-compatible server counts
    /// as one, because its address can point anywhere.
    func historyCloudProviders(providerOverride: String? = nil) -> [(id: String, name: String)] {
        var seen = Set<String>()
        return candidates(providerOverride: providerOverride, cloudModelOverride: nil, effortOverride: nil)
            .map { normalizeProviderId($0.providerId) }
            .filter { id in
                switch historyProviderKind(of: id) {
                case .cloud, .openAICompatible: seen.insert(id).inserted
                case .appleIntelligence, .local: false
                }
            }
            .map { ($0, displayName(for: $0)) }
    }

    /// Prepares the provider that a workflow request with `providerOverride` tries first while
    /// the user still records: Apple Intelligence loads its model, a cloud provider connects.
    func prewarmWorkflowLLMProvider(providerOverride: String?) {
        guard let first = candidates(providerOverride: providerOverride, cloudModelOverride: nil, effortOverride: nil).first else {
            return
        }
        let providerId = normalizeProviderId(first.providerId)
        guard providerId == Self.appleIntelligenceId else {
            PluginHTTPClient.prepareConnection(for: Self.connectionPurpose(ofProvider: providerId))
            return
        }
        guard let provider = appleIntelligenceProvider, provider.isAvailable else {
            return
        }
        provider.prewarm()
    }

    private static func connectionPurpose(ofProvider providerId: String) -> String {
        "llm:\(providerId)"
    }

#if DEBUG
    func testingSetAppleIntelligenceProvider(_ provider: LLMProvider?) {
        appleIntelligenceProvider = provider
    }
#endif

    /// Whether workflow requests with `providerOverride` can reach an on-device model.
    /// Without an override any entry of the LLM fallback list may handle the
    /// request, so one local entry is enough. Unresolvable providers count as remote.
    func workflowUsesLocalLLMProvider(providerOverride: String?) -> Bool {
        candidates(providerOverride: providerOverride, cloudModelOverride: nil, effortOverride: nil)
            .contains { isLocalLLMProviderId($0.providerId) }
    }

    private func isLocalLLMProviderId(_ providerId: String) -> Bool {
        let normalizedId = normalizeProviderId(providerId)
        if normalizedId == Self.appleIntelligenceId {
            return true
        }
        guard let plugin = PluginManager.shared?.llmProvider(for: normalizedId) else {
            return false
        }
        return Self.isLocalLLMProvider(plugin)
    }

    /// The provider, model, and effort attempts a workflow request with these
    /// overrides resolves to right now. Without a provider override this is a
    /// snapshot of the mutable global LLM fallback list.
    func workflowProviderResolution(
        providerOverride: String?,
        cloudModelOverride: String?,
        effortOverride: String?
    ) -> WorkflowLLMProviderResolution {
        let attempts = candidates(
            providerOverride: providerOverride,
            cloudModelOverride: cloudModelOverride,
            effortOverride: effortOverride
        ).map { candidate in
            let providerId = normalizeProviderId(candidate.providerId)
            let modelId = PluginManager.shared?.llmProvider(for: providerId).map {
                resolvedModelHint(for: $0, providerId: providerId, requestedModelId: candidate.modelId)
            } ?? Self.normalizedModelId(candidate.modelId)
            return WorkflowLLMProviderResolution.Attempt(
                providerId: providerId,
                modelId: modelId,
                effortId: Self.normalizedEffortId(candidate.effortId)
            )
        }
        return WorkflowLLMProviderResolution(
            attempts: attempts,
            isLocal: attempts.contains { isLocalLLMProviderId($0.providerId) }
        )
    }

    /// The attempts `execute` makes: the enforced pair, the explicit provider, or the fallback list.
    private func candidates(
        providerOverride: String?,
        cloudModelOverride: String?,
        effortOverride: String?
    ) -> [LLMFallbackPriorityItem] {
        // An enforced pair replaces every workflow, prompt and request selection, without fallbacks.
        if case .resolved(let providerId, let modelId)? = PluginManager.shared?.enforcedLlmResolution {
            return [LLMFallbackPriorityItem(
                providerId: providerId,
                modelId: providerId == Self.appleIntelligenceId ? nil : modelId
            )]
        }
        guard let explicitProviderId = Self.trimmedOrNil(providerOverride) else {
            return fallbackPriorityList
        }
        return [
            LLMFallbackPriorityItem(
                providerId: normalizeProviderId(explicitProviderId),
                modelId: Self.normalizedModelId(cloudModelOverride),
                effortId: Self.normalizedEffortId(effortOverride)
            )
        ]
    }

    func process(
        prompt: String,
        text: String,
        providerOverride: String? = nil,
        cloudModelOverride: String? = nil,
        temperatureDirective: PluginLLMTemperatureDirective = .inheritProviderSetting,
        effortOverride: String? = nil,
        skipMemoryInjection: Bool = false
    ) async throws -> String {
        try await execute(
            prompt: prompt,
            text: text,
            providerOverride: providerOverride,
            cloudModelOverride: cloudModelOverride,
            temperatureDirective: temperatureDirective,
            effortOverride: effortOverride,
            skipMemoryInjection: skipMemoryInjection,
            processingKind: .prompt
        )
    }

    private func execute(
        prompt: String,
        text: String,
        providerOverride: String?,
        cloudModelOverride: String?,
        temperatureDirective: PluginLLMTemperatureDirective,
        effortOverride: String?,
        skipMemoryInjection: Bool,
        processingKind: ProcessingKind
    ) async throws -> String {
        let totalStart = ContinuousClock.now
        var effectivePrompt = prompt

        if !skipMemoryInjection, let memoryService {
            let memoryStart = ContinuousClock.now
            let memoryContext = await memoryService.retrieveRelevantMemories(for: text)
            try Task.checkCancellation()
            logger.info("Prompt memory retrieval finished in \(ContinuousClock.now - memoryStart)")
            if !memoryContext.isEmpty {
                effectivePrompt = memoryContext + "\n\n" + prompt
            }
        } else if skipMemoryInjection {
            logger.info("Prompt memory retrieval skipped")
        }

        if let reason = PluginManager.shared?.enforcedLlmResolution?.unavailableReason {
            throw ManagedPolicyRefusal(reason: reason)
        }
        let usesFallbackList = Self.trimmedOrNil(providerOverride) == nil
            && PluginManager.shared?.enforcedLlmResolution == nil
        var candidates = self.candidates(
            providerOverride: providerOverride,
            cloudModelOverride: cloudModelOverride,
            effortOverride: effortOverride
        )

        guard !candidates.isEmpty else {
            throw LLMFallbackExhaustedError(failures: [])
        }
        if PluginLLMRequestOrigin.isOtherProgram {
            candidates.removeAll { usesPersonalPlan($0.providerId) }
            guard !candidates.isEmpty else { throw PersonalLLMPlanRefusal() }
        }

        var localProvidersUsed: [any LLMProviderPlugin] = []
        var localProviderIdentities: Set<ObjectIdentifier> = []
        defer {
            for provider in localProvidersUsed {
                modelManagerService?.endAutoUnloadProtectedUse(of: provider)
            }
        }

        var failures: [LLMFallbackAttemptFailure] = []
        // When every candidate is refused, the refusal is the answer, not exhaustion.
        var refusals: [Error] = []
        var emptyResultCount = 0
        var emptyProviderIds: Set<String> = []
        var firstEmptyCandidate: LLMFallbackPriorityItem?
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            let providerId = normalizeProviderId(candidate.providerId)
            let attemptText = inputText(
                for: processingKind,
                providerId: providerId,
                fallbackText: text
            )
            logger.info("Trying LLM fallback \(index + 1, privacy: .public) of \(candidates.count, privacy: .public): \(providerId, privacy: .public)")

            do {
                let providerResult = try await processSingleProvider(
                    providerId: providerId,
                    requestedModelId: candidate.modelId,
                    requestedEffortId: candidate.effortId,
                    prompt: effectivePrompt,
                    text: attemptText,
                    temperatureDirective: temperatureDirective,
                    onLocalProviderUsed: { provider in
                        let identity = ObjectIdentifier(provider)
                        guard localProviderIdentities.insert(identity).inserted else { return }
                        localProvidersUsed.append(provider)
                        modelManagerService?.beginAutoUnloadProtectedUse(of: provider)
                    }
                )
                try Task.checkCancellation()

                let result = outputText(
                    providerResult,
                    for: processingKind,
                    providerId: providerId
                )
                guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    // An explicit provider (no fallback list) has no second
                    // opinion available, so verify an empty result by re-running
                    // the same provider once: empty twice in a row is the
                    // prompt's intended output (e.g. an artifact-only transcript
                    // reduced to nothing), a lone empty is treated as a glitch.
                    if !usesFallbackList {
                        logger.info("Explicit provider returned an empty result; retrying once to confirm intent")
                        let retryResult = try await processSingleProvider(
                            providerId: providerId,
                            requestedModelId: candidate.modelId,
                            requestedEffortId: candidate.effortId,
                            prompt: effectivePrompt,
                            text: attemptText,
                            temperatureDirective: temperatureDirective,
                            onLocalProviderUsed: { provider in
                                let identity = ObjectIdentifier(provider)
                                guard localProviderIdentities.insert(identity).inserted else { return }
                                localProvidersUsed.append(provider)
                                modelManagerService?.beginAutoUnloadProtectedUse(of: provider)
                            }
                        )
                        try Task.checkCancellation()
                        let retryText = outputText(retryResult, for: processingKind, providerId: providerId)
                        if retryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            logger.info("Explicit provider returned empty twice; treating empty output as intentional")
                            return ""
                        }
                        logger.info("Prompt processing complete after empty-retry in \(ContinuousClock.now - totalStart), result length: \(retryText.count)")
                        return retryText
                    }
                    throw LLMFallbackAttemptError.emptyResult
                }

                logger.info("Prompt processing complete in \(ContinuousClock.now - totalStart), result length: \(result.count)")
                return result
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                if Self.isCancellation(error) {
                    throw error
                }
                guard usesFallbackList else {
                    throw error
                }

                if error is ManagedPolicyRefusal || error is PersonalLLMPlanRefusal {
                    refusals.append(error)
                }
                if case LLMFallbackAttemptError.emptyResult = error {
                    emptyResultCount += 1
                    emptyProviderIds.insert(providerId)
                    if firstEmptyCandidate == nil {
                        firstEmptyCandidate = candidate
                    }
                }
                let failure = LLMFallbackAttemptFailure(
                    providerId: providerId,
                    modelId: candidate.modelId,
                    effortId: candidate.effortId,
                    reason: Self.failureReason(for: error),
                    exceededContext: LLMContextLimit.isExceeded(error)
                )
                failures.append(failure)
                logger.warning("LLM fallback \(index + 1, privacy: .public) failed for \(providerId, privacy: .public): \(failure.reason, privacy: .private(mask: .hash))")
            }
        }

        // Consensus is counted in independent providers, not attempts: the
        // fallback list may carry several models of one provider, and one
        // plugin answering empty twice is a single (possibly deterministic)
        // opinion, so that alone keeps the protective failure semantics.
        // Providers that failed with infrastructure errors (rate limit, network,
        // parse) cast no vote either way, so two distinct providers answering
        // empty are consensus even when a third never got to answer: the prompt
        // intentionally reduced the input to nothing (e.g. a silence-hallucination
        // artifact stripped by the user's instructions), and empty is surfaced as
        // the intended output instead of failing the pipeline onto the raw text.
        if emptyProviderIds.count >= 2 {
            logger.info("\(emptyProviderIds.count, privacy: .public) independent LLM providers returned an empty result; treating empty output as intentional")
            return ""
        }

        // Mixed outcome: exactly one provider answered "empty" while every other
        // attempt failed with an infrastructure error that carries no opinion
        // about the content. No independent second opinion is obtainable, so the
        // lone opinion is confirmed by re-running the same provider once - the
        // same, deliberately weaker, same-provider semantics the explicit
        // workflow-provider path uses above: empty twice is intent, a lone empty
        // stays a glitch. A single provider glitching to empty with no other
        // attempt made keeps the protective failure semantics unchanged.
        if let candidate = firstEmptyCandidate, emptyProviderIds.count == 1, failures.count > emptyResultCount {
            let retryProviderId = normalizeProviderId(candidate.providerId)
            logger.info("Confirming lone empty LLM opinion with a retry against \(retryProviderId, privacy: .public)")
            do {
                let retryResult = try await processSingleProvider(
                    providerId: retryProviderId,
                    requestedModelId: candidate.modelId,
                    requestedEffortId: candidate.effortId,
                    prompt: effectivePrompt,
                    text: inputText(for: processingKind, providerId: retryProviderId, fallbackText: text),
                    temperatureDirective: temperatureDirective,
                    onLocalProviderUsed: { provider in
                        let identity = ObjectIdentifier(provider)
                        guard localProviderIdentities.insert(identity).inserted else { return }
                        localProvidersUsed.append(provider)
                        modelManagerService?.beginAutoUnloadProtectedUse(of: provider)
                    }
                )
                try Task.checkCancellation()
                let retryText = outputText(retryResult, for: processingKind, providerId: retryProviderId)
                if retryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    logger.info("Empty output confirmed by retry; treating empty output as intentional")
                    return ""
                }
                logger.info("Retry produced content after an initial empty result")
                return retryText
            } catch {
                // Cancellation is never converted into an exhausted-fallback
                // failure or into text for insertion.
                if Task.isCancelled {
                    throw CancellationError()
                }
                if Self.isCancellation(error) {
                    throw error
                }
                let failure = LLMFallbackAttemptFailure(
                    providerId: retryProviderId,
                    modelId: candidate.modelId,
                    effortId: candidate.effortId,
                    reason: Self.failureReason(for: error),
                    exceededContext: LLMContextLimit.isExceeded(error)
                )
                failures.append(failure)
                logger.warning("Empty-confirmation retry failed for \(retryProviderId, privacy: .public): \(failure.reason, privacy: .private(mask: .hash))")
            }
        }

        if let refusal = refusals.first, refusals.count == failures.count {
            throw refusal
        }
        throw LLMFallbackExhaustedError(failures: failures)
    }

    // MARK: - History questions

    private static let openAICompatiblePluginId = "com.typewhisper.openai-compatible"

    /// Answers a question from excerpts of History.
    ///
    /// The providers are tried like those of `process`: the enforced pair, the
    /// given provider, or the fallback list in its order. Each gets as many
    /// excerpts as its context holds, and one that reports the input as too
    /// long is asked once more with fewer. Memories are not added, and the
    /// question is not wrapped as dictated text, which must not be answered.
    /// - Parameter candidates: The positions in the provider list to try, all by default.
    func answerHistoryQuestion(
        _ request: AskHistoryRequest,
        providerOverride: String? = nil,
        cloudModelOverride: String? = nil,
        effortOverride: String? = nil,
        candidates range: Range<Int>? = nil
    ) async throws -> AskHistoryAnswer {
        try await tryingHistoryProviders(
            providerOverride: providerOverride, cloudModelOverride: cloudModelOverride, effortOverride: effortOverride,
            candidates: range
        ) { candidate, onLocalProviderUsed in
            try await self.historyAnswer(to: request, from: candidate, onLocalProviderUsed: onLocalProviderUsed)
        }
    }

    /// The provider an overview is tried with first, and whether the overview
    /// is made from a summary of each recording. Apple Intelligence and the
    /// local models lose recordings when one prompt holds several; cloud
    /// models take them in one prompt.
    /// The provider list in runs of providers that write an overview the same
    /// way: Apple Intelligence and local models from summaries of each
    /// recording, the others from the recordings' beginnings.
    func historyOverviewRuns(providerOverride: String? = nil) -> [(candidates: Range<Int>, usesSummaries: Bool)] {
        let kinds = candidates(providerOverride: providerOverride, cloudModelOverride: nil, effortOverride: nil).map {
            switch historyProviderKind(of: normalizeProviderId($0.providerId)) {
            case .appleIntelligence, .local: true
            case .openAICompatible, .cloud: false
            }
        }
        var runs: [(candidates: Range<Int>, usesSummaries: Bool)] = []
        for (index, usesSummaries) in kinds.enumerated() {
            if let last = runs.last, last.usesSummaries == usesSummaries {
                runs[runs.count - 1].candidates = last.candidates.lowerBound..<index + 1
            } else {
                runs.append((index..<index + 1, usesSummaries))
            }
        }
        return runs
    }

    /// Summarizes one recording for an overview. `passages` hold its text in
    /// order; a recording longer than the provider's context is summarized in
    /// parts, and the parts' summaries are then made into one.
    func summarizeHistoryRecording(
        passages: [String],
        title: String?,
        language: String? = nil,
        providerOverride: String? = nil,
        cloudModelOverride: String? = nil,
        effortOverride: String? = nil,
        candidates range: Range<Int>? = nil
    ) async throws -> (text: String, providerId: String) {
        try await tryingHistoryProviders(
            providerOverride: providerOverride, cloudModelOverride: cloudModelOverride, effortOverride: effortOverride,
            candidates: range
        ) { candidate, onLocalProviderUsed in
            let providerId = self.normalizeProviderId(candidate.providerId)
            var maximumCharacters = AskHistoryBudget.summaryCharacters(for: self.historyProviderKind(of: providerId))
            while true {
                do {
                    let summary = try await self.summary(
                        of: AskHistoryBudget.parts(of: passages, maximumCharacters: maximumCharacters), title: title,
                        language: language, maximumCharacters: maximumCharacters,
                        from: candidate, onLocalProviderUsed: onLocalProviderUsed
                    )
                    // A summary cites nothing; one that is only a citation is empty.
                    let text = AskHistoryCitations.withoutCitations(summary).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { throw LLMFallbackAttemptError.emptyResult }
                    return (text, providerId)
                } catch where !Task.isCancelled && LLMContextLimit.isReported(by: error)
                    && maximumCharacters > AskHistoryBudget.minimumSummaryCharacters {
                    // Text such as Chinese takes more tokens per character.
                    maximumCharacters /= 2
                    logger.info("History summary exceeded the context of \(providerId, privacy: .public); trying smaller parts")
                }
            }
        }
    }

    private func summary(
        of parts: [String],
        title: String?,
        language: String?,
        maximumCharacters: Int,
        from candidate: LLMFallbackPriorityItem,
        onLocalProviderUsed: (any LLMProviderPlugin) -> Void
    ) async throws -> String {
        var summaries: [String] = []
        for (offset, part) in parts.enumerated() {
            try Task.checkCancellation()
            summaries.append(try await historyCompletion(
                from: candidate,
                instructions: AskHistoryPromptBuilder.summaryInstructions(language: language),
                prompt: AskHistoryPromptBuilder.summaryPrompt(of: part, title: title, part: offset + 1, partCount: parts.count),
                onLocalProviderUsed: onLocalProviderUsed
            ))
        }
        // The summaries of a very long recording are combined in batches that
        // fit like its parts, as the prompt writes them, and those again, until
        // one is left. A summary longer than half a batch is cut, so every
        // batch holds two or more.
        let longest = max((maximumCharacters - AskHistoryPromptBuilder.combinedSummaryPrompt(of: ["", ""]).count) / 2, 1)
        while summaries.count > 1 {
            summaries = summaries.map { $0.count > longest ? String($0.prefix(longest)) : $0 }
            var batches: [[String]] = []
            for summary in summaries {
                if let last = batches.last,
                   AskHistoryPromptBuilder.combinedSummaryPrompt(of: last + [summary]).count <= maximumCharacters {
                    batches[batches.count - 1].append(summary)
                } else {
                    batches.append([summary])
                }
            }
            var combined: [String] = []
            for batch in batches {
                guard batch.count > 1 else {
                    combined += batch
                    continue
                }
                try Task.checkCancellation()
                combined.append(try await historyCompletion(
                    from: candidate,
                    instructions: AskHistoryPromptBuilder.combinedSummaryInstructions(language: language),
                    prompt: AskHistoryPromptBuilder.combinedSummaryPrompt(of: batch),
                    onLocalProviderUsed: onLocalProviderUsed
                ))
            }
            summaries = combined
        }
        return summaries.first ?? ""
    }

    /// Asks a model to make a follow-up question stand alone and to name what
    /// to search for. Nil when no provider gave a usable plan, so the search
    /// goes on with the words of the question alone.
    func planHistoryFollowUp(
        question: String,
        history: [AskHistoryTurn],
        providerOverride: String? = nil,
        cloudModelOverride: String? = nil,
        effortOverride: String? = nil
    ) async -> AskHistoryFollowUpPlan? {
        let prompt = AskHistoryFollowUpPlan.prompt(question: question, history: history)
        return try? await tryingHistoryProviders(
            providerOverride: providerOverride, cloudModelOverride: cloudModelOverride, effortOverride: effortOverride
        ) { candidate, onLocalProviderUsed in
            let reply = try await self.historyCompletion(
                from: candidate,
                instructions: AskHistoryFollowUpPlan.instructions,
                prompt: prompt,
                onLocalProviderUsed: onLocalProviderUsed
            )
            // A reply that is no plan leaves the next provider to try.
            guard let plan = AskHistoryFollowUpPlan(reply: reply) else { throw LLMFallbackAttemptError.emptyResult }
            return plan
        }
    }

    /// A provider's reply to a prompt that is answered as it is. An empty reply is a failure.
    private func historyCompletion(
        from candidate: LLMFallbackPriorityItem,
        instructions: String,
        prompt: String,
        onLocalProviderUsed: (any LLMProviderPlugin) -> Void
    ) async throws -> String {
        // Measuring a prompt or an earlier step may have taken a moment.
        try Task.checkCancellation()
        // Also between the parts of one summary and before a retry.
        guard isHistoryAskAllowed() else {
            throw ManagedPolicyRefusal(reason: String(localized: "askHistory.managed.message"))
        }
        let reply = try await processSingleProvider(
            providerId: normalizeProviderId(candidate.providerId),
            requestedModelId: candidate.modelId,
            requestedEffortId: candidate.effortId,
            prompt: instructions,
            text: prompt,
            temperatureDirective: .inheritProviderSetting,
            answersPrompt: true,
            onLocalProviderUsed: onLocalProviderUsed
        )
        try Task.checkCancellation()
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw LLMFallbackAttemptError.emptyResult
        }
        return text
    }

    /// Runs `attempt` with the providers `process` would try: the enforced
    /// pair, the given provider, or the fallback list in its order, until one
    /// succeeds.
    private func tryingHistoryProviders<Result>(
        providerOverride: String?,
        cloudModelOverride: String?,
        effortOverride: String?,
        candidates range: Range<Int>? = nil,
        attempt: @MainActor (LLMFallbackPriorityItem, (any LLMProviderPlugin) -> Void) async throws -> Result
    ) async throws -> Result {
        if let reason = PluginManager.shared?.enforcedLlmResolution?.unavailableReason {
            throw ManagedPolicyRefusal(reason: reason)
        }
        let usesFallbackList = Self.trimmedOrNil(providerOverride) == nil
            && PluginManager.shared?.enforcedLlmResolution == nil
        var candidates = self.candidates(
            providerOverride: providerOverride,
            cloudModelOverride: cloudModelOverride,
            effortOverride: effortOverride
        )
        if let range {
            candidates = Array(candidates[range.clamped(to: candidates.indices)])
        }
        guard !candidates.isEmpty else {
            throw LLMFallbackExhaustedError(failures: [])
        }

        var localProvidersUsed: [any LLMProviderPlugin] = []
        defer {
            for provider in localProvidersUsed {
                modelManagerService?.endAutoUnloadProtectedUse(of: provider)
            }
        }
        var failures: [LLMFallbackAttemptFailure] = []
        var policyRefusals: [ManagedPolicyRefusal] = []
        for candidate in candidates {
            try Task.checkCancellation()
            do {
                guard isHistoryAskAllowed() else {
                    throw ManagedPolicyRefusal(reason: String(localized: "askHistory.managed.message"))
                }
                let providerId = normalizeProviderId(candidate.providerId)
                guard historyMaySend(to: providerId) else {
                    throw AskHistoryConsentMissing(providerName: displayName(for: providerId))
                }
                return try await attempt(candidate) { provider in
                    guard !localProvidersUsed.contains(where: { $0 === provider }) else { return }
                    localProvidersUsed.append(provider)
                    modelManagerService?.beginAutoUnloadProtectedUse(of: provider)
                }
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                guard usesFallbackList, !Self.isCancellation(error) else {
                    throw error
                }
                if let refusal = error as? ManagedPolicyRefusal {
                    policyRefusals.append(refusal)
                }
                let failure = LLMFallbackAttemptFailure(
                    providerId: normalizeProviderId(candidate.providerId),
                    modelId: candidate.modelId,
                    effortId: candidate.effortId,
                    reason: Self.failureReason(for: error),
                    exceededContext: LLMContextLimit.isReported(by: error),
                    isNotSetUp: Self.isNotSetUp(error)
                )
                failures.append(failure)
                logger.warning("History request failed for \(failure.providerId, privacy: .public): \(failure.reason, privacy: .private(mask: .hash))")
            }
        }
        if let refusal = policyRefusals.first, policyRefusals.count == failures.count {
            throw refusal
        }
        throw LLMFallbackExhaustedError(failures: failures)
    }

    private func historyAnswer(
        to request: AskHistoryRequest,
        from candidate: LLMFallbackPriorityItem,
        onLocalProviderUsed: (any LLMProviderPlugin) -> Void
    ) async throws -> AskHistoryAnswer {
        let providerId = normalizeProviderId(candidate.providerId)
        let kind = historyProviderKind(of: providerId)
        var budget = AskHistoryBudget.initial(for: kind, isOverview: request.overviewRecordCount != nil)
        var prompt = AskHistoryPromptBuilder.prompt(for: request, budget: budget)
        if kind == .appleIntelligence, let provider = appleIntelligenceProvider {
            (budget, prompt) = await measured(budget, prompt, of: request, for: provider)
        }

        var isRetry = false
        while true {
            do {
                let reply = try await historyCompletion(
                    from: candidate,
                    instructions: prompt.instructions,
                    prompt: prompt.singlePrompt,
                    onLocalProviderUsed: onLocalProviderUsed
                )
                // An answer of nothing but a citation of a missing source is empty.
                let text = AskHistoryCitations.withoutUnknownSources(reply, sourceCount: prompt.sources.count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    throw LLMFallbackAttemptError.emptyResult
                }
                return AskHistoryAnswer(
                    text: text,
                    sources: prompt.sources,
                    citedSources: AskHistoryCitations.numbers(in: text, sourceCount: prompt.sources.count),
                    providerId: providerId,
                    providerName: displayName(for: providerId)
                )
            } catch where !isRetry && !Task.isCancelled && LLMContextLimit.isReported(by: error) {
                logger.info("History answer exceeded the context of \(providerId, privacy: .public); asking again with fewer sources")
                isRetry = true
                budget = budget.compact(for: kind)
                prompt = AskHistoryPromptBuilder.prompt(for: request, budget: budget)
            }
        }
    }

    /// Fewer sources until the request fills no more of Apple Intelligence's
    /// context than answers stay correct with.
    private func measured(
        _ budget: AskHistoryBudget,
        _ prompt: AskHistoryPrompt,
        of request: AskHistoryRequest,
        for provider: LLMProvider
    ) async -> (AskHistoryBudget, AskHistoryPrompt) {
        var budget = budget
        var prompt = prompt
        for _ in 0..<8 {
            guard let tokens = await provider.inputTokens(instructions: prompt.instructions, prompt: prompt.singlePrompt) else {
                budget.sourceCharacters = min(budget.sourceCharacters, AskHistoryBudget.unmeasuredAppleIntelligenceSources)
                return (budget, AskHistoryPromptBuilder.prompt(for: request, budget: budget))
            }
            let limit = AskHistoryBudget.appleIntelligenceContextShare * Double(tokens.contextSize)
            guard Double(tokens.count) > limit, budget.sourceCharacters > 1_000 else { break }
            // By the characters the sources take now, and a little below the
            // share, because tokens per character vary.
            let fitting = Double(prompt.sourcesSection.count) * limit / Double(tokens.count) * 0.95
            budget.sourceCharacters = max(1_000, Int(fitting))
            prompt = AskHistoryPromptBuilder.prompt(for: request, budget: budget)
        }
        return (budget, prompt)
    }

    // MARK: - Requests from modules

    /// One provider a module's request can try.
    struct LanguageModelAttempt: Equatable, Sendable {
        var providerId: String
        var modelId: String?
        var effortId: String?
        var name: String
        var isLocal: Bool
        /// Nil for Apple Intelligence.
        var pluginId: String?
    }

    /// The providers a module's request can try, in the order `process` would:
    /// the pair an organization enforces, or the fallback list.
    func languageModelAttempts() throws -> [LanguageModelAttempt] {
        if let reason = PluginManager.shared?.enforcedLlmResolution?.unavailableReason {
            throw ManagedPolicyRefusal(reason: reason)
        }
        return candidates(providerOverride: nil, cloudModelOverride: nil, effortOverride: nil).map { candidate in
            let providerId = normalizeProviderId(candidate.providerId)
            let plugin = providerId == Self.appleIntelligenceId ? nil : PluginManager.shared?.llmProvider(for: providerId)
            return LanguageModelAttempt(
                providerId: providerId,
                modelId: Self.normalizedModelId(candidate.modelId),
                effortId: Self.normalizedEffortId(candidate.effortId),
                name: displayName(for: providerId),
                isLocal: isLocalLLMProviderId(providerId),
                pluginId: plugin.flatMap { PluginManager.shared?.pluginId(ofLLMProvider: $0) }
            )
        }
    }

    /// A provider's reply to a prompt that is answered as it is, trimmed. The
    /// managed policies for providers apply; memories are not added. A local
    /// model is kept loaded for the request.
    func answerModuleRequest(instructions: String, prompt: String, with attempt: LanguageModelAttempt) async throws -> String {
        // The organization may have enforced another pair since the module read the providers.
        try checkEnforcedPair(allows: attempt)
        var localProvidersUsed: [any LLMProviderPlugin] = []
        defer {
            for provider in localProvidersUsed {
                modelManagerService?.endAutoUnloadProtectedUse(of: provider)
            }
        }
        try Task.checkCancellation()
        let reply = try await processSingleProvider(
            providerId: attempt.providerId,
            requestedModelId: attempt.modelId,
            requestedEffortId: attempt.effortId,
            prompt: instructions,
            text: prompt,
            temperatureDirective: .inheritProviderSetting,
            answersPrompt: true,
            appliesHistoryAskPolicy: false,
            // Also once a local model has loaded, which can take a while.
            checkBeforeDispatch: { [weak self] in try self?.checkEnforcedPair(allows: attempt) }
        ) { [weak self] provider in
            guard !localProvidersUsed.contains(where: { $0 === provider }) else { return }
            localProvidersUsed.append(provider)
            self?.modelManagerService?.beginAutoUnloadProtectedUse(of: provider)
        }
        try Task.checkCancellation()
        return reply.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Throws when the organization blocks its enforced pair or enforces one other than `attempt`.
    private func checkEnforcedPair(allows attempt: LanguageModelAttempt) throws {
        guard let resolution = PluginManager.shared?.enforcedLlmResolution else { return }
        if let reason = resolution.unavailableReason {
            throw ManagedPolicyRefusal(reason: reason)
        }
        if case .resolved(let providerId, let modelId) = resolution {
            let enforcedProviderId = normalizeProviderId(providerId)
            let enforcedModelId = enforcedProviderId == Self.appleIntelligenceId ? nil : Self.normalizedModelId(modelId)
            guard attempt.providerId == enforcedProviderId, Self.normalizedModelId(attempt.modelId) == enforcedModelId else {
                throw ManagedPolicyRefusal(
                    reason: String(localized: "Your organization does not allow this language model provider.")
                )
            }
        }
    }

    /// The tokens a module's request takes with Apple Intelligence. Nil for
    /// other providers, which cannot count them.
    func moduleRequestInputTokens(
        instructions: String, prompt: String, with attempt: LanguageModelAttempt
    ) async -> (count: Int, contextSize: Int)? {
        guard attempt.providerId == Self.appleIntelligenceId, let provider = appleIntelligenceProvider else { return nil }
        return await provider.inputTokens(instructions: instructions, prompt: prompt)
    }

    private func historyProviderKind(of providerId: String) -> AskHistoryProviderKind {
        if providerId == Self.appleIntelligenceId {
            return .appleIntelligence
        }
        guard let plugin = PluginManager.shared?.llmProvider(for: providerId) else {
            return .cloud
        }
        if Self.isLocalLLMProvider(plugin) {
            return .local
        }
        return PluginManager.shared?.pluginId(ofLLMProvider: plugin) == Self.openAICompatiblePluginId
            ? .openAICompatible
            : .cloud
    }

    private func processSingleProvider(
        providerId: String,
        requestedModelId: String?,
        requestedEffortId: String?,
        prompt: String,
        text: String,
        temperatureDirective: PluginLLMTemperatureDirective,
        answersPrompt: Bool = false,
        appliesHistoryAskPolicy: Bool = true,
        checkBeforeDispatch: (() throws -> Void)? = nil,
        onLocalProviderUsed: (any LLMProviderPlugin) -> Void
    ) async throws -> String {
        if providerId == Self.appleIntelligenceId {
            if let refusal = PluginManager.shared?.providerPolicy.llmRefusal(
                pluginId: ManagedProviderPolicy.appleIntelligenceId,
                providerId: Self.appleIntelligenceId,
                locality: .local
            ) {
                throw ManagedPolicyRefusal(reason: refusal)
            }
            guard let provider = appleIntelligenceProvider, provider.isAvailable else {
                throw LLMError.notAvailable
            }

            logger.info("Processing prompt with Apple Intelligence")
            let providerStart = ContinuousClock.now
            do {
                let result = answersPrompt
                    ? try await provider.answer(instructions: prompt, prompt: text)
                    : try await provider.process(systemPrompt: prompt, userText: text)
                logger.info("Prompt provider call finished in \(ContinuousClock.now - providerStart)")
                // On-device: no token counts, but the provider still made the text.
                recordLLMRequest(
                    providerId: Self.appleIntelligenceId,
                    providerName: displayName(for: Self.appleIntelligenceId),
                    model: nil,
                    reports: []
                )
                return result
            } catch {
                logger.error("Prompt provider call failed after \(ContinuousClock.now - providerStart): \(error.localizedDescription)")
                throw error
            }
        }

        // Refused providers are not in the provider list; name the reason instead of a missing provider.
        if let refusal = PluginManager.shared?.llmPolicyRefusal(forProviderId: providerId) {
            throw ManagedPolicyRefusal(reason: refusal)
        }
        guard let plugin = PluginManager.shared?.llmProvider(for: providerId) else {
            throw LLMError.noProviderConfigured
        }
        if Self.requiresProcessActivityBudget(for: plugin) {
            onLocalProviderUsed(plugin)
        }
        try await restoreLocalProviderIfNeeded(plugin)
        guard plugin.isAvailable else {
            if let setupStatus = plugin as? any LLMProviderSetupStatusProviding,
               !setupStatus.requiresExternalCredentials {
                throw LLMError.providerNotReady(
                    setupStatus.unavailableReason ?? "This provider is not ready yet."
                )
            }
            // Such as a ChatGPT sign-in that ended, which no API key fixes.
            if let reason = (plugin as? any PluginAuthRoleStatusProviding)?.authStatus(for: .llm).unavailableReason {
                throw LLMError.providerNotReady(reason)
            }
            throw LLMError.noApiKey
        }

        try checkBeforeDispatch?()
        // A local model may have taken a while to load; Ask History may be off by now.
        if answersPrompt, appliesHistoryAskPolicy, !isHistoryAskAllowed() {
            throw ManagedPolicyRefusal(reason: String(localized: "askHistory.managed.message"))
        }
        let model = try resolvedModelId(
            for: plugin,
            providerId: providerId,
            requestedModelId: requestedModelId
        )
        let effort = try resolvedEffortId(
            for: plugin,
            model: model,
            requestedEffortId: requestedEffortId
        )
        logger.info("Processing prompt with plugin \(providerId)")
        let providerStart = ContinuousClock.now
        let usageCollector = PluginLLMUsageCollector()
        do {
            let result = try await withProcessActivityIfNeeded(for: plugin, providerId: providerId) {
                try await PluginLLMUsageReporting.$collector.withValue(usageCollector) {
                    try await PluginHTTPClient.$connectionPurpose.withValue(Self.connectionPurpose(ofProvider: providerId)) {
                        try await processWithPlugin(
                            plugin,
                            prompt: prompt,
                            text: text,
                            model: model,
                            temperatureDirective: temperatureDirective,
                            effort: effort
                        )
                    }
                }
            }
            logger.info("Prompt provider call finished in \(ContinuousClock.now - providerStart)")
            recordLLMRequest(
                providerId: providerId,
                providerName: plugin.llmProviderDisplayName,
                model: model,
                reports: usageCollector.reports
            )
            return result
        } catch {
            // A failed request still counts when the provider reported the tokens it used,
            // for example a reply cut off at the output limit.
            let reports = usageCollector.reports
            if !reports.isEmpty {
                recordLLMRequest(
                    providerId: providerId,
                    providerName: plugin.llmProviderDisplayName,
                    model: model,
                    reports: reports
                )
            }
            logger.error("Prompt provider call failed after \(ContinuousClock.now - providerStart): \(error.localizedDescription)")
            throw error is PluginPersonalPlanRefusal ? PersonalLLMPlanRefusal() : error
        }
    }

    /// Adds one provider request to the ledger of the work that installed one,
    /// such as a dictation. Without a ledger nothing is kept.
    private func recordLLMRequest(
        providerId: String,
        providerName: String?,
        model: String?,
        reports: [PluginLLMUsage]
    ) {
        LLMUsageLedger.current?.recordRequest(
            providerId: providerId,
            providerName: providerName,
            requestedModel: model,
            reports: reports
        )
    }

    private func processWithPlugin(
        _ plugin: any LLMProviderPlugin,
        prompt: String,
        text: String,
        model: String?,
        temperatureDirective: PluginLLMTemperatureDirective,
        effort: String?
    ) async throws -> String {
        if let combinedPlugin = plugin as? any LLMTemperatureAndEffortControllableProvider {
            return try await combinedPlugin.process(
                systemPrompt: prompt,
                userText: text,
                model: model,
                temperatureDirective: temperatureDirective,
                effort: effort
            )
        }

        if let effortAwarePlugin = plugin as? any LLMEffortControllableProvider {
            return try await effortAwarePlugin.process(
                systemPrompt: prompt,
                userText: text,
                model: model,
                effort: effort
            )
        }

        if let temperatureAwarePlugin = plugin as? any LLMTemperatureControllableProvider {
            return try await temperatureAwarePlugin.process(
                systemPrompt: prompt,
                userText: text,
                model: model,
                temperatureDirective: temperatureDirective
            )
        }

        return try await plugin.process(
            systemPrompt: prompt,
            userText: text,
            model: model
        )
    }

    private func restoreLocalProviderIfNeeded(_ plugin: any LLMProviderPlugin) async throws {
        guard Self.requiresProcessActivityBudget(for: plugin),
              !plugin.isAvailable,
              let nsPlugin = plugin as? NSObject else { return }

        let selector = NSSelectorFromString("triggerRestoreModel")
        guard nsPlugin.responds(to: selector) else { return }

        // An earlier dictation may have started the load. Asked again, the MLX plugin would load the
        // model a second time and drop the first result.
        let activity = (plugin as? any PluginSettingsActivityReporting)?.currentSettingsActivity
        if activity == nil || activity?.isError == true {
            nsPlugin.perform(selector)
        }
        for _ in 0..<300 {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(100))
            if plugin.isAvailable { return }

            if let activityReporter = plugin as? any PluginSettingsActivityReporting {
                guard let activity = activityReporter.currentSettingsActivity,
                      !activity.isError else { return }
            }
        }
    }

    private func withProcessActivityIfNeeded<T>(
        for plugin: any LLMProviderPlugin,
        providerId: String,
        operation: () async throws -> T
    ) async throws -> T {
        guard Self.requiresProcessActivityBudget(for: plugin) else {
            return try await operation()
        }

        // Keep local prompt processing on a high-priority activity budget, but do not
        // activate the app window. Stealing focus here breaks insertion because the
        // original target text field is no longer frontmost once the LLM step finishes.
        return try await processActivityManager.withActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Local prompt processing with \(providerId)"
        ) {
            try await operation()
        }
    }

    /// The provider plugin's recommended fallback when a priority entry has no
    /// explicit model selection. This is a runtime hint, never persisted back
    /// into the priority list.
    func defaultModelId(for providerId: String) -> String? {
        (PluginManager.shared?.llmProvider(for: providerId) as? LLMModelSelectable)?.defaultModelId as? String
    }

    private func resolvedModelHint(
        for plugin: any LLMProviderPlugin,
        providerId: String,
        requestedModelId: String?
    ) -> String? {
        (try? resolvedModelId(
            for: plugin,
            providerId: providerId,
            requestedModelId: requestedModelId
        )) ?? Self.normalizedModelId(requestedModelId)
    }

    private func resolvedModelId(
        for plugin: any LLMProviderPlugin,
        providerId: String,
        requestedModelId: String?
    ) throws -> String? {
        let availableModels = modelsForProvider(providerId)
        if let requestedModelId = Self.normalizedModelId(requestedModelId) {
            guard availableModels.isEmpty || availableModels.contains(where: { $0.id == requestedModelId }) else {
                throw LLMFallbackAttemptError.modelUnavailable(requestedModelId)
            }
            return requestedModelId
        }

        guard !availableModels.isEmpty else { return nil }
        let validIds = Set(availableModels.map(\.id))
        let preferredModelId = (plugin as? LLMModelSelectable)?.preferredModelId as? String
        if let preferredModelId, validIds.contains(preferredModelId) {
            return preferredModelId
        }
        if let providerDefaultModelId = defaultModelId(for: providerId),
           validIds.contains(providerDefaultModelId) {
            return providerDefaultModelId
        }
        return availableModels.first?.id
    }

    private func resolvedEffortId(
        for plugin: any LLMProviderPlugin,
        model: String?,
        requestedEffortId: String?
    ) throws -> String? {
        guard let requestedEffortId = Self.normalizedEffortId(requestedEffortId) else {
            return nil
        }
        guard let effortProvider = plugin as? any LLMEffortControllableProvider else {
            throw LLMFallbackAttemptError.effortUnavailable(requestedEffortId)
        }
        let supportedEfforts = effortProvider.supportedEfforts(for: model)
        if supportedEfforts.contains(where: { $0.id == requestedEffortId }) {
            return requestedEffortId
        }
        if supportedEfforts.isEmpty, plugin.supportedModels.isEmpty {
            return nil
        }
        throw LLMFallbackAttemptError.effortUnavailable(requestedEffortId)
    }

    private func inputText(
        for processingKind: ProcessingKind,
        providerId: String,
        fallbackText: String
    ) -> String {
        switch processingKind {
        case .prompt:
            fallbackText
        case .workflow(let originalText):
            providerId == Self.appleIntelligenceId
                ? originalText
                : TypeWhisperDictatedTextBoundary.wrap(originalText)
        }
    }

    private func outputText(
        _ result: String,
        for processingKind: ProcessingKind,
        providerId: String
    ) -> String {
        switch processingKind {
        case .prompt:
            result
        case .workflow(let originalText):
            providerId == Self.appleIntelligenceId
                ? result
                : TypeWhisperDictatedTextBoundary.sanitize(
                    result,
                    originalUserText: originalText,
                    fallbackToOriginalUserText: false
                )
        }
    }

    // MARK: - Persistence and migration

    private func replacePrimaryFallback(providerId: String, modelId: String?) {
        let normalizedProviderId = normalizeProviderId(providerId)
        guard !normalizedProviderId.isEmpty else { return }
        var items = fallbackPriorityList
        if let first = items.first {
            items[0] = LLMFallbackPriorityItem(
                id: first.id,
                providerId: normalizedProviderId,
                modelId: Self.normalizedModelId(modelId)
            )
        } else {
            items = [
                LLMFallbackPriorityItem(
                    providerId: normalizedProviderId,
                    modelId: Self.normalizedModelId(modelId)
                )
            ]
        }
        setFallbackPriorityList(items, normalizeProviderIds: true)
    }

    private func setFallbackPriorityList(
        _ items: [LLMFallbackPriorityItem],
        normalizeProviderIds: Bool
    ) {
        let normalized = normalizedFallbackPriorityList(
            items,
            normalizeProviderIds: normalizeProviderIds
        )
        guard normalized != fallbackPriorityList else {
            synchronizeLegacySelection()
            return
        }

        fallbackPriorityList = normalized
        persistFallbackPriorityList(normalized)
        synchronizeLegacySelection()
    }

    private func normalizedFallbackPriorityList(
        _ items: [LLMFallbackPriorityItem],
        normalizeProviderIds: Bool
    ) -> [LLMFallbackPriorityItem] {
        let normalizedItems = items.compactMap { item -> LLMFallbackPriorityItem? in
            let rawProviderId = item.providerId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawProviderId.isEmpty else { return nil }
            return LLMFallbackPriorityItem(
                id: item.id,
                providerId: normalizeProviderIds ? normalizeProviderId(rawProviderId) : rawProviderId,
                modelId: Self.normalizedModelId(item.modelId),
                effortId: Self.normalizedEffortId(item.effortId)
            )
        }
        return Self.deduplicatedFallbackPriorityList(normalizedItems)
    }

    private func synchronizeLegacySelection() {
        isSynchronizingLegacySelection = true
        selectedProviderId = fallbackPriorityList.first?.providerId ?? Self.appleIntelligenceId
        selectedCloudModel = fallbackPriorityList.first?.modelId ?? ""
        isSynchronizingLegacySelection = false
    }

    private func persistFallbackPriorityList(_ items: [LLMFallbackPriorityItem]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        userDefaults.set(data, forKey: UserDefaultsKeys.llmFallbackPriorityList)
    }

    private static func loadInitialFallbackPriorityList(from defaults: UserDefaults) -> [LLMFallbackPriorityItem] {
        if let data = defaults.data(forKey: UserDefaultsKeys.llmFallbackPriorityList),
           let decoded = try? JSONDecoder().decode([LLMFallbackPriorityItem].self, from: data) {
            let normalized = deduplicatedFallbackPriorityList(decoded.compactMap { item in
                let providerId = item.providerId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !providerId.isEmpty else { return nil }
                return LLMFallbackPriorityItem(
                    id: item.id,
                    providerId: providerId,
                    modelId: normalizedModelId(item.modelId),
                    effortId: normalizedEffortId(item.effortId)
                )
            })
            persistInitialFallbackPriorityList(normalized, to: defaults)
            return normalized
        }

        return migratedFallbackPriorityList(from: defaults)
    }

    private static func migratedFallbackPriorityList(from defaults: UserDefaults) -> [LLMFallbackPriorityItem] {
        var migrated: [LLMFallbackPriorityItem] = []
        if let workflowDefault = legacyFallbackItem(
            providerKey: UserDefaultsKeys.workflowDefaultLLMProviderId,
            modelKey: UserDefaultsKeys.workflowDefaultLLMCloudModel,
            defaults: defaults
        ) {
            migrated.append(workflowDefault)
        }
        if let promptDefault = legacyFallbackItem(
            providerKey: legacyPromptProviderKey,
            modelKey: legacyPromptModelKey,
            defaults: defaults
        ) {
            migrated.append(promptDefault)
        }
        if migrated.isEmpty {
            migrated = [LLMFallbackPriorityItem(providerId: appleIntelligenceId)]
        }

        let normalized = deduplicatedFallbackPriorityList(migrated)
        persistInitialFallbackPriorityList(normalized, to: defaults)
        return normalized
    }

    private static func legacyFallbackItem(
        providerKey: String,
        modelKey: String,
        defaults: UserDefaults
    ) -> LLMFallbackPriorityItem? {
        guard let providerId = trimmedOrNil(defaults.string(forKey: providerKey)) else { return nil }
        return LLMFallbackPriorityItem(
            providerId: providerId,
            modelId: normalizedModelId(defaults.string(forKey: modelKey))
        )
    }

    private static func persistInitialFallbackPriorityList(
        _ items: [LLMFallbackPriorityItem],
        to defaults: UserDefaults
    ) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: UserDefaultsKeys.llmFallbackPriorityList)
    }

    private static func deduplicatedFallbackPriorityList(
        _ items: [LLMFallbackPriorityItem]
    ) -> [LLMFallbackPriorityItem] {
        var seenPairs = Set<String>()
        var seenIDs = Set<UUID>()
        var result: [LLMFallbackPriorityItem] = []

        for item in items {
            let pairKey = "\(item.providerId)\u{001F}\(item.modelId ?? "")"
            guard seenPairs.insert(pairKey).inserted else { continue }
            let identifier = seenIDs.insert(item.id).inserted ? item.id : UUID()
            result.append(
                LLMFallbackPriorityItem(
                    id: identifier,
                    providerId: item.providerId,
                    modelId: item.modelId,
                    effortId: item.effortId
                )
            )
        }
        return result
    }

    private static func normalizedModelId(_ modelId: String?) -> String? {
        trimmedOrNil(modelId)
    }

    private static func normalizedEffortId(_ effortId: String?) -> String? {
        trimmedOrNil(effortId)
    }

    private static func trimmedOrNil(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    static func isNotSetUp(_ error: Error) -> Bool {
        switch error as? LLMError {
        case .notAvailable, .noProviderConfigured, .noApiKey, .providerNotReady: true
        default: false
        }
    }

    private static func failureReason(for error: Error) -> String {
        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? "Unknown provider failure." : description
    }

    struct ModelResolution: Equatable {
        let modelId: String?
        /// Historical resolution signal retained for the pure compatibility
        /// helper below. The fallback executor never writes it to persistence.
        let persistGlobally: Bool
    }

    /// Retained as a pure compatibility helper for existing model-resolution
    /// tests. The new fallback executor resolves models per list item and never
    /// writes a provider's transient choice into global state.
    static func resolveModel(
        requestedModel: String?,
        preferredModelId: String?,
        selectedCloudModel: String,
        availableModelIds: [String],
        providerDefaultModelId: String? = nil
    ) -> ModelResolution {
        guard !availableModelIds.isEmpty else {
            return ModelResolution(modelId: requestedModel, persistGlobally: false)
        }

        let validIds = Set(availableModelIds)
        if let requestedModel, validIds.contains(requestedModel) {
            return ModelResolution(modelId: requestedModel, persistGlobally: false)
        }

        if let preferredModelId, validIds.contains(preferredModelId) {
            return ModelResolution(modelId: preferredModelId, persistGlobally: true)
        }

        if !selectedCloudModel.isEmpty, validIds.contains(selectedCloudModel) {
            return ModelResolution(modelId: selectedCloudModel, persistGlobally: false)
        }

        let fallbackModelId = providerDefaultModelId.flatMap { validIds.contains($0) ? $0 : nil }
            ?? availableModelIds.first
        let isRepairingInvalidSelection = !selectedCloudModel.isEmpty
        return ModelResolution(
            modelId: fallbackModelId,
            persistGlobally: isRepairingInvalidSelection
        )
    }
}
