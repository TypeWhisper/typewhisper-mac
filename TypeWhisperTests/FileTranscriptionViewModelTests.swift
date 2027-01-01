import Foundation
import AppKit
import UniformTypeIdentifiers
import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

@MainActor
final class FileTranscriptionViewModelTests: XCTestCase {
    func testFinderTranscriptionServiceFiltersAndRoutesSupportedFiles() {
        let audioURL = makeTemporaryFile(named: "meeting.MP3")
        let opusURL = makeTemporaryFile(named: "voice-message.OPUS")
        let videoURL = makeTemporaryFile(named: "recording.mov")
        let unsupportedURL = makeTemporaryFile(named: "notes.txt")
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.writeObjects([
            audioURL as NSURL,
            opusURL as NSURL,
            unsupportedURL as NSURL,
            videoURL as NSURL,
            audioURL as NSURL,
        ])

        var enqueuedURLs: [URL] = []
        var presentationCount = 0
        let service = FinderTranscriptionService(
            enqueueFiles: { enqueuedURLs = $0 },
            presentFileTranscription: { presentationCount += 1 }
        )

        let error = service.handle(pasteboard)

        XCTAssertNil(error)
        XCTAssertEqual(enqueuedURLs, [audioURL, opusURL, videoURL].map { $0.standardizedFileURL })
        XCTAssertEqual(presentationCount, 1)
    }

    func testOpusFileIsAllowedByFilePicker() throws {
        let url = try makeOpusFile()
        let type = try XCTUnwrap(url.resourceValues(forKeys: [.contentTypeKey]).contentType)
        XCTAssertTrue(FileTranscriptionViewModel.allowedContentTypes.contains { type.conforms(to: $0) })
    }

    func testOpusFileIsDecodedAndPassedToTranscription() async throws {
        let url = try makeOpusFile()
        var receivedSamples: [Float] = []
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults(),
            transcriptionRunner: { samples, _, _, _, _, _, _, _ in
                receivedSamples = samples
                return TranscriptionResult(
                    text: "Decoded Opus audio",
                    detectedLanguage: "en",
                    duration: Double(samples.count) / 16000,
                    processingTime: 0.1,
                    engineUsed: "test",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true },
            // The fixture is a tone.
            speechRegionDetector: WholeRecordingSpeechDetector()
        )

        viewModel.addFiles([url, url])
        XCTAssertEqual(viewModel.files.count, 1)
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        // Two seconds at 16 kHz, allowing for codec priming and resampling.
        XCTAssertEqual(Double(receivedSamples.count), 32000, accuracy: 320)
        XCTAssertTrue(receivedSamples.allSatisfy(\.isFinite))
        XCTAssertGreaterThan(receivedSamples.map { abs($0) }.max() ?? 0, 0.05)
        XCTAssertEqual(viewModel.files.first?.result?.text, "Decoded Opus audio")
    }

    // MARK: - Speech only (#2238)

    /// Transcribes a 60 s file whose engine labels one segment in each kept part.
    private func transcribedFile(
        detector: any SpeechRegionDetecting
    ) async throws -> (item: FileTranscriptionViewModel.FileItem, engineDurations: [Double]) {
        var engineDurations: [Double] = []
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults(),
            audioSamplesLoader: { _, _, _ in [Float](repeating: 0.1, count: 60 * 16_000) },
            transcriptionRunner: { samples, _, _, _, _, _, _, _ in
                engineDurations.append(Double(samples.count) / 16_000)
                return TranscriptionResult(
                    text: "First part. Second part.",
                    detectedLanguage: "en",
                    duration: Double(samples.count) / 16_000,
                    processingTime: 0.1,
                    engineUsed: "test",
                    segments: [
                        TranscriptionSegment(text: "First part.", start: 1, end: 9, speakerLabel: "A"),
                        TranscriptionSegment(text: "Second part.", start: 11.5, end: 14.5, speakerLabel: "B"),
                    ],
                    words: [TranscriptionWord(text: "Second", start: 11.5, end: 12)]
                )
            },
            engineReadinessChecker: { _ in true },
            speechRegionDetector: detector
        )
        viewModel.addFiles([makeTemporaryFile(named: "interview.wav")])
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)
        return (try XCTUnwrap(viewModel.files.first), engineDurations)
    }

    func testEngineGetsOnlySpeechAndTimesStayOnTheFilesTimeline() async throws {
        let (item, engineDurations) = try await transcribedFile(
            detector: FixedSpeechDetector(regions: [10...20, 40...45])
        )

        XCTAssertEqual(engineDurations, [15.5])
        let result = try XCTUnwrap(item.result)
        XCTAssertEqual(result.duration, 60)
        XCTAssertEqual(result.segments.map(\.start), [11, 41])
        XCTAssertEqual(result.segments.map(\.end), [19, 44])
        XCTAssertEqual(result.segments.map(\.speakerLabel), ["A", "B"])
        XCTAssertEqual(result.words, [TranscriptionWord(text: "Second", start: 41, end: 41.5)])
        let subtitles = SubtitleExporter.exportSRT(segments: result.segments)
        XCTAssertTrue(subtitles.contains("00:00:11,000 --> 00:00:19,000"), subtitles)
        XCTAssertTrue(subtitles.contains("00:00:41,000 --> 00:00:44,000"), subtitles)
    }

    func testFileWithoutSpeechIsDoneWithoutTextAndSkipsTheEngine() async throws {
        let (item, engineDurations) = try await transcribedFile(detector: FixedSpeechDetector(regions: []))

        XCTAssertEqual(engineDurations, [])
        XCTAssertEqual(item.state, .done)
        XCTAssertTrue(item.hasEmptyTranscript)
        XCTAssertEqual(item.result?.duration, 60)
    }

    func testWholeFileIsTranscribedWhenSpeechDetectionFails() async throws {
        let (item, engineDurations) = try await transcribedFile(detector: FailingSpeechDetector())

        XCTAssertEqual(engineDurations, [60])
        XCTAssertEqual(item.result?.segments.map(\.start), [1, 11.5])
    }

    /// Results only appear on the page, so VoiceOver users hear failures and the end of the batch.
    func testBatchAnnouncesFailuresAndResultForVoiceOver() async throws {
        final class Announcements {
            var items: [(message: String, isUrgent: Bool)] = []
        }
        struct TranscriptionFailure: LocalizedError {
            var errorDescription: String? { "Engine unavailable" }
        }
        let announcements = Announcements()
        let announcer = AccessibilityAnnouncementService()
        announcer.isVoiceOverEnabled = { true }
        announcer.post = { message, isUrgent in
            announcements.items.append((message, isUrgent))
        }
        let goodURL = makeTemporaryFile(named: "interview.wav")
        let badURL = makeTemporaryFile(named: "broken.wav")
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults(),
            audioSamplesLoader: { url, _, _ in
                url.lastPathComponent == "broken.wav" ? [1] : [0]
            },
            transcriptionRunner: { samples, _, _, _, _, _, _, _ in
                guard samples == [0] else { throw TranscriptionFailure() }
                return TranscriptionResult(
                    text: "Hello",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: "test",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true },
            accessibilityAnnouncementService: announcer
        )

        viewModel.addFiles([goodURL, badURL])
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertEqual(announcements.items.count, 2)
        let failure = try XCTUnwrap(announcements.items.first)
        XCTAssertTrue(failure.message.contains("broken.wav"))
        XCTAssertTrue(failure.message.contains("Engine unavailable"))
        XCTAssertTrue(failure.isUrgent)
        // The summary names how many of the two files succeeded and failed.
        let summary = try XCTUnwrap(announcements.items.last)
        XCTAssertTrue(summary.message.contains("1"))
        XCTAssertTrue(summary.message.contains("2"))
        XCTAssertFalse(summary.isUrgent)
    }

    func testOpusDecodingHonorsProgressCancellation() async throws {
        let url = try makeOpusFile()
        do {
            _ = try await AudioFileService().loadAudioSamples(from: url) { _ in false }
            XCTFail("Opus decoding should stop when the progress handler cancels")
        } catch is CancellationError {
            // The existing conversion path must preserve cancellation.
        }
    }

    func testInvalidOpusFileReportsDecodingError() async throws {
        let url = makeTemporaryFile(named: "invalid.opus")
        try Data("This is not an Opus stream".utf8).write(to: url)

        do {
            _ = try await AudioFileService().loadAudioSamples(from: url)
            XCTFail("Invalid Opus data must fail conversion")
        } catch AudioFileService.AudioFileError.unsupportedFormat {
            XCTFail("The extension must be accepted before validating the audio")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    private func makeOpusFile() throws -> URL {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("Native Ogg Opus decoding requires macOS 15.4 or later")
        }
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Audio/tone.opus")
        let url = makeTemporaryDirectory().appendingPathComponent("voice-message.OPUS")
        try FileManager.default.copyItem(at: fixture, to: url)
        return url
    }

    func testFinderTranscriptionServiceRejectsSelectionWithoutSupportedMedia() {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.writeObjects([makeTemporaryFile(named: "notes.txt") as NSURL])

        var didEnqueue = false
        var didPresent = false
        let service = FinderTranscriptionService(
            enqueueFiles: { _ in didEnqueue = true },
            presentFileTranscription: { didPresent = true }
        )

        let error = service.handle(pasteboard)

        XCTAssertEqual(error, "No supported audio or video files were selected.")
        XCTAssertFalse(didEnqueue)
        XCTAssertFalse(didPresent)
    }

    func testKeepsItsEngineWhileThePluginIsGone() async throws {
        let previousPluginManager = PluginManager.shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer {
            PluginManager.shared = previousPluginManager
            TestSupport.remove(appSupportDirectory)
        }
        let defaults = try makeDefaults()
        defaults.set("updating-engine", forKey: UserDefaultsKeys.fileTranscriptionEngine)
        defaults.set("updating-model", forKey: UserDefaultsKeys.fileTranscriptionModel)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        var capturedEngineOverrideId: String?
        var capturedModelOverrideId: String?

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            audioSamplesLoader: { _, _, _ in [0.1, -0.1] },
            transcriptionRunner: { _, _, _, engineOverrideId, cloudModelOverride, _, _, _ in
                capturedEngineOverrideId = engineOverrideId
                capturedModelOverrideId = cloudModelOverride
                return TranscriptionResult(
                    text: "Default engine text",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )
        viewModel.observePluginManager()
        PluginManager.shared.loadedPlugins = []
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        viewModel.addFiles([makeTemporaryFile(named: "plugin-update.wav")])
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertEqual(viewModel.selectedEngine, "updating-engine")
        XCTAssertEqual(viewModel.selectedModel, "updating-model")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.fileTranscriptionEngine), "updating-engine")
        XCTAssertNil(viewModel.engineChoice)
        XCTAssertNil(viewModel.modelChoice)
        // Files go to the default engine without the missing engine's model.
        XCTAssertEqual(viewModel.files.first?.result?.text, "Default engine text")
        XCTAssertNil(capturedEngineOverrideId)
        XCTAssertNil(capturedModelOverrideId)
    }

    func testModelDroppedByAnUpdateNoLongerApplies() async throws {
        try registerEngines(["updated-engine"])
        let defaults = try makeDefaults()
        defaults.set("updated-engine", forKey: UserDefaultsKeys.fileTranscriptionEngine)
        defaults.set("dropped-model", forKey: UserDefaultsKeys.fileTranscriptionModel)
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults
        )
        viewModel.observePluginManager()

        PluginManager.shared.loadedPlugins = [loadedPlugin(
            for: FileTranscriptionModelListPlugin(providerId: "updated-engine", modelIDs: ["new-model"]),
            appSupportDirectory: FileManager.default.temporaryDirectory
        )]
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertEqual(viewModel.selectedEngine, "updated-engine")
        XCTAssertNil(viewModel.selectedModel)
    }

    func testImportedPluginMediaCanBeAddedToTranscriptionQueue() throws {
        let previousPluginManager = PluginManager.shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer {
            PluginManager.shared = previousPluginManager
            TestSupport.remove(appSupportDirectory)
        }

        let downloadedFile = makeTemporaryFile(named: "downloaded-web-link.m4a")
        let plugin = FileTranscriptionMediaImportPlugin(downloadedFile: downloadedFile)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults()
        )

        let accepted = viewModel.enqueueImportedMedia(
            PluginImportedMedia(
                localFileURL: downloadedFile,
                displayName: "Downloaded episode",
                cleanupToken: "cleanup"
            ),
            from: plugin
        )

        XCTAssertTrue(accepted)
        XCTAssertEqual(viewModel.files.map(\.url), [downloadedFile])
        XCTAssertEqual(viewModel.files.map(\.fileName), ["Downloaded episode"])
    }

    func testImportedPluginMediaRejectsUnsupportedFile() throws {
        let previousPluginManager = PluginManager.shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer {
            PluginManager.shared = previousPluginManager
            TestSupport.remove(appSupportDirectory)
        }

        let unsupportedFile = makeTemporaryFile(named: "downloaded-web-link.txt")
        let plugin = FileTranscriptionMediaImportPlugin(downloadedFile: unsupportedFile)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults()
        )

        let accepted = viewModel.enqueueImportedMedia(
            PluginImportedMedia(localFileURL: unsupportedFile),
            from: plugin
        )

        XCTAssertFalse(accepted)
        XCTAssertTrue(viewModel.files.isEmpty)
    }

    func testImportedPluginMediaRejectsDirectoryWithSupportedExtension() throws {
        let directory = makeTemporaryDirectory()
            .appendingPathComponent("downloaded-web-link.m4a", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let plugin = FileTranscriptionMediaImportPlugin(downloadedFile: directory)
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults()
        )

        let accepted = viewModel.enqueueImportedMedia(
            PluginImportedMedia(localFileURL: directory),
            from: plugin
        )

        XCTAssertFalse(accepted)
        XCTAssertTrue(viewModel.files.isEmpty)
    }

    func testHostServicesRetainsOriginatingMediaImporterForCleanup() async throws {
        let previousPluginManager = PluginManager.shared
        let previousViewModel = FileTranscriptionViewModel._shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer {
            PluginManager.shared = previousPluginManager
            FileTranscriptionViewModel._shared = previousViewModel
            TestSupport.remove(appSupportDirectory)
        }

        let downloadedFile = makeTemporaryFile(named: "downloaded-web-link.m4a")
        let firstImporter = FileTranscriptionMediaImportPlugin(
            mediaImportId: "first-importer",
            downloadedFile: downloadedFile
        )
        let secondImporter = FileTranscriptionMediaImportPlugin(
            mediaImportId: "second-importer",
            downloadedFile: downloadedFile
        )
        let plugin = MultipleFileTranscriptionMediaImportPlugin(
            importers: [firstImporter, secondImporter]
        )
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: MultipleFileTranscriptionMediaImportPlugin.pluginId,
                    name: "Multiple Media Import",
                    version: "1.0.0",
                    principalClass: "MultipleFileTranscriptionMediaImportPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        PluginManager.shared = pluginManager

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults()
        )
        FileTranscriptionViewModel._shared = viewModel
        let host = HostServicesImpl(
            pluginId: MultipleFileTranscriptionMediaImportPlugin.pluginId,
            eventBus: FileTranscriptionTestEventBus(),
            ruleNamesProvider: { [] }
        )

        let media = PluginImportedMedia(localFileURL: downloadedFile, cleanupToken: "cleanup")
        let accepted = await host.enqueueImportedMediaForTranscription(
            media,
            fromMediaImporterId: secondImporter.mediaImportId
        )

        XCTAssertTrue(accepted)
        XCTAssertEqual(viewModel.files.first?.mediaImporter?.mediaImportId, "second-importer")

        viewModel.reset()
        try await waitUntil {
            secondImporter.removedMedia == [media]
        }
        XCTAssertTrue(firstImporter.removedMedia.isEmpty)
    }

    func testImportedPluginMediaRejectsDuplicateQueueItem() throws {
        let previousPluginManager = PluginManager.shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer {
            PluginManager.shared = previousPluginManager
            TestSupport.remove(appSupportDirectory)
        }

        let downloadedFile = makeTemporaryFile(named: "downloaded-web-link.m4a")
        let plugin = FileTranscriptionMediaImportPlugin(downloadedFile: downloadedFile)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults()
        )

        let imported = PluginImportedMedia(localFileURL: downloadedFile)
        XCTAssertTrue(viewModel.enqueueImportedMedia(imported, from: plugin))
        XCTAssertFalse(viewModel.enqueueImportedMedia(imported, from: plugin))

        XCTAssertEqual(viewModel.files.count, 1)
    }

    func testEngineSwitchPreservesFullLanguageSelectionAndPersistence() throws {
        let previousPluginManager = PluginManager.shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer {
            PluginManager.shared = previousPluginManager
            TestSupport.remove(appSupportDirectory)
        }

        let soniox = FileTranscriptionLanguageSelectionPlugin(
            providerId: "soniox",
            providerDisplayName: "Soniox",
            supportedLanguages: ["es", "en", "uk"]
        )
        let assemblyAI = FileTranscriptionLanguageSelectionPlugin(
            providerId: "assemblyai",
            providerDisplayName: "AssemblyAI",
            supportedLanguages: ["es", "en"]
        )
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            loadedPlugin(for: soniox, appSupportDirectory: appSupportDirectory),
            loadedPlugin(for: assemblyAI, appSupportDirectory: appSupportDirectory),
        ]

        let defaults = try makeDefaults()
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults
        )
        let fullSelection = LanguageSelection.hints(["es", "en", "uk"])

        viewModel.selectedEngine = soniox.providerId
        viewModel.languageSelection = fullSelection
        viewModel.selectedEngine = assemblyAI.providerId

        XCTAssertEqual(viewModel.languageSelection, fullSelection)
        XCTAssertEqual(
            LanguageSelection(
                storedValue: defaults.string(forKey: UserDefaultsKeys.fileTranscriptionLanguage),
                nilBehavior: .auto
            ),
            fullSelection
        )

        viewModel.selectedEngine = soniox.providerId

        XCTAssertEqual(viewModel.languageSelection, fullSelection)
    }

    func testFileTranscriptionCanStartWithPrepareableAppleSpeechCatalog() async throws {
        let previousPluginManager = PluginManager.shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer {
            PluginManager.shared = previousPluginManager
            TestSupport.remove(appSupportDirectory)
        }

        let plugin = FileTranscriptionAppleSpeechCatalogPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: AppleSpeechModelSelection.manifestId,
                    name: "Apple Speech",
                    version: "1.0.0",
                    principalClass: "FileTranscriptionAppleSpeechCatalogPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "apple-speech-first-use.wav")
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults
        )

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = AppleSpeechModelSelection.providerId

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertTrue(viewModel.canTranscribe)
    }

    func testTranscribeAllUsesFileTranscriptionEngineAndModelOverrides() async throws {
        try registerEngines(["parakeet"])
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "last-dictation-recovery.wav")
        var capturedLanguageSelection: LanguageSelection?
        var capturedTask: TranscriptionTask?
        var capturedEngineOverrideId: String?
        var capturedModelOverrideId: String?

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            audioSamplesLoader: { url, _, _ in
                XCTAssertEqual(url, fileURL)
                return [0.1, -0.1]
            },
            transcriptionRunner: { samples, languageSelection, task, engineOverrideId, cloudModelOverride, _, _, _ in
                XCTAssertEqual(samples, [0.1, -0.1])
                capturedLanguageSelection = languageSelection
                capturedTask = task
                capturedEngineOverrideId = engineOverrideId
                capturedModelOverrideId = cloudModelOverride
                return TranscriptionResult(
                    text: "Recovered text",
                    detectedLanguage: "de",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { engineId in
                engineId == "parakeet"
            }
        )

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "parakeet"
        viewModel.selectedModel = "parakeet-large"
        viewModel.languageSelection = .hints(["de", "en"])
        viewModel.selectedTask = .translate

        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertEqual(capturedLanguageSelection, .hints(["de", "en"]))
        XCTAssertEqual(capturedTask, .translate)
        XCTAssertEqual(capturedEngineOverrideId, "parakeet")
        XCTAssertEqual(capturedModelOverrideId, "parakeet-large")
        XCTAssertEqual(viewModel.files.first?.state, .done)
        XCTAssertEqual(viewModel.files.first?.result?.text, "Recovered text")
    }

    func testCancellingWhileTheSpeakerRecordIsAddedRemovesThatRecord() async throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "meeting.wav")
        let addedID = UUID()
        var removedIDs: [UUID] = []

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            detectsSpeakers: true,
            audioSamplesLoader: { _, _, _ in [0.1, -0.1] },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                TranscriptionResult(
                    text: "Meeting text",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )
        viewModel.speakerRecordIntake = { [unowned viewModel] _ in
            viewModel.cancelTranscription()
            return addedID
        }
        viewModel.speakerRecordRemoval = { removedIDs.append($0) }
        viewModel.selectedEngine = "parakeet"

        viewModel.addFiles([fileURL])
        viewModel.transcribeAll()
        for _ in 0..<50 where viewModel.batchState == .processing {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(removedIDs, [addedID])
        XCTAssertEqual(viewModel.files.first?.state, .cancelled)
        XCTAssertNil(viewModel.files.first?.historyRecordID)
    }

    /// Issue #1558: when the Speakers page cannot add a transcribed file to
    /// History, for example because Premium expired meanwhile, the file must
    /// fail so it can be tried again instead of ending as done.
    func testAFileTheSpeakersPageCouldNotSaveFailsAndCanBeRetried() async throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "meeting.wav")
        var transcriptions = 0
        var intakeResults: [UUID?] = [nil, UUID()]

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            detectsSpeakers: true,
            audioSamplesLoader: { _, _, _ in [0.1, -0.1] },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                transcriptions += 1
                return TranscriptionResult(
                    text: "Meeting text",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )
        viewModel.speakerRecordIntake = { _ in intakeResults.removeFirst() }
        viewModel.selectedEngine = "parakeet"

        viewModel.addFiles([fileURL])
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        let failed = try XCTUnwrap(viewModel.files.first)
        XCTAssertEqual(failed.state, .error)
        XCTAssertEqual(failed.errorMessage, String(localized: "speakers.page.file.notSaved"))
        XCTAssertNil(failed.historyRecordID)

        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertEqual(viewModel.files.first?.state, .done)
        XCTAssertNotNil(viewModel.files.first?.historyRecordID)
        XCTAssertEqual(transcriptions, 2)
        XCTAssertTrue(intakeResults.isEmpty)
    }

    /// Issue #2238: a speaker record without text would have its audio transcribed again
    /// for timestamps, so a file without speech gets none.
    func testFileWithoutSpeechOnTheSpeakersPageGetsNoSpeakerRecord() async throws {
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: try makeDefaults(),
            detectsSpeakers: true,
            audioSamplesLoader: { _, _, _ in [Float](repeating: 0.1, count: 16_000) },
            transcriptionRunner: { _, _, _, _, _, _, _, _ in
                XCTFail("A file without speech reached the engine")
                throw CancellationError()
            },
            engineReadinessChecker: { _ in true },
            speechRegionDetector: FixedSpeechDetector(regions: [])
        )
        viewModel.speakerRecordIntake = { _ in
            XCTFail("A file without speech was added for speaker detection")
            return nil
        }
        viewModel.addFiles([makeTemporaryFile(named: "typing.wav")])
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)
        // Done, so another batch leaves it alone.
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        let item = try XCTUnwrap(viewModel.files.first)
        XCTAssertEqual(item.state, .done)
        XCTAssertTrue(item.hasNoSpeech)
        XCTAssertNil(item.errorMessage)
        XCTAssertNil(item.historyRecordID)
    }

    func testTranscribePendingLeavesFailedFilesAlone() async throws {
        let defaults = try makeDefaults()
        let failingURL = makeTemporaryFile(named: "failing.wav")
        let laterURL = makeTemporaryFile(named: "later.wav")
        var transcribedURLs: [URL] = []

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            audioSamplesLoader: { url, _, _ in
                transcribedURLs.append(url)
                if url == failingURL { throw CocoaError(.fileReadCorruptFile) }
                return [0.1, -0.1]
            },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                TranscriptionResult(
                    text: "Later text",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )
        viewModel.selectedEngine = "parakeet"

        viewModel.addFiles([failingURL])
        viewModel.transcribePending()
        try await waitForBatchToFinish(viewModel)
        XCTAssertEqual(viewModel.files.first?.state, .error)

        viewModel.addFiles([laterURL])
        viewModel.transcribePending()
        try await waitForBatchToFinish(viewModel)

        XCTAssertEqual(transcribedURLs, [failingURL, laterURL])
        XCTAssertEqual(viewModel.files.map(\.state), [.error, .done])
    }

    func testTranscribeAllWritesDictatedDictionaryAddresses() async throws {
        try registerEngines(["whisper"])
        let dictionaryService = makeDictionaryService()
        dictionaryService.addEntry(type: .term, original: "anna@examplelabs.com")

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: dictionaryService,
            defaults: try makeDefaults(),
            audioSamplesLoader: { _, _, _ in [0.1, -0.1] },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                TranscriptionResult(
                    text: "Mail Anna at Example Labs dot com.",
                    detectedLanguage: "en",
                    duration: 2,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: [TranscriptionSegment(text: "Mail Anna at Example Labs dot com.", start: 0, end: 2)]
                )
            },
            engineReadinessChecker: { _ in true }
        )

        viewModel.addFiles([makeTemporaryFile(named: "spoken-address.wav")])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        let result = try XCTUnwrap(viewModel.files.first?.result)
        XCTAssertEqual(result.text, "Mail anna@examplelabs.com.")
        XCTAssertEqual(result.segments.map(\.text), ["Mail anna@examplelabs.com."])
    }

    func testTranscribeAllAppliesDictionaryCorrectionsToTextAndSegmentsPreservingMetadata() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "corrected-transcript.wav")
        let dictionaryService = makeDictionaryService()
        dictionaryService.addEntry(type: .correction, original: "teh", replacement: "the")
        dictionaryService.addEntry(type: .correction, original: "cross segment", replacement: "joined")

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: dictionaryService,
            defaults: defaults,
            audioSamplesLoader: { _, _, _ in [0.1, -0.1] },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                TranscriptionResult(
                    text: "teh cross segment",
                    detectedLanguage: "en",
                    duration: 4.5,
                    processingTime: 0.25,
                    engineUsed: engineOverrideId ?? "default",
                    segments: [
                        TranscriptionSegment(
                            text: "teh cross",
                            start: 0.25,
                            end: 2,
                            speakerLabel: "Speaker 1",
                            speakerConfidence: 0.9
                        ),
                        TranscriptionSegment(
                            text: "segment",
                            start: 2,
                            end: 4.25,
                            speakerLabel: "Speaker 2",
                            speakerConfidence: 0.8
                        )
                    ]
                )
            },
            engineReadinessChecker: { _ in true }
        )

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        let result = try XCTUnwrap(viewModel.files.first?.result)
        XCTAssertEqual(result.text, "the joined")
        XCTAssertEqual(result.detectedLanguage, "en")
        XCTAssertEqual(result.duration, 4.5)
        XCTAssertEqual(result.processingTime, 0.25)
        XCTAssertEqual(result.engineUsed, "whisper")
        XCTAssertEqual(result.segments.map(\.text), ["the cross", "segment"])
        XCTAssertEqual(result.segments.map(\.start), [0.25, 2])
        XCTAssertEqual(result.segments.map(\.end), [2, 4.25])
        XCTAssertEqual(result.segments.map(\.speakerLabel), ["Speaker 1", "Speaker 2"])
        XCTAssertEqual(result.segments.map(\.speakerConfidence), [0.9, 0.8])
        XCTAssertEqual(dictionaryService.corrections.map(\.usageCount), [1, 1])
        XCTAssertEqual(
            SubtitleExporter.exportContent(for: result, format: .vtt),
            "WEBVTT\n\n1\n00:00:00.250 --> 00:00:02.000\nSpeaker 1: the cross\n\n2\n00:00:02.000 --> 00:00:04.250\nSpeaker 2: segment\n"
        )
    }

    func testAutoSaveWritesTranscriptNextToTheOriginalWithoutReplacingAFile() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "lecture.m4a")
        let folder = fileURL.deletingLastPathComponent()
        let existingURL = folder.appendingPathComponent("lecture.txt")
        try "keep me".write(to: existingURL, atomically: true, encoding: .utf8)
        let viewModel = makeAutoSaveViewModel(defaults: defaults, text: "Lecture transcript")
        viewModel.autoSaveTranscripts = true
        viewModel.autoSaveFormat = .plainText

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        let savedURL = folder.appendingPathComponent("lecture 2.txt")
        XCTAssertEqual(viewModel.files.first?.autoSavedURL?.standardizedFileURL, savedURL.standardizedFileURL)
        XCTAssertNil(viewModel.files.first?.autoSaveErrorMessage)
        XCTAssertEqual(try String(contentsOf: savedURL, encoding: .utf8), "Lecture transcript\n")
        XCTAssertEqual(try String(contentsOf: existingURL, encoding: .utf8), "keep me")
    }

    func testAutoSaveWritesMarkdownToTheChosenFolder() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "podcast.mp3")
        let outputFolder = makeTemporaryDirectory()
        let viewModel = makeAutoSaveViewModel(
            defaults: defaults,
            text: "Podcast transcript",
            transcriptFolderPicker: { outputFolder }
        )
        viewModel.autoSaveTranscripts = true
        viewModel.autoSaveFormat = .markdown
        viewModel.chooseAutoSaveFolder()

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        let savedURL = outputFolder.appendingPathComponent("podcast.md")
        let content = try String(contentsOf: savedURL, encoding: .utf8)
        XCTAssertTrue(content.hasPrefix("---\n"))
        XCTAssertTrue(content.hasSuffix("# Transcription: podcast.mp3\n\nPodcast transcript\n"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fileURL.deletingLastPathComponent().appendingPathComponent("podcast.md").path
        ))

        let reloaded = makeAutoSaveViewModel(defaults: defaults, text: "")
        XCTAssertTrue(reloaded.autoSaveTranscripts)
        XCTAssertEqual(reloaded.autoSaveFormat, .markdown)
        XCTAssertEqual(
            reloaded.autoSaveFolderPath.map { URL(fileURLWithPath: $0).standardizedFileURL },
            outputFolder.standardizedFileURL
        )
        reloaded.clearAutoSaveFolder()
        XCTAssertNil(reloaded.autoSaveFolderPath)
    }

    func testAutoSaveReportsAChosenFolderThatCannotBeFound() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        defaults.set(Data("not a bookmark".utf8), forKey: UserDefaultsKeys.fileTranscriptionAutoSaveFolderBookmark)
        let fileURL = makeTemporaryFile(named: "interview.wav")
        var announcements: [(message: String, isUrgent: Bool)] = []
        let announcer = AccessibilityAnnouncementService()
        announcer.isVoiceOverEnabled = { true }
        announcer.post = { message, isUrgent in announcements.append((message, isUrgent)) }
        let viewModel = makeAutoSaveViewModel(
            defaults: defaults,
            text: "Interview transcript",
            accessibilityAnnouncementService: announcer
        )
        viewModel.autoSaveTranscripts = true

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertNil(viewModel.files.first?.autoSavedURL)
        XCTAssertNotNil(viewModel.files.first?.autoSaveErrorMessage)
        // VoiceOver users hear the failure, not only see the caption.
        XCTAssertTrue(announcements.contains { $0.message.contains("interview.wav") && $0.isUrgent })
        let folderContents = try FileManager.default.contentsOfDirectory(atPath: fileURL.deletingLastPathComponent().path)
        XCTAssertEqual(folderContents, ["interview.wav"])
    }

    func testFileJobAutomationsReceiveTheTranscriptAndShapeTheAutoSavedFile() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "dipper-call.m4a")
        let automation = RecordingFileJobAutomation(replacement: "Processed by a plugin\n")
        let viewModel = makeAutoSaveViewModel(
            defaults: defaults,
            text: "Call transcript",
            fileJobAutomationPipeline: FileJobAutomationPipeline(automationsProvider: { [automation] })
        )
        viewModel.autoSaveTranscripts = true
        viewModel.autoSaveFormat = .plainText

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        let context = try XCTUnwrap(automation.receivedContext)
        XCTAssertEqual(context.jobKind, .fileTranscription)
        XCTAssertEqual(context.sourceFilePath, fileURL.path)
        XCTAssertEqual(context.sourceFileName, "dipper-call.m4a")
        XCTAssertEqual(context.transcriptText, "Call transcript")
        XCTAssertEqual(context.engineId, "whisper")
        XCTAssertEqual(context.outputFormat, "txt")
        XCTAssertEqual(automation.receivedArtifact?.content, "Call transcript\n")
        let savedURL = try XCTUnwrap(viewModel.files.first?.autoSavedURL)
        XCTAssertEqual(try String(contentsOf: savedURL, encoding: .utf8), "Processed by a plugin\n")
    }

    func testAutoSaveKeepsTheFormatThePluginsReceivedWhenThePickerChanges() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "standup.wav")
        let automation = RecordingFileJobAutomation(replacement: "# Processed\n")
        let viewModel = makeAutoSaveViewModel(
            defaults: defaults,
            text: "Standup transcript",
            fileJobAutomationPipeline: FileJobAutomationPipeline(automationsProvider: { [automation] })
        )
        automation.onProcess = { viewModel.autoSaveFormat = .srt }
        viewModel.autoSaveTranscripts = true
        viewModel.autoSaveFormat = .markdown

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertEqual(viewModel.autoSaveFormat, .srt)
        let savedURL = try XCTUnwrap(viewModel.files.first?.autoSavedURL)
        XCTAssertEqual(savedURL.pathExtension, "md")
        XCTAssertEqual(try String(contentsOf: savedURL, encoding: .utf8), "# Processed\n")
    }

    func testABatchStartedAfterAResetIsNotEndedByTheOldOne() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        let automation = RecordingFileJobAutomation(replacement: "")
        let viewModel = makeAutoSaveViewModel(
            defaults: defaults,
            text: "Transcript",
            fileJobAutomationPipeline: FileJobAutomationPipeline(automationsProvider: { [automation] })
        )
        let secondFile = makeTemporaryFile(named: "second.wav")
        var didRestart = false
        // While the first batch waits for a plugin, the page is reset and a new batch starts.
        automation.onProcess = {
            guard !didRestart else { return }
            didRestart = true
            viewModel.reset()
            viewModel.addFiles([secondFile])
            viewModel.transcribeAll()
        }

        viewModel.addFiles([makeTemporaryFile(named: "first.wav")])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertTrue(didRestart)
        XCTAssertEqual(viewModel.files.map(\.fileName), ["second.wav"])
        XCTAssertEqual(viewModel.files.first?.state, .done)
    }

    func testAutoSaveIsOffByDefault() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "memo.wav")
        let viewModel = makeAutoSaveViewModel(defaults: defaults, text: "Memo transcript")
        XCTAssertFalse(viewModel.autoSaveTranscripts)

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertNil(viewModel.files.first?.autoSavedURL)
        let folderContents = try FileManager.default.contentsOfDirectory(atPath: fileURL.deletingLastPathComponent().path)
        XCTAssertEqual(folderContents, ["memo.wav"])
    }

    func testAutoSaveSkipsTheSpeakersPage() async throws {
        try registerEngines(["whisper"])
        let defaults = try makeDefaults()
        defaults.set(true, forKey: UserDefaultsKeys.fileTranscriptionAutoSave)
        let fileURL = makeTemporaryFile(named: "panel.wav")
        let viewModel = makeAutoSaveViewModel(defaults: defaults, text: "Panel transcript", detectsSpeakers: true)
        viewModel.speakerRecordIntake = { _ in UUID() }
        XCTAssertTrue(viewModel.autoSaveTranscripts)

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"
        viewModel.transcribeAll()
        try await waitForBatchToFinish(viewModel)

        XCTAssertEqual(viewModel.files.first?.state, .done)
        XCTAssertNil(viewModel.files.first?.autoSavedURL)
        XCTAssertNil(viewModel.files.first?.autoSaveErrorMessage)
        let folderContents = try FileManager.default.contentsOfDirectory(atPath: fileURL.deletingLastPathComponent().path)
        XCTAssertEqual(folderContents, ["panel.wav"])
    }

    func testTranscribeAllExposesLoadingProgressAndElapsedTime() async throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "long-video.mp4")
        let progressReported = AsyncGate()
        let finishLoading = AsyncGate()

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            audioSamplesLoader: { url, onProgress, _ in
                XCTAssertEqual(url, fileURL)
                XCTAssertTrue(onProgress(AudioFileLoadProgress(
                    fraction: 0.25,
                    currentTime: 60,
                    duration: 240
                )))
                await progressReported.open()
                let didFinishLoading = await finishLoading.wait()
                XCTAssertTrue(didFinishLoading, "Timed out waiting for loading gate")
                return [0.1, -0.1]
            },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                TranscriptionResult(
                    text: "Done",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"

        viewModel.transcribeAll()
        let didReportProgress = await progressReported.wait()
        XCTAssertTrue(didReportProgress, "Timed out waiting for loading progress callback")

        let item = try XCTUnwrap(viewModel.files.first)
        XCTAssertEqual(item.phaseDescription, String(localized: "Loading audio \(25)%"))
        XCTAssertNotNil(viewModel.elapsedTime(for: item))

        await finishLoading.open()
        try await waitForBatchToFinish(viewModel)
    }

    func testCancelTranscriptionMarksActiveFileCancelledAndStopsBatch() async throws {
        let defaults = try makeDefaults()
        let firstURL = makeTemporaryFile(named: "large-video.mp4")
        let secondURL = makeTemporaryFile(named: "queued-video.mp4")
        let started = AsyncGate()

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            audioSamplesLoader: { _, _, isCancelled in
                await started.open()
                while !isCancelled() {
                    try await Task.sleep(for: .milliseconds(10))
                }
                throw CancellationError()
            },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                TranscriptionResult(
                    text: "Should not complete",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )

        viewModel.addFiles([firstURL, secondURL])
        viewModel.selectedEngine = "whisper"

        viewModel.transcribeAll()
        let didStart = await started.wait()
        XCTAssertTrue(didStart, "Timed out waiting for cancellation loader start")
        viewModel.cancelTranscription()
        try await waitUntil {
            viewModel.batchState == .cancelled
        }

        XCTAssertEqual(viewModel.files.first?.state, .cancelled)
        XCTAssertEqual(viewModel.files.dropFirst().first?.state, .pending)
        XCTAssertTrue(viewModel.canTranscribe)
    }

    func testRunnerProgressUpdatesActiveFileStatus() async throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "progress-video.mp4")
        let progressReported = AsyncGate()
        let finishRunner = AsyncGate()

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            audioSamplesLoader: { _, _, _ in [0.1, -0.1] },
            transcriptionRunner: { _, _, _, engineOverrideId, _, onProgress, _, _ in
                XCTAssertTrue(onProgress("Partial transcript"))
                await progressReported.open()
                let didFinishRunner = await finishRunner.wait()
                XCTAssertTrue(didFinishRunner, "Timed out waiting for runner gate")
                return TranscriptionResult(
                    text: "Final transcript",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"

        viewModel.transcribeAll()
        let didReportProgress = await progressReported.wait()
        XCTAssertTrue(didReportProgress, "Timed out waiting for transcription progress callback")

        XCTAssertEqual(viewModel.files.first?.phaseDescription, String(localized: "Transcribing"))
        XCTAssertEqual(viewModel.files.first?.progressText, "Partial transcript")
        await finishRunner.open()
        try await waitForBatchToFinish(viewModel)
    }

    func testRunnerSourceProgressUpdatesActiveFileStatus() async throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "source-progress-video.mp4")
        let progressReported = AsyncGate()
        let finishRunner = AsyncGate()

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            audioSamplesLoader: { _, _, _ in [0.1, -0.1] },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, onSourceProgress, _ in
                XCTAssertTrue(onSourceProgress(PluginTranscriptionSourceProgress(
                    processedDuration: 60,
                    totalDuration: 240,
                    previewText: "Minute one"
                )))
                await progressReported.open()
                let didFinishRunner = await finishRunner.wait()
                XCTAssertTrue(didFinishRunner, "Timed out waiting for runner gate")
                return TranscriptionResult(
                    text: "Final transcript",
                    detectedLanguage: "en",
                    duration: 240,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"

        viewModel.transcribeAll()
        let didReportProgress = await progressReported.wait()
        XCTAssertTrue(didReportProgress, "Timed out waiting for source progress callback")

        let item = try XCTUnwrap(viewModel.files.first)
        XCTAssertEqual(item.phaseDescription, String(localized: "Transcribing"))
        XCTAssertEqual(item.progressFraction, 0.25)
        XCTAssertEqual(item.progressText, "Minute one")
        XCTAssertEqual(item.sourceProgress?.processedDuration, 60)
        XCTAssertEqual(item.sourceProgress?.totalDuration, 240)

        await finishRunner.open()
        try await waitForBatchToFinish(viewModel)
    }

    func testExportAllSubtitlesSavesTextOnlyResultAsSingleSRTCue() throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "team-meeting.wav")
        var savedContent: String?
        var savedFormat: TranscriptExportFormat?
        var savedSuggestedName: String?
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFileSaver: { content, format, suggestedName in
                savedContent = content
                savedFormat = format
                savedSuggestedName = suggestedName
                return true
            },
            transcriptFolderPicker: {
                XCTFail("Single-file export should use the save panel path")
                return nil
            }
        )

        viewModel.addFiles([fileURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(
            text: "  Full meeting transcript  ",
            duration: 12.5,
            segments: []
        )

        viewModel.exportAllTranscripts(format: .srt)

        XCTAssertEqual(savedFormat, .srt)
        XCTAssertEqual(savedSuggestedName, "team-meeting")
        XCTAssertEqual(savedContent, "1\n00:00:00,000 --> 00:00:12,500\nFull meeting transcript")
    }

    func testExportAllSubtitlesWritesMultipleTextOnlyVTTFiles() throws {
        let defaults = try makeDefaults()
        let firstURL = makeTemporaryFile(named: "first-call.wav")
        let secondURL = makeTemporaryFile(named: "second-call.wav")
        let exportFolder = makeTemporaryDirectory()
        var folderPickerCalls = 0
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFileSaver: { _, _, _ in
                XCTFail("Multi-file export should use the folder export path")
                return true
            },
            transcriptFolderPicker: {
                folderPickerCalls += 1
                return exportFolder
            }
        )

        viewModel.addFiles([firstURL, secondURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(
            text: "First transcript",
            duration: 1,
            segments: []
        )
        viewModel.files[1].state = .done
        viewModel.files[1].result = makeTranscriptionResult(
            text: "Second transcript",
            duration: 2.25,
            segments: []
        )

        viewModel.exportAllTranscripts(format: .vtt)

        XCTAssertEqual(folderPickerCalls, 1)
        let firstContent = try String(contentsOf: exportFolder.appendingPathComponent("first-call.vtt"))
        let secondContent = try String(contentsOf: exportFolder.appendingPathComponent("second-call.vtt"))
        XCTAssertEqual(firstContent, "WEBVTT\n\n1\n00:00:00.000 --> 00:00:01.000\nFirst transcript\n")
        XCTAssertEqual(secondContent, "WEBVTT\n\n1\n00:00:00.000 --> 00:00:02.250\nSecond transcript\n")
    }

    func testExportSubtitlesPreservesTimestampedSegments() throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "captioned.wav")
        var savedContent: String?
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFileSaver: { content, _, _ in
                savedContent = content
                return true
            }
        )

        viewModel.addFiles([fileURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(
            text: "Fallback text should not be used",
            duration: 60,
            segments: [
                TranscriptionSegment(text: "First segment", start: 0.25, end: 1.5),
                TranscriptionSegment(text: "Second segment", start: 1.5, end: 2.75)
            ]
        )
        let item = try XCTUnwrap(viewModel.files.first)

        viewModel.exportTranscript(for: item, format: .vtt)

        XCTAssertEqual(
            savedContent,
            "WEBVTT\n\n1\n00:00:00.250 --> 00:00:01.500\nFirst segment\n\n2\n00:00:01.500 --> 00:00:02.750\nSecond segment\n"
        )
    }

    func testExportTranscriptSavesTrimmedPlainText() throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "interview.m4a")
        var savedContent: String?
        var savedFormat: TranscriptExportFormat?
        var savedSuggestedName: String?
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFileSaver: { content, format, suggestedName in
                savedContent = content
                savedFormat = format
                savedSuggestedName = suggestedName
                return true
            }
        )

        viewModel.addFiles([fileURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(text: "  Hello there.\nSecond line.  ", duration: 3)
        let item = try XCTUnwrap(viewModel.files.first)

        viewModel.exportTranscript(for: item, format: .plainText)

        XCTAssertEqual(savedFormat, .plainText)
        XCTAssertEqual(savedSuggestedName, "interview")
        XCTAssertEqual(savedContent, "Hello there.\nSecond line.\n")
    }

    func testExportTranscriptSkipsEmptyText() throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "silence.wav")
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFileSaver: { _, _, _ in
                XCTFail("An empty transcript should not be saved")
                return true
            }
        )

        viewModel.addFiles([fileURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(text: "   ", duration: 3)
        let item = try XCTUnwrap(viewModel.files.first)

        viewModel.exportTranscript(for: item, format: .plainText)
        viewModel.exportTranscript(for: item, format: .markdown)
    }

    func testExportAllTranscriptsWritesMarkdownFilesWithHeader() throws {
        let defaults = try makeDefaults()
        let firstURL = makeTemporaryFile(named: "standup.wav")
        let secondURL = makeTemporaryFile(named: "retro.wav")
        let exportFolder = makeTemporaryDirectory()
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFileSaver: { _, _, _ in
                XCTFail("Multi-file export should use the folder export path")
                return true
            },
            transcriptFolderPicker: { exportFolder }
        )

        viewModel.addFiles([firstURL, secondURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(text: "Standup notes", duration: 1)
        viewModel.files[1].state = .done
        viewModel.files[1].result = makeTranscriptionResult(text: "Retro notes", duration: 1)

        viewModel.exportAllTranscripts(format: .markdown)

        let firstContent = try String(contentsOf: exportFolder.appendingPathComponent("standup.md"))
        let secondContent = try String(contentsOf: exportFolder.appendingPathComponent("retro.md"))
        XCTAssertTrue(firstContent.hasPrefix("---\naudio: "))
        XCTAssertTrue(firstContent.contains("\nengine: \"test\"\n"))
        XCTAssertTrue(firstContent.hasSuffix("# Transcription: standup.wav\n\nStandup notes\n"))
        XCTAssertTrue(secondContent.hasSuffix("# Transcription: retro.wav\n\nRetro notes\n"))
    }

    func testExportAllTranscriptsKeepsFilesWithTheSameName() throws {
        let defaults = try makeDefaults()
        let firstURL = makeTemporaryFile(named: "meeting.wav")
        let secondURL = makeTemporaryFile(named: "meeting.mp3")
        let exportFolder = makeTemporaryDirectory()
        let existingURL = exportFolder.appendingPathComponent("meeting.txt")
        try "keep me".write(to: existingURL, atomically: true, encoding: .utf8)
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFolderPicker: { exportFolder }
        )

        viewModel.addFiles([firstURL, secondURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(text: "First meeting", duration: 1)
        viewModel.files[1].state = .done
        viewModel.files[1].result = makeTranscriptionResult(text: "Second meeting", duration: 1)

        viewModel.exportAllTranscripts(format: .plainText)

        XCTAssertEqual(try String(contentsOf: existingURL, encoding: .utf8), "keep me")
        XCTAssertEqual(
            try String(contentsOf: exportFolder.appendingPathComponent("meeting 2.txt"), encoding: .utf8),
            "First meeting\n"
        )
        XCTAssertEqual(
            try String(contentsOf: exportFolder.appendingPathComponent("meeting 3.txt"), encoding: .utf8),
            "Second meeting\n"
        )
    }

    func testExportAllTranscriptsReportsFilesItCouldNotSave() throws {
        let defaults = try makeDefaults()
        let firstURL = makeTemporaryFile(named: "standup.wav")
        let secondURL = makeTemporaryFile(named: "retro.wav")
        let missingFolder = makeTemporaryDirectory().appendingPathComponent("removed", isDirectory: true)
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFolderPicker: { missingFolder }
        )

        viewModel.addFiles([firstURL, secondURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(text: "Standup notes", duration: 1)
        viewModel.files[1].state = .done
        viewModel.files[1].result = makeTranscriptionResult(text: "Retro notes", duration: 1)

        XCTAssertNil(viewModel.exportFailureMessage)
        viewModel.exportAllTranscripts(format: .plainText)

        let message = try XCTUnwrap(viewModel.exportFailureMessage)
        XCTAssertTrue(message.contains("standup.wav"))
        XCTAssertTrue(message.contains("retro.wav"))
    }

    func testExportTranscriptReportsAFileItCouldNotSave() throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "lecture.m4a")
        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            transcriptFileSaver: { _, _, _ in false }
        )

        viewModel.addFiles([fileURL])
        viewModel.files[0].state = .done
        viewModel.files[0].result = makeTranscriptionResult(text: "Lecture notes", duration: 1)
        let item = try XCTUnwrap(viewModel.files.first)

        viewModel.exportTranscript(for: item, format: .markdown)
        XCTAssertTrue(try XCTUnwrap(viewModel.exportFailureMessage).contains("lecture.m4a"))

        // Export All with one finished file saves through the same panel.
        viewModel.exportFailureMessage = nil
        viewModel.exportAllTranscripts(format: .plainText)
        XCTAssertTrue(try XCTUnwrap(viewModel.exportFailureMessage).contains("lecture.m4a"))
    }

    func testTranscriptExporterBuildsMarkdownLikeWatchFolderExports() throws {
        let date = Date(timeIntervalSince1970: 0)
        let result = makeTranscriptionResult(text: "Body text", duration: 1)
        let content = TranscriptExporter.exportContent(
            for: result,
            format: .markdown,
            fileName: "call.mp3",
            engineName: "Parakeet",
            date: date,
            audioPath: "/tmp/call.mp3"
        )
        let watchFolderContent = try WatchFolderExportBuilder.build(
            format: .markdown,
            result: result,
            fileName: "call.mp3",
            engineName: "Parakeet",
            date: date,
            audioPath: "/tmp/call.mp3"
        ).content

        XCTAssertEqual(content, watchFolderContent)
        XCTAssertNil(TranscriptExporter.exportContent(
            for: makeTranscriptionResult(text: "  \n", duration: 1),
            format: .markdown,
            fileName: "call.mp3",
            engineName: "Parakeet",
            date: date
        ))
    }

    func testTextOnlySubtitleExportUsesOneSecondCueForInvalidDuration() {
        let content = SubtitleExporter.exportContent(
            for: makeTranscriptionResult(text: "No duration transcript", duration: .nan),
            format: .srt
        )

        XCTAssertEqual(content, "1\n00:00:00,000 --> 00:00:01,000\nNo duration transcript")
    }

    func testStableProgressPreviewIgnoresDisjointReplacementText() {
        let current = "Basically, Deepgram, Whisper, Speechmatics, and Assembly."
        let candidate = "use Whisper through OpenAI APIs. They are a Mac file size"

        XCTAssertEqual(
            FileTranscriptionViewModel.stableProgressPreviewText(
                current: current,
                candidate: candidate
            ),
            current
        )
    }

    func testStableProgressPreviewAcceptsLongerContinuation() {
        let current = "Basically, Deepgram, Whisper"
        let candidate = "Basically, Deepgram, Whisper, Speechmatics, and Assembly."

        XCTAssertEqual(
            FileTranscriptionViewModel.stableProgressPreviewText(
                current: current,
                candidate: candidate
            ),
            candidate
        )
    }

    func testCancellationDuringAudioLoadingIsNotReportedAsError() async throws {
        let defaults = try makeDefaults()
        let fileURL = makeTemporaryFile(named: "cancel-loading.mp4")

        let viewModel = FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            audioSamplesLoader: { _, onProgress, isCancelled in
                while !isCancelled() {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertFalse(onProgress(AudioFileLoadProgress(
                    fraction: 0.5,
                    currentTime: 30,
                    duration: 60
                )))
                throw CancellationError()
            },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                TranscriptionResult(
                    text: "Should not complete",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )

        viewModel.addFiles([fileURL])
        viewModel.selectedEngine = "whisper"

        viewModel.transcribeAll()
        try await waitUntil {
            viewModel.files.first?.state == .loading
        }
        viewModel.cancelTranscription()
        try await waitUntil {
            viewModel.batchState == .cancelled
        }

        XCTAssertEqual(viewModel.files.first?.state, .cancelled)
        XCTAssertNil(viewModel.files.first?.errorMessage)
    }

    func testRecoveryEngineSelectionSurvivesPluginThatCannotBeResolvedYet() throws {
        // The plugin manager reports no engine for this id (plugins still loading,
        // or a reload in flight). The stored choice must not be erased for it.
        let defaults = try makeDefaults()
        defaults.set("engine-not-loaded-yet", forKey: UserDefaultsKeys.dictationRecoveryEngine)
        defaults.set("some-model", forKey: UserDefaultsKeys.dictationRecoveryModel)
        let store = DictationRecoveryAudioStore(directory: makeTemporaryDirectory())

        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: AudioRecordingService(recoveryAudioStore: store),
            modelManager: ModelManagerService(),
            historyService: HistoryService(appSupportDirectory: makeTemporaryDirectory()),
            audioFileService: AudioFileService(),
            defaults: defaults
        )

        XCTAssertEqual(viewModel.selectedEngine, "engine-not-loaded-yet")
        XCTAssertEqual(viewModel.selectedModel, "some-model")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.dictationRecoveryEngine), "engine-not-loaded-yet")
        XCTAssertNil(viewModel.resolvedEngine, "an unresolved selection degrades to no engine rather than being erased")
        XCTAssertNil(viewModel.automaticFallbackConfiguration(excluding: "groq", task: .transcribe))
    }

    func testReloadPreferencesFromDefaultsPicksUpImportedValues() throws {
        let defaults = try makeDefaults()
        let store = DictationRecoveryAudioStore(directory: makeTemporaryDirectory())
        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: AudioRecordingService(recoveryAudioStore: store),
            modelManager: ModelManagerService(),
            historyService: HistoryService(appSupportDirectory: makeTemporaryDirectory()),
            audioFileService: AudioFileService(),
            defaults: defaults
        )
        XCTAssertFalse(viewModel.hedgeEnabled)
        XCTAssertEqual(viewModel.hedgeThresholdSeconds, 3.0)

        // A settings-backup import writes straight to UserDefaults behind the
        // already-initialized view model.
        defaults.set("imported-engine", forKey: UserDefaultsKeys.dictationRecoveryEngine)
        defaults.set("imported-model", forKey: UserDefaultsKeys.dictationRecoveryModel)
        defaults.set(true, forKey: UserDefaultsKeys.dictationRecoveryAutomaticFallbackEnabled)
        defaults.set(true, forKey: UserDefaultsKeys.dictationRecoveryHedgeEnabled)
        defaults.set(7.5, forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds)
        defaults.set("de", forKey: UserDefaultsKeys.dictationRecoveryLanguage)

        viewModel.reloadPreferencesFromDefaults()

        XCTAssertEqual(viewModel.selectedEngine, "imported-engine")
        XCTAssertEqual(viewModel.selectedModel, "imported-model", "reloading the engine must not reset the imported model")
        XCTAssertTrue(viewModel.automaticFallbackEnabled)
        XCTAssertTrue(viewModel.hedgeEnabled)
        XCTAssertEqual(viewModel.hedgeThresholdSeconds, 7.5)
        XCTAssertEqual(viewModel.automaticHedgeThreshold, 7.5)
        XCTAssertEqual(viewModel.languageSelection, LanguageSelection(storedValue: "de", nilBehavior: .auto))

        defaults.set(1e308, forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds)
        viewModel.reloadPreferencesFromDefaults()
        XCTAssertEqual(viewModel.hedgeThresholdSeconds, 15.0, "a reloaded value is clamped like a stored one")

        let retentionBefore = viewModel.retentionPolicy
        defaults.set(180, forKey: UserDefaultsKeys.dictationRecoveryRetentionDays)
        viewModel.reloadPreferencesFromDefaults()
        XCTAssertEqual(viewModel.retentionPolicy, DictationRecoveryRetentionPolicy.load(from: defaults))
        XCTAssertNotEqual(viewModel.retentionPolicy, retentionBefore, "a retention-only import must reach the view model")
    }

    func testHedgeThresholdIsClampedToTheSupportedRange() throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: UserDefaultsKeys.dictationRecoveryAutomaticFallbackEnabled)
        defaults.set(true, forKey: UserDefaultsKeys.dictationRecoveryHedgeEnabled)
        let store = DictationRecoveryAudioStore(directory: makeTemporaryDirectory())
        func makeViewModel() -> DictationRecoveryViewModel {
            DictationRecoveryViewModel(
                audioRecordingService: AudioRecordingService(recoveryAudioStore: store),
                modelManager: ModelManagerService(),
                historyService: HistoryService(appSupportDirectory: makeTemporaryDirectory()),
                audioFileService: AudioFileService(),
                defaults: defaults
            )
        }

        defaults.set(1e308, forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds)
        XCTAssertEqual(makeViewModel().hedgeThresholdSeconds, 15.0)
        XCTAssertEqual(makeViewModel().automaticHedgeThreshold, 15.0)

        defaults.set(Double.nan, forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds)
        XCTAssertEqual(makeViewModel().hedgeThresholdSeconds, 3.0)

        defaults.set(0.05, forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds)
        XCTAssertEqual(makeViewModel().hedgeThresholdSeconds, 1.0)

        defaults.removeObject(forKey: UserDefaultsKeys.dictationRecoveryHedgeThresholdSeconds)
        XCTAssertEqual(makeViewModel().hedgeThresholdSeconds, 3.0)

        XCTAssertEqual(DictationRecoveryViewModel.clampedHedgeThreshold(-Double.infinity), 3.0)
        XCTAssertEqual(DictationRecoveryViewModel.clampedHedgeThreshold(4.5), 4.5)
    }

    func testRecoveryTranscribeUsesRecoveryEngineAndModelOverrides() async throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: UserDefaultsKeys.saveAudioWithHistory)
        let directory = makeTemporaryDirectory()
        let historyService = HistoryService(appSupportDirectory: makeTemporaryDirectory())
        let store = DictationRecoveryAudioStore(directory: directory)
        store.startNewRecording()
        store.append([0.1])
        let olderRecoveryURL = try XCTUnwrap(store.preserveActiveRecording())
        store.startNewRecording()
        store.append([0.2, -0.2])
        let selectedRecoveryURL = try XCTUnwrap(store.preserveActiveRecording())
        let audioRecordingService = AudioRecordingService(recoveryAudioStore: store)
        var capturedLanguageSelection: LanguageSelection?
        var capturedTask: TranscriptionTask?
        var capturedEngineOverrideId: String?
        var capturedModelOverrideId: String?

        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: audioRecordingService,
            modelManager: ModelManagerService(),
            historyService: historyService,
            audioFileService: AudioFileService(),
            defaults: defaults,
            audioSamplesLoader: { url in
                XCTAssertEqual(url, selectedRecoveryURL)
                return [0.2, -0.2]
            },
            transcriptionRunner: { samples, languageSelection, task, engineOverrideId, cloudModelOverride in
                XCTAssertEqual(samples, [0.2, -0.2])
                capturedLanguageSelection = languageSelection
                capturedTask = task
                capturedEngineOverrideId = engineOverrideId
                capturedModelOverrideId = cloudModelOverride
                return TranscriptionResult(
                    text: "Recovered dictation",
                    detectedLanguage: "de",
                    duration: 2,
                    processingTime: 0.2,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { engineId in
                engineId == "parakeet"
            }
        )

        viewModel.selectedEngine = "parakeet"
        viewModel.selectedModel = "parakeet-large"
        viewModel.languageSelection = .hints(["de", "en"])
        viewModel.selectedTask = .translate
        viewModel.selectedRecoveryID = selectedRecoveryURL.path

        XCTAssertEqual(Set(viewModel.recoveries.map(\.url)), Set([olderRecoveryURL, selectedRecoveryURL]))
        viewModel.transcribe()
        try await waitForRecoveryToSave(viewModel, historyService: historyService)

        XCTAssertEqual(capturedLanguageSelection, .hints(["de", "en"]))
        XCTAssertEqual(capturedTask, .translate)
        XCTAssertEqual(capturedEngineOverrideId, "parakeet")
        XCTAssertEqual(capturedModelOverrideId, "parakeet-large")
        let historyRecord = try XCTUnwrap(historyService.recentRecords.first)
        XCTAssertEqual(historyRecord.rawText, "Recovered dictation")
        XCTAssertEqual(historyRecord.finalText, "Recovered dictation")
        XCTAssertEqual(historyRecord.language, "de")
        XCTAssertEqual(historyRecord.engineUsed, "parakeet")
        XCTAssertNotNil(historyService.audioFileURL(for: historyRecord))
        XCTAssertEqual(viewModel.recoveries.map(\.url), [olderRecoveryURL])
        XCTAssertEqual(audioRecordingService.latestRecoveryRecordingURL, olderRecoveryURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: selectedRecoveryURL.path))
    }

    func testRecoveryTranscribeOmitsHistoryAudioWhenDisabled() async throws {
        let defaults = try makeDefaults()
        defaults.set(false, forKey: UserDefaultsKeys.saveAudioWithHistory)
        let directory = makeTemporaryDirectory()
        let historyService = HistoryService(appSupportDirectory: makeTemporaryDirectory())
        let store = DictationRecoveryAudioStore(directory: directory)
        store.startNewRecording()
        store.append([0.2, -0.2])
        let recoveryURL = try XCTUnwrap(store.preserveActiveRecording())
        let audioRecordingService = AudioRecordingService(recoveryAudioStore: store)
        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: audioRecordingService,
            modelManager: ModelManagerService(),
            historyService: historyService,
            audioFileService: AudioFileService(),
            defaults: defaults,
            audioSamplesLoader: { _ in [0.2, -0.2] },
            transcriptionRunner: { _, _, _, _, _ in
                TranscriptionResult(
                    text: "Recovered without audio",
                    detectedLanguage: "en",
                    duration: 1,
                    processingTime: 0.1,
                    engineUsed: "test",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )

        viewModel.transcribe()
        try await waitForRecoveryToSave(viewModel, historyService: historyService)

        let historyRecord = try XCTUnwrap(historyService.recentRecords.first)
        XCTAssertNil(historyService.audioFileURL(for: historyRecord))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recoveryURL.path))
        XCTAssertTrue(viewModel.recoveries.isEmpty)
    }

    func testRecentSuccessfulRecoverySurvivesRepeatedIncompleteRetriesUntilDiscarded() async throws {
        let defaults = try makeDefaults()
        defaults.set(false, forKey: UserDefaultsKeys.saveAudioWithHistory)
        let historyService = HistoryService(appSupportDirectory: makeTemporaryDirectory())
        let store = DictationRecoveryAudioStore(directory: makeTemporaryDirectory())
        let samples = [Float](repeating: 0.25, count: 40 * 16_000)
        store.startNewRecording()
        store.append(samples)
        let recoveryURL = try XCTUnwrap(store.preserveActiveRecordingResult(successful: true).newlyPreservedURL)
        let originalAudio = try Data(contentsOf: recoveryURL)
        let originalDate = try recoveryURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let audioRecordingService = AudioRecordingService(recoveryAudioStore: store)
        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: audioRecordingService,
            modelManager: ModelManagerService(),
            historyService: historyService,
            audioFileService: AudioFileService(),
            defaults: defaults,
            audioSamplesLoader: { url in
                XCTAssertEqual(url, recoveryURL)
                return samples
            },
            transcriptionRunner: { receivedSamples, _, _, _, _ in
                XCTAssertEqual(receivedSamples.count, 40 * 16_000)
                return TranscriptionResult(
                    text: "Thank you for watching!", detectedLanguage: "en", duration: 40,
                    processingTime: 0.1, engineUsed: "test", segments: []
                )
            },
            engineReadinessChecker: { _ in true }
        )

        for attempt in 1...2 {
            XCTAssertTrue(viewModel.canTranscribe)
            viewModel.transcribe()
            try await waitUntil { historyService.recentRecords.count == attempt }
            XCTAssertEqual(viewModel.selectedRecovery?.state, .idle)
            XCTAssertTrue(viewModel.canTranscribe)
            XCTAssertEqual(audioRecordingService.recoveryRecordingURLs, [recoveryURL])
            XCTAssertEqual(try Data(contentsOf: recoveryURL), originalAudio)
            XCTAssertEqual(
                try recoveryURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                originalDate,
                "Retries must not extend the recording's retention lifetime"
            )
            let historyRecord = try XCTUnwrap(historyService.recentRecords.first)
            XCTAssertNil(historyService.audioFileURL(for: historyRecord))
        }

        viewModel.discardSelectedRecovery()
        XCTAssertTrue(viewModel.recoveries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recoveryURL.path))
    }

    func testRecoveryRetentionPolicyDefaultsToThirtyDaysAndImmediatelyClearsStorage() throws {
        let defaults = try makeDefaults()
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, retentionPolicy: .never)
        store.startNewRecording()
        store.append([0.1])
        let recoveryURL = try XCTUnwrap(store.preserveActiveRecording())
        let audioRecordingService = AudioRecordingService(recoveryAudioStore: store)
        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: audioRecordingService,
            modelManager: ModelManagerService(),
            historyService: HistoryService(appSupportDirectory: makeTemporaryDirectory()),
            audioFileService: AudioFileService(),
            defaults: defaults
        )

        XCTAssertEqual(viewModel.retentionPolicy, .thirtyDays)
        XCTAssertEqual(viewModel.recoveries.map(\.url), [recoveryURL])

        viewModel.retentionPolicy = .immediately

        XCTAssertEqual(
            defaults.integer(forKey: UserDefaultsKeys.dictationRecoveryRetentionDays),
            DictationRecoveryRetentionPolicy.immediately.rawValue
        )
        XCTAssertTrue(viewModel.isRecoveryStorageDisabled)
        XCTAssertTrue(viewModel.recoveries.isEmpty)
        XCTAssertTrue(audioRecordingService.recoveryRecordingURLs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recoveryURL.path))

        store.startNewRecording()
        store.append([0.2])
        XCTAssertNil(store.preserveActiveRecording())
    }

    func testRecoveryDiscardDeletesOnlySelectedRecoveryFile() throws {
        let defaults = try makeDefaults()
        let directory = makeTemporaryDirectory()
        let historyService = HistoryService(appSupportDirectory: makeTemporaryDirectory())
        let store = DictationRecoveryAudioStore(directory: directory)
        store.startNewRecording()
        store.append([0.1])
        let olderRecoveryURL = try XCTUnwrap(store.preserveActiveRecording())
        store.startNewRecording()
        store.append([0.2])
        let newerRecoveryURL = try XCTUnwrap(store.preserveActiveRecording())
        let audioRecordingService = AudioRecordingService(recoveryAudioStore: store)
        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: audioRecordingService,
            modelManager: ModelManagerService(),
            historyService: historyService,
            audioFileService: AudioFileService(),
            defaults: defaults
        )

        viewModel.selectedRecoveryID = olderRecoveryURL.path
        viewModel.discardSelectedRecovery()

        XCTAssertEqual(viewModel.recoveries.map(\.url), [newerRecoveryURL])
        XCTAssertEqual(viewModel.recoveryURL, newerRecoveryURL)
        XCTAssertEqual(audioRecordingService.recoveryRecordingURLs, [newerRecoveryURL])
        XCTAssertEqual(audioRecordingService.latestRecoveryRecordingURL, newerRecoveryURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: olderRecoveryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newerRecoveryURL.path))
    }

    func testRecoveryDiscardAllDeletesEveryRecoveryFile() throws {
        let defaults = try makeDefaults()
        let directory = makeTemporaryDirectory()
        let historyService = HistoryService(appSupportDirectory: makeTemporaryDirectory())
        let store = DictationRecoveryAudioStore(directory: directory)
        store.startNewRecording()
        store.append([0.1])
        let olderRecoveryURL = try XCTUnwrap(store.preserveActiveRecording())
        store.startNewRecording()
        store.append([0.2])
        let newerRecoveryURL = try XCTUnwrap(store.preserveActiveRecording())
        let audioRecordingService = AudioRecordingService(recoveryAudioStore: store)
        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: audioRecordingService,
            modelManager: ModelManagerService(),
            historyService: historyService,
            audioFileService: AudioFileService(),
            defaults: defaults
        )
        XCTAssertEqual(viewModel.recoveries.count, 2)

        viewModel.discardAllRecoveries()

        XCTAssertTrue(viewModel.recoveries.isEmpty)
        XCTAssertNil(viewModel.recoveryURL)
        XCTAssertFalse(viewModel.hasRecovery)
        XCTAssertTrue(audioRecordingService.recoveryRecordingURLs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: olderRecoveryURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: newerRecoveryURL.path))
    }

    func testRecoverySettingsTabRemainsAvailableWithoutRecoveryContent() {
        XCTAssertEqual(SettingsView.availableTab(.dictationRecovery), .dictationRecovery)
        XCTAssertEqual(SettingsView.availableTab(.fileTranscription), .fileTranscription)
        XCTAssertEqual(
            SettingsView.availableTab(.plugin(pluginId: "com.example.player", itemId: "player")),
            .plugin(pluginId: "com.example.player", itemId: "player")
        )
    }

    func testAutomaticRecoveryFallbackAllowsKnownRecoverableErrors() {
        XCTAssertTrue(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: PluginTranscriptionError.rateLimited))
        XCTAssertTrue(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: PluginTranscriptionError.networkError("offline")))
        XCTAssertTrue(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: TranscriptionEngineError.modelNotLoaded))
        XCTAssertTrue(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: TranscriptionEngineError.noEngineSelected))
        XCTAssertTrue(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(
            after: TranscriptionEngineError.engineUnavailable(engineName: "Cloud", reason: "API key missing")
        ))
        XCTAssertTrue(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: URLError(.timedOut)))
    }

    func testAutomaticRecoveryFallbackRejectsKnownNonRecoverableAndUnknownErrors() {
        XCTAssertFalse(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: PluginTranscriptionError.fileTooLarge))
        XCTAssertFalse(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: UnknownTranscriptionError()))
    }

    func testTranscriptionReadinessErrorsHaveDistinctActionableMessages() {
        let errors: [TranscriptionEngineError] = [
            .noEngineSelected,
            .engineUnavailable(engineName: "Cloud", reason: "API key missing"),
            .modelNotLoaded,
            .modelLoadFailed("Downloaded model is missing"),
            .transcriptionFailed("Engine crashed"),
        ]
        let messages = errors.map(\.localizedDescription)

        XCTAssertEqual(Set(messages).count, messages.count)
        XCTAssertTrue(messages.allSatisfy { !$0.isEmpty })
        // The texts are localized, so expectations go through the same catalog lookups.
        let unavailableHint = String(localized: "Check its settings page in the sidebar or choose another engine under Settings > Dictation.")
        XCTAssertEqual(
            TranscriptionEngineError.engineUnavailable(engineName: "Cloud", reason: "API key missing").localizedDescription,
            [String(localized: "\("Cloud") is not available."), "API key missing.", unavailableHint].joined(separator: " ")
        )
        // Reasons from the Japanese and Chinese catalogs already end in "。" and get no extra period.
        XCTAssertEqual(
            TranscriptionEngineError.engineUnavailable(engineName: "Cloud", reason: "ダウンロード済みのモデルがありません。").localizedDescription,
            [String(localized: "\("Cloud") is not available."), "ダウンロード済みのモデルがありません。", unavailableHint].joined(separator: " ")
        )
        XCTAssertEqual(
            TranscriptionEngineError.modelLoadFailed("Downloaded model is missing.").localizedDescription,
            [
                String(localized: "Failed to load the selected model."),
                "Downloaded model is missing.",
                String(localized: "Try again, or choose another model under Settings > Dictation."),
            ].joined(separator: " ")
        )
        XCTAssertEqual(
            TranscriptionEngineError.engineUnavailable(engineName: nil, reason: nil).localizedDescription,
            [
                String(localized: "\(String(localized: "The selected transcription engine")) is not available."),
                unavailableHint,
            ].joined(separator: " ")
        )
        XCTAssertFalse(
            TranscriptionEngineError.noEngineSelected.localizedDescription.contains("Integrations"),
            "The sidebar has no Integrations page; errors must name Discover plugins instead."
        )
    }

    func testTranscriptionErrorsPointToTheSettingsPageThatFixesThem() {
        XCTAssertEqual(DictationViewModel.settingsTab(forTranscriptionError: TranscriptionEngineError.noEngineSelected), .dictation)
        XCTAssertEqual(DictationViewModel.settingsTab(forTranscriptionError: TranscriptionEngineError.modelNotLoaded), .dictation)
        XCTAssertEqual(DictationViewModel.settingsTab(forTranscriptionError: TranscriptionEngineError.modelLoadFailed("x")), .dictation)
        XCTAssertEqual(
            DictationViewModel.settingsTab(
                forTranscriptionError: TranscriptionEngineError.engineUnavailable(engineName: nil, reason: nil)
            ),
            .integrations
        )
        XCTAssertEqual(DictationViewModel.settingsTab(forTranscriptionError: PluginTranscriptionError.invalidApiKey), .integrations)
        // An engine that is not installed still leads to Discover plugins.
        XCTAssertEqual(
            DictationViewModel.settingsTab(forTranscriptionError: PluginTranscriptionError.invalidApiKey, providerId: "no-such-provider"),
            .integrations
        )
        // The same holds before the plugin system has been set up at all.
        let previousPluginManager = PluginManager.shared
        defer { PluginManager.shared = previousPluginManager }
        PluginManager.shared = nil
        XCTAssertEqual(
            DictationViewModel.settingsTab(forTranscriptionError: PluginTranscriptionError.invalidApiKey, providerId: "no-such-provider"),
            .integrations
        )
        XCTAssertNil(DictationViewModel.settingsTab(forTranscriptionError: TranscriptionEngineError.transcriptionFailed("x")))
        XCTAssertNil(DictationViewModel.settingsTab(forTranscriptionError: PluginTranscriptionError.networkError("offline")))
        XCTAssertNil(DictationViewModel.settingsTab(forTranscriptionError: UnknownTranscriptionError()))
        XCTAssertEqual(
            DictationViewModel.settingsTab(
                forTranscriptionError: DictationViewModel.AutomaticRecoveryFallbackFailure(
                    primaryError: TranscriptionEngineError.engineUnavailable(engineName: nil, reason: nil),
                    fallbackDescription: "offline"
                )
            ),
            .integrations
        )
    }

    func testEngineErrorsOpenTheInstalledPluginPageEvenWhenItIsDisabled() throws {
        let previousPluginManager = PluginManager.shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock { @MainActor in
            PluginManager.shared = previousPluginManager
            TestSupport.remove(appSupportDirectory)
        }
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: FileTranscriptionModelListPlugin.pluginId,
                    name: FileTranscriptionModelListPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "FileTranscriptionModelListPlugin"
                ),
                instance: FileTranscriptionModelListPlugin(providerId: "disabled-engine", modelIDs: ["m"]),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: false
            )
        ]
        PluginManager.shared = pluginManager

        // A disabled engine is not usable, but it is still installed, and its own page is where it gets re-enabled.
        XCTAssertNil(pluginManager.loadedTranscriptionPlugin(for: "disabled-engine"))
        XCTAssertEqual(pluginManager.installedTranscriptionPlugin(for: "disabled-engine")?.id, FileTranscriptionModelListPlugin.pluginId)
        XCTAssertEqual(
            DictationViewModel.settingsTab(
                forTranscriptionError: TranscriptionEngineError.engineUnavailable(engineName: nil, reason: nil),
                providerId: "disabled-engine"
            ),
            .installedPlugin(pluginId: FileTranscriptionModelListPlugin.pluginId)
        )
    }

    func testAutomaticRecoveryFallbackRejectsCancellation() {
        XCTAssertFalse(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: CancellationError()))
        XCTAssertFalse(AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: URLError(.cancelled)))
        XCTAssertFalse(
            AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(
                after: PluginTranscriptionError.rateLimited,
                taskIsCancelled: true
            )
        )
    }

    func testRecoveryAutomaticFallbackRequiresCommercialOrSupporterAccess() throws {
        setupPluginManager()
        let defaults = try makeDefaults()
        let license = LicenseService(defaults: defaults)
        let viewModel = makeRecoveryViewModel(defaults: defaults, licenseService: license)

        viewModel.selectedEngine = "backup"
        viewModel.selectedModel = "backup-large"
        viewModel.automaticFallbackEnabled = true

        XCTAssertNil(viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe))

        license.licenseStatus = .active
        license.licenseTier = .individual

        XCTAssertEqual(
            viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe),
            DictationRecoveryFallbackConfiguration(engineId: "backup", modelId: "backup-large")
        )
    }

    func testRecoveryAutomaticFallbackStaysOffUnderAnEnforcedPair() throws {
        setupPluginManager()
        let defaults = try makeDefaults()
        let license = LicenseService(defaults: defaults)
        license.licenseStatus = .active
        license.licenseTier = .individual
        let viewModel = makeRecoveryViewModel(defaults: defaults, licenseService: license)
        viewModel.selectedEngine = "backup"
        viewModel.selectedModel = "backup-large"
        viewModel.automaticFallbackEnabled = true
        XCTAssertNotNil(viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe))

        // The enforced engine runs for the fallback too, so it would only repeat the same work.
        PluginManager.shared.applySelectionPolicy(ManagedSelectionPolicy(
            enforcedTranscription: ManagedSelectionPair(providerId: "com.typewhisper.tests.enforced", modelId: "any")
        ))
        defer { PluginManager.shared.applySelectionPolicy(.unmanaged) }

        XCTAssertNil(viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe))
    }

    func testRecoveryAutomaticFallbackAllowsSupporterAccessAndRejectsPrimaryEngine() throws {
        setupPluginManager()
        let defaults = try makeDefaults()
        let license = LicenseService(defaults: defaults)
        let viewModel = makeRecoveryViewModel(defaults: defaults, licenseService: license)

        license.supporterStatus = .active
        license.supporterTier = .bronze
        viewModel.selectedEngine = "backup"
        viewModel.automaticFallbackEnabled = true

        XCTAssertNil(viewModel.automaticFallbackConfiguration(excluding: "backup", task: .transcribe))
        XCTAssertEqual(
            viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe),
            DictationRecoveryFallbackConfiguration(engineId: "backup", modelId: nil)
        )
    }

    /// #2324: the fallback and its race never started while the chosen local engine had
    /// auto-unloaded its model.
    func testRecoveryAutomaticFallbackAcceptsAnUnloadedDownloadedModel() throws {
        let engine = UnloadedFallbackMockPlugin()
        let viewModel = try makeFallbackViewModel(for: engine)
        let loadedModelKey = "plugin.com.typewhisper.mock.\(engine.providerId).loadedModel"
        UserDefaults.standard.set("large", forKey: loadedModelKey)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: loadedModelKey) }
        func fallback(_ modelId: String?) -> DictationRecoveryFallbackConfiguration? {
            viewModel.selectedModel = modelId
            return viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe)
        }

        engine.downloadedModelIds = ["large", "small"]
        XCTAssertEqual(fallback(nil), .init(engineId: engine.providerId, modelId: nil))
        XCTAssertEqual(fallback("large"), .init(engineId: engine.providerId, modelId: "large"))
        XCTAssertEqual(fallback("small"), .init(engineId: engine.providerId, modelId: "small"), "another downloaded model loads too")

        engine.downloadedModelIds = ["large"]
        XCTAssertNil(fallback("small"), "the fallback must not download a model")

        engine.downloadedModelIds = ["small"]
        XCTAssertNil(fallback(nil), "the engine would load the model it loaded last, whose files are gone")

        engine.downloadedModelIds = nil
        XCTAssertNotNil(fallback("large"), "the model loaded last is on this Mac")
        XCTAssertNil(fallback("small"), "an engine that does not report downloads may have to download this model")
    }

    func testRecoveryAutomaticFallbackRejectsEnginesWithoutModelOrKey() throws {
        let engine = UnloadedFallbackMockPlugin()
        let viewModel = try makeFallbackViewModel(for: engine)

        // Like a cloud engine without an API key: not configured and nothing to restore.
        engine.downloadedModelIds = nil
        XCTAssertNil(viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe))
        // A local engine without any downloaded model.
        engine.downloadedModelIds = []
        XCTAssertNil(viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe))
        viewModel.selectedModel = "large"
        XCTAssertNil(viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe))
    }

    /// The fallback and its race start with a license, Supporter status or an active Premium
    /// account. Signing out stops them and keeps the settings.
    func testAutomaticFallbackAcceptsAnActivePremiumAccount() throws {
        let engine = UnloadedFallbackMockPlugin()
        engine.downloadedModelIds = ["large"]
        setupPluginManager()
        PluginManager.shared.loadedPlugins.append(
            loadedPlugin(for: engine, appSupportDirectory: makeTemporaryDirectory())
        )
        let defaults = try makeDefaults()
        let license = LicenseService(defaults: defaults)
        let account = PremiumAccountService(
            defaults: defaults,
            keychainService: "FallbackPremiumAccount-\(UUID().uuidString)",
            isSignedInOverride: false,
            automaticallyRefresh: false
        )
        let viewModel = makeRecoveryViewModel(
            defaults: defaults, licenseService: license, premiumAccountService: account
        )
        viewModel.selectedEngine = engine.providerId
        viewModel.selectedModel = "large"
        viewModel.automaticFallbackEnabled = true
        viewModel.hedgeEnabled = true
        func isAvailable() -> Bool {
            let configuration = viewModel.automaticFallbackConfiguration(excluding: "primary", task: .transcribe)
            XCTAssertEqual(viewModel.automaticFallbackUnavailableMessage == nil, configuration != nil)
            return configuration != nil
        }

        XCTAssertFalse(isAvailable(), "Neither license nor account")
        account.prepareScreenshotFixture(hasPremiumAccess: true)
        XCTAssertTrue(isAvailable(), "Account only")
        license.licenseStatus = .active
        XCTAssertTrue(isAvailable(), "Both")
        account.prepareScreenshotFixture(hasPremiumAccess: false)
        XCTAssertTrue(isAvailable(), "License only")
        license.licenseStatus = .expired
        XCTAssertFalse(isAvailable(), "Access ended")
        XCTAssertTrue(viewModel.automaticFallbackEnabled)
        XCTAssertTrue(viewModel.hedgeEnabled)
        XCTAssertEqual(viewModel.selectedEngine, engine.providerId)
    }

    /// #2324: Transcribe stayed disabled for a kept recording while the model was unloaded.
    func testRecoveryCanTranscribeWithAnUnloadedDownloadedModel() throws {
        let engine = UnloadedFallbackMockPlugin()
        setupPluginManager()
        PluginManager.shared.loadedPlugins.append(
            loadedPlugin(for: engine, appSupportDirectory: makeTemporaryDirectory())
        )
        let directory = makeTemporaryDirectory()
        FileManager.default.createFile(
            atPath: directory.appendingPathComponent("last-dictation-recovery.wav").path,
            contents: Data([1])
        )
        let viewModel = DictationRecoveryViewModel(
            audioRecordingService: AudioRecordingService(
                recoveryAudioStore: DictationRecoveryAudioStore(directory: directory)
            ),
            modelManager: ModelManagerService(),
            historyService: HistoryService(appSupportDirectory: makeTemporaryDirectory()),
            audioFileService: AudioFileService(),
            defaults: try makeDefaults()
        )
        XCTAssertTrue(viewModel.hasRecovery)
        viewModel.selectedEngine = engine.providerId
        viewModel.selectedModel = "large"

        engine.downloadedModelIds = ["large"]
        XCTAssertTrue(viewModel.canTranscribe)

        engine.downloadedModelIds = []
        XCTAssertFalse(viewModel.canTranscribe)
    }

    private func makeFallbackViewModel(for engine: UnloadedFallbackMockPlugin) throws -> DictationRecoveryViewModel {
        setupPluginManager()
        PluginManager.shared.loadedPlugins.append(
            loadedPlugin(for: engine, appSupportDirectory: makeTemporaryDirectory())
        )
        let defaults = try makeDefaults()
        let license = LicenseService(defaults: defaults)
        license.licenseStatus = .active
        license.licenseTier = .individual
        let viewModel = makeRecoveryViewModel(defaults: defaults, licenseService: license)
        viewModel.selectedEngine = engine.providerId
        viewModel.automaticFallbackEnabled = true
        return viewModel
    }

    /// Loads stand-in plugins, so the view model uses these engines.
    private func registerEngines(_ providerIds: [String]) throws {
        let previousPluginManager = PluginManager.shared
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
            TestSupport.remove(appSupportDirectory)
        }
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = providerIds.map {
            loadedPlugin(
                for: FileTranscriptionLanguageSelectionPlugin(providerId: $0, providerDisplayName: $0, supportedLanguages: []),
                appSupportDirectory: appSupportDirectory
            )
        }
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "FileTranscriptionViewModelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
        }
        return defaults
    }

    private func makeDictionaryService() -> DictionaryService {
        DictionaryService(appSupportDirectory: makeTemporaryDirectory())
    }

    private func makeTemporaryFile(named name: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileTranscriptionViewModelTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data())
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return url
    }

    private func makeAutoSaveViewModel(
        defaults: UserDefaults,
        text: String,
        detectsSpeakers: Bool = false,
        transcriptFolderPicker: FileTranscriptionViewModel.TranscriptFolderPicker? = nil,
        accessibilityAnnouncementService: AccessibilityAnnouncementService? = nil,
        fileJobAutomationPipeline: FileJobAutomationPipeline? = nil
    ) -> FileTranscriptionViewModel {
        FileTranscriptionViewModel(
            modelManager: ModelManagerService(),
            audioFileService: AudioFileService(),
            dictionaryService: makeDictionaryService(),
            defaults: defaults,
            detectsSpeakers: detectsSpeakers,
            audioSamplesLoader: { _, _, _ in [0.1, -0.1] },
            transcriptionRunner: { _, _, _, engineOverrideId, _, _, _, _ in
                TranscriptionResult(
                    text: text,
                    detectedLanguage: "en",
                    duration: 2,
                    processingTime: 0.1,
                    engineUsed: engineOverrideId ?? "default",
                    segments: []
                )
            },
            engineReadinessChecker: { _ in true },
            transcriptFolderPicker: transcriptFolderPicker,
            accessibilityAnnouncementService: accessibilityAnnouncementService,
            fileJobAutomationPipeline: fileJobAutomationPipeline
        )
    }

    private func makeTemporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileTranscriptionViewModelTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func makeTranscriptionResult(
        text: String,
        duration: TimeInterval,
        segments: [TranscriptionSegment] = []
    ) -> TranscriptionResult {
        TranscriptionResult(
            text: text,
            detectedLanguage: "en",
            duration: duration,
            processingTime: 0.1,
            engineUsed: "test",
            segments: segments
        )
    }

    private func makeRecoveryViewModel(
        defaults: UserDefaults,
        licenseService: LicenseService,
        premiumAccountService: PremiumAccountService? = nil
    ) -> DictationRecoveryViewModel {
        let directory = makeTemporaryDirectory()
        let audioRecordingService = AudioRecordingService(
            recoveryAudioStore: DictationRecoveryAudioStore(directory: directory)
        )
        return DictationRecoveryViewModel(
            audioRecordingService: audioRecordingService,
            modelManager: ModelManagerService(),
            historyService: HistoryService(appSupportDirectory: makeTemporaryDirectory()),
            audioFileService: AudioFileService(),
            licenseService: licenseService,
            premiumAccountService: premiumAccountService,
            defaults: defaults
        )
    }

    private func setupPluginManager() {
        let previousPluginManager = PluginManager.shared
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
        }

        let appSupportDirectory = makeTemporaryDirectory()
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.backup",
                    name: "Backup",
                    version: "1.0.0",
                    principalClass: "RecoveryFallbackMockTranscriptionPlugin"
                ),
                instance: RecoveryFallbackMockTranscriptionPlugin(),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        PluginManager.shared = pluginManager
    }

    private func loadedPlugin(
        for plugin: some TranscriptionEnginePlugin,
        appSupportDirectory: URL
    ) -> LoadedPlugin {
        LoadedPlugin(
            manifest: PluginManifest(
                id: "com.typewhisper.mock.\(plugin.providerId)",
                name: plugin.providerDisplayName,
                version: "1.0.0",
                principalClass: String(describing: type(of: plugin))
            ),
            instance: plugin,
            bundle: Bundle.main,
            sourceURL: appSupportDirectory,
            isEnabled: true
        )
    }

    private func waitForBatchToFinish(_ viewModel: FileTranscriptionViewModel) async throws {
        for _ in 0..<50 {
            if viewModel.batchState == .done {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("File transcription batch did not finish")
    }

    private func waitForRecoveryToSave(
        _ viewModel: DictationRecoveryViewModel,
        historyService: HistoryService
    ) async throws {
        for _ in 0..<50 {
            if viewModel.lastSavedHistoryRecordID != nil, !historyService.recentRecords.isEmpty {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Recovery transcription was not saved to history")
    }

    private func waitUntil(
        timeoutAttempts: Int = 100,
        condition: @MainActor () -> Bool
    ) async throws {
        for _ in 0..<timeoutAttempts {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Condition was not met")
    }
}

private actor AsyncGate {
    private var isOpen = false

    func open() {
        isOpen = true
    }

    func wait(timeoutAttempts: Int = 300) async -> Bool {
        for _ in 0..<timeoutAttempts {
            if isOpen { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return isOpen
    }
}

private struct UnknownTranscriptionError: Error {}

private final class FileTranscriptionTestEventBus: EventBusProtocol, @unchecked Sendable {
    func subscribe(handler: @escaping @Sendable (TypeWhisperEvent) async -> Void) -> UUID {
        UUID()
    }

    func unsubscribe(id: UUID) {}
}

private final class FileTranscriptionMediaImportPlugin: NSObject, MediaImportPlugin, @unchecked Sendable {
    static let pluginId = MultipleFileTranscriptionMediaImportPlugin.pluginId
    static let pluginName = "Media Import"

    let mediaImportId: String
    let mediaImportDisplayName = "Mock Media Import"
    private let downloadedFile: URL
    private(set) var requestedURLs: [URL] = []
    private(set) var removedMedia: [PluginImportedMedia] = []

    required override convenience init() {
        self.init(
            mediaImportId: "mock-media-import",
            downloadedFile: URL(fileURLWithPath: "/tmp/mock-media-import.m4a")
        )
    }

    convenience init(downloadedFile: URL) {
        self.init(mediaImportId: "mock-media-import", downloadedFile: downloadedFile)
    }

    init(mediaImportId: String, downloadedFile: URL) {
        self.mediaImportId = mediaImportId
        self.downloadedFile = downloadedFile
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}
    func canImportMedia(from url: URL) -> Bool { url.scheme == "https" }

    func importMedia(
        from url: URL,
        onProgress: @Sendable @escaping (PluginMediaImportProgress) -> Bool
    ) async throws -> PluginImportedMedia {
        requestedURLs.append(url)
        _ = onProgress(PluginMediaImportProgress(fractionCompleted: 0.5, status: "Downloading"))
        return PluginImportedMedia(
            localFileURL: downloadedFile,
            displayName: "Downloaded episode",
            cleanupToken: UUID().uuidString
        )
    }

    func removeImportedMedia(_ media: PluginImportedMedia) async {
        removedMedia.append(media)
    }
}

private final class MultipleFileTranscriptionMediaImportPlugin:
    NSObject,
    TypeWhisperPlugin,
    AdditionalMediaImportPluginsProviding,
    @unchecked Sendable
{
    static let pluginId = "com.typewhisper.mock.media-import"
    static let pluginName = "Multiple Media Import"

    let additionalMediaImportPlugins: [any MediaImportPlugin]

    required override convenience init() {
        self.init(importers: [])
    }

    init(importers: [any MediaImportPlugin]) {
        self.additionalMediaImportPlugins = importers
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}
}

private final class FileTranscriptionLanguageSelectionPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.file-transcription-language-selection"
    static let pluginName = "File Transcription Language Selection"

    private(set) var providerId = "file-transcription-language-selection"
    private(set) var providerDisplayName = "File Transcription Language Selection"
    private(set) var supportedLanguages: [String] = []
    let isConfigured = true
    let transcriptionModels: [PluginModelInfo] = []
    let selectedModelId: String? = nil
    // The override tests pass a Translate task through, as for an engine that translates.
    let supportsTranslation = true
    let supportsStreaming = false

    required override init() {
        super.init()
    }

    convenience init(providerId: String, providerDisplayName: String, supportedLanguages: [String]) {
        self.init()
        self.providerId = providerId
        self.providerDisplayName = providerDisplayName
        self.supportedLanguages = supportedLanguages
    }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "transcribed", detectedLanguage: language)
    }
}

private final class FileTranscriptionAppleSpeechCatalogPlugin: NSObject, TranscriptionModelCatalogProviding, @unchecked Sendable {
    static let pluginId = AppleSpeechModelSelection.manifestId
    static let pluginName = "Apple Speech"

    var providerId: String { AppleSpeechModelSelection.providerId }
    var providerDisplayName: String { "Apple Speech" }
    var isConfigured: Bool { false }
    var transcriptionModels: [PluginModelInfo] { [] }
    var availableModels: [PluginModelInfo] {
        [PluginModelInfo(id: "speechanalyzer-en_US", displayName: "English")]
    }
    var selectedModelId: String? { nil }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }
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
        throw PluginTranscriptionError.notConfigured
    }
}

/// An engine without a loaded model. `downloadedModelIds` is nil when it doesn't report downloads.
private final class UnloadedFallbackMockPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.unloaded-fallback"
    static let pluginName = "Unloaded Fallback"

    var downloadedModelIds: Set<String>?
    let providerId = "unloaded-fallback"
    let providerDisplayName = "Unloaded Fallback"
    let isConfigured = false
    var transcriptionModels: [PluginModelInfo] {
        ["large", "small"].map { id in
            PluginModelInfo(id: id, displayName: id, downloaded: downloadedModelIds.map { $0.contains(id) })
        }
    }
    let selectedModelId: String? = "large"
    let supportsTranslation = false
    let supportedLanguages: [String] = []

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}
    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        throw PluginTranscriptionError.notConfigured
    }
}

private final class RecoveryFallbackMockTranscriptionPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static var pluginId: String { "com.typewhisper.mock.backup" }
    static var pluginName: String { "Backup" }

    let providerId = "backup"
    let providerDisplayName = "Backup"
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] {
        [
            PluginModelInfo(id: "backup-large", displayName: "Backup Large"),
            PluginModelInfo(id: "backup-small", displayName: "Backup Small")
        ]
    }
    private(set) var selectedModelId: String? = "backup-large"
    var supportsTranslation: Bool { true }
    var supportsStreaming: Bool { false }
    var supportedLanguages: [String] { ["de", "en"] }

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {
        selectedModelId = modelId
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "backup transcript", detectedLanguage: language)
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        _ = onProgress("backup transcript")
        return PluginTranscriptionResult(text: "backup transcript", detectedLanguage: language)
    }
}

private final class FileTranscriptionModelListPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.file-transcription-model-list"
    static let pluginName = "File Transcription Model List"

    private(set) var providerId = "file-transcription-model-list"
    var providerDisplayName: String { providerId }
    private(set) var transcriptionModels: [PluginModelInfo] = []
    let isConfigured = true
    let selectedModelId: String? = nil
    let supportsTranslation = false
    let supportedLanguages: [String] = []

    required override init() {
        super.init()
    }

    convenience init(providerId: String, modelIDs: [String]) {
        self.init()
        self.providerId = providerId
        transcriptionModels = modelIDs.map { PluginModelInfo(id: $0, displayName: $0) }
    }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "transcribed", detectedLanguage: language)
    }
}

private final class RecordingFileJobAutomation: NSObject, FileJobAutomationPlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.test.file-transcription-job"
    static let pluginName = "Recording File Job"

    let automationName = "Recording File Job"
    private let replacement: String
    private(set) var receivedArtifact: FileJobArtifact?
    private(set) var receivedContext: FileJobContext?

    required override init() {
        replacement = ""
        super.init()
    }

    /// Runs while the plugin works, for example to change a setting meanwhile.
    var onProcess: (@MainActor () -> Void)?

    init(replacement: String) {
        self.replacement = replacement
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}

    func process(artifact: FileJobArtifact, context: FileJobContext) async throws -> FileJobAutomationResult {
        receivedArtifact = artifact
        receivedContext = context
        onProcess?()
        return FileJobAutomationResult(artifact: FileJobArtifact(fileExtension: artifact.fileExtension, content: replacement))
    }
}
