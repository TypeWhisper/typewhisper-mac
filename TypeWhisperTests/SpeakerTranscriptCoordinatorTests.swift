import AVFoundation
import Combine
import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

final class SpeakerTranscriptBuilderMacTests: XCTestCase {
    func testTimedTextKeepsSegmentTimesAndSkipsEmptyOrInvalidSegments() {
        let entries = SpeakerTranscriptBuilder.timedText(from: [
            TranscriptionSegment(text: " Hello there. ", start: 0, end: 1.5),
            TranscriptionSegment(text: "  ", start: 1.5, end: 2),
            TranscriptionSegment(text: "Broken", start: 3, end: 2),
            TranscriptionSegment(text: "Hi.", start: 2, end: 2.5),
        ])

        XCTAssertEqual(entries.map(\.text), ["Hello there.", "Hi."])
        XCTAssertEqual(entries.map(\.start), [0, 2])
        XCTAssertEqual(entries.map(\.end), [1.5, 2.5])
    }

    func testProviderLabelsBecomeNumberedSpeakersAndLeaveTheText() throws {
        let transcript = try XCTUnwrap(SpeakerTranscriptBuilder.providerTranscript(
            from: [
                TranscriptionSegment(text: "Speaker B: Good morning.", start: 0, end: 1, speakerLabel: "Speaker B", speakerConfidence: 0.9),
                TranscriptionSegment(text: "Morning.", start: 1, end: 2, speakerLabel: "Speaker A"),
                TranscriptionSegment(text: "Let's start.", start: 2, end: 3, speakerLabel: "Speaker B", speakerConfidence: 1.4),
            ],
            engine: "assemblyai"
        ))

        XCTAssertEqual(transcript.source.kind, .provider)
        XCTAssertEqual(transcript.source.engine, "assemblyai")
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S2", "S1"])
        XCTAssertEqual(transcript.segments.map(\.text), ["Good morning.", "Morning.", "Let's start."])
        XCTAssertEqual(transcript.segments.map(\.speakerConfidence), [0.9, nil, 1])
        XCTAssertTrue(transcript.isValid)
    }

    func testStoredLanguageNamesAndLocalesBecomeLanguageCodes() {
        XCTAssertEqual(SpeakerTranscriptBuilder.languageCode(from: "de"), "de")
        XCTAssertEqual(SpeakerTranscriptBuilder.languageCode(from: "de-DE"), "de")
        XCTAssertEqual(SpeakerTranscriptBuilder.languageCode(from: "German"), "de")
        XCTAssertEqual(SpeakerTranscriptBuilder.languageCode(from: "english"), "en")
        XCTAssertNil(SpeakerTranscriptBuilder.languageCode(from: "not a language"))
        XCTAssertNil(SpeakerTranscriptBuilder.languageCode(from: nil))
    }

    func testSegmentsWithoutLabelsGiveNoProviderTranscript() {
        XCTAssertNil(SpeakerTranscriptBuilder.providerTranscript(
            from: [TranscriptionSegment(text: "Hello", start: 0, end: 1)],
            engine: "parakeet"
        ))
    }

    func testAudioIsWrittenAsReadableAAC() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let url = directory.appendingPathComponent("speaker.m4a")
        let samples = (0..<32_000).map { Float(sin(Double($0) * 0.05)) * 0.3 }

        try SpeakerAudioWriter.writeAAC(samples: samples, to: url)

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.settings[AVFormatIDKey] as? UInt32, kAudioFormatMPEG4AAC)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, 2, accuracy: 0.2)
    }
}

@MainActor
final class SpeakerTranscriptCoordinatorTests: XCTestCase {
    private var directory: URL!
    private var history: HistoryService!
    private var provider: FakeDiarizationProvider!
    private var hasPremium = true

    override func setUp() async throws {
        directory = try TestSupport.makeTemporaryDirectory()
        history = HistoryService(appSupportDirectory: directory)
        provider = FakeDiarizationProvider()
        hasPremium = true
    }

    override func tearDown() async throws {
        history = nil
        TestSupport.remove(directory)
    }

    private func makeCoordinator(provider: FakeDiarizationProvider? = nil) -> SpeakerTranscriptCoordinator {
        let provider = provider ?? self.provider
        return SpeakerTranscriptCoordinator(
            historyService: history,
            providerSource: { provider },
            premiumAccess: { [unowned self] in self.hasPremium }
        )
    }

    private func input(labels: Bool = false, words: [TranscriptionWord] = []) -> SpeakerRecordingInput {
        SpeakerRecordingInput(
            result: TranscriptionResult(
                text: "Good morning. Morning. Let's start.",
                detectedLanguage: "en",
                duration: 3,
                processingTime: 0.1,
                engineUsed: "test",
                segments: [
                    TranscriptionSegment(text: "Good morning.", start: 0, end: 1, speakerLabel: labels ? "A" : nil),
                    TranscriptionSegment(text: "Morning.", start: 1, end: 2, speakerLabel: labels ? "B" : nil),
                    TranscriptionSegment(text: "Let's start.", start: 2, end: 3, speakerLabel: labels ? "A" : nil),
                ],
                words: words
            ),
            samples: [Float](repeating: 0.1, count: 48_000),
            title: "Meeting",
            source: .recorder,
            modelUsed: nil
        )
    }

    private func waitUntilIdle(_ coordinator: SpeakerTranscriptCoordinator) async throws {
        for _ in 0..<400 where !coordinator.stages.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(coordinator.stages.isEmpty)
    }

    func testRecordingIsSavedWithAudioAndGetsSpeakersFromTheProvider() async throws {
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1),
            PluginSpeakerTurn(speakerLabel: "y", start: 1, end: 2),
            PluginSpeakerTurn(speakerLabel: "x", start: 2, end: 3),
        ]
        let coordinator = makeCoordinator()

        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(record.source, .recorder)
        XCTAssertEqual(record.appName, "Meeting")
        XCTAssertEqual(record.speakerTranscriptState, .ready)
        XCTAssertEqual(history.audioFileURL(for: record)?.pathExtension, "m4a")
        XCTAssertFalse(record.historySyncAudioEligible)
        let transcript = try XCTUnwrap(record.speakerTranscript)
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S2", "S1"])
        XCTAssertEqual(transcript.source, .init(kind: .local, engine: "fake-diarizer"))
        XCTAssertEqual(provider.requests.count, 1)
        XCTAssertNil(provider.requests.first?.speakerCount)
    }

    func testWithSpeakersMailboxListsOnlyRecordsWithSpeakerDetection() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        XCTAssertTrue(history.addRecord(
            rawText: "A dictation",
            finalText: "A dictation",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        ))

        var query = HistoryQuery()
        query.collection = .withSpeakers

        XCTAssertEqual(history.allRecords(query: query).map(\.id), [id])
        XCTAssertEqual(history.recordCount(query: query), 1)
        XCTAssertEqual(history.facets(currentDeviceID: nil).speakerCount, 1)
        XCTAssertEqual(history.totalRecords, 2)
    }

    func testNothingIsSavedOrDetectedWithoutPremium() async throws {
        hasPremium = false
        let coordinator = makeCoordinator()

        let addedID = await coordinator.addRecording(input())

        XCTAssertNil(addedID)
        XCTAssertEqual(history.totalRecords, 0)
        XCTAssertTrue(provider.requests.isEmpty)
    }

    /// Issue #1558: the Recorder hands every transcription of a recording to the
    /// intake, so a recording that has its speaker record keeps that one.
    func testARecorderRecordingKeepsItsSpeakerRecordWhenTranscribedAgain() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        var recording = input()
        recording.recorderRecordingID = UUID()

        let firstID = await coordinator.addRecording(recording)
        let id = try XCTUnwrap(firstID)
        try await waitUntilIdle(coordinator)
        let againID = await coordinator.addRecording(recording)

        XCTAssertEqual(againID, id)
        XCTAssertEqual(history.speakerRecords(limit: 10).map(\.id), [id])
        XCTAssertEqual(provider.requests.count, 1)

        // Another recording gets its own record.
        var other = input()
        other.recorderRecordingID = UUID()
        let otherID = await coordinator.addRecording(other)
        XCTAssertNotNil(otherID)
        XCTAssertNotEqual(otherID, id)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(history.speakerRecords(limit: 10).count, 2)
    }

    /// A recording saved without speakers gets its speaker record when it is
    /// transcribed again with detection, and the record without speakers goes.
    func testARecordWithoutSpeakersIsReplacedByTheSpeakerRecord() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        var recording = input()
        let recordingID = UUID()
        recording.recorderRecordingID = recordingID
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let plainID = try XCTUnwrap(history.saveRecorderTranscript(RecorderTranscript(
            recordingID: recordingID,
            text: "Good morning.",
            title: "Standup",
            recordedAt: recordedAt,
            durationSeconds: 3
        )))

        let addedID = await coordinator.addRecording(recording)
        let speakerID = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        XCTAssertNotEqual(speakerID, plainID)
        XCTAssertNil(history.record(withID: plainID))
        let record = try XCTUnwrap(history.record(forRecorderRecordingID: recordingID))
        XCTAssertEqual(record.id, speakerID)
        XCTAssertEqual(record.timestamp, recordedAt)
        XCTAssertNotNil(record.speakerTranscriptState)
    }

    func testEngineLabelsAreUsedWithoutRunningTheProvider() async throws {
        let coordinator = makeCoordinator()

        let addedID = await coordinator.addRecording(input(labels: true))
        let id = try XCTUnwrap(addedID)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(record.speakerTranscriptState, .ready)
        XCTAssertEqual(record.speakerTranscript?.source.kind, .provider)
        XCTAssertEqual(record.speakerTranscript?.segments.map(\.speakerID), ["S1", "S2", "S1"])
        XCTAssertTrue(provider.requests.isEmpty)
    }

    func testFailedDetectionMarksTheRecordFailedAndCanBeRetried() async throws {
        provider.error = PluginDiarizationError.processingFailed("boom")
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(history.record(withID: id)?.speakerTranscriptState, .failed)

        provider.error = nil
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        XCTAssertNil(coordinator.start(recordID: id, speakerCount: 2))
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(record.speakerTranscriptState, .ready)
        XCTAssertEqual(record.speakerTranscript?.requestedSpeakerCount, 2)
        XCTAssertEqual(provider.requests.last?.speakerCount, 2)
    }

    /// The files beside a Recorder recording wait while speakers are detected, so a
    /// text edited meanwhile reaches them once a run ends without speakers.
    func testDetectionThatEndsWithoutSpeakersAnnouncesTheRecordAgain() async throws {
        provider.error = PluginDiarizationError.processingFailed("boom")
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(history.record(withID: id)?.speakerTranscriptState, .failed)

        var announced: [UUID] = []
        let subscription = history.changes.sink { change in
            if case .upserted(let ids) = change { announced += ids }
        }
        defer { subscription.cancel() }
        XCTAssertNil(coordinator.start(recordID: id))
        XCTAssertEqual(history.record(withID: id)?.speakerTranscriptState, .pending)
        try await waitUntilIdle(coordinator)

        XCTAssertEqual(history.record(withID: id)?.speakerTranscriptState, .failed)
        XCTAssertEqual(announced, [id])
    }

    func testRerunWithoutPremiumKeepsTheExistingTranscript() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        let revision = try XCTUnwrap(history.record(withID: id)?.speakerTranscript?.revision)

        hasPremium = false
        XCTAssertEqual(coordinator.start(recordID: id), .premiumRequired)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(record.speakerTranscriptState, .ready)
        XCTAssertEqual(record.speakerTranscript?.revision, revision)
        XCTAssertEqual(provider.requests.count, 1)
    }

    func testMissingModelsAreDownloadedBeforeDetection() async throws {
        provider.modelsInstalled = false
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()

        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        XCTAssertEqual(provider.prepareCalls, 1)
        XCTAssertEqual(history.record(withID: id)?.speakerTranscriptState, .ready)
    }

    func testNamesBelongToOneDetectionRunAndAreFoundBySearch() async throws {
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1),
            PluginSpeakerTurn(speakerLabel: "y", start: 1, end: 3),
        ]
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        history.setSpeakerName("  Anna ", for: "S1", inRecordID: id)
        XCTAssertEqual(history.record(withID: id)?.speakerNames?.displayName(for: "S1"), "Anna")
        XCTAssertEqual(history.speakerNameHistory(), ["Anna"])
        XCTAssertEqual(history.searchRecords(query: "anna").map(\.id), [id])

        // Detecting again keeps the name with the voice that is found again.
        let firstRevision = history.record(withID: id)?.speakerTranscript?.revision
        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)
        XCTAssertNotEqual(history.record(withID: id)?.speakerTranscript?.revision, firstRevision)
        XCTAssertEqual(history.record(withID: id)?.speakerNames?.displayName(for: "S1"), "Anna")

        // A run that finds one voice for everything drops the name: most of
        // that speaker's time was not Anna's.
        provider.turns = [PluginSpeakerTurn(speakerLabel: "z", start: 0, end: 3)]
        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(history.record(withID: id)?.speakerTranscript?.speakerIDs, ["S1"])
        XCTAssertNil(history.record(withID: id)?.speakerNames)
        XCTAssertTrue(history.searchRecords(query: "anna").isEmpty)
    }

    func testCancellingARecordingThatWaitsTakesItOffTheQueueRightAway() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        provider.delay = .milliseconds(500)
        let coordinator = makeCoordinator()
        let firstID = await coordinator.addRecording(input())
        let secondID = await coordinator.addRecording(input())
        let first = try XCTUnwrap(firstID)
        let second = try XCTUnwrap(secondID)
        XCTAssertEqual(coordinator.stages[second], .waiting)

        coordinator.cancel(recordID: second)

        XCTAssertNil(coordinator.stages[second])
        XCTAssertEqual(coordinator.outcomes[second], .cancelled)
        XCTAssertEqual(history.record(withID: second)?.speakerTranscriptState, .failed)
        XCTAssertNotNil(coordinator.stages[first])
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(history.record(withID: first)?.speakerTranscriptState, .ready)
        XCTAssertEqual(coordinator.outcomes[first], .succeeded)
        XCTAssertEqual(provider.requests.count, 1)
    }

    /// A failed "Detect again" keeps the earlier transcript; the outcome still reports
    /// the failure, so VoiceOver does not hear "Speakers detected".
    func testFailedRerunReportsFailureWhileKeepingTheEarlierTranscript() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(coordinator.outcomes[id], .succeeded)
        let revision = try XCTUnwrap(history.record(withID: id)?.speakerTranscript?.revision)

        provider.error = PluginDiarizationError.processingFailed("boom")
        XCTAssertNil(coordinator.start(recordID: id))
        XCTAssertNil(coordinator.outcomes[id], "A queued run has no outcome yet")
        try await waitUntilIdle(coordinator)

        XCTAssertEqual(coordinator.outcomes[id], .failed)
        XCTAssertEqual(history.record(withID: id)?.speakerTranscriptState, .ready)
        XCTAssertEqual(history.record(withID: id)?.speakerTranscript?.revision, revision)
        XCTAssertEqual(
            HistoryRecordDetailView.speakerDetectionAnnouncement(for: .failed),
            String(localized: "speakers.status.failed")
        )
    }

    func testSpeakerRecordCapturedBeforeClearHistoryIsNotAdded() throws {
        let id = UUID()
        let audioURL = history.speakerAudioFileURL(forRecordID: id)
        try SpeakerAudioWriter.writeAAC(samples: [Float](repeating: 0, count: 16_000), to: audioURL)
        let generation = history.clearGeneration
        history.clearAll()

        XCTAssertFalse(history.addSpeakerRecord(
            id: id,
            text: "Hello",
            title: nil,
            source: .importedFile,
            durationSeconds: 1,
            language: nil,
            engineUsed: "test",
            timedText: [TimedTextEntry(text: "Hello", start: 0, end: 1, utf16Location: 0, utf16Length: 5)],
            granularity: .segment,
            capturedInClearGeneration: generation
        ))
        XCTAssertNil(history.record(withID: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testDetectionInterruptedByAQuitBecomesFailed() async throws {
        let id = UUID()
        try SpeakerAudioWriter.writeAAC(
            samples: [Float](repeating: 0, count: 16_000),
            to: history.speakerAudioFileURL(forRecordID: id)
        )
        XCTAssertTrue(history.addSpeakerRecord(
            id: id,
            text: "Hello",
            title: nil,
            source: .importedFile,
            durationSeconds: 1,
            language: nil,
            engineUsed: "test",
            timedText: [TimedTextEntry(text: "Hello", start: 0, end: 1, utf16Location: 0, utf16Length: 5)],
            granularity: .segment
        ))
        XCTAssertEqual(history.record(withID: id)?.speakerTranscriptState, .pending)

        history.failInterruptedSpeakerTranscripts()

        XCTAssertEqual(history.record(withID: id)?.speakerTranscriptState, .failed)
    }

    func testRecordWithoutTimingIsTranscribedAgainBeforeDetection() async throws {
        let id = UUID()
        let audioFileName = history.writeAudioFile([Float](repeating: 0.1, count: 16_000), forRecordID: id)
        XCTAssertTrue(history.addRecord(
            id: id,
            rawText: "Hello there",
            finalText: "Hello there",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test",
            audioFileName: audioFileName
        ))
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1)]
        let coordinator = makeCoordinator()
        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(coordinator.startError(for: record), .timingMissing)

        var requestedLanguage: String?
        coordinator.timingSource = { _, language in
            requestedLanguage = language
            return TranscriptionResult(
                text: "Hello there",
                detectedLanguage: language,
                duration: 1,
                processingTime: 0.1,
                engineUsed: "test",
                segments: [TranscriptionSegment(text: "Hello there", start: 0, end: 1)]
            )
        }
        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)

        XCTAssertEqual(requestedLanguage, "en")
        XCTAssertEqual(record.timedTextGranularity, .segment)
        XCTAssertEqual(record.speakerTranscriptState, .ready)
        XCTAssertEqual(record.speakerTranscript?.segments.map(\.speakerID), ["S1"])
        XCTAssertEqual(record.finalText, "Hello there")
    }

    /// The Speakers page shows a waiting record at the step it runs next.
    func testAWaitingRecordStartsWithTranscriptionOnlyWhenItLacksTiming() throws {
        let coordinator = makeCoordinator()

        let untimedID = UUID()
        XCTAssertTrue(history.addRecord(
            id: untimedID,
            rawText: "Hello there",
            finalText: "Hello there",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        ))
        let untimed = try XCTUnwrap(history.record(withID: untimedID))
        XCTAssertFalse(coordinator.runStartsWithTranscription(for: untimed), "Without a timing pass it cannot start")

        let segment = TimedTextEntry(text: "Hello", start: 0, end: 1, utf16Location: 0, utf16Length: 5)
        func addTimedRecord(words: [TranscriptionWord]) throws -> TranscriptionRecord {
            let id = UUID()
            XCTAssertTrue(history.addSpeakerRecord(
                id: id,
                text: "Hello",
                title: nil,
                source: .importedFile,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test",
                timedText: [segment],
                granularity: .segment,
                words: words
            ))
            return try XCTUnwrap(history.record(withID: id))
        }
        let segmentsOnly = try addTimedRecord(words: [])
        let withWords = try addTimedRecord(words: [TranscriptionWord(text: "Hello", start: 0, end: 1)])

        XCTAssertFalse(coordinator.runStartsWithTranscription(for: segmentsOnly))
        XCTAssertFalse(coordinator.runStartsWithTranscription(for: withWords))

        coordinator.timingSource = { _, _ in
            TranscriptionResult(text: "", detectedLanguage: nil, duration: 1, processingTime: 0, engineUsed: "test", segments: [])
        }
        XCTAssertTrue(coordinator.runStartsWithTranscription(for: untimed))
        XCTAssertFalse(coordinator.runStartsWithTranscription(for: segmentsOnly), "Segment timing needs no first pass")

        coordinator.wordTimingSource = { _, _ in [] }
        XCTAssertTrue(coordinator.runStartsWithTranscription(for: segmentsOnly), "The second pass adds word timing first")
        XCTAssertFalse(coordinator.runStartsWithTranscription(for: withWords), "Word timing goes straight to detection")
    }

    func testRecordingWithoutTimestampsIsKeptAndTranscribedAgainForDetection() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        let timed = input()
        let untimed = SpeakerRecordingInput(
            result: TranscriptionResult(
                text: timed.result.text,
                detectedLanguage: "en",
                duration: 3,
                processingTime: 0.1,
                engineUsed: "test",
                segments: []
            ),
            samples: timed.samples,
            title: timed.title,
            source: timed.source,
            modelUsed: nil
        )
        let withoutTimingSource = await coordinator.addRecording(untimed)
        XCTAssertNil(withoutTimingSource)

        coordinator.timingSource = { _, language in
            TranscriptionResult(
                text: "Good morning. Morning. Let's start.",
                detectedLanguage: language,
                duration: 3,
                processingTime: 0.1,
                engineUsed: "test",
                segments: [TranscriptionSegment(text: "Good morning. Morning. Let's start.", start: 0, end: 3)]
            )
        }
        let addedID = await coordinator.addRecording(untimed)
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(record.timedTextGranularity, .segment)
        XCTAssertEqual(record.speakerTranscriptState, .ready)
    }

    func testTimingPassKeepsTheSavedTextWhenItHearsDifferentWords() async throws {
        let id = UUID()
        let audioFileName = history.writeAudioFile([Float](repeating: 0.1, count: 64_000), forRecordID: id)
        XCTAssertTrue(history.addRecord(
            id: id,
            rawText: "Hello there. How are you today?",
            finalText: "Hello there. How are you today?",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 4,
            language: "en",
            engineUsed: "test",
            audioFileName: audioFileName
        ))
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1.5),
            PluginSpeakerTurn(speakerLabel: "y", start: 1.5, end: 4),
        ]
        let coordinator = makeCoordinator()
        coordinator.timingSource = { _, language in
            TranscriptionResult(
                text: "hello their how are you to day",
                detectedLanguage: language,
                duration: 4,
                processingTime: 0.1,
                engineUsed: "test",
                segments: [
                    TranscriptionSegment(text: "hello their", start: 0, end: 1.4),
                    TranscriptionSegment(text: "how are you to day", start: 1.6, end: 4),
                ]
            )
        }

        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(record.timedText.map(\.text), ["Hello there.", "How are you today?"])
        XCTAssertEqual(record.timedText.first?.start, 0)
        XCTAssertEqual(record.timedText.last?.start ?? 0, 1.6, accuracy: 0.01)
        let transcript = try XCTUnwrap(record.speakerTranscript)
        XCTAssertEqual(transcript.segments.map(\.text), ["Hello there.", "How are you today?"])
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S2"])
        XCTAssertEqual(record.finalText, "Hello there. How are you today?")
    }

    /// Issue #1558: text without spaces between words, such as Japanese, kept
    /// the timing pass's wording instead of the saved text.
    func testTimingPassKeepsTheSavedTextWithoutSpacesBetweenWords() async throws {
        let id = UUID()
        let text = "おはようございます。今日は会議を始めましょう。"
        let audioFileName = history.writeAudioFile([Float](repeating: 0.1, count: 64_000), forRecordID: id)
        XCTAssertTrue(history.addRecord(
            id: id,
            rawText: text,
            finalText: text,
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 4,
            language: "ja",
            engineUsed: "test",
            audioFileName: audioFileName
        ))
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1.4),
            PluginSpeakerTurn(speakerLabel: "y", start: 1.4, end: 4),
        ]
        let coordinator = makeCoordinator()
        coordinator.timingSource = { _, language in
            TranscriptionResult(
                text: "おはようございます。今日は会議を始めよう。",
                detectedLanguage: language,
                duration: 4,
                processingTime: 0.1,
                engineUsed: "test",
                segments: [
                    TranscriptionSegment(text: "おはようございます。", start: 0, end: 1.2),
                    TranscriptionSegment(text: "今日は会議を始めよう。", start: 1.6, end: 3.8),
                ],
                words: [
                    TranscriptionWord(text: "おはよう", start: 0, end: 0.6),
                    TranscriptionWord(text: "ございます", start: 0.6, end: 1.2),
                    TranscriptionWord(text: "今日", start: 1.6, end: 2.0),
                    TranscriptionWord(text: "は", start: 2.0, end: 2.1),
                    TranscriptionWord(text: "会議", start: 2.1, end: 2.6),
                    TranscriptionWord(text: "を", start: 2.6, end: 2.7),
                    TranscriptionWord(text: "始めよう", start: 2.7, end: 3.8),
                ]
            )
        }

        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(record.timedText.map(\.text), ["おはようございます。", "今日は会議を始めましょう。"])
        XCTAssertEqual(record.timedText.map(\.start), [0, 1.6])
        XCTAssertEqual(record.speakerWordsAreFromSecondPass, true)
        let transcript = try XCTUnwrap(record.speakerTranscript)
        XCTAssertEqual(transcript.segments.map(\.text), ["おはようございます。", "今日は会議を始めましょう。"])
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S2"])
        XCTAssertEqual(record.finalText, text)
    }

    /// Issue #1558: detecting speakers again after a paragraph edit rebuilt the
    /// transcript from the transcription and lost the edit, while `finalText`
    /// kept it.
    func testDetectingSpeakersAgainKeepsAParagraphEdit() async throws {
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1),
            PluginSpeakerTurn(speakerLabel: "y", start: 1, end: 2),
            PluginSpeakerTurn(speakerLabel: "x", start: 2, end: 3),
        ]
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        let first = try XCTUnwrap(history.record(withID: id)?.speakerTranscript)
        XCTAssertTrue(history.updateSpeakerTranscript(
            first.replacingText(ofSegmentsIn: 1..<2, with: "Good morning to you."),
            names: nil,
            forRecordID: id,
            updatesText: true
        ))
        let editedText = "Good morning. Good morning to you. Let's start."
        XCTAssertEqual(history.record(withID: id)?.finalText, editedText)

        // The second run hears the first two sentences from one speaker.
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 2),
            PluginSpeakerTurn(speakerLabel: "y", start: 2, end: 3),
        ]
        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        let second = try XCTUnwrap(record.speakerTranscript)
        XCTAssertNotEqual(second.revision, first.revision)
        XCTAssertEqual(second.segments.map(\.text), ["Good morning.", "Good morning to you.", "Let's start."])
        XCTAssertEqual(second.segments.map(\.speakerID), ["S1", "S1", "S2"])
        XCTAssertEqual(second.joinedText, record.finalText)
        XCTAssertEqual(record.finalText, editedText)
        XCTAssertEqual(record.rawText, "Good morning. Morning. Let's start.")
        XCTAssertEqual(record.timedText.map(\.text), ["Good morning.", "Morning.", "Let's start."])
    }

    /// Issue #2211: text edited as a whole before the speakers were detected, here
    /// after a failed run, is distributed onto the speaker turns instead of the
    /// transcribed text, so the files beside a recording and Obsidian keep it.
    func testDetectingSpeakersAfterAWholeTextEditKeepsTheEdit() async throws {
        provider.error = PluginDiarizationError.processingFailed("boom")
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        let editedText = "Good morning. Morning to you. Let's start."
        history.updateRecord(try XCTUnwrap(history.record(withID: id)), finalText: editedText)

        provider.error = nil
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1),
            PluginSpeakerTurn(speakerLabel: "y", start: 1, end: 2),
            PluginSpeakerTurn(speakerLabel: "x", start: 2, end: 3),
        ]
        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        let transcript = try XCTUnwrap(record.speakerTranscript)
        XCTAssertEqual(transcript.segments.map(\.text), ["Good morning.", "Morning to you.", "Let's start."])
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S2", "S1"])
        XCTAssertEqual(record.finalText, editedText)
        XCTAssertEqual(record.rawText, "Good morning. Morning. Let's start.")

        // A newer edit of the whole text wins over the turns of the earlier one.
        let newerText = "Good morning. Morning to you all. Let's start."
        history.updateRecord(record, finalText: newerText)
        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)

        let detectedAgain = try XCTUnwrap(history.record(withID: id)?.speakerTranscript)
        XCTAssertEqual(detectedAgain.segments.map(\.text), ["Good morning.", "Morning to you all.", "Let's start."])
        XCTAssertEqual(detectedAgain.segments.map(\.speakerID), ["S1", "S2", "S1"])
    }

    func testRecordingWithoutWordTimingGetsItFromTheSecondPass() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        var requestedLanguage: String?
        coordinator.wordTimingSource = { _, language in
            requestedLanguage = language
            return [
                TranscriptionWord(text: "Good", start: 0.1, end: 0.3),
                TranscriptionWord(text: "morning", start: 0.4, end: 0.9),
            ]
        }

        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(requestedLanguage, "en")
        XCTAssertEqual(record.speakerWords.map(\.text), ["Good", "morning"])
        XCTAssertEqual(record.speakerWordsAreFromSecondPass, true)
        XCTAssertEqual(record.speakerTranscriptState, .ready)
    }

    func testAFailingSecondPassLeavesSegmentTimingAndStillDetectsSpeakers() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        coordinator.wordTimingSource = { _, _ in throw TranscriptionEngineError.noEngineSelected }

        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertTrue(record.speakerWords.isEmpty)
        XCTAssertEqual(record.speakerTranscriptState, .ready)
    }

    func testVoicesAreStoredUnderTheNumberedSpeakersOfTheTranscript() async throws {
        // The provider hears "y" second, so it becomes S2.
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1),
            PluginSpeakerTurn(speakerLabel: "y", start: 1, end: 3),
        ]
        provider.embeddings = ["y": [0, 1], "x": [1, 0], "unused": [1, 1]]
        let coordinator = makeCoordinator()
        let store = VoiceProfileStore(directoryURL: directory.appendingPathComponent("VoiceProfiles"))
        coordinator.voices = SpeakerVoiceProfileService(
            store: store,
            historyService: history,
            premiumAccess: { [unowned self] in self.hasPremium }
        )

        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        let revision = try XCTUnwrap(history.record(withID: id)?.speakerTranscript?.revision)
        XCTAssertEqual(store.embeddings(forRecordID: id, revision: revision), ["S1": [1, 0], "S2": [0, 1]])
        XCTAssertEqual(store.embeddingModel(forRecordID: id, revision: revision), "fake-diarizer")
    }

    func testOwnSpeechFromTheMicrophoneBecomesTheSpeakerMe() async throws {
        // The diarizer hears one voice for everything; the microphone says the middle is the user.
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        provider.embeddings = ["x": [1, 0]]
        let coordinator = makeCoordinator()
        let store = VoiceProfileStore(directoryURL: directory.appendingPathComponent("VoiceProfiles"))
        coordinator.voices = SpeakerVoiceProfileService(store: store, historyService: history, premiumAccess: { true })
        var recording = input()
        recording.ownSpeech = [1...2]

        let addedID = await coordinator.addRecording(recording)
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        let transcript = try XCTUnwrap(record.speakerTranscript)
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S2", "S1"])
        XCTAssertEqual(transcript.source.engine, "fake-diarizer+microphone-channel")
        XCTAssertEqual(record.speakerNames?.displayName(for: "S2"), String(localized: "speakers.me"))
        XCTAssertNil(record.speakerNames?.displayName(for: "S1"))
        XCTAssertEqual(store.embeddings(forRecordID: id, revision: transcript.revision), ["S1": [1, 0]])

        // Detecting again uses the stored microphone activity and keeps a new name.
        history.setSpeakerName("Marco", for: "S2", inRecordID: id)
        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(history.record(withID: id)?.speakerTranscript?.segments.map(\.speakerID), ["S1", "S2", "S1"])
        XCTAssertEqual(history.record(withID: id)?.speakerNames?.displayName(for: "S2"), "Marco")
    }

    /// The others' speech is kept with the record, so a short reply the
    /// engine left out under the other person's sentence stays with them,
    /// also when speakers are detected again.
    func testAShortReplyUnderTheOthersStaysWithThem() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        var recording = input()
        recording.ownSpeech = [1...1.5]
        recording.othersSpeech = [0...3]

        let addedID = await coordinator.addRecording(recording)
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertEqual(record.speakerOthersSpeech, [0...3])
        XCTAssertEqual(Set(try XCTUnwrap(record.speakerTranscript).segments.map(\.speakerID)), ["S1"])
    }

    /// A call recorded with the microphone has the user and someone else, so
    /// detection asks for at least two speakers. A fixed count and a
    /// recording of the user alone don't.
    func testACallWithOwnSpeechAsksForAtLeastTwoSpeakers() async throws {
        provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
        let coordinator = makeCoordinator()
        let words = [
            TranscriptionWord(text: "Good", start: 0, end: 0.4),
            TranscriptionWord(text: "morning.", start: 0.5, end: 0.9),
            TranscriptionWord(text: "Morning.", start: 1.1, end: 1.8),
            TranscriptionWord(text: "Let's", start: 2.1, end: 2.4),
            TranscriptionWord(text: "start.", start: 2.5, end: 2.9),
        ]
        var call = input(words: words)
        call.ownSpeech = [1...2]

        let addedID = await coordinator.addRecording(call)
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(provider.minimumSpeakerCounts, [2])

        XCTAssertNil(coordinator.start(recordID: id, speakerCount: 3))
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(provider.minimumSpeakerCounts, [2, nil])

        var alone = input(words: words)
        alone.ownSpeech = [0...3]
        _ = await coordinator.addRecording(alone)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(provider.minimumSpeakerCounts, [2, nil, nil])

        // Segments alone also span their pauses, so they don't count as other speech.
        var withoutWords = input()
        withoutWords.ownSpeech = [1...2]
        _ = await coordinator.addRecording(withoutWords)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(provider.minimumSpeakerCounts, [2, nil, nil, nil])

        // The user's short reply under the other person's sentence.
        var reply = input(words: [
            TranscriptionWord(text: "Morning.", start: 0, end: 0.8),
            TranscriptionWord(text: "Let's", start: 2, end: 2.4),
            TranscriptionWord(text: "start.", start: 2.4, end: 2.8),
        ])
        reply.ownSpeech = [0...1, 2...2.6]
        reply.othersSpeech = [2...3]
        _ = await coordinator.addRecording(reply)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(provider.minimumSpeakerCounts, [2, nil, nil, nil, 2])
    }

    func testLabellingForAPIAndWatchFolderWritesSpeakerNumbersWithoutAHistoryRecord() async throws {
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 1),
            PluginSpeakerTurn(speakerLabel: "y", start: 1, end: 3),
        ]
        let coordinator = makeCoordinator()
        let recording = input()
        // A crash during detection leaves the audio behind; "Delete All Data" must find it.
        var eraseCoversAudio = false
        provider.beforeDiarization = { [provider] in
            guard let audioURL = provider?.requests.last?.audioURL else { return }
            eraseCoversAudio = FileManager.default.fileExists(atPath: audioURL.path)
                && UserDataLocations.current().auxiliaryItems.contains {
                    $0.standardizedFileURL == audioURL.standardizedFileURL
                }
        }

        let segments = try await coordinator.labelingSpeakers(
            in: recording.result,
            samples: recording.samples,
            speakerCount: 2
        )

        XCTAssertEqual(segments.map(\.speakerLabel), ["Speaker 1", "Speaker 2", "Speaker 2"])
        XCTAssertEqual(segments.map(\.text), ["Good morning.", "Morning.", "Let's start."])
        XCTAssertEqual(provider.requests.last?.speakerCount, 2)
        XCTAssertEqual(history.totalRecords, 0)
        XCTAssertTrue(eraseCoversAudio)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(provider.requests.last).audioURL.path))
        XCTAssertEqual(
            WatchFolderService.result(recording.result, labelledWith: segments).text,
            "Speaker 1: Good morning.\n\nSpeaker 2: Morning. Let's start."
        )
    }

    func testLabellingNeedsPremiumAndKeepsLabelsAnEngineReturned() async throws {
        let coordinator = makeCoordinator()
        let labelled = input(labels: true)

        let kept = try await coordinator.labelingSpeakers(in: labelled.result, samples: labelled.samples)
        XCTAssertEqual(kept.map(\.speakerLabel), ["A", "B", "A"])
        XCTAssertTrue(provider.requests.isEmpty)

        hasPremium = false
        do {
            _ = try await coordinator.labelingSpeakers(in: input().result, samples: input().samples)
            XCTFail("Expected the Premium error")
        } catch let error as SpeakerTranscriptCoordinator.StartError {
            XCTAssertEqual(error, .premiumRequired)
        }
        XCTAssertTrue(provider.requests.isEmpty)
    }

    func testAFixedSpeakerCountDetectsAgainOverEngineLabels() async throws {
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 2),
            PluginSpeakerTurn(speakerLabel: "y", start: 2, end: 3),
        ]
        let coordinator = makeCoordinator()
        let labelled = input(labels: true)

        let detected = try await coordinator.labelingSpeakers(in: labelled.result, samples: labelled.samples, speakerCount: 2)

        XCTAssertEqual(provider.requests.map(\.speakerCount), [2])
        XCTAssertEqual(Set(detected.compactMap(\.speakerLabel)), ["Speaker 1", "Speaker 2"])
    }

    func testEngineLabelsInTheTextAreNotWrittenTwice() {
        let text = SpeakerTranscriptBuilder.textWithSpeakers([
            TranscriptionSegment(text: "Speaker B: Good morning.", start: 0, end: 1, speakerLabel: "Speaker B"),
            TranscriptionSegment(text: "Hello.", start: 1, end: 2, speakerLabel: "Speaker A"),
        ])
        XCTAssertEqual(text, "Speaker B: Good morning.\n\nSpeaker A: Hello.")
    }

    func testPremiumChangesRedrawTheSpeakerViews() async {
        let coordinator = makeCoordinator()
        let premium = PassthroughSubject<Void, Never>()
        coordinator.observePremiumChanges([premium.eraseToAnyPublisher()])
        let redrawn = expectation(description: "objectWillChange")
        let observation = coordinator.objectWillChange.sink { redrawn.fulfill() }

        premium.send()

        await fulfillment(of: [redrawn], timeout: 1)
        observation.cancel()
    }

    func testPromotionWaitsForQueuedAndRunningSpeakerDetection() async throws {
        for waitForProvider in [false, true] {
            let coordinator = makeCoordinator()
            let addedID = await coordinator.addRecording(input(labels: true))
            let id = try XCTUnwrap(addedID)
            let record = try XCTUnwrap(history.record(withID: id))
            let version = HistoryTranscriptionVersion(rawText: "New transcript.", finalText: "New transcript.", engineID: "new-engine")
            try history.appendTranscriptionVersion(version, to: record, expected: .capture(record))
            let original = HistoryTranscriptionVersion.capture(record)
            var release: CheckedContinuation<Void, Never>?
            provider.beforeDiarization = {
                await withCheckedContinuation { release = $0 }
            }
            defer { release?.resume() }
            XCTAssertNil(coordinator.start(recordID: id))
            if waitForProvider {
                for _ in 0..<100 where release == nil { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertNotNil(release)
            }
            XCTAssertThrowsError(try history.promoteTranscriptionVersion(version.id, in: record)) {
                XCTAssertEqual($0.localizedDescription, HistoryRetranscriptionError.busy.localizedDescription)
            }
            XCTAssertEqual(HistoryTranscriptionVersion.capture(record), original)
            XCTAssertNil(record.activeTranscriptionVersionID)
            for _ in 0..<100 where release == nil { try await Task.sleep(for: .milliseconds(10)) }
            let continuation = try XCTUnwrap(release)
            release = nil
            continuation.resume()
            try await waitUntilIdle(coordinator)
            try history.promoteTranscriptionVersion(version.id, in: record)
            XCTAssertEqual(record.rawText, "New transcript.")
            XCTAssertNil(record.speakerTranscript)
            XCTAssertTrue(version.isActive(in: record))
        }
    }

    func testSyncedPromotionInvalidatesEverySuspendedSpeakerDetectionPhase() async throws {
        for phase in ["timing", "words", "models", "diarization", "failure"] {
            provider = FakeDiarizationProvider()
            provider.turns = [PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 3)]
            let coordinator = makeCoordinator()
            let addedID = await coordinator.addRecording(input(labels: true))
            let id = try XCTUnwrap(addedID)
            let record = try XCTUnwrap(history.record(withID: id))
            var release: CheckedContinuation<Void, Never>?
            let pause: @MainActor () async -> Void = {
                await withCheckedContinuation { release = $0 }
            }
            defer { release?.resume() }
            switch phase {
            case "timing":
                record.timedTextData = nil
                record.timedTextGranularityRaw = nil
                coordinator.timingSource = { _, _ in
                    await pause()
                    return self.input().result
                }
            case "words":
                coordinator.wordTimingSource = { _, _ in
                    await pause()
                    return [TranscriptionWord(text: "Good", start: 0, end: 0.5)]
                }
            case "models":
                provider.modelsInstalled = false
                provider.beforePreparation = pause
            default:
                provider.beforeDiarization = pause
                if phase == "failure" { provider.error = PluginDiarizationError.processingFailed("test") }
            }
            XCTAssertNil(coordinator.start(recordID: id), phase)
            for _ in 0..<100 where release == nil { try await Task.sleep(for: .milliseconds(10)) }
            let continuation = try XCTUnwrap(release, phase)
            let reset = Date(timeIntervalSinceNow: 60)
            // A promotion can invalidate alignment even if its raw text is unchanged.
            let replacement = phase == "models" ? record.rawText : "Synced replacement."
            let content = UserDataSyncHistoryContentV1(
                recordID: id, createdAt: record.timestamp, updatedAt: reset,
                originDeviceID: "another-device", originPlatform: "macOS",
                source: record.source.rawValue, processingState: "ready",
                rawTranscript: replacement, finalText: replacement,
                durationSeconds: record.durationSeconds, engineDisplayName: "remote-engine",
                alignmentResetAt: reset
            )
            try history.applyUserDataSyncMutations([.upsertHistoryContent(content)])
            release = nil
            continuation.resume()
            try await waitUntilIdle(coordinator)
            XCTAssertEqual(record.rawText, replacement, phase)
            XCTAssertNil(record.speakerTranscript, phase)
            XCTAssertNil(record.speakerTranscriptStateRaw, phase)
            XCTAssertNil(record.timedTextData, phase)
            XCTAssertNil(record.speakerWordsData, phase)
            XCTAssertNil(record.speakerNamesData, phase)
            XCTAssertEqual(record.speakerTranscriptUpdatedAt, reset, phase)
            XCTAssertEqual(provider.requests.count, ["diarization", "failure"].contains(phase) ? 1 : 0, phase)
        }
    }

    func testSupporterStatusDoesNotUnlockSpeakerDetection() {
        XCTAssertFalse(SpeakerWorkspacePremiumAccess.isGranted(hasCommercialLicense: false, hasPremiumEntitlement: false))
        XCTAssertTrue(SpeakerWorkspacePremiumAccess.isGranted(hasCommercialLicense: true, hasPremiumEntitlement: false))
        XCTAssertTrue(SpeakerWorkspacePremiumAccess.isGranted(hasCommercialLicense: false, hasPremiumEntitlement: true))
    }
}

private final class FakeDiarizationProvider: SpeakerDiarizationMinimumCountProviding, @unchecked Sendable {
    static let pluginId = "test.diarizer"
    static let pluginName = "Test Diarizer"

    var turns: [PluginSpeakerTurn] = []
    var embeddings: [String: [Float]] = [:]
    var error: Error?
    var modelsInstalled = true
    /// How long each detection takes.
    var delay: Duration?
    var beforePreparation: (@MainActor () async -> Void)?
    var beforeDiarization: (@MainActor () async -> Void)?
    private(set) var requests: [PluginDiarizationRequest] = []
    /// The minimum speaker count of each request, nil for plain detection.
    private(set) var minimumSpeakerCounts: [Int?] = []
    private(set) var prepareCalls = 0

    init() {}
    func activate(host: HostServices) {}
    func deactivate() {}

    var diarizationProviderId: String { Self.pluginId }
    var diarizationProviderDisplayName: String { Self.pluginName }
    var areDiarizationModelsInstalled: Bool { modelsInstalled }
    var supportedSpeakerCounts: ClosedRange<Int> { 2...8 }

    func prepareDiarizationModels(onProgress: @Sendable @escaping (Double) -> Void) async throws {
        prepareCalls += 1
        if let beforePreparation { await beforePreparation() }
        modelsInstalled = true
    }

    func deleteDiarizationModels() async throws {
        modelsInstalled = false
    }

    func unloadDiarizationModels() async {}

    func diarize(
        _ request: PluginDiarizationRequest,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> PluginDiarizationResult {
        try await detect(request, minimumSpeakerCount: nil)
    }

    func diarize(
        _ request: PluginDiarizationRequest,
        minimumSpeakerCount: Int,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> PluginDiarizationResult {
        try await detect(request, minimumSpeakerCount: minimumSpeakerCount)
    }

    private func detect(_ request: PluginDiarizationRequest, minimumSpeakerCount: Int?) async throws -> PluginDiarizationResult {
        requests.append(request)
        minimumSpeakerCounts.append(minimumSpeakerCount)
        if let beforeDiarization { await beforeDiarization() }
        if let delay { try await Task.sleep(for: delay) }
        if let error { throw error }
        return PluginDiarizationResult(turns: turns, speakerEmbeddings: embeddings, engine: "fake-diarizer")
    }
}

final class SpeakerChannelAttributionTests: XCTestCase {
    private let sampleRate = 16_000.0

    /// A track that is a tone inside the given seconds and near silence elsewhere.
    private func track(duration: TimeInterval, speech: [ClosedRange<TimeInterval>], level: Float, noise: Float = 0.0005) -> [Float] {
        (0..<Int(duration * sampleRate)).map { index in
            let time = Double(index) / sampleRate
            let amplitude = speech.contains { $0.contains(time) } ? level : noise
            return amplitude * Float(sin(Double(index) * 0.3))
        }
    }

    /// Words of uneven length and loudness from `start`, like a stretch of speech.
    private func words(
        from start: TimeInterval,
        count: Int,
        variant: Int,
        pausing: Bool = true
    ) -> [(ClosedRange<TimeInterval>, Float)] {
        let lengths = [0.21, 0.35, 0.18, 0.42, 0.27, 0.5, 0.24, 0.31, 0.38]
        let gaps = [0.12, 0.2, 0.09, 0.31, 0.15, 0.07]
        let loudness: [Float] = [1, 0.55, 0.8, 0.35, 0.7, 0.45, 0.9]
        var time = start
        return (0..<count).map { index in
            let length = lengths[(index + variant) % lengths.count]
            defer { time += length + (pausing ? gaps[(index + 2 * variant) % gaps.count] : 0) }
            return (time...(time + length), loudness[(index * 3 + variant) % loudness.count])
        }
    }

    /// A tone that follows `words`, `delay` seconds late, and near silence elsewhere.
    private func track(
        duration: TimeInterval,
        words: [(ClosedRange<TimeInterval>, Float)],
        level: Float,
        delay: TimeInterval = 0,
        noise: Float = 0.0005
    ) -> [Float] {
        (0..<Int(duration * sampleRate)).map { index in
            let time = Double(index) / sampleRate - delay
            let amplitude = words.first { $0.0.contains(time) }.map { $0.1 * level } ?? noise
            return amplitude * Float(sin(Double(index) * 0.3))
        }
    }

    func testOwnSpeechIsWhereTheMicrophoneIsActive() {
        let microphone = track(duration: 10, speech: [1...3, 6...7], level: 0.2)
        let system = track(duration: 10, speech: [3.5...5.5], level: 0.3)

        let ranges = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system).own

        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges[0].lowerBound, 0.9, accuracy: 0.06)
        XCTAssertEqual(ranges[0].upperBound, 3.1, accuracy: 0.06)
        XCTAssertEqual(ranges[1].lowerBound, 5.9, accuracy: 0.06)
        XCTAssertEqual(ranges[1].upperBound, 7.1, accuracy: 0.06)
    }

    func testRemoteVoicesPickedUpFromLoudspeakersAreNotOwnSpeech() {
        // The microphone hears the user loudly at 1–3 s and the remote voice quietly at 5–8 s.
        var microphone = track(duration: 10, speech: [1...3], level: 0.2)
        let bleed = track(duration: 10, speech: [5...8], level: 0.03, noise: 0)
        for index in microphone.indices { microphone[index] += bleed[index] }
        let system = track(duration: 10, speech: [5...8], level: 0.3)

        let ranges = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system).own

        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges[0].lowerBound, 0.9, accuracy: 0.06)
        XCTAssertEqual(ranges[0].upperBound, 3.1, accuracy: 0.06)
    }

    /// Calls on loudspeakers come back on the microphone as loud as the
    /// user, and a third of a second after the system audio has them (#1875).
    func testDelayedLoudspeakerEchoIsNotOwnSpeech() {
        // Remote words of uneven length, so only the true delay lines the tracks up.
        var words: [ClosedRange<TimeInterval>] = []
        var time: TimeInterval = 4
        for (index, length) in [0.21, 0.35, 0.18, 0.42, 0.27, 0.5, 0.24, 0.31].enumerated() {
            words.append(time...(time + length))
            time += length + [0.12, 0.2, 0.09, 0.31, 0.15][index % 5]
        }
        let system = track(duration: 10, speech: words, level: 0.3)
        var microphone = track(duration: 10, speech: [1...3], level: 0.05)
        let echo = track(duration: 10, speech: words.map { ($0.lowerBound + 0.33)...($0.upperBound + 0.33) }, level: 0.05, noise: 0)
        for index in microphone.indices { microphone[index] += echo[index] }

        let ranges = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system).own

        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges.first?.lowerBound ?? -1, 0.9, accuracy: 0.06)
        XCTAssertEqual(ranges.first?.upperBound ?? -1, 3.1, accuracy: 0.06)
    }

    /// In a conversation the tracks take turns, which must not pass for an
    /// echo at some delay. The faint echo of a microphone near the speakers
    /// stays out of own speech, and the user's turns stay in (#1875).
    func testFaintEchoInAConversationIsNotOwnSpeech() {
        let remote = words(from: 1, count: 6, variant: 1) + words(from: 7, count: 6, variant: 2)
            + words(from: 13, count: 6, variant: 3)
        let user = words(from: 4.2, count: 5, variant: 4) + words(from: 10.2, count: 5, variant: 5)
        let system = track(duration: 18, words: remote, level: 0.3)
        let speech = track(duration: 18, words: user, level: 0.05)
        let echo = track(duration: 18, words: remote, level: 0.012, delay: 0.24, noise: 0)
        let microphone = zip(speech, echo).map { $0 + $1 }

        let ranges = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system).own

        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges.first?.lowerBound ?? -1, 4.1, accuracy: 0.06)
        XCTAssertEqual(ranges.first?.upperBound ?? -1, 6.6, accuracy: 0.06)
        XCTAssertEqual(ranges.last?.lowerBound ?? -1, 10.1, accuracy: 0.06)
        XCTAssertEqual(ranges.last?.upperBound ?? -1, 12.5, accuracy: 0.06)
    }

    /// An echo later than the delay search reaches can't be measured, and
    /// the search may settle on a wrong delay. Where the system audio is
    /// louder than the microphone, relative to each track's loudness, the
    /// echo still stays out of own speech.
    func testAnEchoBeyondTheDelaySearchStaysOutWhereTheSystemAudioIsLouder() {
        // The remote talks without a pause, so the system audio is louder than the echo throughout.
        let remote = words(from: 3, count: 32, variant: 4, pausing: false)
        let duration = remote.last?.0.upperBound ?? 0
        let system = track(duration: duration, words: remote, level: 0.3)
        let speech = track(duration: duration, speech: [0.5...2.5], level: 0.05)
        let echo = track(duration: duration, words: remote, level: 0.012, delay: 2.5, noise: 0)
        let microphone = zip(speech, echo).map { $0 + $1 }

        let ranges = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system).own

        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges.first?.lowerBound ?? -1, 0.4, accuracy: 0.06)
        XCTAssertEqual(ranges.first?.upperBound ?? -1, 2.6, accuracy: 0.06)
    }

    /// The system audio tells where the others talk, besides the echo of the user.
    func testChannelSpeechTellsWhereTheOthersTalk() {
        let microphone = track(duration: 10, speech: [1...3, 6...6.5], level: 0.2)
        let system = track(duration: 10, speech: [3.3...9], level: 0.3)

        let speech = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system)

        XCTAssertEqual(speech.own.count, 2)
        XCTAssertEqual(speech.others.count, 1)
        XCTAssertEqual(speech.others.first?.lowerBound ?? -1, 3.2, accuracy: 0.06)
        XCTAssertEqual(speech.others.first?.upperBound ?? -1, 9.1, accuracy: 0.06)
    }

    /// A "yes" the user says while the other person starts or goes on talking
    /// holds that person's words; as own speech it gave them to the user.
    func testShortRepliesWhileTheOthersTalkAreNotOwnSpeech() {
        // The user talks at 1–3 s, says "yes" as the remote starts at 3.3 s, and "mm-hmm" at 6–6.5 s.
        let microphone = track(duration: 10, speech: [1...3, 3.3...3.7, 6...6.5], level: 0.2)
        let system = track(duration: 10, speech: [3.3...9], level: 0.3)
        let speech = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system)
        let turns = [
            PluginSpeakerTurn(speakerLabel: "user", start: 1, end: 3.2),
            PluginSpeakerTurn(speakerLabel: "remote", start: 3.3, end: 9),
        ]

        let combined = SpeakerChannelAttribution.combining(turns, ownSpeech: speech.own, othersSpeech: speech.others)

        let own = combined.filter { $0.speakerLabel == SpeakerChannelAttribution.ownSpeakerLabel }
        XCTAssertEqual(own.count, 1)
        XCTAssertEqual(own.first?.start ?? -1, 0.9, accuracy: 0.06)
        XCTAssertEqual(own.first?.end ?? -1, 3.2, accuracy: 0.06)
        XCTAssertEqual(combined.last, PluginSpeakerTurn(speakerLabel: "remote", start: 3.3, end: 9))
    }

    /// A "yes" under another speaker's short turn covers most of it. That
    /// speaker still isn't the user, and the reply is left out.
    func testAReplyUnderAShortTurnLeavesItsSpeakerWithTheOthers() {
        let turns = [
            PluginSpeakerTurn(speakerLabel: "user", start: 0, end: 2),
            PluginSpeakerTurn(speakerLabel: "remote", start: 3, end: 4),
        ]

        let combined = SpeakerChannelAttribution.combining(turns, ownSpeech: [0...2, 3.1...3.9], othersSpeech: [3...4])

        XCTAssertEqual(combined, [
            PluginSpeakerTurn(speakerLabel: SpeakerChannelAttribution.ownSpeakerLabel, start: 0, end: 2),
            PluginSpeakerTurn(speakerLabel: "remote", start: 3, end: 4),
        ])
    }

    /// A user who says little can have less own speech than a reply under
    /// another speaker's short turn. That speaker still stays with the others.
    func testAReplyLongerThanEverythingTheUserSaysLeavesItsSpeakerWithTheOthers() {
        let turns = [
            PluginSpeakerTurn(speakerLabel: "user", start: 0, end: 0.5),
            PluginSpeakerTurn(speakerLabel: "remote", start: 3, end: 4),
        ]

        let combined = SpeakerChannelAttribution.combining(turns, ownSpeech: [0...0.5, 3.1...3.9], othersSpeech: [3...4])

        XCTAssertEqual(combined, [
            PluginSpeakerTurn(speakerLabel: SpeakerChannelAttribution.ownSpeakerLabel, start: 0, end: 0.5),
            PluginSpeakerTurn(speakerLabel: "remote", start: 3, end: 4),
        ])
    }

    /// With music, replies under another speaker's long turn can add up to
    /// more own speech than the user's own turn. The user still keeps theirs.
    func testRepliesUnderALongTurnWithMusicLeaveTheUserTheirTurn() {
        let turns = [
            PluginSpeakerTurn(speakerLabel: "user", start: 0, end: 1),
            PluginSpeakerTurn(speakerLabel: "remote", start: 2, end: 12),
        ]

        let combined = SpeakerChannelAttribution.combining(
            turns,
            ownSpeech: [0...1, 3...3.7, 6...6.7],
            othersSpeech: [0...20]
        )

        XCTAssertEqual(combined, [
            PluginSpeakerTurn(speakerLabel: SpeakerChannelAttribution.ownSpeakerLabel, start: 0, end: 1),
            PluginSpeakerTurn(speakerLabel: "remote", start: 2, end: 12),
        ])
    }

    func testTalkingOverTheOthersForLongerStaysOwnSpeech() {
        let turns = [
            PluginSpeakerTurn(speakerLabel: "user", start: 1, end: 3),
            PluginSpeakerTurn(speakerLabel: "remote", start: 3.5, end: 8.5),
            PluginSpeakerTurn(speakerLabel: "user", start: 8.5, end: 10),
        ]

        let own = SpeakerChannelAttribution.withoutBackchannels([0.9...3.1, 6.9...10.1], others: [3.4...8.6], turns: turns)

        XCTAssertEqual(own, [0.9...3.1, 6.9...10.1])
    }

    /// Music on the system audio sounds under everything the user says. The
    /// user's short sentences stay theirs; a reply under another speaker the
    /// diarizer hears is still left out.
    func testShortSentencesOverMusicStayOwnSpeech() {
        let turns = [
            PluginSpeakerTurn(speakerLabel: "user", start: 1, end: 3),
            PluginSpeakerTurn(speakerLabel: "remote", start: 3.2, end: 5.5),
            PluginSpeakerTurn(speakerLabel: "user", start: 6, end: 7),
            PluginSpeakerTurn(speakerLabel: "user", start: 8, end: 8.8),
        ]

        let own = SpeakerChannelAttribution.withoutBackchannels(
            [0.9...3.1, 3.4...3.9, 5.9...7.1, 7.9...8.9],
            others: [0...10],
            turns: turns
        )

        XCTAssertEqual(own, [0.9...3.1, 5.9...7.1, 7.9...8.9])
    }

    /// An app that plays into a virtual microphone is recorded by the system
    /// capture a little before the microphone has it. The user's voice on the
    /// system audio then isn't the others talking over the user.
    func testTheUsersVoiceOnTheSystemAudioBeforeTheMicrophoneIsNotTheOthers() {
        let remote = words(from: 1, count: 6, variant: 1) + words(from: 7, count: 6, variant: 2)
            + words(from: 13, count: 6, variant: 3)
        let user = words(from: 4.2, count: 5, variant: 4) + words(from: 10.2, count: 5, variant: 5)
        let microphone = track(duration: 18, words: user, level: 0.2)
        let others = track(duration: 18, words: remote, level: 0.2)
        let userOnSystem = track(duration: 18, words: user, level: 0.2, delay: -0.11, noise: 0)
        let system = zip(others, userOnSystem).map { $0 + $1 }

        let speech = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system)

        XCTAssertEqual(speech.own.count, 2)
        XCTAssertEqual(speech.others.count, 3)
        for other in speech.others {
            XCTAssertFalse(speech.own.contains { $0.overlaps(other) }, "\(other) overlaps \(speech.own)")
        }
    }

    /// Loudspeakers leave the remote voice on the microphone a moment after
    /// the system audio has it. That echo must not pass for the user's voice
    /// on the system audio: in a long monologue with a single "yes" it hid
    /// the others, and the "yes" stayed own speech.
    func testAShortReplyDuringAMonologueOnLoudspeakersIsNotOwnSpeech() {
        let remote = words(from: 1, count: 60, variant: 1)
        let duration = (remote.last?.0.upperBound ?? 0) + 1
        let system = track(duration: duration, words: remote, level: 0.2)
        let reply = track(duration: duration, words: words(from: 15, count: 1, variant: 3), level: 0.08)
        let echo = track(duration: duration, words: remote, level: 0.012, delay: 0.24, noise: 0)
        let microphone = zip(reply, echo).map { $0 + $1 }
        let speech = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system)
        let turns = [PluginSpeakerTurn(speakerLabel: "remote", start: 1, end: duration - 1)]

        let combined = SpeakerChannelAttribution.combining(turns, ownSpeech: speech.own, othersSpeech: speech.others)

        XCTAssertEqual(combined, turns)
    }

    /// Typing, a click or a chair reaches the microphone as loud as the
    /// user's voice. Outside the speech the classifier hears on it, it is not
    /// own speech and doesn't take those moments from the others.
    func testSoundOutsideTheMicrophonesSpeechIsNotOwnSpeech() {
        // Typing at 1–2.5 s, the user at 4–6 s, the remote at 7–9 s.
        let microphone = track(duration: 10, speech: [1...2.5, 4...6], level: 0.2)
        let system = track(duration: 10, speech: [7...9], level: 0.3)

        let byLevel = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system).own
        let ranges = SpeakerChannelAttribution.channelSpeech(
            microphone: microphone,
            system: system,
            microphoneSpeech: [3.5...6.5]
        ).own

        XCTAssertEqual(byLevel.count, 2)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges.first?.lowerBound ?? -1, 3.9, accuracy: 0.06)
        XCTAssertEqual(ranges.first?.upperBound ?? -1, 6.1, accuracy: 0.06)
        XCTAssertEqual(SpeakerChannelAttribution.channelSpeech(
            microphone: microphone,
            system: system,
            microphoneSpeech: []
        ), SpeakerChannelAttribution.ChannelSpeech(own: [], others: []))
    }

    /// Windows of a recorded cough had a confidence of talking up to 0.52,
    /// and of a cough 1.0. A single window of typing reached 0.41.
    func testSpeechStretchesNeedTwoWindowsWithTalkingAndNoCough() {
        // (start, talking, cough)
        let windows = [
            (0.0, 0.01, 0.0), (0.5, 0.8, 0.1), (1, 0.6, 0.3), (1.5, 0.05, 0), // a short reply
            (3, 0.41, 0), (3, 0.41, 0), // typing, twice as at a boundary of the classifier's parts
            (5, 0.18, 1), (5.5, 0.52, 1), // a cough
            (8, 0.9, 0), (8.5, 0.95, 0), (9, 0.7, 0), // a sentence
            (12, 0.6, 0), (12.5, 0.05, 0), (13, 0.6, 0), // two clicks, in windows that only touch
        ].map {
            SpeechActivityWindow(
                start: $0.0,
                end: $0.0 + 1,
                speechConfidence: $0.1,
                talkingConfidence: $0.1,
                bodySoundConfidence: $0.2
            )
        }

        XCTAssertEqual(SpeakerChannelAttribution.speechStretches(of: windows), [0.5...2, 8...10])
    }

    /// The sound classifier on the microphone keeps typing, mouse clicks and
    /// a chair out of own speech, while the remote talks, and keeps a short
    /// "yes" and a sentence of the user in it.
    func testTypingClicksAndNoiseOnTheMicrophoneAreNotOwnSpeech() async throws {
        let reply = try await synthesizedSpeech("Yes.", sampleRate: sampleRate)
        let sentence = try await synthesizedSpeech("I think we can ship it on Monday.", sampleRate: sampleRate)
        let duration: TimeInterval = 24
        var microphone = [Float](repeating: 0, count: Int(duration * sampleRate))
        var seed: UInt64 = 0x2199
        func random() -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(seed >> 40) / Float(1 << 24) * 2 - 1
        }
        func add(_ sound: [Float], at time: TimeInterval) {
            let start = Int(time * sampleRate)
            for (offset, value) in sound.enumerated() where start + offset < microphone.count {
                microphone[start + offset] += value
            }
        }
        func click(length: TimeInterval, level: Float, decay: Float) -> [Float] {
            (0..<Int(length * sampleRate)).map { level * random() * exp(-Float($0) / decay) }
        }
        for index in microphone.indices { microphone[index] = 0.0005 * random() }
        // Typing at 1–5 s: a press and a release per key, at uneven intervals.
        var time: TimeInterval = 1
        while time < 5 {
            add(click(length: 0.015, level: 0.3, decay: 40), at: time)
            add(click(length: 0.01, level: 0.15, decay: 30), at: time + 0.08)
            time += 0.12 + 0.18 * Double(random() + 1) / 2
        }
        // Mouse clicks at 6–8 s and a chair at 9 s.
        for clickTime in stride(from: 6.0, to: 8, by: 0.33) {
            add(click(length: 0.01, level: 0.4, decay: 20), at: clickTime)
        }
        let chairLength = Int(0.6 * sampleRate)
        add((0..<chairLength).map { 0.1 * random() * sin(.pi * Float($0) / Float(chairLength)) }, at: 9)
        // The user says "yes" at 11 s and a sentence from 13.5 s.
        add(reply, at: 11)
        add(sentence, at: 13.5)
        // The remote talks with the pauses of speech at 1–9 s and from 19 s.
        let remote = words(from: 1, count: 24, variant: 1).filter { $0.0.upperBound < 9.8 }
            + words(from: 19, count: 10, variant: 2).filter { $0.0.upperBound < 23.5 }
        let system = track(duration: duration, words: remote, level: 0.3)

        let byLevel = SpeakerChannelAttribution.channelSpeech(microphone: microphone, system: system).own
        let microphoneSpeech = await SpeakerChannelAttribution.microphoneSpeech(
            in: microphone,
            system: system,
            sampleRate: sampleRate
        )
        let ranges = SpeakerChannelAttribution.channelSpeech(
            microphone: microphone,
            system: system,
            microphoneSpeech: microphoneSpeech
        ).own

        XCTAssertTrue(byLevel.contains { $0.lowerBound < 9.8 }, "By level alone the noise is own speech: \(byLevel)")
        XCTAssertFalse(ranges.contains { $0.lowerBound < 10 || $0.upperBound > 19 }, "\(ranges)")
        for (speech, start) in [(reply, 11.0), (sentence, 13.5)] {
            // Where the synthesized voice is audible, without its silence around it.
            let audible = speech.indices.filter { abs(speech[$0]) > 0.02 }
            let first = start + Double(audible.first ?? 0) / sampleRate
            let last = start + Double(audible.last ?? 0) / sampleRate
            XCTAssertTrue(
                ranges.contains { $0.lowerBound <= first + 0.1 && $0.upperBound >= last - 0.1 },
                "\(first)...\(last) in \(ranges)"
            )
        }
    }

    /// With the call on loudspeakers the microphone carries the others'
    /// voice, and the classifier hears speech there. Typing while they talk
    /// stays out of own speech once their echo is taken out, and the user's
    /// sentence after them stays in.
    func testTypingWhileTheOthersTalkOnLoudspeakersIsNotOwnSpeech() async throws {
        let remote = try await synthesizedSpeech(
            "Let's go through the numbers for the third quarter. Revenue grew in every region, and we hired four new people.",
            sampleRate: sampleRate
        )
        let sentence = try await synthesizedSpeech("I think we can ship it on Monday.", sampleRate: sampleRate)
        let remoteEnd = 1 + Double(remote.count) / sampleRate
        let sentenceStart = remoteEnd + 1.5
        let duration = sentenceStart + Double(sentence.count) / sampleRate + 1.5
        let count = Int(duration * sampleRate)
        var seed: UInt64 = 0x2199
        func random() -> Float {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(seed >> 40) / Float(1 << 24) * 2 - 1
        }
        func add(_ sound: [Float], at time: TimeInterval, gain: Float = 1, to track: inout [Float]) {
            let start = Int(time * sampleRate)
            for (offset, value) in sound.enumerated() where start + offset >= 0 && start + offset < track.count {
                track[start + offset] += gain * value
            }
        }
        var system = (0..<count).map { _ in 0.0003 * random() }
        add(remote, at: 1, to: &system)
        var microphone = (0..<count).map { _ in 0.0005 * random() }
        // The loudspeakers' echo: 0.25 s late at half the level, and the room's reflections after it.
        add(system, at: 0.25, gain: 0.5, to: &microphone)
        for reflection in 1...12 {
            add(system, at: 0.25 + 0.015 * Double(reflection), gain: 0.25 * random() * exp(-Float(reflection) / 4), to: &microphone)
        }
        // Typing from 2 s until a second before the others stop: a press and a release per key.
        var time: TimeInterval = 2
        while time < remoteEnd - 1 {
            add((0..<240).map { 0.3 * random() * exp(-Float($0) / 40) }, at: time, to: &microphone)
            add((0..<160).map { 0.15 * random() * exp(-Float($0) / 30) }, at: time + 0.08, to: &microphone)
            time += 0.12 + 0.18 * Double(random() + 1) / 2
        }
        add(sentence, at: sentenceStart, to: &microphone)

        let heardWithEcho = await SpeakerChannelAttribution.microphoneSpeech(in: microphone, sampleRate: sampleRate) ?? []
        let heard = await SpeakerChannelAttribution.microphoneSpeech(in: microphone, system: system, sampleRate: sampleRate)
        let ranges = SpeakerChannelAttribution.channelSpeech(
            microphone: microphone,
            system: system,
            microphoneSpeech: heard
        ).own

        XCTAssertNotNil(SpeakerChannelAttribution.withoutEcho(of: system, on: microphone, sampleRate: sampleRate))
        XCTAssertTrue(
            heardWithEcho.contains { $0.lowerBound < remoteEnd - 1 && $0.upperBound > 2 },
            "With the echo the classifier hears speech while the user types: \(heardWithEcho)"
        )
        XCTAssertFalse(ranges.contains { $0.lowerBound < remoteEnd - 0.5 }, "\(ranges)")
        let audible = sentence.indices.filter { abs(sentence[$0]) > 0.02 }
        let first = sentenceStart + Double(audible.first ?? 0) / sampleRate
        let last = sentenceStart + Double(audible.last ?? 0) / sampleRate
        XCTAssertTrue(
            ranges.contains { $0.lowerBound <= first + 0.1 && $0.upperBound >= last - 0.1 },
            "\(first)...\(last) in \(ranges)"
        )
    }

    /// On headphones the microphone doesn't carry the others, and nothing is
    /// taken out of it.
    func testNoEchoIsTakenOutOnHeadphones() {
        let microphone = track(duration: 10, speech: [1...3, 6...7], level: 0.2)
        let system = track(duration: 10, words: words(from: 3.5, count: 8, variant: 1), level: 0.3)

        XCTAssertNil(SpeakerChannelAttribution.withoutEcho(of: system, on: microphone, sampleRate: sampleRate))
    }

    /// System audio whose level changes from frame to frame comes back on
    /// the microphone at a twentieth: an echo to take out, although the
    /// widened level own speech uses would put it at a hundredth.
    func testTheEchoOfQuicklyChangingSystemAudioIsTakenOut() {
        let frame = Int(SpeakerChannelAttribution.frameDuration * sampleRate)
        let system = (0..<(180 * frame)).map { index -> Float in
            let frameIndex = index / frame
            guard (40..<140).contains(frameIndex) else { return 0 }
            let level: Float = frameIndex % 2 == 0 ? 1 : 0.2
            return index % 2 == 0 ? level : -level
        }
        let microphone = system.map { $0 * 0.05 }

        XCTAssertNotNil(SpeakerChannelAttribution.withoutEcho(of: system, on: microphone, sampleRate: sampleRate))
    }

    func testSilentMicrophoneAndShortBlipsGiveNoOwnSpeech() {
        let system = track(duration: 5, speech: [1...4], level: 0.3)

        XCTAssertTrue(SpeakerChannelAttribution.channelSpeech(
            microphone: track(duration: 5, speech: [], level: 0),
            system: system
        ).own.isEmpty)
        XCTAssertTrue(SpeakerChannelAttribution.channelSpeech(
            microphone: track(duration: 5, speech: [2...2.1], level: 0.2),
            system: track(duration: 5, speech: [], level: 0)
        ).own.isEmpty)
        XCTAssertTrue(SpeakerChannelAttribution.channelSpeech(microphone: [], system: system).own.isEmpty)
    }

    /// On headphones the microphone only hears the user, even while another
    /// voice talks on the system audio, so the Recorder mixes it without ducking.
    func testMicrophoneOnHeadphonesDoesNotHearTheSystemAudio() {
        let remote = words(from: 1, count: 6, variant: 1) + words(from: 13, count: 6, variant: 3)
        let background = words(from: 4, count: 14, variant: 2)
        let user = words(from: 4.2, count: 5, variant: 4) + words(from: 7.5, count: 5, variant: 5)
        let system = zip(
            track(duration: 18, words: remote, level: 0.3),
            track(duration: 18, words: background, level: 0.1, noise: 0)
        ).map { $0 + $1 }
        let microphone = track(duration: 18, words: user, level: 0.05)

        XCTAssertEqual(SpeakerChannelAttribution.microphoneHearsSystemAudio(microphone: microphone, system: system), false)
    }

    /// Near loudspeakers the remote voice comes back on the microphone, which
    /// ducking keeps from being heard twice; a faint echo doesn't need it.
    func testMicrophoneNearLoudspeakersHearsTheSystemAudio() {
        let remote = words(from: 1, count: 6, variant: 1) + words(from: 7, count: 6, variant: 2)
            + words(from: 13, count: 6, variant: 3)
        let user = words(from: 4.2, count: 5, variant: 4) + words(from: 10.2, count: 5, variant: 5)
        let system = track(duration: 18, words: remote, level: 0.3)
        let speech = track(duration: 18, words: user, level: 0.05)
        for (echoLevel, hears) in [(Float(0.05), true), (0.012, false)] {
            let echo = track(duration: 18, words: remote, level: echoLevel, delay: 0.24, noise: 0)
            let microphone = zip(speech, echo).map { $0 + $1 }

            XCTAssertEqual(
                SpeakerChannelAttribution.microphoneHearsSystemAudio(microphone: microphone, system: system),
                hears,
                "echo level \(echoLevel)"
            )
        }
    }

    /// Playback without a pause still counts as system audio: the
    /// microphone on headphones doesn't follow it, so there is no echo.
    func testPlaybackWithoutPausesOnHeadphonesIsNoEcho() {
        let system = (0..<Int(5 * sampleRate)).map { index -> Float in
            let time = Double(index) / sampleRate
            let level = 0.2 * Float(1 + 0.25 * sin(2 * .pi * time / 1.3))
            return index % 2 == 0 ? level : -level
        }
        let microphone = track(duration: 5, speech: [], level: 0)

        XCTAssertEqual(SpeakerChannelAttribution.microphoneHearsSystemAudio(microphone: microphone, system: system), false)
    }

    /// System audio of steady loudness gives the echo search nothing to
    /// correlate, even with its copy on the microphone, so the decision stays
    /// open. Where the tone starts and stops, those edges show the echo.
    func testSteadySystemAudioLeavesTheDuckingDecisionOpen() {
        let delay = Int(0.24 * sampleRate)
        func microphone(hearing system: [Float]) -> [Float] {
            system.indices.map { $0 >= delay ? 0.2 * system[$0 - delay] : 0 }
        }
        let steady = (0..<Int(10 * sampleRate)).map { index -> Float in index % 2 == 0 ? 0.3 : -0.3 }
        let toneWithEdges = steady.indices.map { index -> Float in
            (3...6).contains(Double(index) / sampleRate) ? steady[index] : 0
        }

        XCTAssertNil(SpeakerChannelAttribution.microphoneHearsSystemAudio(
            microphone: microphone(hearing: steady),
            system: steady
        ))
        XCTAssertEqual(SpeakerChannelAttribution.microphoneHearsSystemAudio(
            microphone: microphone(hearing: toneWithEdges),
            system: toneWithEdges
        ), true)
    }

    /// System audio whose level changes from frame to frame comes back on
    /// the microphone at an eighth: an echo to duck, although the widened
    /// level own speech uses would put it at a sixteenth.
    func testAnEchoOfQuicklyChangingSystemAudioCountsAtItsTrueGain() {
        let frame = Int(SpeakerChannelAttribution.frameDuration * sampleRate)
        let system = (0..<(180 * frame)).map { index -> Float in
            let frameIndex = index / frame
            guard (40..<140).contains(frameIndex) else { return 0 }
            let level: Float = frameIndex % 2 == 0 ? 0.25 : 0.125
            return index % 2 == 0 ? level : -level
        }
        let microphone = system.map { $0 * 0.125 }

        XCTAssertEqual(SpeakerChannelAttribution.microphoneHearsSystemAudio(microphone: microphone, system: system), true)
    }

    func testTooLittleSystemAudioLeavesTheDuckingDecisionOpen() {
        let microphone = track(duration: 5, speech: [1...3], level: 0.2)

        XCTAssertNil(SpeakerChannelAttribution.microphoneHearsSystemAudio(
            microphone: microphone,
            system: track(duration: 5, speech: [2...2.5], level: 0.3)
        ))
        XCTAssertNil(SpeakerChannelAttribution.microphoneHearsSystemAudio(microphone: [], system: []))
    }

    func testOthersSpeakWhereMuchOfTheSpeechIsOutsideOwnSpeech() {
        let words: [ClosedRange<TimeInterval>] = (0..<20).map { Double($0)...(Double($0) + 0.8) }

        XCTAssertTrue(SpeakerChannelAttribution.othersSpeak(in: words, besides: [0...10]))
        // The microphone missed a few of the user's words.
        XCTAssertFalse(SpeakerChannelAttribution.othersSpeak(in: words, besides: [0...7.5, 9...20]))
        XCTAssertFalse(SpeakerChannelAttribution.othersSpeak(in: words, besides: []))
        XCTAssertFalse(SpeakerChannelAttribution.othersSpeak(in: [], besides: [0...10]))
    }

    /// A short reply under the other person's sentence leaves their words
    /// to them: the engine writes the sentence that goes on there.
    func testOthersSpeakUnderTheUsersShortReply() {
        let words: [ClosedRange<TimeInterval>] = [0...0.8, 2...2.8]

        XCTAssertTrue(SpeakerChannelAttribution.othersSpeak(
            in: words, besides: [0...1, 2...2.6], othersSpeech: [2...3]
        ))
        XCTAssertFalse(SpeakerChannelAttribution.othersSpeak(in: words, besides: [0...1, 2...2.6]))
    }

    /// Music on the system audio lies under all of the user's speech. Their
    /// short sentences over it stay theirs.
    func testMusicUnderOwnSpeechDoesNotMakeOthersSpeak() {
        let sentences: [ClosedRange<TimeInterval>] = [0...1, 2...3, 4...5]

        XCTAssertFalse(SpeakerChannelAttribution.othersSpeak(
            in: sentences, besides: sentences, othersSpeech: [0...6]
        ))
    }

    func testOwnSpeechIsCutOutOfDiarizerTurns() {
        let turns = [
            PluginSpeakerTurn(speakerLabel: "a", start: 0, end: 10),
            PluginSpeakerTurn(speakerLabel: "b", start: 10, end: 12),
        ]

        let combined = SpeakerChannelAttribution.combining(turns, ownSpeech: [4...6, 9.9...12])

        XCTAssertEqual(combined, [
            PluginSpeakerTurn(speakerLabel: "a", start: 0, end: 4),
            PluginSpeakerTurn(speakerLabel: SpeakerChannelAttribution.ownSpeakerLabel, start: 4, end: 6),
            PluginSpeakerTurn(speakerLabel: "a", start: 6, end: 9.9),
            PluginSpeakerTurn(speakerLabel: SpeakerChannelAttribution.ownSpeakerLabel, start: 9.9, end: 12),
        ])
        XCTAssertEqual(SpeakerChannelAttribution.combining(turns, ownSpeech: []), turns)
    }

    /// What the microphone missed of the user stays theirs instead of
    /// becoming a second speaker that their voice profile then names.
    func testADiarizerSpeakerMostlyOnTheMicrophoneIsTheUser() {
        let own = SpeakerChannelAttribution.ownSpeakerLabel
        let turns = [
            PluginSpeakerTurn(speakerLabel: "remote", start: 0, end: 10),
            PluginSpeakerTurn(speakerLabel: "user", start: 10, end: 20),
        ]

        let combined = SpeakerChannelAttribution.combining(turns, ownSpeech: [10.5...18])

        XCTAssertEqual(combined, [
            PluginSpeakerTurn(speakerLabel: "remote", start: 0, end: 10),
            PluginSpeakerTurn(speakerLabel: own, start: 10, end: 10.5),
            PluginSpeakerTurn(speakerLabel: own, start: 10.5, end: 18),
            PluginSpeakerTurn(speakerLabel: own, start: 18, end: 20),
        ])
    }
}

/// The Speakers row, and the VoiceOver value read from it, show the step a record runs next.
@MainActor
final class SpeakerRecordingRowPhaseTests: XCTestCase {
    private let transcribe = String(localized: "speakers.page.step.transcribe")
    private let detect = String(localized: "speakers.page.step.detect")

    func testAWaitingRecordShowsTheStepItsRunStartsWith() {
        let waiting = String(localized: "speakers.status.waiting")

        let transcribedFirst = SpeakerRecordingRow.Phase.speakerDetection(.waiting, startsWithTranscription: true)
        XCTAssertEqual(transcribedFirst, .working(step: 1, detail: waiting, fraction: nil))
        let spokenTranscribedFirst = SpeakerRecordingRow.accessibilityStatus(detail: "", phase: transcribedFirst)
        XCTAssertTrue(spokenTranscribedFirst.contains(transcribe), spokenTranscribedFirst)
        XCTAssertFalse(spokenTranscribedFirst.contains(detect), spokenTranscribedFirst)

        let detectedRightAway = SpeakerRecordingRow.Phase.speakerDetection(.waiting, startsWithTranscription: false)
        XCTAssertEqual(detectedRightAway, .working(step: 2, detail: waiting, fraction: nil))
        let spokenDetectedRightAway = SpeakerRecordingRow.accessibilityStatus(detail: "", phase: detectedRightAway)
        XCTAssertTrue(spokenDetectedRightAway.contains(detect), spokenDetectedRightAway)
        XCTAssertFalse(spokenDetectedRightAway.contains(transcribe), spokenDetectedRightAway)
    }

    func testARunningRecordShowsTheStageItIsIn() {
        XCTAssertEqual(
            SpeakerRecordingRow.Phase.speakerDetection(.transcribing, startsWithTranscription: false),
            .working(step: 1, detail: String(localized: "speakers.status.transcribing"), fraction: nil)
        )
        XCTAssertEqual(
            SpeakerRecordingRow.Phase.speakerDetection(.downloadingModels(0.3), startsWithTranscription: true),
            .working(step: 2, detail: String(localized: "speakers.status.downloadingModel"), fraction: nil)
        )
        XCTAssertEqual(
            SpeakerRecordingRow.Phase.speakerDetection(.detecting(0.5), startsWithTranscription: true),
            .working(step: 2, detail: "", fraction: 0.5)
        )
    }
}
