import XCTest
@testable import TypeWhisper
import TypeWhisperPluginSDK

final class SpeakerWorkspaceTests: XCTestCase {
    private func segment(_ text: String, _ start: TimeInterval, _ end: TimeInterval, _ speaker: String?) -> SpeakerTranscriptSegment {
        SpeakerTranscriptSegment(text: text, start: start, end: end, speakerID: speaker)
    }

    private func transcript(_ segments: [SpeakerTranscriptSegment]) -> SpeakerTranscript {
        SpeakerTranscript(source: .localDiarizer, segments: segments)
    }

    // MARK: - Paragraphs

    func testLongTurnBreaksIntoParagraphsAtPauses() throws {
        let transcript = transcript([
            segment("First.", 0, 2, "S1"),
            segment("Second.", 2.2, 4, "S1"),
            segment("After a pause.", 6, 8, "S1"),
            segment("Reply.", 8.2, 9, "S2"),
        ])
        let turns = SpeakerTranscriptPresentation.turns(of: transcript)

        let paragraphs = SpeakerTranscriptPresentation.paragraphs(of: turns[0], in: transcript)

        XCTAssertEqual(paragraphs.map(\.text), ["First. Second.", "After a pause."])
        XCTAssertEqual(paragraphs.map(\.start), [0, 6])
        XCTAssertEqual(paragraphs.map(\.end), [4, 8])
        XCTAssertEqual(paragraphs.map(\.segmentRange), [0..<2, 2..<3])
        XCTAssertEqual(SpeakerTranscriptPresentation.paragraphs(of: turns[1], in: transcript).map(\.segmentRange), [3..<4])
    }

    func testVeryLongStretchWithoutPauseStillBreaks() {
        let sentence = String(repeating: "word ", count: 30).trimmingCharacters(in: .whitespaces) + "."
        let transcript = transcript((0..<6).map { segment(sentence, Double($0), Double($0) + 1, "S1") })
        let turn = SpeakerTranscriptPresentation.turns(of: transcript)[0]

        let paragraphs = SpeakerTranscriptPresentation.paragraphs(of: turn, in: transcript)

        // Each sentence has 150 characters; three reach the paragraph length.
        XCTAssertEqual(paragraphs.map(\.segmentRange), [0..<3, 3..<6])
    }

    func testSpokenTurnEndsWithTheTurnNotWithTheNextOne() {
        let turns = SpeakerTranscriptPresentation.turns(of: transcript([
            segment("A", 0, 2, "S1"),
            segment("B", 10, 12, "S2"),
        ]))

        XCTAssertEqual(SpeakerTranscriptPresentation.spokenTurn(in: turns, at: 1)?.speakerID, "S1")
        XCTAssertNil(SpeakerTranscriptPresentation.spokenTurn(in: turns, at: 5))
        XCTAssertEqual(SpeakerTranscriptPresentation.spokenTurn(in: turns, at: 10)?.speakerID, "S2")
    }

    // MARK: - Playback plan

    private var planTurns: [SpeakerTranscriptTurn] {
        SpeakerTranscriptPresentation.turns(of: transcript([
            segment("A", 1, 4, "S1"),
            segment("B", 4.5, 8, "S2"),
            segment("C", 20, 24, "S1"),
        ]))
    }

    func testWholeRecordingPlaysWithoutFilterOrSilenceSkipping() {
        XCTAssertEqual(
            SpeakerPlaybackPlan.ranges(turns: planTurns, audibleSpeakers: nil, skipsSilence: false, duration: 30),
            [0...30]
        )
    }

    func testSkippingSilenceJoinsCloseTurnsAndDropsLongGaps() {
        let ranges = SpeakerPlaybackPlan.ranges(turns: planTurns, audibleSpeakers: nil, skipsSilence: true, duration: 30)

        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges[0].lowerBound, 0.8, accuracy: 0.001)
        XCTAssertEqual(ranges[0].upperBound, 8.2, accuracy: 0.001)
        XCTAssertEqual(ranges[1].lowerBound, 19.8, accuracy: 0.001)
        XCTAssertEqual(ranges[1].upperBound, 24.2, accuracy: 0.001)
    }

    func testSoloPlaysOnlyThatSpeakersTurns() {
        let ranges = SpeakerPlaybackPlan.ranges(turns: planTurns, audibleSpeakers: ["S1"], skipsSilence: false, duration: 30)

        XCTAssertEqual(ranges.map { ($0.lowerBound * 10).rounded() / 10 }, [0.8, 19.8])
        XCTAssertEqual(ranges.map { ($0.upperBound * 10).rounded() / 10 }, [4.2, 24.2])
        XCTAssertTrue(SpeakerPlaybackPlan.ranges(turns: planTurns, audibleSpeakers: [], skipsSilence: false, duration: 30).isEmpty)
    }

    func testPositionJumpsToTheNextPlayedStretchAndEndsAfterTheLast() {
        let ranges: [ClosedRange<TimeInterval>] = [1...4, 20...24]

        XCTAssertEqual(SpeakerPlaybackPlan.position(from: 0, in: ranges), 1)
        XCTAssertEqual(SpeakerPlaybackPlan.position(from: 2, in: ranges), 2)
        XCTAssertEqual(SpeakerPlaybackPlan.position(from: 4, in: ranges), 20)
        XCTAssertEqual(SpeakerPlaybackPlan.position(from: 10, in: ranges), 20)
        XCTAssertNil(SpeakerPlaybackPlan.position(from: 24, in: ranges))
    }

    // MARK: - Names across detection runs

    func testNamesFollowTheVoiceToItsNewSpeakerNumber() {
        let old = transcript([segment("A", 0, 10, "S1"), segment("B", 10, 20, "S2")])
        var names = SpeakerNameTable(transcriptRevision: old.revision)
        names.setName("Anna", for: "S1")
        names.setName("Ben", for: "S2")
        // The new run splits Anna's time between two speakers, so Ben gets another number.
        let new = transcript([
            segment("A1", 0, 7, "S1"),
            segment("A2", 7, 10, "S2"),
            segment("B", 10, 20, "S3"),
        ])

        let carried = SpeakerCarryOver.names(from: old, names: names, to: new)

        XCTAssertEqual(carried.names?.transcriptRevision, new.revision)
        XCTAssertEqual(carried.names?.displayName(for: "S1"), "Anna")
        XCTAssertNil(carried.names?.displayName(for: "S2"))
        XCTAssertEqual(carried.names?.displayName(for: "S3"), "Ben")
        XCTAssertTrue(carried.lost.isEmpty)
    }

    func testNameIsLostWhenNoNewSpeakerIsMostlyThatVoice() {
        let old = transcript([segment("A", 0, 10, "S1"), segment("B", 10, 20, "S2")])
        var names = SpeakerNameTable(transcriptRevision: old.revision)
        names.setName("Anna", for: "S1")
        names.setName("Ben", for: "S2")
        let new = transcript([segment("All", 0, 20, "S1")])

        let carried = SpeakerCarryOver.names(from: old, names: names, to: new)

        XCTAssertNil(carried.names)
        XCTAssertEqual(carried.lost, ["Anna", "Ben"])
    }

    func testARejectedSuggestionIsKeptAcrossCorrectionsButNotSynced() throws {
        let revision = UUID()
        let profileID = UUID()
        var names = SpeakerNameTable(transcriptRevision: revision)
        names.setName("Anna", for: "S1")
        names.setName("Ben", for: "S3", profileID: profileID, isSuggestion: true)
        names.rejectSuggestion(for: "S1")
        XCTAssertEqual(names.displayName(for: "S1"), "Anna", "only suggestions can be rejected")

        names.rejectSuggestion(for: "S3")
        XCTAssertNil(names.displayName(for: "S3"))
        XCTAssertEqual(names.rejectedProfileIDs(for: "S3"), [profileID])
        XCTAssertTrue(names.hasSameNames(as: {
            var anna = SpeakerNameTable(transcriptRevision: revision)
            anna.setName("Anna", for: "S1")
            return anna
        }()), "a rejection is no name change")

        // A correction numbers S3 as S2; the rejection moves with it.
        let renumbered = names.renamingSpeakers(["S1": "S1", "S3": "S2"])
        XCTAssertEqual(renumbered.rejectedProfileIDs(for: "S2"), [profileID])
        XCTAssertTrue(renumbered.rejectedProfileIDs(for: "S3").isEmpty)
        XCTAssertTrue(names.renamingSpeakers(["S1": "S1"]).rejectedProfileIDs(for: "S3").isEmpty)

        // Stored on this device, older tables without rejections still read.
        let decoded = try JSONDecoder().decode(SpeakerNameTable.self, from: JSONEncoder().encode(names))
        XCTAssertEqual(decoded, names)
        let legacy = Data(#"{"transcriptRevision":"\#(revision.uuidString)","entries":[]}"#.utf8)
        XCTAssertTrue(try JSONDecoder().decode(SpeakerNameTable.self, from: legacy).rejected.isEmpty)
        var onlyRejected = SpeakerNameTable(transcriptRevision: revision)
        onlyRejected.setName("Ben", for: "S2", profileID: profileID, isSuggestion: true)
        onlyRejected.rejectSuggestion(for: "S2")
        XCTAssertFalse(onlyRejected.isEmpty, "the table is kept for its rejection")

        // Sync carries names only.
        let wire = UserDataSyncHistorySpeakersV1(
            recordID: UUID(),
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            transcriptRevision: revision,
            table: names
        )
        let json = String(decoding: try JSONEncoder().encode(wire), as: UTF8.self)
        XCTAssertFalse(json.contains(profileID.uuidString))
        XCTAssertFalse(json.contains("rejected"))
    }

    // MARK: - Text edits

    func testEditingAParagraphReplacesItsSegmentsAndKeepsTimesAndSpeaker() {
        let original = transcript([
            segment("Helo.", 0, 1, "S1"),
            segment("Wrold.", 1, 2, "S1"),
            segment("Reply.", 2, 3, "S2"),
        ])

        let edited = original.replacingText(ofSegmentsIn: 0..<2, with: "  Hello. World. ")

        XCTAssertEqual(edited.revision, original.revision)
        XCTAssertEqual(edited.segments.map(\.text), ["Hello. World.", "Reply."])
        XCTAssertEqual(edited.segments[0].start, 0)
        XCTAssertEqual(edited.segments[0].end, 2)
        XCTAssertEqual(edited.segments[0].speakerID, "S1")
        XCTAssertEqual(edited.joinedText, "Hello. World. Reply.")
        XCTAssertEqual(original.replacingText(ofSegmentsIn: 0..<2, with: " ").segments.map(\.text), ["Reply."])
    }

    // MARK: - Export

    /// The default name of the unnamed second speaker in the app's language.
    private var unnamed: String { SpeakerTranscriptPresentation.defaultName(for: "S2") }

    private var exportTranscript: SpeakerTranscript {
        transcript([segment("Good morning.", 0, 1.5, "S1"), segment("Morning.", 65, 66.25, "S2")])
    }

    /// The name field offers the meeting's attendees first, then people and earlier
    /// names, each once, without declined attendees or names other speakers have.
    func testNameCandidatesOfferTheMeetingFirst() {
        func attendee(
            _ name: String?, _ email: String, _ status: CalendarMeetingParticipantStatus = .accepted, isMe: Bool = false
        ) -> CalendarMeetingParticipant {
            CalendarMeetingParticipant(name: name, emailAddress: email, status: status, isCurrentUser: isMe)
        }
        let organizer = attendee("Kim Lee", "kim@example.com")
        let attendees = [
            attendee("Kim Lee", "kim@example.com"),
            attendee(nil, "ben.okafor@example.com"),
            attendee("Dana", "dana@example.com", .declined),
            attendee("Yuri", "yuri@example.com", isMe: true),
            attendee("Anna", "anna@example.com"),
        ]

        let all = SpeakerNameCandidate.candidates(
            organizer: organizer, attendees: attendees, people: ["Ben Okafor", "Chris"],
            earlierNames: ["chris", "Eve"], ownName: "Me", taken: ["Anna"]
        )
        XCTAssertEqual(all.map(\.name), ["Kim Lee", "Ben Okafor", "Me", "Chris", "Eve"])
        XCTAssertEqual(all.map(\.source), [.meeting, .meeting, .meeting, .person, .earlierRecording])

        // Typing keeps names or addresses that contain it; the user's own entry needs an own name.
        let typed = SpeakerNameCandidate.candidates(
            organizer: nil, attendees: attendees, people: ["Benedikt"], earlierNames: [],
            ownName: nil, taken: [], matching: "ben"
        )
        XCTAssertEqual(typed.map(\.name), ["Ben Okafor", "Benedikt"])
        let byAddress = SpeakerNameCandidate.candidates(
            organizer: nil, attendees: attendees, people: [], earlierNames: [],
            ownName: nil, taken: [], matching: "kim@"
        )
        XCTAssertEqual(byAddress.map(\.name), ["Kim Lee"])
    }

    func testPlainTextAndMarkdownExportUseNamesAndTimes() {
        let transcript = exportTranscript
        var names = SpeakerNameTable(transcriptRevision: transcript.revision)
        names.setName("Anna", for: "S1")

        XCTAssertEqual(
            SpeakerTranscriptExporter.content(of: transcript, names: names, title: "Meeting", format: .plainText),
            "[0:00] Anna: Good morning.\n\n[1:05] \(unnamed): Morning."
        )
        XCTAssertEqual(
            SpeakerTranscriptExporter.content(of: transcript, names: names, title: "Meeting", format: .markdown),
            "# Meeting\n\n**Anna** (0:00)\n\nGood morning.\n\n**\(unnamed)** (1:05)\n\nMorning."
        )
    }

    func testSubtitleExportPrefixesEachCueWithTheSpeaker() {
        let transcript = exportTranscript
        var names = SpeakerNameTable(transcriptRevision: transcript.revision)
        names.setName("Anna", for: "S1")

        let srt = SpeakerTranscriptExporter.content(of: transcript, names: names, title: nil, format: .srt)
        let vtt = SpeakerTranscriptExporter.content(of: transcript, names: names, title: nil, format: .vtt)

        XCTAssertEqual(
            srt,
            "1\n00:00:00,000 --> 00:00:01,500\nAnna: Good morning.\n\n2\n00:01:05,000 --> 00:01:06,250\n\(unnamed): Morning."
        )
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n1\n00:00:00.000 --> 00:00:01.500\nAnna: Good morning."))
    }

    func testJSONExportListsSpeakersAndSegments() throws {
        let transcript = exportTranscript
        var names = SpeakerNameTable(transcriptRevision: transcript.revision)
        names.setName("Anna", for: "S1")

        let json = SpeakerTranscriptExporter.content(of: transcript, names: names, title: "Meeting", format: .json)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let speakers = try XCTUnwrap(object["speakers"] as? [[String: String]])
        let segments = try XCTUnwrap(object["segments"] as? [[String: Any]])

        XCTAssertEqual(object["title"] as? String, "Meeting")
        XCTAssertEqual(speakers, [["id": "S1", "name": "Anna"], ["id": "S2", "name": unnamed]])
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[1]["speaker"] as? String, "S2")
        XCTAssertEqual(segments[1]["start"] as? Double, 65)
    }
}

final class SpeakerWordAlignmentTests: XCTestCase {
    private func words(_ text: String, from start: TimeInterval, step: TimeInterval = 0.5) -> [TranscriptionWord] {
        text.split(separator: " ").enumerated().map { index, word in
            TranscriptionWord(text: String(word), start: start + Double(index) * step, end: start + Double(index) * step + step - 0.05)
        }
    }

    func testSentenceIsSplitWhereTheSpeakerChangesBetweenWords() {
        let sentence = SpeakerTranscriptSegment(text: "Shall we start now? Yes, let us begin.", start: 0, end: 4)
        let turns = [
            SpeakerTurn(speakerID: "S1", start: 0, end: 2),
            SpeakerTurn(speakerID: "S2", start: 2, end: 4),
        ]

        let segments = SpeakerAlignment.segments(
            sentences: [sentence],
            words: words(sentence.text, from: 0),
            turns: turns
        )

        XCTAssertEqual(segments.map(\.text), ["Shall we start now?", "Yes, let us begin."])
        XCTAssertEqual(segments.map(\.speakerID), ["S1", "S2"])
        XCTAssertEqual(segments[0].start, 0)
        XCTAssertEqual(segments[1].start, 2)
        XCTAssertEqual(segments[1].end, 4)
    }

    func testSingleStrayWordDoesNotSplitASentence() {
        let sentence = SpeakerTranscriptSegment(text: "One two three four five six", start: 0, end: 3)
        let turns = [
            SpeakerTurn(speakerID: "S1", start: 0, end: 1.5),
            SpeakerTurn(speakerID: "S2", start: 1.5, end: 2),
            SpeakerTurn(speakerID: "S1", start: 2, end: 3),
        ]

        let segments = SpeakerAlignment.segments(sentences: [sentence], words: words(sentence.text, from: 0), turns: turns)

        XCTAssertEqual(segments.map(\.text), ["One two three four five six"])
        XCTAssertEqual(segments.map(\.speakerID), ["S1"])
    }

    func testSentencesStaySeparateSegmentsForParagraphs() {
        let sentences = [
            SpeakerTranscriptSegment(text: "First sentence here.", start: 0, end: 1.5),
            SpeakerTranscriptSegment(text: "Second sentence here.", start: 1.5, end: 3),
        ]
        let turns = [SpeakerTurn(speakerID: "S1", start: 0, end: 3)]
        let allWords = words(sentences[0].text, from: 0) + words(sentences[1].text, from: 1.5)

        let segments = SpeakerAlignment.segments(sentences: sentences, words: allWords, turns: turns)

        XCTAssertEqual(segments.map(\.text), sentences.map(\.text))
        XCTAssertEqual(segments.map(\.speakerID), ["S1", "S1"])
    }

    func testWithoutWordsWholeSentencesAreAssigned() {
        let sentence = SpeakerTranscriptSegment(text: "Shall we start now? Yes, let us begin.", start: 0, end: 4)
        let turns = [
            SpeakerTurn(speakerID: "S1", start: 0, end: 2.5),
            SpeakerTurn(speakerID: "S2", start: 2.5, end: 4),
        ]

        let segments = SpeakerAlignment.segments(sentences: [sentence], words: [], turns: turns)

        XCTAssertEqual(segments.map(\.text), [sentence.text])
        XCTAssertEqual(segments.map(\.speakerID), ["S1"])
    }
}

@MainActor
final class SpeakerWorkspaceModelTests: XCTestCase {
    private var directory: URL!
    private var history: HistoryService!
    private let recordID = UUID()

    override func setUp() async throws {
        directory = try TestSupport.makeTemporaryDirectory()
        history = HistoryService(appSupportDirectory: directory)
    }

    override func tearDown() async throws {
        history = nil
        TestSupport.remove(directory)
    }

    private func makeModel(
        words: [TranscriptionWord] = [],
        ownSpeech: [ClosedRange<TimeInterval>] = [],
        defaults: UserDefaults = .standard
    ) throws -> SpeakerWorkspaceModel {
        try SpeakerAudioWriter.writeAAC(
            samples: [Float](repeating: 0, count: 16_000),
            to: history.speakerAudioFileURL(forRecordID: recordID)
        )
        let transcript = SpeakerTranscript(source: .localDiarizer, segments: [
            SpeakerTranscriptSegment(text: "Good morning everyone.", start: 0, end: 2, speakerID: "S1"),
            SpeakerTranscriptSegment(text: "Shall we start now? Yes, let us begin.", start: 2, end: 6, speakerID: "S1"),
            SpeakerTranscriptSegment(text: "Fine.", start: 6, end: 7, speakerID: "S2"),
        ])
        XCTAssertTrue(history.addSpeakerRecord(
            id: recordID,
            text: transcript.joinedText,
            title: "Meeting",
            source: .recorder,
            durationSeconds: 7,
            language: "en",
            engineUsed: "test",
            timedText: [],
            granularity: .segment,
            words: words,
            ownSpeech: ownSpeech,
            transcript: transcript
        ))
        history.setSpeakerName("Anna", for: "S1", inRecordID: recordID)
        return SpeakerWorkspaceModel(recordID: recordID, historyService: history, defaults: defaults)
    }

    func testRevealingATimeAsksForItsParagraphEachTimeAndClearsTheFilter() throws {
        let model = try makeModel()
        model.filteredSpeaker = "S2"

        model.reveal(at: 6.5)
        let first = try XCTUnwrap(model.revealRequest)
        XCTAssertEqual(model.rows.first { $0.id == first.paragraphID }?.paragraph.speakerID, "S2")
        XCTAssertNil(model.filteredSpeaker)
        XCTAssertFalse(model.playback.isPlaying)

        // The same passage again is a new request, so the view scrolls again.
        model.didReveal(first)
        XCTAssertNil(model.revealRequest)
        model.reveal(at: 6.5)
        XCTAssertNotEqual(model.revealRequest, first)
        XCTAssertEqual(model.revealRequest?.paragraphID, first.paragraphID)
    }

    func testAssignMergeAndEditAreStoredAndUndone() throws {
        let model = try makeModel()
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false

        undoManager.beginUndoGrouping()
        model.assign(turns: [1], to: "S1", undoManager: undoManager)
        undoManager.endUndoGrouping()
        XCTAssertEqual(model.speakerIDs, ["S1"])
        XCTAssertEqual(history.record(withID: recordID)?.speakerTranscript?.speakerIDs, ["S1"])

        undoManager.undo()
        XCTAssertEqual(model.speakerIDs, ["S1", "S2"])
        XCTAssertEqual(model.name(of: "S1"), "Anna")

        undoManager.beginUndoGrouping()
        model.edit(model.rows[0].paragraph, text: "Good morning, everyone. Shall we start? Yes.", undoManager: undoManager)
        undoManager.endUndoGrouping()
        XCTAssertEqual(history.record(withID: recordID)?.finalText, "Good morning, everyone. Shall we start? Yes. Fine.")

        undoManager.undo()
        XCTAssertEqual(
            history.record(withID: recordID)?.finalText,
            "Good morning everyone. Shall we start now? Yes, let us begin. Fine."
        )

        undoManager.beginUndoGrouping()
        model.merge("S2", into: "S1", undoManager: undoManager)
        undoManager.endUndoGrouping()
        XCTAssertEqual(model.turns.count, 1)
        XCTAssertEqual(model.name(of: "S1"), "Anna")
    }

    func testSplitAtAPositionCutsBeforeTheWordSpokenThere() throws {
        let sentence = "Shall we start now? Yes, let us begin."
        let words = sentence.split(separator: " ").enumerated().map { index, word in
            TranscriptionWord(text: String(word), start: 2 + Double(index) * 0.5, end: 2.45 + Double(index) * 0.5)
        }
        let model = try makeModel(words: words)

        // 4.1 s is inside "Yes," (4.0–4.45), the fifth word.
        model.split(at: 4.1, to: nil, undoManager: nil)

        let transcript = try XCTUnwrap(history.record(withID: recordID)?.speakerTranscript)
        XCTAssertEqual(transcript.segments.map(\.text), [
            "Good morning everyone.", "Shall we start now?", "Yes, let us begin.", "Fine.",
        ])
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S1", "S2", "S3"])
        XCTAssertEqual(model.name(of: "S1"), "Anna")
    }

    func testSplitWithoutWordTimingCutsAtAWordByTextPosition() throws {
        let model = try makeModel()

        model.split(at: 4.1, to: "S2", undoManager: nil)

        let transcript = try XCTUnwrap(history.record(withID: recordID)?.speakerTranscript)
        XCTAssertEqual(transcript.segments.count, 4)
        XCTAssertEqual(transcript.segments.map(\.speakerID), ["S1", "S1", "S2", "S2"])
        XCTAssertEqual(
            transcript.segments[1].text + " " + transcript.segments[2].text,
            "Shall we start now? Yes, let us begin."
        )
        XCTAssertFalse(transcript.segments[2].text.hasPrefix(" "))
    }

    func testSoloAndMuteDecideWhichSpeakersAreAudible() throws {
        let model = try makeModel()

        model.toggleSolo("S2")
        XCTAssertFalse(model.isAudible("S1"))
        XCTAssertTrue(model.isAudible("S2"))

        model.toggleMute("S2")
        XCTAssertTrue(model.soloedSpeakers.isEmpty)
        XCTAssertTrue(model.isAudible("S1"))
        XCTAssertFalse(model.isAudible("S2"))

        model.toggleMute("S1")
        // Everyone muted plays all rather than nothing.
        XCTAssertTrue(model.isAudible("S1"))
    }

    func testMergingKeepsASuggestedNameASuggestion() throws {
        let model = try makeModel()
        history.setSpeakerName("", for: "S1", inRecordID: recordID)
        history.setSpeakerName("Guess", for: "S2", profileID: UUID(), isSuggestion: true, inRecordID: recordID)
        model.reload()

        model.merge("S2", into: "S1", undoManager: nil)

        let names = try XCTUnwrap(history.record(withID: recordID)?.speakerNames)
        XCTAssertEqual(names.displayName(for: "S1"), "Guess")
        XCTAssertTrue(names.isSuggestion(for: "S1"))
    }

    func testAnEditThatRemovesAllTextIsRejected() throws {
        _ = try makeModel()
        let transcript = try XCTUnwrap(history.record(withID: recordID)?.speakerTranscript)
        let emptied = transcript.replacingText(ofSegmentsIn: 0..<transcript.segments.count, with: " ")

        XCTAssertFalse(history.updateSpeakerTranscript(emptied, names: nil, forRecordID: recordID, updatesText: true))

        let record = try XCTUnwrap(history.record(withID: recordID))
        XCTAssertEqual(record.speakerTranscript, transcript)
        XCTAssertEqual(record.finalText, "Good morning everyone. Shall we start now? Yes, let us begin. Fine.")
    }

    func testSpeakerNamedAsTheUserIsOwnSpeech() throws {
        let model = try makeModel()
        XCTAssertFalse(model.isOwnSpeaker("S1"))
        XCTAssertFalse(model.isOwnSpeaker("S2"))

        let me = String(localized: "speakers.me")
        history.setSpeakerName(" \(me.lowercased()) ", for: "S2", inRecordID: recordID)
        model.reload()

        XCTAssertTrue(model.isOwnSpeaker("S2"))
        XCTAssertFalse(model.isOwnSpeaker("S1"))
    }

    /// The Recorder's `is_me` follows the Speakers view, also without a microphone
    /// channel, but a name a voice profile only suggested does not count.
    func testRecorderPayloadMarksTheSpeakerNamedAsTheUser() throws {
        _ = try makeModel()
        let me = String(localized: "speakers.me")
        history.setSpeakerName(me, for: "S1", profileID: UUID(), isSuggestion: true, inRecordID: recordID)
        history.setSpeakerName(me, for: "S2", inRecordID: recordID)
        let payload = RecorderTranscriptReadyPayload(
            recordingID: UUID(),
            completedAt: Date(),
            text: "Good morning everyone. Shall we start now? Yes, let us begin. Fine.",
            audioFilePath: "/tmp/a.m4a",
            transcriptFilePath: "/tmp/a.txt"
        )

        let result = RecorderSpeakerSnapshot.adding(history.record(withID: recordID), to: payload)

        XCTAssertEqual(result.speakers?.map(\.id), ["S1", "S2"])
        XCTAssertEqual(result.speakers?.map(\.isMe), [false, true])
    }

    /// A new transcription of a Recorder recording keeps its earlier speaker record,
    /// so the completion of the new text gets no speakers from the earlier one.
    func testRecorderPayloadOfANewTranscriptionLeavesOutTheEarlierSpeakers() throws {
        _ = try makeModel()
        func payload(_ text: String) -> RecorderTranscriptReadyPayload {
            RecorderTranscriptReadyPayload(
                recordingID: UUID(),
                text: text,
                audioFilePath: "/tmp/a.m4a",
                transcriptFilePath: "/tmp/a.txt"
            )
        }
        let record = history.record(withID: recordID)

        let newText = RecorderSpeakerSnapshot.adding(record, to: payload("Good morning, everyone. Shall we begin?"))
        XCTAssertNil(newText.speakerState)
        XCTAssertNil(newText.speakers)
        XCTAssertNil(newText.speakerSegments)

        let sameText = RecorderSpeakerSnapshot.adding(record, to: payload("Good morning everyone. Shall we start now? Yes, let us begin. Fine."))
        XCTAssertEqual(sameText.speakerState, "ready")
        XCTAssertEqual(sameText.speakerSegments?.count, 3)
    }

    /// Issue #2211: a text edited in History replaces the engine's text of a Recorder
    /// completion, also for a recording without speakers. History trims the text it
    /// saves, which is no edit.
    func testRecorderPayloadCarriesTheTextEditedInHistory() throws {
        let recordingID = UUID()
        let id = try XCTUnwrap(history.saveRecorderTranscript(RecorderTranscript(
            recordingID: recordingID,
            text: "Hello there. ",
            title: "Standup",
            recordedAt: nil,
            durationSeconds: 3
        )))
        let payload = RecorderTranscriptReadyPayload(
            recordingID: recordingID,
            text: "Hello there. ",
            audioFilePath: "/tmp/a.m4a",
            transcriptFilePath: "/tmp/a.txt"
        )
        XCTAssertEqual(RecorderSpeakerSnapshot.adding(history.record(withID: id), to: payload), payload)

        history.updateRecord(try XCTUnwrap(history.record(withID: id)), finalText: "Hello there, Anna.")

        let edited = RecorderSpeakerSnapshot.adding(history.record(withID: id), to: payload)
        XCTAssertEqual(edited.text, "Hello there, Anna.")
        XCTAssertEqual(edited.completionID, payload.completionID)
        XCTAssertNil(edited.speakerState)
    }

    /// A workflow's output, such as a translation, stays in History; the recording's
    /// files and plugins keep the transcribed text.
    func testRecorderPayloadKeepsTheTranscribedTextOfAWorkflowsOutput() throws {
        let recordingID = UUID()
        let id = try XCTUnwrap(history.saveRecorderTranscript(RecorderTranscript(
            recordingID: recordingID,
            text: "good morning hello again",
            title: "Standup",
            recordedAt: nil,
            durationSeconds: 3
        )))
        let payload = RecorderTranscriptReadyPayload(
            recordingID: recordingID,
            text: "good morning hello again",
            audioFilePath: "/tmp/a.m4a",
            transcriptFilePath: "/tmp/a.txt"
        )
        let record = try XCTUnwrap(history.record(withID: id))
        record.pipelineStepList = ["Translate to German"]
        history.updateRecord(record, finalText: "Guten Morgen. Hallo nochmal.")

        let translated = RecorderSpeakerSnapshot.adding(history.record(withID: id), to: payload)
        XCTAssertEqual(translated.text, "good morning hello again")
    }

    /// The turns of a workflow-backed recording hold the transcribed words, and a
    /// paragraph edit of them reaches plugins in the text as well as the segments.
    func testRecorderPayloadOfAWorkflowsOutputCarriesAParagraphEditOfTheTurns() throws {
        let recordingID = UUID()
        let id = UUID()
        let transcript = SpeakerTranscript(source: .localDiarizer, segments: [
            SpeakerTranscriptSegment(text: "Good morning.", start: 0, end: 1, speakerID: "S1"),
            SpeakerTranscriptSegment(text: "Hello again.", start: 1, end: 2, speakerID: "S2"),
        ])
        XCTAssertTrue(history.addSpeakerRecord(
            id: id,
            text: transcript.joinedText,
            title: "Standup",
            source: .recorder,
            durationSeconds: 2,
            language: "en",
            engineUsed: "test",
            timedText: [],
            granularity: .segment,
            recorderRecordingID: recordingID,
            transcript: transcript
        ))
        let payload = RecorderTranscriptReadyPayload(
            recordingID: recordingID,
            text: "Good morning. Hello again.",
            audioFilePath: "/tmp/a.m4a",
            transcriptFilePath: "/tmp/a.txt"
        )
        let record = try XCTUnwrap(history.record(withID: id))
        record.pipelineStepList = ["Translate to German"]
        history.updateRecord(record, finalText: "Guten Morgen. Hallo nochmal.")
        XCTAssertEqual(
            RecorderSpeakerSnapshot.adding(history.record(withID: id), to: payload).text,
            "Good morning. Hello again."
        )

        XCTAssertTrue(history.updateSpeakerTranscript(
            transcript.replacingText(ofSegmentsIn: 0..<1, with: "Good morning, Anna."),
            names: nil,
            forRecordID: id,
            updatesText: true
        ))
        let edited = RecorderSpeakerSnapshot.adding(history.record(withID: id), to: payload)
        XCTAssertEqual(edited.text, "Good morning, Anna. Hello again.")
        XCTAssertEqual(edited.speakerSegments?.map(\.text), ["Good morning, Anna.", "Hello again."])
    }

    /// With speakers, the files show the turns, so the text plugins get is theirs and
    /// never words the files do not show.
    func testRecorderPayloadWithSpeakersCarriesTheTextOfTheTurns() throws {
        let recordingID = UUID()
        let id = UUID()
        let transcript = SpeakerTranscript(source: .localDiarizer, segments: [
            SpeakerTranscriptSegment(text: "Hello there.", start: 0, end: 1, speakerID: "S1"),
            SpeakerTranscriptSegment(text: "Hi.", start: 1, end: 2, speakerID: "S2"),
        ])
        XCTAssertTrue(history.addSpeakerRecord(
            id: id,
            text: transcript.joinedText,
            title: "Standup",
            source: .recorder,
            durationSeconds: 2,
            language: "en",
            engineUsed: "test",
            timedText: [],
            granularity: .segment,
            recorderRecordingID: recordingID,
            transcript: transcript
        ))
        let payload = RecorderTranscriptReadyPayload(
            recordingID: recordingID,
            text: "Hello there. Hi.",
            audioFilePath: "/tmp/a.m4a",
            transcriptFilePath: "/tmp/a.txt"
        )
        XCTAssertEqual(RecorderSpeakerSnapshot.adding(history.record(withID: id), to: payload).text, "Hello there. Hi.")

        // A paragraph edit changes the turns and the text alike.
        XCTAssertTrue(history.updateSpeakerTranscript(
            transcript.replacingText(ofSegmentsIn: 0..<1, with: "Hello there, Anna."),
            names: nil,
            forRecordID: id,
            updatesText: true
        ))
        let paragraph = RecorderSpeakerSnapshot.adding(history.record(withID: id), to: payload)
        XCTAssertEqual(paragraph.text, "Hello there, Anna. Hi.")
        XCTAssertEqual(paragraph.speakerSegments?.map(\.text), ["Hello there, Anna.", "Hi."])

        // A text that no longer matches the turns, such as one edited as a whole after
        // they were found, leaves the payload with the turns' wording.
        history.updateRecord(try XCTUnwrap(history.record(withID: id)), finalText: "Something else entirely.")
        let whole = RecorderSpeakerSnapshot.adding(history.record(withID: id), to: payload)
        XCTAssertEqual(whole.text, "Hello there, Anna. Hi.")
        XCTAssertEqual(whole.speakerState, SpeakerTranscriptState.ready.rawValue)
        XCTAssertEqual(whole.speakerSegments?.map(\.text), ["Hello there, Anna.", "Hi."])
    }

    /// Renaming the microphone speaker names the user in later recordings too;
    /// "Me" goes back to the default.
    func testRenamingTheMicrophoneSpeakerKeepsTheNameForNewRecordings() throws {
        let suite = "SpeakerOwnName-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try makeModel(ownSpeech: [5.9...7], defaults: defaults)
        XCTAssertTrue(model.isMicrophoneSpeaker("S2"))
        XCTAssertEqual(SpeakerOwnName.current(defaults: defaults), SpeakerOwnName.defaultName)

        model.rename("S1", to: "Bob", undoManager: nil)
        XCTAssertEqual(SpeakerOwnName.current(defaults: defaults), SpeakerOwnName.defaultName, "Other speakers don't name the user")

        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        model.rename("S2", to: " Yuri Vos ", undoManager: undoManager)
        undoManager.endUndoGrouping()
        XCTAssertEqual(SpeakerOwnName.current(defaults: defaults), "Yuri Vos")
        XCTAssertTrue(SpeakerOwnName.isOwnName("yuri vos", defaults: defaults))

        undoManager.undo()
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.speakerOwnName), "Undo also restores the earlier name")
        undoManager.redo()
        XCTAssertEqual(SpeakerOwnName.current(defaults: defaults), "Yuri Vos")

        model.rename("S2", to: SpeakerOwnName.defaultName, undoManager: nil)
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.speakerOwnName))

        // "Me" again resets the name even where this recording already says "Me".
        SpeakerOwnName.store("Yuri Vos", defaults: defaults)
        model.rename("S2", to: SpeakerOwnName.defaultName, undoManager: nil)
        XCTAssertNil(defaults.string(forKey: UserDefaultsKeys.speakerOwnName))
    }

    func testSpeakerOnTheMicrophoneIsOwnSpeechWhateverItsName() {
        let turns = [
            SpeakerTranscriptTurn(index: 0, speakerID: "S1", start: 0, end: 6, text: "", segmentRange: 0..<2),
            SpeakerTranscriptTurn(index: 1, speakerID: "S2", start: 6, end: 7, text: "", segmentRange: 2..<3),
        ]
        XCTAssertEqual(SpeakerWorkspaceModel.microphoneSpeaker(of: turns, ownSpeech: [5.9...7]), "S2")
        XCTAssertNil(SpeakerWorkspaceModel.microphoneSpeaker(of: turns, ownSpeech: []))
        XCTAssertNil(SpeakerWorkspaceModel.microphoneSpeaker(of: turns, ownSpeech: [0...1]), "a short overlap is no own speech")
    }

    /// Own speech holds the user's short replies too. Under another speaker's
    /// long turns they add up to more than the user's own turn.
    func testShortRepliesUnderAnotherSpeakerKeepTheMicrophoneSpeaker() {
        let turns = [
            SpeakerTranscriptTurn(index: 0, speakerID: "S1", start: 0, end: 1, text: "", segmentRange: 0..<1),
            SpeakerTranscriptTurn(index: 1, speakerID: "S2", start: 2, end: 12, text: "", segmentRange: 1..<2),
        ]

        XCTAssertEqual(SpeakerWorkspaceModel.microphoneSpeaker(of: turns, ownSpeech: [0...1, 3...3.7, 6...6.7]), "S1")
    }

    /// Without music, a reply under another speaker's turn doesn't make that
    /// speaker the user also when no speaker is mostly on the microphone.
    func testAReplyAloneDoesNotMakeItsSpeakerTheMicrophoneSpeaker() {
        let turns = [
            SpeakerTranscriptTurn(index: 0, speakerID: "S1", start: 0, end: 4, text: "", segmentRange: 0..<1),
            SpeakerTranscriptTurn(index: 1, speakerID: "S2", start: 5, end: 6, text: "", segmentRange: 1..<2),
        ]

        XCTAssertNil(SpeakerWorkspaceModel.microphoneSpeaker(
            of: turns,
            ownSpeech: [0...1.8, 5.1...5.9],
            othersSpeech: [5...6]
        ))
    }

    /// A reply under another speaker's short turn is left out, as when the
    /// speakers were detected, also when it is longer than everything the
    /// user says.
    func testAReplyUnderAShortTurnDoesNotMakeItsSpeakerTheMicrophoneSpeaker() {
        let turns = [
            SpeakerTranscriptTurn(index: 0, speakerID: "S1", start: 0, end: 0.5, text: "", segmentRange: 0..<1),
            SpeakerTranscriptTurn(index: 1, speakerID: "S2", start: 3, end: 4, text: "", segmentRange: 1..<2),
        ]

        XCTAssertEqual(
            SpeakerWorkspaceModel.microphoneSpeaker(of: turns, ownSpeech: [0...0.5, 3.1...3.9], othersSpeech: [3...4]),
            "S1"
        )
    }
}

final class SpeakerTimedWordsTests: XCTestCase {
    private func paragraph(_ text: String, start: TimeInterval, end: TimeInterval) -> SpeakerParagraph {
        SpeakerParagraph(turnIndex: 0, speakerID: "S1", start: start, end: end, text: text, segmentRange: 0..<1)
    }

    func testWordsOfAnotherEngineGiveTheirTimesDespiteCaseAndPunctuation() {
        let paragraph = paragraph("herzlich willkommen bei welt tv", start: 0, end: 20)
        let words = [
            TranscriptionWord(text: "Herzlich", start: 11.0, end: 11.5),
            TranscriptionWord(text: "willkommen", start: 11.7, end: 12.2),
            TranscriptionWord(text: "bei", start: 16.0, end: 16.1),
            TranscriptionWord(text: "Welt", start: 16.2, end: 16.4),
            TranscriptionWord(text: "TV.", start: 16.5, end: 16.9),
        ]

        let timed = SpeakerTranscriptPresentation.timedWords(of: paragraph, segments: [], words: words)

        XCTAssertEqual(timed.map(\.text), ["herzlich", "willkommen", "bei", "welt", "tv"])
        XCTAssertEqual(timed.map(\.start), [11.0, 11.7, 16.0, 16.2, 16.5])
    }

    func testWordsTheOtherEngineHeardDifferentlyAreSpreadBetweenTheirNeighbours() {
        // "vier" was heard as "4" and "dem" is missing: both lie between "unter" and "Kolumnisten".
        let paragraph = paragraph("unter vier dem Kolumnisten Talk", start: 10, end: 20)
        let words = [
            TranscriptionWord(text: "Unter", start: 13.0, end: 13.3),
            TranscriptionWord(text: "4", start: 14.0, end: 14.1),
            TranscriptionWord(text: "Kolumnisten", start: 16.0, end: 16.6),
            TranscriptionWord(text: "Talk", start: 17.0, end: 17.3),
        ]

        let timed = SpeakerTranscriptPresentation.timedWords(of: paragraph, segments: [], words: words)

        XCTAssertEqual(timed.map(\.start), [13.0, 14.0, 15.0, 16.0, 17.0])
    }

    func testARepeatedWordDoesNotPullLaterWordsBackToTheStart() {
        let paragraph = paragraph("die Reform und die Wahl", start: 0, end: 10)
        let words = [
            TranscriptionWord(text: "Reform", start: 2, end: 2.5),
            TranscriptionWord(text: "und", start: 3, end: 3.2),
            TranscriptionWord(text: "die", start: 4, end: 4.2),
            TranscriptionWord(text: "Wahl", start: 5, end: 5.5),
        ]

        let timed = SpeakerTranscriptPresentation.timedWords(of: paragraph, segments: [], words: words)

        XCTAssertEqual(Array(timed.map(\.start).dropFirst()), [2, 3, 4, 5])
        XCTAssertLessThanOrEqual(timed[0].start, 2)
    }

    func testWithoutWordTimingTimesAreSpreadOverEachSegment() {
        let segments = [
            SpeakerTranscriptSegment(text: "eins zwei", start: 0, end: 2, speakerID: "S1"),
            SpeakerTranscriptSegment(text: "drei vier", start: 10, end: 12, speakerID: "S1"),
        ]
        let paragraph = SpeakerParagraph(
            turnIndex: 0, speakerID: "S1", start: 0, end: 12, text: "eins zwei drei vier", segmentRange: 0..<2
        )

        let timed = SpeakerTranscriptPresentation.timedWords(of: paragraph, segments: segments, words: [])

        XCTAssertEqual(timed.map(\.text), ["eins", "zwei", "drei", "vier"])
        XCTAssertEqual(timed[0].start, 0, accuracy: 0.01)
        XCTAssertEqual(timed[2].start, 10, accuracy: 0.01)
        XCTAssertGreaterThan(timed[3].start, 10)
    }

    private func timing(_ words: [TranscriptionWord], duration: TimeInterval) -> TranscriptionResult {
        TranscriptionResult(
            text: words.map(\.text).joined(),
            detectedLanguage: "ja",
            duration: duration,
            processingTime: 0.1,
            engineUsed: "test",
            segments: [],
            words: words
        )
    }

    /// Issue #1558: a timing pass must time the saved sentences of text
    /// without spaces between words instead of replacing them.
    func testSentencesWithoutSpacesKeepTheSavedTextAndTakeTheTimesOfTheirWords() {
        let text = "おはようございます。今日は会議を始めましょう。"
        // The pass hears the last word differently.
        let words = [
            TranscriptionWord(text: "おはよう", start: 0.2, end: 0.6),
            TranscriptionWord(text: "ございます", start: 0.6, end: 1.2),
            TranscriptionWord(text: "今日", start: 1.6, end: 1.9),
            TranscriptionWord(text: "は", start: 1.9, end: 2.0),
            TranscriptionWord(text: "会議", start: 2.0, end: 2.4),
            TranscriptionWord(text: "を", start: 2.4, end: 2.5),
            TranscriptionWord(text: "始めよう", start: 2.5, end: 3.0),
        ]

        let sentences = SpeakerTranscriptPresentation.timedSentences(
            of: text,
            duration: 3.5,
            timing: timing(words, duration: 3.5)
        )

        XCTAssertEqual(sentences.map(\.text), ["おはようございます。", "今日は会議を始めましょう。"])
        XCTAssertEqual(sentences.map(\.start), [0.2, 1.6])
        XCTAssertEqual(sentences.map(\.end), [1.6, 3.5])
        XCTAssertEqual(sentences.map(\.utf16Location), [0, 10])
    }

    func testASentenceWithoutATimedWordIsPlacedBetweenItsNeighbours() {
        let text = "一つ目。二つ目。三つ目。"
        let words = [
            TranscriptionWord(text: "一つ目", start: 1, end: 2),
            TranscriptionWord(text: "三つ目", start: 7, end: 8),
        ]

        let sentences = SpeakerTranscriptPresentation.timedSentences(
            of: text,
            duration: 9,
            timing: timing(words, duration: 9)
        )

        XCTAssertEqual(sentences.map(\.text), ["一つ目。", "二つ目。", "三つ目。"])
        XCTAssertEqual(sentences.map(\.start), [1, 4, 7])
        XCTAssertEqual(sentences.last?.end, 9)
    }

    func testASingleWordIsOneSentenceFromItsTime() {
        let sentences = SpeakerTranscriptPresentation.timedSentences(
            of: "Hello.",
            duration: 2,
            timing: timing([TranscriptionWord(text: "hello", start: 0.4, end: 0.9)], duration: 2)
        )

        XCTAssertEqual(sentences, [
            TimedTextEntry(text: "Hello.", start: 0.4, end: 2, utf16Location: 0, utf16Length: 6),
        ])
    }
}
