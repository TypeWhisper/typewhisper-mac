import AppKit
import Combine
import Foundation
import TypeWhisperModuleKit
import TypeWhisperPluginSDK

/// State of the speaker workspace of one History record: the transcript by
/// speaker, what is selected, which speakers play, and the corrections with
/// undo. Also works on a result that is not saved in History, which then
/// teaches no voice profile.
@MainActor
final class SpeakerWorkspaceModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        let paragraph: SpeakerParagraph
        /// True for the first paragraph of a turn, which shows the speaker.
        let startsTurn: Bool

        var id: Int { paragraph.id }
    }

    typealias WordToken = SpeakerTimedWord

    let playback = SpeakerPlaybackController()

    @Published private(set) var transcript: SpeakerTranscript?
    @Published private(set) var names: SpeakerNameTable?
    @Published private(set) var turns: [SpeakerTranscriptTurn] = []
    @Published private(set) var rows: [Row] = []
    @Published private(set) var shares: [SpeakerShare] = []
    /// Speakers in order of first appearance.
    @Published private(set) var speakerIDs: [String] = []
    @Published private(set) var activeTurnIndex: Int?
    /// The speaker heard on the microphone channel, if the recording has one.
    private(set) var microphoneSpeakerID: String?
    @Published private(set) var activeParagraphID: Int?
    /// The word being spoken, as an index into the active paragraph's words.
    /// Kept apart so a new word redraws only the active paragraph.
    let wordHighlight = SpeakerWordHighlight()
    var activeWordIndex: Int? { wordHighlight.index }

    @Published var selectedTurns: Set<Int> = []
    @Published var soloedSpeakers: Set<String> = [] { didSet { updatePlaybackPlan() } }
    @Published var mutedSpeakers: Set<String> = [] { didSet { updatePlaybackPlan() } }
    @Published var skipsSilence = false { didSet { updatePlaybackPlan() } }
    /// Shows only this speaker's turns in the transcript.
    @Published var filteredSpeaker: String?
    @Published var followsPlayback = true
    /// A paragraph to bring into view without playing, set by `reveal(at:)`.
    /// Each request is new, also for the paragraph of the last one.
    struct RevealRequest: Equatable {
        let id = UUID()
        let paragraphID: Int
    }

    @Published private(set) var revealRequest: RevealRequest?
    private var pendingRevealTime: TimeInterval?

    /// Called when the whole transcript is about to be copied or written to a file. The
    /// returned closure is called once that has worked.
    var willExport: (() -> () -> Void)?
    /// Replaced in tests.
    var copyText: (String) -> Bool = { TranscriptExporter.copyToPasteboard($0) }
    var chooseExportURL: (_ fileName: String) -> URL? = { fileName in
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    private let recordID: UUID
    private let historyService: HistoryService
    /// History itself, for names from earlier recordings.
    private let savedHistory: HistoryService
    private let profiles: VoiceProfileStore?
    /// Nil for a result that is not saved in History: its voices are not kept, so no
    /// profile can be created from or changed by it.
    private let voices: SpeakerVoiceProfileService?
    private let nameSuggestionSources: [ModuleSpeakerNameSuggestionSource]
    private let defaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()
    private var lastSelectedTurn: Int?
    /// Word timing of the recording, by start time; empty without it.
    private var words: [TranscriptionWord] = []
    private var wordTokens: [Int: [WordToken]] = [:]

    /// - Parameters:
    ///   - historyService: The store that holds the record: History, or the unsaved results.
    ///   - savedHistory: History, when the record is in the unsaved results.
    init(
        recordID: UUID,
        historyService: HistoryService,
        savedHistory: HistoryService? = nil,
        voices: SpeakerVoiceProfileService? = nil,
        nameSuggestionSources: [ModuleSpeakerNameSuggestionSource] = [],
        defaults: UserDefaults = .standard
    ) {
        self.recordID = recordID
        self.historyService = historyService
        self.savedHistory = savedHistory ?? historyService
        profiles = voices?.store
        self.voices = historyService.isInMemory ? nil : voices
        self.nameSuggestionSources = nameSuggestionSources
        self.defaults = defaults
        playback.clock.$time
            .sink { [weak self] time in self?.updateActivePosition(at: time) }
            .store(in: &cancellables)
        playback.$duration
            .removeDuplicates()
            .sink { [weak self] _ in self?.updatePlaybackPlan() }
            .store(in: &cancellables)
        reload()
    }

    var visibleRows: [Row] {
        guard let filteredSpeaker else { return rows }
        return rows.filter { $0.paragraph.speakerID == filteredSpeaker }
    }

    func name(of speakerID: String) -> String {
        SpeakerTranscriptPresentation.name(for: speakerID, names: names)
    }

    /// True for the user's own speaker, whose turns show on the right: the
    /// speaker heard on the microphone channel of a Recorder recording, or
    /// one named as the user ("Me" in the app's language, or their own name).
    func isOwnSpeaker(_ speakerID: String) -> Bool {
        Self.isOwnSpeaker(speakerID, microphoneSpeakerID: microphoneSpeakerID, names: names, defaults: defaults)
    }

    /// The rule behind `isOwnSpeaker(_:)`, which the Recorder's `is_me` follows too.
    /// - Parameter countsSuggestions: Also accepts a name a voice profile only suggested.
    static func isOwnSpeaker(
        _ speakerID: String,
        microphoneSpeakerID: String?,
        names: SpeakerNameTable?,
        countsSuggestions: Bool = true,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if speakerID == microphoneSpeakerID { return true }
        guard let names, let name = names.displayName(for: speakerID),
              countsSuggestions || !names.isSuggestion(for: speakerID) else { return false }
        return SpeakerOwnName.isOwnName(name, defaults: defaults)
    }

    /// True for the speaker heard on the microphone channel, whose new name
    /// also names the user in later recordings.
    func isMicrophoneSpeaker(_ speakerID: String) -> Bool {
        speakerID == microphoneSpeakerID
    }

    /// The speaker whose turns are mostly where the microphone carried the
    /// user's speech; nil without a microphone channel. The user's short
    /// replies under the others' speech are left out first, as when the
    /// speakers were detected. Of several such speakers, the one with the
    /// most of it.
    static func microphoneSpeaker(
        of turns: [SpeakerTranscriptTurn],
        ownSpeech: [ClosedRange<TimeInterval>],
        othersSpeech: [ClosedRange<TimeInterval>] = []
    ) -> String? {
        guard !ownSpeech.isEmpty else { return nil }
        let ownSpeech = SpeakerChannelAttribution.withoutBackchannels(
            ownSpeech.sorted { $0.lowerBound < $1.lowerBound },
            others: othersSpeech,
            turns: turns.map { PluginSpeakerTurn(speakerLabel: $0.speakerID, start: $0.start, end: $0.end) }
        )
        var spoken: [String: TimeInterval] = [:]
        var onMicrophone: [String: TimeInterval] = [:]
        for turn in turns {
            spoken[turn.speakerID, default: 0] += max(0, turn.end - turn.start)
            for range in ownSpeech {
                let overlap = min(turn.end, range.upperBound) - max(turn.start, range.lowerBound)
                if overlap > 0 { onMicrophone[turn.speakerID, default: 0] += overlap }
            }
        }
        return onMicrophone
            .filter { speaker in spoken[speaker.key].map { $0 > 0 && speaker.value >= $0 / 2 } ?? false }
            .max(by: { $0.value < $1.value })?.key
    }

    /// Reads the record again after it changed.
    func reload() {
        guard let record = historyService.record(withID: recordID) else { return }
        let transcript = record.speakerTranscript
        let names = record.speakerNames
        let words = record.speakerWords.sorted { $0.start < $1.start }
        // Word timing can change on its own, when a detection run stored new
        // timing but found no speakers.
        guard transcript != self.transcript || names != self.names || words != self.words else { return }
        self.transcript = transcript
        self.names = names
        self.words = words
        wordTokens = [:]
        // A name given here is an earlier name for the next recording.
        earlierNames = nil
        let turns = transcript.map(SpeakerTranscriptPresentation.turns(of:)) ?? []
        microphoneSpeakerID = Self.microphoneSpeaker(
            of: turns,
            ownSpeech: record.speakerOwnSpeech,
            othersSpeech: record.speakerOthersSpeech
        )
        self.turns = turns
        rows = turns.flatMap { turn in
            SpeakerTranscriptPresentation.paragraphs(of: turn, in: transcript!).enumerated().map {
                Row(paragraph: $1, startsTurn: $0 == 0)
            }
        }
        applyPendingReveal()
        shares = SpeakerTranscriptPresentation.shares(of: turns)
        speakerIDs = transcript?.speakerIDs ?? []
        let known = Set(speakerIDs)
        selectedTurns = selectedTurns.filter { turns.indices.contains($0) }
        soloedSpeakers.formIntersection(known)
        mutedSpeakers.formIntersection(known)
        if let filteredSpeaker, !known.contains(filteredSpeaker) { self.filteredSpeaker = nil }
        updatePlaybackPlan()
        updateActivePosition(at: playback.currentTime)
    }

    // MARK: - Playback

    func toggleSolo(_ speakerID: String) {
        if soloedSpeakers.contains(speakerID) {
            soloedSpeakers.remove(speakerID)
        } else {
            soloedSpeakers.insert(speakerID)
            mutedSpeakers.remove(speakerID)
        }
    }

    func toggleMute(_ speakerID: String) {
        if mutedSpeakers.contains(speakerID) {
            mutedSpeakers.remove(speakerID)
        } else {
            mutedSpeakers.insert(speakerID)
            soloedSpeakers.remove(speakerID)
        }
    }

    func isAudible(_ speakerID: String) -> Bool {
        audibleSpeakers?.contains(speakerID) ?? true
    }

    /// The speakers that play, or nil when all do.
    private var audibleSpeakers: Set<String>? {
        if !soloedSpeakers.isEmpty { return soloedSpeakers }
        let audible = Set(speakerIDs).subtracting(mutedSpeakers)
        // With everyone muted nothing would play; that state plays all instead.
        return mutedSpeakers.isEmpty || audible.isEmpty ? nil : audible
    }

    private func updatePlaybackPlan() {
        playback.ranges = SpeakerPlaybackPlan.ranges(
            turns: turns,
            audibleSpeakers: audibleSpeakers,
            skipsSilence: skipsSilence,
            duration: playback.duration
        )
    }

    /// Moves playback to `time` without playing and brings its paragraph into
    /// view, also when the transcript has not loaded yet.
    func reveal(at time: TimeInterval) {
        // A speaker filter could hide the paragraph.
        filteredSpeaker = nil
        playback.seek(to: time)
        pendingRevealTime = time
        applyPendingReveal()
    }

    /// Called by the view once it scrolled, so a view that appears later does not scroll again.
    func didReveal(_ request: RevealRequest) {
        if revealRequest == request { revealRequest = nil }
    }

    private func applyPendingReveal() {
        guard let time = pendingRevealTime, !rows.isEmpty else { return }
        pendingRevealTime = nil
        guard let id = rows.last(where: { $0.paragraph.start <= time + 0.05 })?.id ?? rows.first?.id else { return }
        revealRequest = RevealRequest(paragraphID: id)
    }

    private func updateActivePosition(at time: TimeInterval) {
        let turn = playback.duration > 0 && (playback.isPlaying || time > 0)
            ? SpeakerTranscriptPresentation.spokenTurn(in: turns, at: time)
            : nil
        if turn?.index != activeTurnIndex { activeTurnIndex = turn?.index }
        let paragraph = turn.flatMap { turn in
            rows.last { $0.paragraph.turnIndex == turn.index && $0.paragraph.start <= time + 0.05 }?.id
        }
        if paragraph != activeParagraphID { activeParagraphID = paragraph }
        let word = paragraph.flatMap { id in
            rows.first { $0.id == id }.flatMap { row in
                words(of: row.paragraph).lastIndex { $0.start <= time + 0.05 }
            }
        }
        if word != wordHighlight.index { wordHighlight.index = word }
    }

    private func words(from start: TimeInterval, until end: TimeInterval) -> [TranscriptionWord] {
        words.filter { $0.start >= start - 0.05 && $0.start < end + 0.05 }
    }

    /// The paragraph's words with their times, for marking the spoken word and
    /// for playing from a word.
    func words(of paragraph: SpeakerParagraph) -> [WordToken] {
        if let tokens = wordTokens[paragraph.id] { return tokens }
        let tokens = SpeakerTranscriptPresentation.timedWords(
            of: paragraph,
            segments: transcript?.segments ?? [],
            words: words
        )
        wordTokens[paragraph.id] = tokens
        return tokens
    }

    func play(from word: WordToken) {
        followsPlayback = true
        playback.play(from: word.start)
    }

    // MARK: - Split at the playback position

    /// The turn the playback position is in, when another speaker could
    /// take over from there: not at the turn's very start or end.
    var turnAtPlayhead: SpeakerTranscriptTurn? { splittableTurn(at: playback.currentTime) }

    func splittableTurn(at time: TimeInterval) -> SpeakerTranscriptTurn? {
        turns.first { $0.start + 0.3 < time && time < $0.end - 0.3 }
    }

    /// Gives the turn from the playback position on to another speaker, or
    /// to a new one when `speakerID` is nil. With word timing the turn is cut
    /// before the word spoken there; otherwise at the nearest word by text
    /// position.
    func splitAtPlayhead(to speakerID: String?, undoManager: UndoManager?) {
        split(at: playback.currentTime, to: speakerID, undoManager: undoManager)
    }

    func split(at time: TimeInterval, to speakerID: String?, undoManager: UndoManager?) {
        guard let transcript, let turn = splittableTurn(at: time),
              let target = speakerID ?? transcript.unusedSpeakerID,
              let segmentIndex = turn.segmentRange.last(where: { transcript.segments[$0].start <= time }) else { return }
        let segment = transcript.segments[segmentIndex]
        let text = segment.text as NSString

        var offset: Int
        let mapped = TimedTextEntry.map(
            textParts: words(from: segment.start, until: segment.end).map { ($0.text, $0.start, $0.end) },
            in: segment.text
        )
        if let word = mapped.first(where: { $0.end > time }) {
            offset = word.utf16Location
        } else if !mapped.isEmpty || segment.end <= segment.start {
            offset = text.length
        } else {
            let estimate = Int(Double(text.length) * (time - segment.start) / (segment.end - segment.start))
            let rest = NSRange(location: min(max(estimate, 0), text.length), length: text.length - min(max(estimate, 0), text.length))
            let space = text.rangeOfCharacter(from: .whitespaces, options: [], range: rest)
            offset = space.location == NSNotFound ? text.length : space.location + 1
        }

        let edited: SpeakerTranscript
        if offset >= text.length {
            // The position is after this segment's last word: the next segments move.
            let range = (segmentIndex + 1)..<turn.segmentRange.upperBound
            guard !range.isEmpty else { return }
            edited = transcript.assigning(segmentsIn: range, to: target)
        } else if offset <= 0 {
            guard segmentIndex > turn.segmentRange.lowerBound else { return }
            edited = transcript.assigning(segmentsIn: segmentIndex..<turn.segmentRange.upperBound, to: target)
        } else {
            edited = transcript.splitting(
                turn,
                at: SpeakerSplitPoint(segmentIndex: segmentIndex, utf16Offset: offset, text: ""),
                time: time,
                to: target
            )
        }
        apply(edited, names: names, actionName: String(localized: "speakers.action.split"), undoManager: undoManager)
    }

    func playTurn(offset: Int) {
        let time = playback.currentTime
        let target: SpeakerTranscriptTurn?
        if offset > 0 {
            target = turns.first { $0.start > time + 0.05 && isAudible($0.speakerID) }
        } else {
            // Within the first second of a turn "previous" goes one turn back.
            target = turns.last { $0.start < time - 1 && isAudible($0.speakerID) }
        }
        guard let target else { return }
        followsPlayback = true
        playback.isPlaying ? playback.play(from: target.start) : playback.seek(to: target.start)
    }

    func playExcerpt(of speakerID: String) {
        guard let turn = SpeakerTranscriptPresentation.sampleTurn(of: speakerID, in: turns) else { return }
        playback.playExcerpt(
            from: turn.start,
            until: min(turn.end, turn.start + SpeakerTranscriptPresentation.sampleDuration)
        )
    }

    // MARK: - Selection

    func select(turn index: Int, extending: Bool, toggling: Bool) {
        if extending, let anchor = lastSelectedTurn {
            selectedTurns.formUnion(min(anchor, index)...max(anchor, index))
        } else if toggling {
            if selectedTurns.contains(index) { selectedTurns.remove(index) } else { selectedTurns.insert(index) }
            lastSelectedTurn = index
        } else {
            selectedTurns = [index]
            lastSelectedTurn = index
        }
    }

    /// The turns an action on `index` applies to: the selection when the
    /// turn is part of it, the turn alone otherwise.
    func actionTurns(for index: Int) -> [Int] {
        selectedTurns.contains(index) ? selectedTurns.sorted() : [index]
    }

    // MARK: - Corrections

    func rename(_ speakerID: String, to name: String, undoManager: UndoManager?) {
        guard let transcript else { return }
        var table = names ?? SpeakerNameTable(transcriptRevision: transcript.revision)
        // Keeping a recognized name confirms it; another name no longer belongs to that voice.
        let previousName = table.displayName(for: speakerID) ?? ""
        let keepsVoice = !previousName.isEmpty
            && SpeakerTranscriptPresentation.nameKey(name) == SpeakerTranscriptPresentation.nameKey(previousName)
        if keepsVoice, table.isSuggestion(for: speakerID), !historyService.isInMemory {
            confirmVoice(of: speakerID)
            return
        }
        table.setName(name, for: speakerID, profileID: keepsVoice ? table.profileID(for: speakerID) : nil)
        let isMicrophone = speakerID == microphoneSpeakerID
        guard table != names else {
            // "Me" again resets the user's name even where this recording still says "Me".
            if isMicrophone, SpeakerOwnName.storedValue(for: name) == nil {
                setOwnName(nil, undoManager: undoManager)
            }
            return
        }
        guard apply(transcript, names: table, actionName: String(localized: "speakers.rename.help"), undoManager: undoManager)
        else { return }
        if isMicrophone {
            setOwnName(SpeakerOwnName.storedValue(for: name), undoManager: undoManager)
        }
    }

    /// Stores the user's name for later recordings; undo restores the one before.
    private func setOwnName(_ value: String?, undoManager: UndoManager?) {
        let previous = defaults.string(forKey: UserDefaultsKeys.speakerOwnName)
        guard previous != value else { return }
        SpeakerOwnName.store(value, defaults: defaults)
        undoManager?.registerUndo(withTarget: self) { model in
            model.setOwnName(previous, undoManager: undoManager)
        }
    }

    // MARK: - Suggested names

    /// Names modules suggest for a speaker, best first, without the name the
    /// speaker already has and without repeats.
    func nameSuggestions(for speakerID: String) -> [ModuleSpeakerNameSuggestion] {
        guard transcript != nil, !nameSuggestionSources.isEmpty else { return [] }
        var seen = Set<String>()
        if let names, !names.isSuggestion(for: speakerID), let name = names.displayName(for: speakerID) {
            seen.insert(SpeakerTranscriptPresentation.nameKey(name))
        }
        return nameSuggestionSources
            .flatMap { $0.suggestions(recordID, speakerID) }
            .filter { suggestion in
                let key = SpeakerTranscriptPresentation.nameKey(suggestion.name)
                return !key.isEmpty && seen.insert(key).inserted
            }
    }

    // MARK: - Name candidates

    /// The calendar meeting of the recording, once the view found it beside the recording.
    @Published var meeting: CalendarMeetingTranscriptMetadata?
    /// Names from earlier recordings, read when the name field first needs them.
    private var earlierNames: [String]?

    /// Names the name field offers for a speaker: the meeting's attendees, people
    /// with a voice profile and names from earlier recordings, without the names
    /// this recording's speakers already have. The user's own attendee entry offers
    /// the user's name for recordings unless another speaker is the user already.
    func nameCandidates(for speakerID: String, matching typed: String = "") -> [SpeakerNameCandidate] {
        guard transcript != nil else { return [] }
        if earlierNames == nil { earlierNames = savedHistory.speakerNameHistory() }
        let others = speakerIDs.filter { $0 != speakerID }
        return SpeakerNameCandidate.candidates(
            organizer: meeting?.organizer,
            attendees: meeting?.attendees ?? [],
            people: profiles?.profiles.map(\.name) ?? [],
            earlierNames: earlierNames ?? [],
            ownName: others.contains(where: isOwnSpeaker) ? nil : SpeakerOwnName.current(defaults: defaults),
            taken: speakerIDs.compactMap { names?.displayName(for: $0) },
            matching: typed
        )
    }

    // MARK: - Voice profiles

    func voiceState(of speakerID: String) -> SpeakerVoiceState {
        if historyService.isInMemory {
            return names?.isSuggestion(for: speakerID) == true ? .suggestion : .none
        }
        return voices?.state(of: speakerID, inRecordID: recordID) ?? .none
    }

    func enrollVoice(of speakerID: String) {
        voices?.enroll(speakerID, inRecordID: recordID)
        reload()
    }

    func confirmVoice(of speakerID: String) {
        if historyService.isInMemory {
            // Only the name is confirmed; the profile learns nothing from it.
            guard let name = names?.displayName(for: speakerID), names?.isSuggestion(for: speakerID) == true else { return }
            rename(speakerID, to: name, undoManager: nil)
            return
        }
        voices?.confirm(speakerID, inRecordID: recordID)
        reload()
    }

    func rejectVoice(of speakerID: String) {
        if historyService.isInMemory {
            if voiceState(of: speakerID) == .suggestion {
                historyService.rejectSpeakerSuggestion(for: speakerID, inRecordID: recordID)
            }
        } else {
            voices?.reject(speakerID, inRecordID: recordID)
        }
        reload()
    }

    func relearnVoice(of speakerID: String) {
        voices?.relearn(speakerID, inRecordID: recordID)
        reload()
    }

    /// Gives the turns to another speaker, or to a new one when `speakerID` is nil.
    func assign(turns indexes: [Int], to speakerID: String?, undoManager: UndoManager?) {
        guard var edited = transcript,
              let target = speakerID ?? edited.unusedSpeakerID else { return }
        // Segment ranges stay valid: assigning changes no segment boundaries.
        for index in indexes where turns.indices.contains(index) {
            edited = edited.assigning(segmentsIn: turns[index].segmentRange, to: target)
        }
        selectedTurns = []
        apply(edited, names: names, actionName: String(localized: "speakers.action.assign"), undoManager: undoManager)
    }

    /// Gives the turn from this paragraph on to another speaker, or to a new
    /// one when `speakerID` is nil.
    func split(at paragraph: SpeakerParagraph, to speakerID: String?, undoManager: UndoManager?) {
        guard let transcript, turns.indices.contains(paragraph.turnIndex),
              let target = speakerID ?? transcript.unusedSpeakerID else { return }
        let turn = turns[paragraph.turnIndex]
        let range = paragraph.segmentRange.lowerBound..<turn.segmentRange.upperBound
        apply(
            transcript.assigning(segmentsIn: range, to: target),
            names: names,
            actionName: String(localized: "speakers.action.split"),
            undoManager: undoManager
        )
    }

    func merge(_ source: String, into target: String, undoManager: UndoManager?) {
        guard let transcript, source != target else { return }
        var table = names
        // The merged speaker's name survives when the target has none.
        if var moved = table, moved.displayName(for: target) == nil, let name = moved.displayName(for: source) {
            // A name a voice profile only suggested stays a suggestion.
            moved.setName(
                name,
                for: target,
                profileID: moved.profileID(for: source),
                isSuggestion: moved.isSuggestion(for: source)
            )
            table = moved
        }
        table?.setName("", for: source)
        apply(
            transcript.merging(source, into: target),
            names: table,
            actionName: String(localized: "speakers.action.merge"),
            undoManager: undoManager
        )
    }

    func edit(_ paragraph: SpeakerParagraph, text: String, undoManager: UndoManager?) {
        guard let transcript, text.trimmingCharacters(in: .whitespacesAndNewlines) != paragraph.text else { return }
        apply(
            transcript.replacingText(ofSegmentsIn: paragraph.segmentRange, with: text),
            names: names,
            updatesText: true,
            actionName: String(localized: "speakers.action.editText"),
            undoManager: undoManager
        )
    }

    /// - Parameter savedVoices: The voices stored for `transcript` before, when
    ///   undo or redo brings it back; moving them along again would lose some.
    @discardableResult
    private func apply(
        _ transcript: SpeakerTranscript,
        names: SpeakerNameTable?,
        restoring savedVoices: RecordingSpeakerEmbeddings? = nil,
        updatesText: Bool = false,
        actionName: String,
        undoManager: UndoManager?
    ) -> Bool {
        let previous = (transcript: self.transcript, names: historyService.record(withID: recordID)?.speakerNames)
        guard historyService.updateSpeakerTranscript(
            transcript,
            names: names,
            forRecordID: recordID,
            updatesText: updatesText
        ) else {
            reload()
            return false
        }
        // Read after the update, which may first stamp them with the previous transcript.
        let previousVoices = voices?.storedVoices(ofRecordID: recordID)
        reload()
        if let old = previous.transcript, let new = self.transcript, old != new {
            voices?.transcriptCorrected(recordID: recordID, from: old, to: new, restoring: savedVoices)
        }
        guard let undoManager, let previousTranscript = previous.transcript else { return true }
        undoManager.registerUndo(withTarget: self) { model in
            model.apply(
                previousTranscript,
                names: previous.names,
                restoring: previousVoices,
                updatesText: updatesText,
                actionName: actionName,
                undoManager: undoManager
            )
        }
        undoManager.setActionName(actionName)
        return true
    }

    // MARK: - Copy and export

    func copyWithNames() {
        guard let transcript else { return }
        let didExport = willExport?()
        guard copyText(SpeakerTranscriptPresentation.plainText(of: transcript, names: names)) else { return }
        didExport?()
    }

    func export(_ format: SpeakerTranscriptExportFormat, title: String?) {
        guard let transcript else { return }
        let content = SpeakerTranscriptExporter.content(of: transcript, names: names, title: title, format: format)
        let didExport = willExport?()
        let baseName = (title.map { ($0 as NSString).deletingPathExtension } ?? "Transcript")
        guard let url = chooseExportURL("\(baseName).\(format.fileExtension)") else { return }
        guard TranscriptExporter.writeContent(content, to: url, suggestedName: baseName) else { return }
        didExport?()
    }
}

@MainActor
final class SpeakerWordHighlight: ObservableObject {
    @Published fileprivate(set) var index: Int?
}

/// The name of the user's own speaker in new recordings: "Me" in the app's
/// language, or the name the user gave their microphone speaker once.
enum SpeakerOwnName {
    static var defaultName: String { String(localized: "speakers.me") }

    static func current(defaults: UserDefaults = .standard) -> String {
        let stored = defaults.string(forKey: UserDefaultsKeys.speakerOwnName)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? defaultName : stored
    }

    /// The value to store for a new name; nil for an empty name or "Me", which go back to "Me".
    static func storedValue(for name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || matches(trimmed, defaultName) ? nil : trimmed
    }

    static func store(_ value: String?, defaults: UserDefaults = .standard) {
        if let value {
            defaults.set(value, forKey: UserDefaultsKeys.speakerOwnName)
        } else {
            defaults.removeObject(forKey: UserDefaultsKeys.speakerOwnName)
        }
    }

    static func isOwnName(_ name: String, defaults: UserDefaults = .standard) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return matches(trimmed, defaultName) || matches(trimmed, current(defaults: defaults))
    }

    private static func matches(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }
}
