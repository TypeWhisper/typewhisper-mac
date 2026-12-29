import CoreML
import Foundation
import XCTest
import WhisperKit
import class WhisperKit.TranscriptionResult
import struct WhisperKit.TranscriptionSegment
import TypeWhisperPluginSDK
import os
@testable import TypeWhisper

/// Runs WhisperKit's real VAD chunker and batch scheduler, replacing only inference.
private final class FailingChunkWhisperKit: WhisperKit, @unchecked Sendable {
    enum FailureMode { case once, always, cancelled, none }
    var failureMode: FailureMode = .once
    private let state = OSAllocatedUnfairLock(initialState: (attempts: [Int: Int](), requests: [DecodingOptions]()))
    var attempts: [Int: Int] { state.withLock { $0.attempts } }
    var requests: [DecodingOptions] { state.withLock { $0.requests } }

    override func runTranscribeTask(
        audioArray: [Float],
        decodeOptions: DecodingOptions? = nil,
        callback: TranscriptionCallback = nil,
        segmentCallback: SegmentDiscoveryCallback? = nil
    ) async throws -> [TranscriptionResult] {
        let marker = Int(audioArray.first ?? 0)
        let attempt = state.withLock { state in
            state.attempts[marker, default: 0] += 1
            if let decodeOptions { state.requests.append(decodeOptions) }
            return state.attempts[marker, default: 0]
        }
        if marker == 2 {
            switch failureMode {
            case .once where attempt == 1, .always:
                throw WhisperError.transcriptionFailed("injected chunk failure")
            case .cancelled:
                throw CancellationError()
            default: break
            }
        }
        let text = "part \(marker)"
        let segment = TranscriptionSegment(
            start: 0, end: Float(audioArray.count) / Float(WhisperKit.sampleRate), text: text
        )
        _ = callback?(TranscriptionProgress(timings: TranscriptionTimings(), text: text, tokens: []))
        (segmentCallback ?? segmentDiscoveryCallback)?([segment])
        return [TranscriptionResult(text: text, segments: [segment], language: "nl", timings: TranscriptionTimings())]
    }
}

/// One token per character, so a prompt's token count is its length.
private final class CharacterTokenizer: WhisperTokenizer {
    let specialTokens = SpecialTokens(
        endToken: 50257, englishToken: 50259, noSpeechToken: 50363, noTimestampsToken: 50364,
        specialTokenBegin: 50257, startOfPreviousToken: 50362, startOfTranscriptToken: 50258,
        timeTokenBegin: 50365, transcribeToken: 50360, translateToken: 50359, whitespaceToken: 220
    )
    let allLanguageTokens: Set<Int> = [50259]

    func encode(text: String) -> [Int] { text.unicodeScalars.map { Int($0.value) } }
    func decode(tokens: [Int]) -> String {
        String(String.UnicodeScalarView(tokens.compactMap { UnicodeScalar(UInt32($0)) }))
    }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) { ([], []) }
}

/// Answers with `heard` without a prompt and with `heardWithTerms` with one, or fails
/// with a prompt when `failsWithTerms` is set.
private final class DictionaryTermsWhisperKit: WhisperKit, @unchecked Sendable {
    var heard = ""
    var heardWithTerms = ""
    var failsWithTerms = false
    private let state = OSAllocatedUnfairLock(initialState: [DecodingOptions]())
    var requests: [DecodingOptions] { state.withLock { $0 } }

    override func runTranscribeTask(
        audioArray: [Float],
        decodeOptions: DecodingOptions? = nil,
        callback: TranscriptionCallback = nil,
        segmentCallback: SegmentDiscoveryCallback? = nil
    ) async throws -> [TranscriptionResult] {
        if let decodeOptions { state.withLock { $0.append(decodeOptions) } }
        if failsWithTerms, decodeOptions?.promptTokens != nil {
            throw WhisperError.decodingLogitsFailed("Unable to decode logits from the model output")
        }
        let text = decodeOptions?.promptTokens == nil ? heard : heardWithTerms
        let segment = TranscriptionSegment(start: 0, end: 2, text: text)
        return [TranscriptionResult(text: text, segments: [segment], language: "no", timings: TranscriptionTimings())]
    }
}

/// Records how its models are loaded, without loading any.
private final class LoadRecordingWhisperKit: WhisperKit, @unchecked Sendable {
    private let loads = OSAllocatedUnfairLock(initialState: [Bool]())
    /// One entry per load: whether it only prewarmed the models.
    var recordedPrewarmModes: [Bool] { loads.withLock { $0 } }

    override func loadModels(prewarmMode: Bool = false) async throws {
        loads.withLock { $0.append(prewarmMode) }
    }
}

/// Counts how often it encodes and answers each time with a new array.
private final class CountingAudioEncoder: AudioEncoding, WhisperMLModel {
    var model: MLModel?
    var embedSize: Int? { 1 }
    private(set) var encodings = 0

    func encodeFeatures(_ features: any FeatureExtractorOutputType) async throws -> (any AudioEncoderOutputType)? {
        encodings += 1
        return try MLMultiArray(shape: [1], dataType: .float32)
    }
}

@MainActor
final class WhisperKitPluginLifecycleTests: XCTestCase {
    private static let homelabTerms = "RayNAS, Proxmox, OPNsense, Mosjøen, Home Assistant, TrueNAS, Grafana, WireGuard"

    private func makeDictionaryTermsEngine(heard: String, heardWithTerms: String) async throws -> DictionaryTermsWhisperKit {
        let engine = try await DictionaryTermsWhisperKit(WhisperKitConfig(load: false, download: false))
        engine.tokenizer = CharacterTokenizer()
        engine.heard = heard
        engine.heardWithTerms = heardWithTerms
        return engine
    }

    func testDictationWithoutWordsCloseToATermIsTranscribedOnceWithoutThem() async throws {
        let engine = try await makeDictionaryTermsEngine(
            heard: "Jeg skal handle melk og brød etter jobb i dag.",
            heardWithTerms: "unexpected"
        )

        let result = try await WhisperKitPlugin.transcribe(
            with: engine,
            samples: [Float](repeating: 0, count: 3 * WhisperKit.sampleRate),
            options: WhisperKitPlugin.decodingOptions(language: "no", translate: false),
            prompt: Self.homelabTerms
        )

        XCTAssertEqual(result.text, "Jeg skal handle melk og brød etter jobb i dag.")
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertNil(engine.requests.first?.promptTokens)
    }

    func testDictationCloseToTermsIsTranscribedAgainWithOnlyThoseTerms() async throws {
        let engine = try await makeDictionaryTermsEngine(
            heard: "Kan du sjekke opp en sense før vi kjører til Morsjøen?",
            heardWithTerms: "Kan du sjekke OPNsense før vi kjører til Mosjøen?"
        )

        let result = try await WhisperKitPlugin.transcribe(
            with: engine,
            samples: [Float](repeating: 0, count: 3 * WhisperKit.sampleRate),
            options: WhisperKitPlugin.decodingOptions(language: "no", translate: false),
            prompt: Self.homelabTerms
        )

        XCTAssertEqual(result.text, "Kan du sjekke OPNsense før vi kjører til Mosjøen?")
        XCTAssertEqual(engine.requests.count, 2)
        let prompt = engine.requests.last?.promptTokens.map { CharacterTokenizer().decode(tokens: $0) }
        XCTAssertEqual(
            prompt?.trimmingCharacters(in: .whitespaces),
            "The audio may contain these names or technical terms: OPNsense, Mosjøen."
        )
    }

    func testDictationKeepsTheFirstPassWhenTheSecondComesBackEmpty() async throws {
        let engine = try await makeDictionaryTermsEngine(
            heard: "Kan du sjekke opp en sense før vi kjører til Morsjøen?",
            heardWithTerms: ""
        )

        let result = try await WhisperKitPlugin.transcribe(
            with: engine,
            samples: [Float](repeating: 0, count: 3 * WhisperKit.sampleRate),
            options: WhisperKitPlugin.decodingOptions(language: "no", translate: false),
            prompt: Self.homelabTerms
        )

        XCTAssertEqual(result.text, "Kan du sjekke opp en sense før vi kjører til Morsjøen?")
        XCTAssertEqual(engine.requests.count, 2)
    }

    func testDictationKeepsTheFirstPassWhenTheSecondFails() async throws {
        let engine = try await makeDictionaryTermsEngine(
            heard: "Kan du sjekke opp en sense før vi kjører til Morsjøen?",
            heardWithTerms: "unexpected"
        )
        engine.failsWithTerms = true

        let result = try await WhisperKitPlugin.transcribe(
            with: engine,
            samples: [Float](repeating: 0, count: 3 * WhisperKit.sampleRate),
            options: WhisperKitPlugin.decodingOptions(language: "no", translate: false),
            prompt: Self.homelabTerms
        )

        XCTAssertEqual(result.text, "Kan du sjekke opp en sense før vi kjører til Morsjøen?")
        XCTAssertEqual(engine.requests.count, 2)
    }

    func testTermWithACommaFromTheHostsHintsStaysOneTerm() async throws {
        let engine = try await makeDictionaryTermsEngine(
            heard: "Ich rufe bei Smith Jones und Co an.",
            heardWithTerms: "Ich rufe bei Smith, Jones & Co an."
        )

        let result = try await WhisperKitPlugin.transcribe(
            with: engine,
            samples: [Float](repeating: 0, count: 3 * WhisperKit.sampleRate),
            options: WhisperKitPlugin.decodingOptions(language: "de", translate: false),
            prompt: "Smith, Jones & Co, OPNsense",
            dictionaryTermHints: [PluginDictionaryTermHint(text: "Smith, Jones & Co"), PluginDictionaryTermHint(text: "OPNsense")]
        )

        XCTAssertEqual(result.text, "Ich rufe bei Smith, Jones & Co an.")
        XCTAssertEqual(engine.requests.count, 2)
        let prompt = engine.requests.last?.promptTokens.map { CharacterTokenizer().decode(tokens: $0) }
        XCTAssertEqual(
            prompt?.trimmingCharacters(in: .whitespaces),
            "The audio may contain these names or technical terms: Smith, Jones & Co."
        )
    }

    func testHintsOnlyCountForAPromptThatListsTheSameTerms() {
        let hints = [PluginDictionaryTermHint(text: "Smith, Jones & Co"), PluginDictionaryTermHint(text: "OPNsense")]

        XCTAssertEqual(
            WhisperKitPlugin.dictionaryTerms(fromPrompt: "Smith, Jones & Co, OPNsense", hints: hints),
            ["Smith, Jones & Co", "OPNsense"]
        )
        XCTAssertNil(WhisperKitPlugin.dictionaryTerms(fromPrompt: "Use British spelling.\nSmith, Jones & Co, OPNsense", hints: hints))
    }

    func testDictationThatAlreadyWritesItsTermsIsNotTranscribedAgain() async throws {
        let engine = try await makeDictionaryTermsEngine(
            heard: "Home Assistant viser at Grafana er nede.",
            heardWithTerms: "unexpected"
        )

        let result = try await WhisperKitPlugin.transcribe(
            with: engine,
            samples: [Float](repeating: 0, count: 3 * WhisperKit.sampleRate),
            options: WhisperKitPlugin.decodingOptions(language: "no", translate: false),
            prompt: Self.homelabTerms
        )

        XCTAssertEqual(result.text, "Home Assistant viser at Grafana er nede.")
        XCTAssertEqual(engine.requests.count, 1)
    }

    func testTermPromptKeepsTheInstructionAndFirstTermsWithinWhisperKitsPromptTokens() throws {
        let terms = (1...20).map { "Term\($0)Name" }

        let conditioning = try XCTUnwrap(WhisperKitPlugin.termConditioning(terms, tokenizer: CharacterTokenizer()))

        // WhisperKit keeps only the last 111 prompt tokens, so a longer prompt lost its start.
        XCTAssertLessThanOrEqual(conditioning.tokens.count, WhisperKitPlugin.maxPromptTokens)
        XCTAssertEqual(WhisperKitPlugin.maxPromptTokens, 111)
        XCTAssertEqual(
            conditioning.text,
            "The audio may contain these names or technical terms: Term1Name, Term2Name, Term3Name, Term4Name, Term5Name."
        )
    }

    func testTermSelectionFindsMisheardTermsButNotOrdinaryWords() {
        let terms = ["RayNAS", "OPNsense", "WireGuard", "Vaultwarden", "Immich", "AWS"]

        XCTAssertEqual(
            WhisperKitTermSelection.termsToCondition(terms, transcript: "Kan du sjekke opp en sense i dag?"),
            ["OPNsense"]
        )
        XCTAssertEqual(
            WhisperKitTermSelection.termsToCondition(terms, transcript: "Jeg bruker Veiergard og Væltvarden."),
            ["WireGuard", "Vaultwarden"]
        )
        XCTAssertEqual(WhisperKitTermSelection.termsToCondition(terms, transcript: "Ich melde mich morgen."), [])
        // Short terms need their spelling, so "was" does not bring in "AWS".
        XCTAssertEqual(WhisperKitTermSelection.termsToCondition(terms, transcript: "Was ist das?"), [])
        XCTAssertEqual(WhisperKitTermSelection.termsToCondition(terms, transcript: "Das läuft auf aws."), ["AWS"])
    }

    func testTermSelectionFindsTermsInTextWithoutSpaces() {
        XCTAssertEqual(
            WhisperKitTermSelection.termsToCondition(["Kubernetes"], transcript: "我们使用Kubernets来管理所有的服务器和容器"),
            ["Kubernetes"]
        )
        XCTAssertEqual(
            WhisperKitTermSelection.termsToCondition(["Kubernetes"], transcript: "我们使用Kubernetes来管理所有的服务器和容器"),
            []
        )
    }

    func testTermSelectionFindsShortTermsSpelledLetterByLetter() {
        let terms = ["NASA", "HTTP", "GPT4"]

        XCTAssertEqual(WhisperKitTermSelection.termsToCondition(terms, transcript: "This is an N A S A project."), ["NASA"])
        XCTAssertEqual(WhisperKitTermSelection.termsToCondition(terms, transcript: "Please use G P T 4 for this."), ["GPT4"])
        XCTAssertEqual(WhisperKitTermSelection.termsToCondition(terms, transcript: "Use H T T here."), [])
    }

    func testTermInsideALongerWordDoesNotCountAsWritten() {
        XCTAssertEqual(
            WhisperKitTermSelection.termsToCondition(["Xcode"], transcript: "The Xcodebuild script launches xcode."),
            ["Xcode"]
        )
        XCTAssertEqual(
            WhisperKitTermSelection.termsToCondition(["Xcode"], transcript: "The Xcodebuild script launches Xcode."),
            []
        )
    }

    func testPromptPrefillingDecoderFeedsEveryForcedTokenButTheLast() {
        let tokenizer = CharacterTokenizer()
        let special = tokenizer.specialTokens

        // WhisperKit's loop then starts at the last forced token, as it does without a
        // prompt, so its checks see the first token it writes.
        XCTAssertEqual(
            WhisperKitPromptPrefillingDecoder.tokensToPrefill(
                of: [special.startOfPreviousToken, 70, 71, special.startOfTranscriptToken, 50288, special.transcribeToken, special.timeTokenBegin],
                tokenizer: tokenizer
            ),
            [special.startOfPreviousToken, 70, 71, special.startOfTranscriptToken, 50288, special.transcribeToken]
        )
        XCTAssertNil(
            WhisperKitPromptPrefillingDecoder.tokensToPrefill(
                of: [special.startOfTranscriptToken, 50288, special.transcribeToken, special.timeTokenBegin],
                tokenizer: tokenizer
            )
        )
    }

    nonisolated func testAudioEncoderReusesItsOutputOnlyForTheSameFeatures() async throws {
        func features(_ values: [Float]) throws -> MLMultiArray {
            let array = try MLMultiArray(shape: [NSNumber(value: values.count)], dataType: .float32)
            for (index, value) in values.enumerated() { array[index] = NSNumber(value: value) }
            return array
        }
        let base = CountingAudioEncoder()
        let encoder = WhisperKitReusingAudioEncoder(base: base)

        // The dictionary retry computes the same features again, in a new array.
        let first = try await encoder.encodeFeatures(features([0.1, 0.2, 0.3])) as? MLMultiArray
        let again = try await encoder.encodeFeatures(features([0.1, 0.2, 0.3])) as? MLMultiArray
        XCTAssertEqual(base.encodings, 1)
        XCTAssertTrue(first === again)

        let other = try await encoder.encodeFeatures(features([0.1, 0.2, 0.4])) as? MLMultiArray
        XCTAssertEqual(base.encodings, 2)
        XCTAssertFalse(other === first)

        encoder.unloadModel()
        _ = try await encoder.encodeFeatures(features([0.1, 0.2, 0.4]))
        XCTAssertEqual(base.encodings, 3)
    }

    private final class MockEventBus: EventBusProtocol {
        @discardableResult
        func subscribe(handler: @escaping @Sendable (TypeWhisperEvent) async -> Void) -> UUID { UUID() }
        func unsubscribe(id: UUID) {}
    }

    private final class MockHostServices: HostServices, HostModelLifecyclePolicyProviding, HostManagedPolicyProviding, @unchecked Sendable {
        private var defaults: [String: Any]
        private var secrets: [String: String] = [:]

        let pluginDataDirectory: URL
        let eventBus: EventBusProtocol = MockEventBus()
        var activeAppBundleId: String?
        var activeAppName: String?
        var availableRuleNames: [String] = []
        var shouldRestoreLoadedModelsPassively: Bool
        var refusalReason: String?
        /// Runs when the plugin checks whether it may download, which happens during a model load.
        var onModelDownloadCheck: (() -> Void)?
        var modelDownloadRefusal: String? {
            get {
                onModelDownloadCheck?()
                return refusalReason
            }
            set { refusalReason = newValue }
        }
        private(set) var capabilitiesChangedCount = 0

        init(
            pluginDataDirectory: URL,
            defaults: [String: Any] = [:],
            shouldRestoreLoadedModelsPassively: Bool = true
        ) {
            self.pluginDataDirectory = pluginDataDirectory
            self.defaults = defaults
            self.shouldRestoreLoadedModelsPassively = shouldRestoreLoadedModelsPassively
        }

        func storeSecret(key: String, value: String) throws { secrets[key] = value }
        func loadSecret(key: String) -> String? { secrets[key] }
        func userDefault(forKey key: String) -> Any? { defaults[key] }
        func setUserDefault(_ value: Any?, forKey key: String) { defaults[key] = value }
        func notifyCapabilitiesChanged() { capabilitiesChangedCount += 1 }
        func setStreamingDisplayActive(_ active: Bool) {}
    }

    private func makeHost(
        defaults: [String: Any] = [:],
        shouldRestoreLoadedModelsPassively: Bool = true
    ) throws -> MockHostServices {
        let pluginDataDirectory = try TestSupport.makeTemporaryDirectory(prefix: "WhisperKitLifecycleTests")
        return MockHostServices(
            pluginDataDirectory: pluginDataDirectory,
            defaults: defaults,
            shouldRestoreLoadedModelsPassively: shouldRestoreLoadedModelsPassively
        )
    }

    #if DEBUG
    private func waitForRestoreLoadedModelInvocationCount(
        _ plugin: WhisperKitPlugin,
        toBecome expected: Int,
        timeout: Duration = .seconds(1),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if plugin.restoreLoadedModelInvocationCountForTesting == expected {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(plugin.restoreLoadedModelInvocationCountForTesting, expected, file: file, line: line)
    }
    #endif

    func testAvailableModelsIncludeDistilLargeV3Turbo() {
        let model = WhisperKitPlugin.availableModels.first {
            $0.id == "distil-whisper_distil-large-v3_turbo"
        }

        XCTAssertEqual(model?.displayName, "Distil Large v3 Turbo")
        XCTAssertEqual(model?.sizeDescription, "~1.5 GB")
        XCTAssertEqual(model?.ramRequirement, "8 GB+")
    }

    func testExactChineseLanguageDisablesWhisperKitLanguageDetection() {
        let options = WhisperKitPlugin.decodingOptions(language: "zh", translate: false)

        XCTAssertEqual(options.language, "zh")
        XCTAssertFalse(options.detectLanguage)
    }

    func testLanguageDetectionStartsWithoutThePrefillCache() {
        let detecting = WhisperKitPlugin.decodingOptions(language: nil, translate: false)
        XCTAssertTrue(detecting.detectLanguage)
        XCTAssertFalse(detecting.usePrefillCache)

        XCTAssertTrue(WhisperKitPlugin.decodingOptions(language: "de", translate: false).usePrefillCache)
    }

    func testDistilModelsOfferAndDecodeOnlyEnglish() {
        for model in WhisperKitPlugin.availableModels {
            let isDistil = model.displayName.hasPrefix("Distil")
            XCTAssertEqual(WhisperKitPlugin.supportedLanguages(ofModel: model.id) == ["en"], isDistil, model.id)

            for language in ["de", nil] {
                let options = WhisperKitPlugin.decodingOptions(language: language, translate: true, modelId: model.id)
                XCTAssertEqual(options.language, isDistil ? "en" : language, model.id)
                XCTAssertEqual(options.detectLanguage, !isDistil && language == nil, model.id)
                XCTAssertEqual(options.task, isDistil ? .transcribe : .translate, model.id)
            }
        }
    }

    func testDistilModelsAreListedOnlyOnceInstalled() throws {
        let host = try makeHost()
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.applicationSupportDirectory = host.pluginDataDirectory.appendingPathComponent("Application Support")
        plugin.activate(host: host)

        XCTAssertFalse(plugin.availableModels.contains { $0.displayName.hasPrefix("Distil") })
        XCTAssertEqual(plugin.availableModels.count, WhisperKitPlugin.availableModels.count - 2)

        let modelId = "distil-whisper_distil-large-v3"
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: modelId)

        let distil = plugin.availableModels.filter { $0.displayName.hasPrefix("Distil") }
        XCTAssertEqual(distil.map(\.id), [modelId])
        XCTAssertEqual(distil.first?.languageCount, 0)
        XCTAssertEqual(distil.first?.sizeDescription, "~1.5 GB - English only")
        XCTAssertEqual(plugin.downloadedModels.map(\.id), [modelId])
    }

    /// Loading such a model moves it to the plugin's folder, so it needs its row in the settings.
    func testDistilModelInAnOldModelFolderStaysListed() throws {
        for parent in ["TypeWhisper/models", "TypeWhisper-Dev/models/models"] {
            let host = try makeHost()
            defer { TestSupport.remove(host.pluginDataDirectory) }
            let plugin = WhisperKitPlugin()
            plugin.applicationSupportDirectory = host.pluginDataDirectory.appendingPathComponent("Application Support")
            plugin.activate(host: host)

            let modelId = "distil-whisper_distil-large-v3"
            let oldFolder = plugin.applicationSupportDirectory
                .appendingPathComponent(parent)
                .appendingPathComponent("argmaxinc/whisperkit-coreml")
            try FileManager.default.createDirectory(at: oldFolder, withIntermediateDirectories: true)
            try FileManager.default.moveItem(
                at: makeUsableWhisperModelDirectory(host: host, modelId: modelId),
                to: oldFolder.appendingPathComponent(modelId)
            )

            XCTAssertEqual(plugin.availableModels.filter { $0.displayName.hasPrefix("Distil") }.map(\.id), [modelId], parent)
            XCTAssertTrue(plugin.downloadedModels.isEmpty, parent)
        }
    }

    func testLongTranscriptionRetriesFailedChunkAndKeepsItsPosition() async throws {
        let engine = try await FailingChunkWhisperKit(WhisperKitConfig(load: false, download: false))
        let samples = (1...3).flatMap { Array(repeating: Float($0), count: 30 * WhisperKit.sampleRate) }
        var options = WhisperKitPlugin.decodingOptions(language: "nl", translate: false)
        options.promptTokens = [42]

        let results = try await WhisperKitPlugin.transcribeAudio(with: engine, samples: samples, options: options)

        XCTAssertEqual(results.text, "part 1 part 2 part 3")
        XCTAssertEqual(results.segments.map(\.start), [0, 30, 60])
        XCTAssertEqual(results.segments.map(\.end), [30, 60, 90])
        XCTAssertEqual(engine.attempts, [1: 1, 2: 2, 3: 1])
        XCTAssertTrue(engine.requests.allSatisfy { $0.language == "nl" && $0.promptTokens == [42] && $0.task == .transcribe })
    }

    func testLongTranscriptionDoesNotReturnPartialSuccessWhenChunkRetryFails() async throws {
        let engine = try await FailingChunkWhisperKit(WhisperKitConfig(load: false, download: false))
        engine.failureMode = .always
        let samples = (1...3).flatMap { Array(repeating: Float($0), count: 30 * WhisperKit.sampleRate) }

        do {
            _ = try await WhisperKitPlugin.transcribeAudio(
                with: engine, samples: samples,
                options: WhisperKitPlugin.decodingOptions(language: "nl", translate: false)
            )
            XCTFail("A missing middle chunk must not be returned as a successful transcript")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("2 of 3"), error.localizedDescription)
        }
        XCTAssertEqual(engine.attempts[2], 2)
    }

    func testLongTranscriptionReportsRecoveredChunkSourceProgressAtOriginalOffset() async throws {
        let engine = try await FailingChunkWhisperKit(WhisperKitConfig(load: false, download: false))
        let discoveredSegments = OSAllocatedUnfairLock(initialState: [TranscriptionSegment]())
        let capture: @Sendable ([TranscriptionSegment]) -> Void = { segments in
            discoveredSegments.withLock { $0.append(contentsOf: segments) }
        }
        engine.segmentDiscoveryCallback = capture
        let samples = (1...3).flatMap { Array(repeating: Float($0), count: 30 * WhisperKit.sampleRate) }

        let result = try await WhisperKitPlugin.transcribeAudio(
            with: engine, samples: samples,
            options: WhisperKitPlugin.decodingOptions(language: "nl", translate: false)
        )

        let recovered = try XCTUnwrap(discoveredSegments.withLock { $0.first { $0.text == "part 2" } })
        XCTAssertEqual(recovered.seek, 30 * WhisperKit.sampleRate)
        XCTAssertEqual(recovered.start, 30)
        XCTAssertEqual(recovered.end, 60)
        let progress = try XCTUnwrap(WhisperKitPlugin.sourceProgress(
            fromDiscoveredSegments: [recovered], totalDuration: 90
        ))
        XCTAssertEqual(progress.processedDuration, 60)
        XCTAssertEqual(try XCTUnwrap(progress.fractionCompleted), 2.0 / 3.0, accuracy: 0.000_001)
        // Callback adjustment must not offset the returned results a second time.
        XCTAssertEqual(result.segments.map(\.start), [0, 30, 60])
        XCTAssertEqual(result.segments.map(\.end), [30, 60, 90])
    }

    func testLongTranscriptionDoesNotRetryCancelledChunk() async throws {
        let engine = try await FailingChunkWhisperKit(WhisperKitConfig(load: false, download: false))
        engine.failureMode = .cancelled
        let samples = (1...3).flatMap { Array(repeating: Float($0), count: 30 * WhisperKit.sampleRate) }
        do {
            _ = try await WhisperKitPlugin.transcribeAudio(
                with: engine, samples: samples,
                options: WhisperKitPlugin.decodingOptions(language: nil, translate: false)
            )
            XCTFail("Cancellation must not become partial success")
        } catch is CancellationError {
            XCTAssertEqual(engine.attempts[2], 1)
        }
    }

    func testCallbackCancellationDoesNotReturnPartialTranscriptOrRetry() async throws {
        for seconds in [10, 90] {
            let engine = try await FailingChunkWhisperKit(WhisperKitConfig(load: false, download: false))
            engine.failureMode = .none
            do {
                _ = try await WhisperKitPlugin.transcribeAudio(
                    with: engine,
                    samples: Array(repeating: 2, count: seconds * WhisperKit.sampleRate),
                    options: WhisperKitPlugin.decodingOptions(language: nil, translate: false),
                    callback: { _ in false }
                )
                XCTFail("A cancelled transcription must not report success")
            } catch is CancellationError {
                XCTAssertEqual(engine.attempts[2], seconds == 10 ? 1 : 3)
            }
        }
    }

    func testLongTranscriptionKeepsFinalBatchOffsetsWithShortLastChunk() async throws {
        let engine = try await FailingChunkWhisperKit(WhisperKitConfig(load: false, download: false))
        engine.failureMode = .none
        let samples = (1...5).flatMap { Array(repeating: Float($0), count: 30 * WhisperKit.sampleRate) }
            + Array(repeating: Float(6), count: 5 * WhisperKit.sampleRate)
        var options = WhisperKitPlugin.decodingOptions(language: "nl", translate: true)
        options.concurrentWorkerCount = 4

        let result = try await WhisperKitPlugin.transcribeAudio(with: engine, samples: samples, options: options)

        XCTAssertEqual(result.text, "part 1 part 2 part 3 part 4 part 5 part 6")
        XCTAssertEqual(result.segments.map(\.start), [0, 30, 60, 90, 120, 150])
        XCTAssertEqual(result.segments.last?.end, 155)
        XCTAssertEqual(engine.attempts, [1: 1, 2: 1, 3: 1, 4: 1, 5: 1, 6: 1])
        XCTAssertTrue(engine.requests.allSatisfy { $0.task == .translate && $0.language == "nl" })
    }

    func testActivationPromotesPersistedLoadedModelToSelectedModelWhenSelectionMissing() async throws {
        let host = try makeHost(defaults: ["loadedModel": "openai_whisper-tiny"])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "openai_whisper-tiny")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "openai_whisper-tiny")

        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "openai_whisper-tiny")
        XCTAssertEqual(host.capabilitiesChangedCount, 0)
    }

    func testActivationSkipsPassiveRestoreWhenHostDisallowsIt() async throws {
        let host = try makeHost(
            defaults: ["loadedModel": "openai_whisper-tiny"],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertFalse(plugin.shouldRestoreLoadedModelsPassively)
        XCTAssertEqual(plugin.selectedModelId, "openai_whisper-tiny")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "openai_whisper-tiny")

        #if DEBUG
        await waitForRestoreLoadedModelInvocationCount(plugin, toBecome: 0)
        #endif

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "openai_whisper-tiny")
        XCTAssertEqual(host.capabilitiesChangedCount, 0)
    }

    func testActivationSchedulesPassiveRestoreWhenHostAllowsIt() async throws {
        let host = try makeHost(defaults: ["loadedModel": "openai_whisper-tiny"])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertTrue(plugin.shouldRestoreLoadedModelsPassively)
        #if DEBUG
        await waitForRestoreLoadedModelInvocationCount(plugin, toBecome: 1)
        #endif
    }

    func testReconciliationRetriesActivationTimeDenialWithoutDownloadingMissingModel() async throws {
        let host = try makeHost(defaults: ["loadedModel": "openai_whisper-tiny"],
                                shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        host.shouldRestoreLoadedModelsPassively = true
        plugin.requestPassiveModelRestore()
        #if DEBUG
        await waitForRestoreLoadedModelInvocationCount(plugin, toBecome: 1)
        #endif
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertNil(plugin.loadingModelIdForTesting)
        XCTAssertEqual(host.capabilitiesChangedCount, 0)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "openai_whisper-tiny")
        plugin.deactivate()
    }

    func testQueuedPassiveRestoreRechecksSelectionBeforeStarting() async throws {
        let host = try makeHost(defaults: ["loadedModel": "openai_whisper-tiny"],
                                shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        host.shouldRestoreLoadedModelsPassively = true
        plugin.requestPassiveModelRestore()
        host.shouldRestoreLoadedModelsPassively = false
        // The controller starts on MainActor after this synchronous selection change.
        try await Task.sleep(for: .milliseconds(50))
        #if DEBUG
        XCTAssertEqual(plugin.restoreLoadedModelInvocationCountForTesting, 0)
        #endif
        XCTAssertNil(plugin.loadingModelIdForTesting)
        plugin.deactivate()
    }

    func testDeactivationCancelsQueuedPassiveRestore() async throws {
        let host = try makeHost(defaults: ["loadedModel": "openai_whisper-tiny"])
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        plugin.requestPassiveModelRestore()
        plugin.deactivate()
        try await Task.sleep(for: .milliseconds(50))
        #if DEBUG
        XCTAssertEqual(plugin.restoreLoadedModelInvocationCountForTesting, 0)
        #endif
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(host.capabilitiesChangedCount, 0)
    }

    func testRestoreWhileSameModelLoadingDoesNotStartAnotherLoad() async throws {
        let modelId = "openai_whisper-large-v3_turbo"
        let host = try makeHost(
            defaults: [
                "selectedModel": modelId,
                "loadedModel": modelId,
            ],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        plugin.setLoadingModelForTesting(modelId)

        let generation = plugin.modelLoadGenerationForTesting

        await plugin.restoreLoadedModel(allowDownloads: true)

        XCTAssertEqual(plugin.modelLoadGenerationForTesting, generation)
        XCTAssertEqual(plugin.loadingModelIdForTesting, modelId)
        XCTAssertEqual(plugin.currentSettingsActivity?.message, "Optimizing model")
        #if DEBUG
        XCTAssertEqual(plugin.restoreLoadedModelInvocationCountForTesting, 1)
        #endif
    }

    func testRestoreFallsBackToSelectedDownloadedModelWhenLoadedMarkerMissing() throws {
        let modelId = "openai_whisper-tiny"
        let host = try makeHost(
            defaults: ["selectedModel": modelId],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: modelId)

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertEqual(plugin.selectedModelId, modelId)
        XCTAssertEqual(plugin.restoreTargetModelIdForTesting(allowDownloads: false), modelId)
    }

    func testExplicitRestoreFallsBackToSelectedModelWhenLoadedMarkerMissing() throws {
        let modelId = "openai_whisper-large-v3_turbo"
        let host = try makeHost(
            defaults: ["selectedModel": modelId],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertEqual(plugin.selectedModelId, modelId)
        XCTAssertNil(plugin.restoreTargetModelIdForTesting(allowDownloads: false))
        XCTAssertEqual(plugin.restoreTargetModelIdForTesting(allowDownloads: true), modelId)
    }

    func testPreferredRestoreWinsOverPersistedLoadedModel() throws {
        let persistedModelId = "openai_whisper-tiny"
        let preferredModelId = "openai_whisper-large-v3_turbo"
        let host = try makeHost(
            defaults: [
                "selectedModel": persistedModelId,
                "loadedModel": persistedModelId,
            ],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: persistedModelId)
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: preferredModelId)

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(
            plugin.restoreTargetModelIdForTesting(
                allowDownloads: false,
                preferredModelId: preferredModelId
            ),
            preferredModelId
        )
    }

    func testPreferredRestoreDoesNotFallBackWhenRequestedModelIsNotDownloaded() throws {
        let persistedModelId = "openai_whisper-tiny"
        let preferredModelId = "openai_whisper-large-v3_turbo"
        let host = try makeHost(
            defaults: [
                "selectedModel": persistedModelId,
                "loadedModel": persistedModelId,
            ],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: persistedModelId)

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertNil(
            plugin.restoreTargetModelIdForTesting(
                allowDownloads: false,
                preferredModelId: preferredModelId
            )
        )
    }

    func testSelectingDownloadedAutoUnloadedModelSchedulesRestore() async throws {
        let modelId = "openai_whisper-tiny"
        let host = try makeHost(shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: modelId)

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        plugin.selectModel(modelId)

        #if DEBUG
        await waitForRestoreLoadedModelInvocationCount(plugin, toBecome: 1)
        #endif
        XCTAssertEqual(plugin.selectedModelId, modelId)
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, modelId)
        plugin.deactivate()
    }

    func testSelectingUndownloadedModelDoesNotScheduleRestore() async throws {
        let modelId = "openai_whisper-large-v3_turbo"
        let host = try makeHost(shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        plugin.selectModel(modelId)

        #if DEBUG
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(plugin.restoreLoadedModelInvocationCountForTesting, 0)
        #endif
        XCTAssertEqual(plugin.selectedModelId, modelId)
        XCTAssertFalse(plugin.isConfigured)
        plugin.deactivate()
    }

    func testImportWithMissingFilesStaysListedAndCanBeRemoved() async throws {
        let host = try makeHost(shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let modelId = "custom-\(UUID().uuidString.lowercased())"
        let directory = host.pluginDataDirectory.appendingPathComponent("custom-models/\(modelId)")
        // AudioEncoder and MelSpectrogram went missing outside the app.
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("TextDecoder.mlmodelc"), withIntermediateDirectories: true
        )
        let metadata = #"{"id":"\#(modelId)","displayName":"Broken","modelType":"whisperkit_coreml","origin":"local","bytes":0}"#
        try Data(metadata.utf8).write(to: directory.appendingPathComponent("typewhisper-import.json"))

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.availableModels.first { $0.id == modelId }?.downloaded, false)
        XCTAssertFalse(plugin.downloadedModels.contains { $0.id == modelId })
        try await plugin.deleteDownloadedModel(modelId)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(plugin.availableModels.contains { $0.id == modelId })
    }

    func testWhisperKitExposesPreferredModelRestoreSelector() {
        let plugin = WhisperKitPlugin()

        XCTAssertTrue(plugin.responds(to: NSSelectorFromString("triggerRestoreModelForModel:")))
    }

    func testUnloadWithoutClearingPersistenceKeepsLoadedModelMarker() throws {
        let host = try makeHost(defaults: [
            "selectedModel": "openai_whisper-tiny",
            "loadedModel": "openai_whisper-tiny",
        ])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        plugin.unloadModel(clearPersistence: false)

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.selectedModelId, "openai_whisper-tiny")
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "openai_whisper-tiny")
    }

    func testUnloadClearingPersistenceRemovesLoadedModelMarker() throws {
        let host = try makeHost(defaults: [
            "selectedModel": "openai_whisper-tiny",
            "loadedModel": "openai_whisper-tiny",
        ])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        plugin.unloadModel(clearPersistence: true)

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.selectedModelId, "openai_whisper-tiny")
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
    }

    func testAutoUnloadWaitsForAllActiveModelUsesAndKeepsLoadedModelMarker() throws {
        let modelId = "openai_whisper-tiny"
        let host = try makeHost(
            defaults: [
                "selectedModel": modelId,
                "loadedModel": modelId,
            ],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        plugin.beginModelUseForTesting()
        plugin.beginModelUseForTesting()

        plugin.triggerAutoUnload()
        XCTAssertEqual(plugin.activeModelUseCountForTesting, 2)
        XCTAssertEqual(host.capabilitiesChangedCount, 0)

        plugin.endModelUseForTesting()
        plugin.triggerAutoUnload()
        XCTAssertEqual(plugin.activeModelUseCountForTesting, 1)
        XCTAssertEqual(host.capabilitiesChangedCount, 0)

        plugin.endModelUseForTesting()
        plugin.triggerAutoUnload()

        XCTAssertEqual(plugin.activeModelUseCountForTesting, 0)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, modelId)
        XCTAssertEqual(host.capabilitiesChangedCount, 1)
    }

    @MainActor
    func testRejectedImportStaysLoadedUntilItsTranscriptionEnds() async throws {
        let modelId = "custom-\(UUID().uuidString.lowercased())"
        let host = try makeHost(shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        plugin.setModelStateForTesting(.ready(modelId), loadedModelId: modelId)
        plugin.beginModelUseForTesting()

        let unload = Task { await plugin.unloadModelWhenIdleForTesting(modelId) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(plugin.loadedModelIdForTesting, modelId)

        plugin.endModelUseForTesting()
        await unload.value
        XCTAssertNil(plugin.loadedModelIdForTesting)
        XCTAssertEqual(plugin.activeModelUseCountForTesting, 0)
    }

    /// Imports a folder whose load fails offline: without a tokenizer it needs a download, which
    /// the host refuses. `duringLoad` runs while the validation load checks that download; it can
    /// unload the model or cancel the import.
    @MainActor
    private func importModelThatFailsToLoad(
        previousModelId: String,
        duringLoad: ((WhisperKitPlugin, _ cancelImport: () -> Void) -> Void)? = nil
    ) async throws -> (MockHostServices, WhisperKitPlugin) {
        // Passive restores run; the previous model is not downloaded, so they load nothing.
        let host = try makeHost(
            defaults: ["selectedModel": previousModelId, "loadedModel": previousModelId],
            shouldRestoreLoadedModelsPassively: true
        )
        host.modelDownloadRefusal = "Your organization does not allow model downloads."
        let folder = host.pluginDataDirectory.appendingPathComponent("source/NBWhisper")
        for name in WhisperKitModelImport.requiredModelNames {
            let model = folder.appendingPathComponent("\(name).mlmodelc")
            try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: model.appendingPathComponent("coremldata.bin"))
        }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        await waitForRestoreLoadedModelInvocationCount(plugin, toBecome: 1)
        let candidate = try await plugin.inspectImportSource(.folder(folder), token: nil)
        final class TaskBox { var task: Task<PluginModelInfo, Error>? }
        let box = TaskBox()
        if let duringLoad {
            host.onModelDownloadCheck = { [weak host] in
                host?.onModelDownloadCheck = nil
                duringLoad(plugin) { box.task?.cancel() }
            }
        }
        box.task = Task { try await plugin.importModel(candidate, token: nil) }
        if case .success = await box.task!.result {
            XCTFail("The import should fail")
        }
        XCTAssertTrue(plugin.importedModels.isEmpty)
        return (host, plugin)
    }

    @MainActor
    func testImportThatFailsToLoadGivesBackTheSavedModel() async throws {
        let previousModelId = "openai_whisper-tiny"
        let (host, plugin) = try await importModelThatFailsToLoad(previousModelId: previousModelId)
        defer { plugin.deactivate(); TestSupport.remove(host.pluginDataDirectory) }

        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, previousModelId)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, previousModelId)
        XCTAssertEqual(plugin.selectedModelId, previousModelId)
        // The previous model is asked to load again.
        await waitForRestoreLoadedModelInvocationCount(plugin, toBecome: 2)
    }

    @MainActor
    func testUnloadDuringAFailingImportStaysUnloaded() async throws {
        let previousModelId = "openai_whisper-tiny"
        let (host, plugin) = try await importModelThatFailsToLoad(previousModelId: previousModelId) { plugin, _ in
            plugin.unloadModel()
        }
        defer { plugin.deactivate(); TestSupport.remove(host.pluginDataDirectory) }

        XCTAssertNil(host.userDefault(forKey: "loadedModel") as? String)
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, previousModelId)
        XCTAssertEqual(plugin.selectedModelId, previousModelId)
        // The selection comes back without loading the model.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(plugin.restoreLoadedModelInvocationCountForTesting, 1)
    }

    @MainActor
    func testImportCancelledWhileItsLoadFailsGivesBackTheSavedModel() async throws {
        let previousModelId = "openai_whisper-tiny"
        let (host, plugin) = try await importModelThatFailsToLoad(previousModelId: previousModelId) { _, cancelImport in
            cancelImport()
        }
        defer { plugin.deactivate(); TestSupport.remove(host.pluginDataDirectory) }

        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, previousModelId)
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, previousModelId)
    }

    func testEndingModelUseCannotUnderflowActiveUseCount() {
        let plugin = WhisperKitPlugin()

        plugin.endModelUseForTesting()
        plugin.beginModelUseForTesting()
        plugin.endModelUseForTesting()
        plugin.endModelUseForTesting()

        XCTAssertEqual(plugin.activeModelUseCountForTesting, 0)
    }

    func testWhisperKitDeclaresHostModelLifecyclePolicyAwareness() {
        let plugin: any TypeWhisperPlugin = WhisperKitPlugin()

        XCTAssertNotNil(plugin as? any HostModelLifecyclePolicyAwarePlugin)
    }

    func testReadyModelStateClearsLoadingSettingsActivity() throws {
        let host = try makeHost(defaults: [
            "selectedModel": "openai_whisper-large-v3_turbo",
            "loadedModel": "openai_whisper-large-v3_turbo",
        ])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        plugin.setModelStateForTesting(.loading(phase: "loading"))
        XCTAssertEqual(plugin.currentSettingsActivity?.message, "Loading model")

        plugin.setModelStateForTesting(
            .ready("openai_whisper-large-v3_turbo"),
            loadedModelId: "openai_whisper-large-v3_turbo"
        )
        XCTAssertNil(plugin.currentSettingsActivity)
    }

    func testSourceProgressDoesNotRegressDuringEarlierChunkRecovery() {
        let reported = OSAllocatedUnfairLock(initialState: [PluginTranscriptionSourceProgress]())
        let callback = WhisperKitPlugin.makeSourceProgressCallback(totalDuration: 90) { progress in
            reported.withLock { $0.append(progress) }
            return true
        }

        // Later chunks can finish before the serial retry discovers earlier segments.
        for end: Float in [30, 90, 31, 45, 60] {
            callback([TranscriptionSegment(start: 0, end: end, text: "")])
        }

        let values = reported.withLock { $0 }
        XCTAssertEqual(values.first?.processedDuration, 30)
        XCTAssertEqual(values.last?.processedDuration, 90)
        XCTAssertEqual(values.last?.fractionCompleted, 1)
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy {
            $0.processedDuration <= $1.processedDuration
        })
    }

    func testSourceProgressIsOrderedAcrossConcurrentChunkCallbacks() async {
        let reported = OSAllocatedUnfairLock(initialState: [Double]())
        let callback = WhisperKitPlugin.makeSourceProgressCallback(totalDuration: 100) { progress in
            reported.withLock { $0.append(progress.processedDuration) }
            return true
        }

        await withTaskGroup(of: Void.self) { group in
            for end in (1...100).reversed() {
                group.addTask {
                    callback([TranscriptionSegment(start: 0, end: Float(end), text: "")])
                }
            }
        }

        let values = reported.withLock { $0 }
        XCTAssertEqual(values.last, 100)
        XCTAssertTrue(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
    }

    func testSourceProgressStartsFreshForEachTranscription() {
        let reported = OSAllocatedUnfairLock(initialState: [Double]())
        let capture: @Sendable (PluginTranscriptionSourceProgress) -> Bool = { progress in
            reported.withLock { $0.append(progress.processedDuration) }
            return true
        }
        let first = WhisperKitPlugin.makeSourceProgressCallback(totalDuration: 90, onSourceProgress: capture)
        let second = WhisperKitPlugin.makeSourceProgressCallback(totalDuration: 90, onSourceProgress: capture)

        first([TranscriptionSegment(start: 0, end: 90, text: "")])
        second([TranscriptionSegment(start: 0, end: 10, text: "")])
        first([TranscriptionSegment(start: 0, end: 60, text: "")])
        second([TranscriptionSegment(start: 0, end: 20, text: "")])

        XCTAssertEqual(reported.withLock { $0 }, [90, 10, 20])
    }

    func testSourceProgressUsesLatestDiscoveredSegmentEnd() {
        let progress = WhisperKitPlugin.sourceProgress(
            fromSegmentEnds: [10, 75],
            totalDuration: 120
        )

        XCTAssertEqual(progress?.processedDuration, 75)
        XCTAssertEqual(progress?.totalDuration, 120)
        XCTAssertEqual(progress?.fractionCompleted, 0.625)
    }

    func testSourceProgressClampsLatestDiscoveredSegmentEndToTotalDuration() {
        let progress = WhisperKitPlugin.sourceProgress(
            fromSegmentEnds: [300],
            totalDuration: 120
        )

        XCTAssertEqual(progress?.processedDuration, 120)
        XCTAssertEqual(progress?.totalDuration, 120)
        XCTAssertNil(WhisperKitPlugin.sourceProgress(fromSegmentEnds: [], totalDuration: 120))
        XCTAssertNil(WhisperKitPlugin.sourceProgress(
            fromSegmentEnds: [10],
            totalDuration: 0
        ))
    }

    func testLoadedModelSuppressesLoadingSettingsActivity() throws {
        let host = try makeHost(defaults: [
            "selectedModel": "openai_whisper-large-v3_turbo",
            "loadedModel": "openai_whisper-large-v3_turbo",
        ])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        plugin.setModelStateForTesting(
            .loading(phase: "loading"),
            loadedModelId: "openai_whisper-large-v3_turbo"
        )
        XCTAssertNil(plugin.currentSettingsActivity)
    }

    func testLoadedModelKeepsSettingsStateReadyWhenWhisperKitReportsPrewarming() throws {
        let host = try makeHost(defaults: [
            "selectedModel": "openai_whisper-large-v3_turbo",
            "loadedModel": "openai_whisper-large-v3_turbo",
        ])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        plugin.setModelStateForTesting(
            .loading(phase: "prewarming"),
            loadedModelId: "openai_whisper-large-v3_turbo"
        )

        XCTAssertEqual(plugin.settingsModelState, .ready("openai_whisper-large-v3_turbo"))
    }

    func testSlowModelLoadWarningKeepsLoadActiveAndPreventsRetry() async throws {
        let host = try makeHost(defaults: [
            "selectedModel": "openai_whisper-large-v3_turbo",
            "loadedModel": "openai_whisper-large-v3_turbo",
        ], shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        plugin.setSlowModelLoadWarningDurationForTesting(.milliseconds(10))
        plugin.startSlowModelLoadWarningForTesting()
        let generation = plugin.modelLoadGenerationForTesting

        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "openai_whisper-large-v3_turbo")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "openai_whisper-large-v3_turbo")
        XCTAssertEqual(plugin.currentSettingsActivity?.isError, false)
        XCTAssertEqual(plugin.currentSettingsActivity?.message, "Model optimization is taking longer than expected")
        XCTAssertEqual(host.capabilitiesChangedCount, 1)
        XCTAssertEqual(plugin.loadingModelIdForTesting, "openai_whisper-large-v3_turbo")
        XCTAssertEqual(plugin.modelLoadGenerationForTesting, generation)

        await plugin.restoreLoadedModel(allowDownloads: true)

        XCTAssertEqual(plugin.loadingModelIdForTesting, "openai_whisper-large-v3_turbo")
        XCTAssertEqual(plugin.modelLoadGenerationForTesting, generation)
    }

    func testActivationDoesNotMarkPluginConfiguredBeforeRestoreSucceeds() async throws {
        let host = try makeHost(defaults: [
            "selectedModel": "openai_whisper-tiny",
            "loadedModel": "openai_whisper-tiny",
        ])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)

        XCTAssertFalse(plugin.isConfigured)

        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.selectedModelId, "openai_whisper-tiny")
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "openai_whisper-tiny")
    }

    func testDeleteDownloadedModelRemovesFilesAndClearsPersistedSelection() async throws {
        let modelId = "openai_whisper-tiny"
        let host = try makeHost(defaults: ["selectedModel": modelId])
        defer { TestSupport.remove(host.pluginDataDirectory) }

        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        host.setUserDefault(modelId, forKey: "loadedModel")

        let modelDirectory = try makeUsableWhisperModelDirectory(host: host, modelId: modelId)

        XCTAssertEqual(plugin.downloadedModels.map(\.id), [modelId])

        try await plugin.deleteDownloadedModel(modelId)

        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDirectory.path))
        XCTAssertNil(plugin.selectedModelId)
        XCTAssertNil(host.userDefault(forKey: "selectedModel"))
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertGreaterThanOrEqual(host.capabilitiesChangedCount, 1)
    }

    func testFailedPassiveRestorePreservesPersistedModelWithoutReportingAnError() async throws {
        let modelId = "openai_whisper-tiny"
        let host = try makeHost(defaults: ["loadedModel": modelId],
                                shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let directory = try makeUsableWhisperModelDirectory(host: host, modelId: modelId)
        // The files pass the presence check but contain invalid Core ML data.
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        host.shouldRestoreLoadedModelsPassively = true

        await plugin.restoreLoadedModel(allowDownloads: false, passively: true)

        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, modelId)
        XCTAssertEqual(plugin.settingsModelState, .notLoaded)
        XCTAssertNil(plugin.loadingModelIdForTesting)
        XCTAssertEqual(host.capabilitiesChangedCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
    }

    func testRefusedDownloadReportsReasonBeforeStartingTheDownload() async throws {
        let modelId = "openai_whisper-tiny"
        let reason = "Your organization does not allow model downloads."
        let host = try makeHost(defaults: ["loadedModel": modelId],
                                shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        host.modelDownloadRefusal = reason
        // Starting a download clears this cache of an interrupted one first.
        let staleDownloadCache = host.pluginDataDirectory
            .appendingPathComponent("models/models/argmaxinc/whisperkit-coreml/.cache/huggingface/download")
            .appendingPathComponent(modelId, isDirectory: true)
        try FileManager.default.createDirectory(at: staleDownloadCache, withIntermediateDirectories: true)
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        await plugin.restoreLoadedModel(allowDownloads: true)

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.settingsModelState, .error(reason))
        XCTAssertEqual(plugin.currentSettingsActivity?.message, reason)
        XCTAssertEqual(plugin.currentSettingsActivity?.isError, true)
        XCTAssertNil(plugin.loadingModelIdForTesting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staleDownloadCache.path))
        XCTAssertTrue(plugin.downloadedModels.isEmpty)
    }

    func testRefusedDownloadReportsReasonForDownloadedModelWithoutTokenizer() async throws {
        let modelId = "openai_whisper-tiny"
        let reason = "Your organization does not allow model downloads."
        let host = try makeHost(defaults: ["loadedModel": modelId],
                                shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        host.modelDownloadRefusal = reason
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: modelId)
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        // WhisperKit would fetch the tokenizer while loading, so the load stops before it starts.
        await plugin.restoreLoadedModel(allowDownloads: true)

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.settingsModelState, .error(reason))
        XCTAssertNil(plugin.loadingModelIdForTesting)
    }

    func testRefusedDownloadStillLoadsDownloadedModelWithLocalTokenizer() async throws {
        let modelId = "openai_whisper-large-v3_turbo"
        let reason = "Your organization does not allow model downloads."
        let host = try makeHost(defaults: ["loadedModel": modelId],
                                shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        host.modelDownloadRefusal = reason
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: modelId)
        try makeLocalLargeV3Tokenizer(host: host)
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        await plugin.restoreLoadedModel(allowDownloads: true)

        // The placeholder files reach Core ML, which rejects them; the refusal never applies.
        guard case .error(let message) = plugin.settingsModelState else {
            return XCTFail("Expected Core ML to reject the placeholder model: \(plugin.settingsModelState)")
        }
        XCTAssertNotEqual(message, reason)
    }

    func testModelIsLoadedOnceAndReadyForTheFirstTranscription() async throws {
        let modelId = "openai_whisper-large-v3_turbo"
        let host = try makeHost(defaults: ["loadedModel": modelId],
                                shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        // Keeps the test offline: the files are loaded as they are.
        host.modelDownloadRefusal = "Your organization does not allow model downloads."
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: modelId)
        try makeLocalLargeV3Tokenizer(host: host)
        let plugin = WhisperKitPlugin()
        var kit: LoadRecordingWhisperKit?
        plugin.makeWhisperKit = { config in
            let made = try await LoadRecordingWhisperKit(config)
            kit = made
            return made
        }
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        await plugin.restoreLoadedModel(allowDownloads: true)

        XCTAssertEqual(plugin.settingsModelState, .ready(modelId))
        // After a prewarm, WhisperKit would load the models again for the first transcription.
        XCTAssertEqual(kit?.recordedPrewarmModes, [false])
    }

    /// Where WhisperKit caches the tokenizer of every large-v3 variant on the first load.
    private func makeLocalLargeV3Tokenizer(host: MockHostServices) throws {
        let directory = host.pluginDataDirectory
            .appendingPathComponent("models/models/openai/whisper-large-v3", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: directory.appendingPathComponent("tokenizer.json"))
    }

    private func makeUsableWhisperModelDirectory(
        host: MockHostServices,
        modelId: String
    ) throws -> URL {
        let modelDirectory = host.pluginDataDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("argmaxinc", isDirectory: true)
            .appendingPathComponent("whisperkit-coreml", isDirectory: true)
            .appendingPathComponent(modelId, isDirectory: true)
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)

        try Data("{}".utf8).write(to: modelDirectory.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: modelDirectory.appendingPathComponent("generation_config.json"))

        for component in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            let componentDirectory = modelDirectory.appendingPathComponent("\(component).mlmodelc", isDirectory: true)
            try FileManager.default.createDirectory(
                at: componentDirectory.appendingPathComponent("analytics", isDirectory: true),
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: componentDirectory.appendingPathComponent("weights", isDirectory: true),
                withIntermediateDirectories: true
            )

            for file in ["metadata.json", "model.mil", "coremldata.bin"] {
                try Data("x".utf8).write(to: componentDirectory.appendingPathComponent(file))
            }
            try Data("x".utf8).write(to: componentDirectory.appendingPathComponent("analytics/coremldata.bin"))
            try Data("x".utf8).write(to: componentDirectory.appendingPathComponent("weights/weight.bin"))

            if component == "AudioEncoder" || component == "TextDecoder" {
                try Data("x".utf8).write(to: componentDirectory.appendingPathComponent("model.mlmodel"))
            }
        }

        return modelDirectory
    }
}

// MARK: - Transient model selection

/// A transient selection is how TypeWhisper applies a model that managed settings enforce:
/// the model is used without being saved, and ending it returns to the user's selection.
extension WhisperKitPluginLifecycleTests {
    private var tiny: String { "openai_whisper-tiny" }
    private var turbo: String { "openai_whisper-large-v3_turbo" }

    private func savedState(_ host: MockHostServices) -> [String?] {
        ["selectedModel", "loadedModel"].map { host.userDefault(forKey: $0) as? String }
    }

    func testTransientModelIsUsedWithoutBeingSavedAndEndsAtTheUsersModel() throws {
        let host = try makeHost(
            defaults: ["selectedModel": tiny, "loadedModel": tiny],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        plugin.setModelStateForTesting(.ready(tiny), loadedModelId: tiny)

        plugin.beginTransientModelSelection(turbo)

        XCTAssertEqual(plugin.selectedModelId, turbo)
        XCTAssertEqual(plugin.transientModelId, turbo)
        XCTAssertEqual(plugin.settingsModelState, .notLoaded, "The user's model is unloaded so it is not used")
        #if DEBUG
        XCTAssertEqual(plugin.restoreTargetModelIdForTesting(), turbo, "First use restores the transient model")
        #endif
        XCTAssertEqual(savedState(host), [tiny, tiny], "Nothing about the transient model is saved")

        plugin.endTransientModelSelection()

        XCTAssertNil(plugin.transientModelId)
        XCTAssertEqual(plugin.selectedModelId, tiny)
        #if DEBUG
        XCTAssertEqual(plugin.restoreTargetModelIdForTesting(), tiny)
        #endif
        XCTAssertEqual(savedState(host), [tiny, tiny])
    }

    func testEndingTheTransientSelectionReturnsToNoSelection() throws {
        let host = try makeHost(shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        plugin.beginTransientModelSelection(turbo)
        plugin.setModelStateForTesting(.ready(turbo), loadedModelId: turbo)
        plugin.endTransientModelSelection()

        XCTAssertNil(plugin.selectedModelId)
        XCTAssertEqual(plugin.settingsModelState, .notLoaded, "The transient model does not stay loaded")
        XCTAssertEqual(savedState(host), [nil, nil])
    }

    func testChoicesDuringTheTransientSelectionAreSavedForLater() async throws {
        let host = try makeHost(shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        _ = try makeUsableWhisperModelDirectory(host: host, modelId: tiny)
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        plugin.beginTransientModelSelection(turbo)

        plugin.selectModel(tiny)
        plugin.triggerRestoreModel(forModel: tiny as NSString)

        XCTAssertEqual(plugin.selectedModelId, turbo)
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, tiny)
        #if DEBUG
        XCTAssertNil(
            plugin.restoreTargetModelIdForTesting(preferredModelId: tiny),
            "Another model is not loaded while the transient one is in use"
        )
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(plugin.restoreLoadedModelInvocationCountForTesting, 0)
        #endif

        plugin.endTransientModelSelection()
        XCTAssertEqual(plugin.selectedModelId, tiny)
    }

    func testBeginningAbortsALoadOfAnotherModel() throws {
        let host = try makeHost(defaults: ["selectedModel": tiny], shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        #if DEBUG
        plugin.setLoadingModelForTesting(tiny)
        let generation = plugin.modelLoadGenerationForTesting

        plugin.beginTransientModelSelection(turbo)

        XCTAssertGreaterThan(plugin.modelLoadGenerationForTesting, generation, "The load of the user's model is invalidated")
        XCTAssertNil(plugin.loadingModelIdForTesting)
        #endif
        XCTAssertEqual(plugin.selectedModelId, turbo)
    }

    func testPassiveRestoreOfTheTransientModelNeverDownloads() async throws {
        let host = try makeHost(defaults: ["loadedModel": tiny], shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        host.shouldRestoreLoadedModelsPassively = true

        // The transient model is not downloaded, so the passive restore it requests finds nothing.
        plugin.beginTransientModelSelection(turbo)

        #if DEBUG
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while plugin.restoreLoadedModelInvocationCountForTesting == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(plugin.restoreLoadedModelInvocationCountForTesting, 1)
        XCTAssertNil(plugin.loadingModelIdForTesting)
        #endif
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.settingsModelState, .notLoaded)
    }

    func testUnloadDuringTheTransientSelectionKeepsTheUsersModelToRestore() throws {
        let host = try makeHost(
            defaults: ["selectedModel": tiny, "loadedModel": tiny],
            shouldRestoreLoadedModelsPassively: false
        )
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        plugin.beginTransientModelSelection(turbo)
        plugin.setModelStateForTesting(.ready(turbo), loadedModelId: turbo)

        plugin.unloadModel(clearPersistence: true)

        XCTAssertEqual(savedState(host), [tiny, tiny])
    }

    func testDeactivationDropsTheTransientSelection() throws {
        let host = try makeHost(defaults: ["selectedModel": tiny], shouldRestoreLoadedModelsPassively: false)
        defer { TestSupport.remove(host.pluginDataDirectory) }
        let plugin = WhisperKitPlugin()
        plugin.activate(host: host)
        plugin.beginTransientModelSelection(turbo)

        plugin.deactivate()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        XCTAssertNil(plugin.transientModelId)
        XCTAssertEqual(plugin.selectedModelId, tiny)
    }
}
