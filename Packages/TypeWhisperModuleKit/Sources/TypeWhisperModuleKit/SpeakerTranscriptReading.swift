import Foundation

/// Reads who speaks when in History records with detected speakers, and the
/// names the speakers have. Since ModuleKit 2.4. Also reads results that are not
/// saved in History and are gone when the app quits, see
/// `ModuleSpeakerTranscript.isSavedInHistory`.
///
/// A record whose speakers or speaker names change is reported through
/// `HistoryReading.observeChanges(_:)` as `.upserted`.
@MainActor
public protocol SpeakerTranscriptReading: AnyObject {
    /// The detected speakers of a record, nil when it has none.
    func speakerTranscript(ofRecord id: UUID) -> ModuleSpeakerTranscript?
}

/// The speakers of one History record.
public struct ModuleSpeakerTranscript: Equatable, Sendable {
    public var recordID: UUID
    /// The Recorder recording the record was made from, nil for other records.
    public var recordingID: UUID?
    /// Changes with every detection run and with every correction, such as
    /// two speakers merged or a turn given to another speaker.
    public var version: String
    /// Who speaks when, in order, in seconds from the start of the recording.
    public var segments: [ModuleSpeakerSegment]
    /// The speakers in the order they first speak.
    public var speakers: [ModuleTranscriptSpeaker]
    /// False for a result the app keeps in memory only. Nothing about it should be
    /// written to disk, and changes to it are not reported. Since ModuleKit 2.7.
    public var isSavedInHistory: Bool

    public init(
        recordID: UUID,
        recordingID: UUID? = nil,
        version: String,
        segments: [ModuleSpeakerSegment],
        speakers: [ModuleTranscriptSpeaker],
        isSavedInHistory: Bool = true
    ) {
        self.recordID = recordID
        self.recordingID = recordingID
        self.version = version
        self.segments = segments
        self.speakers = speakers
        self.isSavedInHistory = isSavedInHistory
    }
}

/// A stretch of one speaker's speech.
public struct ModuleSpeakerSegment: Equatable, Sendable {
    public var speakerID: String
    public var start: Double
    public var end: Double

    public init(speakerID: String, start: Double, end: Double) {
        self.speakerID = speakerID
        self.start = start
        self.end = end
    }
}

/// One speaker of a record.
public struct ModuleTranscriptSpeaker: Identifiable, Equatable, Sendable {
    /// Stable within one `ModuleSpeakerTranscript.version`.
    public var id: String
    /// The name the user gave or confirmed, nil when there is none.
    public var name: String?
    /// A name recognized from a voice profile that the user has not confirmed yet.
    public var suggestedName: String?
    /// The name of the voice profile the speaker is linked to or recognized
    /// as, nil when there is none.
    public var voiceProfileName: String?
    /// True for the speaker heard on the microphone of a Recorder recording,
    /// the user.
    public var isMicrophone: Bool

    public init(
        id: String,
        name: String? = nil,
        suggestedName: String? = nil,
        voiceProfileName: String? = nil,
        isMicrophone: Bool = false
    ) {
        self.id = id
        self.name = name
        self.suggestedName = suggestedName
        self.voiceProfileName = voiceProfileName
        self.isMicrophone = isMicrophone
    }
}
