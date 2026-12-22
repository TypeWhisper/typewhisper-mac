import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

final class WatchFolderServiceTests: XCTestCase {
    @MainActor
    private final class LoadState {
        var started = false
        var continuation: CheckedContinuation<[Float], Never>?
    }

    @MainActor
    func testAudioPreparationBlocksComparisonBeforeTheEngineLeaseIsAcquired() async throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let manager = ModelManagerService()
        let state = LoadState()
        let service = WatchFolderService(
            audioFileService: AudioFileService(), modelManagerService: manager,
            appSupportDirectory: directory, audioSamplesLoader: { _ in
                state.started = true
                return await withCheckedContinuation { state.continuation = $0 }
            }
        )
        XCTAssertFalse(HistoryRetranscriptionEnvironment.isBackgroundTranscriptionBusy(manager: manager, watchFolder: service))
        let task = runFile(service, directory: directory)
        for _ in 0..<100 where state.continuation == nil { await Task.yield() }
        XCTAssertTrue(state.started)
        XCTAssertEqual(service.currentlyProcessing, "test.wav")
        XCTAssertFalse(manager.hasProtectedEngineUse, "Loading audio precedes ModelManager's engine lease")
        XCTAssertTrue(HistoryRetranscriptionEnvironment.isBackgroundTranscriptionBusy(manager: manager, watchFolder: service))
        task.cancel()
        state.continuation?.resume(returning: [0.1])
        await task.value
        XCTAssertNil(service.currentlyProcessing)
        XCTAssertTrue(service.processedFiles.isEmpty)
        XCTAssertFalse(HistoryRetranscriptionEnvironment.isBackgroundTranscriptionBusy(manager: manager, watchFolder: service))
    }

    @MainActor
    func testNewFolderJobWaitsForComparisonBeforeLoadingAudio() async throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        let previousActivity = HistoryRetranscriptionActivity.recordID
        defer {
            HistoryRetranscriptionActivity.recordID = previousActivity
            TestSupport.remove(directory)
        }
        let state = LoadState()
        let service = WatchFolderService(
            audioFileService: AudioFileService(), modelManagerService: ModelManagerService(),
            appSupportDirectory: directory, audioSamplesLoader: { _ in
                state.started = true
                throw CancellationError()
            }
        )
        HistoryRetranscriptionActivity.recordID = UUID()
        let task = runFile(service, directory: directory)
        for _ in 0..<100 where service.currentlyProcessing == nil { await Task.yield() }
        XCTAssertNotNil(service.currentlyProcessing)
        XCTAssertFalse(state.started)
        XCTAssertTrue(service.processedFiles.isEmpty)
        HistoryRetranscriptionActivity.recordID = nil
        await task.value
        XCTAssertTrue(state.started)
        XCTAssertNil(service.currentlyProcessing)
        XCTAssertTrue(service.processedFiles.isEmpty)
    }

    @MainActor
    func testCancellingFolderJobWaitingForComparisonDoesNotLoadOrRecordFailure() async throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        let previousActivity = HistoryRetranscriptionActivity.recordID
        defer {
            HistoryRetranscriptionActivity.recordID = previousActivity
            TestSupport.remove(directory)
        }
        let state = LoadState()
        let service = WatchFolderService(
            audioFileService: AudioFileService(), modelManagerService: ModelManagerService(),
            appSupportDirectory: directory, audioSamplesLoader: { _ in
                state.started = true
                throw CancellationError()
            }
        )
        let comparisonID = UUID()
        HistoryRetranscriptionActivity.recordID = comparisonID
        let task = runFile(service, directory: directory)
        for _ in 0..<100 where service.currentlyProcessing == nil { await Task.yield() }
        task.cancel()
        await task.value
        XCTAssertFalse(state.started)
        XCTAssertNil(service.currentlyProcessing)
        XCTAssertTrue(service.processedFiles.isEmpty)
        XCTAssertEqual(HistoryRetranscriptionActivity.recordID, comparisonID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("watch-folder-history.json").path))
    }

    // MARK: - Speech only (#2238)

    /// Reports one segment in each kept part and counts what it was asked to transcribe.
    private final class SegmentEngine: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.watch-folder" }
        static var pluginName: String { "Mock Watch Folder" }
        private(set) var durations: [Double] = []

        func activate(host: HostServices) {}
        func deactivate() {}
        var providerId: String { "mock-watch-folder" }
        var providerDisplayName: String { "Mock Watch Folder" }
        var isConfigured: Bool { true }
        var supportsTranslation: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        func selectModel(_ modelId: String) {}
        func transcribe(
            audio: AudioData, language: String?, translate: Bool, prompt: String?
        ) async throws -> PluginTranscriptionResult {
            durations.append(Double(audio.samples.count) / 16_000)
            return PluginTranscriptionResult(
                text: "First part. Second part.",
                detectedLanguage: "en",
                segments: [
                    PluginTranscriptionSegment(text: "First part.", start: 1, end: 9),
                    PluginTranscriptionSegment(text: "Second part.", start: 11.5, end: 14.5),
                ]
            )
        }
    }

    /// Runs a 60 s file that the folder deletes afterwards through the mock engine.
    @MainActor
    private func transcribedSubtitles(
        regions: [ClosedRange<TimeInterval>]
    ) async throws -> (subtitles: String, engineDurations: [Double], sourceExists: Bool) {
        let directory = try TestSupport.makeTemporaryDirectory()
        let previousPluginManager = PluginManager.shared
        defer {
            PluginManager.shared = previousPluginManager
            TestSupport.remove(directory)
        }
        let engine = SegmentEngine()
        PluginManager.shared = PluginManager(appSupportDirectory: directory)
        PluginManager.shared.loadedPlugins = [LoadedPlugin(
            manifest: PluginManifest(
                id: SegmentEngine.pluginId, name: SegmentEngine.pluginName,
                version: "1.0.0", principalClass: "SegmentEngine"
            ),
            instance: engine, bundle: .main, sourceURL: directory, isEnabled: true
        )]
        let source = directory.appendingPathComponent("test.wav")
        try Data("audio".utf8).write(to: source)
        let service = WatchFolderService(
            audioFileService: AudioFileService(), modelManagerService: ModelManagerService(),
            appSupportDirectory: directory,
            audioSamplesLoader: { _ in [Float](repeating: 0.1, count: 60 * 16_000) },
            speechRegionDetector: FixedSpeechDetector(regions: regions)
        )

        await service.transcribeFile(
            url: source, fingerprint: "test", outputFolder: directory, format: .srt,
            overrides: .init(engineId: engine.providerId, modelId: nil, languageSelection: .auto), deleteSource: true
        )

        XCTAssertEqual(service.processedFiles.map(\.success), [true], service.processedFiles.first?.errorMessage ?? "")
        return (
            try String(contentsOf: directory.appendingPathComponent("test.srt"), encoding: .utf8),
            engine.durations,
            FileManager.default.fileExists(atPath: source.path)
        )
    }

    @MainActor
    func testEngineGetsOnlySpeechAndSubtitlesStayOnTheFilesTimeline() async throws {
        let output = try await transcribedSubtitles(regions: [10...20, 40...45])

        XCTAssertEqual(output.engineDurations, [15.5])
        XCTAssertTrue(output.subtitles.contains("00:00:11,000 --> 00:00:19,000"), output.subtitles)
        XCTAssertTrue(output.subtitles.contains("00:00:41,000 --> 00:00:44,000"), output.subtitles)
        XCTAssertFalse(output.sourceExists)
    }

    /// The check can be wrong, so a file without speech is not deleted.
    @MainActor
    func testFileWithoutSpeechSkipsTheEngineAndStaysInTheFolder() async throws {
        let output = try await transcribedSubtitles(regions: [])

        XCTAssertEqual(output.engineDurations, [])
        XCTAssertEqual(output.subtitles.trimmingCharacters(in: .whitespacesAndNewlines), "")
        XCTAssertTrue(output.sourceExists)
    }

    @MainActor
    private func runFile(_ service: WatchFolderService, directory: URL) -> Task<Void, Never> {
        Task {
            await service.transcribeFile(
                url: directory.appendingPathComponent("test.wav"), fingerprint: "test",
                outputFolder: directory, format: .markdown,
                overrides: .init(engineId: nil, modelId: nil, languageSelection: .auto), deleteSource: false
            )
        }
    }

    @MainActor
    func testFileFingerprintDifferentiatesFilesWithSamePrefixButDifferentTail() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }

        // Generate 8192 bytes of identical prefix
        let prefixData = Data(repeating: 0x41, count: 8192)

        // File 1: Prefix + "A"
        let file1URL = directory.appendingPathComponent("file1.txt")
        var file1Data = prefixData
        file1Data.append(Data("A".utf8))
        try file1Data.write(to: file1URL)

        // File 2: Prefix + "B" (same size as File 1, same prefix)
        let file2URL = directory.appendingPathComponent("file2.txt")
        var file2Data = prefixData
        file2Data.append(Data("B".utf8))
        try file2Data.write(to: file2URL)

        // Force both files to have the exact same modification date
        let date = Date(timeIntervalSince1970: 1000000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file1URL.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file2URL.path)

        let service = WatchFolderService(
            audioFileService: AudioFileService(),
            modelManagerService: ModelManagerService()
        )

        let fingerprint1 = try XCTUnwrap(service.fileFingerprint(for: file1URL))
        let fingerprint2 = try XCTUnwrap(service.fileFingerprint(for: file2URL))

        func checksum(from fingerprint: String) throws -> String {
            try XCTUnwrap(fingerprint.split(separator: "|").last.map(String.init))
        }

        // Assert checksum differs for files that only differ after the shared prefix
        XCTAssertNotEqual(try checksum(from: fingerprint1), try checksum(from: fingerprint2))
    }

    @MainActor
    func testFingerprintChangesWhenFileIsRewrittenWithSameSizeAndModificationDate() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let fileURL = directory.appendingPathComponent("recording.wav")
        let date = Date(timeIntervalSince1970: 1_000_000)
        try Data("first take".utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)

        let service = WatchFolderService(
            audioFileService: AudioFileService(),
            modelManagerService: ModelManagerService()
        )
        let original = try XCTUnwrap(service.fileFingerprint(for: fileURL))
        XCTAssertEqual(service.fileFingerprint(for: fileURL), original)

        // Same size and modification date: only the content tells the takes apart.
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.write(contentsOf: Data("other take".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fileURL.path)

        XCTAssertNotEqual(service.fileFingerprint(for: fileURL), original)
    }
}
