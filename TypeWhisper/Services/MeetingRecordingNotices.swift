import Foundation

/// What the user is about to do when a notice about recording other people comes first.
enum MeetingRecordingNoticeAction: Equatable, Sendable {
    case record
    case joinAndRecord
    case turnOnAutomaticRecording

    var notice: MeetingRecordingNotice {
        switch self {
        case .record, .joinAndRecord: .recording
        case .turnOnAutomaticRecording: .automaticRecording
        }
    }
}

/// Each notice is confirmed for itself: that recordings start without a question is a
/// statement of its own.
enum MeetingRecordingNotice: CaseIterable, Sendable {
    case recording
    case automaticRecording

    var defaultsKey: String {
        switch self {
        case .recording: UserDefaultsKeys.meetingRecordingNoticeConfirmed
        case .automaticRecording: UserDefaultsKeys.automaticRecordingNoticeConfirmed
        }
    }
}

@MainActor
protocol MeetingRecordingNoticePresenting: AnyObject {
    /// Shows the notice in place of one that is still open. Must not wait for the answer:
    /// dictation and automatic recordings go on meanwhile.
    func present(_ action: MeetingRecordingNoticeAction, completion: @escaping @MainActor (_ confirmed: Bool) -> Void)
    func dismiss()
}

/// Reminds the user once to tell the other people before their voices are recorded.
///
/// Only an action of the user waits for the answer. Recordings that automation or the HTTP
/// API starts never do, because nobody may be there to answer.
@MainActor
final class MeetingRecordingNotices: ObservableObject {
    /// Without a presenter nobody can be asked, so actions go ahead.
    var presenter: (any MeetingRecordingNoticePresenting)?

    private let defaults: UserDefaults
    private var pending: (id: UUID, action: MeetingRecordingNoticeAction)?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// A value of another kind counts as not confirmed, so the notice appears again.
    func isConfirmed(_ notice: MeetingRecordingNotice) -> Bool {
        // `as? Bool` alone also takes a stored number 1.
        guard let value = defaults.object(forKey: notice.defaultsKey) as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    func confirm(_ notice: MeetingRecordingNotice) {
        guard !isConfirmed(notice) else { return }
        objectWillChange.send()
        defaults.set(true, forKey: notice.defaultsKey)
    }

    /// Runs `perform` at once, or after the user confirmed the notice for the first time.
    /// Canceled, nothing happens, and the next action asks again.
    func request(_ action: MeetingRecordingNoticeAction, perform: @escaping @MainActor () -> Void) {
        guard let presenter, !isConfirmed(action.notice) else {
            perform()
            return
        }
        let id = UUID()
        pending = (id, action)
        presenter.present(action) { [weak self] confirmed in
            guard let self, self.pending?.id == id else { return }
            self.pending = nil
            guard confirmed else { return }
            self.confirm(action.notice)
            perform()
        }
    }

    /// Closes an open notice whose action the user gave up another way.
    func withdraw(_ action: MeetingRecordingNoticeAction) {
        guard pending?.action == action else { return }
        pending = nil
        presenter?.dismiss()
    }
}
