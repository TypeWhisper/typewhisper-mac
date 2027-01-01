import Combine
import Foundation
import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

/// Regression tests for https://github.com/TypeWhisper/typewhisper-mac/issues/840.
///
/// After the auto-unload timer releases a local model, the next dictation must
/// restore the persisted model and proceed instead of throwing `modelNotLoaded`.
/// The host only extends its restore wait past the base window while the plugin
/// reports a settings activity, so a plugin whose restore task is slow to start
/// (cold CoreML compile) must publish its restore activity synchronously from
/// `triggerRestoreModel()`.
@MainActor
final class ModelManagerRestoreAfterAutoUnloadTests: XCTestCase {
    override func tearDown() {
        PluginManager.shared = nil
        super.tearDown()
    }

    func testTranscribeRestoresAutoUnloadedEngineInsteadOfThrowingModelNotLoaded() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        // The restore takes longer than the base wait window but publishes its
        // activity synchronously, like ParakeetPlugin does after the #840 fix.
        // The host must extend its wait and let the restore finish.
        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfterActivityReads(12),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(50)
        )

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 1_600),
            language: nil,
            task: .transcribe
        )

        XCTAssertEqual(result.text, "restored-transcript")
        XCTAssertEqual(plugin.restoreCount, 1)
    }

    func testTranscribeAcceptsARestoreThatFinishesWhileItsActivityIsRead() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = FinishesDuringActivityReadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.milliseconds(0)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(1)
        )

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 1_600),
            language: nil,
            task: .transcribe
        )

        XCTAssertEqual(result.text, "restored-transcript")
        XCTAssertEqual(plugin.activityReads, 5, "the load must finish after the base wait window")
    }

    func testTranscribeThrowsModelNotLoadedWhenRestoreStaysSilentPastBaseWindow() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        // Old behavior: the restore only becomes visible once the load actually
        // starts, after the base window has elapsed. The host cannot distinguish
        // this from a dead plugin and reports the engine as not loaded.
        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.milliseconds(300)),
            publishesActivitySynchronously: false
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(50)
        )

        do {
            _ = try await modelManager.transcribe(
                audioSamples: [Float](repeating: 0, count: 1_600),
                language: nil,
                task: .transcribe
            )
            XCTFail("expected modelNotLoaded when the restore publishes no activity in time")
        } catch let error as TranscriptionEngineError {
            guard case .modelNotLoaded = error else {
                XCTFail("expected modelNotLoaded, got \(error)")
                return
            }
        }
    }

    func testTranscribeSurfacesRestoreErrorInsteadOfModelNotLoaded() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .fail("No previously loaded model to restore."),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 20,
            busyAttempts: 200,
            pollInterval: .milliseconds(50)
        )

        do {
            _ = try await modelManager.transcribe(
                audioSamples: [Float](repeating: 0, count: 1_600),
                language: nil,
                task: .transcribe
            )
            XCTFail("expected modelLoadFailed when the restore reports an error")
        } catch let error as TranscriptionEngineError {
            guard case .modelLoadFailed(let message) = error else {
                XCTFail("expected modelLoadFailed, got \(error)")
                return
            }
            XCTAssertTrue(
                message.contains("No previously loaded model to restore."),
                "the underlying restore error must be surfaced, got: \(message)"
            )
        }
    }

    func testTranscribeWithoutUnloadDoesNotTriggerRestore() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        // Never-unload equivalent: the model was never released, so dictation
        // proceeds directly without a restore round-trip.
        let plugin = RestoreAfterUnloadMockPlugin(
            configured: true,
            restoreResult: .succeedAfter(.milliseconds(0)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 1_600),
            language: nil,
            task: .transcribe
        )

        XCTAssertEqual(result.text, "restored-transcript")
        XCTAssertEqual(plugin.restoreCount, 0)
    }

    func testDictationPrewarmRestoresUnloadedEngineAndTranscribeJoinsTheRestore() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        setPersistedLoadedModel("tiny")
        defer { setPersistedLoadedModel(nil) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfterActivityReads(12),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(50)
        )

        // Recording start: the restore begins before any audio is transcribed.
        modelManager.beginDictationModelPrewarm()
        XCTAssertEqual(plugin.restoreCount, 1)

        modelManager.beginDictationModelPrewarm()
        XCTAssertEqual(plugin.restoreCount, 1, "a repeated prewarm must not restart the restore")

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 1_600),
            language: nil,
            task: .transcribe
        )
        modelManager.endDictationModelPrewarm()

        XCTAssertEqual(result.text, "restored-transcript")
        XCTAssertEqual(plugin.restoreCount, 1, "transcribe must wait for the prewarm instead of restoring again")
    }

    func testWaitForDictationModelLoadJoinsThePrewarmRestore() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        setPersistedLoadedModel("tiny")
        defer { setPersistedLoadedModel(nil) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfterActivityReads(12),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(50)
        )
        defer { modelManager.endDictationModelPrewarm() }

        modelManager.beginDictationModelPrewarm()
        try await modelManager.waitForDictationModelLoad(engineOverrideId: nil, cloudModelOverride: nil)

        XCTAssertTrue(plugin.isConfigured, "the wait must return once the model is loaded")
        XCTAssertEqual(plugin.restoreCount, 1, "the wait must join the prewarm instead of restoring again")
    }

    func testDictationPrewarmReportsModelLoadingUntilTheRestoreFinishes() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        setPersistedLoadedModel("tiny")
        defer { setPersistedLoadedModel(nil) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.milliseconds(300)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(20)
        )
        modelManager.setDictationModelLoadingRevealDelayForTesting(.zero)
        defer { modelManager.endDictationModelPrewarm() }

        modelManager.beginDictationModelPrewarm()
        try await waitUntil { modelManager.isDictationModelLoading }

        try await waitUntil { plugin.isConfigured && !modelManager.isDictationModelLoading }
    }

    func testEndingDictationPrewarmClearsModelLoading() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        setPersistedLoadedModel("tiny")
        defer { setPersistedLoadedModel(nil) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.seconds(2)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(20)
        )
        modelManager.setDictationModelLoadingRevealDelayForTesting(.zero)

        modelManager.beginDictationModelPrewarm()
        try await waitUntil { modelManager.isDictationModelLoading }

        modelManager.endDictationModelPrewarm()
        XCTAssertFalse(modelManager.isDictationModelLoading)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(modelManager.isDictationModelLoading, "a cancelled monitor must not report loading again")
    }

    func testDictationPrewarmDoesNotReportLoadFinishingWithinTheRevealDelay() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        setPersistedLoadedModel("tiny")
        defer { setPersistedLoadedModel(nil) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.milliseconds(200)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(20)
        )
        modelManager.setDictationModelLoadingRevealDelayForTesting(.seconds(1))
        defer { modelManager.endDictationModelPrewarm() }

        var reportedLoading = false
        let subscription = modelManager.$isDictationModelLoading.sink { isLoading in
            if isLoading { reportedLoading = true }
        }
        defer { subscription.cancel() }

        modelManager.beginDictationModelPrewarm()
        try await waitUntil { plugin.isConfigured }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(reportedLoading, "a load that finishes within the reveal delay must not flash the label")
    }

    func testDictationPrewarmReportsSlowLoadAfterTheRevealDelay() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        setPersistedLoadedModel("tiny")
        defer { setPersistedLoadedModel(nil) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.seconds(2)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(20)
        )
        modelManager.setDictationModelLoadingRevealDelayForTesting(.milliseconds(400))
        defer { modelManager.endDictationModelPrewarm() }

        let started = ContinuousClock.now
        modelManager.beginDictationModelPrewarm()
        try await waitUntil { modelManager.isDictationModelLoading }

        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(400))
    }

    func testDictationPrewarmReportsModelOverrideLoadOfConfiguredEngine() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: true,
            restoreResult: .succeedAfter(.milliseconds(0)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 2,
            busyAttempts: 200,
            pollInterval: .milliseconds(20)
        )
        modelManager.setDictationModelLoadingRevealDelayForTesting(.zero)
        defer { modelManager.endDictationModelPrewarm() }

        modelManager.beginDictationModelPrewarm(cloudModelOverride: "large")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(modelManager.isDictationModelLoading)

        plugin.setModelSwitchInFlight(true)
        try await waitUntil { modelManager.isDictationModelLoading }

        plugin.setModelSwitchInFlight(false)
        try await waitUntil { !modelManager.isDictationModelLoading }
        XCTAssertEqual(plugin.restoreCount, 0, "the override keeps its on-demand load path")
    }

    func testDictationPrewarmDoesNotReportLoadingForLoadedEngine() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: true,
            restoreResult: .succeedAfter(.milliseconds(0)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        defer { modelManager.endDictationModelPrewarm() }

        modelManager.beginDictationModelPrewarm()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(modelManager.isDictationModelLoading)
    }

    /// #1605: a loaded model can lose its device-specific Core ML cache.
    func testDictationPrewarmPreparesConfiguredEngineOncePerRecording() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let plugin = CachePrewarmMockPlugin()
        let modelManager = installPlugin(plugin, appSupportDirectory: directory)
        defer { modelManager.endDictationModelPrewarm() }

        modelManager.beginDictationModelPrewarm()
        modelManager.beginDictationModelPrewarm()
        XCTAssertEqual(plugin.prewarmCount, 1)
        XCTAssertEqual(plugin.restoreCount, 0)
        XCTAssertTrue(plugin.isConfigured)

        modelManager.endDictationModelPrewarm()
        modelManager.beginDictationModelPrewarm()
        XCTAssertEqual(plugin.prewarmCount, 2, "cache eviction can happen between recordings")
    }

    func testConfiguredEngineCachePreparationRemainsVisibleUntilItFinishes() async throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let plugin = CachePrewarmMockPlugin()
        plugin.holdPrewarm = true
        let modelManager = installPlugin(plugin, appSupportDirectory: directory)
        modelManager.setDictationModelLoadingRevealDelayForTesting(.zero)
        defer { modelManager.endDictationModelPrewarm() }

        modelManager.beginDictationModelPrewarm()
        try await waitUntil { modelManager.isDictationModelLoading }
        XCTAssertTrue(plugin.isConfigured, "preparing a cache does not unload the model")

        plugin.setModelSwitchInFlight(false)
        try await waitUntil { !modelManager.isDictationModelLoading }
    }

    func testConfiguredEnginePrewarmRespectsModelOverride() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let plugin = CachePrewarmMockPlugin()
        let modelManager = installPlugin(plugin, appSupportDirectory: directory)
        defer { modelManager.endDictationModelPrewarm() }

        modelManager.beginDictationModelPrewarm(cloudModelOverride: "large")
        XCTAssertEqual(plugin.prewarmCount, 0, "do not warm the model that will be replaced")
    }

    func testDictationPrewarmSkipsEngineWithoutPersistedModel() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        setPersistedLoadedModel(nil)

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.milliseconds(0)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)

        modelManager.beginDictationModelPrewarm()
        modelManager.endDictationModelPrewarm()

        XCTAssertEqual(plugin.restoreCount, 0)
    }

    func testDictationPrewarmSkipsLoadedEngineAndModelOverride() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        setPersistedLoadedModel("tiny")
        defer { setPersistedLoadedModel(nil) }

        let loadedPlugin = RestoreAfterUnloadMockPlugin(
            configured: true,
            restoreResult: .succeedAfter(.milliseconds(0)),
            publishesActivitySynchronously: true
        )
        let loadedModelManager = installPlugin(loadedPlugin, appSupportDirectory: appSupportDirectory)
        loadedModelManager.beginDictationModelPrewarm()
        loadedModelManager.endDictationModelPrewarm()
        XCTAssertEqual(loadedPlugin.restoreCount, 0)

        let unloadedPlugin = RestoreAfterUnloadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.milliseconds(0)),
            publishesActivitySynchronously: true
        )
        let unloadedModelManager = installPlugin(unloadedPlugin, appSupportDirectory: appSupportDirectory)
        unloadedModelManager.beginDictationModelPrewarm(cloudModelOverride: "large")
        unloadedModelManager.endDictationModelPrewarm()
        XCTAssertEqual(unloadedPlugin.restoreCount, 0)
    }

    func testDictationPrewarmProtectsLoadedEngineFromAutoUnloadUntilItEnds() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = RestoreAfterUnloadMockPlugin(
            configured: true,
            restoreResult: .succeedAfter(.milliseconds(0)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        let previousAutoUnload = UserDefaults.standard.object(forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        defer {
            modelManager.cancelAutoUnloadTimer()
            UserDefaults.standard.set(previousAutoUnload, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)
        }
        modelManager.autoUnloadSeconds = 60

        modelManager.beginDictationModelPrewarm()
        // Anything that reschedules during the recording must leave the engine alone.
        modelManager.scheduleAutoUnloadIfNeeded()
        XCTAssertTrue(modelManager.autoUnloadDiagnosticsSnapshot().entries.isEmpty)

        modelManager.endDictationModelPrewarm()
        XCTAssertEqual(modelManager.autoUnloadDiagnosticsSnapshot().entries.count, 1)
    }

    // MARK: - Helpers

    /// #2324: the primary engine can win the race while the fallback's model still loads.
    func testCancelledTranscriptionStillUnloadsTheModelItWasLoading() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = UninterruptibleLoadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.milliseconds(500)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        let previousAutoUnload = modelManager.autoUnloadSeconds
        modelManager.autoUnloadSeconds = -1
        defer { modelManager.autoUnloadSeconds = previousAutoUnload }

        let transcription = Task {
            try await modelManager.transcribe(
                audioSamples: [Float](repeating: 0, count: 1_600),
                language: nil,
                task: .transcribe,
                engineOverrideId: plugin.providerId
            )
        }
        try await waitUntil { plugin.restoreCount == 1 }
        transcription.cancel()
        let result = await transcription.result
        XCTAssertThrowsError(try result.get())
        XCTAssertFalse(plugin.isConfigured, "the model must still be loading here")
        XCTAssertFalse(modelManager.hasProtectedEngineUse)

        try await waitUntil { plugin.unloadedLoadedModel }
        XCTAssertFalse(plugin.isConfigured)
    }

    func testFallbackModelLoadsOnDemandAndLeavesTheSelectionsAlone() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = UninterruptibleLoadMockPlugin(
            configured: false,
            restoreResult: .succeedAfter(.milliseconds(50)),
            publishesActivitySynchronously: true
        )
        let modelManager = installPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.selectProvider("primary-cloud")

        let log = PreparationLog()
        let result = try await TranscriptionModelPreparation.$observer.withValue({
            log.entries.append((isPreparing: $0, isLoaded: plugin.isConfigured))
        }) {
            try await modelManager.transcribe(
                audioSamples: [Float](repeating: 0, count: 1_600),
                language: nil,
                task: .transcribe,
                engineOverrideId: plugin.providerId,
                cloudModelOverride: "base"
            )
        }
        XCTAssertEqual(log.entries.map(\.isPreparing), [true, false], "the deadline pauses during the load")
        XCTAssertEqual(log.entries.map(\.isLoaded), [false, true])

        XCTAssertEqual(result.text, "restored-transcript")
        XCTAssertEqual(plugin.transcribedModelId, "base")
        XCTAssertEqual(plugin.selectedModelId, "tiny", "the engine keeps its own model")
        XCTAssertEqual(modelManager.selectedProviderId, "primary-cloud")
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("condition not met within \(timeout)", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func setPersistedLoadedModel(_ modelId: String?) {
        UserDefaults.standard.set(
            modelId,
            forKey: "plugin.\(RestoreAfterUnloadMockPlugin.pluginId).loadedModel"
        )
    }

    private func installPlugin(
        _ plugin: RestoreAfterUnloadMockPlugin,
        appSupportDirectory: URL
    ) -> ModelManagerService {
        EventBus.shared = EventBus()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: RestoreAfterUnloadMockPlugin.pluginId,
                    name: RestoreAfterUnloadMockPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "RestoreAfterUnloadMockPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        return modelManager
    }
}

private class RestoreAfterUnloadMockPlugin: NSObject, TranscriptionEnginePlugin, PluginSettingsActivityReporting, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.restore-after-unload"
    static let pluginName = "Mock Restore After Unload"

    enum RestoreResult: Sendable {
        case succeedAfter(Duration)
        /// Finishes once the host has read the activity this often, without a timer or a task
        /// that a CI runner can hold up.
        case succeedAfterActivityReads(Int)
        case fail(String)
    }

    private let lock = NSLock()
    private var _configured: Bool
    private var _restoreInFlight = false
    private var _restoreError: String?
    private var _restoreCount = 0
    private var _activityReadsUntilLoaded: Int?
    private let _restoreResult: RestoreResult
    private let _publishesActivitySynchronously: Bool

    init(
        configured: Bool,
        restoreResult: RestoreResult,
        publishesActivitySynchronously: Bool
    ) {
        _configured = configured
        _restoreResult = restoreResult
        _publishesActivitySynchronously = publishesActivitySynchronously
        super.init()
    }

    required override init() {
        _configured = true
        _restoreResult = .succeedAfter(.milliseconds(0))
        _publishesActivitySynchronously = true
        super.init()
    }

    var providerId: String { "mock-restore-after-unload" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { lock.withLock { _configured } }
    var transcriptionModels: [PluginModelInfo] { [PluginModelInfo(id: "tiny", displayName: "Tiny")] }
    var selectedModelId: String? { "tiny" }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }
    var supportedLanguages: [String] { ["en"] }

    var restoreCount: Int { lock.withLock { _restoreCount } }

    /// Reports a model switch the way plugins do while selectModel() loads another model.
    func setModelSwitchInFlight(_ inFlight: Bool) {
        lock.withLock { _restoreInFlight = inFlight }
    }

    func setConfigured(_ configured: Bool) {
        lock.withLock { _configured = configured }
    }

    func activate(host: HostServices) {}
    func deactivate() {}

    var currentSettingsActivity: PluginSettingsActivity? {
        lock.withLock {
            if let message = _restoreError {
                return PluginSettingsActivity(message: message, isError: true)
            }
            guard _restoreInFlight else { return nil }
            if let reads = _activityReadsUntilLoaded {
                _activityReadsUntilLoaded = reads > 1 ? reads - 1 : nil
                if reads <= 1 {
                    _configured = true
                    _restoreInFlight = false
                }
            }
            return PluginSettingsActivity(message: "Restoring model")
        }
    }

    @objc func triggerRestoreModel() {
        let result = lock.withLock { () -> RestoreResult in
            _restoreCount += 1
            // Post-#840 plugins publish the restore activity synchronously so
            // the host extends its restore wait while the async load runs.
            if _publishesActivitySynchronously, !_configured {
                _restoreInFlight = true
            }
            if case .succeedAfterActivityReads(let reads) = _restoreResult {
                _activityReadsUntilLoaded = reads
            }
            return _restoreResult
        }
        if case .succeedAfterActivityReads = result { return }
        Task { [weak self] in
            switch result {
            case .succeedAfterActivityReads:
                break
            case .succeedAfter(let delay):
                try? await Task.sleep(for: delay)
                self?.lock.withLock {
                    // Pre-#840 behavior: the activity only appears once the load
                    // actually starts, which is after the host gave up.
                    self?._restoreInFlight = true
                }
                try? await Task.sleep(for: .milliseconds(50))
                self?.lock.withLock {
                    self?._configured = true
                    self?._restoreInFlight = false
                }
            case .fail(let message):
                try? await Task.sleep(for: .milliseconds(50))
                self?.lock.withLock {
                    self?._restoreError = message
                    self?._restoreInFlight = false
                }
            }
        }
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "restored-transcript", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(audio: audio, language: language, translate: translate, prompt: prompt)
    }
}

@MainActor
private final class PreparationLog {
    var entries: [(isPreparing: Bool, isLoaded: Bool)] = []
}

/// Loads run to their end like Parakeet's and WhisperKit's: an unload during a load does nothing.
private final class UninterruptibleLoadMockPlugin: RestoreAfterUnloadMockPlugin, @unchecked Sendable {
    private var modelId = "tiny"
    private(set) var transcribedModelId: String?
    private(set) var unloadedLoadedModel = false

    override var selectedModelId: String? { modelId }
    override func selectModel(_ modelId: String) { self.modelId = modelId }

    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        if let modelId { self.modelId = modelId as String }
        triggerRestoreModel()
    }

    @objc func triggerAutoUnload() {
        guard isConfigured else { return }
        setConfigured(false)
        unloadedLoadedModel = true
    }

    override func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        transcribedModelId = modelId
        return try await super.transcribe(audio: audio, language: language, translate: translate, prompt: prompt)
    }
}

/// Its load finishes after the host has asked whether the model is loaded and before it asks for
/// the activity, on the fifth read of the activity.
private final class FinishesDuringActivityReadMockPlugin: RestoreAfterUnloadMockPlugin, @unchecked Sendable {
    private(set) var activityReads = 0

    override func triggerRestoreModel() {
        setModelSwitchInFlight(true)
    }

    override var currentSettingsActivity: PluginSettingsActivity? {
        activityReads += 1
        if activityReads == 5 {
            setConfigured(true)
            setModelSwitchInFlight(false)
        }
        return super.currentSettingsActivity
    }
}

private final class CachePrewarmMockPlugin: RestoreAfterUnloadMockPlugin, @unchecked Sendable {
    var prewarmCount = 0
    var holdPrewarm = false

    @objc func triggerPrewarmModel() {
        prewarmCount += 1
        setModelSwitchInFlight(holdPrewarm)
    }
}
