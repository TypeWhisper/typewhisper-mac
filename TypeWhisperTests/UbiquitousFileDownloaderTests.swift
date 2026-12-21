import AVFoundation
import Foundation
import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

/// Stands in for iCloud Drive: a test cannot make a file that is only in the cloud.
private final class FakeCloudFile: @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [UbiquitousFileDownloader.Status]
    private var _downloadStarts = 0
    private var _statusReads = 0
    private let startError: Error?

    /// `statuses` are returned in order, the last one from then on.
    init(_ statuses: [UbiquitousFileDownloader.Status], startError: Error? = nil) {
        self.statuses = statuses
        self.startError = startError
    }

    var downloadStarts: Int { lock.withLock { _downloadStarts } }
    var statusReads: Int { lock.withLock { _statusReads } }

    func downloader(
        timeout: Duration = .seconds(10),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) -> UbiquitousFileDownloader {
        var downloader = UbiquitousFileDownloader(
            status: { _ in self.nextStatus() },
            startDownload: { _ in try self.start() },
            sleep: sleep
        )
        downloader.timeout = timeout
        downloader.pollInterval = .seconds(1)
        return downloader
    }

    private func nextStatus() -> UbiquitousFileDownloader.Status {
        lock.withLock {
            _statusReads += 1
            return statuses.count > 1 ? statuses.removeFirst() : statuses[0]
        }
    }

    private func start() throws {
        try lock.withLock {
            _downloadStarts += 1
            if let startError { throw startError }
        }
    }
}

final class UbiquitousFileDownloaderTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/Meeting.m4a")

    func testLocalFileIsReadWithoutDownload() async throws {
        let file = FakeCloudFile([.local])

        try await file.downloader().ensureLocal(url)

        XCTAssertEqual(file.downloadStarts, 0)
        XCTAssertEqual(file.statusReads, 1)
    }

    func testFileInCloudIsDownloadedBeforeItIsRead() async throws {
        let file = FakeCloudFile([.notDownloaded, .notDownloaded, .notDownloaded, .local])

        try await file.downloader().ensureLocal(url)

        XCTAssertEqual(file.downloadStarts, 1)
        XCTAssertEqual(file.statusReads, 4)
    }

    func testEarlierDownloadErrorStartsANewDownload() async throws {
        let file = FakeCloudFile([.failed("offline"), .local])

        try await file.downloader().ensureLocal(url)

        XCTAssertEqual(file.downloadStarts, 1)
    }

    func testDownloadThatNeverFinishesTimesOut() async {
        let file = FakeCloudFile([.notDownloaded])

        do {
            try await file.downloader(timeout: .seconds(5)).ensureLocal(url)
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertEqual(error as? UbiquitousFileDownloader.DownloadError, .timedOut(fileName: "Meeting.m4a"))
        }
        // The first read decides to download, then one read after each of five waits.
        XCTAssertEqual(file.statusReads, 6)
    }

    func testFailedDownloadReportsItsReason() async {
        let file = FakeCloudFile([.notDownloaded, .notDownloaded, .failed("The network connection was lost.")])

        do {
            try await file.downloader().ensureLocal(url)
            XCTFail("Expected a download failure")
        } catch {
            XCTAssertEqual(
                error as? UbiquitousFileDownloader.DownloadError,
                .failed(fileName: "Meeting.m4a", reason: "The network connection was lost.")
            )
        }
    }

    func testDownloadThatCannotStartFails() async {
        let file = FakeCloudFile(
            [.notDownloaded],
            startError: CocoaError(.ubiquitousFileUnavailable)
        )

        do {
            try await file.downloader().ensureLocal(url)
            XCTFail("Expected a download failure")
        } catch let error as UbiquitousFileDownloader.DownloadError {
            guard case .failed(let name, _) = error else {
                return XCTFail("Expected .failed, got \(error)")
            }
            XCTAssertEqual(name, "Meeting.m4a")
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testCancelledWaitStops() async {
        let file = FakeCloudFile([.notDownloaded])
        let downloader = file.downloader(timeout: .seconds(600)) { try await Task.sleep(for: $0 * 60) }
        let url = url

        let task = Task { try await downloader.ensureLocal(url) }
        task.cancel()

        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "Got \(error)")
        }
    }

    func testDescriptionsSayTheFileIsInICloudDrive() {
        let key = UserDefaultsKeys.preferredAppLanguage
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        UserDefaults.standard.set("en", forKey: key)

        XCTAssertNotEqual(
            UbiquitousFileDownloader.DownloadError.timedOut(fileName: "Meeting.m4a").errorDescription,
            UbiquitousFileDownloader.DownloadError.failed(fileName: "Meeting.m4a", reason: "x").errorDescription
        )
        let description = UbiquitousFileDownloader.DownloadError.timedOut(fileName: "Meeting.m4a").errorDescription ?? ""
        XCTAssertTrue(description.contains("Meeting.m4a"))
        XCTAssertTrue(description.contains("iCloud Drive"))
    }

    func testFileOutsideICloudDriveIsLocal() throws {
        let directory = try makeDirectory()
        let file = directory.appendingPathComponent("plain.wav")
        try Data([0]).write(to: file)

        XCTAssertEqual(UbiquitousFileDownloader.liveStatus(of: file), .local)
    }

    // MARK: - Audio files

    func testAudioIsDownloadedBeforeItIsDecoded() async throws {
        let audioURL = try makeWAV(seconds: 1)
        let file = FakeCloudFile([.notDownloaded, .local])
        let service = AudioFileService(downloader: file.downloader())

        let samples = try await service.loadAudioSamples(from: audioURL)

        XCTAssertEqual(file.downloadStarts, 1)
        XCTAssertEqual(samples.count, Int(AudioFileService.sampleRate), accuracy: 400)
    }

    func testAudioThatCannotBeDownloadedFailsWithTheDownloadError() async throws {
        let audioURL = try makeWAV(seconds: 1)
        let file = FakeCloudFile([.notDownloaded])
        let service = AudioFileService(downloader: file.downloader(timeout: .seconds(2)))

        do {
            _ = try await service.loadAudioSamples(from: audioURL)
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertEqual(
                error as? UbiquitousFileDownloader.DownloadError,
                .timedOut(fileName: audioURL.lastPathComponent)
            )
        }
    }

    // MARK: - Recordings list

    func testRecordingInCloudTakesItsLengthFromTheTranscriptReceipt() throws {
        let directory = try makeDirectory()
        let audioURL = try makeWAV(seconds: 1, in: directory, name: "Call.wav")
        try writeReceipt(for: audioURL, durationSeconds: 1_474)

        let items = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: onlyAudioInCloud()
        )

        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(item.isAudioInCloud)
        XCTAssertTrue(item.isDurationKnown)
        XCTAssertEqual(item.duration, 1_474)
    }

    func testReceiptLengthBeyondWholeSecondsIsUnknown() throws {
        let directory = try makeDirectory()
        let audioURL = try makeWAV(seconds: 1, in: directory, name: "Call.wav")
        try writeReceipt(for: audioURL, durationSeconds: 1e20)

        let items = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: onlyAudioInCloud()
        )

        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(item.isAudioInCloud)
        XCTAssertFalse(item.isDurationKnown)
    }

    func testReceiptThatIsAlsoInCloudIsNotRead() throws {
        let directory = try makeDirectory()
        let audioURL = try makeWAV(seconds: 1, in: directory, name: "Call.wav")
        try writeReceipt(for: audioURL, durationSeconds: 1_474)

        let items = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: FakeCloudFile([.notDownloaded]).downloader()
        )

        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(item.isAudioInCloud)
        XCTAssertFalse(item.isDurationKnown)
    }

    func testRecordingInCloudWithoutReceiptHasNoKnownLength() throws {
        let directory = try makeDirectory()
        _ = try makeWAV(seconds: 1, in: directory, name: "Call.wav")

        let items = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: FakeCloudFile([.notDownloaded]).downloader()
        )

        let item = try XCTUnwrap(items.first)
        XCTAssertTrue(item.isAudioInCloud)
        XCTAssertFalse(item.isDurationKnown)
    }

    func testSavedStartIsReadOnlyWhenItsFileIsOnThisMac() throws {
        let directory = try makeDirectory()
        let audioURL = try makeWAV(seconds: 1, in: directory, name: "Call.wav")
        let savedStart = Date(timeIntervalSince1970: 1_000_000)
        try JSONSerialization.data(withJSONObject: [
            "recording_id": UUID().uuidString,
            "started_at": savedStart.timeIntervalSince1970,
        ]).write(to: audioURL.appendingPathExtension("recording-id.json"))

        let local = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: onlyAudioInCloud()
        )
        let inCloud = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: FakeCloudFile([.notDownloaded]).downloader()
        )

        XCTAssertEqual(try XCTUnwrap(local.first).startedAt, savedStart)
        XCTAssertNotEqual(try XCTUnwrap(inCloud.first).startedAt, savedStart)
    }

    func testReceiptStartIsReadOnlyWhenItsFileIsOnThisMac() throws {
        let directory = try makeDirectory()
        let audioURL = try makeWAV(seconds: 1, in: directory, name: "Call.wav")
        let receiptStart = Date(timeIntervalSince1970: 1_000_000)
        try JSONSerialization.data(withJSONObject: ["recorded_at": receiptStart.timeIntervalSince1970])
            .write(to: audioURL.appendingPathExtension("transcript-ready.json"))

        let local = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: onlyAudioInCloud()
        )
        let inCloud = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: FakeCloudFile([.notDownloaded]).downloader()
        )

        XCTAssertEqual(try XCTUnwrap(local.first).startedAt, receiptStart)
        XCTAssertNotEqual(try XCTUnwrap(inCloud.first).startedAt, receiptStart)
    }

    func testLocalRecordingReadsItsLengthFromTheAudio() throws {
        let directory = try makeDirectory()
        _ = try makeWAV(seconds: 1, in: directory, name: "Call.wav")

        let items = AudioRecorderViewModel.readRecordings(
            from: directory,
            transientFailures: [:],
            downloader: FakeCloudFile([.local]).downloader()
        )

        let item = try XCTUnwrap(items.first)
        XCTAssertFalse(item.isAudioInCloud)
        XCTAssertTrue(item.isDurationKnown)
        XCTAssertEqual(item.duration, 1, accuracy: 0.05)
    }

    // MARK: - Helpers

    /// The audio is only in the cloud; its sidecar files are on this Mac.
    private func onlyAudioInCloud() -> UbiquitousFileDownloader {
        UbiquitousFileDownloader(
            status: { $0.pathExtension == "wav" ? .notDownloaded : .local },
            startDownload: { _ in },
            sleep: { _ in }
        )
    }

    private func writeReceipt(for audioURL: URL, durationSeconds: Double) throws {
        let receipt = RecorderTranscriptReadyPayload(
            recordingID: UUID(),
            text: "Hello",
            audioFilePath: audioURL.path,
            transcriptFilePath: audioURL.deletingPathExtension().appendingPathExtension("txt").path,
            durationSeconds: durationSeconds
        )
        try JSONEncoder().encode(receipt)
            .write(to: audioURL.appendingPathExtension("transcript-ready.json"))
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("UbiquitousFileDownloaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeWAV(seconds: Double, in directory: URL? = nil, name: String = "audio.wav") throws -> URL {
        let directory = try directory ?? makeDirectory()
        let url = directory.appendingPathComponent(name)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames = AVAudioFrameCount(16_000 * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}
