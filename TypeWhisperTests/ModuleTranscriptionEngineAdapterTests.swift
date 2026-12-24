import Combine
import Foundation
import TypeWhisperModuleKit
import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

@MainActor
final class ModuleTranscriptionEngineAdapterTests: XCTestCase {
    private static let enabledKey = "plugin.\(FakeEngine.engineID).enabled"
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        directory = try TestSupport.makeTemporaryDirectory()
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedEngine)
        UserDefaults.standard.removeObject(forKey: Self.enabledKey)
        PluginManager.temporaryFallbackEngine.withLock { $0 = nil }
        ManagedPolicySnapshotStore.shared.update(.empty)
        EventBus.shared = EventBus()
    }

    override func tearDown() async throws {
        PluginManager.shared = nil
        UserDefaults.standard.removeObject(forKey: Self.enabledKey)
        ManagedPolicySnapshotStore.shared.update(.empty)
        PluginManager.temporaryFallbackEngine.withLock { $0 = nil }
        TestSupport.remove(directory)
        try await super.tearDown()
    }

    // MARK: - Registration

    func testListsTheEngineAsALocalBuiltInEngine() throws {
        let engine = FakeEngine()
        let (manager, adapters) = install([engine])
        let adapter = try XCTUnwrap(adapters.first)

        XCTAssertEqual(manager.transcriptionEngines.map(\.providerId), [FakeEngine.engineID])
        let plugin = try XCTUnwrap(manager.loadedTranscriptionPlugin(for: FakeEngine.engineID))
        XCTAssertEqual(plugin.origin, .module)
        XCTAssertTrue(plugin.isBundled)
        XCTAssertEqual(plugin.manifest.resolvedLocality, .local)
        XCTAssertEqual(plugin.manifest.name, "Fake Engine")
        XCTAssertTrue(ModelManagerService().isLocalTranscriptionEngine(FakeEngine.engineID))

        let catalog = adapter.modelCatalog
        XCTAssertEqual(catalog.map(\.id), ["small", "large"])
        XCTAssertEqual(catalog.map(\.downloaded), [true, false])
        XCTAssertEqual(catalog.map(\.loaded), [false, false])
        XCTAssertEqual(catalog.first?.sizeDescription, "500 MB")
        XCTAssertEqual(adapter.downloadedModels.map(\.id), ["small"])
        XCTAssertEqual(adapter.selectedModelId, "small")
        XCTAssertFalse(adapter.isConfigured)
        // The selected model is on disk, so the app counts the engine as ready to load.
        XCTAssertEqual(
            UserDefaults.standard.string(forKey: "plugin.\(FakeEngine.engineID).loadedModel"),
            "small"
        )
    }

    func testReportsTheLanguagesAndFeaturesOfTheSelectedModel() throws {
        let engine = FakeEngine()
        let adapter = try XCTUnwrap(install([engine]).adapters.first)

        XCTAssertEqual(adapter.supportedLanguages, ["en", "de"])
        XCTAssertEqual(adapter.languagesForHostDetection, [])
        XCTAssertEqual(adapter.dictionaryTermsSupport, .supported)
        XCTAssertEqual(adapter.supportedLanguages(forModelId: "large"), ["en"])
        XCTAssertFalse(adapter.supportsDictionaryTerms(forModelId: "large").boolValue)

        adapter.selectModel("large")

        XCTAssertEqual(engine.selectedModelID, "large")
        XCTAssertEqual(adapter.selectedModelId, "large")
        // The large model needs a language from the app; it is not downloaded yet.
        XCTAssertEqual(adapter.languagesForHostDetection, ["en"])
        XCTAssertEqual(adapter.dictionaryTermsSupport, .unsupported)
        XCTAssertNil(UserDefaults.standard.string(forKey: "plugin.\(FakeEngine.engineID).loadedModel"))
    }

    func testLeavesOutAnEngineWhoseIdentifierIsTaken() {
        let (manager, adapters) = install([FakeEngine(), FakeEngine(id: FakeEngine.engineID.uppercased())])

        XCTAssertEqual(adapters.count, 1)
        XCTAssertEqual(manager.loadedPlugins.filter { $0.origin == .module }.count, 1)
    }

    // MARK: - Transcription

    func testTranscriptionLoadsTheSelectedModelAndPassesTheRequest() async throws {
        let engine = FakeEngine()
        install([engine])
        let modelManager = makeModelManager()

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0.1, count: 16_000),
            language: "de",
            task: .transcribe,
            prompt: "Ignored, Terms",
            dictionaryTermHints: [PluginDictionaryTermHint(text: "TypeWhisper"), PluginDictionaryTermHint(text: " Marco ")]
        )

        XCTAssertEqual(engine.prepareCalls, ["small"])
        let request = try XCTUnwrap(engine.requests.first)
        XCTAssertEqual(request.modelID, "small")
        XCTAssertEqual(request.samples.count, 16_000)
        XCTAssertEqual(request.language, "de")
        XCTAssertEqual(request.vocabulary, ["TypeWhisper", "Marco"])
        XCTAssertTrue(request.wantsWordTimestamps)
        XCTAssertEqual(result.text, "Module text")
        XCTAssertEqual(result.words.map(\.text), ["Module", "text"])
    }

    func testModelsWithoutFeaturesGetNoVocabularyAndNoWordRequest() async throws {
        let engine = FakeEngine()
        engine.selectedModelID = "large"
        engine.setState(.loaded, of: "large")
        let adapter = try XCTUnwrap(install([engine]).adapters.first)

        _ = try await adapter.transcribe(
            audio: Self.audio(seconds: 1),
            language: "en-US",
            translate: false,
            prompt: "TypeWhisper",
            dictionaryTermHints: [PluginDictionaryTermHint(text: "TypeWhisper")],
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
        )

        let request = try XCTUnwrap(engine.requests.first)
        XCTAssertEqual(request.vocabulary, [])
        XCTAssertFalse(request.wantsWordTimestamps)
        XCTAssertEqual(request.language, "en")
        XCTAssertEqual(engine.prepareCalls, [])
    }

    func testTermsComeFromThePromptWithoutHints() {
        XCTAssertEqual(ModuleTranscriptionEngineAdapter.vocabulary(hints: [], prompt: "Alpha, Beta"), ["Alpha", "Beta"])
    }

    func testRequestLanguageFollowsTheModelsList() {
        let detecting = FakeEngine.small(state: .loaded)
        let fixed = FakeEngine.large(state: .loaded)

        XCTAssertEqual(ModuleTranscriptionEngineAdapter.requestLanguage("de-DE", for: detecting), "de")
        XCTAssertNil(ModuleTranscriptionEngineAdapter.requestLanguage("fr", for: detecting))
        XCTAssertNil(ModuleTranscriptionEngineAdapter.requestLanguage(nil, for: detecting))

        // A model that cannot detect the language always gets one it lists.
        let bilingual = ModuleTranscriptionModel(
            id: "bilingual",
            displayName: "Bilingual",
            languages: ["en", "de"],
            detectsLanguage: false,
            state: .loaded
        )
        XCTAssertEqual(ModuleTranscriptionEngineAdapter.requestLanguage("fr", for: fixed, preferredLanguages: ["de-DE"]), "en")
        XCTAssertEqual(ModuleTranscriptionEngineAdapter.requestLanguage(nil, for: fixed, preferredLanguages: ["de-DE"]), "en")
        XCTAssertEqual(ModuleTranscriptionEngineAdapter.requestLanguage(nil, for: bilingual, preferredLanguages: ["fr-FR", "de-AT"]), "de")
        XCTAssertEqual(ModuleTranscriptionEngineAdapter.requestLanguage("auto", for: bilingual, preferredLanguages: ["fr"]), "en")
        XCTAssertEqual(ModuleTranscriptionEngineAdapter.requestLanguage("de", for: bilingual, preferredLanguages: ["en"]), "de")
    }

    func testReportsProgressAndStopsWhenTheAppAsks() async throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let adapter = try XCTUnwrap(install([engine]).adapters.first)
        let previews = LockedList<String>()
        let fractions = LockedList<Double>()

        _ = try await adapter.transcribe(
            audio: Self.audio(seconds: 2),
            language: nil,
            translate: false,
            prompt: nil,
            dictionaryTermHints: [],
            onProgress: { previews.append($0); return true },
            onSourceProgress: { fractions.append($0.fractionCompleted ?? -1); return true }
        )
        XCTAssertEqual(previews.items, ["Module", "Module text"])
        XCTAssertEqual(fractions.items, [0.5, 1])

        do {
            _ = try await adapter.transcribe(
                audio: Self.audio(seconds: 2),
                language: nil,
                translate: false,
                prompt: nil,
                dictionaryTermHints: [],
                onProgress: { _ in true },
                onSourceProgress: { _ in false }
            )
            XCTFail("Expected the transcription to stop")
        } catch is CancellationError {
            XCTAssertEqual(engine.stoppedAfterSteps, 1)
        }
    }

    // MARK: - Availability

    func testAnUnavailableEngineGivesWayAndComesBack() async throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let (manager, adapters) = install([engine])
        let adapter = try XCTUnwrap(adapters.first)
        let other = OtherEngine()
        manager.loadedPlugins.append(LoadedPlugin(
            manifest: PluginManifest(id: OtherEngine.pluginId, name: OtherEngine.pluginName, version: "1.0", principalClass: "OtherEngine", locality: PluginLocality.local.rawValue),
            instance: other,
            bundle: .main,
            sourceURL: directory,
            isEnabled: true
        ))
        let modelManager = makeModelManager()
        modelManager.restoreProviderSelection()
        XCTAssertEqual(modelManager.selectedProviderId, FakeEngine.engineID)

        engine.availability = .unavailable(reason: "Needs access.")
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, OtherEngine.providerIdentifier)
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), FakeEngine.engineID)
        XCTAssertEqual(adapter.authStatus(for: .transcription), .unavailable(reason: "Needs access."))
        XCTAssertFalse(adapter.isConfigured)
        do {
            _ = try await adapter.transcribe(audio: Self.audio(seconds: 1), language: nil, translate: false, prompt: nil)
            XCTFail("Expected the unavailable engine to refuse")
        } catch let TranscriptionEngineError.engineUnavailable(_, reason) {
            XCTAssertEqual(reason, "Needs access.")
        }

        engine.availability = .available
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, FakeEngine.engineID)
        XCTAssertEqual(adapter.authStatus(for: .transcription), .available)
    }

    // MARK: - Model lifecycle

    func testAutoUnloadFreesTheModelRightAway() throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        install([engine])
        let modelManager = makeModelManager()

        XCTAssertEqual(try modelManager.unloadModel(FakeEngine.engineID), "small")
        XCTAssertEqual(engine.unloadCount, 1)
        XCTAssertFalse(try XCTUnwrap(PluginManager.shared.transcriptionEngine(for: FakeEngine.engineID)).isConfigured)
    }

    func testAFailedPreparationReachesTheApp() async throws {
        let engine = FakeEngine()
        engine.prepareError = FakeError(message: "Not enough disk space.")
        install([engine])
        let modelManager = makeModelManager()

        do {
            try await modelManager.loadModel(FakeEngine.engineID, modelId: "small")
            XCTFail("Expected the load to fail")
        } catch let TranscriptionEngineError.modelLoadFailed(message) {
            XCTAssertEqual(message, "Not enough disk space.")
        }
    }

    func testDeactivatingStopsAPreparationTheAppAskedFor() async throws {
        let engine = FakeEngine()
        engine.holdsPreparations = true
        let (manager, adapters) = install([engine])
        let adapter = try XCTUnwrap(adapters.first)

        adapter.triggerRestoreModel(forModel: "small" as NSString)
        try await waitUntil { engine.heldPreparationCount == 1 }
        manager.setPluginEnabled(FakeEngine.engineID, enabled: false)
        XCTAssertEqual(engine.unloadCount, 1)
        engine.releasePreparations()

        // The engine ignores the stop and loads the model anyway; the app unloads it again.
        try await waitUntil { engine.unloadCount == 2 }
        XCTAssertEqual(engine.cancelledPreparations, 1)
        XCTAssertEqual(engine.models.first { $0.id == "small" }?.state, .downloaded)
        XCTAssertNil(adapter.currentSettingsActivity)
    }

    func testOnlyTheLatestPreparationReportsItsError() async throws {
        let engine = FakeEngine()
        engine.holdsPreparations = true
        engine.prepareErrors["small"] = FakeError(message: "Small failed.")
        let adapter = try XCTUnwrap(install([engine]).adapters.first)
        let previous = adapter.onStateChange
        var changes = 0
        adapter.onStateChange = {
            changes += 1
            previous?()
        }

        adapter.triggerRestoreModel(forModel: "small" as NSString)
        try await waitUntil { engine.heldPreparationCount == 1 }
        adapter.triggerRestoreModel(forModel: "large" as NSString)
        try await waitUntil { engine.heldPreparationCount == 2 }
        changes = 0

        // The superseded preparation fails: its model's state and its end both reach the app.
        engine.releaseFirstPreparation()
        try await waitUntil { changes >= 2 }
        XCTAssertEqual(adapter.currentSettingsActivity?.isError, false)

        engine.releasePreparations()
        try await waitUntil { engine.models.first { $0.id == "large" }?.state == .loaded }
        try await waitUntil { adapter.currentSettingsActivity == nil }
    }

    func testManagedSettingsCanRefuseModelDownloads() async throws {
        ManagedPolicySnapshotStore.shared.update(ManagedPolicyValidator.validate(
            ManagedPolicyRawReading(forcedValues: ["AllowModelDownloads": .boolean(false)]),
            revision: 1,
            readAt: Date()
        ))
        let engine = FakeEngine()
        engine.selectedModelID = "large"
        let adapter = try XCTUnwrap(install([engine]).adapters.first)
        let refusal = ManagedProviderPolicy(allowsModelDownloads: false).modelDownloadRefusal

        adapter.triggerRestoreModel(forModel: "large" as NSString)
        XCTAssertEqual(adapter.currentSettingsActivity?.message, refusal)
        do {
            _ = try await adapter.transcribe(audio: Self.audio(seconds: 1), language: nil, translate: false, prompt: nil)
            XCTFail("Expected the download to be refused")
        } catch let error as ManagedPolicyRefusal {
            XCTAssertEqual(error.reason, refusal)
        }
        XCTAssertEqual(engine.prepareCalls, [])

        // A model already on this Mac still loads.
        adapter.triggerRestoreModel(forModel: "small" as NSString)
        try await waitUntil { engine.models.first { $0.id == "small" }?.state == .loaded }
    }

    func testAQueuedTranscriptionLoadsTheModelAgainWhenItWasUnloaded() async throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let adapter = try XCTUnwrap(install([engine]).adapters.first)

        let result = try await transcribeAfterWaiting(adapter, engine: engine) {
            engine.unload()
        }

        XCTAssertEqual(result.text, "Module text")
        XCTAssertEqual(engine.prepareCalls, ["small"])
    }

    func testAQueuedTranscriptionDownloadsNoModelDeletedMeanwhile() async throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let adapter = try XCTUnwrap(install([engine]).adapters.first)

        do {
            _ = try await transcribeAfterWaiting(adapter, engine: engine) {
                try await engine.deleteModel("small")
            }
            XCTFail("Expected the transcription to stop")
        } catch TranscriptionEngineError.modelNotLoaded {}

        XCTAssertEqual(engine.prepareCalls, [])
        XCTAssertEqual(engine.models.first { $0.id == "small" }?.state, .notDownloaded)
    }

    func testAQueuedTranscriptionStopsWhenTheEngineWasDeactivated() async throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let (manager, adapters) = install([engine])
        let adapter = try XCTUnwrap(adapters.first)

        do {
            _ = try await transcribeAfterWaiting(adapter, engine: engine) {
                manager.setPluginEnabled(FakeEngine.engineID, enabled: false)
            }
            XCTFail("Expected the transcription to stop")
        } catch TranscriptionEngineError.engineUnavailable {}

        XCTAssertEqual(engine.prepareCalls, [])
        XCTAssertEqual(engine.models.first { $0.id == "small" }?.state, .downloaded)
    }

    func testAQueuedTranscriptionStopsWhenTheEngineWasTurnedOffAndOn() async throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let (manager, adapters) = install([engine])
        let adapter = try XCTUnwrap(adapters.first)

        do {
            _ = try await transcribeAfterWaiting(adapter, engine: engine) {
                manager.setPluginEnabled(FakeEngine.engineID, enabled: false)
                manager.setPluginEnabled(FakeEngine.engineID, enabled: true)
            }
            XCTFail("Expected the transcription to stop")
        } catch TranscriptionEngineError.engineUnavailable {}

        XCTAssertTrue(engine.requests.isEmpty)
    }

    func testAQueuedTranscriptionStopsWhenTheEngineIsDeactivatedRightAfterTheModelCheck() async throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let (manager, adapters) = install([engine])
        let adapter = try XCTUnwrap(adapters.first)

        do {
            _ = try await transcribeAfterWaiting(adapter, engine: engine) {
                // The next read, after the gate, still sees the model loaded.
                engine.afterNextModelsRead = {
                    manager.setPluginEnabled(FakeEngine.engineID, enabled: false)
                }
            }
            XCTFail("Expected the transcription to stop")
        } catch TranscriptionEngineError.engineUnavailable {}

        XCTAssertTrue(engine.requests.isEmpty)
    }

    func testAReloadStopsWhenTheEngineIsTurnedOffAndOnWhileItLoads() async throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let (manager, adapters) = install([engine])
        let adapter = try XCTUnwrap(adapters.first)
        engine.holdsPreparations = true

        let transcription = try await startTranscriptionAfterWaiting(adapter, engine: engine) {
            engine.unload()
        }
        try await waitUntil { engine.heldPreparationCount == 1 }
        manager.setPluginEnabled(FakeEngine.engineID, enabled: false)
        manager.setPluginEnabled(FakeEngine.engineID, enabled: true)
        engine.holdsPreparations = false
        engine.releasePreparations()

        do {
            _ = try await transcription.value
            XCTFail("Expected the transcription to stop")
        } catch TranscriptionEngineError.engineUnavailable {}
        XCTAssertTrue(engine.requests.isEmpty)
    }

    func testDeletingAModelKeepsTheEngineEnabled() async throws {
        let engine = FakeEngine()
        let (manager, _) = install([engine])

        try await manager.deleteDownloadedModel(pluginId: FakeEngine.engineID, modelId: "small")

        XCTAssertEqual(engine.deletedModels, ["small"])
        XCTAssertEqual(manager.transcriptionEngines.map(\.providerId), [FakeEngine.engineID])
    }

    func testDisablingAndManagedSettingsKeepTheEngine() throws {
        let engine = FakeEngine()
        engine.setState(.loaded, of: "small")
        let (manager, adapters) = install([engine])
        let adapter = try XCTUnwrap(adapters.first)

        manager.setPluginEnabled(FakeEngine.engineID, enabled: false)
        XCTAssertTrue(manager.transcriptionEngines.isEmpty)
        XCTAssertEqual(engine.unloadCount, 1)
        manager.setPluginEnabled(FakeEngine.engineID, enabled: true)
        XCTAssertTrue(manager.transcriptionEngines.first === adapter)

        var policy = ManagedProviderPolicy.unmanaged
        policy.allowedPlugins = ["com.example.other"]
        manager.applyProviderPolicy(policy)
        XCTAssertTrue(manager.transcriptionEngines.isEmpty)
        XCTAssertNotNil(manager.policyRefusals[FakeEngine.engineID])

        manager.applyProviderPolicy(.unmanaged)
        XCTAssertTrue(manager.transcriptionEngines.first === adapter)
        XCTAssertTrue(try XCTUnwrap(manager.loadedPlugins.first { $0.id == FakeEngine.engineID }).isEnabled)
    }

    func testUninstallLeavesTheEngine() {
        let (manager, _) = install([FakeEngine()])

        manager.unloadPlugin(FakeEngine.engineID)

        XCTAssertEqual(manager.transcriptionEngines.map(\.providerId), [FakeEngine.engineID])
    }

    // MARK: - Helpers

    @discardableResult
    private func install(_ engines: [FakeEngine]) -> (manager: PluginManager, adapters: [ModuleTranscriptionEngineAdapter]) {
        let manager = PluginManager(appSupportDirectory: directory)
        PluginManager.shared = manager
        let adapters = manager.registerModuleTranscriptionEngines(engines)
        return (manager, adapters)
    }

    private func makeModelManager() -> ModelManagerService {
        let modelManager = ModelManagerService()
        modelManager.selectProvider(FakeEngine.engineID)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 100,
            busyAttempts: 100,
            pollInterval: .milliseconds(10)
        )
        return modelManager
    }

    /// Starts a transcription while the local inference gate is busy and runs
    /// `meanwhile` once the transcription checked its model and waits for its turn.
    private func transcribeAfterWaiting(
        _ adapter: ModuleTranscriptionEngineAdapter,
        engine: FakeEngine,
        meanwhile: () async throws -> Void
    ) async throws -> PluginTranscriptionResult {
        try await startTranscriptionAfterWaiting(adapter, engine: engine, meanwhile: meanwhile).value
    }

    /// Like `transcribeAfterWaiting`, but returns once the transcription has its turn.
    private func startTranscriptionAfterWaiting(
        _ adapter: ModuleTranscriptionEngineAdapter,
        engine: FakeEngine,
        meanwhile: () async throws -> Void
    ) async throws -> Task<PluginTranscriptionResult, any Error> {
        let (release, releaseGate) = AsyncStream<Void>.makeStream()
        let holdsGate = LockedList<Bool>()
        let holder = Task.detached {
            try await PluginLocalInferenceGate.shared.withLock {
                holdsGate.append(true)
                for await _ in release {}
            }
        }
        try await waitUntil { !holdsGate.items.isEmpty }

        let audio = Self.audio(seconds: 1)
        let readsBefore = engine.modelReads
        let transcription = Task.detached {
            try await adapter.transcribe(audio: audio, language: nil, translate: false, prompt: nil)
        }
        // Before the gate the adapter reads the engine's models once to check
        // that the model is loaded; nothing else reads them meanwhile.
        try await waitUntil { engine.modelReads > readsBefore }
        do {
            try await meanwhile()
        } catch {
            releaseGate.finish()
            throw error
        }
        releaseGate.finish()
        try await holder.value
        return transcription
    }

    private func waitUntil(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        var attempts = 0
        while !condition(), attempts < 300 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "Timed out waiting", file: file, line: line)
    }

    private static func audio(seconds: Int) -> AudioData {
        let samples = [Float](repeating: 0.1, count: seconds * ModuleTranscriptionRequest.sampleRate)
        return AudioData(samples: samples, wavData: Data(), duration: TimeInterval(seconds))
    }
}

private struct FakeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class LockedList<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    var items: [Element] { lock.withLock { storage } }

    func append(_ element: Element) {
        lock.withLock { storage.append(element) }
    }
}

@MainActor
private final class FakeEngine: ModuleTranscriptionEngine {
    static let engineID = "com.example.fake-engine"

    nonisolated let id: String
    var displayName = "Fake Engine"
    var availability: ModuleTranscriptionAvailability = .available { didSet { changes.send() } }
    var models: [ModuleTranscriptionModel] {
        get {
            modelReads += 1
            let models = storedModels
            if let afterRead = afterNextModelsRead {
                afterNextModelsRead = nil
                afterRead()
            }
            return models
        }
        set {
            storedModels = newValue
            changes.send()
        }
    }
    /// How often `models` was read, so a test can tell when the adapter checked a model.
    private(set) var modelReads = 0
    /// Runs once right after the next read of `models`, which returns what it read before.
    var afterNextModelsRead: (() -> Void)?
    private var storedModels: [ModuleTranscriptionModel]
    var selectedModelID: String? = "small" { didSet { changes.send() } }

    var prepareCalls: [String] = []
    var prepareError: (any Error)?
    var prepareErrors: [String: any Error] = [:]
    var unloadCount = 0
    var deletedModels: [String] = []
    var requests: [ModuleTranscriptionRequest] = []
    var stoppedAfterSteps: Int?
    /// Holds each preparation until `releasePreparations()`, which then
    /// loads the model even when the preparation was cancelled.
    var holdsPreparations = false
    var cancelledPreparations = 0
    private var heldPreparations: [CheckedContinuation<Void, Never>] = []
    var heldPreparationCount: Int { heldPreparations.count }

    private let changes = PassthroughSubject<Void, Never>()

    init(id: String = FakeEngine.engineID) {
        self.id = id
        storedModels = [Self.small(state: .downloaded), Self.large(state: .notDownloaded)]
    }

    static func small(state: ModuleTranscriptionModelState) -> ModuleTranscriptionModel {
        ModuleTranscriptionModel(
            id: "small",
            displayName: "Small",
            detail: "500 MB",
            languages: ["en", "de"],
            detectsLanguage: true,
            features: [.wordTimestamps, .vocabulary],
            state: state
        )
    }

    static func large(state: ModuleTranscriptionModelState) -> ModuleTranscriptionModel {
        ModuleTranscriptionModel(
            id: "large",
            displayName: "Large",
            detail: "2 GB",
            languages: ["en"],
            detectsLanguage: false,
            state: state
        )
    }

    func setState(_ state: ModuleTranscriptionModelState, of modelID: String) {
        guard let index = models.firstIndex(where: { $0.id == modelID }) else { return }
        models[index].state = state
    }

    func selectModel(_ id: String) {
        guard models.contains(where: { $0.id == id }) else { return }
        unload()
        selectedModelID = id
    }

    func observeChanges(_ handler: @escaping @MainActor () -> Void) -> AnyCancellable {
        changes.sink { MainActor.assumeIsolated { handler() } }
    }

    func releasePreparations() {
        let held = heldPreparations
        heldPreparations = []
        held.forEach { $0.resume() }
    }

    func releaseFirstPreparation() {
        guard !heldPreparations.isEmpty else { return }
        heldPreparations.removeFirst().resume()
    }

    func prepare(modelID: String) async throws {
        prepareCalls.append(modelID)
        setState(.loading, of: modelID)
        if holdsPreparations {
            await withCheckedContinuation { heldPreparations.append($0) }
            if Task.isCancelled { cancelledPreparations += 1 }
        } else {
            await Task.yield()
        }
        if let error = prepareErrors[modelID] ?? prepareError {
            setState(.downloaded, of: modelID)
            throw error
        }
        setState(.loaded, of: modelID)
    }

    func unload() {
        unloadCount += 1
        for model in models where model.state == .loaded {
            setState(.downloaded, of: model.id)
        }
    }

    func deleteModel(_ id: String) async throws {
        deletedModels.append(id)
        setState(.notDownloaded, of: id)
    }

    func transcribe(
        _ request: ModuleTranscriptionRequest,
        progress: @escaping @Sendable (ModuleTranscriptionProgress) -> Bool
    ) async throws -> ModuleTranscriptionResult {
        guard models.first(where: { $0.id == request.modelID })?.state == .loaded else {
            throw FakeError(message: "\(request.modelID) is not loaded.")
        }
        requests.append(request)
        let parts = ["Module", "Module text"]
        for (index, preview) in parts.enumerated() {
            let step = ModuleTranscriptionProgress(
                processedSeconds: request.duration * Double(index + 1) / Double(parts.count),
                totalSeconds: request.duration,
                previewText: preview
            )
            guard progress(step) else {
                stoppedAfterSteps = index + 1
                throw CancellationError()
            }
        }
        return ModuleTranscriptionResult(
            text: "  Module text ",
            segments: [ModuleTimedText(text: "Module text", start: 0, end: request.duration)],
            words: request.wantsWordTimestamps
                ? [ModuleTimedText(text: "Module", start: 0, end: 0.4), ModuleTimedText(text: "text", start: 0.5, end: 0.9)]
                : []
        )
    }
}

private final class OtherEngine: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.example.other"
    static let pluginName = "Other"
    static let providerIdentifier = "other-engine"

    required override init() {}

    func activate(host: any HostServices) {}
    func deactivate() {}

    var providerId: String { Self.providerIdentifier }
    var providerDisplayName: String { "Other" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] { [PluginModelInfo(id: "other-model", displayName: "Other model")] }
    var selectedModelId: String? { "other-model" }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "other")
    }
}
