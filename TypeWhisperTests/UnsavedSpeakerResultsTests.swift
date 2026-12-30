import Combine
import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

/// Speaker detection while "Save history" is off: results stay in memory, and neither
/// History nor the disk keeps text, audio or voices of them.
@MainActor
final class UnsavedSpeakerResultsTests: XCTestCase {
    private var directory: URL!
    private var history: HistoryService!
    private var provider: FakeUnsavedDiarizer!
    private var voiceStore: VoiceProfileStore!
    private var savesHistory = false
    private let audioWrites = AudioWrites()

    /// The files the coordinator wrote audio to, and what should go wrong.
    private final class AudioWrites: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [URL] = []
        private var _fails = false
        var urls: [URL] { lock.withLock { _urls } }
        var fails: Bool {
            get { lock.withLock { _fails } }
            set { lock.withLock { _fails = newValue } }
        }

        func write(_ samples: [Float], to url: URL) throws {
            let fails = lock.withLock {
                _urls.append(url)
                return _fails
            }
            if fails {
                try Data("half a file".utf8).write(to: url)
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try SpeakerAudioWriter.writeAAC(samples: samples, to: url)
        }
    }

    override func setUp() async throws {
        directory = try TestSupport.makeTemporaryDirectory()
        history = HistoryService(appSupportDirectory: directory.appendingPathComponent("Support"))
        provider = FakeUnsavedDiarizer()
        provider.turns = [
            PluginSpeakerTurn(speakerLabel: "x", start: 0, end: 25),
            PluginSpeakerTurn(speakerLabel: "y", start: 25, end: 50),
        ]
        voiceStore = VoiceProfileStore(directoryURL: directory.appendingPathComponent("VoiceProfiles"))
        savesHistory = false
    }

    override func tearDown() async throws {
        history = nil
        voiceStore = nil
        TestSupport.remove(directory)
    }

    // MARK: - Helpers

    private func makeCoordinator() -> SpeakerTranscriptCoordinator {
        let coordinator = SpeakerTranscriptCoordinator(
            historyService: history,
            providerSource: { [unowned self] in self.provider },
            premiumAccess: { true },
            savesToHistory: { [unowned self] in self.savesHistory },
            writeAudio: { [audioWrites] in try audioWrites.write($0, to: $1) }
        )
        let voices = SpeakerVoiceProfileService(store: voiceStore, historyService: history, premiumAccess: { true })
        voices.unsavedResults = { [weak coordinator] in coordinator?.unsavedResults }
        coordinator.voices = voices
        coordinator.sourceSamplesLoader = { _ in [Float](repeating: 0.1, count: 16_000) }
        return coordinator
    }

    private func makeSourceFile(_ name: String = "Meeting.wav") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("the user's own recording".utf8).write(to: url)
        return url
    }

    private func input(labels: Bool = false, recordingID: UUID? = nil, sourceURL: URL? = nil) -> SpeakerRecordingInput {
        SpeakerRecordingInput(
            result: TranscriptionResult(
                text: "Good morning. Let's start.",
                detectedLanguage: "en",
                duration: 50,
                processingTime: 0.1,
                engineUsed: "test",
                segments: [
                    TranscriptionSegment(text: "Good morning.", start: 0, end: 25, speakerLabel: labels ? "A" : nil),
                    TranscriptionSegment(text: "Let's start.", start: 25, end: 50, speakerLabel: labels ? "B" : nil),
                ]
            ),
            samples: [Float](repeating: 0.1, count: 16_000),
            title: "Meeting",
            source: recordingID == nil ? .importedFile : .recorder,
            modelUsed: nil,
            recorderRecordingID: recordingID,
            sourceURL: sourceURL
        )
    }

    private func waitUntilIdle(_ coordinator: SpeakerTranscriptCoordinator) async throws {
        for _ in 0..<400 where !coordinator.stages.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(coordinator.stages.isEmpty)
    }

    private func savedAudioFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Support/audio").path)
    }

    /// Nothing in History, no audio copy anywhere, no stored voice.
    private func assertNothingWasKept(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(history.totalRecords, 0, file: file, line: line)
        XCTAssertEqual(try savedAudioFiles(), [], file: file, line: line)
        for url in audioWrites.urls {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent, file: file, line: line)
        }
        XCTAssertTrue(voiceStore.recordingEmbeddings.isEmpty, file: file, line: line)
    }

    private func workspace(_ id: UUID, _ coordinator: SpeakerTranscriptCoordinator) -> SpeakerWorkspaceModel {
        SpeakerWorkspaceModel(
            recordID: id,
            historyService: coordinator.store(forRecordID: id),
            savedHistory: history,
            voices: coordinator.voices
        )
    }

    // MARK: - Where a result goes

    func testAResultStaysInMemoryAndLeavesNothingBehind() async throws {
        provider.embeddings = ["x": [1, 0], "y": [0, 1]]
        let coordinator = makeCoordinator()
        let source = try makeSourceFile()
        var audioExistedDuringDetection = false
        provider.onDetect = { audioExistedDuringDetection = FileManager.default.fileExists(atPath: $0.audioURL.path) }

        let addedID = await coordinator.addRecording(input(sourceURL: source))
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        XCTAssertTrue(coordinator.isUnsaved(recordID: id))
        let store = coordinator.store(forRecordID: id)
        let record = try XCTUnwrap(store.record(withID: id))
        XCTAssertEqual(record.speakerTranscriptState, .ready)
        XCTAssertEqual(record.speakerTranscript?.segments.map(\.speakerID), ["S1", "S2"])
        XCTAssertEqual(
            store.searchRecordReader.container.configurations.map(\.url.path), ["/dev/null"], "the store has no file"
        )
        XCTAssertNil(record.audioFileName)
        XCTAssertEqual(store.audioFileURL(for: record), source, "plays the user's own file")
        XCTAssertTrue(audioExistedDuringDetection)
        let request = try XCTUnwrap(provider.requests.first)
        XCTAssertTrue(request.audioURL.lastPathComponent.hasPrefix(UserDataLocations.temporaryItemPrefix))
        try assertNothingWasKept()
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testSeveralFilesInARowLeaveNothingBehind() async throws {
        let coordinator = makeCoordinator()
        var ids: [UUID] = []
        for name in ["one.wav", "two.wav", "three.wav"] {
            let id = await coordinator.addRecording(input(sourceURL: try makeSourceFile(name)))
            ids.append(try XCTUnwrap(id))
        }
        try await waitUntilIdle(coordinator)

        for id in ids {
            XCTAssertEqual(coordinator.store(forRecordID: id).record(withID: id)?.speakerTranscriptState, .ready)
        }
        XCTAssertEqual(audioWrites.urls.count, 3)
        try assertNothingWasKept()
    }

    func testLabelsOfTheEngineNeedNoAudioCopy() async throws {
        let coordinator = makeCoordinator()

        let addedID = await coordinator.addRecording(input(labels: true))

        let id = try XCTUnwrap(addedID)
        XCTAssertEqual(coordinator.unsavedResults?.record(withID: id)?.speakerTranscriptState, .ready)
        XCTAssertTrue(audioWrites.urls.isEmpty)
        try assertNothingWasKept()
    }

    func testWithHistoryOnTheResultIsSavedAsBefore() async throws {
        savesHistory = true
        let coordinator = makeCoordinator()

        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        XCTAssertNil(coordinator.unsavedResults)
        let record = try XCTUnwrap(history.record(withID: id))
        XCTAssertNotNil(history.audioFileURL(for: record))
        XCTAssertEqual(provider.requests.first?.audioURL, history.speakerAudioFileURL(forRecordID: id))
    }

    func testTurningHistoryOffWhileTheAudioIsWrittenSavesNothing() async throws {
        savesHistory = true
        // The first answer is given before the audio is written, the next one after it.
        var answers = [true, false]
        let coordinator = SpeakerTranscriptCoordinator(
            historyService: history,
            providerSource: { [unowned self] in self.provider },
            premiumAccess: { true },
            savesToHistory: { answers.count > 1 ? answers.removeFirst() : answers[0] },
            writeAudio: { [audioWrites] in try audioWrites.write($0, to: $1) }
        )

        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        XCTAssertTrue(coordinator.isUnsaved(recordID: id))
        XCTAssertEqual(coordinator.unsavedResults?.record(withID: id)?.speakerTranscriptState, .ready)
        try assertNothingWasKept()
    }

    func testTurningHistoryOnLaterSavesNoEarlierResult() async throws {
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input(sourceURL: try makeSourceFile()))
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)

        savesHistory = true
        XCTAssertNil(coordinator.start(recordID: id, speakerCount: 2))
        try await waitUntilIdle(coordinator)

        XCTAssertTrue(coordinator.isUnsaved(recordID: id))
        try assertNothingWasKept()
    }

    // MARK: - Errors and cancelling

    func testAFailedRunLeavesNoAudioAndCanBeRetriedFromTheSourceFile() async throws {
        provider.error = PluginDiarizationError.processingFailed("boom")
        let coordinator = makeCoordinator()
        let source = try makeSourceFile()
        var loaded: [URL] = []
        coordinator.sourceSamplesLoader = { loaded.append($0); return [Float](repeating: 0.1, count: 16_000) }
        let addedID = await coordinator.addRecording(input(sourceURL: source))
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(coordinator.unsavedResults?.record(withID: id)?.speakerTranscriptState, .failed)
        try assertNothingWasKept()

        provider.error = nil
        XCTAssertNil(coordinator.start(recordID: id))
        try await waitUntilIdle(coordinator)

        XCTAssertEqual(loaded, [source])
        XCTAssertEqual(coordinator.unsavedResults?.record(withID: id)?.speakerTranscriptState, .ready)
        try assertNothingWasKept()

        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(coordinator.start(recordID: id), .audioMissing)
    }

    func testHalfAnAudioFileIsRemovedWithHistoryOffAndOn() async throws {
        audioWrites.fails = true
        let coordinator = makeCoordinator()

        let unsavedID = await coordinator.addRecording(input())
        XCTAssertNil(unsavedID)
        savesHistory = true
        let savedID = await coordinator.addRecording(input())
        XCTAssertNil(savedID)

        XCTAssertEqual(audioWrites.urls.count, 2)
        XCTAssertTrue(coordinator.stages.isEmpty)
        try assertNothingWasKept()
    }

    func testTheAudioWriterLeavesNoFileWhenItFails() throws {
        let url = directory.appendingPathComponent("missing-folder/speaker.m4a")
        XCTAssertThrowsError(try SpeakerAudioWriter.writeAAC(samples: [0.1, 0.2], to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCancellingAQueuedAndARunningResultRemovesTheirAudio() async throws {
        let gate = AsyncStream<Void>.makeStream()
        provider.beforeDetection = { for await _ in gate.stream { break } }
        let coordinator = makeCoordinator()
        let runningID = await coordinator.addRecording(input())
        let running = try XCTUnwrap(runningID)
        let queuedID = await coordinator.addRecording(input())
        let queued = try XCTUnwrap(queuedID)
        for _ in 0..<200 where provider.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(provider.requests.count, 1)

        coordinator.cancel(recordID: queued)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioWrites.urls[1].path), "at once, not after the first run")
        coordinator.discardUnsavedResult(recordID: running)
        gate.continuation.yield()
        gate.continuation.finish()
        try await waitUntilIdle(coordinator)

        XCTAssertNil(coordinator.unsavedResults?.record(withID: running))
        XCTAssertEqual(coordinator.unsavedResults?.record(withID: queued)?.speakerTranscriptState, .failed)
        try assertNothingWasKept()
    }

    func testAudioOfAnInterruptedRunIsRemovedAtTheNextLaunch() throws {
        let leftover = UserDataLocations.temporaryItemURL("Speakers-\(UUID().uuidString).m4a")
        let other = UserDataLocations.temporaryItemURL("Other-\(UUID().uuidString).wav")
        try Data().write(to: leftover)
        try Data().write(to: other)
        defer { try? FileManager.default.removeItem(at: other) }

        SpeakerTranscriptCoordinator.removeLeftoverDetectionAudio()

        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    // MARK: - Recorder

    func testARecorderResultReachesTheFilesButLeavesHistoryAlone() async throws {
        let coordinator = makeCoordinator()
        let recordingID = UUID()
        // Saved while History was still on.
        let plainID = try XCTUnwrap(history.saveRecorderTranscript(RecorderTranscript(
            recordingID: recordingID, text: "Good morning. Let's start.", title: "Meeting", recordedAt: nil, durationSeconds: 50
        )))
        var historyChanges = 0
        var unsavedChanges = 0
        let subscriptions = [
            history.changes.sink { _ in historyChanges += 1 },
            coordinator.unsavedChanges.sink { _ in unsavedChanges += 1 },
        ]
        defer { subscriptions.forEach { $0.cancel() } }

        let source = try makeSourceFile()
        let addedID = await coordinator.addRecording(input(recordingID: recordingID, sourceURL: source))
        let id = try XCTUnwrap(addedID)
        let payload = RecorderTranscriptReadyPayload(
            recordingID: recordingID, completionID: UUID(), completedAt: Date(), text: "Good morning. Let's start.",
            audioFilePath: source.path, transcriptFilePath: source.path + ".txt", markdownFilePath: nil,
            recordedAt: nil, durationSeconds: 50, calendarEvent: nil
        )
        let completed = await coordinator.addingSpeakers(to: payload, waitsForDetection: true)

        XCTAssertEqual(completed.speakerState, "ready")
        XCTAssertEqual(completed.speakerSegments?.map(\.speaker), ["S1", "S2"])
        XCTAssertGreaterThan(unsavedChanges, 0)
        XCTAssertEqual(historyChanges, 0)
        XCTAssertNotNil(history.record(withID: plainID), "the record without speakers is not deleted")
        XCTAssertEqual(history.totalRecords, 1)
        XCTAssertEqual(try savedAudioFiles(), [])

        // Transcribed again, the recording keeps its result.
        let againID = await coordinator.addRecording(input(recordingID: recordingID))
        XCTAssertEqual(againID, id)

        // Once History is on again, the saved record takes the place of the result.
        savesHistory = true
        let newID = await coordinator.addRecording(input(recordingID: recordingID))
        let savedID = try XCTUnwrap(newID)
        try await waitUntilIdle(coordinator)
        XCTAssertNotNil(history.record(withID: savedID))
        XCTAssertFalse(coordinator.isUnsaved(recordID: id))
    }

    func testARecordingWithSavedSpeakersKeepsThemWhileHistoryIsOff() async throws {
        savesHistory = true
        let coordinator = makeCoordinator()
        let recordingID = UUID()
        let savedID = await coordinator.addRecording(input(recordingID: recordingID))
        try await waitUntilIdle(coordinator)

        savesHistory = false
        let againID = await coordinator.addRecording(input(recordingID: recordingID))

        XCTAssertNotNil(savedID)
        XCTAssertEqual(againID, savedID)
        XCTAssertNil(coordinator.unsavedResults)
        XCTAssertEqual(history.totalRecords, 1)
    }

    // MARK: - Names and voices

    func testAKnownPersonIsRecognizedButTheirProfileLearnsNothing() async throws {
        provider.embeddings = ["x": [1, 0], "y": [0, 1]]
        let coordinator = makeCoordinator()
        savesHistory = true
        let firstID = await coordinator.addRecording(input())
        let first = try XCTUnwrap(firstID)
        try await waitUntilIdle(coordinator)
        history.setSpeakerName("Clara", for: "S1", inRecordID: first)
        coordinator.voices?.enroll("S1", inRecordID: first)
        let profile = try XCTUnwrap(voiceStore.profiles.first)

        savesHistory = false
        let secondID = await coordinator.addRecording(input())
        let second = try XCTUnwrap(secondID)
        try await waitUntilIdle(coordinator)
        let model = workspace(second, coordinator)

        XCTAssertEqual(model.name(of: "S1"), "Clara")
        XCTAssertEqual(model.voiceState(of: "S1"), .suggestion)

        model.rename("S1", to: "Clara", undoManager: nil)
        XCTAssertEqual(model.names?.isSuggestion(for: "S1"), false)
        model.rename("S2", to: "Jonas", undoManager: nil)
        XCTAssertEqual(model.voiceState(of: "S2"), .none, "no voice profile is offered")
        model.enrollVoice(of: "S2")

        XCTAssertEqual(voiceStore.profiles.map(\.name), ["Clara"])
        XCTAssertEqual(voiceStore.profiles.first?.enrolledSeconds, profile.enrolledSeconds)
        XCTAssertEqual(voiceStore.profiles.first?.embedding, profile.embedding)
        XCTAssertEqual(Array(voiceStore.recordingEmbeddings.keys), [first])

        coordinator.voices?.renameProfile(profile.id, to: "Clara Vogt")
        model.reload()
        XCTAssertEqual(model.name(of: "S1"), "Clara Vogt")
    }

    func testARejectedOrOrphanedSuggestionGoes() async throws {
        let profileID = UUID()
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input(labels: true))
        let id = try XCTUnwrap(addedID)
        let store = coordinator.store(forRecordID: id)
        for speakerID in ["S1", "S2"] {
            store.setSpeakerName("Clara", for: speakerID, profileID: profileID, isSuggestion: true, inRecordID: id)
        }
        let model = workspace(id, coordinator)

        model.rejectVoice(of: "S1")
        XCTAssertEqual(model.voiceState(of: "S1"), .none)
        XCTAssertEqual(model.voiceState(of: "S2"), .suggestion)

        coordinator.voices?.deleteProfile(profileID)
        model.reload()
        XCTAssertEqual(model.voiceState(of: "S2"), .none)
    }

    /// The API finds only records in History, so it can neither name an unsaved speaker
    /// nor learn a voice from one.
    func testTheAPICannotLearnFromAnUnsavedResult() async throws {
        provider.embeddings = ["x": [1, 0]]
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        let transcript = try XCTUnwrap(coordinator.unsavedResults?.record(withID: id)?.speakerTranscript)
        let voices = try XCTUnwrap(coordinator.voices)

        for createProfile in [false, true] {
            XCTAssertThrowsError(try voices.learnFromAutomation(
                recordID: id, revision: transcript.revision, version: transcript.automationVersion,
                speakerID: "S1", profileID: nil, confirming: false, createProfile: createProfile
            )) { XCTAssertEqual(($0 as? SpeakerVoiceProfileService.OperationError)?.status, 404) }
        }
        XCTAssertThrowsError(try voices.nameFromAutomation(
            recordID: id, revision: transcript.revision, version: transcript.automationVersion, speakerID: "S1", name: "Clara"
        )) { XCTAssertEqual(($0 as? SpeakerVoiceProfileService.OperationError)?.status, 404) }
        XCTAssertNil(voices.automationState(recordID: id, speakerID: "S1"))
        XCTAssertTrue(voiceStore.profiles.isEmpty)
        try assertNothingWasKept()
    }

    func testNamesAndCorrectionsStayOutOfHistory() async throws {
        let coordinator = makeCoordinator()
        let addedID = await coordinator.addRecording(input())
        let id = try XCTUnwrap(addedID)
        try await waitUntilIdle(coordinator)
        let model = workspace(id, coordinator)

        model.rename("S1", to: "Clara", undoManager: nil)
        let paragraph = try XCTUnwrap(model.rows.last?.paragraph)
        model.edit(paragraph, text: "Let us start.", undoManager: nil)

        let transcript = try XCTUnwrap(model.transcript)
        XCTAssertEqual(
            SpeakerTranscriptPresentation.plainText(of: transcript, names: model.names).contains("Clara"), true
        )
        XCTAssertTrue(transcript.joinedText.contains("Let us start."))
        XCTAssertTrue(history.speakerNameHistory().isEmpty)
        try assertNothingWasKept()
    }

    // MARK: - The switch

    // MARK: - The Speakers page

    private func list(
        _ coordinator: SpeakerTranscriptCoordinator,
        files: [FileTranscriptionViewModel.FileItem] = []
    ) -> SpeakerRecordingList {
        SpeakerRecordingList(
            files: files,
            coordinator: coordinator,
            savedRecords: history.speakerRecords(),
            savesNewRecords: savesHistory
        )
    }

    func testFilesAndRecorderResultsAreListedApartFromSavedOnes() async throws {
        let coordinator = makeCoordinator()
        savesHistory = true
        let savedInput = input(labels: true)
        let savedID = await coordinator.addRecording(savedInput)
        savesHistory = false
        let fileResult = await coordinator.addRecording(input(labels: true))
        let recorderResult = await coordinator.addRecording(input(labels: true, recordingID: UUID()))
        var file = FileTranscriptionViewModel.FileItem(url: directory.appendingPathComponent("Meeting.wav"))
        file.historyRecordID = fileResult
        let waiting = FileTranscriptionViewModel.FileItem(url: directory.appendingPathComponent("Next.wav"))

        let list = list(coordinator, files: [file, waiting])
        XCTAssertEqual(list.unsaved.map(\.id), [file.id, waiting.id, try XCTUnwrap(recorderResult)])
        XCTAssertEqual(list.unsaved.map { $0.record?.id }, [fileResult, nil, recorderResult])
        XCTAssertEqual(list.saved.map(\.id), [try XCTUnwrap(savedID)])

        // With History on again a new file belongs to the saved ones; earlier results stay unsaved.
        savesHistory = true
        let later = self.list(coordinator, files: [file, waiting])
        XCTAssertEqual(later.unsaved.map(\.id), [file.id, try XCTUnwrap(recorderResult)])
        XCTAssertEqual(later.saved.map(\.id), [waiting.id, try XCTUnwrap(savedID)])
    }

    func testAResultWithoutSpeakersIsStillListedAndExportedAsText() async throws {
        let coordinator = makeCoordinator()
        provider.error = PluginDiarizationError.processingFailed("boom")
        let added = await coordinator.addRecording(input())
        let id = try XCTUnwrap(added)
        try await waitUntilIdle(coordinator)
        XCTAssertEqual(coordinator.unsavedRecords.map(\.id), [id])

        let folder = directory.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let failed = UnsavedSpeakerResultsExporter.export(
            coordinator.unsavedRecords, format: .srt, to: folder, coordinator: coordinator
        )
        XCTAssertEqual(failed, [])
        XCTAssertEqual(
            try String(contentsOf: folder.appendingPathComponent("Meeting.txt"), encoding: .utf8),
            "Good morning. Let's start."
        )
    }

    func testExportAllWritesEachResultOnceAndAChangeNeedsANewExport() async throws {
        let coordinator = makeCoordinator()
        let added = await coordinator.addRecording(input(labels: true))
        _ = await coordinator.addRecording(input(labels: true, recordingID: UUID()))
        let id = try XCTUnwrap(added)
        let folder = directory.appendingPathComponent("Export")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let records = coordinator.unsavedRecords
        XCTAssertEqual(records.count, 2)
        XCTAssertFalse(records.contains(where: coordinator.isExported))

        let failed = UnsavedSpeakerResultsExporter.export(records, format: .markdown, to: folder, coordinator: coordinator)
        XCTAssertEqual(failed, [])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
            ["Meeting 2.md", "Meeting.md"]
        )
        XCTAssertTrue(records.allSatisfy(coordinator.isExported))

        let model = workspace(id, coordinator)
        model.rename(try XCTUnwrap(model.speakerIDs.first), to: "Clara", undoManager: nil)
        XCTAssertFalse(coordinator.isExported(try XCTUnwrap(coordinator.unsavedResults?.record(withID: id))))
        try assertNothingWasKept()
    }

    func testAResultThatCannotBeWrittenIsReportedAndNotMarked() async throws {
        let coordinator = makeCoordinator()
        _ = await coordinator.addRecording(input(labels: true))
        let failed = UnsavedSpeakerResultsExporter.export(
            coordinator.unsavedRecords,
            format: .plainText,
            to: directory.appendingPathComponent("Missing"),
            coordinator: coordinator
        )
        XCTAssertEqual(failed, ["Meeting"])
        XCTAssertFalse(coordinator.unsavedRecords.contains(where: coordinator.isExported))
    }

    func testOnlyACopyThatWorkedCountsAsExported() async throws {
        let coordinator = makeCoordinator()
        let added = await coordinator.addRecording(input(labels: true))
        let id = try XCTUnwrap(added)
        let record = try XCTUnwrap(coordinator.unsavedResults?.record(withID: id))
        let model = workspace(id, coordinator)
        model.willExport = { coordinator.exportReceipt(recordID: id) }

        model.copyText = { _ in false }
        model.copyWithNames()
        XCTAssertFalse(coordinator.isExported(record))

        var copied: String?
        model.copyText = { copied = $0; return true }
        model.copyWithNames()
        XCTAssertNotNil(copied)
        XCTAssertTrue(coordinator.isExported(record))
    }

    func testAChangeWhileTheSavePanelIsOpenNeedsANewExport() async throws {
        let coordinator = makeCoordinator()
        let added = await coordinator.addRecording(input(labels: true))
        let id = try XCTUnwrap(added)
        let record = try XCTUnwrap(coordinator.unsavedResults?.record(withID: id))
        let model = workspace(id, coordinator)
        model.willExport = { coordinator.exportReceipt(recordID: id) }
        let speaker = try XCTUnwrap(model.speakerIDs.first)
        let url = directory.appendingPathComponent("Meeting.txt")

        model.chooseExportURL = { _ in nil }
        model.export(.plainText, title: "Meeting")
        XCTAssertFalse(coordinator.isExported(record))

        model.chooseExportURL = { _ in
            model.rename(speaker, to: "Clara", undoManager: nil)
            return url
        }
        model.export(.plainText, title: "Meeting")
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("Clara"))
        XCTAssertFalse(coordinator.isExported(record))

        model.chooseExportURL = { _ in url }
        model.export(.plainText, title: "Meeting")
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("Clara"))
        XCTAssertTrue(coordinator.isExported(record))
    }

    // MARK: - Quitting

    func testShowResultsAsksTheSpeakersPageForItsListEachTime() {
        let navigation = SettingsNavigationCoordinator()
        navigation.navigate(to: .speakers)
        XCTAssertNil(navigation.unsavedSpeakerResultsRequest)

        navigation.showUnsavedSpeakerResults()
        let first = navigation.unsavedSpeakerResultsRequest
        XCTAssertNotNil(first)
        XCTAssertEqual(navigation.request?.tab, .speakers)

        navigation.showUnsavedSpeakerResults()
        XCTAssertNotEqual(navigation.unsavedSpeakerResultsRequest, first)
    }

    func testOnlyAQuitByTheUserIsAskedAbout() {
        func request(
            _ event: UnsavedResultsQuitPrompt.QuitEvent?,
            isRelaunching: Bool = false
        ) -> UnsavedResultsQuitPrompt.Request {
            UnsavedResultsQuitPrompt.request(for: event, isRelaunching: isRelaunching)
        }
        XCTAssertEqual(request(nil), .user)
        XCTAssertEqual(request(.init(senderBundleIdentifier: "com.apple.dock")), .user)
        XCTAssertEqual(request(.init(hasReason: true, senderBundleIdentifier: "com.apple.dock")), .system)
        XCTAssertEqual(request(.init(hasReason: true, senderBundleIdentifier: "com.apple.loginwindow")), .system)
        XCTAssertEqual(request(.init(senderBundleIdentifier: "org.example.updater")), .system)
        XCTAssertEqual(request(.init(senderBundleIdentifier: nil)), .system)
        XCTAssertEqual(request(nil, isRelaunching: true), .system)

        XCTAssertTrue(UnsavedResultsQuitPrompt.shouldAsk(request: .user, unexportedCount: 1))
        XCTAssertFalse(UnsavedResultsQuitPrompt.shouldAsk(request: .user, unexportedCount: 0))
        XCTAssertFalse(UnsavedResultsQuitPrompt.shouldAsk(request: .system, unexportedCount: 1))
    }

    func testOnlyResultsThatWereNotExportedCountWhenQuitting() async throws {
        let coordinator = makeCoordinator()
        XCTAssertEqual(UnsavedResultsQuitPrompt.unexportedCount(in: coordinator), 0)
        savesHistory = true
        _ = await coordinator.addRecording(input(labels: true))
        XCTAssertEqual(UnsavedResultsQuitPrompt.unexportedCount(in: coordinator), 0)
        savesHistory = false
        let added = await coordinator.addRecording(input(labels: true))
        XCTAssertEqual(UnsavedResultsQuitPrompt.unexportedCount(in: coordinator), 1)
        coordinator.markExported(recordID: try XCTUnwrap(added))
        XCTAssertEqual(UnsavedResultsQuitPrompt.unexportedCount(in: coordinator), 0)
    }

    func testTheSwitchDecidesAndIsOnByDefault() throws {
        let suite = "UnsavedSpeakerResultsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(HistorySavingPolicy.savesNewRecords(defaults: defaults))
        defaults.set(false, forKey: UserDefaultsKeys.historyEnabled)
        XCTAssertFalse(HistorySavingPolicy.savesNewRecords(defaults: defaults))
        defaults.set(true, forKey: UserDefaultsKeys.historyEnabled)
        XCTAssertTrue(HistorySavingPolicy.savesNewRecords(defaults: defaults))
    }
}

private final class FakeUnsavedDiarizer: SpeakerDiarizationProviderPlugin, @unchecked Sendable {
    static let pluginId = "test.unsaved-diarizer"
    static let pluginName = "Test Diarizer"

    var turns: [PluginSpeakerTurn] = []
    var embeddings: [String: [Float]] = [:]
    var error: Error?
    var onDetect: ((PluginDiarizationRequest) -> Void)?
    var beforeDetection: (@Sendable () async -> Void)?
    private(set) var requests: [PluginDiarizationRequest] = []

    init() {}
    func activate(host: HostServices) {}
    func deactivate() {}

    var diarizationProviderId: String { Self.pluginId }
    var diarizationProviderDisplayName: String { Self.pluginName }
    var areDiarizationModelsInstalled: Bool { true }
    var supportedSpeakerCounts: ClosedRange<Int> { 2...8 }
    func prepareDiarizationModels(onProgress: @Sendable @escaping (Double) -> Void) async throws {}
    func deleteDiarizationModels() async throws {}
    func unloadDiarizationModels() async {}

    func diarize(
        _ request: PluginDiarizationRequest,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> PluginDiarizationResult {
        requests.append(request)
        onDetect?(request)
        await beforeDetection?()
        if let error { throw error }
        return PluginDiarizationResult(turns: turns, speakerEmbeddings: embeddings, engine: "fake")
    }
}
