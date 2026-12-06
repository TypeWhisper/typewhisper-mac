import Foundation
import XCTest
@testable import TypeWhisper
import TypeWhisperPluginSDK

@MainActor
final class PromptProcessingModelResolutionTests: XCTestCase {
    private let models = ["gemini-2.0-flash", "gemini-2.5-flash", "gemini-flash-latest"]

    func testValidRequestedModelIsReturnedAndNotPersisted() {
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: "gemini-2.5-flash",
            preferredModelId: nil,
            selectedCloudModel: "",
            availableModelIds: models
        )

        XCTAssertEqual(resolution.modelId, "gemini-2.5-flash")
        XCTAssertFalse(resolution.persistGlobally)
    }

    func testPreferredModelIsResolvedAndPersistedWhenNothingSelected() {
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: nil,
            preferredModelId: "gemini-flash-latest",
            selectedCloudModel: "",
            availableModelIds: models
        )

        XCTAssertEqual(resolution.modelId, "gemini-flash-latest")
        XCTAssertTrue(resolution.persistGlobally)
    }

    func testAlphabeticalFallbackIsUsedButNeverPersisted() {
        // Core of the bug: when nothing is selected and the provider plugin
        // exposes no preference, the alphabetically-first (oldest) model must
        // be used for this run but must NOT be written into the legacy global,
        // or a retired model silently poisons every future run.
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: nil,
            preferredModelId: nil,
            selectedCloudModel: "",
            availableModelIds: models
        )

        XCTAssertEqual(resolution.modelId, "gemini-2.0-flash")
        XCTAssertFalse(resolution.persistGlobally)
    }

    func testProviderDefaultIsPreferredOverAlphabeticalFallback() {
        // When nothing is selected, the provider's recommended default beats
        // first-available — for Gemini the alphabetically-first model is the
        // retired gemini-2.0-flash, which would 404 even transiently.
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: nil,
            preferredModelId: nil,
            selectedCloudModel: "",
            availableModelIds: models,
            providerDefaultModelId: "gemini-flash-latest"
        )

        XCTAssertEqual(resolution.modelId, "gemini-flash-latest")
        XCTAssertFalse(resolution.persistGlobally)
    }

    func testProviderDefaultNotInAvailableModelsIsIgnored() {
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: nil,
            preferredModelId: nil,
            selectedCloudModel: "",
            availableModelIds: models,
            providerDefaultModelId: "not-a-listed-model"
        )

        XCTAssertEqual(resolution.modelId, "gemini-2.0-flash")
        XCTAssertFalse(resolution.persistGlobally)
    }

    func testInvalidNonEmptyGlobalIsRepairedToFallbackAndPersisted() {
        // A non-empty global that is no longer valid is self-healed to a valid
        // model and persisted, so the stale value is not retried forever.
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: "retired-model",
            preferredModelId: nil,
            selectedCloudModel: "retired-model",
            availableModelIds: models
        )

        XCTAssertEqual(resolution.modelId, "gemini-2.0-flash")
        XCTAssertTrue(resolution.persistGlobally)
    }

    func testInvalidNonEmptyGlobalIsRepairedToProviderDefault() {
        // Self-healing must repair to the provider's recommended default when
        // one exists, not adopt (and persist) the retired oldest model.
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: "retired-model",
            preferredModelId: nil,
            selectedCloudModel: "retired-model",
            availableModelIds: models,
            providerDefaultModelId: "gemini-flash-latest"
        )

        XCTAssertEqual(resolution.modelId, "gemini-flash-latest")
        XCTAssertTrue(resolution.persistGlobally)
    }

    func testValidSelectedCloudModelIsKeptWithoutRepersisting() {
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: nil,
            preferredModelId: nil,
            selectedCloudModel: "gemini-2.5-flash",
            availableModelIds: models
        )

        XCTAssertEqual(resolution.modelId, "gemini-2.5-flash")
        XCTAssertFalse(resolution.persistGlobally)
    }

    func testNoAvailableModelsReturnsRequestedModelWithoutPersisting() {
        let resolution = PromptProcessingService.resolveModel(
            requestedModel: "anything",
            preferredModelId: "preferred",
            selectedCloudModel: "global",
            availableModelIds: []
        )

        XCTAssertEqual(resolution.modelId, "anything")
        XCTAssertFalse(resolution.persistGlobally)
    }

    func testFallbackListMigratesWorkflowDefaultBeforeDistinctPromptDefault() throws {
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("Local LLM (MLX)", forKey: UserDefaultsKeys.workflowDefaultLLMProviderId)
        defaults.set("gemma-4-large", forKey: UserDefaultsKeys.workflowDefaultLLMCloudModel)
        defaults.set("Groq", forKey: "llmProviderType")
        defaults.set("llama-3.3", forKey: "llmCloudModel")

        let service = PromptProcessingService(userDefaults: defaults)

        XCTAssertEqual(
            service.fallbackPriorityList.map { ($0.providerId, $0.modelId) }.map { "\($0.0)|\($0.1 ?? "")" },
            ["Local LLM (MLX)|gemma-4-large", "Groq|llama-3.3"]
        )
        XCTAssertNotEqual(service.fallbackPriorityList[0].id, service.fallbackPriorityList[1].id)
        XCTAssertNotNil(defaults.data(forKey: UserDefaultsKeys.llmFallbackPriorityList))
        XCTAssertEqual(defaults.string(forKey: "llmProviderType"), "Groq")
    }

    func testExistingEmptyFallbackListDoesNotRemigrateLegacyDefaults() throws {
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(try JSONEncoder().encode([LLMFallbackPriorityItem]()), forKey: UserDefaultsKeys.llmFallbackPriorityList)
        defaults.set("Groq", forKey: "llmProviderType")
        defaults.set("llama-3.3", forKey: "llmCloudModel")

        let service = PromptProcessingService(userDefaults: defaults)

        XCTAssertTrue(service.fallbackPriorityList.isEmpty)
    }

    func testCorruptFallbackListRemigratesLegacyDefaults() throws {
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(Data("not valid fallback JSON".utf8), forKey: UserDefaultsKeys.llmFallbackPriorityList)
        defaults.set("Groq", forKey: "llmProviderType")
        defaults.set("llama-3.3", forKey: "llmCloudModel")

        let service = PromptProcessingService(userDefaults: defaults)

        XCTAssertEqual(
            service.fallbackPriorityList.map { "\($0.providerId)|\($0.modelId ?? "")" },
            ["Groq|llama-3.3"]
        )
    }

    func testFallbackListKeepsUUIDsAndOrderAcrossReorderAndReload() throws {
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let first = LLMFallbackPriorityItem(providerId: "Groq", modelId: "llama-3.3")
        let second = LLMFallbackPriorityItem(providerId: "Mistral", modelId: nil)
        defaults.set(
            try JSONEncoder().encode([first, second]),
            forKey: UserDefaultsKeys.llmFallbackPriorityList
        )

        let service = PromptProcessingService(userDefaults: defaults)
        service.moveLLMFallbacks(from: IndexSet(integer: 1), to: 0)

        XCTAssertEqual(service.fallbackPriorityList.map(\.id), [second.id, first.id])

        let reloaded = PromptProcessingService(userDefaults: defaults)
        XCTAssertEqual(reloaded.fallbackPriorityList.map(\.id), [second.id, first.id])
        XCTAssertEqual(reloaded.fallbackPriorityList.map(\.providerId), ["Mistral", "Groq"])
    }

    func testFallbackEffortPersistsAndLegacyPayloadDefaultsToProviderSetting() throws {
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(
            try JSONSerialization.data(withJSONObject: [[
                "id": UUID().uuidString,
                "providerId": "legacy-provider",
                "modelId": "legacy-model",
            ]]),
            forKey: UserDefaultsKeys.llmFallbackPriorityList
        )

        let service = PromptProcessingService(userDefaults: defaults)
        XCTAssertNil(service.fallbackPriorityList.first?.effortId)

        service.addLLMFallback(
            providerId: "Codex CLI",
            modelId: "gpt-5.6-sol",
            effortId: "high"
        )

        let reloaded = PromptProcessingService(userDefaults: defaults)
        let codex = try XCTUnwrap(reloaded.fallbackPriorityList.last)
        XCTAssertEqual(codex.providerId, "Codex CLI")
        XCTAssertEqual(codex.modelId, "gpt-5.6-sol")
        XCTAssertEqual(codex.effortId, "high")
    }

    func testFallbackListRejectsDuplicatePairsAndPersistsRemoval() throws {
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(
            try JSONEncoder().encode([LLMFallbackPriorityItem]()),
            forKey: UserDefaultsKeys.llmFallbackPriorityList
        )

        let service = PromptProcessingService(userDefaults: defaults)
        service.addLLMFallback(providerId: "Groq", modelId: "llama-3.3")
        service.addLLMFallback(providerId: "Groq", modelId: "llama-3.3")
        service.addLLMFallback(providerId: "Mistral")

        XCTAssertEqual(service.fallbackPriorityList.count, 2)
        let groq = try XCTUnwrap(service.fallbackPriorityList.first)
        let mistral = try XCTUnwrap(service.fallbackPriorityList.last)

        service.updateLLMFallback(mistral, providerId: "Groq", modelId: "llama-3.3")
        XCTAssertEqual(service.fallbackPriorityList.map(\.providerId), ["Groq", "Mistral"])

        service.removeLLMFallback(groq)
        let reloaded = PromptProcessingService(userDefaults: defaults)
        XCTAssertEqual(reloaded.fallbackPriorityList.map(\.id), [mistral.id])
        XCTAssertEqual(reloaded.fallbackPriorityList.map(\.providerId), ["Mistral"])
    }

    func testPluginPageButtonPutsItsPairFirstAndKeepsTheOtherFallbacks() throws {
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let local = LLMFallbackPriorityItem(providerId: "test-local", modelId: nil)
        let cloud = LLMFallbackPriorityItem(providerId: "test-cloud", modelId: "large", effortId: "high")
        defaults.set(try JSONEncoder().encode([local, cloud]), forKey: UserDefaultsKeys.llmFallbackPriorityList)

        let service = PromptProcessingService(userDefaults: defaults)
        // An entry without a model uses whatever the plugin selects.
        XCTAssertTrue(service.isFirstLLMFallback(providerId: "test-local", modelId: "any-model"))

        service.makeFirstLLMFallback(providerId: "test-router", modelId: "qwen")
        XCTAssertEqual(service.fallbackPriorityList.map(\.providerId), ["test-router", "test-local", "test-cloud"])
        XCTAssertEqual(service.fallbackPriorityList.first?.modelId, "qwen")
        XCTAssertTrue(service.isFirstLLMFallback(providerId: "test-router", modelId: "qwen"))
        XCTAssertFalse(service.isFirstLLMFallback(providerId: "test-router", modelId: "gpt"))
        XCTAssertFalse(service.isFirstLLMFallback(providerId: "test-local", modelId: "any-model"))

        // A pair that is already in the list moves up with its effort instead of being added twice.
        service.makeFirstLLMFallback(providerId: "test-cloud", modelId: "large")
        let reloaded = PromptProcessingService(userDefaults: defaults)
        XCTAssertEqual(reloaded.fallbackPriorityList.map(\.providerId), ["test-cloud", "test-router", "test-local"])
        XCTAssertEqual(reloaded.fallbackPriorityList.first?.id, cloud.id)
        XCTAssertEqual(reloaded.fallbackPriorityList.first?.effortId, "high")
    }

    func testPluginPageButtonNeedsAModelThePageSelects() throws {
        let directory = try TestSupport.makeTemporaryDirectory(prefix: "PluginPageModelSelection")
        defer { TestSupport.remove(directory) }
        let previousManager = PluginManager.shared
        defer { PluginManager.shared = previousManager }
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let provider = PageSelectionTestLLM()
        let local = LocalPageSelectionTestLLM()
        let manager = PluginManager(appSupportDirectory: directory)
        manager.loadedPlugins = [
            (provider as TypeWhisperPlugin, PageSelectionTestLLM.pluginId, "cloud"),
            (local, LocalPageSelectionTestLLM.pluginId, "local"),
        ].map { instance, id, locality in
            LoadedPlugin(
                manifest: PluginManifest(id: id, name: id, version: "1.0.0", principalClass: "Test", categories: ["llm"], locality: locality),
                instance: instance,
                bundle: Bundle.main,
                sourceURL: directory,
                isEnabled: true
            )
        }
        PluginManager.shared = manager
        let service = PromptProcessingService(userDefaults: defaults)

        // The page shows "None": the catalog lists models, but none of them is picked.
        XCTAssertNil(service.modelSelectedInPlugin(provider))
        XCTAssertFalse(service.canMakeFirstLLMFallback(provider))
        service.makeFirstLLMFallback(for: provider)
        XCTAssertFalse(service.fallbackPriorityList.contains { $0.providerId == provider.llmProviderId })

        // A recommended model counts, and stands in for a pick the catalog no longer lists.
        provider.recommended = "chat"
        provider.preferred = "retired"
        XCTAssertEqual(service.modelSelectedInPlugin(provider), "chat")

        provider.preferred = "whisper-1"
        XCTAssertTrue(service.canMakeFirstLLMFallback(provider))
        service.makeFirstLLMFallback(for: provider)
        XCTAssertEqual(service.fallbackPriorityList.first?.providerId, provider.llmProviderId)
        XCTAssertEqual(service.fallbackPriorityList.first?.modelId, "whisper-1")
        XCTAssertTrue(service.isFirstLLMFallback(provider))

        // A first entry with a model does not match a page that selects none.
        provider.preferred = nil
        provider.recommended = nil
        XCTAssertFalse(service.isFirstLLMFallback(provider))
        XCTAssertFalse(service.isFirstLLMFallback(providerId: provider.llmProviderId, modelId: nil))

        // A provider that cannot run, such as one without its key, is not active even when first.
        provider.preferred = "whisper-1"
        provider.available = false
        XCTAssertFalse(service.isFirstLLMFallback(provider))
        XCTAssertFalse(service.canMakeFirstLLMFallback(provider))

        // A loaded local model qualifies even when the plugin's pick is a model it did not load.
        XCTAssertNil(service.modelSelectedInPlugin(local))
        XCTAssertTrue(service.canMakeFirstLLMFallback(local))
        service.makeFirstLLMFallback(for: local)
        XCTAssertEqual(service.fallbackPriorityList.first?.providerId, local.llmProviderId)
        XCTAssertNil(service.fallbackPriorityList.first?.modelId)
        XCTAssertTrue(service.isFirstLLMFallback(local))
    }

    func testEmptyFallbackListThrowsAggregateErrorWithoutAttempts() async throws {
        let suiteName = "PromptProcessingModelResolutionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(
            try JSONEncoder().encode([LLMFallbackPriorityItem]()),
            forKey: UserDefaultsKeys.llmFallbackPriorityList
        )

        let service = PromptProcessingService(userDefaults: defaults)

        do {
            _ = try await service.process(prompt: "Fix grammar", text: "hello world")
            XCTFail("Expected an empty fallback list to fail")
        } catch let error as LLMFallbackExhaustedError {
            XCTAssertTrue(error.failures.isEmpty)
            XCTAssertEqual(error.localizedDescription, "No LLM fallbacks are configured.")
        } catch {
            XCTFail("Expected LLMFallbackExhaustedError, got \(error)")
        }
    }
}

@MainActor
final class PromptProcessingPrewarmTests: XCTestCase {
    private final class PrewarmCountingProvider: LLMProvider, @unchecked Sendable {
        var isAvailable = true
        private(set) var prewarmCount = 0

        func process(systemPrompt: String, userText: String) async throws -> String { userText }

        func prewarm() {
            prewarmCount += 1
        }
    }

    private func makeService(fallbackProviderIds: [String]) throws -> (PromptProcessingService, PrewarmCountingProvider) {
        let suiteName = "PromptProcessingPrewarmTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let items = fallbackProviderIds.map { LLMFallbackPriorityItem(providerId: $0) }
        defaults.set(try JSONEncoder().encode(items), forKey: UserDefaultsKeys.llmFallbackPriorityList)
        let service = PromptProcessingService(userDefaults: defaults)
        let provider = PrewarmCountingProvider()
        service.testingSetAppleIntelligenceProvider(provider)
        return (service, provider)
    }

    func testWorkflowWithAppleIntelligencePrewarmsIt() throws {
        let (service, provider) = try makeService(fallbackProviderIds: ["groq"])

        service.prewarmWorkflowLLMProvider(providerOverride: PromptProcessingService.appleIntelligenceId)

        XCTAssertEqual(provider.prewarmCount, 1)
    }

    func testFallbackListStartingWithAppleIntelligencePrewarmsIt() throws {
        let (service, provider) = try makeService(fallbackProviderIds: [PromptProcessingService.appleIntelligenceId, "groq"])

        service.prewarmWorkflowLLMProvider(providerOverride: nil)

        XCTAssertEqual(provider.prewarmCount, 1)
    }

    func testOtherFirstProviderOrUnavailableModelSkipsPrewarm() throws {
        let (service, provider) = try makeService(fallbackProviderIds: ["groq", PromptProcessingService.appleIntelligenceId])

        service.prewarmWorkflowLLMProvider(providerOverride: nil)
        service.prewarmWorkflowLLMProvider(providerOverride: "groq")
        provider.isAvailable = false
        service.prewarmWorkflowLLMProvider(providerOverride: PromptProcessingService.appleIntelligenceId)

        XCTAssertEqual(provider.prewarmCount, 0)
    }
}

private final class PageSelectionTestLLM: NSObject, LLMProviderPlugin, LLMModelSelectable, @unchecked Sendable {
    static let pluginId = "com.typewhisper.tests.page-selection"
    static let pluginName = "Page Selection LLM"
    var preferred: String?
    var recommended: String?
    var available = true

    required override init() {}

    var providerName: String { Self.pluginName }
    var isAvailable: Bool { available }
    var supportedModels: [PluginModelInfo] { ["whisper-1", "chat"].map { PluginModelInfo(id: $0, displayName: $0) } }
    @objc var preferredModelId: String? { preferred }
    @objc var defaultModelId: String? { recommended }
    func activate(host: HostServices) {}
    func deactivate() {}
    func process(systemPrompt: String, userText: String, model: String?) async throws -> String { userText }
}

/// A local plugin that still serves model "a" after a switch to "b" was cancelled.
private final class LocalPageSelectionTestLLM: NSObject, LLMProviderPlugin, LLMModelSelectable, LLMProviderSetupStatusProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.tests.page-selection-local"
    static let pluginName = "Local Page Selection LLM"

    required override init() {}

    var providerName: String { Self.pluginName }
    var isAvailable: Bool { true }
    var supportedModels: [PluginModelInfo] { [PluginModelInfo(id: "a", displayName: "A")] }
    var requiresExternalCredentials: Bool { false }
    var unavailableReason: String? { nil }
    @objc var preferredModelId: String? { "b" }
    func activate(host: HostServices) {}
    func deactivate() {}
    func process(systemPrompt: String, userText: String, model: String?) async throws -> String { userText }
}
