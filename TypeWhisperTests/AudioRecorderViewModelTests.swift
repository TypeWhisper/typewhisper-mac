import AudioToolbox
import AVFoundation
import Combine
import SwiftUI
import XCTest
import os
import TypeWhisperPluginSDK
@testable import TypeWhisper

/// Keeps the notifications a test would post; tests never post real ones.
@MainActor
private final class RecordingMicrophoneIncidentNotifier: RecorderMicrophoneIncidentNotifying {
    private(set) var incidents: [RecorderMicrophoneIncident] = []

    func notify(_ incident: RecorderMicrophoneIncident) {
        incidents.append(incident)
    }
}

private actor RecorderStopFinalizationGate {
    private var continuation: CheckedContinuation<URL?, any Error>?
    private var started = false
    private var outputURL: URL?

    func wait(outputURL: URL) async throws -> URL? {
        started = true
        self.outputURL = outputURL
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
        }
    }

    func hasStarted() -> Bool {
        started
    }

    func resume() {
        continuation?.resume(returning: outputURL)
        continuation = nil
    }
}

private actor RecorderStartGate {
    private var continuation: CheckedContinuation<URL, Never>?
    private var started = false
    private var isOpen = false
    private var outputURL: URL?

    func wait(outputURL: URL) async -> URL {
        started = true
        self.outputURL = outputURL
        if isOpen { return outputURL }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func hasStarted() -> Bool {
        started
    }

    /// Lets a waiting start continue, and one that arrives later pass at once.
    func resume() {
        isOpen = true
        guard let continuation, let outputURL else { return }
        continuation.resume(returning: outputURL)
        self.continuation = nil
    }
}

private final class BlockingRecordingsLoader: @unchecked Sendable {
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)

    private let lock = NSLock()
    private var _ranOnMainThread = false

    var ranOnMainThread: Bool {
        lock.withLock { _ranOnMainThread }
    }

    func load(
        directory: URL,
        transientFailures: [String: AudioRecorderViewModel.RecordingTranscriptionFailure]
    ) -> [AudioRecorderViewModel.RecordingItem] {
        lock.withLock {
            _ranOnMainThread = Thread.isMainThread
        }
        started.signal()
        release.wait()
        return []
    }
}

private final class OutOfOrderRecordingsLoader: @unchecked Sendable {
    let firstStarted = DispatchSemaphore(value: 0)
    let releaseFirst = DispatchSemaphore(value: 0)
    let firstFinished = DispatchSemaphore(value: 0)

    private let lock = NSLock()
    private var callCount = 0
    private let firstResult: [AudioRecorderViewModel.RecordingItem]
    private let secondResult: [AudioRecorderViewModel.RecordingItem]

    init(
        firstResult: [AudioRecorderViewModel.RecordingItem],
        secondResult: [AudioRecorderViewModel.RecordingItem]
    ) {
        self.firstResult = firstResult
        self.secondResult = secondResult
    }

    func load(
        directory: URL,
        transientFailures: [String: AudioRecorderViewModel.RecordingTranscriptionFailure]
    ) -> [AudioRecorderViewModel.RecordingItem] {
        let invocation = lock.withLock {
            callCount += 1
            return callCount
        }
        guard invocation == 1 else { return secondResult }

        firstStarted.signal()
        releaseFirst.wait()
        firstFinished.signal()
        return firstResult
    }
}

private final class BlockingRecorderCompletionsLoader: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var count = 0
    private var usedMainThread = false

    var callCount: Int { lock.withLock { count } }
    var ranOnMainThread: Bool { lock.withLock { usedMainThread } }

    func load(directory: URL, since: Date?) throws -> [RecorderTranscriptReadyPayload] {
        let invocation = lock.withLock {
            count += 1
            usedMainThread = usedMainThread || Thread.isMainThread
            return count
        }
        if invocation == 1 {
            release.wait()
            // Simulate a read of a sidecar while its deletion was in progress.
            throw CocoaError(.fileReadNoSuchFile)
        }
        return []
    }
}

/// Stands in for iCloud Drive: the audio of every recording is on this Mac or only in
/// the cloud; the files beside it are always here.
private final class FakeICloudAudio: Sendable {
    private let local: OSAllocatedUnfairLock<Bool>
    private let starts = OSAllocatedUnfairLock(initialState: 0)
    private let failure: String?

    init(isLocal: Bool, failure: String? = nil) {
        local = OSAllocatedUnfairLock(initialState: isLocal)
        self.failure = failure
    }

    var isLocal: Bool {
        get { local.withLock { $0 } }
        set { local.withLock { $0 = newValue } }
    }
    var downloadStarts: Int { starts.withLock { $0 } }

    var downloader: UbiquitousFileDownloader {
        UbiquitousFileDownloader(
            status: { [self] url in
                guard url.pathExtension == "wav", !isLocal else { return .local }
                return failure.map { .failed($0) } ?? .notDownloaded
            },
            startDownload: { [self] _ in starts.withLock { $0 += 1 } },
            sleep: { _ in try await Task.sleep(for: .milliseconds(5)) }
        )
    }
}

@MainActor
final class AudioRecorderViewModelTests: XCTestCase {
    func testInputLevelsUpdateWithoutRepublishingTheViewModel() throws {
        let viewModel = makeViewModel(defaults: try makeDefaults())
        var viewModelChanges = 0
        var levelChanges = 0
        let viewModelObserver = viewModel.objectWillChange.sink { viewModelChanges += 1 }
        let levelsObserver = viewModel.inputLevels.objectWillChange.sink { levelChanges += 1 }
        defer {
            viewModelObserver.cancel()
            levelsObserver.cancel()
        }

        viewModel.micLevel = 0.3
        viewModel.systemLevel = 0.5
        viewModel.micLevel = 0.3

        XCTAssertEqual(viewModelChanges, 0)
        XCTAssertEqual(levelChanges, 2)
        XCTAssertEqual(viewModel.indicatorLevelMeter.level, 0.5)
    }

    func testDurationPublishesOnlyChangesTheRecorderShows() {
        XCTAssertFalse(AudioRecorderViewModel.durationChangesDisplay(from: 0, to: 0.4))
        XCTAssertTrue(AudioRecorderViewModel.durationChangesDisplay(from: 0, to: 0.5))
        XCTAssertFalse(AudioRecorderViewModel.durationChangesDisplay(from: 0.5, to: 0.9))
        XCTAssertTrue(AudioRecorderViewModel.durationChangesDisplay(from: 0.9, to: 1.0))
        XCTAssertTrue(AudioRecorderViewModel.durationChangesDisplay(from: 754.3, to: 0))
    }

    func testRecordingRequestSuppressesWhatsNewBeforeAsyncStartup() async throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: UserDefaultsKeys.setupWizardCompleted)
        let coordinator = WhatsNewCoordinator(defaults: defaults)
        let previous = WhatsNewCoordinator.shared
        WhatsNewCoordinator.shared = coordinator
        defer { WhatsNewCoordinator.shared = previous }

        let viewModel = makeViewModel(defaults: defaults)
        // Reject before accessing hardware; the recording intent must still win.
        viewModel.micEnabled = false
        viewModel.systemAudioEnabled = false
        viewModel.startRecording()

        XCTAssertEqual(viewModel.state, .idle)
        XCTAssertTrue(coordinator.isSuppressedForLaunch)
        XCTAssertTrue(coordinator.hasUnseenContent)
        await Task.yield()
    }

    /// A recording resets the error; the same error in a later recording is announced again.
    func testSameRecorderErrorAndWarningAreAnnouncedAgainAfterBeingCleared() throws {
        final class Announcements {
            var messages: [String] = []
            var now = ContinuousClock.now
        }
        let announcements = Announcements()
        let announcer = AccessibilityAnnouncementService()
        announcer.isVoiceOverEnabled = { true }
        // Far apart, so the service's one-second duplicate window never applies here.
        announcer.now = {
            announcements.now = announcements.now.advanced(by: .seconds(5))
            return announcements.now
        }
        announcer.post = { message, _ in announcements.messages.append(message) }
        let viewModel = makeViewModel(defaults: try makeDefaults(), accessibilityAnnouncementService: announcer)

        viewModel.errorMessage = "Microphone unavailable"
        viewModel.errorMessage = "Microphone unavailable"
        viewModel.errorMessage = nil
        viewModel.errorMessage = "Microphone unavailable"
        viewModel.systemAudioWarningMessage = "No system audio"
        viewModel.systemAudioWarningMessage = nil
        viewModel.systemAudioWarningMessage = "No system audio"

        let error = String(localized: "Error: \("Microphone unavailable")")
        XCTAssertEqual(announcements.messages, [error, error, "No system audio", "No system audio"])
    }

    /// #1863: the warning follows every update of a frozen microphone; the notification comes
    /// once the restart failed, and again when it worked after all.
    func testMicrophoneIncidentIsNotifiedOncePerOutcome() throws {
        let notifier = RecordingMicrophoneIncidentNotifier()
        let viewModel = makeViewModel(defaults: try makeDefaults(), microphoneIncidentNotifier: notifier)
        var incident = RecorderMicrophoneIncident(number: 1, cause: .repeatedAudio, stoppedAt: 960)

        viewModel.showMicrophoneIncident(incident)
        XCTAssertEqual(viewModel.microphoneWarningMessage, incident.warningMessage)
        XCTAssertTrue(notifier.incidents.isEmpty, "nothing to tell while the restart runs")

        incident.failedRestarts = 1
        viewModel.showMicrophoneIncident(incident)
        incident.failedRestarts = 2
        viewModel.showMicrophoneIncident(incident)
        incident.resumedAt = 975
        viewModel.showMicrophoneIncident(incident)
        viewModel.showMicrophoneIncident(incident)

        XCTAssertEqual(viewModel.microphoneWarningMessage, incident.warningMessage)
        XCTAssertEqual(notifier.incidents.map(\.failedRestarts), [1, 2])
        XCTAssertEqual(notifier.incidents.map(\.resumedAt), [nil, 975])
        XCTAssertEqual(RecorderMicrophoneIncident.formattedPosition(960), "16:00")
        XCTAssertEqual(RecorderMicrophoneIncident.formattedPosition(3_723), "1:02:03")
    }

    /// A recording that stops while the restart is still failing replaces the notification
    /// that TypeWhisper keeps trying.
    func testMicrophoneIncidentNotificationSaysWhenTheRecordingEndedFirst() throws {
        let notifier = RecordingMicrophoneIncidentNotifier()
        let viewModel = makeViewModel(defaults: try makeDefaults(), microphoneIncidentNotifier: notifier)
        var incident = RecorderMicrophoneIncident(number: 1, cause: .noAudio, stoppedAt: 960)
        incident.failedRestarts = 1
        viewModel.showMicrophoneIncident(incident)
        incident.recordingEnded = true
        viewModel.showMicrophoneIncident(incident)
        viewModel.showMicrophoneIncident(incident)

        XCTAssertEqual(viewModel.microphoneWarningMessage, incident.warningMessage)
        XCTAssertEqual(notifier.incidents.map(\.recordingEnded), [false, true])
    }

    private struct RestorableRecorderFixture {
        let viewModel: AudioRecorderViewModel
        let plugin: AudioRecorderRestorableTranscriptionPlugin
        let recording: AudioRecorderViewModel.RecordingItem
        let transcriptURL: URL
        let failureURL: URL
    }

    func testRecorderCompletionsReadOffMainThreadAndRetryConcurrentDeletion() async throws {
        let probe = BlockingRecorderCompletionsLoader()
        defer { probe.release.signal() }
        let directory = makeTemporaryDirectory()
        let viewModel = makeViewModel(defaults: try makeDefaults(), recorderCompletionsLoader: probe.load)
        let lookup = Task { try await viewModel.apiRecorderRecordings() }
        var started = false
        for _ in 0..<100 {
            if probe.callCount > 0 { started = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(started)
        let audioURL = directory.appendingPathComponent("Deleted.wav")
        try Data("audio".utf8).write(to: audioURL)
        viewModel.deleteRecording(AudioRecorderViewModel.RecordingItem(
            url: audioURL, date: Date(), duration: 1, fileSize: 5, transcript: nil, transcriptionFailure: nil
        ))
        probe.release.signal()
        let completions = try await lookup.value
        XCTAssertTrue(completions.isEmpty)
        XCTAssertEqual(probe.callCount, 2)
        XCTAssertFalse(probe.ranOnMainThread)
    }

    func testRecorderReadyIsEmittedOnlyAfterDurableSaveWithoutLivePreview() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Meeting — Grüße 中文"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager)
        var events: [RecorderTranscriptReadyPayload] = []
        var dictationEvents = 0
        EventBus.shared.emissionObserverForTesting = { event in
            if case .transcriptionCompleted = event { dictationEvents += 1 }
            guard case .recorderTranscriptReady(let payload) = event else { return }
            events.append(payload)
            XCTAssertTrue(FileManager.default.fileExists(atPath: payload.audioFilePath))
            do {
                let savedText = try String(contentsOfFile: payload.transcriptFilePath, encoding: .utf8)
                let receipt = try JSONDecoder().decode(RecorderTranscriptReadyPayload.self, from:
                    Data(contentsOf: URL(fileURLWithPath: payload.audioFilePath + ".transcript-ready.json")))
                XCTAssertEqual(savedText, payload.text)
                XCTAssertEqual(receipt, payload, "Receipt must be readable before emission")
            } catch {
                XCTFail("Event preceded durable save: \(error)")
            }
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.text, "Meeting — Grüße 中文")
        XCTAssertNil(events.first?.markdownFilePath)
        XCTAssertEqual(dictationEvents, 0, "Recorder must not invoke dictation subscribers such as Memory")
    }

    func testRecorderSpeakerRecordCarriesTheRecordingID() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Meeting notes"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager)
        viewModel.detectSpeakers = true
        var inputs: [SpeakerRecordingInput] = []
        viewModel.speakerRecordIntake = { input in
            inputs.append(input)
            return UUID()
        }
        var transcripts: [RecorderTranscript] = []
        viewModel.recorderTranscriptIntake = { transcripts.append($0) }
        var events: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            guard case .recorderTranscriptReady(let payload) = event else { return }
            events.append(payload)
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(inputs.first?.recorderRecordingID, events.first?.recordingID)
        XCTAssertTrue(transcripts.isEmpty, "The speaker record is the recording's History record")
    }

    func testARecordingReportsItsSessionAndItsRecordKeepsTheSessionID() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Meeting notes"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager)
        viewModel.detectSpeakers = true
        var inputs: [SpeakerRecordingInput] = []
        viewModel.speakerRecordIntake = { input in
            inputs.append(input)
            return UUID()
        }
        var changes: [RecorderSessionChange] = []
        let observation = viewModel.sessionChanges.sink { changes.append($0) }
        defer { observation.cancel() }
        let beforeStart = Date()

        let apiSessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        let session = try XCTUnwrap(viewModel.currentSession)
        _ = try viewModel.apiStopRecording()
        XCTAssertNil(viewModel.currentSession)
        _ = try await waitForRecorderSession(viewModel, id: apiSessionID, status: .completed)

        XCTAssertGreaterThanOrEqual(session.startedAt, beforeStart.addingTimeInterval(-1))
        XCTAssertTrue(session.capturesMicrophone)
        XCTAssertFalse(session.capturesSystemAudio)
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes.first, .started(session))
        guard case .stopped(let stopped, _) = changes.last else { return XCTFail("No stop") }
        XCTAssertEqual(stopped, session)
        XCTAssertEqual(inputs.first?.recorderRecordingID, session.id)
    }

    func testARecordingKeepsItsSessionIDWhenItIsTranscribedOnlyLater() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Meeting notes"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let defaults = try makeDefaults()
        let first = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager, recordingsDirectory: directory)
        first.transcriptionEnabled = false
        _ = try await first.apiStartRecording(micEnabled: true, systemAudioEnabled: true)
        let session = try XCTUnwrap(first.currentSession)
        _ = try first.apiStopRecording()
        try await waitForRecorderState(first, .idle)

        XCTAssertNotNil(session.systemAudioStartedAt)
        XCTAssertLessThanOrEqual(session.startedAt, try XCTUnwrap(session.systemAudioStartedAt))
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".recording-id.json") }.count, 1)
        XCTAssertFalse(files.contains { $0.hasSuffix(".tmp") }, "No draft of the ID file stays behind")
        let reloaded = makeViewModel(
            defaults: defaults, modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        reloaded.detectSpeakers = true
        var inputs: [SpeakerRecordingInput] = []
        reloaded.speakerRecordIntake = { input in
            inputs.append(input)
            return UUID()
        }
        try await waitForRecordingsToLoad(reloaded, count: 1)
        reloaded.transcribeRecording(try XCTUnwrap(reloaded.recordings.first))
        try await waitForRetranscriptionToFinish(reloaded)

        XCTAssertEqual(inputs.first?.recorderRecordingID, session.id)
    }

    func testARecordingWhoseIDFileFailsKeepsItsIDAcrossARelaunch() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Meeting notes"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let recorderService = makeRecorderService(recordingsDirectory: directory)
        recorderService.stopRecordingOverride = { outputURL in
            try Data("recorded".utf8).write(to: outputURL)
            // Nothing else can be written beside the finished recording.
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
            return outputURL
        }
        let defaults = try makeDefaults()
        let first = makeViewModel(defaults: defaults, modelManager: modelManager, recorderService: recorderService)
        first.transcriptionEnabled = false
        first.livePreviewEnabled = false
        _ = try await first.apiStartRecording(micEnabled: true, systemAudioEnabled: true)
        let session = try XCTUnwrap(first.currentSession)
        _ = try first.apiStopRecording()
        try await waitForRecorderState(first, .idle)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        let audioFiles = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(audioFiles.contains { $0.hasSuffix(".recording-id.json") })

        // After a relaunch.
        let viewModel = makeViewModel(
            defaults: defaults, modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.detectSpeakers = true
        var inputs: [SpeakerRecordingInput] = []
        viewModel.speakerRecordIntake = { input in
            inputs.append(input)
            return UUID()
        }
        try await waitForRecordingsToLoad(viewModel, count: 1)
        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(viewModel)

        XCTAssertEqual(inputs.first?.recorderRecordingID, session.id)
        XCTAssertNil(defaults.object(forKey: UserDefaultsKeys.recorderUnsavedRecordingIDs), "The saved transcript holds the ID now")
    }

    func testRecordingWithoutSpeakerRecordIsSavedToHistoryUnlessHistoryIsOff() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Meeting notes"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let defaults = try makeDefaults()
        let viewModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager)
        var transcripts: [RecorderTranscript] = []
        viewModel.recorderTranscriptIntake = { transcripts.append($0) }
        var events: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            guard case .recorderTranscriptReady(let payload) = event else { return }
            events.append(payload)
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(transcripts.count, 1)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(transcripts.first?.recordingID, events.first?.recordingID)
        XCTAssertEqual(transcripts.first?.text, "Meeting notes")
        XCTAssertEqual(
            transcripts.first?.title,
            events.first.map { URL(fileURLWithPath: $0.audioFilePath).deletingPathExtension().lastPathComponent }
        )

        defaults.set(false, forKey: UserDefaultsKeys.historyEnabled)
        let secondSessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: secondSessionID, status: .completed)

        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(transcripts.count, 1)
    }

    func testRecorderTranscriptAndSpeakerRecordCarryDictionaryCorrections() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .timed(
            text: "Fennel Bay runs the build. Ship Fennel Bay today.",
            segments: [
                PluginTranscriptionSegment(text: "Fennel Bay runs the build.", start: 0, end: 0.4),
                PluginTranscriptionSegment(text: "Ship Fennel Bay today.", start: 0.5, end: 0.9),
            ],
            words: []
        ))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .correction, original: "Fennel Bay", replacement: "Fenelbay", caseSensitive: true)
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            dictionaryService: dictionary
        )
        viewModel.detectSpeakers = true
        var inputs: [SpeakerRecordingInput] = []
        viewModel.speakerRecordIntake = { input in
            inputs.append(input)
            return UUID()
        }
        var events: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            guard case .recorderTranscriptReady(let payload) = event else { return }
            events.append(payload)
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        let corrected = "Fenelbay runs the build. Ship Fenelbay today."
        XCTAssertEqual(session.text, corrected)
        XCTAssertEqual(dictionary.corrections.first?.usageCount, 1)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event.text, corrected)
        XCTAssertEqual(try String(contentsOfFile: event.transcriptFilePath, encoding: .utf8), corrected)
        let input = try XCTUnwrap(inputs.first)
        XCTAssertEqual(input.result.text, corrected)
        XCTAssertEqual(input.result.segments.map(\.text), ["Fenelbay runs the build.", "Ship Fenelbay today."])
    }

    func testCorrectionAcrossSegmentsReachesTheSegmentsAndKeepsOtherTimes() {
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .correction, original: "Fennel Bay", replacement: "Fenelbay", caseSensitive: true)
        func corrected(_ text: String, _ segments: [(String, String?)]) -> [TranscriptionSegment] {
            TranscriptionResult(
                text: text, detectedLanguage: "en", duration: 4, processingTime: 0, engineUsed: "test",
                segments: segments.enumerated().map { index, segment in
                    TranscriptionSegment(
                        text: segment.0, start: Double(index), end: Double(index) + 0.9, speakerLabel: segment.1
                    )
                }
            ).applyingCorrections(using: dictionary, language: "en").segments
        }
        let text = "Good morning. We ship Fennel Bay today. Thanks."
        let parts = ["Good morning.", "We ship Fennel", "Bay today.", "Thanks."]

        let joined = corrected(text, parts.map { ($0, nil) })
        XCTAssertEqual(joined.map(\.text), ["Good morning.", "We ship Fenelbay today.", "Thanks."])
        XCTAssertEqual(joined.map(\.start), [0, 1, 3])
        XCTAssertEqual(joined.map(\.end), [0.9, 2.9, 3.9])
        XCTAssertEqual(dictionary.corrections.first?.usageCount, 1)

        // Two people never share a segment.
        XCTAssertEqual(corrected(text, zip(parts, ["A", "A", "B", "B"]).map { ($0, $1) }).map(\.text), parts)

        // A rule that changes the end of every segment is no reason to join them.
        dictionary.addEntry(type: .correction, original: "$", replacement: " End", isRegex: true)
        XCTAssertEqual(corrected("One. Two. Three. Four.", ["One.", "Two.", "Three.", "Four."].map { ($0, nil) }).prefix(2).map(\.start), [0, 1])
    }

    func testLivePreviewStandingInForTheTranscriptCarriesDictionaryCorrections() async throws {
        try preserveStandardDefaults()
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .correction, original: "Fennel Bay", replacement: "Fenelbay", caseSensitive: true)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            recorderService: makeRecorderService(recordingsDirectory: makeTemporaryDirectory()),
            dictionaryService: dictionary
        )
        viewModel.transcriptionEnabled = false
        viewModel.livePreviewEnabled = true

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        viewModel.partialText = "Ship Fennel Bay today."
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "Ship Fenelbay today.")
        XCTAssertEqual(viewModel.partialText, session.text)
    }

    func testDeletingFinalTextDoesNotResurrectAnEarlierPreview() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("filler"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .correction, original: "filler", replacement: "")
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(), modelManager: modelManager, dictionaryService: dictionary
        )
        viewModel.livePreviewEnabled = true
        viewModel.detectSpeakers = true
        viewModel.speakerRecordIntake = { _ in
            XCTFail("Empty text must not be transcribed again for speaker timing")
            return nil
        }
        var finalPreview: String?
        EventBus.shared.emissionObserverForTesting = { event in
            if case .partialTranscriptionUpdate(let update) = event, update.isFinal {
                finalPreview = update.text
            }
        }

        let id = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        viewModel.partialText = "obsolete preview"
        _ = try viewModel.apiStopRecording()
        let session = try await waitForRecorderSession(viewModel, id: id, status: .completed)

        XCTAssertNil(session.text)
        XCTAssertEqual(finalPreview, "")
        XCTAssertEqual(viewModel.partialText, "")
        let file = URL(fileURLWithPath: try XCTUnwrap(session.outputFile))
            .deletingPathExtension().appendingPathExtension("txt")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "")
    }

    func testEmptyEngineOutputUsesCorrectedPreviewEvenWithPrefixRule() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .empty)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .correction, original: "^", replacement: "Notes: ", isRegex: true)
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(), modelManager: modelManager, dictionaryService: dictionary
        )
        viewModel.livePreviewEnabled = true
        var history: [String] = []
        viewModel.recorderTranscriptIntake = { history.append($0.text) }

        let id = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        viewModel.partialText = "mint tea"
        _ = try viewModel.apiStopRecording()
        let session = try await waitForRecorderSession(viewModel, id: id, status: .completed)

        XCTAssertEqual(session.text, "Notes: mint tea")
        XCTAssertEqual(viewModel.partialText, session.text)
        XCTAssertEqual(history, ["Notes: mint tea"])
        XCTAssertEqual(dictionary.corrections.first?.usageCount, 1)
    }

    func testTranscribingARecordingAgainAppliesDictionaryCorrections() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Notes from Fennel Bay"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        try Data("audio".utf8).write(to: audioURL)
        try "old transcript".write(to: transcriptURL, atomically: true, encoding: .utf8)
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .correction, original: "Fennel Bay", replacement: "Fenelbay", caseSensitive: true)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            dictionaryService: dictionary,
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: { $0.recordings.first?.transcript == "Notes from Fenelbay" }
        )

        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "Notes from Fenelbay")
    }

    func testEarlierTranscriptsAreImportedIntoHistoryOnce() async throws {
        let directory = makeTemporaryDirectory()
        let withID = directory.appendingPathComponent("with-id.wav")
        let withoutID = directory.appendingPathComponent("without-id.wav")
        let knownID = UUID()
        try Data(#"{"recording_id":"\#(knownID.uuidString)"}"#.utf8)
            .write(to: withID.appendingPathExtension("recording-id.json"))
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let items = [
            AudioRecorderViewModel.RecordingItem(
                url: withID, date: recordedAt, duration: 12, fileSize: 1,
                transcript: "First recording.", transcriptionFailure: nil
            ),
            AudioRecorderViewModel.RecordingItem(
                url: withoutID, date: recordedAt, duration: 8, fileSize: 1,
                transcript: "Second recording.", transcriptionFailure: nil
            ),
            AudioRecorderViewModel.RecordingItem(
                url: directory.appendingPathComponent("untranscribed.wav"), date: recordedAt, duration: 5,
                fileSize: 1, transcript: nil, transcriptionFailure: nil
            ),
        ]
        let defaults = try makeDefaults()
        let viewModel = makeViewModel(defaults: defaults, recordingsLoader: { _, _ in items })
        var imports: [[RecorderTranscript]] = []
        viewModel.recorderTranscriptImport = { imports.append($0) }

        viewModel.loadRecordings()
        try await waitUntil("the earlier transcripts were imported") { imports.count == 1 }

        let transcripts = try XCTUnwrap(imports.first)
        XCTAssertEqual(transcripts.map(\.text), ["First recording.", "Second recording."])
        XCTAssertEqual(transcripts.map(\.title), ["with-id", "without-id"])
        XCTAssertEqual(transcripts.first?.recordingID, knownID)
        XCTAssertEqual(transcripts.first?.recordedAt, recordedAt)
        // A recording from before the ID files gets one, so a later transcription finds its record.
        let storedID = try String(
            contentsOf: withoutID.appendingPathExtension("recording-id.json"), encoding: .utf8
        )
        XCTAssertTrue(storedID.contains(try XCTUnwrap(transcripts.last).recordingID.uuidString))
        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.recorderHistoryImportCompleted))

        viewModel.loadRecordings()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(imports.count, 1)
    }

    /// Issue #2024: History plays a recording saved as text only from the Recorder's folder.
    func testRecordingAudioIsFoundByItsRecordingID() throws {
        let earlierFolder = makeTemporaryDirectory()
        let currentFolder = makeTemporaryDirectory()
        func recording(_ name: String, in folder: URL, idFile: String, id: UUID, hasAudio: Bool = true) throws -> URL {
            let audioURL = folder.appendingPathComponent(name)
            if hasAudio { try Data([0]).write(to: audioURL) }
            try Data(#"{"recording_id":"\#(id.uuidString)"}"#.utf8)
                .write(to: audioURL.appendingPathExtension(idFile))
            return audioURL
        }
        let renamedID = UUID()
        let olderID = UUID()
        let deletedID = UUID()
        _ = try recording("Standup.wav", in: currentFolder, idFile: "recording-id.json", id: UUID())
        // The user renamed the file together with its ID file; the title no longer matches.
        let renamed = try recording("Renamed.m4a", in: currentFolder, idFile: "recording-id.json", id: renamedID)
        // Recordings from before the ID files have the ID in their receipt only.
        let older = try recording("Older.wav", in: earlierFolder, idFile: "transcript-ready.json", id: olderID)
        _ = try recording("Deleted.wav", in: currentFolder, idFile: "recording-id.json", id: deletedID, hasAudio: false)
        // A damaged ID file leaves the receipt to tell the ID.
        let damagedID = UUID()
        let damaged = try recording("Damaged.wav", in: currentFolder, idFile: "transcript-ready.json", id: damagedID)
        try Data("{".utf8).write(to: damaged.appendingPathExtension("recording-id.json"))
        let folders = [currentFolder, earlierFolder]

        XCTAssertEqual(
            AudioRecorderViewModel.audioURL(ofRecordingID: renamedID, title: "Standup", in: folders),
            renamed.resolvingSymlinksInPath()
        )
        XCTAssertEqual(
            AudioRecorderViewModel.audioURL(ofRecordingID: olderID, title: "Older", in: folders),
            older.resolvingSymlinksInPath()
        )
        XCTAssertEqual(
            AudioRecorderViewModel.audioURL(ofRecordingID: damagedID, title: "Damaged", in: folders),
            damaged.resolvingSymlinksInPath()
        )
        XCTAssertNil(AudioRecorderViewModel.audioURL(ofRecordingID: deletedID, title: "Deleted", in: folders))
        XCTAssertNil(AudioRecorderViewModel.audioURL(ofRecordingID: UUID(), in: folders))
        // The audio icon and the With Audio filter count the recordings whose file is there.
        let recordingIDs = AudioRecorderViewModel.recordingIDsWithAudio(in: folders)
        XCTAssertTrue(recordingIDs.isSuperset(of: [renamedID, olderID, damagedID]))
        XCTAssertFalse(recordingIDs.contains(deletedID))
        XCTAssertEqual(recordingIDs.count, 4)
    }

    /// Issue #887: with speaker detection the completion waits for the speakers,
    /// so a receiver gets one delivery that tells who said what.
    func testRecorderCompletionWaitsForSpeakerDetection() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Ship it. Agreed."))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager)
        viewModel.detectSpeakers = true
        viewModel.speakerRecordIntake = { _ in UUID() }
        var detection: CheckedContinuation<Void, Never>?
        var waited: [Bool] = []
        viewModel.addingRecorderSpeakers = { payload, waits in
            waited.append(waits)
            await withCheckedContinuation { detection = $0 }
            var payload = payload
            payload.speakerState = "ready"
            payload.speakers = [RecorderSpeaker(id: "S1", name: "Me", isMe: true)]
            return payload
        }
        var events: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            guard case .recorderTranscriptReady(let payload) = event else { return }
            events.append(payload)
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        try await waitUntil("the completion waits for the speakers") { detection != nil }

        XCTAssertEqual(waited, [true])
        XCTAssertTrue(events.isEmpty, "The completion must not go out before speaker detection")
        detection?.resume()
        try await waitUntil("the completion is emitted") { events.count == 1 }
        XCTAssertEqual(events.first?.text, "Ship it. Agreed.")
        XCTAssertEqual(events.first?.speakerState, "ready")
        XCTAssertEqual(events.first?.speakers?.first?.isMe, true)
    }

    /// The transcript file beside a recording shows who said what once speakers are
    /// detected, and a later rename writes it again and tells plugins.
    func testSpeakerNamesReachTheTranscriptFileAndPlugins() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Hello. Hi."))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager)
        viewModel.detectSpeakers = true
        viewModel.speakerRecordIntake = { _ in UUID() }
        let secondName = OSAllocatedUnfairLock(initialState: "Speaker 2")
        viewModel.addingRecorderSpeakers = { payload, _ in
            var payload = payload
            payload.speakerState = "ready"
            payload.speakers = [RecorderSpeaker(id: "S1", name: "Anna", isMe: true), RecorderSpeaker(id: "S2", name: secondName.withLock { $0 })]
            payload.speakerSegments = [
                RecorderSpeakerSegment(start: 0, end: 1, speaker: "S1", text: "Hello."),
                RecorderSpeakerSegment(start: 61, end: 62, speaker: "S2", text: "Hi."),
            ]
            return payload
        }
        var completions: [RecorderTranscriptReadyPayload] = []
        var updates: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { completions.append(payload) }
            if case .recorderTranscriptUpdated(let payload) = event { updates.append(payload) }
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        try await waitUntil("the completion is emitted") { completions.count == 1 }
        let completion = try XCTUnwrap(completions.first)
        let speaker2 = SpeakerTranscriptPresentation.defaultName(for: "S2")
        XCTAssertEqual(
            try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8),
            "[0:00] Anna: Hello.\n\n[1:01] \(speaker2): Hi.",
            "The file has the speakers before the completion goes out"
        )
        XCTAssertEqual(completion.text, "Hello. Hi.")
        XCTAssertTrue(updates.isEmpty)

        secondName.withLock { $0 = "Ben" }
        for _ in 0..<2 {
            viewModel.refreshSpeakerTranscriptFiles(ofRecordingID: completion.recordingID, title: nil)
            await viewModel.waitForSpeakerTranscriptFiles()
        }

        XCTAssertEqual(
            try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8),
            "[0:00] Anna: Hello.\n\n[1:01] Ben: Hi."
        )
        XCTAssertEqual(updates.count, 1, "Only a change that alters the files is announced")
        let update = try XCTUnwrap(updates.first)
        XCTAssertEqual(update.recordingID, completion.recordingID)
        XCTAssertNotEqual(update.completionID, completion.completionID)
        XCTAssertEqual(update.text, "Hello. Hi.")
        XCTAssertEqual(update.speakers?.map(\.name), ["Anna", "Ben"])
    }

    /// A rename while the recording is transcribed again waits for it, and still
    /// reaches the files when that transcription fails.
    func testSpeakerRenameDuringAFailedRetranscriptionReachesTheFiles() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Hello. Hi."))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let defaults = try makeDefaults()
        let secondName = OSAllocatedUnfairLock(initialState: "Speaker 2")
        let addingSpeakers: @MainActor (RecorderTranscriptReadyPayload, Bool) async -> RecorderTranscriptReadyPayload = { payload, _ in
            var payload = payload
            payload.speakerState = "ready"
            payload.speakers = [RecorderSpeaker(id: "S1", name: "Anna", isMe: true), RecorderSpeaker(id: "S2", name: secondName.withLock { $0 })]
            payload.speakerSegments = [
                RecorderSpeakerSegment(start: 0, end: 1, speaker: "S1", text: "Hello."),
                RecorderSpeakerSegment(start: 61, end: 62, speaker: "S2", text: "Hi."),
            ]
            return payload
        }
        let first = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager, recordingsDirectory: directory)
        first.detectSpeakers = true
        first.speakerRecordIntake = { _ in UUID() }
        first.addingRecorderSpeakers = addingSpeakers
        var completions: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { completions.append(payload) }
        }
        let sessionID = try await first.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try first.apiStopRecording()
        _ = try await waitForRecorderSession(first, id: sessionID, status: .completed)
        try await waitUntil("the completion is emitted") { completions.count == 1 }
        let completion = try XCTUnwrap(completions.first)
        let before = try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8)

        let gate = AsyncStream<Void>.makeStream()
        let reloaded = makeViewModel(
            defaults: defaults, modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in
                for await _ in gate.stream { break }
                throw CocoaError(.fileReadCorruptFile)
            }
        )
        reloaded.detectSpeakers = true
        reloaded.speakerRecordIntake = { _ in UUID() }
        reloaded.addingRecorderSpeakers = addingSpeakers
        // The second view model comes with an event bus of its own.
        var updates: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptUpdated(let payload) = event { updates.append(payload) }
        }
        try await waitForRecordingsToLoad(reloaded, count: 1)
        reloaded.transcribeRecording(try XCTUnwrap(reloaded.recordings.first))

        secondName.withLock { $0 = "Ben" }
        reloaded.refreshSpeakerTranscriptFiles(ofRecordingID: completion.recordingID, title: nil)
        await reloaded.waitForSpeakerTranscriptFiles()
        XCTAssertEqual(
            try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8), before,
            "The rename waits for the transcription"
        )

        gate.continuation.yield()
        try await waitForRetranscriptionToFinish(reloaded)
        await reloaded.waitForSpeakerTranscriptFiles()

        XCTAssertEqual(
            try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8),
            "[0:00] Anna: Hello.\n\n[1:01] Ben: Hi."
        )
        XCTAssertEqual(updates.map(\.speakers?.last?.name), ["Ben"])
    }

    /// Issue #2211: text edited in History reaches the files beside a recording
    /// without speakers and plugins, also once it has a meeting. The receipt and the
    /// meeting's JSON keep the engine's text.
    func testATextEditedInHistoryReachesTheFilesAndPlugins() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Hello. Hi."))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager)
        // The text History holds for the recording, as `RecorderSpeakerSnapshot` adds it.
        let historyText = OSAllocatedUnfairLock<String?>(initialState: nil)
        viewModel.addingRecorderSpeakers = { payload, _ in
            guard let text = historyText.withLock({ $0 }) else { return payload }
            return RecorderTranscriptReadyPayload(
                recordingID: payload.recordingID,
                completionID: payload.completionID,
                completedAt: payload.completedAt,
                text: text,
                audioFilePath: payload.audioFilePath,
                transcriptFilePath: payload.transcriptFilePath,
                markdownFilePath: payload.markdownFilePath,
                recordedAt: payload.recordedAt,
                durationSeconds: payload.durationSeconds,
                calendarEvent: payload.calendarEvent
            )
        }
        var completions: [RecorderTranscriptReadyPayload] = []
        var updates: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { completions.append(payload) }
            if case .recorderTranscriptUpdated(let payload) = event { updates.append(payload) }
        }
        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        try await waitUntil("the completion is emitted") { completions.count == 1 }
        let completion = try XCTUnwrap(completions.first)
        let audioURL = URL(fileURLWithPath: completion.audioFilePath)
        let receiptURL = audioURL.appendingPathExtension("transcript-ready.json")
        let documentURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.json")
        let markdownURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.md")

        historyText.withLock { $0 = "Hello, Ben. Hi." }
        for _ in 0..<2 {
            viewModel.refreshSpeakerTranscriptFiles(ofRecordingID: completion.recordingID, title: nil)
            await viewModel.waitForSpeakerTranscriptFiles()
        }

        XCTAssertEqual(try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8), "Hello, Ben. Hi.")
        XCTAssertEqual(updates.map(\.text), ["Hello, Ben. Hi."], "Only a change that alters the files is announced")
        XCTAssertEqual(
            try JSONDecoder().decode(RecorderTranscriptReadyPayload.self, from: Data(contentsOf: receiptURL)).text,
            "Hello. Hi."
        )

        viewModel.loadRecordingsIfNeeded()
        try await waitForRecordingsToLoad(viewModel, count: 1)
        let meeting = makeCalendarMeetingTranscriptMetadata(title: "Weekly sync")
        XCTAssertTrue(viewModel.setMeeting(meeting, for: try XCTUnwrap(viewModel.recordings.first)))
        await viewModel.waitForSpeakerTranscriptFiles()

        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.hasSuffix("# Weekly sync\n\nHello, Ben. Hi.\n"), markdown)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(RecordingTranscriptDocument.self, from: Data(contentsOf: documentURL)).text, "Hello. Hi.")
        XCTAssertEqual(updates.count, 2)
        XCTAssertEqual(updates.last?.text, "Hello, Ben. Hi.")
        XCTAssertEqual(updates.last?.calendarEvent?.title, "Weekly sync")
    }

    /// A recorded recording without speakers, with its History record holding the
    /// speakers of its text, wired as the app wires them.
    private func makeRecordingWithHistoryRecord(
        _ text: String = "Hello. Hi.",
        fileDownloader: UbiquitousFileDownloader = .live
    ) async throws -> (viewModel: AudioRecorderViewModel, history: HistoryService, record: TranscriptionRecord, completion: RecorderTranscriptReadyPayload) {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success(text))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(), modelManager: modelManager, fileDownloader: fileDownloader
        )
        var completions: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { completions.append(payload) }
        }
        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        try await waitUntil("the completion is emitted") { completions.count == 1 }
        let completion = try XCTUnwrap(completions.first)

        let history = HistoryService(appSupportDirectory: makeTemporaryDirectory(), eventEmitter: { _ in })
        let recordID = UUID()
        XCTAssertTrue(history.addSpeakerRecord(
            id: recordID,
            text: text,
            title: URL(fileURLWithPath: completion.audioFilePath).deletingPathExtension().lastPathComponent,
            source: .recorder,
            durationSeconds: 2,
            language: "en",
            engineUsed: "groq",
            timedText: [],
            granularity: .segment,
            recorderRecordingID: completion.recordingID,
            transcript: SpeakerTranscript(source: .localDiarizer, segments: [
                SpeakerTranscriptSegment(text: "Hello.", start: 0, end: 1, speakerID: "S1"),
                SpeakerTranscriptSegment(text: "Hi.", start: 1, end: 2, speakerID: "S2"),
            ])
        ))
        // As ServiceContainer wires them, with the real check that speakers belong to the text.
        viewModel.addingRecorderSpeakers = { [history] payload, _ in
            RecorderSpeakerSnapshot.adding(try? history.record(forRecorderRecordingID: payload.recordingID), to: payload)
        }
        history.onTranscriptionVersionPromoted = { [weak viewModel] in viewModel?.useHistoryTranscript(of: $0) }
        let subscription = history.changes.sink { [history, weak viewModel] change in
            guard case .upserted(let ids) = change else { return }
            for record in history.records(withIDs: Array(ids)) {
                guard record.source == .recorder,
                      let recordingID = record.recorderRecordingID,
                      record.speakerTranscriptState != .pending,
                      record.speakerTranscriptState == .ready || record.audioFileName != nil
                        || record.recorderAudioAvailable else { continue }
                viewModel?.refreshSpeakerTranscriptFiles(ofRecordingID: recordingID, title: record.appName)
            }
        }
        addTeardownBlock { subscription.cancel() }
        EventBus.shared.emissionObserverForTesting = nil
        return (viewModel, history, try XCTUnwrap(history.record(withID: recordID)), completion)
    }

    /// An entry that is open in History reads its recording again when its meeting
    /// changes in the Recorder, so it does not write the earlier one back.
    func testAMeetingChangedInTheRecorderReachesTheOpenHistoryEntry() async throws {
        let (viewModel, history, record, completion) = try await makeRecordingWithHistoryRecord()
        let historyViewModel = HistoryViewModel(
            historyService: history,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        )
        let folder = URL(fileURLWithPath: completion.audioFilePath).deletingLastPathComponent()
        historyViewModel.recorderFolders = { [folder] }
        historyViewModel.observeRecorderRecordings(viewModel.$recordings.dropFirst().map { _ in })
        viewModel.loadRecordingsIfNeeded()
        try await waitForRecordingsToLoad(viewModel, count: 1)
        let before = await historyViewModel.recorderRecording(for: record)
        XCTAssertNotNil(before)
        XCTAssertNil(before?.calendarEvent)

        var changes = 0
        let subscription = historyViewModel.recorderRecordingsChanges.sink { changes += 1 }
        defer { subscription.cancel() }
        let meeting = makeCalendarMeetingTranscriptMetadata(title: "Weekly sync")
        XCTAssertTrue(viewModel.setMeeting(meeting, for: try XCTUnwrap(viewModel.recordings.first)))
        try await waitUntil("History hears of the change") { changes > 0 }

        let after = await historyViewModel.recorderRecording(for: record)
        XCTAssertEqual(after?.calendarEvent?.title, "Weekly sync")
        await viewModel.waitForSpeakerTranscriptFiles()
    }

    private func promote(_ rawText: String, words: [TranscriptionWord] = [], in record: TranscriptionRecord, of history: HistoryService) throws {
        var version = HistoryTranscriptionVersion(
            rawText: rawText, finalText: rawText, engineID: "other-engine", modelID: "other-model", modelName: "Other Model"
        )
        if !words.isEmpty { version.speakerWordsData = try JSONEncoder().encode(words) }
        try history.appendTranscriptionVersion(version, to: record, expected: .capture(record))
        try history.promoteTranscriptionVersion(version.id, in: record)
    }

    /// A calendar recording transcribed again in History gets the new text in its
    /// receipt, transcript files and word timestamps, and plugins get it as a new
    /// completion. The speakers detected for it afterwards reach the files and plugins,
    /// also after the meeting changes.
    func testTranscriptMadeAgainInHistoryBecomesTheRecordingsOwnWithItsSpeakers() async throws {
        let (viewModel, history, record, completion) = try await makeRecordingWithHistoryRecord()
        let audioURL = URL(fileURLWithPath: completion.audioFilePath)
        let documentURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.json")
        let markdownURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.md")
        let timestampsURL = TranscriptTimestampsFile.url(besideAudio: audioURL)
        let meeting = makeCalendarMeetingTranscriptMetadata(title: "Weekly sync")
        viewModel.loadRecordingsIfNeeded()
        try await waitForRecordingsToLoad(viewModel, count: 1)
        XCTAssertTrue(viewModel.setMeeting(meeting, for: try XCTUnwrap(viewModel.recordings.first)))
        await viewModel.waitForSpeakerTranscriptFiles()
        XCTAssertEqual(
            try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8),
            "[0:00] \(SpeakerTranscriptPresentation.defaultName(for: "S1")): Hello.\n\n[0:01] \(SpeakerTranscriptPresentation.defaultName(for: "S2")): Hi.",
            "Before, the files have the speakers of the first transcript"
        )
        var completions: [RecorderTranscriptReadyPayload] = []
        var updates: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { completions.append(payload) }
            if case .recorderTranscriptUpdated(let payload) = event { updates.append(payload) }
        }

        try promote(
            "Good morning. Hello again.",
            words: [TranscriptionWord(text: "Good", start: 0, end: 0.4), TranscriptionWord(text: "again.", start: 3, end: 3.5)],
            in: record, of: history
        )
        await viewModel.waitForSpeakerTranscriptFiles()

        let receipt = try JSONDecoder().decode(
            RecorderTranscriptReadyPayload.self,
            from: Data(contentsOf: audioURL.appendingPathExtension("transcript-ready.json"))
        )
        XCTAssertEqual(receipt.text, "Good morning. Hello again.")
        XCTAssertEqual(receipt.recordingID, completion.recordingID)
        XCTAssertNotEqual(receipt.completionID, completion.completionID)
        XCTAssertGreaterThanOrEqual(receipt.completedAt, completion.completedAt)
        XCTAssertEqual(receipt.calendarEvent?.title, "Weekly sync")
        XCTAssertEqual(receipt.markdownFilePath, markdownURL.path)
        XCTAssertNil(receipt.speakerState)
        // The start saved with the recording's ID stays, in the ID file and the receipt.
        let identity = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: audioURL.appendingPathExtension("recording-id.json"))
        ) as? [String: Any])
        let startedAt = try XCTUnwrap(identity["started_at"] as? Double)
        XCTAssertEqual(try XCTUnwrap(completion.recordedAt).timeIntervalSince1970, startedAt, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(receipt.recordedAt).timeIntervalSince1970, startedAt, accuracy: 0.001)
        XCTAssertEqual(try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8), "Good morning. Hello again.")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(RecordingTranscriptDocument.self, from: Data(contentsOf: documentURL))
        XCTAssertEqual(document.text, "Good morning. Hello again.")
        XCTAssertEqual(document.calendarEvent, meeting, "The recording keeps its meeting")
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains(#"title: "Weekly sync""#), markdown)
        XCTAssertTrue(markdown.contains("Good morning. Hello again."), markdown)
        let timestamps = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: timestampsURL)) as? [String: Any])
        XCTAssertEqual(timestamps["text"] as? String, "Good morning. Hello again.")
        XCTAssertEqual((timestamps["words"] as? [[String: Any]])?.compactMap { $0["word"] as? String }, ["Good", "again."])
        XCTAssertEqual(completions.map(\.text), ["Good morning. Hello again."], "Plugins get it as a new completion")
        XCTAssertEqual(completions.first?.completionID, receipt.completionID)
        XCTAssertEqual(completions.first?.calendarEvent?.title, "Weekly sync")
        XCTAssertTrue(updates.isEmpty)

        // The earlier speakers belong to the earlier text: a completion of that text,
        // as a new transcription in the Recorder keeps, still gets none.
        XCTAssertNil(RecorderSpeakerSnapshot.adding(record, to: completion).speakers)

        // Speaker detection of the new text finishes.
        XCTAssertTrue(history.storeSpeakerTranscript(SpeakerTranscript(source: .localDiarizer, segments: [
            SpeakerTranscriptSegment(text: "Good morning.", start: 0, end: 1, speakerID: "S1"),
            SpeakerTranscriptSegment(text: "Hello again.", start: 2, end: 3.5, speakerID: "S2"),
        ]), forRecordID: record.id))
        await viewModel.waitForSpeakerTranscriptFiles()

        let speaker1 = SpeakerTranscriptPresentation.defaultName(for: "S1")
        let speaker2 = SpeakerTranscriptPresentation.defaultName(for: "S2")
        XCTAssertEqual(
            try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8),
            "[0:00] \(speaker1): Good morning.\n\n[0:02] \(speaker2): Hello again."
        )
        XCTAssertTrue(
            try String(contentsOf: markdownURL, encoding: .utf8)
                .contains("**\(speaker1)** (0:00)\n\nGood morning.\n\n**\(speaker2)** (0:02)\n\nHello again."),
            "The meeting's Markdown, which the Obsidian plugin also reads, has the speakers"
        )
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.last?.text, "Good morning. Hello again.")
        XCTAssertEqual(updates.last?.speakerState, "ready")
        XCTAssertEqual(updates.last?.speakers?.map(\.id), ["S1", "S2"])

        // A later meeting change keeps the speakers.
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcript?.hasPrefix("[0:00]") == true }
        let otherMeeting = makeCalendarMeetingTranscriptMetadata(eventIdentifier: "event-2", title: "Planning")
        XCTAssertTrue(viewModel.setMeeting(otherMeeting, for: try XCTUnwrap(viewModel.recordings.first)))
        await viewModel.waitForSpeakerTranscriptFiles()
        XCTAssertEqual(updates.count, 2)
        XCTAssertEqual(updates.last?.calendarEvent?.title, "Planning")
        XCTAssertEqual(updates.last?.speakers?.map(\.id), ["S1", "S2"])
        let replanned = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(replanned.contains(#"title: "Planning""#), replanned)
        XCTAssertTrue(replanned.contains("**\(speaker2)** (0:02)\n\nHello again."), replanned)
    }

    /// A transcript made again in History for a recording whose ID file has no start
    /// takes the start the receipt kept and writes it back into the ID file, as a new
    /// transcription in the Recorder does, so the start outlasts a damaged receipt.
    func testTranscriptMadeAgainInHistoryWritesTheReceiptStartBackIntoTheIDFile() async throws {
        let (viewModel, history, record, completion) = try await makeRecordingWithHistoryRecord()
        await viewModel.waitForSpeakerTranscriptFiles()
        let audioURL = URL(fileURLWithPath: completion.audioFilePath)
        let identityURL = audioURL.appendingPathExtension("recording-id.json")
        let start = try XCTUnwrap(completion.recordedAt)
        // An ID file without a start, as an earlier version wrote it, and file dates a copy moved.
        try JSONSerialization.data(withJSONObject: ["recording_id": completion.recordingID.uuidString]).write(to: identityURL)
        let copied = start.addingTimeInterval(3600)
        try FileManager.default.setAttributes([.creationDate: copied, .modificationDate: copied], ofItemAtPath: audioURL.path)

        try promote("Good morning. Hello again.", in: record, of: history)
        await viewModel.waitForSpeakerTranscriptFiles()

        let receipt = try JSONDecoder().decode(
            RecorderTranscriptReadyPayload.self,
            from: Data(contentsOf: audioURL.appendingPathExtension("transcript-ready.json"))
        )
        XCTAssertEqual(receipt.text, "Good morning. Hello again.")
        XCTAssertEqual(try XCTUnwrap(receipt.recordedAt).timeIntervalSince1970, start.timeIntervalSince1970, accuracy: 0.001)
        let identity = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: identityURL)) as? [String: Any])
        XCTAssertEqual(identity["recording_id"] as? String, completion.recordingID.uuidString)
        XCTAssertEqual(try XCTUnwrap(identity["started_at"] as? Double), start.timeIntervalSince1970, accuracy: 0.001)
    }

    /// For a recording from an earlier version, whose receipt names the stop and no
    /// length, a transcript made again in History estimates the start from the audio's
    /// length, as the Recorder list does, and leaves the estimate out of the ID file.
    func testTranscriptMadeAgainInHistoryEstimatesAnEarlierRecordingsStartFromItsAudio() async throws {
        let (viewModel, history, record, completion) = try await makeRecordingWithHistoryRecord()
        await viewModel.waitForSpeakerTranscriptFiles()
        let audioURL = URL(fileURLWithPath: completion.audioFilePath)
        let identityURL = audioURL.appendingPathExtension("recording-id.json")
        let receiptURL = audioURL.appendingPathExtension("transcript-ready.json")
        // Two seconds of audio. An earlier version wrote no start and dated the receipt
        // and the file by the stop.
        let duration = 2.0
        try writePCMFile(at: audioURL, frameCount: 32_000, sampleRate: 16_000, channelCount: 1, sample: 0.25)
        let stopped = Date().addingTimeInterval(-600)
        try JSONSerialization.data(withJSONObject: ["recording_id": completion.recordingID.uuidString]).write(to: identityURL)
        var receiptObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as? [String: Any])
        receiptObject["recorded_at"] = stopped.timeIntervalSince1970
        receiptObject["duration_seconds"] = nil
        try JSONSerialization.data(withJSONObject: receiptObject).write(to: receiptURL)
        try FileManager.default.setAttributes([.creationDate: stopped, .modificationDate: stopped], ofItemAtPath: audioURL.path)

        try promote("Good morning. Hello again.", in: record, of: history)
        await viewModel.waitForSpeakerTranscriptFiles()

        let receipt = try JSONDecoder().decode(RecorderTranscriptReadyPayload.self, from: Data(contentsOf: receiptURL))
        XCTAssertEqual(receipt.text, "Good morning. Hello again.")
        XCTAssertEqual(
            try XCTUnwrap(receipt.recordedAt).timeIntervalSince1970,
            stopped.timeIntervalSince1970 - duration,
            accuracy: 0.05,
            "The audio's length counts back from the stop"
        )
        let identity = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: identityURL)) as? [String: Any])
        XCTAssertNil(identity["started_at"], "An estimate stays out of the ID file")
    }

    /// Reading audio that is only in iCloud Drive would block the main thread until it
    /// is downloaded, so the start is counted back by the receipt's length.
    func testTranscriptMadeAgainInHistoryDoesNotReadAudioInICloud() async throws {
        let cloud = FakeICloudAudio(isLocal: true)
        let (viewModel, history, record, completion) = try await makeRecordingWithHistoryRecord(
            fileDownloader: cloud.downloader
        )
        await viewModel.waitForSpeakerTranscriptFiles()
        let audioURL = URL(fileURLWithPath: completion.audioFilePath)
        let receiptURL = audioURL.appendingPathExtension("transcript-ready.json")
        try writePCMFile(at: audioURL, frameCount: 32_000, sampleRate: 16_000, channelCount: 1, sample: 0.25)
        let stopped = Date().addingTimeInterval(-600)
        try JSONSerialization.data(withJSONObject: ["recording_id": completion.recordingID.uuidString])
            .write(to: audioURL.appendingPathExtension("recording-id.json"))
        var receiptObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as? [String: Any])
        receiptObject["recorded_at"] = stopped.timeIntervalSince1970
        receiptObject["duration_seconds"] = 5
        try JSONSerialization.data(withJSONObject: receiptObject).write(to: receiptURL)
        try FileManager.default.setAttributes([.creationDate: stopped, .modificationDate: stopped], ofItemAtPath: audioURL.path)
        cloud.isLocal = false

        try promote("Good morning. Hello again.", in: record, of: history)
        await viewModel.waitForSpeakerTranscriptFiles()

        let receipt = try JSONDecoder().decode(RecorderTranscriptReadyPayload.self, from: Data(contentsOf: receiptURL))
        XCTAssertEqual(receipt.text, "Good morning. Hello again.")
        XCTAssertEqual(
            try XCTUnwrap(receipt.recordedAt).timeIntervalSince1970,
            stopped.timeIntervalSince1970 - 5,
            accuracy: 0.05,
            "The receipt's length, not the two seconds of the audio"
        )
    }

    /// Without a length, a receipt from an earlier version may hold the stop. The ID file
    /// keeps no start then, so the audio can still tell it once it is on this Mac.
    func testTranscriptMadeAgainInHistoryKeepsNoStartWhileTheLengthIsInICloud() async throws {
        let cloud = FakeICloudAudio(isLocal: true)
        let (viewModel, history, record, completion) = try await makeRecordingWithHistoryRecord(
            fileDownloader: cloud.downloader
        )
        await viewModel.waitForSpeakerTranscriptFiles()
        let audioURL = URL(fileURLWithPath: completion.audioFilePath)
        let identityURL = audioURL.appendingPathExtension("recording-id.json")
        let receiptURL = audioURL.appendingPathExtension("transcript-ready.json")
        let stopped = Date(timeIntervalSince1970: 1_797_000_000)
        try JSONSerialization.data(withJSONObject: ["recording_id": completion.recordingID.uuidString]).write(to: identityURL)
        var receiptObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as? [String: Any])
        receiptObject["recorded_at"] = stopped.timeIntervalSince1970
        receiptObject["duration_seconds"] = nil
        try JSONSerialization.data(withJSONObject: receiptObject).write(to: receiptURL)
        try FileManager.default.setAttributes([.creationDate: stopped, .modificationDate: stopped], ofItemAtPath: audioURL.path)
        cloud.isLocal = false

        try promote("Good morning. Hello again.", in: record, of: history)
        await viewModel.waitForSpeakerTranscriptFiles()

        let receipt = try JSONDecoder().decode(RecorderTranscriptReadyPayload.self, from: Data(contentsOf: receiptURL))
        XCTAssertEqual(receipt.text, "Good morning. Hello again.")
        XCTAssertEqual(receipt.recordedAt, stopped)
        let identity = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: identityURL)) as? [String: Any])
        XCTAssertNil(identity["started_at"])
    }

    /// A transcript made again in History without word timestamps removes the older
    /// timestamps file; one made for a recording whose audio is gone still reaches
    /// the files beside it.
    func testTranscriptMadeAgainInHistoryReachesTheFilesOfARecordingWithoutAudio() async throws {
        let (viewModel, history, record, completion) = try await makeRecordingWithHistoryRecord()
        let audioURL = URL(fileURLWithPath: completion.audioFilePath)
        let timestampsURL = TranscriptTimestampsFile.url(besideAudio: audioURL)
        try Data("{}".utf8).write(to: timestampsURL)
        try FileManager.default.removeItem(at: audioURL)
        var completions: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { completions.append(payload) }
        }

        try promote("Good morning. Hello again.", in: record, of: history)
        await viewModel.waitForSpeakerTranscriptFiles()

        XCTAssertEqual(try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8), "Good morning. Hello again.")
        let receipt = try JSONDecoder().decode(
            RecorderTranscriptReadyPayload.self,
            from: Data(contentsOf: audioURL.appendingPathExtension("transcript-ready.json"))
        )
        XCTAssertEqual(receipt.text, "Good morning. Hello again.")
        XCTAssertEqual(receipt.durationSeconds, completion.durationSeconds)
        XCTAssertFalse(FileManager.default.fileExists(atPath: timestampsURL.path), "A stale timestamps file goes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertEqual(completions.map(\.text), ["Good morning. Hello again."])

        // Without the files beside it, nothing is written.
        let directory = audioURL.deletingLastPathComponent()
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: file)
        }
        try promote("Something else entirely.", in: record, of: history)
        await viewModel.waitForSpeakerTranscriptFiles()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertEqual(completions.count, 1)
    }

    /// A version chosen in History while the one chosen before it still looks for the
    /// recording's audio becomes the recording's transcript, although the earlier one
    /// is written after it was chosen. Each completion keeps the time it was saved, so
    /// a client that asks for completions since the last one it got misses none.
    func testVersionChosenLastInHistoryWinsOverOneWrittenAfterIt() async throws {
        let (viewModel, history, record, completion) = try await makeRecordingWithHistoryRecord()
        await viewModel.waitForSpeakerTranscriptFiles()
        var ready: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { ready.append(payload) }
        }
        var choseLaterVersion: Date?
        viewModel.audioLookupFinishedForTesting = { [self] in
            guard choseLaterVersion == nil else { return }
            choseLaterVersion = Date()
            do {
                try promote("Good evening. Bye.", in: record, of: history)
            } catch {
                XCTFail("\(error)")
            }
            try? await Task.sleep(for: .milliseconds(20))
        }

        try promote("Good morning. Hello again.", in: record, of: history)
        await viewModel.waitForSpeakerTranscriptFiles()

        let laterVersionChosenAt = try XCTUnwrap(choseLaterVersion)
        XCTAssertEqual(history.record(withID: record.id)?.rawText, "Good evening. Bye.")
        XCTAssertEqual(ready.map(\.text), ["Good morning. Hello again.", "Good evening. Bye."])
        let earlierWritten = try XCTUnwrap(ready.first).completedAt.timeIntervalSince1970
        XCTAssertGreaterThan(earlierWritten, laterVersionChosenAt.timeIntervalSince1970, "Saved after the later choice")
        let receipt = try JSONDecoder().decode(
            RecorderTranscriptReadyPayload.self,
            from: Data(contentsOf: URL(fileURLWithPath: completion.audioFilePath).appendingPathExtension("transcript-ready.json"))
        )
        XCTAssertEqual(receipt.text, "Good evening. Bye.")
        XCTAssertEqual(try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8), "Good evening. Bye.")
        EventBus.shared.emissionObserverForTesting = nil
    }

    /// A dictation transcribed again in History leaves the Recorder's files and
    /// plugins alone.
    func testDictationMadeAgainInHistoryLeavesRecordingsAlone() async throws {
        let (viewModel, history, _, completion) = try await makeRecordingWithHistoryRecord()
        let receiptURL = URL(fileURLWithPath: completion.audioFilePath).appendingPathExtension("transcript-ready.json")
        let receiptBefore = try Data(contentsOf: receiptURL)
        let textBefore = try Data(contentsOf: URL(fileURLWithPath: completion.transcriptFilePath))
        let dictationID = UUID()
        XCTAssertTrue(history.addRecord(
            id: dictationID, rawText: "Hello. Hi.", finalText: "Hello. Hi.", appName: "Notes",
            appBundleIdentifier: nil, durationSeconds: 2, language: "en", engineUsed: "groq"
        ))
        var events: [TypeWhisperEvent] = []
        EventBus.shared.emissionObserverForTesting = { event in
            switch event {
            case .recorderTranscriptReady, .recorderTranscriptUpdated: events.append(event)
            default: break
            }
        }

        try promote("Good morning. Hello again.", in: try XCTUnwrap(history.record(withID: dictationID)), of: history)
        await viewModel.waitForSpeakerTranscriptFiles()

        XCTAssertEqual(history.record(withID: dictationID)?.rawText, "Good morning. Hello again.")
        XCTAssertEqual(try Data(contentsOf: receiptURL), receiptBefore)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: completion.transcriptFilePath)), textBefore)
        XCTAssertTrue(events.isEmpty)
    }

    /// Issue #1081: a recording gets a calendar event afterwards, or loses it, with the
    /// files a calendar recording has and an update for plugins. The audio keeps its name.
    func testChoosingAMeetingWritesItsFilesAndTellsPlugins() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Hello. Hi."))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager)
        viewModel.detectSpeakers = true
        viewModel.speakerRecordIntake = { _ in UUID() }
        viewModel.addingRecorderSpeakers = { payload, _ in
            var payload = payload
            payload.speakerState = "ready"
            payload.speakers = [RecorderSpeaker(id: "S1", name: "Anna", isMe: true), RecorderSpeaker(id: "S2", name: "Ben")]
            payload.speakerSegments = [
                RecorderSpeakerSegment(start: 0, end: 1, speaker: "S1", text: "Hello."),
                RecorderSpeakerSegment(start: 61, end: 62, speaker: "S2", text: "Hi."),
            ]
            return payload
        }
        var completions: [RecorderTranscriptReadyPayload] = []
        var updates: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { completions.append(payload) }
            if case .recorderTranscriptUpdated(let payload) = event { updates.append(payload) }
        }
        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        try await waitUntil("the completion is emitted") { completions.count == 1 }
        let completion = try XCTUnwrap(completions.first)
        let audioURL = URL(fileURLWithPath: completion.audioFilePath)
        let documentURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.json")
        let markdownURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.md")
        viewModel.loadRecordingsIfNeeded()
        try await waitForRecordingsToLoad(viewModel, count: 1)
        XCTAssertNil(viewModel.recordings.first?.calendarEvent)
        XCTAssertNil(completion.calendarEvent)

        let meeting = makeCalendarMeetingTranscriptMetadata(title: "Weekly sync")
        XCTAssertTrue(viewModel.setMeeting(meeting, for: try XCTUnwrap(viewModel.recordings.first)))
        await viewModel.waitForSpeakerTranscriptFiles()

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(RecordingTranscriptDocument.self, from: Data(contentsOf: documentURL))
        XCTAssertEqual(document.calendarEvent, meeting)
        XCTAssertEqual(document.text, "Hello. Hi.", "The document keeps the engine's text, as for a calendar recording")
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains(#"title: "Weekly sync""#))
        XCTAssertTrue(markdown.contains("**Anna** (0:00)\n\nHello.\n\n**Ben** (1:01)\n\nHi."), markdown)
        let receiptRecordings = try await viewModel.apiRecorderRecordings()
        let receipt = try XCTUnwrap(receiptRecordings.first)
        XCTAssertEqual(receipt.calendarEvent?.title, "Weekly sync")
        XCTAssertEqual(receipt.markdownFilePath, markdownURL.path)
        XCTAssertEqual(receipt.completionID, completion.completionID, "The transcript itself did not change")
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.last?.calendarEvent?.title, "Weekly sync")
        XCTAssertEqual(updates.last?.markdownFilePath, markdownURL.path)
        XCTAssertEqual(updates.last?.speakers?.map(\.name), ["Anna", "Ben"])
        XCTAssertNotEqual(updates.last?.completionID, completion.completionID)
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.calendarEvent == meeting }
        XCTAssertEqual(viewModel.recordings.first?.url.lastPathComponent, audioURL.lastPathComponent)

        XCTAssertTrue(viewModel.setMeeting(nil, for: try XCTUnwrap(viewModel.recordings.first)))
        await viewModel.waitForSpeakerTranscriptFiles()

        XCTAssertFalse(FileManager.default.fileExists(atPath: documentURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markdownURL.path))
        let clearedRecordings = try await viewModel.apiRecorderRecordings()
        let cleared = try XCTUnwrap(clearedRecordings.first)
        XCTAssertNil(cleared.calendarEvent)
        XCTAssertNil(cleared.markdownFilePath)
        XCTAssertEqual(updates.count, 2)
        XCTAssertNil(updates.last?.calendarEvent)
        XCTAssertNil(updates.last?.markdownFilePath)
        XCTAssertEqual(
            try String(contentsOfFile: completion.transcriptFilePath, encoding: .utf8),
            "[0:00] Anna: Hello.\n\n[1:01] Ben: Hi.",
            "The plain transcript keeps its speakers"
        )
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.calendarEvent == nil }
    }

    /// The Recorder writes the file once the recording stops, so its creation
    /// date is the end. The meeting search starts where the recording began.
    func testARecordingStartsItsLengthBeforeItsFileWasWritten() async throws {
        let directory = makeTemporaryDirectory()
        let audioURL = directory.appendingPathComponent("Standup.wav")
        try writePCMFile(at: audioURL, frameCount: 60 * 8_000, sampleRate: 8_000, channelCount: 1, sample: 0)
        let stopped = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.creationDate: stopped, .modificationDate: stopped], ofItemAtPath: audioURL.path)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            recorderService: makeRecorderService(recordingsDirectory: directory)
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        let item = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertEqual(item.duration, 60, accuracy: 0.1)
        XCTAssertEqual(item.startedAt.timeIntervalSince1970, stopped.timeIntervalSince1970 - 60, accuracy: 0.1)
    }

    /// The transcript's `recorded_at` is when the recording began, not when its file
    /// was written at the stop, as for a recording of microphone and system audio.
    func testTranscriptNamesWhenTheRecordingBegan() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("saved transcript"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let audioURL = directory.appendingPathComponent("Standup.wav")
        try writePCMFile(at: audioURL, frameCount: 60 * 8_000, sampleRate: 8_000, channelCount: 1, sample: 0)
        let stopped = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes([.creationDate: stopped, .modificationDate: stopped], ofItemAtPath: audioURL.path)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        var events: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { events.append(payload) }
        }
        try await waitForRecordingsToLoad(viewModel, count: 1)
        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(viewModel)

        let recordedAt = try XCTUnwrap(events.first?.recordedAt)
        XCTAssertEqual(recordedAt.timeIntervalSince1970, stopped.timeIntervalSince1970 - 60, accuracy: 0.1)
    }

    /// A recording the Recorder made keeps the start of its session, also when its file
    /// was written long after the stop, as mixing a long recording can take a while:
    /// the file gets it as its creation date, and its transcripts keep it also after a
    /// copy of the file lost that date.
    func testTranscriptKeepsTheStartOfTheRecordingSession() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("saved transcript"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let mixedURL = makeTemporaryDirectory().appendingPathComponent("mixed.wav")
        try writePCMFile(at: mixedURL, frameCount: 60 * 8_000, sampleRate: 8_000, channelCount: 1, sample: 0.25)
        let written = Date().addingTimeInterval(3_600)
        let recorderService = makeRecorderService(recordingsDirectory: directory)
        recorderService.stopRecordingOverride = { outputURL in
            try FileManager.default.removeItem(at: outputURL)
            try FileManager.default.copyItem(at: mixedURL, to: outputURL)
            try FileManager.default.setAttributes(
                [.creationDate: written, .modificationDate: written], ofItemAtPath: outputURL.path
            )
            return outputURL
        }
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: recorderService
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false
        var events: [RecorderTranscriptReadyPayload] = []
        func observeEvents() {
            EventBus.shared.emissionObserverForTesting = { event in
                if case .recorderTranscriptReady(let payload) = event { events.append(payload) }
            }
        }
        observeEvents()
        // The start a view model that reads the folder anew lists, as after a relaunch.
        func listedStart() async throws -> Date {
            let reloaded = makeViewModel(
                defaults: try makeDefaults(),
                recorderService: makeRecorderService(recordingsDirectory: directory)
            )
            reloaded.loadRecordings()
            try await waitForRecordingsToLoad(reloaded, count: 1)
            // A new view model starts with a new event bus.
            observeEvents()
            return try XCTUnwrap(reloaded.recordings.first).startedAt
        }

        _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        let startedAt = try XCTUnwrap(viewModel.currentSession?.startedAt)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the transcript was saved") { events.count == 1 }
        try await waitForRecorderState(viewModel, .idle)
        try await waitForRecordingsToLoad(viewModel, count: 1)
        let audioPath = try XCTUnwrap(events.first).audioFilePath
        let created = try FileManager.default.attributesOfItem(atPath: audioPath)[.creationDate] as? Date
        XCTAssertEqual(try XCTUnwrap(created).timeIntervalSince1970, startedAt.timeIntervalSince1970, accuracy: 0.01)
        // A copy of the file can lose that date; the start the Recorder saved stays, in
        // the list too.
        try FileManager.default.setAttributes([.creationDate: written, .modificationDate: written], ofItemAtPath: audioPath)
        let listedWithID = try await listedStart()
        XCTAssertEqual(listedWithID.timeIntervalSince1970, startedAt.timeIntervalSince1970, accuracy: 0.01)
        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(viewModel)
        // With a damaged ID file the receipt still holds the start, in the list as well,
        // and the ID file written again keeps it, so a receipt damaged afterwards does
        // not lose it either.
        try Data("{truncated".utf8).write(to: URL(fileURLWithPath: audioPath + ".recording-id.json"))
        let listedWithReceipt = try await listedStart()
        XCTAssertEqual(listedWithReceipt.timeIntervalSince1970, startedAt.timeIntervalSince1970, accuracy: 0.01)
        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(viewModel)
        try Data("{truncated".utf8).write(to: URL(fileURLWithPath: audioPath + ".transcript-ready.json"))
        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(viewModel)

        XCTAssertEqual(events.count, 4)
        for event in events {
            let recordedAt = try XCTUnwrap(event.recordedAt)
            XCTAssertEqual(recordedAt.timeIntervalSince1970, startedAt.timeIntervalSince1970, accuracy: 0.001)
        }
    }

    /// A recording from before completion receipts has only its `.txt`. Its meeting
    /// files carry that transcript.
    func testChoosingAMeetingForAnOlderRecordingKeepsItsTranscript() async throws {
        try preserveStandardDefaults()
        setupPluginManager()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let audioURL = directory.appendingPathComponent("Planning.wav")
        try Data("audio".utf8).write(to: audioURL)
        try "Let's plan the launch.".write(
            to: audioURL.deletingPathExtension().appendingPathExtension("txt"),
            atomically: true,
            encoding: .utf8
        )
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory)
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        let meeting = makeCalendarMeetingTranscriptMetadata(title: "Launch planning")
        XCTAssertTrue(viewModel.setMeeting(meeting, for: try XCTUnwrap(viewModel.recordings.first)))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(
            RecordingTranscriptDocument.self,
            from: Data(contentsOf: audioURL.deletingPathExtension().appendingPathExtension("transcript.json"))
        )
        XCTAssertEqual(document.calendarEvent, meeting)
        XCTAssertEqual(document.text, "Let's plan the launch.")
        let markdown = try String(
            contentsOf: audioURL.deletingPathExtension().appendingPathExtension("transcript.md"),
            encoding: .utf8
        )
        XCTAssertTrue(markdown.contains("Let's plan the launch."), markdown)
    }

    /// A recording with a meeting chosen and a transcript made right after, from
    /// its row as it was before the meeting.
    private func makeTranscribedMeetingRecording() async throws -> (
        viewModel: AudioRecorderViewModel, audioURL: URL, meeting: CalendarMeetingTranscriptMetadata
    ) {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Let's plan the launch."))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let audioURL = directory.appendingPathComponent("Planning.wav")
        try Data("audio".utf8).write(to: audioURL)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)
        let rowBeforeTheMeeting = try XCTUnwrap(viewModel.recordings.first)

        let meeting = makeCalendarMeetingTranscriptMetadata(title: "Launch planning")
        XCTAssertTrue(viewModel.setMeeting(meeting, for: rowBeforeTheMeeting))
        viewModel.transcribeRecording(rowBeforeTheMeeting)
        try await waitForRetranscriptionToFinish(viewModel)
        await viewModel.waitForSpeakerTranscriptFiles()
        return (viewModel, audioURL, meeting)
    }

    func testATranscriptStartedFromTheRowBeforeItsMeetingKeepsTheMeeting() async throws {
        let (viewModel, audioURL, meeting) = try await makeTranscribedMeetingRecording()

        let receipts = try await viewModel.apiRecorderRecordings()
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt.text, "Let's plan the launch.")
        XCTAssertEqual(receipt.calendarEvent?.title, "Launch planning")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(
            RecordingTranscriptDocument.self,
            from: Data(contentsOf: audioURL.deletingPathExtension().appendingPathExtension("transcript.json"))
        )
        XCTAssertEqual(document.calendarEvent, meeting)
        XCTAssertEqual(document.text, "Let's plan the launch.")
    }

    /// Removing the meeting is one change: a file that cannot be removed leaves
    /// the receipt and the meeting's files as they were.
    func testAMeetingFileThatCannotBeRemovedKeepsTheMeeting() async throws {
        let (viewModel, audioURL, meeting) = try await makeTranscribedMeetingRecording()
        let documentURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.json")
        let markdownURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.md")
        let markdown = try Data(contentsOf: markdownURL)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: markdownURL.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: markdownURL.path) }
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.calendarEvent == meeting }

        XCTAssertFalse(viewModel.setMeeting(nil, for: try XCTUnwrap(viewModel.recordings.first)))

        XCTAssertNotNil(viewModel.errorMessage)
        let receipts = try await viewModel.apiRecorderRecordings()
        let receipt = try XCTUnwrap(receipts.first)
        XCTAssertEqual(receipt.calendarEvent?.title, "Launch planning")
        XCTAssertEqual(receipt.markdownFilePath, markdownURL.path)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(
            try decoder.decode(RecordingTranscriptDocument.self, from: Data(contentsOf: documentURL)).calendarEvent,
            meeting
        )
        XCTAssertEqual(try Data(contentsOf: markdownURL), markdown)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: audioURL.deletingLastPathComponent().path)
            .filter { $0.hasSuffix(".backup") || $0.hasSuffix(".staged") }
        XCTAssertEqual(leftovers, [])
    }

    /// Speakers that cannot be written into the files show the error. The new
    /// meeting is saved and goes out to plugins all the same, with the speakers.
    func testSpeakersThatCannotBeWrittenAfterAMeetingChangeShowTheError() async throws {
        let (viewModel, audioURL, _) = try await makeTranscribedMeetingRecording()
        viewModel.addingRecorderSpeakers = { payload, _ in
            var payload = payload
            payload.speakerState = "ready"
            payload.speakers = [RecorderSpeaker(id: "S1", name: "Anna", isMe: true)]
            payload.speakerSegments = [RecorderSpeakerSegment(start: 0, end: 1, speaker: "S1", text: "Let's plan the launch.")]
            return payload
        }
        var updates: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptUpdated(let payload) = event { updates.append(payload) }
        }
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: transcriptURL.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: transcriptURL.path) }
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.calendarEvent != nil }
        XCTAssertNil(viewModel.errorMessage)

        let review = makeCalendarMeetingTranscriptMetadata(eventIdentifier: "event-2", title: "Launch review")
        XCTAssertTrue(viewModel.setMeeting(review, for: try XCTUnwrap(viewModel.recordings.first)))
        await viewModel.waitForSpeakerTranscriptFiles()

        XCTAssertNotNil(viewModel.errorMessage, "The speakers are not in the files")
        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "Let's plan the launch.")
        XCTAssertEqual(updates.map(\.calendarEvent?.title), ["Launch review"])
        XCTAssertEqual(updates.last?.speakers?.map(\.name), ["Anna"])
    }

    /// Issue #1558: a recording transcribed while Detect Speakers was off has a
    /// `.txt` but no speaker record; transcribing it again must add one.
    func testTranscribingAgainAddsTheSpeakerRecordARecordingDoesNotHaveYet() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Meeting notes"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let defaults = try makeDefaults()
        let first = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager, recordingsDirectory: directory)
        first.detectSpeakers = false
        var firstInputs: [SpeakerRecordingInput] = []
        first.speakerRecordIntake = { input in
            firstInputs.append(input)
            return UUID()
        }
        let sessionID = try await first.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try first.apiStopRecording()
        _ = try await waitForRecorderSession(first, id: sessionID, status: .completed)
        XCTAssertTrue(firstInputs.isEmpty)
        let completions = try await first.apiRecorderRecordings()
        let original = try XCTUnwrap(completions.first)

        let reloaded = makeViewModel(
            defaults: defaults, modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        reloaded.detectSpeakers = true
        var inputs: [SpeakerRecordingInput] = []
        reloaded.speakerRecordIntake = { input in
            inputs.append(input)
            return UUID()
        }
        try await waitForRecordingsToLoad(reloaded, count: 1)
        reloaded.transcribeRecording(try XCTUnwrap(reloaded.recordings.first))
        try await waitForRetranscriptionToFinish(reloaded)

        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs.first?.recorderRecordingID, original.recordingID)
        XCTAssertEqual(inputs.first?.source, .recorder)
    }

    // Issue #1553: Whisper writes text for the quiet start of a call.
    func testRecorderSendsOnlySpeechToTheEngineAndKeepsRecordingTimes() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .timed(
            text: "Hello there. See you Thursday.",
            segments: [
                PluginTranscriptionSegment(text: "Hello there.", start: 1, end: 9),
                // Starts in the pause between the two parts.
                PluginTranscriptionSegment(text: "See you Thursday.", start: 10.2, end: 14),
            ],
            words: [PluginWordTiming(text: "Thursday.", start: 12, end: 14)]
        ))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        let samples = Array(repeating: Float(0.25), count: Int(60 * sampleRate))
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples,
            speechRegionDetector: FixedSpeechRegionDetector(regions: [10...20, 40...45])
        )
        viewModel.detectSpeakers = true
        var inputs: [SpeakerRecordingInput] = []
        viewModel.speakerRecordIntake = { input in
            inputs.append(input)
            return UUID()
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(session.text, "Hello there. See you Thursday.")
        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "groq") as? AudioRecorderMockTranscriptionPlugin
        )
        XCTAssertEqual(plugin.requests.count, 1)
        // 10 s and 5 s of speech with a half-second pause between them.
        XCTAssertEqual(plugin.requests.first?.audioSampleCount, Int(15.5 * sampleRate))

        let input = try XCTUnwrap(inputs.first)
        XCTAssertEqual(input.samples.count, samples.count)
        XCTAssertEqual(input.result.duration, 60, accuracy: 0.001)
        XCTAssertEqual(input.result.segments.map(\.start), [11, 40])
        XCTAssertEqual(input.result.segments.map(\.end), [19, 43.5])
        XCTAssertEqual(input.result.words, [TranscriptionWord(text: "Thursday.", start: 41.5, end: 43.5)])

        // The word timestamps go next to the recording, in recording time.
        let audioURL = URL(fileURLWithPath: try XCTUnwrap(session.outputFile))
        let timestamps = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: TranscriptTimestampsFile.url(besideAudio: audioURL))
        ) as? [String: Any])
        XCTAssertEqual(timestamps["text"] as? String, "Hello there. See you Thursday.")
        let words = try XCTUnwrap(timestamps["words"] as? [[String: Any]])
        XCTAssertEqual(words.first?["word"] as? String, "Thursday.")
        XCTAssertEqual(words.first?["start"] as? Double, 41.5)
        XCTAssertEqual(words.first?["end"] as? Double, 43.5)
    }

    // Issue #2144: a dictation on the meeting's local engine waited for the whole meeting.
    func testLocalEngineGetsALongRecordingInPartsAndADictationGoesFirst() async throws {
        try preserveStandardDefaults()
        let plugin = AudioRecorderMockTranscriptionPlugin(
            providerId: "local-engine",
            displayName: "Local Engine",
            models: [PluginModelInfo(id: "local-model", displayName: "Local Model")],
            selectedModelId: "local-model",
            behavior: .timed(
                text: "Part.",
                segments: [PluginTranscriptionSegment(text: "Part.", start: 1, end: 2)],
                words: [PluginWordTiming(text: "Part.", start: 1, end: 2)]
            )
        )
        setupLocalPluginManager(plugin)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("local-engine")
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        // Five minutes with a quiet second after 100 and 200 seconds.
        var samples = Array(repeating: Float(0.25), count: Int(300 * sampleRate))
        for quietStart in [100.0, 200.0] {
            let start = Int(quietStart * sampleRate)
            samples.replaceSubrange(start..<(start + Int(sampleRate)), with: repeatElement(0, count: Int(sampleRate)))
        }
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples
        )
        viewModel.detectSpeakers = true
        var inputs: [SpeakerRecordingInput] = []
        viewModel.speakerRecordIntake = { input in
            inputs.append(input)
            return UUID()
        }

        // A dictation on the same engine records while the Recorder stops.
        modelManager.beginDictationModelPrewarm(engineOverrideId: "local-engine")
        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(plugin.requests.isEmpty)

        let dictationSamples = Array(repeating: Float(0.25), count: Int(3 * sampleRate))
        _ = try await modelManager.transcribe(audioSamples: dictationSamples, language: nil, task: .transcribe)
        modelManager.endDictationModelPrewarm()
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        // The dictation first, then the parts, cut in the quiet seconds.
        XCTAssertEqual(
            plugin.requests.map(\.audioSampleCount),
            [dictationSamples.count, 1_612_800, 1_600_000, 1_587_200]
        )
        XCTAssertEqual(session.text, "Part. Part. Part.")
        let input = try XCTUnwrap(inputs.first)
        XCTAssertEqual(input.result.duration, 300, accuracy: 0.001)
        XCTAssertEqual(input.result.words.map(\.start), [1, 101.8, 201.8])
    }

    // Issue #2144: a dictation that starts while a part is transcribed goes before the next part.
    func testDictationThatStartsDuringAPartGoesBeforeTheNextPart() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate, providerIds: ["local-engine"], locality: "local")
        let modelManager = ModelManagerService()
        modelManager.selectProvider("local-engine")
        // A failing test must not leave the Recorder waiting for the dictation.
        addTeardownBlock { @MainActor in
            modelManager.endDictationModelPrewarm()
        }
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        // Five minutes with a quiet second after 100 and 200 seconds: three parts.
        var samples = Array(repeating: Float(0.25), count: Int(300 * sampleRate))
        for quietStart in [100.0, 200.0] {
            let start = Int(quietStart * sampleRate)
            samples.replaceSubrange(start..<(start + Int(sampleRate)), with: repeatElement(0, count: Int(sampleRate)))
        }
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples
        )

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first part started") { await gate.waitingCount == 1 }

        // The dictation starts during the first part; the second part waits for it.
        modelManager.beginDictationModelPrewarm(engineOverrideId: "local-engine")
        await gate.finishNext(.text("Part."))
        try await Task.sleep(for: .milliseconds(300))
        let startedDuringDictation = await gate.startedMarkers.count
        XCTAssertEqual(startedDuringDictation, 1)

        modelManager.endDictationModelPrewarm()
        try await waitUntil("the second part started") { await gate.waitingCount == 1 }
        await gate.finishNext(.text("Part."))
        try await waitUntil("the third part started") { await gate.waitingCount == 1 }
        await gate.finishNext(.text("Part."))
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(session.text, "Part. Part. Part.")
        let startedParts = await gate.startedMarkers.count
        XCTAssertEqual(startedParts, 3)
    }

    // With its own model the Recorder kept the engine until the running part ended, so the
    // dictation's model only started loading then (#2193 follow-up).
    func testDictationStopsAPartOnTheRecordersOwnModelAndThePartRunsAgainAfterIt() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate, providerIds: ["local-engine"], locality: "local")
        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "local-engine") as? RecorderGatedTranscriptionPlugin
        )
        let modelManager = ModelManagerService()
        modelManager.selectProvider("local-engine")
        addTeardownBlock { @MainActor in
            modelManager.endDictationModelPrewarm()
        }
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        // Five minutes with a quiet second after 100 and 200 seconds: three parts.
        var samples = Array(repeating: Float(0.25), count: Int(300 * sampleRate))
        for quietStart in [100.0, 200.0] {
            let start = Int(quietStart * sampleRate)
            samples.replaceSubrange(start..<(start + Int(sampleRate)), with: repeatElement(0, count: Int(sampleRate)))
        }
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples
        )
        viewModel.selectedModel = "meeting-model"

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first part started") { await gate.waitingCount == 1 }
        XCTAssertEqual(plugin.selectedModelId, "meeting-model")

        // The dictation starts during the first part: the part stops and the dictation's model
        // comes back at once.
        modelManager.beginDictationModelPrewarm(engineOverrideId: "local-engine")
        try await waitUntil("the first part stopped") { await gate.cancelledCount == 1 }
        try await waitUntil("the dictation's model is back") { plugin.selectedModelId == "gated-model" }
        try await Task.sleep(for: .milliseconds(200))
        let startedDuringDictation = await gate.startedMarkers.count
        XCTAssertEqual(startedDuringDictation, 1)

        // After the dictation the first part runs again, then the others.
        modelManager.endDictationModelPrewarm()
        for part in ["first", "second", "third"] {
            try await waitUntil("the \(part) part started") { await gate.waitingCount == 1 }
            await gate.finishNext(.text("Part."))
        }
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(session.text, "Part. Part. Part.")
        let startedParts = await gate.startedMarkers.count
        XCTAssertEqual(startedParts, 4)
        XCTAssertEqual(plugin.selections, ["meeting-model", "gated-model", "meeting-model", "gated-model"])
    }

    // A part on the dictation's own model would not free the engine sooner, so it keeps running.
    func testDictationOnTheRecordersModelLetsThePartFinish() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate, providerIds: ["local-engine"], locality: "local")
        let modelManager = ModelManagerService()
        modelManager.selectProvider("local-engine")
        addTeardownBlock { @MainActor in
            modelManager.endDictationModelPrewarm()
        }
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        // Five minutes with a quiet second after 100 and 200 seconds: three parts.
        var samples = Array(repeating: Float(0.25), count: Int(300 * sampleRate))
        for quietStart in [100.0, 200.0] {
            let start = Int(quietStart * sampleRate)
            samples.replaceSubrange(start..<(start + Int(sampleRate)), with: repeatElement(0, count: Int(sampleRate)))
        }
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples
        )
        viewModel.selectedModel = "meeting-model"

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first part started") { await gate.waitingCount == 1 }

        // A workflow dictation with the Recorder's model starts during the first part.
        modelManager.beginDictationModelPrewarm(engineOverrideId: "local-engine", cloudModelOverride: "meeting-model")
        try await Task.sleep(for: .milliseconds(300))
        let cancelledDuringDictation = await gate.cancelledCount
        XCTAssertEqual(cancelledDuringDictation, 0)
        await gate.finishNext(.text("Part."))

        modelManager.endDictationModelPrewarm()
        for part in ["second", "third"] {
            try await waitUntil("the \(part) part started") { await gate.waitingCount == 1 }
            await gate.finishNext(.text("Part."))
        }
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(session.text, "Part. Part. Part.")
        let startedParts = await gate.startedMarkers.count
        XCTAssertEqual(startedParts, 3)
    }

    // A workflow that saved the earlier ID of a renamed model uses the Recorder's model, so the
    // part keeps running.
    func testDictationWithTheEarlierIDOfTheRecordersModelLetsThePartFinish() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate, providerIds: ["local-engine"], locality: "local")
        let modelManager = ModelManagerService()
        modelManager.selectProvider("local-engine")
        addTeardownBlock { @MainActor in
            modelManager.endDictationModelPrewarm()
        }
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        // Five minutes with a quiet second after 100 and 200 seconds: three parts.
        var samples = Array(repeating: Float(0.25), count: Int(300 * sampleRate))
        for quietStart in [100.0, 200.0] {
            let start = Int(quietStart * sampleRate)
            samples.replaceSubrange(start..<(start + Int(sampleRate)), with: repeatElement(0, count: Int(sampleRate)))
        }
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples
        )
        viewModel.selectedModel = "meeting-model"

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first part started") { await gate.waitingCount == 1 }

        modelManager.beginDictationModelPrewarm(engineOverrideId: "local-engine", cloudModelOverride: "old-meeting-model")
        try await Task.sleep(for: .milliseconds(300))
        let cancelledDuringDictation = await gate.cancelledCount
        XCTAssertEqual(cancelledDuringDictation, 0)
        await gate.finishNext(.text("Part."))

        modelManager.endDictationModelPrewarm()
        for part in ["second", "third"] {
            try await waitUntil("the \(part) part started") { await gate.waitingCount == 1 }
            await gate.finishNext(.text("Part."))
        }
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(session.text, "Part. Part. Part.")
        let startedParts = await gate.startedMarkers.count
        XCTAssertEqual(startedParts, 3)
    }

    // On an engine that already had the Recorder's model selected, a part kept running when a
    // workflow moved the dictation to another model of the engine.
    func testWorkflowModelOfADictationStopsAPartThatDidNotSwitchTheModel() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate, providerIds: ["local-engine"], locality: "local")
        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "local-engine") as? RecorderGatedTranscriptionPlugin
        )
        plugin.selectedModelId = "meeting-model"
        let modelManager = ModelManagerService()
        modelManager.selectProvider("local-engine")
        addTeardownBlock { @MainActor in
            modelManager.endDictationModelPrewarm()
        }
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        // Five minutes with a quiet second after 100 and 200 seconds: three parts.
        var samples = Array(repeating: Float(0.25), count: Int(300 * sampleRate))
        for quietStart in [100.0, 200.0] {
            let start = Int(quietStart * sampleRate)
            samples.replaceSubrange(start..<(start + Int(sampleRate)), with: repeatElement(0, count: Int(sampleRate)))
        }
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples
        )
        viewModel.selectedModel = "meeting-model"

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first part started") { await gate.waitingCount == 1 }

        // A dictation on the selected model lets the part run; its workflow then picks the
        // engine's other model, and the part stops.
        modelManager.beginDictationModelPrewarm(engineOverrideId: "local-engine")
        try await Task.sleep(for: .milliseconds(300))
        let cancelledBeforeWorkflow = await gate.cancelledCount
        XCTAssertEqual(cancelledBeforeWorkflow, 0)
        modelManager.beginDictationModelPrewarm(engineOverrideId: "local-engine", cloudModelOverride: "gated-model")
        try await waitUntil("the first part stopped") { await gate.cancelledCount == 1 }

        modelManager.endDictationModelPrewarm()
        for part in ["first", "second", "third"] {
            try await waitUntil("the \(part) part started") { await gate.waitingCount == 1 }
            await gate.finishNext(.text("Part."))
        }
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(session.text, "Part. Part. Part.")
        let startedParts = await gate.startedMarkers.count
        XCTAssertEqual(startedParts, 4)
        XCTAssertEqual(plugin.selections, [])
    }

    // A meeting in parts switched the engine to the Recorder's model and back for every part, so
    // Cohere Transcribe (Local) and Parakeet loaded both models again for each part.
    func testRecorderKeepsItsModelForAllPartsOfARecording() async throws {
        try preserveStandardDefaults()
        let plugin = AudioRecorderMockTranscriptionPlugin(
            providerId: "local-engine",
            displayName: "Local Engine",
            models: [
                PluginModelInfo(id: "dictation-model", displayName: "Dictation Model"),
                PluginModelInfo(id: "meeting-model", displayName: "Meeting Model"),
            ],
            selectedModelId: "dictation-model",
            behavior: .success("Part.")
        )
        setupLocalPluginManager(plugin)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("local-engine")
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        // Five minutes with a quiet second after 100 and 200 seconds: three parts.
        var samples = Array(repeating: Float(0.25), count: Int(300 * sampleRate))
        for quietStart in [100.0, 200.0] {
            let start = Int(quietStart * sampleRate)
            samples.replaceSubrange(start..<(start + Int(sampleRate)), with: repeatElement(0, count: Int(sampleRate)))
        }
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples
        )
        viewModel.selectedModel = "meeting-model"

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(session.text, "Part. Part. Part.")
        XCTAssertEqual(plugin.requests.count, 3)
        // One switch to the meeting's model and one back, not a pair for every part.
        XCTAssertEqual(plugin.selectedModelOverrides, ["meeting-model", "dictation-model"])
        XCTAssertEqual(plugin.selectedModelId, "dictation-model")
    }

    func testRecorderDoesNotTranscribeARecordingWithoutSpeech() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Продолжение следует..."))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            speechRegionDetector: FixedSpeechRegionDetector(regions: [])
        )

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        // A preview the engine wrote for the silence must not become the transcript.
        viewModel.partialText = "Thank you."
        _ = try viewModel.apiStopRecording()
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)

        let noSpeech = String(localized: "recorder.noSpeechDetectedError")
        XCTAssertNil(session.text)
        XCTAssertTrue(session.error?.contains(noSpeech) == true)
        XCTAssertEqual(viewModel.partialText, "")
        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "groq") as? AudioRecorderMockTranscriptionPlugin
        )
        XCTAssertTrue(plugin.requests.isEmpty)

        // An early library load can still show the recording without its failure.
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertNil(recording.transcript)
        XCTAssertEqual(recording.transcriptionFailure?.phase, .emptyResult)
        XCTAssertEqual(recording.transcriptionFailure?.providerError, noSpeech)
    }

    func testRecorderTranscribesTheWholeRecordingWhenSpeechDetectionFails() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("whole recording"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let samples = Array(repeating: Float(0.25), count: Int(3 * AudioRecorderService.transcriptionSampleRate))
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            samples: samples,
            speechRegionDetector: FailingSpeechRegionDetector()
        )

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)

        XCTAssertEqual(session.text, "whole recording")
        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "groq") as? AudioRecorderMockTranscriptionPlugin
        )
        XCTAssertEqual(plugin.requests.map(\.audioSampleCount), [samples.count])
    }

    func testRetranscribingARecordingWithoutSpeechKeepsTheTranscriptAndRecordsNoSpeech() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Субтитры создавал DimaTorzok"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        try Data("audio".utf8).write(to: audioURL)
        try "keep me".write(to: transcriptURL, atomically: true, encoding: .utf8)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in Array(repeating: 0.25, count: 32_000) },
            speechRegionDetector: FixedSpeechRegionDetector(regions: [])
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: { $0.recordings.first?.transcriptionFailure != nil }
        )

        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "keep me")
        let failure = try XCTUnwrap(viewModel.recordings.first?.transcriptionFailure)
        XCTAssertEqual(failure.phase, .emptyResult)
        XCTAssertEqual(failure.providerError, String(localized: "recorder.noSpeechDetectedError"))
        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "groq") as? AudioRecorderMockTranscriptionPlugin
        )
        XCTAssertTrue(plugin.requests.isEmpty)
    }

    func testRecorderReadyCoversManualCalendarAndAPIRecordingsAfterReload() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("saved transcript"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let defaults = try makeDefaults()
        var emitted: [RecorderTranscriptReadyPayload] = []
        for (index, source) in ["manual", "calendar", "api"].enumerated() {
            let recorderService = makeRecorderService(
                recordingsDirectory: directory, outputURL: directory.appendingPathComponent("\(source).wav")
            )
            let viewModel = makeViewModel(defaults: defaults, modelManager: modelManager, recorderService: recorderService)
            viewModel.transcriptionEnabled = true
            viewModel.livePreviewEnabled = false
            EventBus.shared.emissionObserverForTesting = { event in
                if case .recorderTranscriptReady(let payload) = event { emitted.append(payload) }
            }
            switch source {
            case "manual":
                viewModel.startRecording()
                try await waitForRecorderState(viewModel, .recording)
                viewModel.stopRecording()
            case "calendar":
                let handle = try await viewModel.startCalendarMeetingRecording(
                    preferredBaseName: "Meeting", transcriptMetadata: makeCalendarMeetingTranscriptMetadata(title: "Meeting")
                )
                try viewModel.stopCalendarMeetingRecording(handle: handle)
            default:
                _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
                _ = try viewModel.apiStopRecording()
            }
            try await waitForRecorderState(viewModel, .idle)
            // The Recorder can be idle again before the transcript is saved and announced.
            try await waitUntil("the \(source) recording's transcript is ready") { emitted.count == index + 1 }
        }
        XCTAssertEqual(emitted.count, 3)
        let calendar = try XCTUnwrap(emitted.first(where: { $0.audioFilePath.hasSuffix("calendar.wav") }))
        let markdownPath = try XCTUnwrap(calendar.markdownFilePath)
        XCTAssertTrue(try String(contentsOfFile: markdownPath, encoding: .utf8).contains("saved transcript"))

        let reloaded = makeViewModel(defaults: defaults, recorderService: makeRecorderService(recordingsDirectory: directory))
        let restored = try await reloaded.apiRecorderRecordings()
        XCTAssertEqual(restored, emitted)
        XCTAssertEqual(Set(emitted.map(\.recordingID)).count, 3)
        let last = try XCTUnwrap(emitted.last)
        let inclusive = try await reloaded.apiRecorderRecordings(since: last.completedAt)
        let future = try await reloaded.apiRecorderRecordings(since: last.completedAt.addingTimeInterval(1))
        XCTAssertEqual(inclusive, [last])
        XCTAssertTrue(future.isEmpty)

        try FileManager.default.removeItem(atPath: markdownPath)
        let withoutMarkdown = try await reloaded.apiRecorderRecordings()
        XCTAssertNil(withoutMarkdown.first(where: { $0.recordingID == calendar.recordingID })?.markdownFilePath)
        try FileManager.default.removeItem(atPath: last.transcriptFilePath)
        let withoutTranscript = try await reloaded.apiRecorderRecordings()
        XCTAssertFalse(withoutTranscript.contains(where: { $0.recordingID == last.recordingID }))
    }

    func testRecorderRetranscriptionKeepsIDAndDeletionRemovesReceipt() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("saved transcript"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let defaults = try makeDefaults()
        let firstModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager, recordingsDirectory: directory)
        let sessionID = try await firstModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try firstModel.apiStopRecording()
        _ = try await waitForRecorderSession(firstModel, id: sessionID, status: .completed)
        let initialCompletions = try await firstModel.apiRecorderRecordings()
        let original = try XCTUnwrap(initialCompletions.first)

        let reloaded = makeViewModel(
            defaults: defaults, modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        var events: [RecorderTranscriptReadyPayload] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { events.append(payload) }
        }
        try await waitForRecordingsToLoad(reloaded, count: 1)
        reloaded.transcribeRecording(try XCTUnwrap(reloaded.recordings.first))
        try await waitForRetranscriptionToFinish(reloaded)
        let updatedCompletions = try await reloaded.apiRecorderRecordings()
        let updated = try XCTUnwrap(updatedCompletions.first)
        XCTAssertEqual(events, [updated])
        XCTAssertEqual(updated.recordingID, original.recordingID)
        XCTAssertNotEqual(updated.completionID, original.completionID)
        XCTAssertGreaterThanOrEqual(updated.completedAt, original.completedAt)
        XCTAssertEqual(updatedCompletions.count, 1)

        reloaded.deleteRecording(try XCTUnwrap(reloaded.recordings.first))
        let afterDeletion = try await reloaded.apiRecorderRecordings()
        XCTAssertTrue(afterDeletion.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.audioFilePath + ".transcript-ready.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.audioFilePath + ".recording-id.json"))
    }

    func testRecorderRetranscriptionRecoversIdentityWhenOneSidecarIsCorrupt() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("original transcript"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let defaults = try makeDefaults()
        let firstModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager, recordingsDirectory: directory)
        let sessionID = try await firstModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try firstModel.apiStopRecording()
        _ = try await waitForRecorderSession(firstModel, id: sessionID, status: .completed)
        let initialCompletions = try await firstModel.apiRecorderRecordings()
        let original = try XCTUnwrap(initialCompletions.first)
        var previousCompletionID = original.completionID
        setupPluginManager(groqBehavior: .success("repaired transcript"))

        for suffix in [".transcript-ready.json", ".recording-id.json"] {
            try Data("{truncated".utf8).write(to: URL(fileURLWithPath: original.audioFilePath + suffix))
            let reloaded = makeViewModel(
                defaults: defaults, modelManager: modelManager,
                recorderService: makeRecorderService(recordingsDirectory: directory),
                audioSamplesLoader: { _ in [0.25, -0.25] }
            )
            var events: [RecorderTranscriptReadyPayload] = []
            EventBus.shared.emissionObserverForTesting = { event in
                if case .recorderTranscriptReady(let payload) = event { events.append(payload) }
            }
            try await waitForRecordingsToLoad(reloaded, count: 1)
            reloaded.transcribeRecording(try XCTUnwrap(reloaded.recordings.first))
            try await waitForRetranscriptionToFinish(reloaded)

            XCTAssertEqual(events.count, 1, suffix)
            let repaired = try XCTUnwrap(events.first)
            XCTAssertEqual(repaired.recordingID, original.recordingID, "Recovery must preserve identity across restarts")
            XCTAssertNotEqual(repaired.completionID, previousCompletionID)
            XCTAssertEqual(repaired.text, "repaired transcript")
            XCTAssertEqual(try String(contentsOfFile: repaired.transcriptFilePath, encoding: .utf8), repaired.text)
            let persisted = try await reloaded.apiRecorderRecordings()
            XCTAssertEqual(persisted, [repaired])
            let identity = try JSONSerialization.jsonObject(with: Data(contentsOf:
                URL(fileURLWithPath: repaired.audioFilePath + ".recording-id.json"))) as? [String: Any]
            XCTAssertEqual(identity?["recording_id"] as? String, original.recordingID.uuidString)
            previousCompletionID = repaired.completionID
        }

        for suffix in [".transcript-ready.json", ".recording-id.json"] {
            try Data("{truncated".utf8).write(to: URL(fileURLWithPath: original.audioFilePath + suffix))
        }
        let unrecoverable = makeViewModel(
            defaults: defaults, modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        var readyCount = 0
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady = event { readyCount += 1 }
        }
        try await waitForRecordingsToLoad(unrecoverable, count: 1)
        unrecoverable.transcribeRecording(try XCTUnwrap(unrecoverable.recordings.first))
        try await waitForRetranscriptionToFinish(unrecoverable, recordingsSatisfy: {
            $0.recordings.first?.transcriptionFailure?.phase == .savingTranscript
        })
        XCTAssertEqual(readyCount, 0, "Do not mint a different ID if both copies were lost")
        XCTAssertEqual(try String(contentsOfFile: original.transcriptFilePath, encoding: .utf8), "repaired transcript")
    }

    func testRecorderReadySkipsFailuresCancellationAndDisabledTranscription() async throws {
        try preserveStandardDefaults()
        let cases: [(AudioRecorderMockTranscriptionPlugin.TranscriptionBehavior, Bool)] = [
            (.failure("provider failure"), true), (.empty, true), (.cancellation, true), (.success("unused"), false)
        ]
        for (behavior, transcriptionEnabled) in cases {
            setupPluginManager(groqBehavior: behavior)
            let modelManager = ModelManagerService()
            modelManager.selectProvider("groq")
            let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager)
            viewModel.transcriptionEnabled = transcriptionEnabled
            var readyCount = 0
            EventBus.shared.emissionObserverForTesting = { event in
                if case .recorderTranscriptReady = event { readyCount += 1 }
            }
            _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
            _ = try viewModel.apiStopRecording()
            try await waitForRecorderState(viewModel, .idle)
            XCTAssertEqual(readyCount, 0)
            let completions = try await viewModel.apiRecorderRecordings()
            XCTAssertTrue(completions.isEmpty)
        }
    }

    func testRecorderReceiptFailureRestoresPreviousTranscriptWithoutEmitting() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("original transcript"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let viewModel = makeViewModel(
            defaults: try makeDefaults(), modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory),
            audioSamplesLoader: { _ in Array(repeating: 0.25, count: 16_000) }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false
        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        let initialCompletions = try await viewModel.apiRecorderRecordings()
        let original = try XCTUnwrap(initialCompletions.first)
        let receiptURL = URL(fileURLWithPath: original.audioFilePath + ".transcript-ready.json")
        let receiptData = try Data(contentsOf: receiptURL)
        let identityURL = URL(fileURLWithPath: original.audioFilePath + ".recording-id.json")
        let identityData = try Data(contentsOf: identityURL)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: receiptURL.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: receiptURL.path) }
        setupPluginManager(groqBehavior: .success("replacement transcript"))
        var readyCount = 0
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady = event { readyCount += 1 }
        }
        try await waitForRecordingsToLoad(viewModel, count: 1)
        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(viewModel, recordingsSatisfy: {
            $0.recordings.first?.transcriptionFailure?.phase == .savingTranscript
        })
        XCTAssertEqual(readyCount, 0)
        XCTAssertEqual(try Data(contentsOf: receiptURL), receiptData)
        XCTAssertEqual(try Data(contentsOf: identityURL), identityData)
        XCTAssertEqual(try String(contentsOfFile: original.transcriptFilePath, encoding: .utf8), original.text)
        let afterFailure = try await viewModel.apiRecorderRecordings()
        XCTAssertEqual(afterFailure, [original])
    }

    func testRecorderRecordingsAPIValidatesSinceAndUsesExistingAuthorization() async throws {
        try preserveStandardDefaults()
        setupPluginManager()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let directory = makeTemporaryDirectory()
        let viewModel = makeFinalTranscriptionViewModel(defaults: try makeDefaults(), modelManager: modelManager, recordingsDirectory: directory)
        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        let completions = try await viewModel.apiRecorderRecordings()
        let saved = try XCTUnwrap(completions.first)
        let router = APIRouter(authenticationProvider: { .required(token: "test-token") })
        router.register("GET", "/v1/recorder/recordings") { request in
            await APIHandlers.recorderRecordingsResponse(for: request, recorder: viewModel)
        }
        func request(since: String? = nil, authorized: Bool = true) -> HTTPRequest {
            HTTPRequest(method: "GET", path: "/v1/recorder/recordings",
                        queryParams: since.map { ["since": $0] } ?? [:],
                        headers: authorized ? ["authorization": "Bearer test-token"] : [:], body: Data())
        }
        let denied = await router.route(request(authorized: false))
        XCTAssertEqual(denied.status, 401)
        for invalid in ["", "garbage", "nan", "inf", "-1"] {
            let response = await router.route(request(since: invalid))
            XCTAssertEqual(response.status, 400, invalid)
        }
        struct Response: Decodable { let recordings: [RecorderTranscriptReadyPayload] }
        for since in [String(saved.completedAt.timeIntervalSince1970), "1970-01-01T00:00:00Z", "1970-01-01T00:00:00.000Z"] {
            let response = await router.route(request(since: since))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(try JSONDecoder().decode(Response.self, from: response.body).recordings, [saved])
        }
        let future = await router.route(request(since: String(saved.completedAt.timeIntervalSince1970 + 1)))
        XCTAssertTrue(try JSONDecoder().decode(Response.self, from: future.body).recordings.isEmpty)

        try Data("corrupt receipt".utf8).write(to: directory.appendingPathComponent("broken.wav.transcript-ready.json"))
        let failure = await router.route(request())
        XCTAssertEqual(failure.status, 500, "Never silently advance past an unreadable completion")
    }

    private func waitForRecorderState(_ viewModel: AudioRecorderViewModel, _ state: AudioRecorderViewModel.RecorderState) async throws {
        for _ in 0..<100 {
            if viewModel.state == state { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Recorder did not reach \(state)")
    }

    func testRecorderFilesAreLoadedOffMainThreadDuringInitialization() throws {
        let probe = BlockingRecordingsLoader()
        defer { probe.release.signal() }

        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            recordingsLoader: probe.load
        )

        XCTAssertEqual(probe.started.wait(timeout: .now() + 1), .success)
        XCTAssertFalse(probe.ranOnMainThread)
        XCTAssertTrue(viewModel.recordings.isEmpty)
    }

    func testPrivacyQuietModeDefersInitialRecordingsLoadUntilRequested() throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: UserDefaultsKeys.devPrivacyQuietMode)
        let probe = BlockingRecordingsLoader()
        defer { probe.release.signal() }

        let viewModel = makeViewModel(
            defaults: defaults,
            recordingsLoader: probe.load
        )

        XCTAssertEqual(probe.started.wait(timeout: .now() + 0.1), .timedOut)

        viewModel.loadRecordingsIfNeeded()

        XCTAssertEqual(probe.started.wait(timeout: .now() + 1), .success)
        XCTAssertFalse(probe.ranOnMainThread)
    }

    func testPrivacyQuietModeDefersDirectRecordingsRefreshUntilRequested() throws {
        let defaults = try makeDefaults()
        defaults.set(true, forKey: UserDefaultsKeys.devPrivacyQuietMode)
        let probe = BlockingRecordingsLoader()
        defer { probe.release.signal() }

        let viewModel = makeViewModel(
            defaults: defaults,
            recordingsLoader: probe.load
        )

        viewModel.loadRecordings()
        XCTAssertEqual(probe.started.wait(timeout: .now() + 0.1), .timedOut)

        viewModel.loadRecordingsIfNeeded()
        XCTAssertEqual(probe.started.wait(timeout: .now() + 1), .success)
        XCTAssertFalse(probe.ranOnMainThread)
    }

    func testRecorderLoadIgnoresOlderResultThatFinishesLast() async throws {
        let directory = makeTemporaryDirectory()
        let olderURL = directory.appendingPathComponent("Older.wav")
        let newerURL = directory.appendingPathComponent("Newer.wav")
        let older = AudioRecorderViewModel.RecordingItem(
            url: olderURL,
            date: .distantPast,
            duration: 1,
            fileSize: 1,
            transcript: nil,
            transcriptionFailure: nil
        )
        let newer = AudioRecorderViewModel.RecordingItem(
            url: newerURL,
            date: .now,
            duration: 2,
            fileSize: 2,
            transcript: "new",
            transcriptionFailure: nil
        )
        let loader = OutOfOrderRecordingsLoader(firstResult: [older], secondResult: [newer])
        defer { loader.releaseFirst.signal() }
        let recorderService = makeRecorderService(recordingsDirectory: directory)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            recorderService: recorderService,
            recordingsLoader: loader.load
        )

        XCTAssertEqual(loader.firstStarted.wait(timeout: .now() + 1), .success)
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)
        XCTAssertEqual(viewModel.recordings.first?.url, newerURL)

        loader.releaseFirst.signal()
        XCTAssertEqual(loader.firstFinished.wait(timeout: .now() + 1), .success)
        for _ in 0..<10 {
            await Task.yield()
        }
        XCTAssertEqual(viewModel.recordings.first?.url, newerURL)
    }

    func testRecorderSelectionPersistsSeparatelyFromGlobalDefault() throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        setupPluginManager()
        UserDefaults.standard.set("groq", forKey: UserDefaultsKeys.selectedEngine)

        let viewModel = makeViewModel(defaults: defaults)

        viewModel.selectedEngine = "assemblyai"
        viewModel.selectedModel = "universal-3-5-pro"

        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionEngine), "assemblyai")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionModel), "universal-3-5-pro")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "groq")
        XCTAssertEqual(viewModel.effectiveProviderId, "assemblyai")
        XCTAssertEqual(viewModel.effectiveModelId, "universal-3-5-pro")
    }

    func testRecorderSelectionFallsBackToGlobalDefaultWhenUnset() throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        setupPluginManager()
        UserDefaults.standard.set("groq", forKey: UserDefaultsKeys.selectedEngine)

        let viewModel = makeViewModel(defaults: defaults)

        XCTAssertNil(viewModel.selectedEngine)
        XCTAssertNil(viewModel.selectedModel)
        XCTAssertEqual(viewModel.effectiveProviderId, "groq")
        XCTAssertEqual(viewModel.effectiveModelId, "whisper-large-v3")
        XCTAssertEqual(viewModel.resolvedEngine?.providerId, "groq")
    }

    func testRecorderSelectionUsesModelOverrideWithDefaultEngine() throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        setupPluginManager()
        UserDefaults.standard.set("groq", forKey: UserDefaultsKeys.selectedEngine)

        let viewModel = makeViewModel(defaults: defaults)
        viewModel.selectedModel = "whisper-small"

        XCTAssertNil(viewModel.selectedEngine)
        XCTAssertEqual(viewModel.effectiveProviderId, "groq")
        XCTAssertEqual(viewModel.effectiveModelId, "whisper-small")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionModel), "whisper-small")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "groq")
    }

    func testDefaultEngineModelOverrideClearsWhenGlobalProviderChanges() throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        setupPluginManager()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")

        let viewModel = makeViewModel(defaults: defaults, modelManager: modelManager)
        viewModel.selectedModel = "whisper-small"
        XCTAssertEqual(viewModel.effectiveProviderId, "groq")
        XCTAssertEqual(viewModel.effectiveModelId, "whisper-small")

        modelManager.selectProvider("assemblyai")
        viewModel.reconcileSelectionWithAvailablePlugins()

        XCTAssertNil(viewModel.selectedEngine)
        XCTAssertNil(viewModel.selectedModel)
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionModel))
        XCTAssertEqual(viewModel.effectiveProviderId, "assemblyai")
        XCTAssertEqual(viewModel.effectiveModelId, "universal-2")
    }

    func testRecorderLanguagesFollowPerFlowDeepgramModel() throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        let deepgram = setupDeepgramPluginManager(globalModel: "nova-2")
        UserDefaults.standard.set("deepgram", forKey: UserDefaultsKeys.selectedEngine)

        let viewModel = makeViewModel(defaults: defaults)
        XCTAssertFalse(viewModel.selectedEngineSupportedLanguages.contains("ar"))

        viewModel.selectedModel = "nova-3"
        viewModel.languageSelection = .exact("ar")
        viewModel.reconcileSelectionWithAvailablePlugins()

        XCTAssertTrue(viewModel.selectedEngineSupportedLanguages.contains("ar"))
        XCTAssertEqual(viewModel.languageSelection, .exact("ar"))
        XCTAssertEqual(deepgram.selectedModelId, "nova-2")

        viewModel.selectedModel = "nova-2"
        XCTAssertEqual(viewModel.languageSelection, .auto)
    }

    func testRecorderKeepsMissingSavedEngineAndUsesDefaultEngine() throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        defaults.set("missing-engine", forKey: UserDefaultsKeys.recorderTranscriptionEngine)
        defaults.set("old-model", forKey: UserDefaultsKeys.recorderTranscriptionModel)
        setupPluginManager()
        UserDefaults.standard.set("groq", forKey: UserDefaultsKeys.selectedEngine)

        let viewModel = makeViewModel(defaults: defaults)
        viewModel.reconcileSelectionWithAvailablePlugins()

        XCTAssertEqual(viewModel.selectedEngine, "missing-engine")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionEngine), "missing-engine")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionModel), "old-model")
        XCTAssertNil(viewModel.engineChoice)
        XCTAssertEqual(viewModel.effectiveProviderId, "groq")
        XCTAssertEqual(viewModel.effectiveModelId, "whisper-large-v3")
        XCTAssertEqual(viewModel.resolvedEngine?.providerId, "groq")
    }

    func testRecorderKeepsItsEngineWhilePluginIsUpdated() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        setupPluginManager()
        UserDefaults.standard.set("groq", forKey: UserDefaultsKeys.selectedEngine)
        let viewModel = makeViewModel(defaults: defaults)
        viewModel.observePluginManager()
        viewModel.selectedEngine = "assemblyai"
        viewModel.selectedModel = "universal-3-5-pro"
        let pluginManager = try XCTUnwrap(PluginManager.shared)
        let assemblyAI = try XCTUnwrap(pluginManager.loadedPlugins.first { $0.manifest.id == "com.typewhisper.mock.assemblyai" })

        // An update unloads the plugin and loads the new version.
        pluginManager.unloadPlugin("com.typewhisper.mock.assemblyai", keepsSavedEngine: true)
        await drainMainQueue()

        XCTAssertEqual(viewModel.selectedEngine, "assemblyai")
        XCTAssertEqual(viewModel.selectedModel, "universal-3-5-pro")
        XCTAssertNil(viewModel.engineChoice)
        XCTAssertNil(viewModel.modelChoice)
        XCTAssertEqual(viewModel.effectiveProviderId, "groq")
        XCTAssertEqual(viewModel.effectiveModelId, "whisper-large-v3")

        pluginManager.loadedPlugins.append(assemblyAI)
        await drainMainQueue()

        XCTAssertEqual(viewModel.engineChoice, "assemblyai")
        XCTAssertEqual(viewModel.effectiveProviderId, "assemblyai")
        XCTAssertEqual(viewModel.effectiveModelId, "universal-3-5-pro")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionEngine), "assemblyai")
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionModel), "universal-3-5-pro")
    }

    func testModelChosenForTheDefaultEngineInPlaceOfAMissingOneSwitchesToIt() throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        defaults.set("missing-engine", forKey: UserDefaultsKeys.recorderTranscriptionEngine)
        defaults.set("old-model", forKey: UserDefaultsKeys.recorderTranscriptionModel)
        setupPluginManager()
        UserDefaults.standard.set("groq", forKey: UserDefaultsKeys.selectedEngine)
        let viewModel = makeViewModel(defaults: defaults)

        viewModel.modelChoice = "whisper-small"

        XCTAssertNil(viewModel.selectedEngine)
        XCTAssertEqual(viewModel.selectedModel, "whisper-small")
        XCTAssertEqual(viewModel.effectiveProviderId, "groq")
        XCTAssertEqual(viewModel.effectiveModelId, "whisper-small")
    }

    func testRecordingStartedOnTheDefaultEngineFinishesOnIt() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        setupPluginManager(groqBehavior: .success("default engine"), assemblyAIBehavior: .success("own engine"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager)
        viewModel.selectedEngine = "assemblyai"
        let pluginManager = try XCTUnwrap(PluginManager.shared)
        let assemblyAI = try XCTUnwrap(pluginManager.loadedPlugins.first { $0.manifest.id == "com.typewhisper.mock.assemblyai" })
        pluginManager.unloadPlugin("com.typewhisper.mock.assemblyai", keepsSavedEngine: true)

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        // The plugin comes back during the recording.
        pluginManager.loadedPlugins.append(assemblyAI)
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "default engine")
        XCTAssertEqual(viewModel.effectiveProviderId, "assemblyai")
    }

    func testRecorderForgetsAnUninstalledEngine() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        setupPluginManager()
        UserDefaults.standard.set("groq", forKey: UserDefaultsKeys.selectedEngine)
        let viewModel = makeViewModel(defaults: defaults)
        viewModel.observePluginManager()
        viewModel.selectedEngine = "assemblyai"
        viewModel.selectedModel = "universal-3-5-pro"

        try XCTUnwrap(PluginManager.shared).unloadPlugin("com.typewhisper.mock.assemblyai")
        await drainMainQueue()

        XCTAssertNil(viewModel.selectedEngine)
        XCTAssertNil(viewModel.selectedModel)
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionEngine))
    }

    func testRecorderForgetsAnEngineUninstalledWhileDisabled() async throws {
        let pluginId = "com.typewhisper.mock.assemblyai"
        try preserveStandardDefaults(additionalKeys: [
            "plugin.\(pluginId).enabled",
            PluginManager.disabledEngineIdsKey(pluginId)
        ])
        let defaults = try makeDefaults()
        setupPluginManager()
        UserDefaults.standard.set("groq", forKey: UserDefaultsKeys.selectedEngine)
        let viewModel = makeViewModel(defaults: defaults)
        viewModel.observePluginManager()
        viewModel.selectedEngine = "assemblyai"
        let pluginManager = try XCTUnwrap(PluginManager.shared)

        pluginManager.setPluginEnabled(pluginId, enabled: false)
        await drainMainQueue()
        XCTAssertEqual(viewModel.selectedEngine, "assemblyai")

        pluginManager.unloadPlugin(pluginId)
        await drainMainQueue()

        XCTAssertNil(viewModel.selectedEngine)
        XCTAssertNil(UserDefaults.standard.object(forKey: PluginManager.disabledEngineIdsKey(pluginId)))
    }

    func testRecorderLivePreviewDefaultsOffAndPersistsSeparately() throws {
        let defaults = try makeDefaults()

        let viewModel = makeViewModel(defaults: defaults)

        XCTAssertFalse(viewModel.livePreviewEnabled)
        XCTAssertNil(defaults.object(forKey: UserDefaultsKeys.recorderLivePreviewEnabled))

        viewModel.livePreviewEnabled = true

        XCTAssertTrue(defaults.bool(forKey: UserDefaultsKeys.recorderLivePreviewEnabled))
    }

    func testRecorderLanguageSelectionPersistsSeparatelyFromFileTranscription() throws {
        let defaults = try makeDefaults()
        defaults.set("fr", forKey: UserDefaultsKeys.fileTranscriptionLanguage)

        let viewModel = makeViewModel(defaults: defaults)
        XCTAssertEqual(viewModel.languageSelection, .auto)

        viewModel.languageSelection = .hints(["nl", "en"])

        XCTAssertEqual(
            defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionLanguage),
            "[\"nl\",\"en\"]"
        )
        XCTAssertEqual(defaults.string(forKey: UserDefaultsKeys.fileTranscriptionLanguage), "fr")

        let restoredViewModel = makeViewModel(defaults: defaults)
        XCTAssertEqual(restoredViewModel.languageSelection, .hints(["nl", "en"]))
    }

    func testLivePreviewStartsOnlyWhenTranscriptAndPreviewAreEnabled() async throws {
        try preserveStandardDefaults()
        setupPluginManager()

        let disabledCount = try await livePreviewStartCount(
            transcriptionEnabled: false,
            livePreviewEnabled: true
        )
        let transcriptOnlyCount = try await livePreviewStartCount(
            transcriptionEnabled: true,
            livePreviewEnabled: false
        )
        let splitEnabledCount = try await livePreviewStartCount(
            transcriptionEnabled: true,
            livePreviewEnabled: true
        )

        XCTAssertEqual(disabledCount, 0)
        XCTAssertEqual(transcriptOnlyCount, 0)
        XCTAssertEqual(splitEnabledCount, 1)
    }

    func testRecorderStartPassesResolvedMicrophonePrioritySelection() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        let recordingsDirectory = makeTemporaryDirectory()
        let usbDeviceID = AudioDeviceID(620)
        let usbDevice = AudioInputDevice(deviceID: usbDeviceID, name: "USB Mic", uid: "usb-input")
        let audioDeviceService = AudioDeviceService(
            initialInputDevices: [usbDevice],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )
        audioDeviceService.audioDeviceIDResolverOverride = { uid in
            uid == "usb-input" ? usbDeviceID : nil
        }
        audioDeviceService.addInputDeviceToPriorityList(usbDevice)

        let recorderService = AudioRecorderService()
        recorderService.recordingsDirectoryOverride = recordingsDirectory
        var capturedSelection: ResolvedRecordingInputSelection?
        recorderService.startRecordingOverride = { _, _, _, outputURL, microphoneSelection in
            capturedSelection = microphoneSelection
            try Data("placeholder".utf8).write(to: outputURL)
            return outputURL
        }

        let viewModel = makeViewModel(
            defaults: defaults,
            recorderService: recorderService,
            audioDeviceService: audioDeviceService
        )

        _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)

        XCTAssertEqual(capturedSelection?.deviceUID, "usb-input")
        XCTAssertEqual(capturedSelection?.deviceID, usbDeviceID)
        XCTAssertTrue(capturedSelection?.hasExplicitDeviceSelection == true)
    }

    func testRecorderStartIgnoresMicrophonePriorityWhenMicDisabled() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        let recordingsDirectory = makeTemporaryDirectory()
        let usbDeviceID = AudioDeviceID(621)
        let usbDevice = AudioInputDevice(deviceID: usbDeviceID, name: "USB Mic", uid: "usb-input")
        let audioDeviceService = AudioDeviceService(
            initialInputDevices: [usbDevice],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )
        audioDeviceService.addInputDeviceToPriorityList(usbDevice)

        let recorderService = AudioRecorderService()
        recorderService.recordingsDirectoryOverride = recordingsDirectory
        var capturedSelection: ResolvedRecordingInputSelection?
        recorderService.startRecordingOverride = { _, _, _, outputURL, microphoneSelection in
            capturedSelection = microphoneSelection
            try Data("placeholder".utf8).write(to: outputURL)
            return outputURL
        }

        let viewModel = makeViewModel(
            defaults: defaults,
            recorderService: recorderService,
            audioDeviceService: audioDeviceService
        )

        _ = try await viewModel.apiStartRecording(micEnabled: false, systemAudioEnabled: true)

        XCTAssertNil(capturedSelection?.deviceUID)
        XCTAssertNil(capturedSelection?.deviceID)
        XCTAssertFalse(capturedSelection?.hasExplicitDeviceSelection == true)
    }

    func testFinalTranscriptionFailurePersistsRecorderFailureAndFailsAPISession() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .failure("HTTP 413: payload too large"))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager)

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        XCTAssertEqual(try viewModel.apiStopRecording(), sessionID)

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)
        let outputFile = try XCTUnwrap(session.outputFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputFile))
        XCTAssertNil(session.text)
        XCTAssertTrue(session.error?.contains("HTTP 413") == true)

        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertEqual(
            recording.url.resolvingSymlinksInPath().path,
            URL(fileURLWithPath: outputFile).resolvingSymlinksInPath().path
        )
        XCTAssertNil(recording.transcript)
        let failure = try XCTUnwrap(recording.transcriptionFailure)
        XCTAssertEqual(failure.phase, .finalTranscription)
        XCTAssertEqual(failure.engineName, "Groq")
        XCTAssertEqual(failure.modelName, "Whisper Large V3")
        XCTAssertTrue(failure.providerError.contains("HTTP 413"))
        XCTAssertTrue(session.error?.contains(failure.phase.displayName) == true)

        let summary = try XCTUnwrap(viewModel.transcriptionFailureSummary(for: recording))
        XCTAssertTrue(summary.contains(viewModel.formattedDuration(recording.duration)))
        XCTAssertTrue(summary.contains(viewModel.formattedFileSize(recording.fileSize)))
        XCTAssertTrue(summary.contains(failure.phase.displayName))
        XCTAssertTrue(summary.contains("HTTP 413"))
    }

    func testCancelledFinalTranscriptionDoesNotPersistRecorderFailure() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .cancellation)
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager)

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        let outputFile = try XCTUnwrap(session.outputFile)
        XCTAssertNil(session.text)
        XCTAssertNil(session.error)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: failureSidecarURL(for: URL(fileURLWithPath: outputFile)).path
            )
        )

        try await waitForRecordingsToLoad(viewModel, count: 1)
        XCTAssertNil(viewModel.recordings.first?.transcriptionFailure)
    }

    func testEmptyFinalTranscriptionPersistsRecorderFailure() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .empty)
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager)

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)
        XCTAssertNotNil(session.outputFile)
        XCTAssertNil(session.text)

        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertNil(recording.transcript)
        let failure = try XCTUnwrap(recording.transcriptionFailure)
        XCTAssertEqual(failure.phase, .emptyResult)
        XCTAssertFalse(failure.providerError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(session.error?.contains(failure.phase.displayName) == true)
        XCTAssertTrue(session.error?.contains(failure.providerError) == true)
    }

    func testDroppedLiveSessionRecordsFailureInsteadOfSavingPreview() async throws {
        try preserveStandardDefaults()
        setupPluginManager()
        let livePlugin = AudioRecorderDroppingLivePlugin()
        PluginManager.shared.loadedPlugins.append(LoadedPlugin(
            manifest: PluginManifest(
                id: "com.typewhisper.mock.dropping-live",
                name: "Dropping Live",
                version: "1.0.0",
                principalClass: "AudioRecorderDroppingLivePlugin"
            ),
            instance: livePlugin,
            bundle: Bundle.main,
            sourceURL: makeTemporaryDirectory(),
            isEnabled: true
        ))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider(livePlugin.providerId)
        let viewModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager)
        viewModel.livePreviewEnabled = true
        var finalPartialTexts: [String] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .partialTranscriptionUpdate(let payload) = event, payload.isFinal {
                finalPartialTexts.append(payload.text)
            }
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        for _ in 0..<50 where livePlugin.liveSessionCreateCount == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(livePlugin.liveSessionCreateCount, 1)
        // The preview froze at the words recognized before the connection dropped.
        viewModel.partialText = "words before the drop"
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)
        XCTAssertNil(session.text)
        XCTAssertEqual(livePlugin.batchTranscriptionCount, 1)

        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertNil(recording.transcript)
        XCTAssertEqual(recording.transcriptionFailure?.phase, .finalTranscription)
        XCTAssertEqual(finalPartialTexts, [])
    }

    func testLiveSessionThatStopsReturningTextTranscribesFinalizedRecording() async throws {
        try preserveStandardDefaults()
        setupPluginManager()
        let livePlugin = AudioRecorderStallingLivePlugin()
        PluginManager.shared.loadedPlugins.append(LoadedPlugin(
            manifest: PluginManifest(
                id: "com.typewhisper.mock.stalling-live",
                name: "Stalling Live",
                version: "1.0.0",
                principalClass: "AudioRecorderStallingLivePlugin"
            ),
            instance: livePlugin,
            bundle: Bundle.main,
            sourceURL: makeTemporaryDirectory(),
            isEnabled: true
        ))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider(livePlugin.providerId)
        // Six seconds of speech reach the live session, which never transcribes them.
        let captureSamples = Array(
            repeating: Float(0.25),
            count: Int(AudioRecorderService.transcriptionSampleRate * 6)
        )
        let finalizedFileSamples = Array(
            repeating: Float(0.3),
            count: Int(AudioRecorderService.transcriptionSampleRate * 6)
        )
        let recorderService = makeRecorderService(
            recordingsDirectory: makeTemporaryDirectory(),
            samples: captureSamples
        )
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: recorderService,
            audioSamplesLoader: { _ in finalizedFileSamples }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = true

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        for _ in 0..<50 where livePlugin.liveSessionCreateCount == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(livePlugin.liveSessionCreateCount, 1)
        viewModel.partialText = "words before the stall"
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "complete transcript")
        XCTAssertEqual(livePlugin.batchTranscriptionSamples, finalizedFileSamples)

        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcript != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertEqual(recording.transcript, "complete transcript")
        XCTAssertNil(recording.transcriptionFailure)
    }

    func testSuccessfulTranscriptSaveClearsPriorRecorderFailure() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("fresh transcript"))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let outputURL = recordingsDirectory.appendingPathComponent("Recording success.wav")
        let failureURL = failureSidecarURL(for: outputURL)
        let oldFailure = AudioRecorderViewModel.RecordingTranscriptionFailure(
            phase: .finalTranscription,
            providerError: "old error",
            engineName: "Groq",
            modelName: "Whisper Large V3",
            failedAt: Date.distantPast
        )
        try JSONEncoder().encode(oldFailure).write(to: failureURL, options: .atomic)

        let recorderService = makeRecorderService(
            recordingsDirectory: recordingsDirectory,
            outputURL: outputURL
        )
        let viewModel = makeViewModel(defaults: defaults, modelManager: modelManager, recorderService: recorderService)
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "fresh transcript")
        XCTAssertFalse(FileManager.default.fileExists(atPath: failureURL.path))

        // The library reloads in the background after the session completes, and an
        // early load can still show the recording without its transcript.
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcript != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertEqual(recording.transcript, "fresh transcript")
        XCTAssertNil(recording.transcriptionFailure)
    }

    func testCalendarMeetingFinalTranscriptionUsesFinalizedRecordingSamples() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("complete meeting transcript"))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let captureSamples = Array(
            repeating: Float(0.1),
            count: Int(AudioRecorderService.transcriptionSampleRate)
        )
        let finalizedFileSamples = Array(
            repeating: Float(0.6),
            count: Int(AudioRecorderService.transcriptionSampleRate * 2)
        )
        let recorderService = makeRecorderService(
            recordingsDirectory: recordingsDirectory,
            samples: captureSamples
        )
        var loadedURL: URL?
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: recorderService,
            audioSamplesLoader: { url in
                loadedURL = url
                return finalizedFileSamples
            }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false

        let metadata = makeCalendarMeetingTranscriptMetadata(title: "RC2 Meeting")
        let handle = try await viewModel.startCalendarMeetingRecording(
            preferredBaseName: "RC2 Meeting",
            transcriptMetadata: metadata
        )
        try viewModel.stopCalendarMeetingRecording(handle: handle)

        // A load that runs while the transcript files are installed can see the
        // .txt before the calendar transcript document.
        try await waitForRecordingsToLoad(viewModel, count: 1) {
            $0.transcript != nil && $0.calendarEvent != nil
        }

        XCTAssertEqual(loadedURL?.standardizedFileURL, handle.outputURL.standardizedFileURL)
        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "groq")
                as? AudioRecorderMockTranscriptionPlugin
        )
        let request = try XCTUnwrap(plugin.lastRequest)
        XCTAssertEqual(request.audioSampleCount, finalizedFileSamples.count)
        XCTAssertEqual(request.firstAudioSample, finalizedFileSamples.first)
        XCTAssertNotEqual(request.audioSampleCount, captureSamples.count)
        XCTAssertTrue(request.usedFileTranscriptionPipeline)
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertEqual(recording.transcript, "complete meeting transcript")
        XCTAssertEqual(recording.calendarEvent, metadata)

        let documentURL = handle.outputURL
            .deletingPathExtension()
            .appendingPathExtension("transcript.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(
            RecordingTranscriptDocument.self,
            from: Data(contentsOf: documentURL)
        )
        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertEqual(document.text, "complete meeting transcript")
        XCTAssertEqual(document.calendarEvent, metadata)

        let markdownURL = handle.outputURL
            .deletingPathExtension()
            .appendingPathExtension("transcript.md")
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.hasPrefix("---\n"))
        XCTAssertTrue(markdown.contains("title: \"RC2 Meeting\""))
        XCTAssertTrue(markdown.contains("# RC2 Meeting\n\ncomplete meeting transcript"))
    }

    func testCalendarMetadataPersistsWhenFinalTranscriptionFails() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .failure("provider unavailable"))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recordingsDirectory: recordingsDirectory
        )
        let metadata = makeCalendarMeetingTranscriptMetadata(title: "Failed meeting")

        let handle = try await viewModel.startCalendarMeetingRecording(
            preferredBaseName: "Failed meeting",
            transcriptMetadata: metadata
        )
        try viewModel.stopCalendarMeetingRecording(handle: handle)
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }

        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertNil(recording.transcript)
        XCTAssertEqual(recording.calendarEvent, metadata)
        XCTAssertEqual(recording.transcriptionFailure?.phase, .finalTranscription)

        let documentURL = handle.outputURL
            .deletingPathExtension()
            .appendingPathExtension("transcript.json")
        let markdownURL = handle.outputURL
            .deletingPathExtension()
            .appendingPathExtension("transcript.md")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(
            RecordingTranscriptDocument.self,
            from: Data(contentsOf: documentURL)
        )
        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertNil(document.text)
        XCTAssertEqual(document.calendarEvent, metadata)
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains("title: \"Failed meeting\""))
        XCTAssertTrue(markdown.hasSuffix("# Failed meeting\n"))
    }

    func testManualStopDuringCalendarStartupPersistsMetadata() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        let recordingsDirectory = makeTemporaryDirectory()
        let recorderService = AudioRecorderService()
        recorderService.recordingsDirectoryOverride = recordingsDirectory
        let startGate = RecorderStartGate()
        recorderService.startRecordingOverride = { _, _, _, outputURL, _ in
            try Data("starting".utf8).write(to: outputURL)
            return await startGate.wait(outputURL: outputURL)
        }
        recorderService.stopRecordingOverride = { outputURL in
            try Data("recorded".utf8).write(to: outputURL)
            return outputURL
        }
        let viewModel = makeViewModel(defaults: defaults, recorderService: recorderService)
        viewModel.transcriptionEnabled = false
        viewModel.livePreviewEnabled = false
        let metadata = makeCalendarMeetingTranscriptMetadata(title: "Startup race")

        let startTask = Task {
            try await viewModel.startCalendarMeetingRecording(
                preferredBaseName: "Startup race",
                transcriptMetadata: metadata
            )
        }
        for _ in 0..<100 where !(await startGate.hasStarted()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let startupDidSuspend = await startGate.hasStarted()
        XCTAssertTrue(startupDidSuspend)
        XCTAssertEqual(viewModel.state, .recording)

        viewModel.stopRecording()
        await startGate.resume()
        do {
            _ = try await startTask.value
            XCTFail("Expected startup to observe the manual stop")
        } catch let error as AudioRecorderViewModel.RecorderAPIError {
            guard case .notRecording = error else {
                return XCTFail("Expected notRecording, got \(error)")
            }
        }

        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.calendarEvent != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertEqual(recording.calendarEvent, metadata)
        XCTAssertNil(recording.transcript)
    }

    /// A stop that came while the capture was starting changed the recording's
    /// fields from another thread, which could crash when the service was released.
    func testAStopWaitsForTheStartThatIsStillRunning() async throws {
        let recorderService = AudioRecorderService()
        recorderService.recordingsDirectoryOverride = makeTemporaryDirectory()
        let startGate = RecorderStartGate()
        recorderService.startRecordingOverride = { _, _, _, outputURL, _ in
            await startGate.wait(outputURL: outputURL)
        }
        recorderService.stopRecordingOverride = { $0 }

        let startTask = Task {
            try await recorderService.startRecording(micEnabled: true, systemAudioEnabled: false, format: .wav)
        }
        var startReachedCapture = await startGate.hasStarted()
        for _ in 0..<1000 where !startReachedCapture {
            try await Task.sleep(for: .milliseconds(10))
            startReachedCapture = await startGate.hasStarted()
        }
        XCTAssertTrue(startReachedCapture, "The start reached the capture")

        let stopFinished = OSAllocatedUnfairLock(initialState: false)
        let stopTask = Task {
            let stoppedRecording = await recorderService.stopCapture()
            stopFinished.withLock { $0 = true }
            return stoppedRecording
        }
        var stopQueued = recorderService.lifecycleWaiterCount == 1
        for _ in 0..<1000 where !stopQueued && !stopFinished.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(10))
            stopQueued = recorderService.lifecycleWaiterCount == 1
        }
        XCTAssertTrue(stopQueued, "The stop queues up behind the start")
        XCTAssertFalse(stopFinished.withLock { $0 }, "The stop waits while the capture starts")

        await startGate.resume()
        let startedURL = try await startTask.value
        let stoppedRecording = await stopTask.value
        XCTAssertEqual(stoppedRecording.finalOutputURL, startedURL)
    }

    func testAStopDuringStartupReportsNoSession() async throws {
        try preserveStandardDefaults()
        let recorderService = AudioRecorderService()
        recorderService.recordingsDirectoryOverride = makeTemporaryDirectory()
        let startGate = RecorderStartGate()
        recorderService.startRecordingOverride = { _, _, _, outputURL, _ in
            try Data("starting".utf8).write(to: outputURL)
            return await startGate.wait(outputURL: outputURL)
        }
        recorderService.stopRecordingOverride = { outputURL in
            try Data("recorded".utf8).write(to: outputURL)
            return outputURL
        }
        let viewModel = makeViewModel(defaults: try makeDefaults(), recorderService: recorderService)
        viewModel.transcriptionEnabled = false
        viewModel.livePreviewEnabled = false
        var changes: [RecorderSessionChange] = []
        let observation = viewModel.sessionChanges.sink { changes.append($0) }
        defer { observation.cancel() }

        let startTask = Task { try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: true) }
        // A busy machine can take a while to reach the recorder. A stop before
        // that would leave the start waiting at the gate for good.
        var startupDidSuspend = await startGate.hasStarted()
        for _ in 0..<1000 where !startupDidSuspend {
            try await Task.sleep(for: .milliseconds(10))
            startupDidSuspend = await startGate.hasStarted()
        }
        XCTAssertTrue(startupDidSuspend, "The start reached the recorder")
        guard startupDidSuspend else {
            await startGate.resume()
            startTask.cancel()
            return
        }
        viewModel.stopRecording()
        await startGate.resume()
        _ = try? await startTask.value
        try await waitForRecorderState(viewModel, .idle)

        XCTAssertNil(viewModel.currentSession)
        XCTAssertTrue(changes.isEmpty, "The stopped startup never became a session")
    }

    func testCalendarMetadataPersistsWithoutTranscriptionAndIsDeletedWithRecording() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        let recordingsDirectory = makeTemporaryDirectory()
        let viewModel = makeViewModel(
            defaults: defaults,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory)
        )
        viewModel.transcriptionEnabled = false
        viewModel.livePreviewEnabled = false

        let metadata = makeCalendarMeetingTranscriptMetadata(title: "Planning")
        let handle = try await viewModel.startCalendarMeetingRecording(
            preferredBaseName: "Planning",
            transcriptMetadata: metadata
        )
        try viewModel.stopCalendarMeetingRecording(handle: handle)

        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.calendarEvent != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertNil(recording.transcript)
        XCTAssertEqual(recording.calendarEvent, metadata)

        let documentURL = handle.outputURL
            .deletingPathExtension()
            .appendingPathExtension("transcript.json")
        let markdownURL = handle.outputURL
            .deletingPathExtension()
            .appendingPathExtension("transcript.md")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(
            RecordingTranscriptDocument.self,
            from: Data(contentsOf: documentURL)
        )
        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertNil(document.text)
        XCTAssertEqual(document.calendarEvent, metadata)
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains("title: \"Planning\""))
        XCTAssertTrue(markdown.hasSuffix("# Planning\n"))

        viewModel.deleteRecording(recording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: handle.outputURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: documentURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markdownURL.path))
    }

    func testDeleteRecordingMovesAudioAndTranscriptToTheTrash() async throws {
        try preserveStandardDefaults()
        let recordingsDirectory = makeTemporaryDirectory()
        let trash = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Interview.wav")
        let transcriptURL = recordingsDirectory.appendingPathComponent("Interview.txt")
        let timestampsURL = recordingsDirectory.appendingPathComponent("Interview.timestamps.json")
        try Data("audio".utf8).write(to: audioURL)
        try Data("transcript".utf8).write(to: transcriptURL)
        try Data("timestamps".utf8).write(to: timestampsURL)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            trash: trash
        )
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.deleteRecording(try XCTUnwrap(viewModel.recordings.first))

        XCTAssertNil(viewModel.errorMessage)
        XCTAssertTrue(viewModel.recordings.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: transcriptURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: timestampsURL.path))
        let trashedContents = try FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)
            .map { try String(contentsOf: $0, encoding: .utf8) }
        XCTAssertEqual(Set(trashedContents), ["audio", "transcript", "timestamps"])
    }

    func testDeleteRecordingRetainsAudioWhenCalendarMetadataCannotBeDeleted() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        let recordingsDirectory = makeTemporaryDirectory()
        let viewModel = makeViewModel(
            defaults: defaults,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory)
        )
        viewModel.transcriptionEnabled = false
        viewModel.livePreviewEnabled = false

        let handle = try await viewModel.startCalendarMeetingRecording(
            preferredBaseName: "Protected metadata",
            transcriptMetadata: makeCalendarMeetingTranscriptMetadata(title: "Protected metadata")
        )
        try viewModel.stopCalendarMeetingRecording(handle: handle)
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.calendarEvent != nil }

        let recording = try XCTUnwrap(viewModel.recordings.first)
        let documentURL = handle.outputURL
            .deletingPathExtension()
            .appendingPathExtension("transcript.json")
        let markdownURL = handle.outputURL
            .deletingPathExtension()
            .appendingPathExtension("transcript.md")
        let markdownBeforeDeletion = try Data(contentsOf: markdownURL)
        try FileManager.default.setAttributes(
            [.immutable: true],
            ofItemAtPath: documentURL.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.immutable: false],
                ofItemAtPath: documentURL.path
            )
        }

        viewModel.deleteRecording(recording)

        XCTAssertTrue(FileManager.default.fileExists(atPath: handle.outputURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: documentURL.path))
        XCTAssertEqual(try Data(contentsOf: markdownURL), markdownBeforeDeletion)
        XCTAssertEqual(viewModel.recordings.map(\.id), [recording.id])
        XCTAssertNotNil(viewModel.errorMessage)
    }

    func testFinalTranscriptionDoesNotForceGlobalDefaultModelAsRecorderOverride() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        let appSupportDirectory = makeTemporaryDirectory()
        let previousPluginManager = PluginManager.shared
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
        }

        let plugin = RecorderOverrideMarkerTranscriptionPlugin()
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: RecorderOverrideMarkerTranscriptionPlugin.pluginId,
                    name: RecorderOverrideMarkerTranscriptionPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "RecorderOverrideMarkerTranscriptionPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        PluginManager.shared = pluginManager

        let modelManager = ModelManagerService()
        modelManager.selectProvider(plugin.providerId)
        let viewModel = makeFinalTranscriptionViewModel(defaults: defaults, modelManager: modelManager)

        XCTAssertNil(viewModel.selectedModel)

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "unforced whisper-large-v3")
        XCTAssertEqual(plugin.selectedModelOverrides, [])
    }

    func testWhisperKitChunkFailureIsNotHiddenByLivePreview() async throws {
        try preserveStandardDefaults()
        _ = setupWhisperPluginManager(behavior: .failure("WhisperKit could not transcribe audio segment 2 of 3"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("whisper")
        let directory = makeTemporaryDirectory()
        let viewModel = makeFinalTranscriptionViewModel(
            defaults: try makeDefaults(), modelManager: modelManager, recordingsDirectory: directory
        )
        viewModel.livePreviewEnabled = true
        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        viewModel.partialText = "only the live preview"
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)
        XCTAssertNil(session.text)
        XCTAssertTrue(session.error?.contains("segment 2 of 3") == true)
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertNotNil(recording.transcriptionFailure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recording.url.deletingPathExtension().appendingPathExtension("txt").path))
    }

    func testWhisperKitFailedDictionaryRetryDoesNotSaveTruncatedInitialResult() async throws {
        try preserveStandardDefaults()
        let plugin = setupWhisperPluginManager(behavior: .conditionedShortFallbackFailure)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("whisper")
        let directory = makeTemporaryDirectory()
        let samples = Array(repeating: Float(0.1), count: 90 * Int(AudioRecorderService.transcriptionSampleRate))
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .term, original: "TypeWhisper")
        let viewModel = makeViewModel(
            defaults: try makeDefaults(), modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: directory, samples: samples),
            dictionaryService: dictionary, audioSamplesLoader: { _ in samples }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false
        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)
        XCTAssertNil(session.text)
        XCTAssertEqual(plugin.requests.count, 2)
        XCTAssertTrue(session.error?.contains("segment 2 of 3") == true)
        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }
        XCTAssertNotNil(viewModel.recordings.first?.transcriptionFailure)
    }

    func testWhisperKitFinalTranscriptionRetriesWithLivePreviewEnabledForAudibleTail() async throws {
        try preserveStandardDefaults()
        let plugin = setupWhisperPluginManager(
            behavior: .conditionedShortFallbackComplete(
                shortText: "short conditioned transcript",
                completeText: "complete unconditioned transcript"
            )
        )
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("whisper")
        let recordingsDirectory = makeTemporaryDirectory()
        let samples = Array(
            repeating: Float(0.1),
            count: Int(AudioRecorderService.transcriptionSampleRate * 90)
        )
        let dictionaryService = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionaryService.addEntry(type: .term, original: "TypeWhisper")
        var livePreviewStartCount = 0
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(
                recordingsDirectory: recordingsDirectory,
                samples: samples
            ),
            dictionaryService: dictionaryService,
            audioSamplesLoader: { _ in samples },
            livePreviewStartObserver: { livePreviewStartCount += 1 }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = true

        let sessionID = try await viewModel.apiStartRecording(
            micEnabled: true,
            systemAudioEnabled: false
        )
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "complete unconditioned transcript")
        XCTAssertEqual(livePreviewStartCount, 1)
        XCTAssertEqual(plugin.requests.count, 2)
        XCTAssertTrue(plugin.requests[0].prompt?.contains("TypeWhisper") == true)
        XCTAssertNil(plugin.requests[1].prompt)
    }

    func testWhisperKitFinalTranscriptionKeepsConditionedResultWhenRemainingTailIsSilent() async throws {
        try preserveStandardDefaults()
        let plugin = setupWhisperPluginManager(
            behavior: .conditionedShortFallbackComplete(
                shortText: "complete speech before silence",
                completeText: "unexpected retry"
            )
        )
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("whisper")
        let recordingsDirectory = makeTemporaryDirectory()
        let sampleRate = Int(AudioRecorderService.transcriptionSampleRate)
        let samples = Array(repeating: Float(0.1), count: sampleRate * 18)
            + Array(repeating: Float.zero, count: sampleRate * 72)
        let dictionaryService = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionaryService.addEntry(type: .term, original: "TypeWhisper")
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(
                recordingsDirectory: recordingsDirectory,
                samples: samples
            ),
            dictionaryService: dictionaryService,
            audioSamplesLoader: { _ in samples }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false

        let sessionID = try await viewModel.apiStartRecording(
            micEnabled: true,
            systemAudioEnabled: false
        )
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "complete speech before silence")
        XCTAssertEqual(plugin.requests.count, 1)
        XCTAssertTrue(plugin.requests[0].prompt?.contains("TypeWhisper") == true)
    }

    func testWhisperKitEmptyFinalTranscriptionDoesNotRetrySilentAudio() async throws {
        try preserveStandardDefaults()
        let plugin = setupWhisperPluginManager(behavior: .empty)
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("whisper")
        let recordingsDirectory = makeTemporaryDirectory()
        let samples = Array(
            repeating: Float.zero,
            count: Int(AudioRecorderService.transcriptionSampleRate * 90)
        )
        let dictionaryService = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionaryService.addEntry(type: .term, original: "TypeWhisper")
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(
                recordingsDirectory: recordingsDirectory,
                samples: samples
            ),
            dictionaryService: dictionaryService,
            audioSamplesLoader: { _ in samples }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false

        let sessionID = try await viewModel.apiStartRecording(
            micEnabled: true,
            systemAudioEnabled: false
        )
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)
        XCTAssertNil(session.text)
        XCTAssertEqual(plugin.requests.count, 1)
        XCTAssertTrue(plugin.requests[0].prompt?.contains("TypeWhisper") == true)
    }

    func testWhisperKitEmptyFinalTranscriptionRetriesForAudibleRecordingStart() async throws {
        try preserveStandardDefaults()
        let plugin = setupWhisperPluginManager(
            behavior: .conditionedShortFallbackComplete(
                shortText: "",
                completeText: "recovered transcript"
            )
        )
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("whisper")
        let recordingsDirectory = makeTemporaryDirectory()
        let sampleRate = Int(AudioRecorderService.transcriptionSampleRate)
        let samples = Array(repeating: Float(0.1), count: sampleRate)
            + Array(repeating: Float.zero, count: sampleRate * 89)
        let dictionaryService = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionaryService.addEntry(type: .term, original: "TypeWhisper")
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(
                recordingsDirectory: recordingsDirectory,
                samples: samples
            ),
            dictionaryService: dictionaryService,
            audioSamplesLoader: { _ in samples }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false

        let sessionID = try await viewModel.apiStartRecording(
            micEnabled: true,
            systemAudioEnabled: false
        )
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "recovered transcript")
        XCTAssertEqual(plugin.requests.count, 2)
        XCTAssertTrue(plugin.requests[0].prompt?.contains("TypeWhisper") == true)
        XCTAssertNil(plugin.requests[1].prompt)
    }

    func testFailureSidecarWriteErrorStillShowsRecorderFailure() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .failure("HTTP 500: provider unavailable"))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let outputURL = recordingsDirectory.appendingPathComponent("Recording write-error.wav")
        let failureURL = failureSidecarURL(for: outputURL)
        try FileManager.default.createDirectory(at: failureURL, withIntermediateDirectories: true)

        let recorderService = makeRecorderService(
            recordingsDirectory: recordingsDirectory,
            outputURL: outputURL
        )
        let viewModel = makeViewModel(defaults: defaults, modelManager: modelManager, recorderService: recorderService)
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)
        XCTAssertTrue(session.error?.contains("HTTP 500") == true)

        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertNil(recording.transcript)
        let failure = try XCTUnwrap(recording.transcriptionFailure)
        XCTAssertEqual(failure.phase, .finalTranscription)
        XCTAssertTrue(failure.providerError.contains("HTTP 500"))
        XCTAssertGreaterThan(failure.providerError.count, "API error: HTTP 500: provider unavailable".count)
        let sidecarValues = try failureURL.resourceValues(forKeys: [.isDirectoryKey])
        XCTAssertEqual(sidecarValues.isDirectory, true)
    }

    func testRetranscriptionUsesRecorderOverridesAndReplacesTranscriptAfterSuccess() async throws {
        try preserveStandardDefaults()
        setupPluginManager(
            groqBehavior: .success("wrong engine"),
            assemblyAIBehavior: .success("fresh retranscription")
        )
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.m4a")
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        let failureURL = failureSidecarURL(for: audioURL)
        let documentURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.json")
        let metadata = makeCalendarMeetingTranscriptMetadata(title: "Meeting")
        try Data("audio".utf8).write(to: audioURL)
        try "old transcript".write(to: transcriptURL, atomically: true, encoding: .utf8)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(RecordingTranscriptDocument(
            text: "old transcript",
            calendarEvent: metadata
        )).write(to: documentURL, options: .atomic)
        let oldFailure = AudioRecorderViewModel.RecordingTranscriptionFailure(
            phase: .finalTranscription,
            providerError: "old failure",
            engineName: "Groq",
            modelName: "Whisper Large V3",
            failedAt: .distantPast
        )
        try JSONEncoder().encode(oldFailure).write(to: failureURL, options: .atomic)

        let dictionaryService = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionaryService.addEntry(type: .term, original: "TypeWhisper")
        var loadedURL: URL?
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            dictionaryService: dictionaryService,
            audioSamplesLoader: { url in
                loadedURL = url
                return [0.25, -0.25]
            }
        )
        viewModel.selectedEngine = "assemblyai"
        viewModel.selectedModel = "universal-3-5-pro"
        viewModel.languageSelection = .exact("de")
        viewModel.selectedTask = .translate
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        let recording = try XCTUnwrap(viewModel.recordings.first)
        viewModel.transcribeRecording(recording)
        XCTAssertFalse(viewModel.canToggleRecording)
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: {
                $0.recordings.first?.transcript == "fresh retranscription"
                    && $0.recordings.first?.transcriptionFailure == nil
            }
        )

        XCTAssertEqual(loadedURL?.standardizedFileURL, audioURL.standardizedFileURL)
        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "fresh retranscription")
        XCTAssertFalse(FileManager.default.fileExists(atPath: failureURL.path))
        XCTAssertEqual(viewModel.recordings.first?.transcript, "fresh retranscription")
        XCTAssertNil(viewModel.recordings.first?.transcriptionFailure)
        XCTAssertEqual(viewModel.recordings.first?.calendarEvent, metadata)
        XCTAssertTrue(viewModel.canToggleRecording)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(
            RecordingTranscriptDocument.self,
            from: Data(contentsOf: documentURL)
        )
        XCTAssertEqual(document.schemaVersion, 1)
        XCTAssertEqual(document.text, "fresh retranscription")
        XCTAssertEqual(document.calendarEvent, metadata)
        let markdownURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.md")
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains("# Meeting\n\nfresh retranscription"))

        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "assemblyai") as? AudioRecorderMockTranscriptionPlugin
        )
        let request = try XCTUnwrap(plugin.lastRequest)
        XCTAssertEqual(request.language, "de")
        XCTAssertTrue(request.translate)
        XCTAssertTrue(request.prompt?.contains("TypeWhisper") == true)
        XCTAssertTrue(request.usedFileTranscriptionPipeline)
        XCTAssertTrue(plugin.selectedModelOverrides.contains("universal-3-5-pro"))
    }

    func testComparisonActivityPublishesRecorderAvailabilityAndRestoresItOnCompletion() async throws {
        let fixture = try await makeRestorableRecorderFixture(hasPersistedModel: true)
        let previousActivity = HistoryRetranscriptionActivity.recordID
        defer { HistoryRetranscriptionActivity.recordID = previousActivity }
        HistoryRetranscriptionActivity.recordID = nil
        let viewModel = fixture.viewModel
        var activity: [Bool] = []
        let subscription = viewModel.$isHistoryRetranscribing.sink { activity.append($0) }
        defer { subscription.cancel() }
        XCTAssertTrue(viewModel.canToggleRecording)
        XCTAssertTrue(viewModel.canTranscribeRecording(fixture.recording))

        HistoryRetranscriptionActivity.recordID = UUID()
        XCTAssertTrue(viewModel.isHistoryRetranscribing)
        XCTAssertFalse(viewModel.canToggleRecording)
        XCTAssertFalse(viewModel.canTranscribeRecording(fixture.recording))
        let openedWhileBusy = makeViewModel(defaults: try makeDefaults())
        XCTAssertTrue(openedWhileBusy.isHistoryRetranscribing)
        XCTAssertFalse(openedWhileBusy.canToggleRecording)

        HistoryRetranscriptionActivity.recordID = nil
        XCTAssertTrue(viewModel.canToggleRecording)
        XCTAssertTrue(viewModel.canTranscribeRecording(fixture.recording))
        XCTAssertTrue(openedWhileBusy.canToggleRecording)
        XCTAssertEqual(activity, [false, true, false])
    }

    func testRecorderRetranscriptionIsAvailableForAutoUnloadedRestorableEngine() async throws {
        let fixture = try await makeRestorableRecorderFixture(hasPersistedModel: true)

        XCTAssertFalse(fixture.plugin.isConfigured)
        XCTAssertTrue(fixture.viewModel.canTranscribeRecording(fixture.recording))
        XCTAssertEqual(fixture.plugin.restoreCount, 0)
    }

    func testRecorderRetranscriptionRestoresAutoUnloadedEngineAndSavesTranscript() async throws {
        let fixture = try await makeRestorableRecorderFixture(hasPersistedModel: true)

        XCTAssertTrue(fixture.viewModel.canTranscribeRecording(fixture.recording))
        fixture.viewModel.transcribeRecording(fixture.recording)
        try await waitForRetranscriptionToFinish(fixture.viewModel)

        XCTAssertEqual(fixture.plugin.restoreCount, 1)
        XCTAssertTrue(fixture.plugin.isConfigured)
        XCTAssertEqual(
            try String(contentsOf: fixture.transcriptURL, encoding: .utf8),
            "restored transcription"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.failureURL.path))
    }

    func testRecorderRetranscriptionStaysDisabledAfterManualUnload() async throws {
        let fixture = try await makeRestorableRecorderFixture(hasPersistedModel: false)

        XCTAssertFalse(fixture.plugin.isConfigured)
        XCTAssertNotNil(fixture.plugin.selectedModelId, "A retained selection alone must not imply restorable state")
        XCTAssertFalse(fixture.viewModel.canTranscribeRecording(fixture.recording))
        XCTAssertEqual(fixture.plugin.restoreCount, 0)
    }

    func testRecorderRetranscriptionSurfacesMissingRestorableModelError() async throws {
        let restoreMessage = "Downloaded model is missing. Re-download it in Integrations."
        let fixture = try await makeRestorableRecorderFixture(
            restoreBehavior: .fails(restoreMessage),
            hasPersistedModel: true
        )

        XCTAssertTrue(fixture.viewModel.canTranscribeRecording(fixture.recording))
        fixture.viewModel.transcribeRecording(fixture.recording)
        try await waitForRetranscriptionToFinish(fixture.viewModel)

        let failure = try JSONDecoder().decode(
            AudioRecorderViewModel.RecordingTranscriptionFailure.self,
            from: Data(contentsOf: fixture.failureURL)
        )
        XCTAssertEqual(fixture.plugin.restoreCount, 1)
        XCTAssertFalse(fixture.plugin.isConfigured)
        XCTAssertEqual(failure.phase, .finalTranscription)
        XCTAssertTrue(failure.providerError.contains(String(localized: "Failed to load the selected model.")))
        XCTAssertTrue(failure.providerError.contains(restoreMessage))
        XCTAssertTrue(fixture.viewModel.errorMessage?.contains(restoreMessage) == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.transcriptURL.path))
    }

    func testRetranscriptionAudioLoadFailurePreservesExistingTranscript() async throws {
        try preserveStandardDefaults()
        setupPluginManager()
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        try Data("audio".utf8).write(to: audioURL)
        try "keep me".write(to: transcriptURL, atomically: true, encoding: .utf8)
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in throw AudioFileService.AudioFileError.unsupportedFormat }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: {
                $0.recordings.first?.transcriptionFailure?.phase == .preparingFinalAudio
            }
        )

        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "keep me")
        XCTAssertEqual(viewModel.recordings.first?.transcriptionFailure?.phase, .preparingFinalAudio)
        XCTAssertNil(viewModel.retranscribingRecordingURL)
    }

    func testCancelledRetranscriptionPreservesExistingTranscriptWithoutFailure() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .cancellation)
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        try Data("audio".utf8).write(to: audioURL)
        try "keep me".write(to: transcriptURL, atomically: true, encoding: .utf8)
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(viewModel)

        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "keep me")
        XCTAssertFalse(FileManager.default.fileExists(atPath: failureSidecarURL(for: audioURL).path))
        XCTAssertNil(viewModel.retranscribingRecordingURL)
        XCTAssertNil(viewModel.recordings.first?.transcriptionFailure)
    }

    func testRetranscriptionEngineFailurePreservesExistingTranscript() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .failure("provider unavailable"))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        try Data("audio".utf8).write(to: audioURL)
        try "keep me".write(to: transcriptURL, atomically: true, encoding: .utf8)
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: {
                $0.recordings.first?.transcriptionFailure?.phase == .finalTranscription
            }
        )

        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "keep me")
        XCTAssertEqual(viewModel.recordings.first?.transcriptionFailure?.phase, .finalTranscription)
        XCTAssertTrue(viewModel.recordings.first?.transcriptionFailure?.providerError.contains("provider unavailable") == true)
    }

    func testEmptyRetranscriptionPersistsFailureWithoutTranscript() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .empty)
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        try Data("audio".utf8).write(to: audioURL)
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: {
                $0.recordings.first?.transcriptionFailure?.phase == .emptyResult
            }
        )

        XCTAssertNil(viewModel.recordings.first?.transcript)
        XCTAssertEqual(viewModel.recordings.first?.transcriptionFailure?.phase, .emptyResult)
    }

    func testEmptyRetranscriptionPreservesPreviousTextEvenWithPrefixRule() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .empty)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        try Data("audio".utf8).write(to: audioURL)
        let transcriptURL = recordingsDirectory.appendingPathComponent("Meeting.txt")
        try "previous notes".write(to: transcriptURL, atomically: true, encoding: .utf8)
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .correction, original: "^", replacement: "Notes: ", isRegex: true)
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            dictionaryService: dictionary,
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: {
                $0.recordings.first?.transcriptionFailure?.phase == .emptyResult
            }
        )

        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "previous notes")
        XCTAssertEqual(dictionary.corrections.first?.usageCount, 0)
    }

    func testRetranscriptionADeletionRuleClearsPreservesPreviousText() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("filler"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        try Data("audio".utf8).write(to: audioURL)
        let transcriptURL = recordingsDirectory.appendingPathComponent("Meeting.txt")
        try "previous notes".write(to: transcriptURL, atomically: true, encoding: .utf8)
        let dictionary = DictionaryService(appSupportDirectory: makeTemporaryDirectory())
        dictionary.addEntry(type: .correction, original: "filler", replacement: "")
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            dictionaryService: dictionary,
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: {
                $0.recordings.first?.transcriptionFailure?.phase == .emptyResult
            }
        )

        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "previous notes")
    }

    func testRetranscriptionSaveFailurePreservesExistingTranscriptAndRecordsFailure() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("replacement"))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        let failureURL = failureSidecarURL(for: audioURL)
        try Data("audio".utf8).write(to: audioURL)
        try "keep me".write(to: transcriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: transcriptURL.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: transcriptURL.path)
        }
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: {
                $0.recordings.first?.transcriptionFailure?.phase == .savingTranscript
            }
        )

        XCTAssertEqual(viewModel.recordings.first?.transcriptionFailure?.phase, .savingTranscript)
        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "keep me")
        XCTAssertTrue(FileManager.default.fileExists(atPath: failureURL.path))
    }

    func testRetranscriptionMarkdownWriteFailureRestoresAllTranscriptFiles() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("replacement"))
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Meeting.wav")
        let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
        let documentURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.json")
        let markdownURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.md")
        let failureURL = failureSidecarURL(for: audioURL)
        let metadata = makeCalendarMeetingTranscriptMetadata(title: "Meeting")
        let originalDocument = RecordingTranscriptDocument(
            text: "keep me",
            calendarEvent: metadata
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let originalDocumentData = try encoder.encode(originalDocument)
        let originalMarkdown = RecordingTranscriptMarkdownRenderer.render(originalDocument)
        try Data("audio".utf8).write(to: audioURL)
        try "keep me".write(to: transcriptURL, atomically: true, encoding: .utf8)
        try originalDocumentData.write(to: documentURL, options: .atomic)
        try originalMarkdown.write(to: markdownURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: markdownURL.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: markdownURL.path)
        }
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        viewModel.transcribeRecording(try XCTUnwrap(viewModel.recordings.first))
        try await waitForRetranscriptionToFinish(
            viewModel,
            recordingsSatisfy: {
                $0.recordings.first?.transcriptionFailure?.phase == .savingTranscript
            }
        )

        XCTAssertEqual(viewModel.recordings.first?.transcriptionFailure?.phase, .savingTranscript)
        XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), "keep me")
        XCTAssertEqual(try Data(contentsOf: documentURL), originalDocumentData)
        XCTAssertEqual(try String(contentsOf: markdownURL, encoding: .utf8), originalMarkdown)
        XCTAssertTrue(FileManager.default.fileExists(atPath: failureURL.path))
    }

    func testRetranscriptionRejectsConcurrentRetryAndRecordingStart() async throws {
        try preserveStandardDefaults()
        setupPluginManager()
        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        let firstURL = recordingsDirectory.appendingPathComponent("First.wav")
        let secondURL = recordingsDirectory.appendingPathComponent("Second.wav")
        try Data("first".utf8).write(to: firstURL)
        try Data("second".utf8).write(to: secondURL)
        var continuation: CheckedContinuation<[Float], Never>?
        var loadCount = 0
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in
                loadCount += 1
                return await withCheckedContinuation { continuation = $0 }
            }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 2)
        XCTAssertEqual(viewModel.recordings.count, 2)
        let first = try XCTUnwrap(viewModel.recordings.first)
        let second = try XCTUnwrap(viewModel.recordings.dropFirst().first)

        viewModel.transcribeRecording(first)
        for _ in 0..<20 where continuation == nil {
            await Task.yield()
        }
        XCTAssertNotNil(continuation)
        XCTAssertFalse(viewModel.canToggleRecording)
        XCTAssertFalse(viewModel.canTranscribeRecording(second))

        viewModel.transcribeRecording(second)
        XCTAssertEqual(loadCount, 1)

        viewModel.deleteRecording(first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertEqual(viewModel.recordings.count, 2)

        do {
            _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
            XCTFail("Expected recording start to be rejected while retranscribing")
        } catch let error as AudioRecorderViewModel.RecorderAPIError {
            guard case .retranscribing = error else {
                return XCTFail("Expected retranscribing error, got \(error)")
            }
        }

        continuation?.resume(returning: [0.25, -0.25])
        try await waitForRetranscriptionToFinish(viewModel)
        XCTAssertTrue(viewModel.canToggleRecording)
    }

    /// A download from iCloud Drive can take minutes or hang. It holds neither the
    /// Recorder nor other transcripts, and its own transcript waits for a recording
    /// that started meanwhile.
    func testRecorderStaysFreeWhileARecordingDownloadsFromICloud() async throws {
        let cloud = FakeICloudAudio(isLocal: false)
        var loadCount = 0
        let (viewModel, item) = try await makeViewModelWithRecording(downloader: cloud.downloader) { url in
            if url.lastPathComponent == "Old Meeting.wav" { loadCount += 1 }
            return [0.25, -0.25]
        }

        viewModel.transcribeRecording(item)
        XCTAssertEqual(viewModel.transcriptionStatus(for: item), .downloading)
        XCTAssertNil(viewModel.retranscribingRecordingURL)
        XCTAssertTrue(viewModel.canToggleRecording)
        XCTAssertFalse(viewModel.canTranscribeRecording(item), "It is transcribed once")
        viewModel.deleteRecording(item)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))

        let session = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        cloud.isLocal = true
        try await waitUntil("the transcript waits for the recording") {
            viewModel.transcriptionStatus(for: item) == .waiting
        }
        XCTAssertEqual(loadCount, 0)
        XCTAssertEqual(viewModel.state, .recording)

        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: session, status: .completed)
        try await waitUntil("the downloaded recording is transcribed") {
            viewModel.recordings.first { $0.url == item.url }?.transcript != nil
        }
        XCTAssertEqual(loadCount, 1)
        XCTAssertTrue(viewModel.cloudTranscriptions.isEmpty)
        XCTAssertEqual(cloud.downloadStarts, 1)
    }

    /// The download can take minutes, and the Recorder's settings are free meanwhile. A recording
    /// sent to a local engine must not go to the cloud engine chosen for the next one.
    func testRecordingFromICloudKeepsTheEngineItWasSentTo() async throws {
        let cloud = FakeICloudAudio(isLocal: false)
        let (viewModel, item) = try await makeViewModelWithRecording(downloader: cloud.downloader) { _ in [0.25, -0.25] }
        viewModel.selectedEngine = "assemblyai"
        viewModel.selectedModel = "universal-3-5-pro"
        viewModel.languageSelection = .exact("de")

        viewModel.transcribeRecording(item)
        viewModel.selectedEngine = "groq"
        viewModel.selectedModel = nil
        viewModel.languageSelection = .exact("en")
        cloud.isLocal = true
        try await waitUntil("the recording is transcribed") {
            viewModel.recordings.first?.transcript != nil && viewModel.retranscribingRecordingURL == nil
        }

        XCTAssertEqual(try engine("groq").requests.count, 0)
        XCTAssertEqual(try engine("assemblyai").requests.map(\.language), ["de"])
        XCTAssertEqual(try engine("assemblyai").selectedModelOverrides.first, "universal-3-5-pro")
    }

    /// With no model chosen for the Recorder, the engine's own model counts. It can change meanwhile.
    func testRecordingFromICloudKeepsTheDefaultModelItWasSentWith() async throws {
        for changesModel in [false, true] {
            let cloud = FakeICloudAudio(isLocal: false)
            let (viewModel, item) = try await makeViewModelWithRecording(downloader: cloud.downloader) { _ in [0.25, -0.25] }
            let groq = try engine("groq")

            viewModel.transcribeRecording(item)
            if changesModel { groq.selectModel("whisper-small") }
            cloud.isLocal = true
            try await waitUntil("the recording is transcribed") {
                viewModel.recordings.first?.transcript != nil && viewModel.retranscribingRecordingURL == nil
            }

            XCTAssertEqual(groq.requests.count, 1)
            XCTAssertEqual(
                groq.selectedModelOverrides,
                changesModel ? ["whisper-small", "whisper-large-v3", "whisper-small"] : []
            )
        }
    }

    /// An update can unload the engine during the download. The default engine may be a cloud one.
    func testRecordingFromICloudDoesNotGoToTheDefaultEngineWhenItsOwnIsGone() async throws {
        let cloud = FakeICloudAudio(isLocal: false)
        let (viewModel, item) = try await makeViewModelWithRecording(downloader: cloud.downloader) { _ in [0.25, -0.25] }
        viewModel.selectedEngine = "assemblyai"

        viewModel.transcribeRecording(item)
        PluginManager.shared.unloadPlugin("com.typewhisper.mock.assemblyai", keepsSavedEngine: true)
        cloud.isLocal = true
        try await waitUntil("the transcription ended") {
            viewModel.cloudTranscriptions.isEmpty && viewModel.retranscribingRecordingURL == nil
                && (viewModel.recordings.first?.transcriptionFailure != nil || viewModel.recordings.first?.transcript != nil)
        }

        XCTAssertEqual(try engine("groq").requests.count, 0)
        XCTAssertNil(viewModel.recordings.first?.transcript)
        XCTAssertNotNil(viewModel.recordings.first?.transcriptionFailure)
        XCTAssertTrue(viewModel.canTranscribeRecording(item))
    }

    private func engine(_ providerId: String) throws -> AudioRecorderMockTranscriptionPlugin {
        try XCTUnwrap(PluginManager.shared.transcriptionEngine(for: providerId) as? AudioRecorderMockTranscriptionPlugin)
    }

    func testCancelledICloudDownloadLeavesTheRecordingAsItWas() async throws {
        let cloud = FakeICloudAudio(isLocal: false)
        var loadCount = 0
        let (viewModel, item) = try await makeViewModelWithRecording(downloader: cloud.downloader) { url in
            if url.lastPathComponent == "Old Meeting.wav" { loadCount += 1 }
            return [0.25, -0.25]
        }

        viewModel.transcribeRecording(item)
        try await waitUntil("the download started") { cloud.downloadStarts == 1 }
        viewModel.cancelCloudTranscription(of: item)
        XCTAssertNil(viewModel.transcriptionStatus(for: item))
        XCTAssertTrue(viewModel.canTranscribeRecording(item))

        // iCloud Drive finishes the download by itself, and the list notices.
        cloud.isLocal = true
        try await waitUntil("the recording is shown as local") { viewModel.recordings.first?.isAudioInCloud == false }
        XCTAssertEqual(cloud.downloadStarts, 1)
        XCTAssertEqual(loadCount, 0)
        XCTAssertNil(viewModel.retranscribingRecordingURL)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failureSidecarURL(for: item.url).path))

        viewModel.transcribeRecording(item)
        try await waitForRetranscriptionToFinish(viewModel) { $0.recordings.first?.transcript != nil }
        XCTAssertEqual(loadCount, 1)
    }

    /// The task of a cancelled download can still have to run its next step.
    func testDownloadCancelledBeforeItsTaskRunsLeavesNoStatus() async throws {
        let cloud = FakeICloudAudio(isLocal: false)
        let (viewModel, item) = try await makeViewModelWithRecording(downloader: cloud.downloader) { _ in
            XCTFail("The transcription was cancelled")
            return []
        }

        viewModel.transcribeRecording(item)
        viewModel.cancelCloudTranscription(of: item)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(viewModel.cloudTranscriptions.isEmpty)
        XCTAssertEqual(cloud.downloadStarts, 0)
    }

    /// iCloud Drive can remove the audio again, and the file can be deleted, while its
    /// transcript waits for a recording to end.
    func testWaitingTranscriptFollowsItsAudio() async throws {
        let cloud = FakeICloudAudio(isLocal: false)
        var loadCount = 0
        let (viewModel, item) = try await makeViewModelWithRecording(downloader: cloud.downloader) { url in
            if url.lastPathComponent == "Old Meeting.wav" { loadCount += 1 }
            return [0.25, -0.25]
        }
        viewModel.transcribeRecording(item)
        let session = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        cloud.isLocal = true
        try await waitUntil("the transcript waits") { viewModel.transcriptionStatus(for: item) == .waiting }

        cloud.isLocal = false
        try await waitUntil("the audio downloads again") { cloud.downloadStarts == 2 }
        XCTAssertEqual(viewModel.transcriptionStatus(for: item), .downloading)
        cloud.isLocal = true
        try await waitUntil("the transcript waits again") { viewModel.transcriptionStatus(for: item) == .waiting }

        try FileManager.default.removeItem(at: item.url)
        _ = try viewModel.apiStopRecording()
        _ = try await waitForRecorderSession(viewModel, id: session, status: .completed)
        try await waitUntil("the deleted recording is dropped") { viewModel.cloudTranscriptions.isEmpty }
        XCTAssertEqual(loadCount, 0)
        XCTAssertNil(viewModel.retranscribingRecordingURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failureSidecarURL(for: item.url).path))
    }

    /// The failure of a recording whose length nothing on this Mac records names no length.
    func testFailedICloudDownloadIsRecordedWithoutALength() async throws {
        let cloud = FakeICloudAudio(isLocal: false, failure: "The network is down")
        let (viewModel, item) = try await makeViewModelWithRecording(downloader: cloud.downloader) { _ in
            XCTFail("There is no audio to load")
            return []
        }

        viewModel.transcribeRecording(item)
        try await waitUntil("the failure is shown") { viewModel.recordings.first?.transcriptionFailure != nil }

        let failed = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertEqual(failed.transcriptionFailure?.phase, .preparingFinalAudio)
        XCTAssertFalse(failed.isDurationKnown)
        let summary = try XCTUnwrap(viewModel.transcriptionFailureSummary(for: failed))
        XCTAssertTrue(summary.contains("The network is down"))
        XCTAssertFalse(summary.contains("0:00"))
        XCTAssertNil(viewModel.transcriptionStatus(for: failed))
        XCTAssertTrue(viewModel.canTranscribeRecording(failed))
    }

    private func makeViewModelWithRecording(
        downloader: UbiquitousFileDownloader,
        audioSamplesLoader: @escaping AudioRecorderViewModel.AudioSamplesLoader
    ) async throws -> (AudioRecorderViewModel, AudioRecorderViewModel.RecordingItem) {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("Hello"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let recordingsDirectory = makeTemporaryDirectory()
        try Data("audio".utf8).write(to: recordingsDirectory.appendingPathComponent("Old Meeting.wav"))
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: audioSamplesLoader,
            fileDownloader: downloader
        )
        viewModel.livePreviewEnabled = false
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)
        return (viewModel, try XCTUnwrap(viewModel.recordings.first))
    }

    func testRecorderRetranscriptionCopyIsLocalized() throws {
        for key in [
            "recorder.retranscribe",
            "recorder.retranscribing",
            "recorder.retranscribeConfirmation.title",
            "recorder.retranscribeConfirmation.message"
        ] {
            for language in ["de", "en", "ja", "zh-Hans"] {
                XCTAssertFalse(try TestSupport.localizedCatalogValue(for: key, language: language).isEmpty)
            }
        }
    }

    func testRecorderStopEntersFinalizingBeforeAudioFinalizationCompletes() async throws {
        try preserveStandardDefaults()
        let defaults = try makeDefaults()
        let recordingsDirectory = makeTemporaryDirectory()
        let recorderService = AudioRecorderService()
        recorderService.recordingsDirectoryOverride = recordingsDirectory
        recorderService.startRecordingOverride = { _, _, _, outputURL, _ in
            try Data("placeholder".utf8).write(to: outputURL)
            return outputURL
        }
        let gate = RecorderStopFinalizationGate()
        recorderService.stopRecordingOverride = { outputURL in
            try await gate.wait(outputURL: outputURL)
        }

        let viewModel = makeViewModel(defaults: defaults, recorderService: recorderService)
        viewModel.transcriptionEnabled = false
        _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)

        viewModel.stopRecording()

        XCTAssertEqual(viewModel.state, .finalizing)
        XCTAssertFalse(viewModel.canToggleRecording)
        for _ in 0..<100 where !(await gate.hasStarted()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let finalizationStarted = await gate.hasStarted()
        XCTAssertTrue(finalizationStarted)

        await gate.resume()
        for _ in 0..<100 where viewModel.state != .idle {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(viewModel.state, .idle)
    }

    // MARK: - Background final transcription (#1080)

    /// Back-to-back meetings: the next recording starts while the transcript of the
    /// one before is made. Transcripts run one at a time, in the order the recordings
    /// stopped, and each reports to its own API session exactly once.
    func testNextRecordingStartsWhileEarlierTranscriptsArePending() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let marker = OSAllocatedUnfairLock(initialState: Float(0.1))
        let announcements = RecorderAnnouncementLog()
        let viewModel = makeQueueViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            marker: marker,
            accessibilityAnnouncementService: announcements.service
        )
        var readyTexts: [String] = []
        var stoppedEvents = 0
        EventBus.shared.emissionObserverForTesting = { event in
            switch event {
            case .recorderTranscriptReady(let payload): readyTexts.append(payload.text)
            case .recordingStopped: stoppedEvents += 1
            default: break
            }
        }

        let first = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first transcript started") { await gate.waitingCount == 1 }
        XCTAssertEqual(viewModel.state, .idle)
        XCTAssertTrue(viewModel.canToggleRecording)
        XCTAssertEqual(viewModel.apiRecorderSession(id: first)?.status, .finalizing)

        marker.withLock { $0 = 0.2 }
        let second = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        XCTAssertEqual(viewModel.state, .recording)
        XCTAssertEqual(viewModel.apiRecorderSession(id: second)?.status, .recording)
        XCTAssertEqual(viewModel.apiRecorderSession(id: first)?.status, .finalizing)
        XCTAssertEqual(try viewModel.apiStopRecording(), second)
        try await waitUntil("the second recording is queued") { viewModel.pendingTranscriptions.count == 2 }
        XCTAssertEqual(viewModel.pendingTranscriptions.map(\.status), [.transcribing, .waiting])
        XCTAssertTrue(viewModel.isTranscribing)
        let waitingCount = await gate.waitingCount
        XCTAssertEqual(waitingCount, 1, "The second transcript waits for the first")

        // Both recordings are listed right away, each with its place in the queue.
        try await waitForRecordingsToLoad(viewModel, count: 2)
        let firstItem = try XCTUnwrap(recording(of: first, in: viewModel))
        let secondItem = try XCTUnwrap(recording(of: second, in: viewModel))
        XCTAssertEqual(viewModel.transcriptionStatus(for: firstItem), .transcribing)
        XCTAssertEqual(viewModel.transcriptionStatus(for: secondItem), .waiting)

        await gate.finishNext(.text("first meeting"))
        let firstSession = try await waitForRecorderSession(viewModel, id: first, status: .completed)
        XCTAssertEqual(firstSession.text, "first meeting")
        XCTAssertEqual(viewModel.apiRecorderSession(id: second)?.status, .finalizing)
        try await waitUntil("the second transcript started") { await gate.waitingCount == 1 }
        XCTAssertEqual(viewModel.pendingTranscriptions.map(\.status), [.transcribing])

        await gate.finishNext(.text("second meeting"))
        let secondSession = try await waitForRecorderSession(viewModel, id: second, status: .completed)
        XCTAssertEqual(secondSession.text, "second meeting")
        XCTAssertTrue(viewModel.pendingTranscriptions.isEmpty)
        XCTAssertFalse(viewModel.isTranscribing)

        let startedMarkers = await gate.startedMarkers
        XCTAssertEqual(startedMarkers, [0.1, 0.2])
        XCTAssertEqual(readyTexts, ["first meeting", "second meeting"])
        XCTAssertEqual(stoppedEvents, 2)
        for session in [firstSession, secondSession] {
            let audioURL = URL(fileURLWithPath: try XCTUnwrap(session.outputFile))
            let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
            XCTAssertEqual(try String(contentsOf: transcriptURL, encoding: .utf8), session.text)
        }
        // Started, stopped, started, stopped, then one "transcript saved" per recording.
        let messages = announcements.messages
        XCTAssertEqual(messages.count, 6, "\(messages)")
        if messages.count == 6 {
            XCTAssertEqual(messages[0], messages[2])
            XCTAssertEqual(messages[1], messages[3])
            XCTAssertEqual(messages[4], messages[5])
            XCTAssertNotEqual(messages[4], messages[1])
        }
    }

    /// A failed transcript fails only its own recording and API session.
    func testFailedTranscriptDoesNotAffectTheNextRecording() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let marker = OSAllocatedUnfairLock(initialState: Float(0.1))
        let viewModel = makeQueueViewModel(defaults: try makeDefaults(), modelManager: modelManager, marker: marker)

        let first = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first transcript started") { await gate.waitingCount == 1 }
        marker.withLock { $0 = 0.2 }
        let second = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the second recording is queued") { viewModel.pendingTranscriptions.count == 2 }

        await gate.finishNext(.failure("HTTP 500: provider unavailable"))
        let failedSession = try await waitForRecorderSession(viewModel, id: first, status: .failed)
        XCTAssertTrue(failedSession.error?.contains("HTTP 500") == true)
        try await waitUntil("the second transcript started") { await gate.waitingCount == 1 }
        XCTAssertEqual(viewModel.apiRecorderSession(id: second)?.status, .finalizing)

        await gate.finishNext(.text("second meeting"))
        let secondSession = try await waitForRecorderSession(viewModel, id: second, status: .completed)
        XCTAssertEqual(secondSession.text, "second meeting")
        XCTAssertNil(secondSession.error)

        let firstURL = URL(fileURLWithPath: try XCTUnwrap(failedSession.outputFile))
        let secondURL = URL(fileURLWithPath: try XCTUnwrap(secondSession.outputFile))
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failureSidecarURL(for: firstURL).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: failureSidecarURL(for: secondURL).path))
        try await waitForRecordingsToLoad(viewModel, count: 2) {
            $0.transcript != nil || $0.transcriptionFailure != nil
        }
        XCTAssertNotNil(try XCTUnwrap(recording(of: first, in: viewModel)).transcriptionFailure)
        XCTAssertEqual(try XCTUnwrap(recording(of: second, in: viewModel)).transcript, "second meeting")
    }

    /// Quitting with transcripts pending keeps the audio and lists the recordings as
    /// not transcribed, with the reason. A result that arrives afterwards changes nothing.
    func testQuittingWithPendingTranscriptsKeepsTheRecordingsWithoutTranscripts() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let marker = OSAllocatedUnfairLock(initialState: Float(0.1))
        let viewModel = makeQueueViewModel(defaults: try makeDefaults(), modelManager: modelManager, marker: marker)

        let first = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first transcript started") { await gate.waitingCount == 1 }
        marker.withLock { $0 = 0.2 }
        let second = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the second recording is queued") { viewModel.pendingTranscriptions.count == 2 }
        let audioURLs = try [first, second].map {
            URL(fileURLWithPath: try XCTUnwrap(viewModel.apiRecorderSession(id: $0)?.outputFile))
        }

        viewModel.markPendingTranscriptionsInterrupted()

        XCTAssertTrue(viewModel.pendingTranscriptions.isEmpty)
        XCTAssertFalse(viewModel.isTranscribing)
        let interrupted = String(localized: "recorder.transcriptionInterruptedError")
        for audioURL in audioURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
            let transcriptURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
            XCTAssertFalse(FileManager.default.fileExists(atPath: transcriptURL.path))
            let failure = try JSONDecoder().decode(
                AudioRecorderViewModel.RecordingTranscriptionFailure.self,
                from: Data(contentsOf: failureSidecarURL(for: audioURL))
            )
            XCTAssertEqual(failure.phase, .finalTranscription)
            XCTAssertEqual(failure.providerError, interrupted)
        }

        // The first transcript's result arrives after quitting. A later recording's
        // transcript starts only after that, and finishes after it.
        var readyTexts: [String] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .recorderTranscriptReady(let payload) = event { readyTexts.append(payload.text) }
        }
        await gate.finishNext(.text("late transcript"))
        marker.withLock { $0 = 0.3 }
        let third = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the third transcript started") { await gate.waitingCount == 1 }
        await gate.finishNext(.text("third meeting"))
        _ = try await waitForRecorderSession(viewModel, id: third, status: .completed)

        XCTAssertEqual(readyTexts, ["third meeting"])
        let startedMarkers = await gate.startedMarkers
        XCTAssertEqual(startedMarkers, [0.1, 0.3], "The second transcript must not start after quitting")
        let firstTranscriptURL = audioURLs[0].deletingPathExtension().appendingPathExtension("txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstTranscriptURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failureSidecarURL(for: audioURLs[0]).path))
    }

    /// While a queued transcript uses the engine, the next recording's live preview
    /// waits. The older transcript leaves the newer recording's preview alone.
    func testLivePreviewWaitsForAQueuedTranscriptOnTheSameEngine() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let marker = OSAllocatedUnfairLock(initialState: Float(0.1))
        var previewStarts = 0
        let viewModel = makeQueueViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            marker: marker,
            livePreviewStartObserver: { previewStarts += 1 }
        )
        viewModel.livePreviewEnabled = true
        var finalPreviews: [String] = []
        EventBus.shared.emissionObserverForTesting = { event in
            if case .partialTranscriptionUpdate(let payload) = event, payload.isFinal {
                finalPreviews.append(payload.text)
            }
        }

        _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        XCTAssertEqual(previewStarts, 1)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first transcript started") { await gate.waitingCount == 1 }

        marker.withLock { $0 = 0.2 }
        _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        XCTAssertEqual(previewStarts, 1, "The preview must wait for the engine of the queued transcript")
        XCTAssertTrue(viewModel.isLivePreviewWaiting)
        viewModel.partialText = "second meeting so far"

        await gate.finishNext(.text("first meeting"))
        try await waitUntil("the preview started") { previewStarts == 2 }
        XCTAssertFalse(viewModel.isLivePreviewWaiting)
        XCTAssertEqual(viewModel.partialText, "second meeting so far")
        XCTAssertTrue(finalPreviews.isEmpty, "The first transcript must not end the second recording's preview")

        _ = try viewModel.apiStopRecording()
        try await waitUntil("the second transcript started") { await gate.waitingCount == 1 }
        await gate.finishNext(.text("second meeting"))
        try await waitUntil("the second transcript is saved") { viewModel.pendingTranscriptions.isEmpty }
        XCTAssertEqual(viewModel.partialText, "second meeting")
        XCTAssertEqual(finalPreviews, ["second meeting"])
        let startedMarkers = await gate.startedMarkers
        XCTAssertEqual(startedMarkers, [0.1, 0.2])
    }

    /// A preview on another engine starts right away; the transcripts still run one at a time.
    func testLivePreviewOnAnotherEngineStartsWhileATranscriptIsQueued() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate, providerIds: ["groq", "assemblyai"])
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let marker = OSAllocatedUnfairLock(initialState: Float(0.1))
        var previewStarts = 0
        let viewModel = makeQueueViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            marker: marker,
            livePreviewStartObserver: { previewStarts += 1 }
        )

        _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first transcript started") { await gate.waitingCount == 1 }

        viewModel.selectedEngine = "assemblyai"
        viewModel.livePreviewEnabled = true
        marker.withLock { $0 = 0.2 }
        let second = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        XCTAssertEqual(previewStarts, 1)
        XCTAssertFalse(viewModel.isLivePreviewWaiting)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the second recording is queued") { viewModel.pendingTranscriptions.count == 2 }
        let waitingCount = await gate.waitingCount
        XCTAssertEqual(waitingCount, 1)

        await gate.finishNext(.text("first meeting"))
        try await waitUntil("the second transcript started") { await gate.waitingCount == 1 }
        await gate.finishNext(.text("second meeting"))
        let secondSession = try await waitForRecorderSession(viewModel, id: second, status: .completed)
        XCTAssertEqual(secondSession.text, "second meeting")
        let startedMarkers = await gate.startedMarkers
        XCTAssertEqual(startedMarkers, [0.1, 0.2])
    }

    /// A queued recording keeps its files and is transcribed once, with the speaker
    /// detection chosen when it stopped: it can be neither transcribed again nor
    /// deleted before its transcript is done.
    func testQueuedRecordingCanNeitherBeTranscribedAgainNorDeleted() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeQueueViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            marker: OSAllocatedUnfairLock(initialState: Float(0.1))
        )
        viewModel.detectSpeakers = true
        var speakerInputs: [SpeakerRecordingInput] = []
        viewModel.speakerRecordIntake = { input in
            speakerInputs.append(input)
            return UUID()
        }

        let session = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the transcript started") { await gate.waitingCount == 1 }
        viewModel.detectSpeakers = false
        try await waitForRecordingsToLoad(viewModel, count: 1)
        let item = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertEqual(viewModel.transcriptionStatus(for: item), .transcribing)
        XCTAssertFalse(viewModel.canTranscribeRecording(item))

        viewModel.transcribeRecording(item)
        XCTAssertNil(viewModel.retranscribingRecordingURL)
        viewModel.deleteRecording(item)
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))
        XCTAssertEqual(viewModel.recordings.count, 1)

        await gate.finishNext(.text("meeting notes"))
        let completed = try await waitForRecorderSession(viewModel, id: session, status: .completed)
        XCTAssertEqual(completed.text, "meeting notes")
        XCTAssertEqual(speakerInputs.count, 1)
        XCTAssertNotNil(speakerInputs.first?.recorderRecordingID)
        XCTAssertNil(viewModel.transcriptionStatus(for: item))
        XCTAssertTrue(viewModel.canTranscribeRecording(item))
        let startedMarkers = await gate.startedMarkers
        XCTAssertEqual(startedMarkers.count, 1)
    }

    /// Back-to-back calendar meetings: the next meeting is recorded while the first is
    /// transcribed, and each transcript keeps its own meeting details.
    func testBackToBackCalendarMeetingsKeepTheirOwnMeetingDetails() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeQueueViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            marker: OSAllocatedUnfairLock(initialState: Float(0.1))
        )
        let planning = makeCalendarMeetingTranscriptMetadata(eventIdentifier: "planning", title: "Planning")
        let review = makeCalendarMeetingTranscriptMetadata(eventIdentifier: "review", title: "Review")

        let planningHandle = try await viewModel.startCalendarMeetingRecording(
            preferredBaseName: "Planning",
            transcriptMetadata: planning
        )
        try viewModel.stopCalendarMeetingRecording(handle: planningHandle)
        try await waitUntil("the first transcript started") { await gate.waitingCount == 1 }
        let reviewHandle = try await viewModel.startCalendarMeetingRecording(
            preferredBaseName: "Review",
            transcriptMetadata: review
        )
        try viewModel.stopCalendarMeetingRecording(handle: reviewHandle)
        try await waitUntil("the second meeting is queued") { viewModel.pendingTranscriptions.count == 2 }

        await gate.finishNext(.text("planning notes"))
        try await waitUntil("the second transcript started") { await gate.waitingCount == 1 }
        await gate.finishNext(.text("review notes"))
        try await waitUntil("both transcripts are saved") { viewModel.pendingTranscriptions.isEmpty }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for (handle, metadata, text) in [
            (planningHandle, planning, "planning notes"),
            (reviewHandle, review, "review notes")
        ] {
            let documentURL = handle.outputURL.deletingPathExtension().appendingPathExtension("transcript.json")
            let document = try decoder.decode(RecordingTranscriptDocument.self, from: Data(contentsOf: documentURL))
            XCTAssertEqual(document.calendarEvent, metadata)
            XCTAssertEqual(document.text, text)
        }
    }

    /// A queued transcript holds no audio once its file is complete; it reads the file
    /// when its turn comes, so back-to-back meetings do not pile up audio in memory.
    func testQueuedTranscriptsHoldNoAudioOnceTheirFilesAreComplete() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let marker = OSAllocatedUnfairLock(initialState: Float(0.1))
        var loadedFiles: [String] = []
        let viewModel = makeQueueViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            marker: marker,
            audioSamplesLoader: { url in
                loadedFiles.append(url.lastPathComponent)
                return Array(repeating: 0.7, count: Int(AudioRecorderService.transcriptionSampleRate))
            },
            // As long as the captured second of audio.
            recordingDurationReader: { _ in 1 }
        )

        let first = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first transcript started") { await gate.waitingCount == 1 }
        marker.withLock { $0 = 0.2 }
        let second = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the second recording is queued") { viewModel.pendingTranscriptions.count == 2 }

        XCTAssertEqual(viewModel.queuedFinalTranscriptionSampleCounts, [0, 0])
        XCTAssertEqual(loadedFiles.count, 1, "The waiting transcript reads its file when its turn comes")

        await gate.finishNext(.text("first meeting"))
        try await waitUntil("the second transcript started") { await gate.waitingCount == 1 }
        await gate.finishNext(.text("second meeting"))
        let firstSession = try await waitForRecorderSession(viewModel, id: first, status: .completed)
        let secondSession = try await waitForRecorderSession(viewModel, id: second, status: .completed)
        XCTAssertEqual(firstSession.text, "first meeting")
        XCTAssertEqual(secondSession.text, "second meeting")
        // The engine got each file's audio, not the captured audio.
        let startedMarkers = await gate.startedMarkers
        XCTAssertEqual(startedMarkers, [0.7, 0.7])
        XCTAssertEqual(loadedFiles, [firstSession, secondSession].compactMap {
            $0.outputFile.map { URL(fileURLWithPath: $0).lastPathComponent }
        })
    }

    /// A file that fails the check at stop leaves its queued transcript the captured
    /// audio, which the transcript uses when the file cannot be read.
    func testQueuedTranscriptKeepsCapturedAudioWhenItsFileFailsTheCheck() async throws {
        try preserveStandardDefaults()
        let gate = RecorderTranscriptionGate()
        setupGatedPluginManager(gate: gate)
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let marker = OSAllocatedUnfairLock(initialState: Float(0.1))
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let viewModel = makeQueueViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            marker: marker,
            audioSamplesLoader: { _ in throw AudioFileService.AudioFileError.conversionFailed("truncated file") },
            // The first file cannot be opened, the second has no audio.
            recordingDurationReader: { _ in
                let check = checks.withLock { count in
                    count += 1
                    return count
                }
                if check == 1 { throw AudioFileService.AudioFileError.unsupportedFormat }
                return 0
            }
        )
        let capturedSampleCount = Int(AudioRecorderService.transcriptionSampleRate)

        let first = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the first transcript started") { await gate.waitingCount == 1 }
        marker.withLock { $0 = 0.2 }
        let second = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()
        try await waitUntil("the second recording is queued") { viewModel.pendingTranscriptions.count == 2 }

        XCTAssertEqual(viewModel.queuedFinalTranscriptionSampleCounts, [capturedSampleCount, capturedSampleCount])

        await gate.finishNext(.text("first meeting"))
        try await waitUntil("the second transcript started") { await gate.waitingCount == 1 }
        await gate.finishNext(.text("second meeting"))
        let firstSession = try await waitForRecorderSession(viewModel, id: first, status: .completed)
        let secondSession = try await waitForRecorderSession(viewModel, id: second, status: .completed)
        XCTAssertEqual(firstSession.text, "first meeting")
        XCTAssertEqual(secondSession.text, "second meeting")
        let startedMarkers = await gate.startedMarkers
        XCTAssertEqual(startedMarkers, [0.1, 0.2], "Each transcript used its own captured audio")
    }

    /// A file that was complete at stop but cannot be read when its turn comes leaves
    /// the recording with its audio, listed as not transcribed, to be transcribed again.
    func testCompleteFileThatCannotBeReadLaterLeavesTheRecordingNotTranscribed() async throws {
        try preserveStandardDefaults()
        setupPluginManager(groqBehavior: .success("not from this recording"))
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: makeTemporaryDirectory()),
            audioSamplesLoader: { _ in throw AudioFileService.AudioFileError.fileNotFound },
            recordingDurationReader: { _ in 1 }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .failed)
        XCTAssertTrue(session.error?.contains("File not found") == true, session.error ?? "no error")
        let audioURL = URL(fileURLWithPath: try XCTUnwrap(session.outputFile))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failureSidecarURL(for: audioURL).path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: audioURL.deletingPathExtension().appendingPathExtension("txt").path
        ))
        let plugin = try XCTUnwrap(
            PluginManager.shared.transcriptionEngine(for: "groq") as? AudioRecorderMockTranscriptionPlugin
        )
        XCTAssertNil(plugin.lastRequest, "The engine never gets audio the job could not read")

        try await waitForRecordingsToLoad(viewModel, count: 1) { $0.transcriptionFailure != nil }
        let recording = try XCTUnwrap(viewModel.recordings.first)
        XCTAssertNil(recording.transcript)
        XCTAssertEqual(recording.transcriptionFailure?.phase, .preparingFinalAudio)
        XCTAssertTrue(viewModel.pendingTranscriptions.isEmpty)
        XCTAssertTrue(viewModel.canTranscribeRecording(recording), "The recording can be transcribed again")
    }

    func testFinalizedFileCheckAllowsOnlyASmallShortfall() {
        func isComplete(_ fileDuration: TimeInterval, of capturedDuration: TimeInterval) -> Bool {
            AudioRecorderViewModel.finalizedFileIsComplete(fileDuration: fileDuration, capturedDuration: capturedDuration)
        }
        XCTAssertTrue(isComplete(10, of: 10))
        XCTAssertTrue(isComplete(11, of: 10), "A longer file holds the whole recording")
        XCTAssertTrue(isComplete(9.1, of: 10), "Up to a second shorter")
        XCTAssertFalse(isComplete(8.8, of: 10))
        XCTAssertTrue(isComplete(3_540, of: 3_600), "Up to 2 % of a long recording shorter")
        XCTAssertFalse(isComplete(3_500, of: 3_600))
        XCTAssertFalse(isComplete(0, of: 0), "A file without audio")
        XCTAssertFalse(isComplete(.nan, of: 10))
        XCTAssertFalse(isComplete(.infinity, of: 10))
    }

    func testRecordingDurationReaderReadsTheFileHeader() async throws {
        let directory = makeTemporaryDirectory()
        let wavURL = directory.appendingPathComponent("Meeting.wav")
        try writePCMFile(at: wavURL, frameCount: 72_000, sampleRate: 48_000, channelCount: 2, sample: 0.25)
        let wavDuration = try await AudioRecorderViewModel.readRecordingDuration(wavURL)
        XCTAssertEqual(wavDuration, 1.5, accuracy: 0.001)

        let m4aURL = directory.appendingPathComponent("Meeting.m4a")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
            buffer.frameLength = 96_000
            let file = try AVAudioFile(forWriting: m4aURL, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            try file.write(from: buffer)
        }
        let m4aDuration = try await AudioRecorderViewModel.readRecordingDuration(m4aURL)
        XCTAssertEqual(m4aDuration, 2, accuracy: 0.05)

        let placeholderURL = directory.appendingPathComponent("Placeholder.wav")
        try Data("recorded".utf8).write(to: placeholderURL)
        do {
            _ = try await AudioRecorderViewModel.readRecordingDuration(placeholderURL)
            XCTFail("A file that is not audio has no length")
        } catch {}
    }

    /// #1863: the live session transcribed a frozen microphone's repeats while they played;
    /// the recording, which silenced them, is transcribed again instead.
    func testLiveTranscriptIsReplacedAfterTheMicrophoneFroze() async throws {
        try preserveStandardDefaults()
        let livePlugin = setupAnsweringLivePlugin()
        let modelManager = ModelManagerService()
        modelManager.selectProvider(livePlugin.providerId)
        let samples = Array(repeating: Float(0.25), count: Int(AudioRecorderService.transcriptionSampleRate * 6))
        let recorderService = makeRecorderService(recordingsDirectory: makeTemporaryDirectory(), samples: samples)
        recorderService.micSilencedFrameRangesOverride = [48_000..<192_000]
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: recorderService,
            audioSamplesLoader: { _ in samples },
            recordingDurationReader: { _ in 6 }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = true

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        try await waitUntil("the live session started") { livePlugin.liveSessionCreateCount == 1 }
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "batch transcript")
        XCTAssertEqual(livePlugin.batchTranscriptionCount, 1)
    }

    /// A live transcript's speaker record reads the complete file when its turn comes.
    func testLiveTranscriptSpeakerRecordReadsTheCompleteFile() async throws {
        try preserveStandardDefaults()
        let livePlugin = setupAnsweringLivePlugin()
        let modelManager = ModelManagerService()
        modelManager.selectProvider(livePlugin.providerId)
        let fileSamples = Array(repeating: Float(0.3), count: Int(AudioRecorderService.transcriptionSampleRate * 6))
        let viewModel = try makeLiveSpeakerViewModel(
            modelManager: modelManager,
            audioSamplesLoader: { _ in fileSamples }
        )
        var speakerSamples: [[Float]] = []
        viewModel.speakerRecordIntake = { input in
            speakerSamples.append(input.samples)
            return UUID()
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        try await waitUntil("the live session started") { livePlugin.liveSessionCreateCount == 1 }
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "live meeting notes")
        XCTAssertEqual(livePlugin.batchTranscriptionCount, 0, "The live session's result is the transcript")
        XCTAssertEqual(speakerSamples, [fileSamples])
    }

    /// A live transcript is saved when its file cannot be read for the speaker record;
    /// only the speaker record is left out, and transcribing the recording again adds it.
    func testLiveTranscriptIsSavedWhenItsFileCannotBeReadForTheSpeakerRecord() async throws {
        try preserveStandardDefaults()
        let livePlugin = setupAnsweringLivePlugin()
        let modelManager = ModelManagerService()
        modelManager.selectProvider(livePlugin.providerId)
        let viewModel = try makeLiveSpeakerViewModel(
            modelManager: modelManager,
            audioSamplesLoader: { _ in throw AudioFileService.AudioFileError.fileNotFound }
        )
        var speakerInputs = 0
        viewModel.speakerRecordIntake = { _ in
            speakerInputs += 1
            return UUID()
        }

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        try await waitUntil("the live session started") { livePlugin.liveSessionCreateCount == 1 }
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "live meeting notes")
        XCTAssertEqual(speakerInputs, 0)
        let audioURL = URL(fileURLWithPath: try XCTUnwrap(session.outputFile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: failureSidecarURL(for: audioURL).path))
    }

    /// Without a speaker record, a live transcript needs no audio, so nothing is read.
    func testLiveTranscriptWithoutSpeakerRecordReadsNoAudio() async throws {
        try preserveStandardDefaults()
        let livePlugin = setupAnsweringLivePlugin()
        let modelManager = ModelManagerService()
        modelManager.selectProvider(livePlugin.providerId)
        var loads = 0
        let viewModel = try makeLiveSpeakerViewModel(
            modelManager: modelManager,
            audioSamplesLoader: { _ in
                loads += 1
                return []
            }
        )
        viewModel.detectSpeakers = false

        let sessionID = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)
        try await waitUntil("the live session started") { livePlugin.liveSessionCreateCount == 1 }
        _ = try viewModel.apiStopRecording()

        let session = try await waitForRecorderSession(viewModel, id: sessionID, status: .completed)
        XCTAssertEqual(session.text, "live meeting notes")
        XCTAssertEqual(loads, 0)
    }

    func testRecorderTranscriptionQueueCopyIsLocalized() throws {
        for key in [
            "recorder.transcriptionQueue",
            "recorder.transcriptionWaiting",
            "recorder.livePreviewWaitsForQueue",
            "recorder.transcriptionInterruptedError"
        ] {
            for language in ["de", "en", "ja", "zh-Hans"] {
                XCTAssertFalse(try TestSupport.localizedCatalogValue(for: key, language: language).isEmpty)
            }
        }
    }

    func testRecorderFinalizationStreamsMixedAudioAcrossChunkBoundaries() async throws {
        let directory = makeTemporaryDirectory()
        let micURL = directory.appendingPathComponent("mic.wav")
        let systemURL = directory.appendingPathComponent("system.wav")
        let outputURL = directory.appendingPathComponent("mixed.wav")
        let outputFrameCount = Int(AudioRecorderService.finalizationChunkFrameCount) * 3 + 137
        let micFrameCount = Int(
            (Double(outputFrameCount) * 44_100 / 48_000).rounded(.up)
        )

        try writePCMFile(
            at: micURL,
            frameCount: micFrameCount,
            sampleRate: 44_100,
            channelCount: 1,
            sample: 0.1
        )
        try writePCMFile(
            at: systemURL,
            frameCount: outputFrameCount,
            sampleRate: 48_000,
            channelCount: 2,
            sample: 0.2
        )

        let recorderService = AudioRecorderService()
        let resultURL = await recorderService.finalizeRecording(.init(
            finalOutputURL: outputURL,
            micTempURL: micURL,
            systemTempURL: systemURL,
            outputFormat: .wav,
            trackMode: .mixed,
            micDuckingMode: .aggressive,
            transcriptionSamples: [],
            usesFinalizationOverride: false
        ))

        XCTAssertEqual(resultURL, outputURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: micURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: systemURL.path))

        let outputFile = try AVAudioFile(forReading: outputURL)
        XCTAssertLessThanOrEqual(abs(Int(outputFile.length) - outputFrameCount), 1)
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFile.processingFormat,
            frameCapacity: AVAudioFrameCount(outputFile.length)
        ) else {
            return XCTFail("Could not allocate mixed-audio verification buffer")
        }
        try outputFile.read(into: outputBuffer)
        let leftChannel = try XCTUnwrap(outputBuffer.floatChannelData?[0])
        let rightChannel = try XCTUnwrap(outputBuffer.floatChannelData?[1])
        XCTAssertEqual(leftChannel[0], 0.3, accuracy: 0.01)
        XCTAssertEqual(rightChannel[0], 0.3, accuracy: 0.01)
        let chunkSize = Int(AudioRecorderService.finalizationChunkFrameCount)
        for boundary in [chunkSize, chunkSize * 2] {
            XCTAssertEqual(leftChannel[boundary - 1], leftChannel[boundary], accuracy: 0.002)
            XCTAssertEqual(rightChannel[boundary - 1], rightChannel[boundary], accuracy: 0.002)
            XCTAssertLessThan(leftChannel[boundary], 0.23)
            XCTAssertLessThan(rightChannel[boundary], 0.23)
        }
        XCTAssertEqual(leftChannel[outputFrameCount - 1], 0.218, accuracy: 0.002)
        XCTAssertEqual(rightChannel[outputFrameCount - 1], 0.218, accuracy: 0.002)
    }

    func testRecorderFinalizationStreamsSingleSourceM4AConversion() async throws {
        let directory = makeTemporaryDirectory()
        let sourceURL = directory.appendingPathComponent("mic.wav")
        let outputURL = directory.appendingPathComponent("recording.m4a")
        let frameCount = Int(AudioRecorderService.finalizationChunkFrameCount) * 3 + 137
        try writePCMFile(
            at: sourceURL,
            frameCount: frameCount,
            sampleRate: 48_000,
            channelCount: 2,
            sample: 0.1
        )

        let recorderService = AudioRecorderService()
        let resultURL = await recorderService.finalizeRecording(.init(
            finalOutputURL: outputURL,
            micTempURL: sourceURL,
            systemTempURL: nil,
            outputFormat: .m4a,
            trackMode: .mixed,
            micDuckingMode: .off,
            transcriptionSamples: [],
            usesFinalizationOverride: false
        ))

        XCTAssertEqual(resultURL, outputURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path))
        let outputFile = try AVAudioFile(forReading: outputURL)
        let outputDuration = Double(outputFile.length) / outputFile.processingFormat.sampleRate
        XCTAssertEqual(outputDuration, Double(frameCount) / 48_000, accuracy: 0.05)
    }

    private func makeViewModel(
        defaults: UserDefaults,
        modelManager: ModelManagerService = ModelManagerService(),
        recorderService: AudioRecorderService? = nil,
        dictionaryService: DictionaryService? = nil,
        audioDeviceService: AudioDeviceService = AudioDeviceService(initialInputDevices: [], monitorDeviceChanges: false),
        audioSamplesLoader: AudioRecorderViewModel.AudioSamplesLoader? = nil,
        fileDownloader: UbiquitousFileDownloader = .live,
        recordingDurationReader: AudioRecorderViewModel.RecordingDurationReader? = nil,
        speechRegionDetector: any SpeechRegionDetecting = WholeRecordingSpeechDetector(),
        recordingsLoader: AudioRecorderViewModel.RecordingsLoader? = nil,
        recorderCompletionsLoader: AudioRecorderViewModel.RecorderCompletionsLoader? = nil,
        trash: URL? = nil,
        livePreviewStartObserver: (() -> Void)? = nil,
        accessibilityAnnouncementService: AccessibilityAnnouncementService? = nil,
        microphoneIncidentNotifier: RecorderMicrophoneIncidentNotifying? = nil
    ) -> AudioRecorderViewModel {
        setupEventBus()
        let resolvedRecorderService = recorderService ?? {
            let service = AudioRecorderService()
            service.recordingsDirectoryOverride = makeTemporaryDirectory()
            return service
        }()
        let viewModel = AudioRecorderViewModel(
            recorderService: resolvedRecorderService,
            modelManager: modelManager,
            dictionaryService: dictionaryService ?? DictionaryService(appSupportDirectory: makeTemporaryDirectory()),
            audioDeviceService: audioDeviceService,
            defaults: defaults,
            audioSamplesLoader: audioSamplesLoader,
            fileDownloader: fileDownloader,
            recordingDurationReader: recordingDurationReader,
            speechRegionDetector: speechRegionDetector,
            recordingsLoader: recordingsLoader,
            recorderCompletionsLoader: recorderCompletionsLoader,
            recordingFileTrasher: TestSupport.recordingFileTrasher(into: trash ?? makeTemporaryDirectory()),
            livePreviewStartObserver: livePreviewStartObserver,
            accessibilityAnnouncementService: accessibilityAnnouncementService,
            microphoneIncidentNotifier: microphoneIncidentNotifier ?? RecordingMicrophoneIncidentNotifier()
        )
        // Runs before the folders are removed and the event bus is restored: a stop
        // still running would lose its file and report to the next test's event bus.
        addTeardownBlock { @MainActor [weak viewModel] in
            for _ in 0..<500 where viewModel?.state == .finalizing {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotEqual(viewModel?.state, .finalizing, "The stop is still running and can reach the next test")
        }
        return viewModel
    }

    private func writePCMFile(
        at url: URL,
        frameCount: Int,
        sampleRate: Double,
        channelCount: AVAudioChannelCount,
        sample: Float
    ) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channelCount,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            return XCTFail("Could not allocate recorder finalization fixture")
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        for channel in 0..<Int(channelCount) {
            buffer.floatChannelData?[channel].update(repeating: sample, count: frameCount)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    private func makeFinalTranscriptionViewModel(
        defaults: UserDefaults,
        modelManager: ModelManagerService,
        recordingsDirectory: URL? = nil,
        samples: [Float] = Array(repeating: 0.25, count: Int(AudioRecorderService.transcriptionSampleRate)),
        fileDownloader: UbiquitousFileDownloader = .live,
        speechRegionDetector: any SpeechRegionDetecting = WholeRecordingSpeechDetector(),
        dictionaryService: DictionaryService? = nil
    ) -> AudioRecorderViewModel {
        let recorderService = makeRecorderService(
            recordingsDirectory: recordingsDirectory ?? makeTemporaryDirectory(),
            samples: samples
        )
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: recorderService,
            dictionaryService: dictionaryService,
            fileDownloader: fileDownloader,
            speechRegionDetector: speechRegionDetector
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false
        return viewModel
    }

    private func makeRecorderService(
        recordingsDirectory: URL,
        outputURL: URL? = nil,
        samples: [Float] = Array(repeating: 0.25, count: Int(AudioRecorderService.transcriptionSampleRate))
    ) -> AudioRecorderService {
        let recorderService = AudioRecorderService()
        recorderService.recordingsDirectoryOverride = recordingsDirectory
        recorderService.startRecordingOverride = { _, _, _, proposedOutputURL, _ in
            let resolvedOutputURL = outputURL ?? proposedOutputURL
            try FileManager.default.createDirectory(
                at: resolvedOutputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("placeholder".utf8).write(to: resolvedOutputURL)
            return resolvedOutputURL
        }
        recorderService.stopRecordingOverride = { resolvedOutputURL in
            try Data("recorded".utf8).write(to: resolvedOutputURL)
            return resolvedOutputURL
        }
        recorderService.currentBufferOverride = { samples }
        return recorderService
    }

    /// A Recorder whose recordings hold `marker` in every sample, so the engine can
    /// tell them apart.
    private func makeQueueViewModel(
        defaults: UserDefaults,
        modelManager: ModelManagerService,
        marker: OSAllocatedUnfairLock<Float>,
        audioSamplesLoader: AudioRecorderViewModel.AudioSamplesLoader? = nil,
        recordingDurationReader: AudioRecorderViewModel.RecordingDurationReader? = nil,
        livePreviewStartObserver: (() -> Void)? = nil,
        accessibilityAnnouncementService: AccessibilityAnnouncementService? = nil
    ) -> AudioRecorderViewModel {
        let recorderService = makeRecorderService(recordingsDirectory: makeTemporaryDirectory())
        recorderService.currentBufferOverride = {
            Array(repeating: marker.withLock { $0 }, count: Int(AudioRecorderService.transcriptionSampleRate))
        }
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: recorderService,
            audioSamplesLoader: audioSamplesLoader,
            recordingDurationReader: recordingDurationReader,
            livePreviewStartObserver: livePreviewStartObserver,
            accessibilityAnnouncementService: accessibilityAnnouncementService
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = false
        return viewModel
    }

    /// A Recorder with live preview and speaker records. Its six captured seconds
    /// are matched by a complete file.
    private func makeLiveSpeakerViewModel(
        modelManager: ModelManagerService,
        audioSamplesLoader: @escaping AudioRecorderViewModel.AudioSamplesLoader
    ) throws -> AudioRecorderViewModel {
        let captureSamples = Array(repeating: Float(0.25), count: Int(AudioRecorderService.transcriptionSampleRate * 6))
        let viewModel = makeViewModel(
            defaults: try makeDefaults(),
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: makeTemporaryDirectory(), samples: captureSamples),
            audioSamplesLoader: audioSamplesLoader,
            recordingDurationReader: { _ in 6 }
        )
        viewModel.transcriptionEnabled = true
        viewModel.livePreviewEnabled = true
        viewModel.detectSpeakers = true
        return viewModel
    }

    /// The mock engines, and a live engine whose session answers all audio.
    private func setupAnsweringLivePlugin() -> AudioRecorderAnsweringLivePlugin {
        setupPluginManager()
        let livePlugin = AudioRecorderAnsweringLivePlugin()
        PluginManager.shared.loadedPlugins.append(LoadedPlugin(
            manifest: PluginManifest(
                id: AudioRecorderAnsweringLivePlugin.pluginId,
                name: AudioRecorderAnsweringLivePlugin.pluginName,
                version: "1.0.0",
                principalClass: "AudioRecorderAnsweringLivePlugin"
            ),
            instance: livePlugin,
            bundle: Bundle.main,
            sourceURL: makeTemporaryDirectory(),
            isEnabled: true
        ))
        return livePlugin
    }

    /// Engines whose transcriptions wait for `gate`.
    private func setupGatedPluginManager(
        gate: RecorderTranscriptionGate,
        providerIds: [String] = ["groq"],
        locality: String? = nil
    ) {
        let previousPluginManager = PluginManager.shared
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
        }
        // A test that stops early must not leave transcriptions waiting.
        addTeardownBlock {
            await gate.finishAll(.failure("The test ended"))
        }

        let appSupportDirectory = makeTemporaryDirectory()
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = providerIds.map { providerId in
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.gated.\(providerId)",
                    name: providerId,
                    version: "1.0.0",
                    principalClass: "RecorderGatedTranscriptionPlugin",
                    locality: locality
                ),
                instance: RecorderGatedTranscriptionPlugin(providerId: providerId, gate: gate),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        }
        PluginManager.shared = pluginManager
    }

    private func recording(
        of sessionID: UUID,
        in viewModel: AudioRecorderViewModel
    ) -> AudioRecorderViewModel.RecordingItem? {
        guard let outputFile = viewModel.apiRecorderSession(id: sessionID)?.outputFile else { return nil }
        let fileName = URL(fileURLWithPath: outputFile).lastPathComponent
        return viewModel.recordings.first { $0.fileName == fileName }
    }

    private func waitUntil(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting until \(description)", file: file, line: line)
    }

    private func failureSidecarURL(for audioURL: URL) -> URL {
        audioURL.appendingPathExtension("transcription-failure.json")
    }

    private func waitForRetranscriptionToFinish(
        _ viewModel: AudioRecorderViewModel,
        recordingsSatisfy: (AudioRecorderViewModel) -> Bool = { _ in true },
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<100 {
            // The operation flag is cleared before loadRecordings() publishes its asynchronous refresh.
            if viewModel.retranscribingRecordingURL == nil, recordingsSatisfy(viewModel) {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Recorder retranscription or recording reload did not finish", file: file, line: line)
    }

    /// The first load can already list the placeholder a start writes, before the stop has
    /// saved anything. A test that checks what the stop saves has to wait for that too.
    private func waitForRecordingsToLoad(
        _ viewModel: AudioRecorderViewModel,
        count: Int,
        recordingsSatisfy: (AudioRecorderViewModel.RecordingItem) -> Bool = { _ in true },
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<100 {
            if viewModel.recordings.count == count,
               viewModel.recordings.allSatisfy(recordingsSatisfy) {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(
            "Recorder library did not load \(count) items. Current count: \(viewModel.recordings.count)",
            file: file,
            line: line
        )
    }

    private func livePreviewStartCount(
        transcriptionEnabled: Bool,
        livePreviewEnabled: Bool
    ) async throws -> Int {
        let defaults = try makeDefaults()
        let recorderService = AudioRecorderService()
        recorderService.recordingsDirectoryOverride = makeTemporaryDirectory()
        recorderService.startRecordingOverride = { _, _, _, outputURL, _ in
            try Data("placeholder".utf8).write(to: outputURL)
            return outputURL
        }
        let modelManager = ModelManagerService()
        modelManager.selectProvider("groq")
        var startCount = 0
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: recorderService,
            livePreviewStartObserver: { startCount += 1 }
        )
        viewModel.transcriptionEnabled = transcriptionEnabled
        viewModel.livePreviewEnabled = livePreviewEnabled

        _ = try await viewModel.apiStartRecording(micEnabled: true, systemAudioEnabled: false)

        return startCount
    }

    private func waitForRecorderSession(
        _ viewModel: AudioRecorderViewModel,
        id: UUID,
        status: AudioRecorderViewModel.RecorderAPISessionStatus,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> AudioRecorderViewModel.RecorderAPISessionSnapshot {
        for _ in 0..<40 {
            if let session = viewModel.apiRecorderSession(id: id), session.status == status {
                return session
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let session = viewModel.apiRecorderSession(id: id)
        XCTFail("Recorder session \(id) did not reach \(status.rawValue). Current status: \(session?.status.rawValue ?? "missing")", file: file, line: line)
        return try XCTUnwrap(session, file: file, line: line)
    }

    private func makeRestorableRecorderFixture(
        restoreBehavior: AudioRecorderRestorableTranscriptionPlugin.RestoreBehavior = .succeeds,
        hasPersistedModel: Bool
    ) async throws -> RestorableRecorderFixture {
        try preserveStandardDefaults(additionalKeys: [
            AudioRecorderRestorableTranscriptionPlugin.loadedModelDefaultsKey
        ])
        let plugin = setupRestorablePluginManager(restoreBehavior: restoreBehavior)
        if hasPersistedModel {
            UserDefaults.standard.set(
                AudioRecorderRestorableTranscriptionPlugin.modelId,
                forKey: AudioRecorderRestorableTranscriptionPlugin.loadedModelDefaultsKey
            )
        }

        let defaults = try makeDefaults()
        let modelManager = ModelManagerService()
        modelManager.setPluginRestoreWaitConfigurationForTesting(
            initialAttempts: 1,
            busyAttempts: 1,
            pollInterval: .milliseconds(1)
        )
        modelManager.selectProvider(plugin.providerId)

        let recordingsDirectory = makeTemporaryDirectory()
        let audioURL = recordingsDirectory.appendingPathComponent("Restorable.wav")
        try Data("audio".utf8).write(to: audioURL)
        let viewModel = makeViewModel(
            defaults: defaults,
            modelManager: modelManager,
            recorderService: makeRecorderService(recordingsDirectory: recordingsDirectory),
            audioSamplesLoader: { _ in [0.25, -0.25] }
        )
        viewModel.loadRecordings()
        try await waitForRecordingsToLoad(viewModel, count: 1)

        return RestorableRecorderFixture(
            viewModel: viewModel,
            plugin: plugin,
            recording: try XCTUnwrap(viewModel.recordings.first),
            transcriptURL: audioURL.deletingPathExtension().appendingPathExtension("txt"),
            failureURL: failureSidecarURL(for: audioURL)
        )
    }

    private func setupEventBus() {
        let previousEventBus: EventBus? = EventBus.shared
        EventBus.shared = EventBus()
        addTeardownBlock {
            EventBus.shared = previousEventBus
        }
    }

    private func setupPluginManager(
        groqBehavior: AudioRecorderMockTranscriptionPlugin.TranscriptionBehavior = .success("mock transcription"),
        assemblyAIBehavior: AudioRecorderMockTranscriptionPlugin.TranscriptionBehavior = .success("mock transcription")
    ) {
        let previousPluginManager = PluginManager.shared
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
        }

        let appSupportDirectory = makeTemporaryDirectory()
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.groq",
                    name: "Groq",
                    version: "1.0.0",
                    principalClass: "AudioRecorderMockTranscriptionPlugin"
                ),
                instance: AudioRecorderMockTranscriptionPlugin(
                    providerId: "groq",
                    displayName: "Groq",
                    models: [
                        PluginModelInfo(id: "whisper-large-v3", displayName: "Whisper Large V3"),
                        PluginModelInfo(id: "whisper-small", displayName: "Whisper Small")
                    ],
                    selectedModelId: "whisper-large-v3",
                    behavior: groqBehavior
                ),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            ),
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.assemblyai",
                    name: "AssemblyAI",
                    version: "1.0.0",
                    principalClass: "AudioRecorderMockTranscriptionPlugin"
                ),
                instance: AudioRecorderMockTranscriptionPlugin(
                    providerId: "assemblyai",
                    displayName: "AssemblyAI",
                    models: [
                        PluginModelInfo(id: "universal-3-5-pro", displayName: "Universal-3.5 Pro"),
                        PluginModelInfo(id: "universal-2", displayName: "Universal-2")
                    ],
                    selectedModelId: "universal-2",
                    behavior: assemblyAIBehavior
                ),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        PluginManager.shared = pluginManager
    }

    /// The plugin as the only engine, declared local like Parakeet.
    private func setupLocalPluginManager(_ plugin: AudioRecorderMockTranscriptionPlugin) {
        let previousPluginManager = PluginManager.shared
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
        }

        let appSupportDirectory = makeTemporaryDirectory()
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.local-engine",
                    name: "Local Engine",
                    version: "1.0.0",
                    principalClass: "AudioRecorderMockTranscriptionPlugin",
                    locality: "local"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            ),
        ]
        PluginManager.shared = pluginManager
    }

    private func setupDeepgramPluginManager(globalModel: String) -> DeepgramPlugin {
        let previousPluginManager = PluginManager.shared
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
        }

        let deepgram = DeepgramPlugin()
        deepgram.selectModel(globalModel)
        let appSupportDirectory = makeTemporaryDirectory()
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: DeepgramPlugin.pluginId,
                    name: DeepgramPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "DeepgramPlugin"
                ),
                instance: deepgram,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        PluginManager.shared = pluginManager
        return deepgram
    }

    private func setupRestorablePluginManager(
        restoreBehavior: AudioRecorderRestorableTranscriptionPlugin.RestoreBehavior
    ) -> AudioRecorderRestorableTranscriptionPlugin {
        let previousPluginManager = PluginManager.shared
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
        }

        let appSupportDirectory = makeTemporaryDirectory()
        let plugin = AudioRecorderRestorableTranscriptionPlugin(restoreBehavior: restoreBehavior)
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: AudioRecorderRestorableTranscriptionPlugin.pluginId,
                    name: AudioRecorderRestorableTranscriptionPlugin.pluginName,
                    version: "1.0.0",
                    principalClass: "AudioRecorderRestorableTranscriptionPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        PluginManager.shared = pluginManager
        return plugin
    }

    private func setupWhisperPluginManager(
        behavior: AudioRecorderMockTranscriptionPlugin.TranscriptionBehavior
    ) -> AudioRecorderMockTranscriptionPlugin {
        let previousPluginManager = PluginManager.shared
        addTeardownBlock {
            PluginManager.shared = previousPluginManager
        }

        let appSupportDirectory = makeTemporaryDirectory()
        let plugin = AudioRecorderMockTranscriptionPlugin(
            providerId: "whisper",
            displayName: "WhisperKit",
            models: [
                PluginModelInfo(
                    id: "openai_whisper-large-v3",
                    displayName: "Whisper Large V3"
                )
            ],
            selectedModelId: "openai_whisper-large-v3",
            behavior: behavior
        )
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.whisperkit",
                    name: "WhisperKit",
                    version: "1.0.0",
                    principalClass: "AudioRecorderMockTranscriptionPlugin"
                ),
                instance: plugin,
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]
        PluginManager.shared = pluginManager
        return plugin
    }

    private func preserveStandardDefaults(additionalKeys: [String] = []) throws {
        let keys = Array(Set([
            UserDefaultsKeys.selectedEngine,
            UserDefaultsKeys.selectedModelId,
            UserDefaultsKeys.selectedInputDeviceUID,
            UserDefaultsKeys.inputDevicePriorityList
        ] + additionalKeys))
        let originals = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        addTeardownBlock {
            for key in keys {
                if let value = originals[key] {
                    UserDefaults.standard.set(value, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        }
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeDefaults() throws -> UserDefaults {
        let name = "AudioRecorderViewModelTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: name)
        }
        return defaults
    }

    private func makeTemporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecorderViewModelTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }
}

private final class AudioRecorderRestorableTranscriptionPlugin: NSObject, TranscriptionEnginePlugin, PluginSettingsActivityReporting, @unchecked Sendable {
    enum RestoreBehavior: Sendable {
        case succeeds
        case fails(String)
    }

    private struct State {
        var isConfigured = false
        var currentSettingsActivity: PluginSettingsActivity?
        var restoreCount = 0
    }

    static let pluginId = "com.typewhisper.mock.audio-recorder-restorable"
    static let pluginName = "Audio Recorder Restorable Mock"
    static let modelId = "restorable-model"
    static let loadedModelDefaultsKey = "plugin.\(pluginId).loadedModel"

    let providerId = "recorder-restorable"
    let providerDisplayName = "Recorder Restorable"
    let transcriptionModels = [PluginModelInfo(id: modelId, displayName: "Restorable Model")]
    var selectedModelId: String? { Self.modelId }
    var supportsTranslation = false
    var isConfigured: Bool { stateLock.withLock { state.isConfigured } }
    var currentSettingsActivity: PluginSettingsActivity? {
        stateLock.withLock { state.currentSettingsActivity }
    }
    var restoreCount: Int { stateLock.withLock { state.restoreCount } }

    private let restoreBehavior: RestoreBehavior
    private let stateLock = NSLock()
    private var state = State()

    required override init() {
        self.restoreBehavior = .succeeds
        super.init()
    }

    init(restoreBehavior: RestoreBehavior) {
        self.restoreBehavior = restoreBehavior
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    @objc func triggerRestoreModel() {
        stateLock.withLock {
            state.restoreCount += 1
            switch restoreBehavior {
            case .succeeds:
                state.isConfigured = true
                state.currentSettingsActivity = nil
            case .fails(let message):
                state.isConfigured = false
                state.currentSettingsActivity = PluginSettingsActivity(message: message, isError: true)
            }
        }
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        guard isConfigured else { throw PluginTranscriptionError.notConfigured }
        return PluginTranscriptionResult(text: "restored transcription", detectedLanguage: language)
    }
}

/// Its live session drops on every append, and batch transcription fails too.
private final class AudioRecorderDroppingLivePlugin: NSObject, LiveTranscriptionCapablePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.dropping-live"
    static let pluginName = "Dropping Live"

    var providerId: String { "dropping-live" }
    var providerDisplayName: String { "Dropping Live" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] { [PluginModelInfo(id: "live", displayName: "Live")] }
    var selectedModelId: String? { "live" }
    var supportsTranslation: Bool { false }
    private let counts = OSAllocatedUnfairLock(initialState: (sessions: 0, batch: 0))

    var liveSessionCreateCount: Int { counts.withLock { $0.sessions } }
    var batchTranscriptionCount: Int { counts.withLock { $0.batch } }

    required override init() {}

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        counts.withLock { $0.batch += 1 }
        throw PluginTranscriptionError.networkError("The Internet connection appears to be offline.")
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        counts.withLock { $0.sessions += 1 }
        return DroppingSession()
    }

    private actor DroppingSession: LiveTranscriptionSession {
        func appendAudio(samples: [Float]) async throws {
            throw PluginTranscriptionError.networkError("Socket is not connected")
        }

        func finish() async throws -> PluginTranscriptionResult {
            PluginTranscriptionResult(text: "", detectedLanguage: nil)
        }

        func cancel() async {}
    }
}

/// A live session that stays connected but reports text only for its first audio, and
/// finishes with that text.
private final class AudioRecorderStallingLivePlugin: NSObject, LiveTranscriptionCapablePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.stalling-live"
    static let pluginName = "Stalling Live"

    var providerId: String { "stalling-live" }
    var providerDisplayName: String { "Stalling Live" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] { [PluginModelInfo(id: "live", displayName: "Live")] }
    var selectedModelId: String? { "live" }
    var supportsTranslation: Bool { false }
    private let state = OSAllocatedUnfairLock(initialState: (sessions: 0, batchSamples: [Float]()))

    var liveSessionCreateCount: Int { state.withLock { $0.sessions } }
    var batchTranscriptionSamples: [Float] { state.withLock { $0.batchSamples } }

    required override init() {}

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        state.withLock { $0.batchSamples = audio.samples }
        return PluginTranscriptionResult(text: "complete transcript", detectedLanguage: language)
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        state.withLock { $0.sessions += 1 }
        return StallingSession(onProgress: onProgress)
    }

    private actor StallingSession: LiveTranscriptionSession {
        private let onProgress: @Sendable (String) -> Bool
        private var reportedText = false

        init(onProgress: @Sendable @escaping (String) -> Bool) {
            self.onProgress = onProgress
        }

        func appendAudio(samples: [Float]) async throws {
            guard !reportedText else { return }
            reportedText = true
            _ = onProgress("words before the stall")
        }

        func finish() async throws -> PluginTranscriptionResult {
            PluginTranscriptionResult(text: "words before the stall", detectedLanguage: "en")
        }

        func cancel() async {}
    }
}

/// A live session that answers all audio and finishes with more text than its preview.
private final class AudioRecorderAnsweringLivePlugin: NSObject, LiveTranscriptionCapablePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.answering-live"
    static let pluginName = "Answering Live"

    var providerId: String { "answering-live" }
    var providerDisplayName: String { "Answering Live" }
    var isConfigured: Bool { true }
    var transcriptionModels: [PluginModelInfo] { [PluginModelInfo(id: "live", displayName: "Live")] }
    var selectedModelId: String? { "live" }
    var supportsTranslation: Bool { false }
    private let counts = OSAllocatedUnfairLock(initialState: (sessions: 0, batch: 0))

    var liveSessionCreateCount: Int { counts.withLock { $0.sessions } }
    var batchTranscriptionCount: Int { counts.withLock { $0.batch } }

    required override init() {}

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        counts.withLock { $0.batch += 1 }
        return PluginTranscriptionResult(text: "batch transcript", detectedLanguage: language)
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        counts.withLock { $0.sessions += 1 }
        return AnsweringSession(onProgress: onProgress)
    }

    private actor AnsweringSession: LiveTranscriptionSession {
        private let onProgress: @Sendable (String) -> Bool

        init(onProgress: @Sendable @escaping (String) -> Bool) {
            self.onProgress = onProgress
        }

        func appendAudio(samples: [Float]) async throws {
            _ = onProgress("live meeting")
        }

        func finish() async throws -> PluginTranscriptionResult {
            PluginTranscriptionResult(text: "live meeting notes", detectedLanguage: "en")
        }

        func cancel() async {}
    }
}

private final class AudioRecorderMockTranscriptionPlugin: NSObject, SourceProgressTranscriptionEnginePlugin, @unchecked Sendable {
    struct Request: Sendable {
        let language: String?
        let translate: Bool
        let prompt: String?
        let audioSampleCount: Int
        let firstAudioSample: Float?
        let usedFileTranscriptionPipeline: Bool
    }

    enum TranscriptionBehavior {
        case success(String)
        case empty
        case failure(String)
        case cancellation
        case conditionedShortFallbackComplete(shortText: String, completeText: String)
        case conditionedShortFallbackFailure
        case timed(text: String, segments: [PluginTranscriptionSegment], words: [PluginWordTiming])
    }

    static let pluginId = "com.typewhisper.mock.audio-recorder"
    static let pluginName = "Audio Recorder Mock"

    let providerId: String
    let providerDisplayName: String
    let transcriptionModels: [PluginModelInfo]
    var selectedModelId: String?
    var isConfigured = true
    var supportsTranslation = true
    private let behavior: TranscriptionBehavior
    private(set) var lastRequest: Request?
    private(set) var requests: [Request] = []
    private(set) var selectedModelOverrides: [String] = []

    required override init() {
        self.providerId = "mock"
        self.providerDisplayName = "Mock"
        self.transcriptionModels = []
        self.selectedModelId = nil
        self.behavior = .success("mock transcription")
        super.init()
    }

    init(
        providerId: String,
        displayName: String,
        models: [PluginModelInfo],
        selectedModelId: String?,
        behavior: TranscriptionBehavior = .success("mock transcription")
    ) {
        self.providerId = providerId
        self.providerDisplayName = displayName
        self.transcriptionModels = models
        self.selectedModelId = selectedModelId
        self.behavior = behavior
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}

    func selectModel(_ modelId: String) {
        selectedModelOverrides.append(modelId)
        selectedModelId = modelId
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try performTranscription(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            usedFileTranscriptionPipeline: false
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let result = try performTranscription(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            usedFileTranscriptionPipeline: true
        )
        _ = onProgress(result.text)
        let processedDuration = result.segments
            .map(\.end)
            .filter(\.isFinite)
            .max() ?? audio.duration
        _ = onSourceProgress(PluginTranscriptionSourceProgress(
            processedDuration: processedDuration,
            totalDuration: audio.duration
        ))
        return result
    }

    private func performTranscription(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        usedFileTranscriptionPipeline: Bool
    ) throws -> PluginTranscriptionResult {
        let request = Request(
            language: language,
            translate: translate,
            prompt: prompt,
            audioSampleCount: audio.samples.count,
            firstAudioSample: audio.samples.first,
            usedFileTranscriptionPipeline: usedFileTranscriptionPipeline
        )
        lastRequest = request
        requests.append(request)
        if case .timed(_, _, let words) = behavior {
            PluginWordTimings.report(words)
        }
        return switch behavior {
        case .success(let text):
            PluginTranscriptionResult(text: text)
        case .empty:
            PluginTranscriptionResult(text: "")
        case .failure(let message):
            throw PluginTranscriptionError.apiError(message)
        case .cancellation:
            throw CancellationError()
        case .timed(let text, let segments, _):
            PluginTranscriptionResult(text: text, segments: segments)
        case .conditionedShortFallbackFailure:
            if prompt?.isEmpty == false {
                PluginTranscriptionResult(
                    text: "incomplete initial transcript",
                    segments: [PluginTranscriptionSegment(text: "incomplete initial transcript", start: 0, end: audio.duration * 0.2)]
                )
            } else {
                throw PluginTranscriptionError.apiError("WhisperKit could not transcribe audio segment 2 of 3")
            }
        case .conditionedShortFallbackComplete(let shortText, let completeText):
            if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                PluginTranscriptionResult(
                    text: shortText,
                    segments: [
                        PluginTranscriptionSegment(
                            text: shortText,
                            start: 0,
                            end: audio.duration * 0.2
                        )
                    ]
                )
            } else {
                PluginTranscriptionResult(
                    text: completeText,
                    segments: [
                        PluginTranscriptionSegment(
                            text: completeText,
                            start: 0,
                            end: audio.duration
                        )
                    ]
                )
            }
        }
    }
}

private final class RecorderOverrideMarkerTranscriptionPlugin: NSObject, TranscriptionModelCatalogProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.recorder-override-marker"
    static let pluginName = "Recorder Override Marker"

    private let models = [
        PluginModelInfo(id: "whisper-large-v3", displayName: "Whisper Large V3"),
        PluginModelInfo(id: "whisper-small", displayName: "Whisper Small")
    ]
    private var selectedModelReadCount = 0
    private var currentModelId = "whisper-large-v3"
    private(set) var selectedModelOverrides: [String] = []

    var providerId: String { "recorder-override-marker" }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { true }
    var selectedModelId: String? {
        selectedModelReadCount += 1
        if selectedModelReadCount == 1 {
            currentModelId = "whisper-small"
            return "whisper-large-v3"
        }
        return currentModelId
    }
    var availableModels: [PluginModelInfo] { models }
    var transcriptionModels: [PluginModelInfo] { models }
    var supportsTranslation: Bool { true }

    func activate(host: HostServices) {}
    func deactivate() {}

    func selectModel(_ modelId: String) {
        selectedModelOverrides.append(modelId)
        currentModelId = modelId
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        let mode = selectedModelOverrides.isEmpty ? "unforced" : "forced"
        return PluginTranscriptionResult(text: "\(mode) \(currentModelId)")
    }
}

private struct FixedSpeechRegionDetector: SpeechRegionDetecting {
    let regions: [ClosedRange<TimeInterval>]

    func speechRegions(in samples: [Float]) async throws -> [ClosedRange<TimeInterval>] {
        regions
    }
}

private struct FailingSpeechRegionDetector: SpeechRegionDetecting {
    func speechRegions(in samples: [Float]) async throws -> [ClosedRange<TimeInterval>] {
        throw SpeechDetectionError.unsupportedFormat
    }
}

/// Holds each Recorder transcription until the test finishes it, so a test decides
/// when and how each queued transcript ends.
private actor RecorderTranscriptionGate {
    enum Outcome: Sendable {
        case text(String)
        case failure(String)
        case cancelled
    }

    private var waiting: [(id: UUID, continuation: CheckedContinuation<Outcome, Never>)] = []
    /// The first audio sample of each transcription, in the order they started.
    private(set) var startedMarkers: [Float] = []
    private(set) var cancelledCount = 0

    var waitingCount: Int { waiting.count }

    /// A cancelled transcription stops waiting, as an engine stops a cancelled request.
    func transcribe(marker: Float) async -> Outcome {
        startedMarkers.append(marker)
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    cancelledCount += 1
                    continuation.resume(returning: .cancelled)
                } else {
                    waiting.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        cancelledCount += 1
        waiting.remove(at: index).continuation.resume(returning: .cancelled)
    }

    func finishNext(_ outcome: Outcome) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().continuation.resume(returning: outcome)
    }

    func finishAll(_ outcome: Outcome) {
        let all = waiting
        waiting.removeAll()
        all.forEach { $0.continuation.resume(returning: outcome) }
    }
}

private final class RecorderGatedTranscriptionPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
    static let pluginId = "com.typewhisper.mock.recorder-gated"
    static let pluginName = "Recorder Gated Mock"

    let providerId: String
    var providerDisplayName: String { providerId }
    let transcriptionModels = [
        PluginModelInfo(id: "gated-model", displayName: "Gated Model"),
        PluginModelInfo(id: "meeting-model", displayName: "Meeting Model"),
    ]
    var selectedModelId: String? = "gated-model"
    private(set) var selections: [String] = []
    var isConfigured: Bool { true }
    var supportsTranslation: Bool { true }
    private let gate: RecorderTranscriptionGate?

    required override init() {
        providerId = "gated"
        gate = nil
        super.init()
    }

    init(providerId: String, gate: RecorderTranscriptionGate) {
        self.providerId = providerId
        self.gate = gate
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}

    func selectModel(_ modelId: String) {
        selectedModelId = modelId
        selections.append(modelId)
    }

    /// The meeting model had another ID before, like a model a plugin renamed.
    @objc(currentModelIdForModelId:)
    func resolvedModelId(forModelId modelId: String) -> String? {
        modelId == "old-meeting-model" ? "meeting-model" : nil
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        guard let gate else { return PluginTranscriptionResult(text: "") }
        switch await gate.transcribe(marker: audio.samples.first ?? 0) {
        case .text(let text):
            return PluginTranscriptionResult(text: text)
        case .failure(let message):
            throw PluginTranscriptionError.apiError(message)
        case .cancelled:
            throw CancellationError()
        }
    }
}

/// VoiceOver announcements, far enough apart that none counts as a repeat.
@MainActor
private final class RecorderAnnouncementLog {
    let service = AccessibilityAnnouncementService()
    private(set) var messages: [String] = []
    private var clock = ContinuousClock.now

    init() {
        service.isVoiceOverEnabled = { true }
        service.now = { [unowned self] in
            self.clock = self.clock.advanced(by: .seconds(5))
            return self.clock
        }
        service.post = { [unowned self] message, _ in
            self.messages.append(message)
        }
    }
}

/// The meeting picker of a recording row, in a window off screen, driven through
/// its accessibility elements as VoiceOver would.
@MainActor
final class RecordingMeetingPickerTests: XCTestCase {
    private let review = makeCalendarMeetingTranscriptMetadata(eventIdentifier: "review", title: "Design review")
    private let standup = makeCalendarMeetingTranscriptMetadata(
        eventIdentifier: "standup",
        title: "Standup",
        startDate: Date(timeIntervalSince1970: 2_000_003_600),
        endDate: Date(timeIntervalSince1970: 2_000_004_500)
    )
    private var chosen: [CalendarMeetingTranscriptMetadata?] = []
    private var closes = 0
    private var window: NSWindow?

    override func tearDown() async throws {
        window?.orderOut(nil)
        window = nil
        try await super.tearDown()
    }

    /// Choosing an event used to call `dismiss`, which does not close a popover on
    /// macOS, and the checkmark stayed on the old meeting.
    func testChoosingAnEventClosesThePickerAndChecksTheEvent() async throws {
        let root = try await showPicker(current: review)
        XCTAssertTrue(try isSelected("Design review", in: root))
        XCTAssertFalse(try isSelected("Standup", in: root))

        try press("Standup", in: root)

        XCTAssertEqual(chosen, [standup])
        XCTAssertEqual(closes, 1)
        try await waitUntil("the chosen event is checked") { (try? self.isSelected("Standup", in: root)) == true }
        XCTAssertFalse(try isSelected("Design review", in: root))
    }

    func testRemovingTheMeetingClosesThePickerAndHidesRemove() async throws {
        let root = try await showPicker(current: review)

        try press(recordingMeetingRemoveTitle, in: root)

        XCTAssertEqual(chosen, [nil])
        XCTAssertEqual(closes, 1)
        try await waitUntil("Remove Meeting disappears") { self.button(recordingMeetingRemoveTitle, in: root) == nil }
        XCTAssertFalse(try isSelected("Design review", in: root))
    }

    /// A change that could not be saved still closes the picker, and the old meeting stays checked.
    func testAFailedChoiceKeepsTheOldMeetingChecked() async throws {
        let root = try await showPicker(current: review, saves: false)

        try press("Standup", in: root)

        XCTAssertEqual(chosen, [standup])
        XCTAssertEqual(closes, 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try isSelected("Design review", in: root))
        XCTAssertFalse(try isSelected("Standup", in: root))
    }

    /// Saving used to crash: the fields still read the entered meeting while they
    /// disappeared, after it had been cleared.
    func testAMeetingEnteredByHandIsSavedAndChecked() async throws {
        let root = try await showPicker(current: nil)
        try press(recordingMeetingManualEntryTitle(isEdit: false), in: root)
        try await waitUntil("the fields appear") { self.textFields(in: root).count == 2 }
        XCTAssertFalse(try isEnabled(String(localized: "Save"), in: root), "A meeting needs a title")

        try type("Roadmap", into: textFields(in: root)[0])
        try type("Anna Berg, ben@example.com", into: textFields(in: root)[1])
        try await waitUntil("the meeting can be saved") { (try? self.isEnabled(String(localized: "Save"), in: root)) == true }
        try press(String(localized: "Save"), in: root)

        let meeting = try XCTUnwrap(chosen.first ?? nil)
        XCTAssertEqual(chosen.count, 1)
        XCTAssertTrue(meeting.isManual)
        XCTAssertEqual(meeting.title, "Roadmap")
        XCTAssertEqual(meeting.attendees.map { $0.name ?? $0.emailAddress }, ["Anna Berg", "ben@example.com"])
        XCTAssertEqual(meeting.startDate, review.startDate)
        XCTAssertEqual(closes, 1)
        try await waitUntil("the meeting is checked") { (try? self.isSelected("Roadmap", in: root)) == true }
    }

    /// The fields used to disappear with the picker, so the meeting had to be typed again.
    func testAMeetingThatCannotBeSavedStaysInTheFields() async throws {
        let manual = makeCalendarMeetingTranscriptMetadata(eventIdentifier: "manual:1", title: "Roadmap")
        let root = try await showPicker(current: manual, saves: false)
        try press(recordingMeetingManualEntryTitle(isEdit: true), in: root)
        try await waitUntil("the fields appear") { self.textFields(in: root).count == 2 }

        try type("Roadmap 2027", into: textFields(in: root)[0])
        // The form takes the typed text over with its next update.
        try await Task.sleep(for: .milliseconds(100))
        try press(String(localized: "Save"), in: root)

        XCTAssertEqual(chosen.map { $0?.title }, ["Roadmap 2027"])
        XCTAssertEqual(chosen.map { $0?.eventIdentifier }, ["manual:1"])
        XCTAssertEqual(closes, 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(textFields(in: root).first?.stringValue, "Roadmap 2027")

        try press(String(localized: "Cancel"), in: root)
        try await waitUntil("the fields disappear") { self.textFields(in: root).isEmpty }
        XCTAssertTrue(try isSelected("Roadmap", in: root))
        XCTAssertEqual(closes, 0)
    }

    /// Audio that is only in iCloud Drive can have no known length. A new meeting would
    /// end when it starts, and an edit used to replace the meeting's end with its start.
    func testAnUnknownLengthAllowsOnlyEditsThatKeepTheMeetingsTime() async throws {
        let unlinked = try await showPicker(current: nil, isLengthKnown: false)
        XCTAssertNil(button(recordingMeetingManualEntryTitle(isEdit: false), in: unlinked))
        try press("Standup", in: unlinked)
        XCTAssertEqual(chosen, [standup])
        window?.orderOut(nil)
        chosen = []

        let manual = makeCalendarMeetingTranscriptMetadata(eventIdentifier: "manual:1", title: "Roadmap")
        XCTAssertGreaterThan(manual.endDate, manual.startDate)
        let root = try await showPicker(current: manual, isLengthKnown: false)
        try press(recordingMeetingManualEntryTitle(isEdit: true), in: root)
        try await waitUntil("the fields appear") { self.textFields(in: root).count == 2 }
        try type("Roadmap 2027", into: textFields(in: root)[0])
        // The form takes the typed text over with its next update.
        try await Task.sleep(for: .milliseconds(100))
        try press(String(localized: "Save"), in: root)

        let edited = try XCTUnwrap(chosen.first ?? nil)
        XCTAssertEqual(edited.title, "Roadmap 2027")
        XCTAssertEqual(edited.startDate, manual.startDate)
        XCTAssertEqual(edited.endDate, manual.endDate)
    }

    private func showPicker(
        current: CalendarMeetingTranscriptMetadata?,
        isLengthKnown: Bool = true,
        saves: Bool = true
    ) async throws -> NSView {
        let events = [review, standup]
        let picker = RecordingMeetingPicker(
            current: current,
            recording: DateInterval(start: review.startDate, duration: isLengthKnown ? 1_800 : 0),
            isLengthKnown: isLengthKnown,
            load: { .events(events) },
            requestAccess: {},
            openCalendarSettings: {},
            choose: { [unowned self] in
                chosen.append($0)
                return saves
            },
            close: { [unowned self] in closes += 1 }
        )
        let host = NSHostingView(rootView: picker)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 320, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.orderFront(nil)
        self.window = window
        startAccessibilityTree()
        try await waitUntil("the events are listed") { self.button("Standup", in: host) != nil }
        return host
    }

    /// SwiftUI fills in a hosting view's accessibility children only once an
    /// accessibility client has asked the process for them. Without one, as on a CI
    /// runner, the view stays a single group without children. Asking our own
    /// process needs no accessibility permission.
    private func startAccessibilityTree() {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
    }

    private func press(_ label: String, in root: NSView) throws {
        let element = try XCTUnwrap(button(label, in: root), "No button labeled \(label)")
        XCTAssertEqual(element.accessibilityPerformPress?(), true)
    }

    private func isSelected(_ label: String, in root: NSView) throws -> Bool {
        let element = try XCTUnwrap(button(label, in: root), "No button labeled \(label)")
        return element.isAccessibilitySelected?() == true
    }

    private func isEnabled(_ label: String, in root: NSView) throws -> Bool {
        let element = try XCTUnwrap(button(label, in: root), "No button labeled \(label)")
        return element.isAccessibilityEnabled?() == true
    }

    /// The editable fields from top to bottom.
    private func textFields(in root: NSView) -> [NSTextField] {
        var fields: [NSTextField] = []
        func collect(_ view: NSView) {
            if let field = view as? NSTextField, field.isEditable { fields.append(field) }
            view.subviews.forEach(collect)
        }
        collect(root)
        return fields.sorted {
            $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
        }
    }

    /// Replaces a field's text and reports the change as typing does, but without
    /// focusing the field: saving removes the fields, and doing that to a focused one
    /// logs a priority inversion warning, which fails the warning check in CI.
    private func type(_ text: String, into field: NSTextField) throws {
        let delegate = try XCTUnwrap(field.delegate)
        field.stringValue = text
        delegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    /// The first button whose label starts with `label`. SwiftUI's accessibility
    /// nodes answer the NSAccessibility methods without declaring the protocol.
    private func button(_ label: String, in node: Any) -> AnyObject? {
        let element = node as AnyObject
        if element.accessibilityRole?() == .button,
           element.accessibilityLabel?()?.hasPrefix(label) == true {
            return element
        }
        for child in (element.accessibilityChildren?() ?? nil) ?? [] {
            if let match = button(label, in: child) { return match }
        }
        return nil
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
    }
}
