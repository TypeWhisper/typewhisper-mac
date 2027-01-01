import AppKit
import SwiftUI
import XCTest
@testable import TypeWhisper

/// Records what would be shown and answers when the test says so.
@MainActor
final class MeetingRecordingNoticePresenterDouble: MeetingRecordingNoticePresenting {
    private(set) var presented: [MeetingRecordingNoticeAction] = []
    private(set) var dismissals = 0
    private var completions: [@MainActor (Bool) -> Void] = []

    func present(
        _ action: MeetingRecordingNoticeAction,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        presented.append(action)
        completions.append(completion)
    }

    func dismiss() { dismissals += 1 }

    /// Notices for a reminder appear only after the calendar was read again.
    func waitForNotices(_ count: Int) async throws {
        for _ in 0..<200 where presented.count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try XCTUnwrap(presented.count == count ? count : nil, "\(presented.count) notices instead of \(count)")
    }

    func answer(_ confirmed: Bool, at index: Int? = nil) {
        completions[index ?? completions.count - 1](confirmed)
    }
}

@MainActor
final class MeetingRecordingNoticesTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "RecordingNotices-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeNotices() -> (MeetingRecordingNotices, MeetingRecordingNoticePresenterDouble) {
        let notices = MeetingRecordingNotices(defaults: defaults)
        let presenter = MeetingRecordingNoticePresenterDouble()
        notices.presenter = presenter
        return (notices, presenter)
    }

    func testANoticeIsShownUntilItIsConfirmedAndNeverAgain() {
        let (notices, presenter) = makeNotices()
        var performed = 0
        notices.request(.joinAndRecord) { performed += 1 }
        XCTAssertEqual(performed, 0, "Nothing starts before the answer")
        presenter.answer(false)
        XCTAssertEqual(performed, 0)

        notices.request(.record) { performed += 1 }
        XCTAssertEqual(presenter.presented, [.joinAndRecord, .record], "Canceled, it comes back")
        presenter.answer(true)
        XCTAssertEqual(performed, 1)

        notices.request(.record) { performed += 1 }
        XCTAssertEqual(performed, 2)
        let (relaunched, laterPresenter) = makeNotices()
        relaunched.request(.joinAndRecord) { performed += 1 }
        XCTAssertEqual(performed, 3)
        XCTAssertEqual(presenter.presented.count, 2)
        XCTAssertTrue(laterPresenter.presented.isEmpty)
    }

    func testOneNoticeDoesNotConfirmTheOther() {
        for (confirmed, other) in [
            (MeetingRecordingNoticeAction.record, MeetingRecordingNoticeAction.turnOnAutomaticRecording),
            (.turnOnAutomaticRecording, .joinAndRecord),
        ] {
            defaults.removePersistentDomain(forName: suite)
            let (notices, presenter) = makeNotices()
            notices.request(confirmed) {}
            presenter.answer(true)
            var performed = false
            notices.request(other) { performed = true }
            XCTAssertEqual(presenter.presented, [confirmed, other])
            XCTAssertFalse(performed)
        }
    }

    func testAnUnreadableValueCountsAsNotConfirmed() {
        let (notices, _) = makeNotices()
        for notice in MeetingRecordingNotice.allCases {
            for value in ["yes", 1, 7, ["confirmed": true], Data([1])] as [Any] {
                defaults.set(value, forKey: notice.defaultsKey)
                XCTAssertFalse(notices.isConfirmed(notice), "\(value)")
            }
            notices.confirm(notice)
            XCTAssertTrue(notices.isConfirmed(notice))
        }
    }

    func testOnlyTheLatestActionIsPerformed() {
        let (notices, presenter) = makeNotices()
        var performed: [String] = []
        notices.request(.joinAndRecord) { performed.append("first") }
        notices.request(.record) { performed.append("second") }
        presenter.answer(true, at: 0)
        XCTAssertTrue(performed.isEmpty, "The first notice is no longer on screen")
        presenter.answer(true)
        XCTAssertEqual(performed, ["second"])

        notices.request(.turnOnAutomaticRecording) { performed.append("automatic") }
        notices.withdraw(.record)
        XCTAssertEqual(presenter.dismissals, 0)
        notices.withdraw(.turnOnAutomaticRecording)
        XCTAssertEqual(presenter.dismissals, 1)
        presenter.answer(true)
        XCTAssertEqual(performed, ["second"])
        XCTAssertFalse(notices.isConfirmed(.automaticRecording))
    }

    func testTheConfirmButtonIsNamedAfterTheAction() {
        let key = UserDefaultsKeys.preferredAppLanguage
        let language = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(language, forKey: key) }
        UserDefaults.standard.set("en", forKey: key)
        XCTAssertEqual(MeetingRecordingNoticeAction.record.confirmTitle, "Record")
        XCTAssertEqual(MeetingRecordingNoticeAction.joinAndRecord.confirmTitle, "Join and Record")
        XCTAssertEqual(MeetingRecordingNoticeAction.turnOnAutomaticRecording.confirmTitle, "Turn On")
    }
}
