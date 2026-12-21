import Foundation
import os
import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

@MainActor
final class ModelManagerLiveSessionModelOverrideTests: XCTestCase {
    override func tearDown() {
        PluginManager.shared = nil
        super.tearDown()
    }

    func testLiveSessionKeepsManualModelOverrideUntilFinish() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin()
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)

        let sessionHandle = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: "beta",
            onProgress: { _ in true }
        )
        let handle = try XCTUnwrap(sessionHandle)

        XCTAssertEqual(plugin.selectedModelId, "beta")

        let result = try await modelManager.finishLiveTranscriptionSession(
            handle,
            bufferedDuration: 1.0
        )

        XCTAssertEqual(result.text, "live with beta")
        XCTAssertEqual(plugin.selectedModelId, "alpha")
    }

    func testLiveSessionKeepsManualModelOverrideUntilCancel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin()
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)

        let sessionHandle = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: "beta",
            onProgress: { _ in true }
        )
        let handle = try XCTUnwrap(sessionHandle)

        XCTAssertEqual(plugin.selectedModelId, "beta")

        await modelManager.cancelLiveTranscriptionSession(handle)

        XCTAssertEqual(plugin.selectedModelId, "alpha")
    }

    func testLiveSessionWaitsForNormalizedModelOverride() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin(modelAliases: ["legacy-beta": "beta"])
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 1,
            busyAttempts: 0,
            pollInterval: .seconds(1)
        )

        let clock = ContinuousClock()
        let start = clock.now
        let sessionHandle = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: "legacy-beta",
            onProgress: { _ in true }
        )
        let elapsed = start.duration(to: clock.now)
        let handle = try XCTUnwrap(sessionHandle)

        XCTAssertLessThan(elapsed, .milliseconds(500))
        XCTAssertEqual(plugin.selectedModelId, "beta")

        await modelManager.cancelLiveTranscriptionSession(handle)
        XCTAssertEqual(plugin.selectedModelId, "alpha")
    }

    func testOverrideWithAReplacedModelUsesItsReplacementWhenThatIsAlreadySelected() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin(modelAliases: ["legacy-beta": "beta"])
        plugin.selectModel("beta")
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 1,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )

        // A workflow saved with a model the plugin has since replaced, while the
        // replacement is already the selected model.
        let sessionHandle = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: "legacy-beta",
            onProgress: { _ in true }
        )
        let handle = try XCTUnwrap(sessionHandle)

        XCTAssertEqual(plugin.selectedModelId, "beta")
        await modelManager.cancelLiveTranscriptionSession(handle)
        XCTAssertEqual(plugin.selectedModelId, "beta")
    }

    func testLiveSessionNormalizesLanguageForOverrideModel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin()
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)

        let overrideSession = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .exact("ar"),
            task: .transcribe,
            cloudModelOverride: "beta",
            onProgress: { _ in true }
        )
        XCTAssertEqual(plugin.receivedLanguage, "ar")
        let overrideHandle = try XCTUnwrap(overrideSession)
        await modelManager.cancelLiveTranscriptionSession(overrideHandle)
        XCTAssertEqual(plugin.selectedModelId, "alpha")

        let defaultSession = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .exact("ar"),
            task: .transcribe,
            onProgress: { _ in true }
        )
        XCTAssertNil(plugin.receivedLanguage)
        let defaultHandle = try XCTUnwrap(defaultSession)
        await modelManager.cancelLiveTranscriptionSession(defaultHandle)
    }

    func testTranslationPassesTheRequestedTargetAsLanguage() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = TranslationTargetModelManagerPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)

        let result = try await TranscriptionTranslationTarget.$requested.withValue("it") {
            try await modelManager.transcribe(
                audioSamples: [Float](repeating: 0, count: 16_000),
                languageSelection: .exact("de"),
                task: .translate
            )
        }
        // Without a requested target the engine translates to English, as the task picker says.
        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .exact("de"),
            task: .translate
        )

        XCTAssertEqual(plugin.receivedLanguages, ["it", "en"])
        XCTAssertEqual(result.detectedLanguage, "it")
    }

    func testBatchTranscriptionNormalizesLanguageForOverrideModel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = ModelScopedLanguageModelManagerPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)

        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .exact("ar"),
            task: .transcribe,
            cloudModelOverride: "beta"
        )
        XCTAssertEqual(plugin.receivedLanguages, ["ar"])
        XCTAssertEqual(plugin.selectedModelId, "alpha")

        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .exact("ar"),
            task: .transcribe
        )
        XCTAssertEqual(plugin.receivedLanguages, ["ar", nil])
    }

    func testLiveSessionForwardsDictionaryTermHints() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin()
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)
        let hints = [PluginDictionaryTermHint(text: "Caivex", ctcMinSimilarity: 0.65)]

        let sessionHandle = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .exact("en"),
            task: .transcribe,
            dictionaryTermHints: hints,
            onProgress: { _ in true }
        )

        XCTAssertNotNil(sessionHandle)
        XCTAssertEqual(plugin.receivedDictionaryHints, hints)
    }

    func testLiveSessionGetsTheTurnEndHandlerOnlyWhileItIsCreated() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin()
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)
        let turnEnds = OSAllocatedUnfairLock(initialState: 0)

        let sessionHandle = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .exact("en"),
            task: .transcribe,
            turnEndHandler: { turnEnds.withLock { $0 += 1 } },
            onProgress: { _ in true }
        )

        XCTAssertNotNil(sessionHandle)
        // The plugin reached the handler through the Objective-C selector, and calls reach the host.
        let handler = try XCTUnwrap(plugin.turnEndHandlerDuringCreation)
        handler()
        XCTAssertEqual(turnEnds.withLock { $0 }, 1)
        XCTAssertNil(plugin.turnEndHandler, "the host removes the handler after creating the session")

        _ = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .exact("en"),
            task: .transcribe,
            onProgress: { _ in true }
        )
        XCTAssertNil(plugin.turnEndHandlerDuringCreation, "sessions without silence stop get no handler")
    }

    func testOnlyDictationsLetTheEngineReadTheTextField() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin()
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)

        _ = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .exact("en"),
            task: .transcribe,
            allowsDictationContext: true,
            onProgress: { _ in true }
        )
        XCTAssertTrue(plugin.dictationContextAllowedDuringCreation)
        XCTAssertFalse(plugin.dictationContextAllowed, "the host withdraws it after creating the session")

        _ = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .exact("en"),
            task: .transcribe,
            onProgress: { _ in true }
        )
        XCTAssertFalse(plugin.dictationContextAllowedDuringCreation, "Recorder and subtitle sessions never get it")

        // The text field is text too, so a cloud text restriction keeps it from the engine.
        PluginManager.shared.applyProviderPolicy(ManagedProviderPolicy(allowsCloudTextProcessing: false))
        _ = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .exact("en"),
            task: .transcribe,
            allowsDictationContext: true,
            onProgress: { _ in true }
        )
        XCTAssertFalse(plugin.dictationContextAllowedDuringCreation)
    }

    func testLiveSessionWithASavedLanguageTheEngineDoesNotOfferFails() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let engine = EnglishOnlyLivePlugin()
        let modelManager = installBatchPlugin(engine, appSupportDirectory: appSupportDirectory)

        // German must not reach an English-only engine as no language, which it would answer in English.
        do {
            _ = try await modelManager.createLiveTranscriptionSession(
                languageSelection: .exact("de"),
                task: .transcribe,
                onProgress: { _ in true }
            )
            XCTFail("A saved language the engine does not offer must fail")
        } catch TranscriptionEngineError.languageNotOffered(_, let languages, let engineLanguages) {
            XCTAssertEqual(languages, ["de"])
            XCTAssertEqual(engineLanguages, ["en"])
        }
        XCTAssertEqual(engine.openedSessions, 0)

        _ = try await modelManager.createLiveTranscriptionSession(languageSelection: .auto, task: .transcribe, onProgress: { _ in true })
        XCTAssertEqual(engine.openedSessions, 1)
    }

    func testTurnEndReportsFollowTheModelTheDictationUses() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LiveModelOverrideTranscriptionPlugin()
        let modelManager = installLivePlugin(plugin, appSupportDirectory: appSupportDirectory)

        // The mock reports turn ends with "beta" only.
        XCTAssertFalse(modelManager.reportsLiveTranscriptionTurnEnds())
        XCTAssertTrue(modelManager.reportsLiveTranscriptionTurnEnds(cloudModelOverride: "beta"))
    }

    func testBatchTranscriptionForwardsSourceProgressFromOptionalProtocol() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = SourceProgressModelManagerPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)
        let recorder = ModelManagerSourceProgressRecorder()

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .auto,
            task: .transcribe,
            onProgress: { text in
                XCTAssertEqual(text, "source partial")
                return true
            },
            onSourceProgress: { progress in
                recorder.record(progress)
                return true
            }
        )

        let progress = try XCTUnwrap(recorder.recordedProgress)
        XCTAssertEqual(result.text, "source done")
        XCTAssertTrue(plugin.usedSourceProgressTranscribe)
        XCTAssertFalse(plugin.usedLegacyTranscribe)
        XCTAssertEqual(progress.processedDuration, 1.5)
        XCTAssertEqual(progress.totalDuration, 4)
        XCTAssertEqual(progress.previewText, "source partial")
        XCTAssertEqual(progress.fractionCompleted, 0.375)
    }

    func testBatchTranscriptionForwardsDictionaryHintsAndSourceProgressWhenCombinedProtocolIsAvailable() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = SourceProgressModelManagerPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)
        let recorder = ModelManagerSourceProgressRecorder()
        let hints = [
            PluginDictionaryTermHint(text: "Caivex", ctcMinSimilarity: 0.65),
            PluginDictionaryTermHint(text: "Reson8"),
        ]

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .exact("en"),
            task: .transcribe,
            prompt: "Prompt Terms",
            dictionaryTermHints: hints,
            onProgress: { text in
                XCTAssertEqual(text, "combined partial")
                return true
            },
            onSourceProgress: { progress in
                recorder.record(progress)
                return true
            }
        )

        let progress = try XCTUnwrap(recorder.recordedProgress)
        XCTAssertEqual(result.text, "combined done")
        XCTAssertTrue(plugin.usedCombinedSourceProgressTranscribe)
        XCTAssertFalse(plugin.usedSourceProgressTranscribe)
        XCTAssertEqual(plugin.receivedDictionaryHints, hints)
        XCTAssertEqual(progress.processedDuration, 2)
        XCTAssertEqual(progress.totalDuration, 4)
        XCTAssertEqual(progress.previewText, "combined partial")
    }

    func testBatchTranscriptionForwardsLanguageAndDictionaryHintsWhenCombinedProtocolIsAvailable() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = SourceProgressModelManagerPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)
        let recorder = ModelManagerSourceProgressRecorder()
        let hints = [
            PluginDictionaryTermHint(text: "Caivex", ctcMinSimilarity: 0.65),
            PluginDictionaryTermHint(text: "Reson8"),
        ]

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe,
            prompt: "Prompt Terms",
            dictionaryTermHints: hints,
            onProgress: { text in
                XCTAssertEqual(text, "combined hint partial")
                return true
            },
            onSourceProgress: { progress in
                recorder.record(progress)
                return true
            }
        )

        let progress = try XCTUnwrap(recorder.recordedProgress)
        XCTAssertEqual(result.text, "combined hint done")
        XCTAssertEqual(result.detectedLanguage, "de")
        XCTAssertTrue(plugin.usedCombinedLanguageDictionarySourceProgressTranscribe)
        XCTAssertFalse(plugin.usedLanguageHintStreamingTranscribe)
        XCTAssertFalse(plugin.usedSourceProgressTranscribe)
        XCTAssertEqual(plugin.receivedLanguageHints, ["de", "en"])
        XCTAssertEqual(plugin.receivedDictionaryHints, hints)
        XCTAssertEqual(progress.processedDuration, 2.5)
        XCTAssertEqual(progress.totalDuration, 4)
        XCTAssertEqual(progress.previewText, "combined hint partial")
    }

    func testBatchTranscriptionPreservesStructuredSegmentsForDictionaryHints() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = StructuredDictionaryHintModelManagerPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)
        let hints = [PluginDictionaryTermHint(text: "Caivex", ctcMinSimilarity: 0.65)]

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .exact("en"),
            task: .transcribe,
            dictionaryTermHints: hints
        )

        let segment = try XCTUnwrap(result.segments.first)
        XCTAssertEqual(result.text, "Speaker A: Caivex")
        XCTAssertEqual(segment.text, "Caivex")
        XCTAssertEqual(segment.start, 0.25)
        XCTAssertEqual(segment.end, 1.5)
        XCTAssertEqual(segment.speakerLabel, "Speaker A")
        XCTAssertEqual(segment.speakerConfidence, 0.91)
        XCTAssertEqual(plugin.receivedDictionaryHints, hints)
        XCTAssertTrue(plugin.usedStructuredDictionaryHintTranscribe)
    }

    func testBatchTranscriptionPreservesLanguageHintsForSourceProgressPluginWithoutSourceHintSupport() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = SourceProgressWithoutLanguageSourceHintModelManagerPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe,
            onProgress: { text in
                XCTAssertEqual(text, "legacy partial")
                return true
            },
            onSourceProgress: { _ in
                XCTFail("Source-progress path should not be used when language hints would be dropped")
                return true
            }
        )

        XCTAssertEqual(result.text, "hint source done")
        XCTAssertEqual(result.detectedLanguage, "de")
        XCTAssertEqual(plugin.receivedLanguageHints, ["de", "en"])
        XCTAssertTrue(plugin.usedLanguageHintStreamingTranscribe)
        XCTAssertFalse(plugin.usedSourceProgressTranscribe)
    }

    func testBatchTranscriptionKeepsLegacyProgressPathWithoutOptionalProtocol() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = LegacyModelManagerTranscriptionPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)

        let result = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .auto,
            task: .transcribe,
            onProgress: { text in
                XCTAssertEqual(text, "legacy partial")
                return true
            },
            onSourceProgress: { _ in
                XCTFail("Legacy plugins should not receive source-progress callbacks")
                return true
            }
        )

        XCTAssertEqual(result.text, "legacy done")
        XCTAssertTrue(plugin.usedStreamingTranscribe)
        XCTAssertFalse(plugin.usedBatchTranscribe)
    }

    func testExplicitLoadOfConfiguredModelSupersedesImportButKeepsIdleFastPath() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ConfiguredImportingModelManagerPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)
        try await modelManager.loadModel(plugin.providerId, modelId: "alpha")
        XCTAssertEqual(plugin.explicitRequests, ["alpha"])
        XCTAssertNil(plugin.currentSettingsActivity)
        // Once idle, requesting the same configured model should remain a no-op.
        try await modelManager.loadModel(plugin.providerId, modelId: "alpha")
        XCTAssertEqual(plugin.explicitRequests, ["alpha"])
    }

    func testModelWithoutLiveSessionsGetsNoLiveSessionFromAnEngineWhoseOtherModelStreams() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = ModelDependentLiveTranscriptionPlugin()
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)

        XCTAssertFalse(modelManager.supportsLiveTranscriptionSession())
        XCTAssertTrue(modelManager.supportsLiveTranscriptionSession(cloudModelOverride: "streaming"))

        let batchHandle = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .auto,
            task: .transcribe,
            onProgress: { _ in true }
        )
        XCTAssertNil(batchHandle, "The batch model previews in batches")
        XCTAssertEqual(plugin.openedSessions, 0)

        let streamingHandle = try await modelManager.createLiveTranscriptionSession(
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: "streaming",
            onProgress: { _ in true }
        )
        let handle = try XCTUnwrap(streamingHandle)
        XCTAssertEqual(plugin.selectedModelId, "streaming")
        let result = try await modelManager.finishLiveTranscriptionSession(handle, bufferedDuration: 1.0)

        XCTAssertEqual(result.text, "live with streaming")
        XCTAssertEqual(plugin.openedSessions, 1)
        XCTAssertEqual(plugin.selectedModelId, "batch")
    }

    func testPreviewPolicyOfAModelWithoutLiveSessionsIsReadWithoutSwitchingModels() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let plugin = ModelDependentLiveTranscriptionPlugin()
        plugin.allowsTranscriptPreviewFallback = false
        let modelManager = installBatchPlugin(plugin, appSupportDirectory: appSupportDirectory)
        plugin.selectModel("streaming")
        plugin.selections.removeAll()

        XCTAssertFalse(modelManager.allowsTranscriptPreviewFallback(cloudModelOverride: "batch"))
        XCTAssertEqual(plugin.selections, [], "Switching models can reload a local engine")
        XCTAssertTrue(DictationViewModel.engineSupportsPreview(plugin), "The streaming model streams its preview")
        plugin.selectModel("batch")
        XCTAssertFalse(DictationViewModel.engineSupportsPreview(plugin), "The batch model follows the preview policy")
    }

    func testLanguageDetectionPicksTheSpokenLanguageForEnginesWithoutLanguageHints() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let engine = SingleLanguageModelManagerPlugin()
        let modelManager = installBatchPlugin(engine, appSupportDirectory: appSupportDirectory)

        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe
        )
        XCTAssertEqual(engine.receivedLanguages, ["de"], "Without a detector the first selected language wins")

        let detector = FixedLanguageDetectionPlugin(answer: "en")
        PluginManager.shared.loadedPlugins.append(
            LoadedPlugin(
                manifest: PluginManifest(
                    id: FixedLanguageDetectionPlugin.pluginId,
                    name: FixedLanguageDetectionPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "FixedLanguageDetectionPlugin"
                ),
                instance: detector,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        )

        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe
        )
        detector.margin = 0.1
        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .hints(["de", "en"]),
            task: .transcribe
        )
        XCTAssertEqual(engine.receivedLanguages, ["de", "en", "de"], "An unclear answer keeps the first selected language")
        XCTAssertEqual(detector.receivedCandidates, [["de", "en"], ["de", "en"]])
    }

    func testLanguageDetectionPicksALanguageOnlyWhenClearForEnginesWithoutAutomaticDetection() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let engine = HostDetectedLanguageModelManagerPlugin()
        let modelManager = installBatchPlugin(engine, appSupportDirectory: appSupportDirectory)
        modelManager.preferredLanguages = { ["fr-FR"] }
        let detector = FixedLanguageDetectionPlugin(answer: "de-DE")
        PluginManager.shared.loadedPlugins.append(
            LoadedPlugin(
                manifest: PluginManifest(
                    id: FixedLanguageDetectionPlugin.pluginId,
                    name: FixedLanguageDetectionPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "FixedLanguageDetectionPlugin"
                ),
                instance: detector,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        )

        for (answer, margin) in [("de-DE", 0.8), ("de-DE", 0.1), ("fr", 0.9)] {
            detector.answer = answer
            detector.margin = margin
            _ = try await modelManager.transcribe(
                audioSamples: [Float](repeating: 0, count: 16_000),
                languageSelection: .auto,
                task: .transcribe
            )
        }

        XCTAssertEqual(
            engine.receivedLanguages, ["de-DE", nil, nil],
            "Unclear answers and languages the engine lacks keep the engine's own behavior when it lacks the user's macOS languages too"
        )
        let candidates = try XCTUnwrap(detector.receivedCandidates.first)
        XCTAssertEqual(Array(candidates.prefix(2)), ["en-US", "de-DE"], "Engine spellings come first")
        XCTAssertTrue(candidates.contains("fr"), "Other languages compete, so French speech is not forced onto German")
    }

    func testUnclearDetectionFallsBackToThePreferredMacOSLanguageUnlessTheEngineHasItsOwnDefault() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let engine = HostDetectedLanguageModelManagerPlugin()
        let modelManager = installBatchPlugin(engine, appSupportDirectory: appSupportDirectory)
        modelManager.preferredLanguages = { ["fr-CA", "de-AT", "en-US"] }
        let detector = FixedLanguageDetectionPlugin(answer: "en-US")
        detector.margin = 0.1
        PluginManager.shared.loadedPlugins.append(
            LoadedPlugin(
                manifest: PluginManifest(
                    id: FixedLanguageDetectionPlugin.pluginId,
                    name: FixedLanguageDetectionPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "FixedLanguageDetectionPlugin"
                ),
                instance: detector,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        )

        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .auto,
            task: .transcribe
        )

        let engineEntry = PluginManager.shared.loadedPlugins[0]
        PluginManager.shared.loadedPlugins[0] = LoadedPlugin(
            manifest: PluginManifest(
                id: engineEntry.manifest.id,
                name: engineEntry.manifest.name,
                version: engineEntry.manifest.version,
                principalClass: engineEntry.manifest.principalClass,
                capabilities: [PluginCapability.defaultSpokenLanguage.rawValue]
            ),
            instance: engine,
            bundle: engineEntry.bundle,
            sourceURL: engineEntry.sourceURL,
            isEnabled: true
        )
        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .auto,
            task: .transcribe
        )

        XCTAssertEqual(
            engine.receivedLanguages, ["de-DE", nil],
            "French is unsupported, so the engine gets its spelling of German; an engine with its own default keeps it"
        )
    }

    func testSavedLanguageTheEngineDoesNotOfferFailsInsteadOfBecomingAMacOSLanguage() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let engine = HostDetectedLanguageModelManagerPlugin()
        let modelManager = installBatchPlugin(engine, appSupportDirectory: appSupportDirectory)
        modelManager.preferredLanguages = { ["en-US"] }

        // Russian was saved while the engine offered it; it must not reach the engine as English (#2012).
        for selection in [LanguageSelection.exact("ru"), .hints(["ru", "uk"])] {
            do {
                _ = try await modelManager.transcribe(
                    audioSamples: [Float](repeating: 0, count: 16_000),
                    languageSelection: selection,
                    task: .transcribe
                )
                XCTFail("\(selection) must fail")
            } catch TranscriptionEngineError.languageNotOffered(let engineName, let languages, let engineLanguages) {
                XCTAssertEqual(engineName, HostDetectedLanguageModelManagerPlugin.pluginName)
                XCTAssertEqual(languages, selection.selectedCodes)
                XCTAssertEqual(engineLanguages, ["en-US", "de-DE"])
            }
        }
        XCTAssertEqual(engine.receivedLanguages, [], "No other language is sent")

        // Another spelling of an offered language, an override model that offers it, and
        // automatic detection keep working.
        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .exact("de"),
            task: .transcribe
        )
        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .exact("el"),
            task: .transcribe,
            cloudModelOverride: "greek"
        )
        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .auto,
            task: .transcribe
        )
        XCTAssertEqual(
            engine.receivedLanguages, ["de-DE", "el", "en-US"],
            "A saved de is sent as the engine's de-DE; automatic detection keeps the macOS language fallback"
        )
        let message = TranscriptionEngineError.languageNotOffered(
            engineName: "Cohere Transcribe", languages: ["ru"], engineLanguages: ["en", "de"]
        ).localizedDescription
        XCTAssertTrue(message.contains("Cohere Transcribe"))
        for code in ["ru", "en", "de"] {
            XCTAssertTrue(message.contains(localizedAppLanguageName(for: code)), code)
        }
    }

    func testPreferredMacOSLanguageFallbackUsesTheLanguagesOfTheOverrideModel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let engine = HostDetectedLanguageModelManagerPlugin()
        let modelManager = installBatchPlugin(engine, appSupportDirectory: appSupportDirectory)
        modelManager.preferredLanguages = { ["el-GR", "de-DE"] }

        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: "greek"
        )

        XCTAssertEqual(engine.receivedLanguages, ["el"], "Greek is only a language of the override model")
        XCTAssertEqual(engine.selectedModelId, "default")
    }

    func testOverrideToAModelThatNeedsALanguageGetsOneWhenTheSelectedModelDetectsItself() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let engine = SelfDetectingModelManagerPlugin()
        let modelManager = installBatchPlugin(engine, appSupportDirectory: appSupportDirectory)
        modelManager.preferredLanguages = { ["de-DE"] }

        _ = try await modelManager.transcribe(
            audioSamples: [Float](repeating: 0, count: 16_000),
            languageSelection: .auto,
            task: .transcribe,
            cloudModelOverride: SelfDetectingModelManagerPlugin.needsLanguageModelId
        )

        XCTAssertEqual(
            engine.receivedLanguages,
            ["de"],
            "The override model needs a language, although the selected model detects it itself"
        )
        XCTAssertEqual(engine.selectedModelId, SelfDetectingModelManagerPlugin.selfDetectingModelId)
    }

    // MARK: - Model switches on local engines (#2144)

    /// The Recorder transcribes with its own model through an override. A dictation that
    /// arrived during a Recorder part ran on the Recorder's model, or failed with no model
    /// loaded once the Recorder switched back and the engine unloaded its model.
    func testTranscriptionWaitsWhileAnotherOneSwitchesTheLocalEngineToItsModel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin()
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 200,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)

        let recorder = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "recorder-model",
                onProgress: { _ in true },
                onSourceProgress: { _ in true }
            )
        }
        try await waitUntil("the Recorder part runs") { plugin.startedModels.count == 1 }
        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(plugin.startedModels, ["recorder-model"], "The dictation waits for the switch back")

        plugin.finishNext()
        _ = try await recorder.value
        try await waitUntil("the dictation runs") { plugin.startedModels.count == 2 }
        plugin.finishNext()
        _ = try await dictation.value

        XCTAssertEqual(plugin.startedModels, ["recorder-model", "user-model"])
        XCTAssertEqual(plugin.selectedModelId, "user-model")
    }

    /// Engines such as WhisperKit transcribe in parallel; keeping the model must not queue them.
    func testTranscriptionsThatKeepTheModelShareTheLocalEngine() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin()
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        let samples = [Float](repeating: 0.1, count: 16_000)

        let first = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        // An override of the model in use is no switch.
        let second = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "user-model"
            )
        }
        defer {
            first.cancel()
            second.cancel()
        }
        try await waitUntil("both transcriptions run") { plugin.startedModels.count == 2 }
        plugin.finishAll()
        _ = try await first.value
        _ = try await second.value
        XCTAssertEqual(plugin.startedModels, ["user-model", "user-model"])
    }

    /// A dictation that reaches its deadline while it waits for a switch stops waiting at once.
    func testTranscriptionCancelledWhileWaitingForASwitchStopsAtOnce() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin()
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 200,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)

        let recorder = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "recorder-model"
            )
        }
        try await waitUntil("the Recorder part runs") { plugin.startedModels.count == 1 }
        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        try await Task.sleep(for: .milliseconds(100))
        dictation.cancel()
        do {
            _ = try await dictation.value
            XCTFail("The cancelled dictation should not transcribe")
        } catch is CancellationError {}
        XCTAssertEqual(plugin.startedModels, ["recorder-model"])

        plugin.finishNext()
        _ = try await recorder.value
        // The engine is free again.
        let next = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        try await waitUntil("the next dictation runs") { plugin.startedModels.count == 2 }
        plugin.finishNext()
        _ = try await next.value
        XCTAssertEqual(plugin.startedModels, ["recorder-model", "user-model"])
    }

    /// Apple Speech keeps reporting the Recorder's model after the switch back until the
    /// dictation's model has loaded; a dictation let in before would run on the Recorder's model.
    func testTranscriptionWaitsUntilTheEngineReportsItsModelAgainAfterASwitch() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin(keepsModelWhileLoading: true)
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 200,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)

        let recorder = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "recorder-model"
            )
        }
        try await waitUntil("the Recorder part runs") { plugin.startedModels.count == 1 }
        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        defer { dictation.cancel() }
        try await Task.sleep(for: .milliseconds(100))

        plugin.finishNext()
        _ = try await recorder.value
        try await waitUntil("the dictation runs") { plugin.startedModels.count == 2 }
        plugin.finishNext()
        _ = try await dictation.value

        XCTAssertEqual(plugin.startedModels, ["recorder-model", "user-model"])
    }

    /// When the dictation's model doesn't come back after the switch, the dictation must not run
    /// on the Recorder's model: asking for its model again makes the engine unload the Recorder's.
    func testTranscriptionNeverRunsOnTheSwitchedModelWhenThePreviousOneFailsToLoad() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin(keepsModelWhileLoading: true, failsToLoad: ["user-model"])
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 50,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)

        let recorder = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "recorder-model"
            )
        }
        try await waitUntil("the Recorder part runs") { plugin.startedModels.count == 1 }
        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        defer { dictation.cancel() }
        try await Task.sleep(for: .milliseconds(100))

        plugin.finishNext()
        _ = try await recorder.value
        // Ends a dictation that runs after all, so the test fails instead of waiting for it.
        let safety = Task {
            try? await Task.sleep(for: .seconds(3))
            plugin.finishAll()
        }
        defer { safety.cancel() }
        do {
            _ = try await dictation.value
            XCTFail("The dictation has no model to run on")
        } catch {}

        XCTAssertEqual(plugin.startedModels, ["recorder-model"])
    }

    /// A model the user picks while the engine waits for the previous one replaces that model:
    /// the engine doesn't ask for the previous model again, and the next dictation runs on the
    /// picked one.
    func testModelPickedWhileWaitingForThePreviousModelIsKept() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin(keepsModelWhileLoading: true, failsToLoad: ["user-model"])
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 100,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)

        let recorder = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "recorder-model"
            )
        }
        try await waitUntil("the Recorder part runs") { plugin.startedModels.count == 1 }
        plugin.finishNext()
        _ = try await recorder.value
        modelManager.selectModel("third-model", of: plugin.providerId)

        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        defer { dictation.cancel() }
        try await waitUntil("the dictation runs") { plugin.startedModels.count == 2 }
        plugin.finishNext()
        _ = try await dictation.value

        XCTAssertEqual(plugin.startedModels, ["recorder-model", "third-model"])
        XCTAssertEqual(plugin.restoreRequests, ["recorder-model"])
    }

    /// Picking the Recorder's own model while the engine waits counts as well: the engine keeps
    /// it instead of asking for the previous model when the wait ends.
    func testRecorderModelPickedWhileWaitingForThePreviousModelIsKept() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin(keepsModelWhileLoading: true, failsToLoad: ["user-model"])
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 50,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)

        let recorder = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "recorder-model"
            )
        }
        try await waitUntil("the Recorder part runs") { plugin.startedModels.count == 1 }
        plugin.finishNext()
        _ = try await recorder.value
        modelManager.selectModel("recorder-model", of: plugin.providerId)

        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        defer { dictation.cancel() }
        try await waitUntil("the dictation runs") { plugin.startedModels.count == 2 }
        plugin.finishNext()
        _ = try await dictation.value

        XCTAssertEqual(plugin.startedModels, ["recorder-model", "recorder-model"])
        XCTAssertEqual(plugin.restoreRequests, ["recorder-model"])
    }

    /// A model the user picks while the engine waits but that fails to load leaves the Recorder's
    /// model in Apple Speech; the engine asks for the picked model again, so the next dictation
    /// fails instead of running on the Recorder's model.
    func testFailedPickWhileWaitingForThePreviousModelNeverLeavesTheRecorderModelInUse() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin(
            keepsModelWhileLoading: true,
            failsToLoad: ["user-model", "third-model"]
        )
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 50,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)

        let recorder = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "recorder-model"
            )
        }
        try await waitUntil("the Recorder part runs") { plugin.startedModels.count == 1 }
        plugin.finishNext()
        _ = try await recorder.value
        modelManager.selectModel("third-model", of: plugin.providerId)

        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        defer { dictation.cancel() }
        // Ends a dictation that runs after all, so the test fails instead of waiting for it.
        let safety = Task {
            try? await Task.sleep(for: .seconds(3))
            plugin.finishAll()
        }
        defer { safety.cancel() }
        do {
            _ = try await dictation.value
            XCTFail("The dictation has no model to run on")
        } catch {}

        XCTAssertEqual(plugin.startedModels, ["recorder-model"])
        XCTAssertEqual(plugin.restoreRequests, ["recorder-model", "third-model"])
    }

    /// The previous model can still finish loading after the user picked another one that then
    /// fails to load; the engine asks for the picked model instead of keeping the previous one.
    func testFailedPickIsAskedForEvenWhenThePreviousModelCameBack() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin(keepsModelWhileLoading: true, failsToLoad: ["third-model"])
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 50,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)

        let recorder = Task {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: .auto,
                task: .transcribe,
                cloudModelOverride: "recorder-model"
            )
        }
        try await waitUntil("the Recorder part runs") { plugin.startedModels.count == 1 }
        plugin.finishNext()
        _ = try await recorder.value
        modelManager.selectModel("third-model", of: plugin.providerId)

        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        defer { dictation.cancel() }
        // Ends a dictation that runs after all, so the test fails instead of waiting for it.
        let safety = Task {
            try? await Task.sleep(for: .seconds(3))
            plugin.finishAll()
        }
        defer { safety.cancel() }
        do {
            _ = try await dictation.value
            XCTFail("The picked model did not load, so the dictation has none to run on")
        } catch {}

        XCTAssertEqual(plugin.startedModels, ["recorder-model"])
        XCTAssertEqual(plugin.restoreRequests, ["recorder-model", "third-model"])
    }

    /// A waiter that a release lets in just before its cancellation reaches the queue gives the
    /// engine back and stops, so a cancelled dictation never switches the model.
    func testCancelledWaiterLetInByAReleaseGivesTheEngineBack() async throws {
        let lock = EngineModelUseLock()
        try await lock.acquire("engine", switchesModel: false)
        let waiter = Task { try await lock.acquire("engine", switchesModel: true) }
        try await waitUntil("the switch waits") { lock.hasSwitch("engine") }

        // The cancellation handler only schedules its cleanup, so the release comes first.
        waiter.cancel()
        lock.release("engine", switchesModel: false)
        do {
            try await waiter.value
            XCTFail("The cancelled waiter should not keep the engine")
        } catch is CancellationError {}

        XCTAssertFalse(lock.hasSwitch("engine"))
    }

    /// The Recorder's parts of one recording switched the engine to the Recorder's model and back
    /// for each part, and Cohere Transcribe (Local) and Parakeet loaded both models every time.
    func testTranscriptionsInAHoldSwitchTheModelOnceAndBackAtTheEnd() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin()
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 200,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let hold = try XCTUnwrap(modelManager.beginEngineModelHold(
            engineOverrideId: nil,
            cloudModelOverride: "recorder-model"
        ))

        for part in 1...3 {
            let transcription = Task {
                try await EngineModelHold.$current.withValue(hold) {
                    try await modelManager.transcribe(
                        audioSamples: [Float](repeating: 0.1, count: 16_000),
                        languageSelection: .auto,
                        task: .transcribe,
                        cloudModelOverride: "recorder-model"
                    )
                }
            }
            try await waitUntil("part \(part) runs") { plugin.startedModels.count == part }
            plugin.finishNext()
            _ = try await transcription.value
            XCTAssertEqual(plugin.selectedModelId, "recorder-model", "The engine stays on the Recorder's model")
        }
        modelManager.switchBackEngineModel(of: hold)

        XCTAssertEqual(plugin.startedModels, ["recorder-model", "recorder-model", "recorder-model"])
        XCTAssertEqual(plugin.selections, ["recorder-model", "user-model"])
        XCTAssertEqual(plugin.selectedModelId, "user-model")
    }

    /// A dictation that records on the engine during a hold goes first: the engine switches back
    /// before the hold's next transcription, which waits until the dictation is done.
    func testHoldSwitchesBackForADictationAndGoesOnAfterIt() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin()
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        addTeardownBlock { @MainActor in modelManager.endDictationModelPrewarm() }
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 200,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let hold = try XCTUnwrap(modelManager.beginEngineModelHold(
            engineOverrideId: nil,
            cloudModelOverride: "recorder-model"
        ))
        let samples = [Float](repeating: 0.1, count: 16_000)
        func part() -> Task<TranscriptionResult, any Error> {
            Task {
                try await EngineModelHold.$current.withValue(hold) {
                    try await modelManager.transcribe(
                        audioSamples: samples,
                        languageSelection: .auto,
                        task: .transcribe,
                        cloudModelOverride: "recorder-model"
                    )
                }
            }
        }

        let first = part()
        try await waitUntil("the first part runs") { plugin.startedModels.count == 1 }
        modelManager.beginDictationModelPrewarm()
        plugin.finishNext()
        _ = try await first.value
        let second = part()
        defer { second.cancel() }
        try await waitUntil("the engine switched back") { plugin.selectedModelId == "user-model" }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(plugin.startedModels.count, 1, "The second part waits for the dictation")

        let dictation = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        try await waitUntil("the dictation runs") { plugin.startedModels.count == 2 }
        plugin.finishNext()
        _ = try await dictation.value
        modelManager.endDictationModelPrewarm()
        try await waitUntil("the second part runs") { plugin.startedModels.count == 3 }
        plugin.finishNext()
        _ = try await second.value
        modelManager.switchBackEngineModel(of: hold)

        XCTAssertEqual(plugin.startedModels, ["recorder-model", "user-model", "recorder-model"])
        XCTAssertEqual(plugin.selections, ["recorder-model", "user-model", "recorder-model", "user-model"])
        XCTAssertEqual(plugin.selectedModelId, "user-model")
    }

    /// A Recorder preview skips its transcriptions while nobody speaks, so a hold without a running
    /// transcription switches back as soon as a dictation starts or another transcription comes.
    func testIdleHoldSwitchesBackForADictationAndAnotherTranscription() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin()
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        addTeardownBlock { @MainActor in modelManager.endDictationModelPrewarm() }
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 200,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let samples = [Float](repeating: 0.1, count: 16_000)
        func holdOneTranscription() async throws -> EngineModelHold {
            let hold = try XCTUnwrap(modelManager.beginEngineModelHold(
                engineOverrideId: nil,
                cloudModelOverride: "recorder-model"
            ))
            let startedBefore = plugin.startedModels.count
            let preview = Task {
                try await EngineModelHold.$current.withValue(hold) {
                    try await modelManager.transcribe(
                        audioSamples: samples,
                        languageSelection: .auto,
                        task: .transcribe,
                        cloudModelOverride: "recorder-model"
                    )
                }
            }
            try await waitUntil("the preview runs") { plugin.startedModels.count == startedBefore + 1 }
            XCTAssertEqual(plugin.startedModels.last, "recorder-model")
            plugin.finishNext()
            _ = try await preview.value
            XCTAssertEqual(plugin.selectedModelId, "recorder-model")
            return hold
        }

        // A dictation starts while the hold waits for speech.
        let first = try await holdOneTranscription()
        modelManager.beginDictationModelPrewarm()
        try await waitUntil("the engine switched back for the dictation") {
            plugin.selectedModelId == "user-model"
        }
        modelManager.endDictationModelPrewarm()
        modelManager.switchBackEngineModel(of: first)

        // Another transcription comes while the hold waits for speech.
        let second = try await holdOneTranscription()
        let other = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        defer { other.cancel() }
        try await waitUntil("the other transcription runs") { plugin.startedModels.count == 3 }
        plugin.finishNext()
        _ = try await other.value
        modelManager.switchBackEngineModel(of: second)

        XCTAssertEqual(plugin.startedModels, ["recorder-model", "recorder-model", "user-model"])
        XCTAssertEqual(plugin.selections, ["recorder-model", "user-model", "recorder-model", "user-model"])
    }

    /// A dictation that starts while the hold's first transcription waits for the engine keeps its
    /// model: the hold switches only after the dictation.
    func testHoldDoesNotSwitchForADictationThatStartedWhileItWaited() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin()
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        addTeardownBlock { @MainActor in modelManager.endDictationModelPrewarm() }
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 200,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let hold = try XCTUnwrap(modelManager.beginEngineModelHold(
            engineOverrideId: nil,
            cloudModelOverride: "recorder-model"
        ))
        let samples = [Float](repeating: 0.1, count: 16_000)

        let other = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        try await waitUntil("the other transcription runs") { plugin.startedModels.count == 1 }
        let part = Task {
            try await EngineModelHold.$current.withValue(hold) {
                try await modelManager.transcribe(
                    audioSamples: samples,
                    languageSelection: .auto,
                    task: .transcribe,
                    cloudModelOverride: "recorder-model"
                )
            }
        }
        defer { part.cancel() }
        try await Task.sleep(for: .milliseconds(100))
        modelManager.beginDictationModelPrewarm()
        plugin.finishNext()
        _ = try await other.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(plugin.selections, [], "The part waits for the dictation")
        XCTAssertEqual(plugin.startedModels.count, 1)

        modelManager.endDictationModelPrewarm()
        try await waitUntil("the part runs") { plugin.startedModels.count == 2 }
        plugin.finishNext()
        _ = try await part.value
        modelManager.switchBackEngineModel(of: hold)

        XCTAssertEqual(plugin.startedModels, ["user-model", "recorder-model"])
        XCTAssertEqual(plugin.selections, ["recorder-model", "user-model"])
    }

    /// Any other transcription that waits for the engine during a hold goes before the hold's next one.
    func testHoldLetsAWaitingTranscriptionGoFirst() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let plugin = ModelSwitchingLocalEnginePlugin()
        addTeardownBlock { plugin.finishAll() }
        let modelManager = installLocalPlugin(plugin, appSupportDirectory: appSupportDirectory)
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 200,
            busyAttempts: 0,
            pollInterval: .milliseconds(10)
        )
        let hold = try XCTUnwrap(modelManager.beginEngineModelHold(
            engineOverrideId: nil,
            cloudModelOverride: "recorder-model"
        ))
        let samples = [Float](repeating: 0.1, count: 16_000)
        func part() -> Task<TranscriptionResult, any Error> {
            Task {
                try await EngineModelHold.$current.withValue(hold) {
                    try await modelManager.transcribe(
                        audioSamples: samples,
                        languageSelection: .auto,
                        task: .transcribe,
                        cloudModelOverride: "recorder-model"
                    )
                }
            }
        }

        let first = part()
        try await waitUntil("the first part runs") { plugin.startedModels.count == 1 }
        let other = Task {
            try await modelManager.transcribe(audioSamples: samples, languageSelection: .auto, task: .transcribe)
        }
        defer { other.cancel() }
        try await Task.sleep(for: .milliseconds(100))
        plugin.finishNext()
        _ = try await first.value
        XCTAssertEqual(plugin.startedModels, ["recorder-model"], "The engine is still held between two parts")

        let second = part()
        defer { second.cancel() }
        try await waitUntil("the waiting transcription runs") { plugin.startedModels.count == 2 }
        plugin.finishNext()
        _ = try await other.value
        try await waitUntil("the second part runs") { plugin.startedModels.count == 3 }
        plugin.finishNext()
        _ = try await second.value
        modelManager.switchBackEngineModel(of: hold)

        XCTAssertEqual(plugin.startedModels, ["recorder-model", "user-model", "recorder-model"])
        XCTAssertEqual(plugin.selectedModelId, "user-model")
    }

    private func installLocalPlugin(
        _ plugin: ModelSwitchingLocalEnginePlugin,
        appSupportDirectory: URL
    ) -> ModelManagerService {
        EventBus.shared = EventBus()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: ModelSwitchingLocalEnginePlugin.pluginId,
                    name: ModelSwitchingLocalEnginePlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "ModelSwitchingLocalEnginePlugin",
                    locality: "local"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        let modelManager = ModelManagerService()
        modelManager.preferredLanguages = { ["en"] }
        modelManager.selectProvider(plugin.providerId)
        return modelManager
    }

    private func waitUntil(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting until \(description)", file: file, line: line)
        // Stop the test, which would otherwise wait for a transcription that never starts.
        throw WaitTimeout()
    }

    private struct WaitTimeout: Error {}

    private func installLivePlugin(
        _ plugin: LiveModelOverrideTranscriptionPlugin,
        appSupportDirectory: URL
    ) -> ModelManagerService {
        EventBus.shared = EventBus()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: LiveModelOverrideTranscriptionPlugin.pluginId,
                    name: LiveModelOverrideTranscriptionPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "LiveModelOverrideTranscriptionPlugin"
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

    private func installBatchPlugin(
        _ plugin: TranscriptionEnginePlugin,
        appSupportDirectory: URL
    ) -> ModelManagerService {
        EventBus.shared = EventBus()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: type(of: plugin).pluginId,
                    name: type(of: plugin).pluginName,
                    version: "1.0.0",
                    principalClass: String(describing: type(of: plugin))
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

private final class ModelManagerSourceProgressRecorder: @unchecked Sendable {
    private let progress = OSAllocatedUnfairLock<PluginTranscriptionSourceProgress?>(initialState: nil)

    func record(_ value: PluginTranscriptionSourceProgress) {
        progress.withLock { $0 = value }
    }

    var recordedProgress: PluginTranscriptionSourceProgress? {
        progress.withLock { $0 }
    }
}

private final class SourceProgressWithoutLanguageSourceHintModelManagerPlugin: NSObject, DictionaryTermHintSourceProgressTranscriptionEnginePlugin, LanguageHintTranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.source-progress-without-language-source-hint"
    static let pluginName = "Source Progress Without Language Source Hint Mock"

    private(set) var usedLanguageHintStreamingTranscribe = false
    private(set) var usedSourceProgressTranscribe = false
    private(set) var receivedLanguageHints: [String] = []

    var providerId: String { "mock-source-progress-without-language-source-hint" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { nil }
    var transcriptionModels: [PluginModelInfo] { [] }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var supportedLanguages: [String] { ["de", "en"] }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "legacy source done", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        receivedLanguageHints = languageSelection.languageHints
        return PluginTranscriptionResult(
            text: "hint source done",
            detectedLanguage: languageSelection.languageHints.first
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        usedLanguageHintStreamingTranscribe = true
        receivedLanguageHints = languageSelection.languageHints
        _ = onProgress("legacy partial")
        return PluginTranscriptionResult(
            text: "hint source done",
            detectedLanguage: languageSelection.languageHints.first
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        usedSourceProgressTranscribe = true
        _ = onProgress("source partial")
        _ = onSourceProgress(PluginTranscriptionSourceProgress(
            processedDuration: 1.5,
            totalDuration: 4,
            previewText: "source partial"
        ))
        return PluginTranscriptionResult(text: "source done", detectedLanguage: language)
    }
}

private final class SourceProgressModelManagerPlugin: NSObject, LanguageHintDictionaryTermHintSourceProgressTranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.source-progress-model-manager"
    static let pluginName = "Source Progress Model Manager Mock"

    private(set) var usedLegacyTranscribe = false
    private(set) var usedLegacyStreamingTranscribe = false
    private(set) var usedLanguageHintStreamingTranscribe = false
    private(set) var usedSourceProgressTranscribe = false
    private(set) var usedCombinedSourceProgressTranscribe = false
    private(set) var usedCombinedLanguageDictionarySourceProgressTranscribe = false
    private(set) var receivedLanguageHints: [String] = []
    private(set) var receivedDictionaryHints: [PluginDictionaryTermHint] = []

    var providerId: String { "mock-source-progress-model-manager" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { nil }
    var transcriptionModels: [PluginModelInfo] { [] }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var supportedLanguages: [String] { ["de", "en"] }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        usedLegacyTranscribe = true
        return PluginTranscriptionResult(text: "legacy source done", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        receivedLanguageHints = languageSelection.languageHints
        return PluginTranscriptionResult(
            text: "hint source done",
            detectedLanguage: languageSelection.languageHints.first
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        usedLanguageHintStreamingTranscribe = true
        receivedLanguageHints = languageSelection.languageHints
        _ = onProgress("legacy partial")
        return PluginTranscriptionResult(
            text: "hint source done",
            detectedLanguage: languageSelection.languageHints.first
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        usedLegacyStreamingTranscribe = true
        _ = onProgress("legacy partial")
        return PluginTranscriptionResult(text: "legacy source done", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        usedSourceProgressTranscribe = true
        _ = onProgress("source partial")
        _ = onSourceProgress(PluginTranscriptionSourceProgress(
            processedDuration: 1.5,
            totalDuration: 4,
            previewText: "source partial"
        ))
        return PluginTranscriptionResult(text: "source done", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        receivedLanguageHints = languageSelection.languageHints
        receivedDictionaryHints = dictionaryTermHints
        return PluginTranscriptionResult(
            text: "combined hint done",
            detectedLanguage: languageSelection.languageHints.first ?? languageSelection.requestedLanguage
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        usedCombinedSourceProgressTranscribe = true
        receivedDictionaryHints = dictionaryTermHints
        _ = onProgress("combined partial")
        _ = onSourceProgress(PluginTranscriptionSourceProgress(
            processedDuration: 2,
            totalDuration: 4,
            previewText: "combined partial"
        ))
        return PluginTranscriptionResult(text: "combined done", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        usedCombinedLanguageDictionarySourceProgressTranscribe = true
        receivedLanguageHints = languageSelection.languageHints
        receivedDictionaryHints = dictionaryTermHints
        _ = onProgress("combined hint partial")
        _ = onSourceProgress(PluginTranscriptionSourceProgress(
            processedDuration: 2.5,
            totalDuration: 4,
            previewText: "combined hint partial"
        ))
        return PluginTranscriptionResult(
            text: "combined hint done",
            detectedLanguage: languageSelection.languageHints.first ?? languageSelection.requestedLanguage
        )
    }
}

private final class StructuredDictionaryHintModelManagerPlugin: NSObject, StructuredDictionaryTermHintTranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.structured-dictionary-hints"
    static let pluginName = "Structured Dictionary Hints Model Manager Mock"

    private(set) var receivedDictionaryHints: [PluginDictionaryTermHint] = []
    private(set) var usedStructuredDictionaryHintTranscribe = false

    var providerId: String { "mock-structured-dictionary-hints" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { nil }
    var transcriptionModels: [PluginModelInfo] { [] }
    var supportsTranslation: Bool { false }
    var supportedLanguages: [String] { ["en"] }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        XCTFail("Legacy transcription should not be used when structured dictionary hints are available")
        return PluginTranscriptionResult(text: "", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        XCTFail("Unstructured dictionary hint transcription should not be used when structured hints are available")
        return PluginTranscriptionResult(text: "", detectedLanguage: language)
    }

    func transcribeStructured(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginStructuredTranscriptionResult {
        XCTFail("Plain structured transcription should not be used when structured dictionary hints are available")
        return PluginStructuredTranscriptionResult(text: "", detectedLanguage: language)
    }

    func transcribeStructured(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginStructuredTranscriptionResult {
        receivedDictionaryHints = dictionaryTermHints
        usedStructuredDictionaryHintTranscribe = true
        return PluginStructuredTranscriptionResult(
            text: "Speaker A: Caivex",
            detectedLanguage: language,
            segments: [
                PluginStructuredTranscriptionSegment(
                    text: "Caivex",
                    start: 0.25,
                    end: 1.5,
                    speakerLabel: "Speaker A",
                    speakerConfidence: 0.91
                )
            ]
        )
    }
}

private final class LegacyModelManagerTranscriptionPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.legacy-model-manager"
    static let pluginName = "Legacy Model Manager Mock"

    private(set) var usedBatchTranscribe = false
    private(set) var usedStreamingTranscribe = false

    var providerId: String { "mock-legacy-model-manager" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { nil }
    var transcriptionModels: [PluginModelInfo] { [] }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var supportedLanguages: [String] { ["en"] }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        usedBatchTranscribe = true
        return PluginTranscriptionResult(text: "legacy batch done", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        usedStreamingTranscribe = true
        _ = onProgress("legacy partial")
        return PluginTranscriptionResult(text: "legacy done", detectedLanguage: language)
    }
}

private final class ModelScopedLanguageModelManagerPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.model-scoped-language"
    static let pluginName = "Model Scoped Language Mock"

    private var currentModelId = "alpha"
    private(set) var receivedLanguages: [String?] = []

    var providerId: String { "mock-model-scoped-language" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { currentModelId }
    var transcriptionModels: [PluginModelInfo] {
        [
            PluginModelInfo(id: "alpha", displayName: "Alpha"),
            PluginModelInfo(id: "beta", displayName: "Beta")
        ]
    }
    var supportsTranslation: Bool { false }
    var supportedLanguages: [String] { currentModelId == "beta" ? ["en", "ar"] : ["en"] }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) { currentModelId = modelId }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        receivedLanguages.append(language)
        return PluginTranscriptionResult(text: "done", detectedLanguage: language)
    }
}

private final class TranslationTargetModelManagerPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.translation-target"
    static let pluginName = "Translation Target Mock"

    private(set) var receivedLanguages: [String?] = []

    var providerId: String { "mock-translation-target" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { "alpha" }
    var transcriptionModels: [PluginModelInfo] { [PluginModelInfo(id: "alpha", displayName: "Alpha")] }
    var supportsTranslation: Bool { true }
    var supportedLanguages: [String] { ["en", "de"] }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    @objc(translationTargetLanguagesForModelId:)
    func translationTargetLanguages(forModelId modelId: String?) -> [String] { ["en", "de", "it"] }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        XCTAssertTrue(translate)
        receivedLanguages.append(language)
        return PluginTranscriptionResult(text: "fatto", detectedLanguage: language)
    }
}

private final class LiveModelOverrideTranscriptionPlugin: NSObject, TranscriptionModelCatalogProviding, LiveDictionaryTermHintTranscriptionCapablePlugin, @unchecked Sendable {
    static var pluginId: String { "com.typewhisper.mock.live-model-override" }
    static var pluginName: String { "Mock Live Model Override" }

    private let models = [
        PluginModelInfo(id: "alpha", displayName: "Alpha"),
        PluginModelInfo(id: "beta", displayName: "Beta")
    ]
    private var modelAliases: [String: String] = [:]
    private var currentModelId: String? = "alpha"
    private(set) var receivedDictionaryHints: [PluginDictionaryTermHint] = []
    private(set) var turnEndHandler: (() -> Void)?
    private(set) var turnEndHandlerDuringCreation: (() -> Void)?
    private(set) var dictationContextAllowed = false
    private(set) var dictationContextAllowedDuringCreation = false

    @objc(setLiveTranscriptionDictationContextAllowed:)
    func setLiveTranscriptionDictationContextAllowed(_ allowed: NSNumber?) {
        dictationContextAllowed = allowed?.boolValue ?? false
    }

    @objc(setLiveTranscriptionTurnEndHandler:)
    func setLiveTranscriptionTurnEndHandler(_ handler: (@convention(block) () -> Void)?) {
        turnEndHandler = handler
    }

    @objc(reportsLiveTranscriptionTurnEndsForModelId:)
    func reportsLiveTranscriptionTurnEnds(forModelId modelId: String?) -> NSNumber {
        NSNumber(value: (modelId ?? currentModelId) == "beta")
    }

    required override init() {
        super.init()
    }

    convenience init(modelAliases: [String: String]) {
        self.init()
        self.modelAliases = modelAliases
    }

    var providerId: String { "mock-live-model-override" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { currentModelId != nil }
    var selectedModelId: String? { currentModelId }
    var availableModels: [PluginModelInfo] { models }
    var transcriptionModels: [PluginModelInfo] { models }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var supportedLanguages: [String] { currentModelId == "beta" ? ["en", "ar"] : ["en"] }
    private(set) var receivedLanguage: String?

    func activate(host: HostServices) {}
    func deactivate() {}

    func selectModel(_ modelId: String) {
        currentModelId = resolvedModelId(forModelId: modelId)
    }

    /// The model an alias stands for now, like a plugin that renamed or replaced a model.
    @objc(currentModelIdForModelId:)
    func resolvedModelId(forModelId modelId: String) -> String? {
        let resolvedModelId = modelAliases[modelId] ?? modelId
        return models.contains { $0.id == resolvedModelId } ? resolvedModelId : nil
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        XCTFail("Batch transcribe should not be used for the live-session path")
        return PluginTranscriptionResult(text: "", detectedLanguage: language)
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        receivedLanguage = language
        turnEndHandlerDuringCreation = turnEndHandler
        dictationContextAllowedDuringCreation = dictationContextAllowed
        return LiveModelOverrideSession(modelId: currentModelId)
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        receivedDictionaryHints = dictionaryTermHints
        return LiveModelOverrideSession(modelId: currentModelId)
    }
}

/// Streams only with its "streaming" model, like Parakeet with Nemotron.
private final class ModelDependentLiveTranscriptionPlugin: NSObject, LiveTranscriptionModelSupportProviding, TranscriptPreviewFallbackPolicyProviding, @unchecked Sendable {
    static var pluginId: String { "com.typewhisper.mock.model-dependent-live" }
    static var pluginName: String { "Mock Model-Dependent Live" }

    private(set) var selectedModelId: String? = "batch"
    var selections: [String] = []
    private(set) var openedSessions = 0
    var allowsTranscriptPreviewFallback = true

    required override init() {
        super.init()
    }

    var providerId: String { "mock-model-dependent-live" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] {
        [PluginModelInfo(id: "streaming", displayName: "Streaming"), PluginModelInfo(id: "batch", displayName: "Batch")]
    }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var supportedLanguages: [String] { ["en"] }

    func activate(host: HostServices) {}
    func deactivate() {}

    func selectModel(_ modelId: String) {
        selections.append(modelId)
        selectedModelId = modelId
    }

    func supportsLiveTranscriptionSession(forModelId modelId: String?) -> Bool {
        (modelId ?? selectedModelId) == "streaming"
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "batch", detectedLanguage: language)
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        XCTAssertEqual(selectedModelId, "streaming", "Only the streaming model opens live sessions")
        openedSessions += 1
        return LiveModelOverrideSession(modelId: selectedModelId)
    }
}

/// An English-only engine like Speechify's Homer, which answers in English when it gets no language.
private final class EnglishOnlyLivePlugin: NSObject, HostLanguageDetectionEnginePlugin, LiveTranscriptionCapablePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.english-only-live"
    static let pluginName = "English Only Live Mock"

    private(set) var openedSessions = 0

    var providerId: String { "mock-english-only-live" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { nil }
    var transcriptionModels: [PluginModelInfo] { [] }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var supportedLanguages: [String] { ["en"] }
    var languagesForHostDetection: [String] { ["en"] }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "batch", detectedLanguage: language)
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        openedSessions += 1
        return LiveModelOverrideSession(modelId: nil)
    }
}

private actor LiveModelOverrideSession: LiveTranscriptionSession {
    private let modelId: String?

    init(modelId: String?) {
        self.modelId = modelId
    }

    func appendAudio(samples: [Float]) async throws {}

    func finish() async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(
            text: "live with \(modelId ?? "none")",
            detectedLanguage: nil
        )
    }

    func cancel() async {}
}

private final class ConfiguredImportingModelManagerPlugin: NSObject, TranscriptionEnginePlugin, PluginSettingsActivityReporting, @unchecked Sendable {
    static let pluginId = "test.configured-import"
    static let pluginName = "Configured import"
    var providerId: String { Self.pluginId }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { "alpha" }
    var transcriptionModels: [PluginModelInfo] { [PluginModelInfo(id: "alpha", displayName: "Alpha")] }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }
    var supportedLanguages: [String] { ["en"] }
    var currentSettingsActivity: PluginSettingsActivity? = PluginSettingsActivity(message: "Importing model")
    var explicitRequests: [String] = []
    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}
    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        explicitRequests.append(modelId as String? ?? "")
        currentSettingsActivity = nil
    }
    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "")
    }
}

private final class SingleLanguageModelManagerPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.single-language-engine"
    static let pluginName = "Single Language Engine Mock"

    private(set) var receivedLanguages: [String?] = []

    var providerId: String { "mock-single-language-engine" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? { nil }
    var transcriptionModels: [PluginModelInfo] { [] }
    var supportsTranslation: Bool { false }
    var supportedLanguages: [String] { ["de", "en", "fr"] }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        receivedLanguages.append(language)
        return PluginTranscriptionResult(text: "done", detectedLanguage: language)
    }
}

private final class FixedLanguageDetectionPlugin: NSObject, SpokenLanguageIdentificationProviderPlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.language-detection"
    static let pluginName = "Language Detection Mock"

    var answer: String
    var margin = 0.8
    private(set) var receivedCandidates: [[String]] = []

    init(answer: String) {
        self.answer = answer
        super.init()
    }

    required override init() {
        answer = ""
        super.init()
    }

    var spokenLanguageIdentificationProviderId: String { "mock-language-detection" }

    func activate(host: HostServices) {}
    func deactivate() {}

    func identifySpokenLanguage(
        samples: [Float],
        among candidates: [String]
    ) async throws -> PluginSpokenLanguageIdentification? {
        receivedCandidates.append(candidates)
        return PluginSpokenLanguageIdentification(language: answer, confidence: 0.9, margin: margin)
    }
}

private final class HostDetectedLanguageModelManagerPlugin: NSObject, HostLanguageDetectionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.host-detected-language-engine"
    static let pluginName = "Host Detected Language Engine Mock"

    private(set) var receivedLanguages: [String?] = []

    var providerId: String { "mock-host-detected-language-engine" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    private(set) var selectedModelId: String? = "default"
    var transcriptionModels: [PluginModelInfo] { [] }
    var supportsTranslation: Bool { false }
    /// The "greek" model speaks other languages, like Canary's Greek/English model.
    var supportedLanguages: [String] {
        selectedModelId == "greek" ? ["el", "en-US"] : ["en-US", "en-GB", "de-DE"]
    }
    var languagesForHostDetection: [String] {
        selectedModelId == "greek" ? ["el", "en-US"] : ["en-US", "de-DE"]
    }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) { selectedModelId = modelId }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        receivedLanguages.append(language)
        return PluginTranscriptionResult(text: "done", detectedLanguage: language)
    }
}

/// Same languages for both models, like Cohere Transcribe 2 and 03-2026: only whether the host
/// has to pick the language differs.
private final class SelfDetectingModelManagerPlugin: NSObject, HostLanguageDetectionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.self-detecting-language-engine"
    static let pluginName = "Self Detecting Language Engine Mock"
    static let selfDetectingModelId = "self-detecting"
    static let needsLanguageModelId = "needs-language"

    private(set) var receivedLanguages: [String?] = []

    var providerId: String { "mock-self-detecting-language-engine" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    private(set) var selectedModelId: String? = SelfDetectingModelManagerPlugin.selfDetectingModelId
    var transcriptionModels: [PluginModelInfo] { [] }
    var supportsTranslation: Bool { false }
    var supportedLanguages: [String] { ["en", "de"] }
    var languagesForHostDetection: [String] {
        selectedModelId == Self.needsLanguageModelId ? ["en", "de"] : []
    }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) { selectedModelId = modelId }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        receivedLanguages.append(language)
        return PluginTranscriptionResult(text: "done", detectedLanguage: language)
    }
}


/// A local engine that unloads its model as soon as another is selected and loads the new one
/// shortly after, as Parakeet does. Each transcription records the model it found and runs
/// until the test finishes it.
private final class ModelSwitchingLocalEnginePlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.model-switching-local"
    static let pluginName = "Model Switching Local Mock"

    private struct State {
        var selected = "user-model"
        var loaded: String? = "user-model"
        var started: [String] = []
        var restoreRequests: [String] = []
        var selections: [String] = []
        var running: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Like Apple Speech: a selected model replaces the loaded one only once it has loaded, and
    /// until then the plugin reports the loaded one. Otherwise like Parakeet, which unloads at once.
    private let keepsModelWhileLoading: Bool

    /// Models whose load never finishes.
    private let failsToLoad: Set<String>

    override convenience init() {
        self.init(keepsModelWhileLoading: false)
    }

    init(keepsModelWhileLoading: Bool, failsToLoad: Set<String> = []) {
        self.keepsModelWhileLoading = keepsModelWhileLoading
        self.failsToLoad = failsToLoad
        super.init()
    }

    var providerId: String { "model-switching-local" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { state.withLock { $0.loaded != nil } }
    var selectedModelId: String? {
        state.withLock { keepsModelWhileLoading ? ($0.loaded ?? $0.selected) : $0.selected }
    }
    var transcriptionModels: [PluginModelInfo] {
        [
            PluginModelInfo(id: "user-model", displayName: "User Model"),
            PluginModelInfo(id: "recorder-model", displayName: "Recorder Model"),
            PluginModelInfo(id: "third-model", displayName: "Third Model"),
        ]
    }
    var supportsTranslation: Bool { false }
    var supportedLanguages: [String] { ["en"] }
    var startedModels: [String] { state.withLock { $0.started } }
    var restoreRequests: [String] { state.withLock { $0.restoreRequests } }
    /// Every model selected, in order; each one other than the loaded model is a load.
    var selections: [String] { state.withLock { $0.selections } }

    func activate(host: HostServices) {}
    func deactivate() {}

    func selectModel(_ modelId: String) {
        let loads = state.withLock { state -> Bool in
            state.selections.append(modelId)
            state.selected = modelId
            guard state.loaded != modelId else { return false }
            if !keepsModelWhileLoading { state.loaded = nil }
            return true
        }
        if loads { load(modelId) }
    }

    @objc func triggerRestoreModel() {
        load(state.withLock { $0.selected })
    }

    /// Unloads a different model first, as Apple Speech does.
    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        guard let modelId = modelId.map(String.init) else { return }
        state.withLock { state in
            state.restoreRequests.append(modelId)
            state.selected = modelId
            if state.loaded != modelId { state.loaded = nil }
        }
        load(modelId)
    }

    private func load(_ modelId: String) {
        guard !failsToLoad.contains(modelId) else { return }
        // Long enough in the Apple Speech mode that a dictation let in at once would still find
        // the Recorder's model loaded.
        let delay: Duration = keepsModelWhileLoading ? .milliseconds(300) : .milliseconds(20)
        // Apple Speech finishes each load it started, even for a model no longer selected.
        let finishesEveryLoad = keepsModelWhileLoading
        Task { [state] in
            try? await Task.sleep(for: delay)
            state.withLock { if finishesEveryLoad || $0.selected == modelId { $0.loaded = modelId } }
        }
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        guard let model = state.withLock({ $0.loaded }) else { throw PluginTranscriptionError.notConfigured }
        // Cancellable, so a test whose host lets a transcription in too early fails instead of hanging.
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.withLock {
                    $0.started.append(model)
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        $0.running.append((id, continuation))
                    }
                }
            }
        } onCancel: { [state] in
            state.withLock { state -> CheckedContinuation<Void, any Error>? in
                guard let index = state.running.firstIndex(where: { $0.id == id }) else { return nil }
                return state.running.remove(at: index).continuation
            }?.resume(throwing: CancellationError())
        }
        return PluginTranscriptionResult(text: model, detectedLanguage: "en")
    }

    func finishNext() {
        state.withLock { $0.running.isEmpty ? nil : $0.running.removeFirst().continuation }?.resume()
    }

    func finishAll() {
        state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            defer { state.running.removeAll() }
            return state.running.map(\.continuation)
        }.forEach { $0.resume() }
    }
}
