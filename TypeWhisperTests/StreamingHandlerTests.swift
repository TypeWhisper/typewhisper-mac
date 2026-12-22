import XCTest
import os
import TypeWhisperPluginSDK
@testable import TypeWhisper

@MainActor
final class StreamingHandlerTests: XCTestCase {
    private final class MockBatchPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.batch" }
        static var pluginName: String { "Mock Batch" }

        var providerId: String { "mock-batch" }
        var providerDisplayName: String { "Mock Batch" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { false }
        var languages = ["en"]
        var supportedLanguages: [String] { languages }
        private(set) var transcribeCallCount = 0
        private(set) var lastPrompt: String?

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            transcribeCallCount += 1
            lastPrompt = prompt
            return PluginTranscriptionResult(text: "final", detectedLanguage: language)
        }
    }

    private final class MockStreamingFallbackPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.streaming-fallback" }
        static var pluginName: String { "Mock Streaming Fallback" }

        var providerId: String { "mock-streaming-fallback" }
        var providerDisplayName: String { "Mock Streaming Fallback" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { true }
        var supportedLanguages: [String] { ["en"] }
        private(set) var transcribeCallCount = 0
        private(set) var recordedSampleCounts: [Int] = []
        private(set) var lastPrompt: String?

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            transcribeCallCount += 1
            recordedSampleCounts.append(audio.samples.count)
            lastPrompt = prompt
            return PluginTranscriptionResult(text: "fallback-\(audio.samples.count)", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> PluginTranscriptionResult {
            transcribeCallCount += 1
            recordedSampleCounts.append(audio.samples.count)
            lastPrompt = prompt
            _ = onProgress("preview-\(audio.samples.count)")
            return PluginTranscriptionResult(text: "fallback-\(audio.samples.count)", detectedLanguage: language)
        }
    }

    private actor SlowPreviewFallbackRecorder {
        private var activeTranscriptions = 0
        private var maxConcurrentTranscriptions = 0
        private var prompts: [String?] = []

        func begin(prompt: String?) {
            activeTranscriptions += 1
            maxConcurrentTranscriptions = max(maxConcurrentTranscriptions, activeTranscriptions)
            prompts.append(prompt)
        }

        func end() {
            activeTranscriptions -= 1
        }

        func snapshot() -> (callCount: Int, maxConcurrentTranscriptions: Int, prompts: [String?]) {
            (prompts.count, maxConcurrentTranscriptions, prompts)
        }
    }

    private actor BlockingPreviewFallbackRecorder {
        private var activeTranscriptions = 0
        private var maxConcurrentTranscriptions = 0
        private var prompts: [String?] = []
        private var firstCallReleased = false
        private var firstCallReleaseContinuation: CheckedContinuation<Void, Never>?

        func begin(prompt: String?) -> Int {
            activeTranscriptions += 1
            maxConcurrentTranscriptions = max(maxConcurrentTranscriptions, activeTranscriptions)
            prompts.append(prompt)
            return prompts.count
        }

        func waitForFirstCallRelease() async {
            guard !firstCallReleased else { return }
            await withCheckedContinuation { continuation in
                firstCallReleaseContinuation = continuation
            }
        }

        func releaseFirstCall() {
            guard !firstCallReleased else { return }
            firstCallReleased = true
            firstCallReleaseContinuation?.resume()
            firstCallReleaseContinuation = nil
        }

        func end() {
            activeTranscriptions -= 1
        }

        func snapshot() -> (callCount: Int, maxConcurrentTranscriptions: Int, prompts: [String?]) {
            (prompts.count, maxConcurrentTranscriptions, prompts)
        }
    }

    private final class MockBlockingPreviewFallbackPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.blocking-preview-fallback" }
        static var pluginName: String { "Mock Blocking Preview Fallback" }

        var providerId: String { "mock-blocking-preview-fallback" }
        var providerDisplayName: String { "Mock Blocking Preview Fallback" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { true }
        var supportedLanguages: [String] { ["en"] }

        private let recorder = BlockingPreviewFallbackRecorder()

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?
        ) async throws -> PluginTranscriptionResult {
            let callIndex = await recorder.begin(prompt: prompt)
            if callIndex == 1 {
                await recorder.waitForFirstCallRelease()
            }
            await recorder.end()
            return PluginTranscriptionResult(
                text: "result-\(prompt ?? "none")",
                detectedLanguage: language
            )
        }

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> PluginTranscriptionResult {
            let result = try await transcribe(
                audio: audio,
                language: language,
                translate: translate,
                prompt: prompt
            )
            _ = onProgress(result.text)
            return result
        }

        func releaseFirstCall() async {
            await recorder.releaseFirstCall()
        }

        func snapshot() async -> (callCount: Int, maxConcurrentTranscriptions: Int, prompts: [String?]) {
            await recorder.snapshot()
        }
    }

    private class MockPreviewFallbackOptOutPlugin: NSObject, TranscriptionEnginePlugin, TranscriptPreviewFallbackPolicyProviding, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.preview-opt-out" }
        static var pluginName: String { "Mock Preview Opt Out" }

        var providerId: String { "mock-preview-opt-out" }
        var providerDisplayName: String { "Mock Preview Opt Out" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        private(set) var selectedModelId: String? = "batch-model"
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        var allowsTranscriptPreviewFallback: Bool { false }
        private(set) var selectedModelIds: [String] = []

        private let recorder = SlowPreviewFallbackRecorder()

        required override init() { super.init() }
        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {
            selectedModelIds.append(modelId)
            selectedModelId = modelId
        }

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            await recorder.begin(prompt: prompt)
            try await Task.sleep(for: .milliseconds(500))
            await recorder.end()
            return PluginTranscriptionResult(text: "final-\(prompt ?? "none")", detectedLanguage: language)
        }

        func snapshot() async -> (callCount: Int, maxConcurrentTranscriptions: Int, prompts: [String?]) {
            await recorder.snapshot()
        }
    }

    private final class MockLivePreviewFallbackOptOutPlugin: MockPreviewFallbackOptOutPlugin, LiveTranscriptionCapablePlugin, @unchecked Sendable {
        override var supportsStreaming: Bool { selectedModelId == "realtime-model" }
        override var allowsTranscriptPreviewFallback: Bool { selectedModelId == "realtime-model" }
        private(set) var liveSessionModelId: String?

        func createLiveTranscriptionSession(
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> any LiveTranscriptionSession {
            liveSessionModelId = selectedModelId
            throw PluginTranscriptionError.apiError("Live session unavailable")
        }
    }

    private final class MockHintPlugin: NSObject, LanguageHintTranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.hints" }
        static var pluginName: String { "Mock Hints" }

        var providerId: String { "mock-hints" }
        var providerDisplayName: String { "Mock Hints" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { false }
        var supportedLanguages: [String] { ["de", "en", "nl"] }
        private(set) var lastSelection = PluginLanguageSelection()

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            XCTFail("Legacy language API should not be used when hints are available")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            languageSelection: PluginLanguageSelection,
            translate: Bool,
            prompt: String?
        ) async throws -> PluginTranscriptionResult {
            lastSelection = languageSelection
            return PluginTranscriptionResult(text: "hinted", detectedLanguage: languageSelection.languageHints.first)
        }
    }

    private final class MockDictionaryTermHintPlugin: NSObject, DictionaryTermHintTranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.dictionary-term-hints" }
        static var pluginName: String { "Mock Dictionary Term Hints" }

        var providerId: String { "mock-dictionary-term-hints" }
        var providerDisplayName: String { "Mock Dictionary Term Hints" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { false }
        private(set) var lastPrompt: String?
        private(set) var lastHints: [PluginDictionaryTermHint] = []

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            XCTFail("Legacy dictionary prompt API should not be used when structured term hints are available")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?,
            dictionaryTermHints: [PluginDictionaryTermHint]
        ) async throws -> PluginTranscriptionResult {
            lastPrompt = prompt
            lastHints = dictionaryTermHints
            return PluginTranscriptionResult(text: "hinted terms", detectedLanguage: language)
        }
    }

    private final class MockLivePlugin: NSObject, LiveTranscriptionCapablePlugin, LiveTranscriptionProgressModeProviding, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.live" }
        static var pluginName: String { "Mock Live" }

        var providerId: String { "mock-live" }
        var providerDisplayName: String { "Mock Live" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { true }
        var supportedLanguages: [String] { ["en"] }
        let session = MockLiveSession()
        let liveTranscriptionProgressMode: LiveTranscriptionProgressMode
        private(set) var lastPrompt: String?
        private(set) var liveSessionCreateCount = 0
        /// Holds the next session creation until released, then fails it.
        var failingCreationGate: SessionCreationGate?
        private var dictationContextAllowed = false
        /// Whether the host let each created session read the text field.
        private(set) var dictationContextAllowedDuringCreation: [Bool] = []

        @objc(setLiveTranscriptionDictationContextAllowed:)
        func setLiveTranscriptionDictationContextAllowed(_ allowed: NSNumber?) {
            dictationContextAllowed = allowed?.boolValue ?? false
        }

        override init() {
            liveTranscriptionProgressMode = .rollingWindow
            super.init()
        }

        init(progressMode: LiveTranscriptionProgressMode) {
            liveTranscriptionProgressMode = progressMode
            super.init()
        }

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            XCTFail("Batch transcribe should not be used for the live-session path")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> PluginTranscriptionResult {
            XCTFail("Legacy streaming should not be used for the live-session path")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func createLiveTranscriptionSession(
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> any LiveTranscriptionSession {
            liveSessionCreateCount += 1
            dictationContextAllowedDuringCreation.append(dictationContextAllowed)
            if let gate = failingCreationGate {
                failingCreationGate = nil
                await gate.wait()
                throw PluginTranscriptionError.networkError("session setup failed")
            }
            lastPrompt = prompt
            await session.setOnProgress(onProgress)
            return session
        }
    }

    private actor SessionCreationGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var isWaiting = false

        func wait() async {
            isWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    private final class MockHintLivePlugin: NSObject, LiveLanguageHintTranscriptionCapablePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.live-hints" }
        static var pluginName: String { "Mock Live Hints" }

        var providerId: String { "mock-live-hints" }
        var providerDisplayName: String { "Mock Live Hints" }
        var isConfigured: Bool { true }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        var supportsTranslation: Bool { false }
        var supportsStreaming: Bool { true }
        var supportedLanguages: [String] { ["de", "en"] }
        let session = MockLiveSession()
        private(set) var lastSelection = PluginLanguageSelection()
        private(set) var lastPrompt: String?

        func activate(host: HostServices) {}
        func deactivate() {}
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            XCTFail("Batch transcribe should not be used for the live-session path")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func transcribe(
            audio: AudioData,
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> PluginTranscriptionResult {
            XCTFail("Legacy streaming should not be used for the hint-aware live-session path")
            return PluginTranscriptionResult(text: "", detectedLanguage: language)
        }

        func createLiveTranscriptionSession(
            language: String?,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> any LiveTranscriptionSession {
            XCTFail("Legacy live-session API should not be used when hint-aware API exists")
            return session
        }

        func createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection,
            translate: Bool,
            prompt: String?,
            onProgress: @Sendable @escaping (String) -> Bool
        ) async throws -> any LiveTranscriptionSession {
            lastSelection = languageSelection
            lastPrompt = prompt
            await session.setOnProgress(onProgress)
            return session
        }
    }

    private actor MockLiveSession: LiveTranscriptionSession {
        private var appendedChunkSizes: [Int] = []
        private var onProgress: (@Sendable (String) -> Bool)?
        private var progressUpdates: [String] = []
        private var progressStopsAfterUpdates = false
        private var shouldBlockNextAppend = false
        private var appendIsBlocked = false
        private var appendWasReleased = false
        private var appendReleaseContinuation: CheckedContinuation<Void, Never>?
        private var cancelCallCount = 0
        private var cancelObservedDuringAppend = false

        func setOnProgress(_ onProgress: @escaping @Sendable (String) -> Bool) {
            self.onProgress = onProgress
        }

        func setProgressUpdates(_ progressUpdates: [String]) {
            self.progressUpdates = progressUpdates
        }

        /// Reports one text per append until the texts run out, then no text at all,
        /// like a connection that stays open but stops transcribing.
        func setProgressUpdatesThenStop(_ progressUpdates: [String]) {
            self.progressUpdates = progressUpdates
            progressStopsAfterUpdates = true
        }

        func setFinalResult(_ finalResult: PluginTranscriptionResult) {
            self.finalResult = finalResult
        }

        func setFinishError(_ error: PluginTranscriptionError?) {
            finishError = error
        }

        /// Fails only one append, after `successfulAppends` appends went through, so
        /// later appends (e.g. the finish tail) succeed.
        func setAppendError(_ error: PluginTranscriptionError?, afterSuccessfulAppends successfulAppends: Int = 0) {
            appendError = error
            appendsBeforeError = successfulAppends
        }

        func prepareToBlockNextAppend() {
            shouldBlockNextAppend = true
            appendWasReleased = false
        }

        /// Lets the blocked append return, or throw `error` once it resumes.
        func releaseBlockedAppend(throwing error: PluginTranscriptionError? = nil) {
            blockedAppendError = error
            appendWasReleased = true
            appendReleaseContinuation?.resume()
            appendReleaseContinuation = nil
        }

        func isAppendBlocked() -> Bool {
            appendIsBlocked
        }

        func cancellationSnapshot() -> (callCount: Int, observedDuringAppend: Bool) {
            (cancelCallCount, cancelObservedDuringAppend)
        }

        func appendAudio(samples: [Float]) async throws {
            if let appendError {
                if appendsBeforeError == 0 {
                    self.appendError = nil
                    throw appendError
                }
                appendsBeforeError -= 1
            }
            appendedChunkSizes.append(samples.count)

            if shouldBlockNextAppend {
                shouldBlockNextAppend = false
                appendIsBlocked = true

                if !appendWasReleased {
                    await withCheckedContinuation { continuation in
                        appendReleaseContinuation = continuation
                    }
                }
                appendIsBlocked = false
                if let blockedAppendError {
                    self.blockedAppendError = nil
                    throw blockedAppendError
                }
            }

            let progressText: String
            if progressUpdates.isEmpty {
                guard !progressStopsAfterUpdates else { return }
                progressText = "chunk-\(samples.count)"
            } else {
                progressText = progressUpdates.removeFirst()
            }
            _ = onProgress?(progressText)
        }

        func finish() async throws -> PluginTranscriptionResult {
            if let finishError {
                throw finishError
            }
            return finalResult
        }

        func cancel() async {
            cancelCallCount += 1
            if appendIsBlocked {
                cancelObservedDuringAppend = true
            }
        }

        func recordedChunks() -> [Int] {
            appendedChunkSizes
        }

        private var finalResult = PluginTranscriptionResult(text: "finished", detectedLanguage: "en")
        private var finishError: PluginTranscriptionError?
        private var appendError: PluginTranscriptionError?
        private var appendsBeforeError = 0
        private var blockedAppendError: PluginTranscriptionError?
    }

    override func tearDown() {
        PluginManager.shared = nil
        super.tearDown()
    }

    func testRecordingReplayNeverLetsTheEngineReadTheTextField() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { offset in ([], offset) },
            bufferedDurationProvider: { 0 },
            requestsSpeakerLabels: false,
            allowsDictationContext: true
        )

        // The replay opens its session after the stop, when focus may be on another field.
        _ = await handler.transcribeRecordingThroughLiveSession(
            [Float](repeating: 0.1, count: 16_000),
            streamPrompt: "",
            dictionaryTermHints: [],
            engineOverrideId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            normalizeNumbers: nil
        )

        XCTAssertEqual(plugin.dictationContextAllowedDuringCreation, [false])
    }

    func testMeteredBatchPluginStillUsesIntermediatePreviewCalls() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBatchPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.batch",
                    name: "Mock Batch",
                    version: "1.0.0",
                    principalClass: "MockBatchPlugin",
                    requiresAPIKey: true
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { Array(repeating: 0.5, count: 16_000) },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )

        handler.start(
            streamPrompt: "Batch Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        handler.stop()

        XCTAssertEqual(plugin.transcribeCallCount, 1)
        XCTAssertEqual(plugin.lastPrompt, "Batch Terms")
    }

    func testDisabledLiveTranscriptionPreventsAnyIntermediateWork() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBatchPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.local",
                    name: "Mock Local",
                    version: "1.0.0",
                    principalClass: "MockBatchPlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { Array(repeating: 0.5, count: 16_000) },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )

        handler.start(
            streamPrompt: "Unused Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: false,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(plugin.transcribeCallCount, 0)
    }

    func testStreamingFallbackDoesNotPreviewBeforeThreeSeconds() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(2500))
        handler.stop()

        XCTAssertEqual(plugin.transcribeCallCount, 0)
    }

    func testStreamingFallbackCallsPreviewAfterThreeSecondsEvenWithoutLiveSession() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        handler.stop()

        XCTAssertEqual(plugin.transcribeCallCount, 1)
        XCTAssertEqual(plugin.lastPrompt, "Fallback Terms")
    }

    func testStreamingFallbackUsesRecentWindowProviderInsteadOfFullBuffer() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let requestedWindowLock = OSAllocatedUnfairLock(initialState: Optional<TimeInterval>.none)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { window in
                requestedWindowLock.withLock { requestedWindow in
                    requestedWindow = window
                }
                return Array(repeating: 0.5, count: 16_000)
            },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        handler.stop()

        let finalRequestedWindow = requestedWindowLock.withLock { $0 }

        XCTAssertEqual(finalRequestedWindow, 10)
        XCTAssertEqual(plugin.recordedSampleCounts, [16_000])
    }

    func testStreamingFallbackSkipsPreviewWhenRecentWindowEndsInSustainedSilence() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let updatesLock = OSAllocatedUnfairLock(initialState: [String]())
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return []
            },
            recentBufferProvider: { _ in
                Array(repeating: Float(0.2), count: 16_000)
                    + Array(repeating: Float(0.0001), count: 40_000)
            },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 3.5 }
        )
        handler.onPartialTextUpdate = { text in
            updatesLock.withLock { $0.append(text) }
        }

        handler.start(
            streamPrompt: "Fallback Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("de"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        handler.stop()

        XCTAssertEqual(plugin.transcribeCallCount, 0)
        XCTAssertTrue(updatesLock.withLock { $0 }.isEmpty)
    }

    func testStabilizeTextAppendsDisjointPreviewWindows() {
        let stable = StreamingHandler.stabilizeText(
            confirmed: "First sentence.",
            new: "Second sentence."
        )

        XCTAssertEqual(stable, "First sentence. Second sentence.")
    }

    func testStabilizeTextMergesOverlappingPreviewWindows() {
        let stable = StreamingHandler.stabilizeText(
            confirmed: "First sentence. Second sentence.",
            new: "Second sentence. Third sentence."
        )

        XCTAssertEqual(stable, "First sentence. Second sentence. Third sentence.")
    }

    func testStabilizeTextMergesFuzzyOverlappingPreviewWindows() {
        let stable = StreamingHandler.stabilizeText(
            confirmed: "Jetzt funktioniert es perfekt.",
            new: "funktioniert perfekt. Faellt dir noch was ein, was wir vorm testen sollten?"
        )

        XCTAssertEqual(
            stable,
            "Jetzt funktioniert es perfekt. Faellt dir noch was ein, was wir vorm testen sollten?"
        )
    }

    func testStabilizeTextReplacesRestatedPreviewWindowInsteadOfAppending() {
        let stable = StreamingHandler.stabilizeText(
            confirmed: "Ich rede jetzt und rede jetzt ein bisschen laenger.",
            new: "Ich rede jetzt. Ich drehe jetzt ein bisschen laenger."
        )

        XCTAssertEqual(
            stable,
            "Ich rede jetzt. Ich drehe jetzt ein bisschen laenger."
        )
    }

    func testStabilizeTextMergesApproximateOverlappingPreviewWindow() {
        let stable = StreamingHandler.stabilizeText(
            confirmed: "Ich rede jetzt. Ich drehe jetzt ein bisschen laenger.",
            new: "Dreh dir jetzt ein bisschen laenger. Dreh dir immer noch."
        )

        XCTAssertEqual(
            stable,
            "Ich rede jetzt. Ich drehe jetzt ein bisschen laenger. Dreh dir immer noch."
        )
    }

    func testStabilizeTextDropsRepeatedEarlierPreviewPrefixAfterPause() {
        let stable = StreamingHandler.stabilizeText(
            confirmed: """
            Super. Koennen wir jetzt noch einmal... einbauen, also ein bisschen zumindest dieses Abstand vom Ding, wenn man lange... man lange Pause macht. Man muss ja nicht dann letztendlich.
            """,
            new: """
            dieses Abstand vom Ding, wenn man lange Pause macht. Das muss ja nicht ein letztlich haben muss., ist das. Aber wie das ist erstmal so. Ist das? Aber wir lassen es erstmal so.
            """
        )

        XCTAssertEqual(
            stable,
            """
            Super. Koennen wir jetzt noch einmal... einbauen, also ein bisschen zumindest dieses Abstand vom Ding, wenn man lange... man lange Pause macht. Man muss ja nicht dann letztendlich. Das muss ja nicht ein letztlich haben muss., ist das. Aber wie das ist erstmal so. Ist das? Aber wir lassen es erstmal so.
            """
        )
    }

    func testStabilizeTextReplacesProviderCorrectionInsteadOfAppendingSuffix() {
        let stable = StreamingHandler.stabilizeText(
            confirmed: "Ich bin an Koin.",
            new: "Ich bin an Koeln."
        )

        XCTAssertEqual(stable, "Ich bin an Koeln.")
    }

    func testStabilizeTextReplacesCompactedProvisionalCorrections() {
        let updates = [
            "Fourscore",
            "Four score",
            "Four score and se ven",
            "Four score and seven years a",
            "Four score and seven years ago our f",
            "Four score and seven years ago our fathers",
            "Four score and seven years ago our fathers brought forth",
        ]

        let stable = updates.reduce("") { confirmed, update in
            StreamingHandler.stabilizeText(confirmed: confirmed, new: update)
        }

        XCTAssertEqual(
            stable,
            "Four score and seven years ago our fathers brought forth"
        )
    }

    func testStabilizeTextDropsRepeatedEarlierPrefixWithGrowingMultilingualTail() {
        var stable = "Four score and seven years ago our fathers brought forth on this continent a new nation."

        stable = StreamingHandler.stabilizeText(
            confirmed: stable,
            new: "brought forth on this continent a new nation. У"
        )
        XCTAssertEqual(
            stable,
            "Four score and seven years ago our fathers brought forth on this continent a new nation. У"
        )

        stable = StreamingHandler.stabilizeText(
            confirmed: stable,
            new: "brought forth on this continent a new nation. У Лукоморья дуб зелёный"
        )
        XCTAssertEqual(
            stable,
            "Four score and seven years ago our fathers brought forth on this continent a new nation. У Лукоморья дуб зелёный"
        )
    }

    func testFinalLiveResultKeepsStablePreviewWhenFinalIsShortUnrelatedTail() {
        let result = StreamingHandler.resultPreferringStablePreviewIfNeeded(
            TranscriptionResult(
                text: "ครับ",
                detectedLanguage: "th",
                duration: 3,
                processingTime: 0.2,
                engineUsed: "soniox",
                segments: []
            ),
            stablePreview: "This is the meaningful multilingual preview"
        )

        XCTAssertEqual(result.text, "This is the meaningful multilingual preview")
        XCTAssertNil(result.detectedLanguage)
    }

    func testFinalLiveResultKeepsStablePreviewWhenFinalIsChineseTail() {
        let result = StreamingHandler.resultPreferringStablePreviewIfNeeded(
            TranscriptionResult(
                text: "好。",
                detectedLanguage: "zh",
                duration: 3,
                processingTime: 0.2,
                engineUsed: "soniox",
                segments: []
            ),
            stablePreview: "English and Russian meaningful preview text"
        )

        XCTAssertEqual(result.text, "English and Russian meaningful preview text")
        XCTAssertNil(result.detectedLanguage)
    }

    func testFinalLiveResultKeepsLongUnsegmentedProviderFinal() {
        let result = StreamingHandler.resultPreferringStablePreviewIfNeeded(
            TranscriptionResult(
                text: "这是一个完整的中文最终结果",
                detectedLanguage: "zh",
                duration: 3,
                processingTime: 0.2,
                engineUsed: "soniox",
                segments: []
            ),
            stablePreview: "This is a much longer stable preview that should not replace the final"
        )

        XCTAssertEqual(result.text, "这是一个完整的中文最终结果")
        XCTAssertEqual(result.detectedLanguage, "zh")
    }

    /// Streams two audio deltas through a live session set up to fail along the way,
    /// then finishes it.
    private func finishLiveSessionWithFailure(
        previewHidden: Bool,
        configureFailure: (MockLiveSession) async -> Void
    ) async throws -> (outcome: StreamingHandler.FinishOutcome, previews: [String], cancelCallCount: Int) {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin(progressMode: .rollingWindow)
        await plugin.session.setProgressUpdates([
            "Early words stay in the transcript",
            "the transcript while later words arrive",
        ])
        await configureFailure(plugin.session)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let deltaLock = NSLock()
        var sentDeltaCount = 0
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { offset in
                deltaLock.lock()
                defer { deltaLock.unlock() }
                guard sentDeltaCount < 2 else { return ([], offset) }
                sentDeltaCount += 1
                return (Array(repeating: 0.2, count: 4000), sentDeltaCount * 4000)
            },
            bufferedDurationProvider: { 0.25 }
        )
        let updatesLock = OSAllocatedUnfairLock(initialState: [String]())
        handler.onPartialTextUpdate = { text in
            updatesLock.withLock { $0.append(text) }
        }

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            previewHidden: previewHidden,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(500))
        let outcome = await handler.finish()
        let cancellation = await plugin.session.cancellationSnapshot()
        return (outcome, updatesLock.withLock { $0 }, cancellation.callCount)
    }

    func testFinishFailsWhenLiveSessionFinalizationFails() async throws {
        let run = try await finishLiveSessionWithFailure(previewHidden: false) { session in
            await session.setFinishError(PluginTranscriptionError.networkError("timeout"))
        }

        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
        XCTAssertEqual(run.cancelCallCount, 1)
    }

    func testFinishFailsWhenHiddenLiveSessionFinalizationFails() async throws {
        let run = try await finishLiveSessionWithFailure(previewHidden: true) { session in
            await session.setFinishError(PluginTranscriptionError.networkError("timeout"))
        }

        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
        XCTAssertEqual(run.cancelCallCount, 1)
    }

    func testFinishFailsWhenConnectionDropsAfterPreviewStarted() async throws {
        let run = try await finishLiveSessionWithFailure(previewHidden: false) { session in
            await session.setAppendError(
                PluginTranscriptionError.networkError("Socket is not connected"),
                afterSuccessfulAppends: 1
            )
        }

        // The preview showed the words from before the drop, but must not become the result.
        XCTAssertEqual(run.previews.last, "Early words stay in the transcript")
        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
        XCTAssertEqual(run.cancelCallCount, 1)
    }

    func testFinishFailsWhenHiddenLiveSessionAppendFails() async throws {
        let run = try await finishLiveSessionWithFailure(previewHidden: true) { session in
            await session.setAppendError(PluginTranscriptionError.networkError("socket closed"))
        }

        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
        XCTAssertEqual(run.cancelCallCount, 1)
    }

    /// Streams `chunks` through a live session that reports one of `texts` for each of
    /// the first chunks and nothing after them, then finishes it with `finalText`.
    private func finishLiveSessionThatStopsReturningText(
        chunks: [[Float]],
        texts: [String] = ["Early words stay in the transcript"],
        finalText: String,
        normalizeNumbers: Bool? = nil,
        progressMode: LiveTranscriptionProgressMode = .rollingWindow
    ) async throws -> (outcome: StreamingHandler.FinishOutcome, cancelCallCount: Int, previews: [String]) {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin(progressMode: progressMode)
        await plugin.session.setProgressUpdatesThenStop(texts)
        await plugin.session.setFinalResult(PluginTranscriptionResult(text: finalText, detectedLanguage: "en"))
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let chunkLock = NSLock()
        var chunkIndex = 0
        var nextOffset = 0
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                chunkLock.lock()
                defer { chunkLock.unlock() }
                guard chunkIndex < chunks.count else { return ([], nextOffset) }
                let chunk = chunks[chunkIndex]
                chunkIndex += 1
                nextOffset += chunk.count
                return (chunk, nextOffset)
            },
            bufferedDurationProvider: { Double(chunks.joined().count) / 16_000 }
        )
        let previews = OSAllocatedUnfairLock(initialState: [String]())
        handler.onPartialTextUpdate = { text in previews.withLock { $0.append(text) } }

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: nil,
            normalizeNumbers: normalizeNumbers,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        var waitAttempts = 0
        while await plugin.session.recordedChunks().count < chunks.count, waitAttempts < 100 {
            waitAttempts += 1
            try await Task.sleep(for: .milliseconds(50))
        }
        let recordedChunks = await plugin.session.recordedChunks()
        XCTAssertEqual(recordedChunks, chunks.map(\.count))
        let outcome = await handler.finish()
        let cancellation = await plugin.session.cancellationSnapshot()
        return (outcome, cancellation.callCount, previews.withLock { $0 })
    }

    func testFinishFailsWhenLiveSessionStopsReturningTextDuringSpeech() async throws {
        let speech = Array(repeating: Float(0.2), count: 48_000)
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [Array(speech.prefix(16_000)), speech, speech],
            finalText: "Early words stay in the transcript"
        )

        // Six seconds of speech after the last text added nothing to the final result.
        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
        // The session finalized on its own, so there is nothing left to cancel.
        XCTAssertEqual(run.cancelCallCount, 0)
    }

    func testFinishKeepsLiveResultWhenFinalAddsTextAfterProgressStopped() async throws {
        let speech = Array(repeating: Float(0.2), count: 48_000)
        let finalText = "Early words stay in the transcript and the later words arrive with the final result"
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [Array(speech.prefix(16_000)), speech, speech],
            finalText: finalText
        )

        XCTAssertEqual(run.outcome.result?.text, finalText)
    }

    func testFinishKeepsLiveResultWhenUnsegmentedFinalAddsText() async throws {
        let speech = Array(repeating: Float(0.2), count: 48_000)
        // Chinese has no spaces between words, so both texts are a single word.
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [Array(speech.prefix(16_000)), speech, speech],
            texts: ["你好"],
            finalText: "你好世界今天天气很好"
        )

        XCTAssertEqual(run.outcome.result?.text, "你好世界今天天气很好")
    }

    func testFinishKeepsLiveResultWhenNormalizedFinalAddsText() async throws {
        // The final result has its numbers written as digits, the earlier text does not.
        XCTAssertEqual(
            TranscriptionNormalizationService.normalizeText(
                "one hundred twenty three",
                language: "en",
                normalizeNumbers: true
            ),
            "123"
        )
        let speech = Array(repeating: Float(0.2), count: 48_000)
        let earlyText = "I have one hundred twenty three questions and one hundred twenty three answers"
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [Array(speech.prefix(16_000)), speech, speech],
            texts: [earlyText],
            finalText: earlyText + " so far",
            normalizeNumbers: true
        )

        XCTAssertEqual(run.outcome.result?.text, "I have 123 questions and 123 answers so far")
    }

    func testFinishFailsWhenTextArrivesOnlyDuringOneLargeAppend() async throws {
        // A slow session start leaves six seconds of speech for the first append, and
        // the session reports text only while that append is still running.
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [Array(repeating: Float(0.2), count: 96_000)],
            finalText: "Early words stay in the transcript"
        )

        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
    }

    func testFinishFailsWhenOnlySuppressedTextFollowsUnansweredSpeech() async throws {
        let speech = Array(repeating: Float(0.2), count: 32_000)
        let quiet = Array(repeating: Float(0.001), count: 32_000)
        let earlyText = "Early words stay in the transcript"
        // Six seconds of speech get no new text. The text that finally arrives during
        // two seconds of silence is suppressed as a likely hallucination, and the
        // final result leaves it out.
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [Array(speech.prefix(16_000)), speech, speech, speech, quiet],
            texts: [earlyText, earlyText, earlyText, earlyText, earlyText + " and words nobody said"],
            finalText: earlyText
        )

        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
    }

    func testFinishFailsWhenOnlyCorrectionsFollowUnansweredSpeech() async throws {
        let speech = Array(repeating: Float(0.2), count: 32_000)
        let shortSpeech = Array(speech.prefix(16_000))
        // Six seconds of speech get no new words; the last update only fixes
        // capitalization and punctuation.
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [shortSpeech, speech, speech, speech, shortSpeech],
            texts: ["hello world", "hello world", "hello world", "hello world", "Hello, world."],
            finalText: "Hello, world."
        )

        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
    }

    func testFinishFailsWhenRollingWindowSessionStopsReturningText() async throws {
        let speech = Array(repeating: Float(0.2), count: 48_000)
        let shortSpeech = Array(speech.prefix(16_000))
        // Each text covers only its own window; the final result joins both windows,
        // so it is longer than the last text but adds nothing to the accumulated preview.
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [shortSpeech, shortSpeech, speech, speech],
            texts: ["alpha beta gamma delta", "epsilon zeta eta theta"],
            finalText: "alpha beta gamma delta epsilon zeta eta theta"
        )

        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
    }

    func testFinishKeepsLiveResultWhenSpokenEditShortenedSnapshot() async throws {
        let speech = Array(repeating: Float(0.2), count: 32_000)
        // After the edit, six seconds of speech keep adding text that stays shorter than
        // the deleted sentences.
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [speech, speech, speech, speech, speech],
            texts: [
                "This long first sentence and everything after it gets deleted by a spoken command",
                "This long first",
                "This long first plan",
                "This long first plan starts",
                "This long first plan starts today",
            ],
            finalText: "This long first plan starts today",
            progressMode: .completeSnapshot
        )

        XCTAssertEqual(run.outcome.result?.text, "This long first plan starts today")
    }

    func testFinishFailsWhenSnapshotSessionStopsReturningTextAfterSpokenEdit() async throws {
        let speech = Array(repeating: Float(0.2), count: 32_000)
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [speech, speech, speech, speech, speech],
            texts: [
                "This long first sentence and everything after it gets deleted by a spoken command",
                "This long first",
            ],
            finalText: "This long first",
            progressMode: .completeSnapshot
        )

        guard case .failed = run.outcome else {
            return XCTFail("Expected a failed live session, got \(run.outcome)")
        }
    }

    func testFinishFailsWhenSnapshotsOnlyGoBackToEarlierTexts() async throws {
        let speech = Array(repeating: Float(0.2), count: 32_000)
        let words = "one hundred twenty three people"
        let digits = "123 people"
        let full = "alpha beta gamma delta epsilon zeta eta theta"
        let half = "alpha beta gamma delta"
        for texts in [
            [words, digits, words, digits, words],
            [full, half, "alpha", full],
            [full, half, "alpha", half],
            [full, "alpha", half],
        ] {
            // The last chunk brings no text.
            let run = try await finishLiveSessionThatStopsReturningText(
                chunks: Array(repeating: speech, count: texts.count + 1),
                texts: texts,
                finalText: try XCTUnwrap(texts.last),
                progressMode: .completeSnapshot
            )

            guard case .failed = run.outcome else {
                XCTFail("Expected a failed live session for \(texts), got \(run.outcome)")
                continue
            }
        }
    }

    func testEmptySnapshotClearsPreview() async throws {
        let speech = Array(repeating: Float(0.2), count: 16_000)
        let texts = ["This sentence gets deleted by a spoken command", "", "OK."]
        let snapshotRun = try await finishLiveSessionThatStopsReturningText(
            chunks: [speech, speech, speech],
            texts: texts,
            finalText: "OK.",
            progressMode: .completeSnapshot
        )
        XCTAssertEqual(snapshotRun.previews, texts)

        // The deleted sentence is gone before the stop, so it cannot replace the short text.
        let clearedRun = try await finishLiveSessionThatStopsReturningText(
            chunks: [speech, speech],
            texts: Array(texts.prefix(2)),
            finalText: "OK.",
            progressMode: .completeSnapshot
        )
        XCTAssertEqual(clearedRun.outcome.result?.text, "OK.")

        let rollingRun = try await finishLiveSessionThatStopsReturningText(
            chunks: [speech, speech],
            texts: Array(texts.prefix(2)),
            finalText: texts[0]
        )
        XCTAssertEqual(rollingRun.previews, [texts[0]])
    }

    func testFinishFailsWhenShortFinalReplacesLongSnapshot() async throws {
        let speech = Array(repeating: Float(0.2), count: 16_000)
        let preview = "This sentence gets replaced after the stop"
        // "Seventeen" is long enough to be kept, but the final result says "17".
        let snapshotRun = try await finishLiveSessionThatStopsReturningText(
            chunks: [speech],
            texts: [preview],
            finalText: "Seventeen",
            normalizeNumbers: true,
            progressMode: .completeSnapshot
        )
        guard case .failed = snapshotRun.outcome else {
            return XCTFail("Expected a failed live session, got \(snapshotRun.outcome)")
        }

        let rollingRun = try await finishLiveSessionThatStopsReturningText(
            chunks: [speech],
            texts: [preview],
            finalText: "Seventeen",
            normalizeNumbers: true
        )
        XCTAssertEqual(rollingRun.outcome.result?.text, preview)
    }

    func testFinishKeepsLiveResultWhenOnlyQuietAudioFollowsLastText() async throws {
        let speech = Array(repeating: Float(0.2), count: 16_000)
        let quiet = Array(repeating: Float(0.001), count: 48_000)
        let run = try await finishLiveSessionThatStopsReturningText(
            chunks: [speech, quiet, quiet],
            finalText: "Early words stay in the transcript"
        )

        XCTAssertEqual(run.outcome.result?.text, "Early words stay in the transcript")
    }

    func testFinalLiveResultKeepsProviderFinalWhenPreviewIsNotSubstantive() {
        let result = StreamingHandler.resultPreferringStablePreviewIfNeeded(
            TranscriptionResult(
                text: "yes",
                detectedLanguage: "en",
                duration: 1,
                processingTime: 0.1,
                engineUsed: "soniox",
                segments: []
            ),
            stablePreview: "yeah"
        )

        XCTAssertEqual(result.text, "yes")
        XCTAssertEqual(result.detectedLanguage, "en")
    }

    func testPreviewFallbackOptOutSkipsIntermediateWorkAndAllowsFinalTranscription() async throws {
        try await assertPreviewFallbackOptOut()
    }

    func testPreviewFallbackPolicyUsesModelOverrideAndRestoresDefaultSelection() async throws {
        try await assertPreviewFallbackOptOut(cloudModelOverride: "batch-model")
    }

    func testPreviewFallbackPolicyDoesNotSelectModelsForBatchOnlyEngine() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = MockPreviewFallbackOptOutPlugin()
        let modelManager = installPreviewFallbackPlugin(plugin, appSupportDirectory: appSupportDirectory)

        XCTAssertFalse(modelManager.allowsTranscriptPreviewFallback(cloudModelOverride: "another-batch-model"))
        XCTAssertEqual(plugin.selectedModelId, "batch-model")
        XCTAssertTrue(plugin.selectedModelIds.isEmpty)
    }

    private func assertPreviewFallbackOptOut(cloudModelOverride: String? = nil) async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin: MockPreviewFallbackOptOutPlugin = cloudModelOverride == nil
            ? MockPreviewFallbackOptOutPlugin()
            : MockLivePreviewFallbackOptOutPlugin()
        if cloudModelOverride != nil {
            plugin.selectModel("realtime-model")
            XCTAssertTrue(plugin.allowsTranscriptPreviewFallback)
        }
        let defaultModelId = plugin.selectedModelId
        let modelManager = installPreviewFallbackPlugin(plugin, appSupportDirectory: appSupportDirectory)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return Array(repeating: 0.5, count: 160_000)
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Preview Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: cloudModelOverride,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        let liveResult = await handler.finish().result
        let previewSnapshot = await plugin.snapshot()
        XCTAssertEqual(previewSnapshot.callCount, 0)
        if let livePlugin = plugin as? MockLivePreviewFallbackOptOutPlugin {
            XCTAssertEqual(livePlugin.liveSessionModelId, "batch-model")
        }
        XCTAssertEqual(plugin.selectedModelId, defaultModelId)
        let finalResult = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.5, count: 16_000),
            languageSelection: .exact("en"),
            task: .transcribe,
            engineOverrideId: plugin.providerId,
            cloudModelOverride: cloudModelOverride,
            prompt: "Final Terms"
        )
        let snapshot = await plugin.snapshot()

        XCTAssertNil(liveResult)
        XCTAssertEqual(finalResult.text, "final-Final Terms")
        XCTAssertEqual(snapshot.callCount, 1)
        XCTAssertEqual(snapshot.maxConcurrentTranscriptions, 1)
        XCTAssertEqual(snapshot.prompts, ["Final Terms"])
        XCTAssertEqual(plugin.selectedModelId, defaultModelId)
    }

    private func installPreviewFallbackPlugin(
        _ plugin: MockPreviewFallbackOptOutPlugin,
        appSupportDirectory: URL
    ) -> ModelManagerService {
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: MockPreviewFallbackOptOutPlugin.pluginId,
                    name: MockPreviewFallbackOptOutPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "MockPreviewFallbackOptOutPlugin"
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

    func testFinishWaitsForInFlightFallbackPreviewBeforeFinalTranscription() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBlockingPreviewFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.blocking-preview-fallback",
                    name: "Mock Blocking Preview Fallback",
                    version: "1.0.0",
                    principalClass: "MockBlockingPreviewFallbackPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: {
                XCTFail("full buffer provider should not be used for fallback previews")
                return []
            },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 16_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 1.0 }
        )
        defer { handler.stop() }

        handler.start(
            streamPrompt: "Preview Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        var previewStarted = false
        for _ in 0..<50 {
            if await plugin.snapshot().callCount == 1 {
                previewStarted = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(previewStarted)
        guard previewStarted else {
            handler.stop()
            return
        }

        let finalTask = Task { @MainActor in
            _ = await handler.finish()
            return try await modelManager.transcribe(
                audioSamples: Array(repeating: 0.5, count: 16_000),
                languageSelection: .exact("en"),
                task: .transcribe,
                engineOverrideId: plugin.providerId,
                cloudModelOverride: nil,
                prompt: "Final Terms"
            )
        }
        let finalCompleted = expectation(description: "final transcription completed")
        var finalOutcome: Result<TranscriptionResult, Error>?
        let finalWaitTask = Task { @MainActor in
            do {
                finalOutcome = .success(try await finalTask.value)
            } catch {
                finalOutcome = .failure(error)
            }
            finalCompleted.fulfill()
        }
        defer {
            finalTask.cancel()
            finalWaitTask.cancel()
        }

        try await Task.sleep(for: .milliseconds(100))
        let blockedSnapshot = await plugin.snapshot()
        XCTAssertEqual(blockedSnapshot.callCount, 1)
        XCTAssertEqual(blockedSnapshot.maxConcurrentTranscriptions, 1)

        await plugin.releaseFirstCall()
        await fulfillment(of: [finalCompleted], timeout: 10)
        guard let finalOutcome else { return }
        let finalResult = try finalOutcome.get()
        let finalSnapshot = await plugin.snapshot()

        XCTAssertEqual(finalResult.text, "result-Final Terms")
        XCTAssertEqual(finalSnapshot.callCount, 2)
        XCTAssertEqual(finalSnapshot.maxConcurrentTranscriptions, 1)
        XCTAssertEqual(finalSnapshot.prompts, ["Preview Terms", "Final Terms"])
    }

    func testStopWaitsForInFlightLiveAppendBeforeCancellingAndRestarting() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        let nextOffset = OSAllocatedUnfairLock(initialState: 0)
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                nextOffset.withLock { offset in
                    offset += 1600
                    return (Array(repeating: 0.25, count: 1600), offset)
                }
            },
            bufferedDurationProvider: { 0.1 }
        )

        await plugin.session.prepareToBlockNextAppend()
        handler.start(
            streamPrompt: "First session",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        for _ in 0..<50 {
            if await plugin.session.isAppendBlocked() { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let appendIsBlocked = await plugin.session.isAppendBlocked()
        XCTAssertTrue(appendIsBlocked)
        XCTAssertEqual(plugin.liveSessionCreateCount, 1)

        handler.stop()
        handler.start(
            streamPrompt: "Second session",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(100))
        var cancellation = await plugin.session.cancellationSnapshot()
        XCTAssertEqual(cancellation.callCount, 0)
        XCTAssertFalse(cancellation.observedDuringAppend)
        XCTAssertEqual(plugin.liveSessionCreateCount, 1)

        await plugin.session.releaseBlockedAppend()
        for _ in 0..<50 {
            cancellation = await plugin.session.cancellationSnapshot()
            if cancellation.callCount == 1, plugin.liveSessionCreateCount == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        cancellation = await plugin.session.cancellationSnapshot()
        XCTAssertEqual(cancellation.callCount, 1)
        XCTAssertFalse(cancellation.observedDuringAppend)
        XCTAssertEqual(plugin.liveSessionCreateCount, 2)

        let finalStopTask = handler.stop()
        await finalStopTask?.value
        let finalCancellation = await plugin.session.cancellationSnapshot()
        XCTAssertFalse(finalCancellation.observedDuringAppend)
    }

    func testReplacedSessionAppendFailureDoesNotFailNextSession() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        let nextOffset = OSAllocatedUnfairLock(initialState: 0)
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                nextOffset.withLock { offset in
                    offset += 1600
                    return (Array(repeating: 0.25, count: 1600), offset)
                }
            },
            bufferedDurationProvider: { 0.1 }
        )

        await plugin.session.prepareToBlockNextAppend()
        handler.start(
            streamPrompt: "First session",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )
        for _ in 0..<50 {
            if await plugin.session.isAppendBlocked() { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let appendIsBlocked = await plugin.session.isAppendBlocked()
        XCTAssertTrue(appendIsBlocked)

        // A website workflow restarts streaming while the first session's append is
        // in flight; that append then fails after the restart reset the state.
        handler.start(
            streamPrompt: "Second session",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { true }
        )
        await plugin.session.releaseBlockedAppend(
            throwing: PluginTranscriptionError.networkError("cancelled")
        )
        for _ in 0..<50 where plugin.liveSessionCreateCount < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(plugin.liveSessionCreateCount, 2)
        try await Task.sleep(for: .milliseconds(400))

        let outcome = await handler.finish()

        XCTAssertEqual(outcome.result?.text, "finished")
    }

    func testCancelledPredecessorCleanupKeepsReplacementAppendFailure() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        let creationGate = SessionCreationGate()
        plugin.failingCreationGate = creationGate
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        let nextOffset = OSAllocatedUnfairLock(initialState: 0)
        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                nextOffset.withLock { offset in
                    offset += 1600
                    return (Array(repeating: 0.25, count: 1600), offset)
                }
            },
            bufferedDurationProvider: { 0.1 }
        )
        func startHiddenSession() {
            handler.start(
                streamPrompt: "Live Terms",
                engineOverrideId: plugin.providerId,
                selectedProviderId: plugin.providerId,
                languageSelection: .exact("en"),
                task: .transcribe,
                cloudModelOverride: nil,
                allowLiveTranscription: true,
                previewHidden: true,
                stateCheck: { true }
            )
        }

        startHiddenSession()
        for _ in 0..<50 {
            if await creationGate.isWaiting { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let creationIsWaiting = await creationGate.isWaiting
        XCTAssertTrue(creationIsWaiting)

        // The replacement starts while the first session is still being created; that
        // creation then fails, and the replacement later loses audio.
        await plugin.session.setAppendError(
            PluginTranscriptionError.networkError("Socket is not connected"),
            afterSuccessfulAppends: 1
        )
        startHiddenSession()
        await creationGate.release()
        for _ in 0..<50 where plugin.liveSessionCreateCount < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(plugin.liveSessionCreateCount, 2)
        try await Task.sleep(for: .milliseconds(1_000))

        let outcome = await handler.finish()

        guard case .failed = outcome else {
            return XCTFail("Expected a failed live session, got \(outcome)")
        }
    }

    func testLiveSessionConsumesOnlyIncrementalAudioDeltas() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let chunks = [
            Array(repeating: Float(0.2), count: 4000),
            Array(repeating: Float(0.3), count: 2500),
            Array(repeating: Float(0.4), count: 1500),
        ]
        let indexLock = NSLock()
        var index = 0
        var nextOffset = 0

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                indexLock.lock()
                defer { indexLock.unlock() }
                guard index < chunks.count else {
                    return ([], nextOffset)
                }
                let chunk = chunks[index]
                index += 1
                nextOffset += chunk.count
                return (chunk, nextOffset)
            },
            bufferedDurationProvider: { 0.5 }
        )

        var activeChecks = 0
        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: {
                activeChecks += 1
                return activeChecks <= 4
            }
        )

        try await Task.sleep(for: .milliseconds(1200))
        let result = await handler.finish().result

        XCTAssertEqual(result?.text, "finished")
        let recorded = await plugin.session.recordedChunks()
        XCTAssertEqual(recorded, chunks.map(\.count))
        XCTAssertEqual(plugin.lastPrompt, "Live Terms")
    }

    func testLiveSessionFinishSendsTailFromFinalSamplesAfterRecorderDrain() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let firstChunk = Array(repeating: Float(0.2), count: 4000)
        let tailChunk = Array(repeating: Float(0.3), count: 3000)
        let finalSamples = firstChunk + tailChunk
        let deltaLock = NSLock()
        var sentFirstChunk = false

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { offset in
                deltaLock.lock()
                defer { deltaLock.unlock() }
                guard !sentFirstChunk else {
                    return ([], offset)
                }
                sentFirstChunk = true
                return (firstChunk, firstChunk.count)
            },
            bufferedDurationProvider: { Double(finalSamples.count) / 16_000.0 }
        )

        var activeChecks = 0
        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: {
                activeChecks += 1
                return activeChecks <= 2
            }
        )

        try await Task.sleep(for: .milliseconds(500))
        let result = await handler.finish(finalSamples: finalSamples).result

        XCTAssertEqual(result?.text, "finished")
        let recorded = await plugin.session.recordedChunks()
        XCTAssertEqual(recorded, [firstChunk.count, tailChunk.count])
    }

    func testLiveSessionProgressReplacesProviderSnapshotsWithoutDuplication() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin(progressMode: .completeSnapshot)
        await plugin.session.setProgressUpdates([
            "Ich bin an Koin.",
            "Ich bin an Koeln.",
            "Вот так вот. Я взагалі не розумію, що відбувається далі.",
        ])
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let chunks = [
            Array(repeating: Float(0.2), count: 4000),
            Array(repeating: Float(0.3), count: 4000),
            Array(repeating: Float(0.4), count: 4000),
        ]
        let indexLock = NSLock()
        var index = 0
        var nextOffset = 0

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                indexLock.lock()
                defer { indexLock.unlock() }
                guard index < chunks.count else {
                    return ([], nextOffset)
                }
                let chunk = chunks[index]
                index += 1
                nextOffset += chunk.count
                return (chunk, nextOffset)
            },
            bufferedDurationProvider: { 0.5 }
        )

        let updatesLock = OSAllocatedUnfairLock(initialState: [String]())
        handler.onPartialTextUpdate = { text in
            updatesLock.withLock { $0.append(text) }
        }

        var activeChecks = 0
        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("de"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: {
                activeChecks += 1
                return activeChecks <= 4
            }
        )

        try await Task.sleep(for: .milliseconds(900))
        handler.stop()

        let updates = updatesLock.withLock { $0 }
        XCTAssertEqual(updates, [
            "Ich bin an Koin.",
            "Ich bin an Koeln.",
            "Вот так вот. Я взагалі не розумію, що відбувається далі.",
        ])
    }

    func testLiveSessionSuppressesAdditiveProgressDuringSustainedSilence() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        await plugin.session.setProgressUpdates([
            "Gesprochener Satz.",
            "Gesprochener Satz. Halluzinierter Nachsatz.",
        ])
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let chunks = [
            Array(repeating: Float(0.2), count: 16_000),
            Array(repeating: Float(0.0001), count: 40_000),
        ]
        let indexLock = NSLock()
        var index = 0
        var nextOffset = 0

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in
                indexLock.lock()
                defer { indexLock.unlock() }
                guard index < chunks.count else {
                    return ([], nextOffset)
                }
                let chunk = chunks[index]
                index += 1
                nextOffset += chunk.count
                return (chunk, nextOffset)
            },
            bufferedDurationProvider: { 3.5 }
        )

        let updatesLock = OSAllocatedUnfairLock(initialState: [String]())
        handler.onPartialTextUpdate = { text in
            updatesLock.withLock { $0.append(text) }
        }

        var activeChecks = 0
        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("de"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: {
                activeChecks += 1
                return activeChecks <= 3
            }
        )

        try await Task.sleep(for: .milliseconds(900))
        handler.stop()

        XCTAssertEqual(updatesLock.withLock { $0 }, ["Gesprochener Satz."])
    }

    func testModelManagerUsesHintAwarePluginWhenMultipleHintsAreSelected() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockHintPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.hints",
                    name: "Mock Hints",
                    version: "1.0.0",
                    principalClass: "MockHintPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        _ = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.25, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe
        )

        XCTAssertEqual(plugin.lastSelection.languageHints, ["de", "en"])
        XCTAssertNil(plugin.lastSelection.requestedLanguage)
    }

    func testModelManagerPassesDictionaryTermHintsToOptInPlugin() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockDictionaryTermHintPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.dictionary-term-hints",
                    name: "Mock Dictionary Term Hints",
                    version: "1.0.0",
                    principalClass: "MockDictionaryTermHintPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let result = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.25, count: 16_000),
            languageSelection: .exact("en"),
            task: .transcribe,
            prompt: "Prompt Terms",
            dictionaryTermHints: [
                PluginDictionaryTermHint(text: "Caivex", ctcMinSimilarity: 0.65),
                PluginDictionaryTermHint(text: "Reson8", ctcMinSimilarity: nil),
            ]
        )

        XCTAssertEqual(result.text, "hinted terms")
        XCTAssertEqual(plugin.lastPrompt, "Prompt Terms")
        XCTAssertEqual(plugin.lastHints, [
            PluginDictionaryTermHint(text: "Caivex", ctcMinSimilarity: 0.65),
            PluginDictionaryTermHint(text: "Reson8", ctcMinSimilarity: nil),
        ])
    }

    func testModelManagerKeepsPromptFallbackForPluginsWithoutDictionaryTermHintProtocol() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBatchPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.batch",
                    name: "Mock Batch",
                    version: "1.0.0",
                    principalClass: "MockBatchPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        _ = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.25, count: 16_000),
            languageSelection: .exact("en"),
            task: .transcribe,
            prompt: "Prompt Terms",
            dictionaryTermHints: [PluginDictionaryTermHint(text: "Caivex", ctcMinSimilarity: 0.65)]
        )

        XCTAssertEqual(plugin.lastPrompt, "Prompt Terms")
    }

    func testModelManagerUsesFirstSelectedHintForLegacyPluginsWithMultipleHints() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBatchPlugin()
        plugin.languages = ["de", "en"]
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.batch",
                    name: "Mock Batch",
                    version: "1.0.0",
                    principalClass: "MockBatchPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let result = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.25, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe
        )

        XCTAssertEqual(result.detectedLanguage, "de")
    }

    func testModelManagerFiltersUnsupportedHintsBeforeLegacyFallback() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockBatchPlugin()
        plugin.languages = ["en"]
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.batch",
                    name: "Mock Batch",
                    version: "1.0.0",
                    principalClass: "MockBatchPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let result = try await modelManager.transcribe(
            audioSamples: Array(repeating: 0.25, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe
        )

        XCTAssertEqual(result.detectedLanguage, "en")
    }

    func testStreamingHandlerUsesHintAwareLiveSessionWhenAvailable() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockHintLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live-hints",
                    name: "Mock Live Hints",
                    version: "1.0.0",
                    principalClass: "MockHintLivePlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in (Array(repeating: 0.1, count: 4000), 4000) },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Hint Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .hints(["de", "en"]),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            stateCheck: { false }
        )

        try await Task.sleep(for: .milliseconds(150))
        _ = await handler.finish()

        XCTAssertEqual(plugin.lastSelection.languageHints, ["de", "en"])
        XCTAssertNil(plugin.lastSelection.requestedLanguage)
        XCTAssertEqual(plugin.lastPrompt, "Hint Terms")
    }

    func testHiddenPreviewSkipsBatchPreviewFallbackLoop() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockStreamingFallbackPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.streaming-fallback",
                    name: "Mock Streaming Fallback",
                    version: "1.0.0",
                    principalClass: "MockStreamingFallbackPlugin",
                    requiresAPIKey: false
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { Array(repeating: 0.5, count: 160_000) },
            recentBufferProvider: { _ in Array(repeating: 0.5, count: 160_000) },
            bufferDeltaProvider: { _ in ([], 0) },
            bufferedDurationProvider: { 10.0 }
        )

        handler.start(
            streamPrompt: "Unused Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            previewHidden: true,
            stateCheck: { true }
        )

        try await Task.sleep(for: .milliseconds(3400))
        let result = await handler.finish().result

        XCTAssertNil(result)
        XCTAssertEqual(plugin.transcribeCallCount, 0)
    }

    func testLiveSessionRunsWhenPreviewIsHidden() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = MockLivePlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.live",
                    name: "Mock Live",
                    version: "1.0.0",
                    principalClass: "MockLivePlugin",
                    requiresAPIKey: false,
                    capabilities: [PluginCapability.liveDictation.rawValue]
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)

        let handler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [] },
            recentBufferProvider: { _ in [] },
            bufferDeltaProvider: { _ in (Array(repeating: 0.1, count: 4000), 4000) },
            bufferedDurationProvider: { 0.25 }
        )

        handler.start(
            streamPrompt: "Live Terms",
            engineOverrideId: plugin.providerId,
            selectedProviderId: plugin.providerId,
            languageSelection: .exact("en"),
            task: .transcribe,
            cloudModelOverride: nil,
            allowLiveTranscription: true,
            previewHidden: true,
            stateCheck: { false }
        )

        try await Task.sleep(for: .milliseconds(150))
        let result = await handler.finish().result

        XCTAssertEqual(result?.text, "finished")
        XCTAssertEqual(plugin.liveSessionCreateCount, 1)
    }

    func testModelManagerPrefersLiveSessionOnlyForLiveDictationCapablePlugins() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let optedInLivePlugin = MockLivePlugin()
        let plainLivePlugin = MockHintLivePlugin()
        let batchPlugin = MockBatchPlugin()
        func loaded(
            _ instance: TypeWhisperPlugin,
            id: String,
            capabilities: [String]?
        ) -> LoadedPlugin {
            LoadedPlugin(
                manifest: PluginManifest(
                    id: id,
                    name: id,
                    version: "1.0.0",
                    principalClass: id,
                    capabilities: capabilities
                ),
                instance: instance,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        }
        let liveDictation = [PluginCapability.liveDictation.rawValue]
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            loaded(optedInLivePlugin, id: "com.typewhisper.mock.live", capabilities: liveDictation),
            loaded(plainLivePlugin, id: "com.typewhisper.mock.live-hints", capabilities: nil),
            loaded(batchPlugin, id: "com.typewhisper.mock.batch", capabilities: liveDictation),
        ]

        let modelManager = ModelManagerService()

        XCTAssertTrue(modelManager.prefersLiveSessionForDictation(engineOverrideId: optedInLivePlugin.providerId))
        XCTAssertFalse(modelManager.prefersLiveSessionForDictation(engineOverrideId: plainLivePlugin.providerId))
        XCTAssertFalse(modelManager.prefersLiveSessionForDictation(engineOverrideId: batchPlugin.providerId))
        XCTAssertFalse(modelManager.prefersLiveSessionForDictation(engineOverrideId: "missing-engine"))
    }
}
