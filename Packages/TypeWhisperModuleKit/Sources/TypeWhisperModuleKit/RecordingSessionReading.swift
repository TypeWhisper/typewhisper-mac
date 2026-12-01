import Combine
import Foundation

/// Reports the recordings the Recorder makes, while it makes them. Since ModuleKit 2.4.
@MainActor
public protocol RecordingSessionReading: AnyObject {
    /// The recording the Recorder is making, nil while it records nothing.
    var currentSession: ModuleRecordingSession? { get }

    /// Calls `handler` on the main actor when the Recorder starts or stops a
    /// recording, until the returned value is cancelled or released.
    func observeSessions(_ handler: @escaping @MainActor (ModuleRecordingSessionChange) -> Void) -> AnyCancellable
}

/// One recording of the Recorder.
public struct ModuleRecordingSession: Identifiable, Hashable, Sendable {
    /// The recording's identifier. A History record made from the recording
    /// carries it as `ModuleHistoryRecord.recordingID`.
    public var id: UUID
    /// When the Recorder captured second 0 of the recording, to the nearest
    /// fraction of a second. Times in the recording count from here.
    public var startedAt: Date
    public var capturesMicrophone: Bool
    /// Whether the recording holds the sound of other apps.
    public var capturesSystemAudio: Bool

    public init(id: UUID, startedAt: Date, capturesMicrophone: Bool, capturesSystemAudio: Bool) {
        self.id = id
        self.startedAt = startedAt
        self.capturesMicrophone = capturesMicrophone
        self.capturesSystemAudio = capturesSystemAudio
    }
}

/// A recording that started or stopped.
public enum ModuleRecordingSessionChange: Hashable, Sendable {
    case started(ModuleRecordingSession)
    /// The recording ended after `duration` seconds. Its History record, if
    /// the app makes one, follows once the recording is transcribed.
    case stopped(ModuleRecordingSession, duration: Double)
}
