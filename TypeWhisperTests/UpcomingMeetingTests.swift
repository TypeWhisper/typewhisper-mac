import EventKit
import Foundation
import XCTest
@testable import TypeWhisper

final class UpcomingMeetingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func event(
        _ id: String,
        startsIn minutes: Double,
        lasting duration: Double = 30,
        link: String? = "https://meet.google.com/abc-defg-hij",
        configure: (inout CalendarEventSnapshot) -> Void = { _ in }
    ) -> CalendarEventSnapshot {
        let start = now.addingTimeInterval(minutes * 60)
        var event = CalendarEventSnapshot(
            eventIdentifier: id,
            title: id,
            startDate: start,
            endDate: start.addingTimeInterval(duration * 60)
        )
        event.url = link.flatMap(URL.init(string:))
        configure(&event)
        return event
    }

    private func zoom(_ number: Int) -> String { "https://zoom.us/j/\(100_000_000 + number)" }

    private func agenda(_ events: [CalendarEventSnapshot], at minutes: Double = 0) -> MeetingAgenda {
        MeetingAgenda(
            meetings: UpcomingMeeting.meetings(in: events),
            now: now.addingTimeInterval(minutes * 60)
        )
    }

    // MARK: - Which events count

    func testAllDayCanceledDeclinedAndFreeEventsAreNoMeetings() {
        let meetings = UpcomingMeeting.meetings(in: [
            event("All day", startsIn: 10, link: zoom(1)) { $0.isAllDay = true },
            event("Canceled", startsIn: 10, link: zoom(2)) { $0.isCanceled = true },
            event("Declined", startsIn: 10, link: zoom(3)) { $0.participationStatus = .declined },
            event("Free", startsIn: 10, link: zoom(4)) { $0.isFree = true },
            event("Empty", startsIn: 10, lasting: 0, link: zoom(5)),
            event("Pending", startsIn: 10, link: zoom(6)) { $0.participationStatus = .pending },
        ])
        XCTAssertEqual(meetings.map(\.title), ["Pending"])
    }

    func testAnEventWithoutALinkCountsOnlyWithOtherPeople() {
        let meetings = UpcomingMeeting.meetings(in: [
            event("Dentist", startsIn: 10, link: nil),
            event("Unknown page", startsIn: 11, link: "https://example.com/room"),
            event("Room 4", startsIn: 12, link: nil) { $0.hasOtherParticipants = true },
            event("Private call", startsIn: 13),
        ])
        XCTAssertEqual(meetings.map(\.title), ["Room 4", "Private call"])
        XCTAssertNil(meetings[0].joinLink)
        XCTAssertNotNil(meetings[1].joinLink)
    }

    func testOneInvitationInTwoCalendarsIsOneMeeting() {
        let accepted = event("work", startsIn: 10, link: nil) {
            $0.externalIdentifier = "uid-1"
            $0.hasOtherParticipants = true
            $0.participationStatus = .accepted
        }
        var shared = accepted
        shared.eventIdentifier = "shared"
        shared.participationStatus = .unknown
        XCTAssertEqual(UpcomingMeeting.meetings(in: [shared, accepted]).map(\.participationStatus), [.accepted])

        let declined = event("declined", startsIn: 10) {
            $0.externalIdentifier = "uid-1"
            $0.participationStatus = .declined
        }
        XCTAssertTrue(UpcomingMeeting.meetings(in: [shared, declined]).isEmpty, "Declined once is declined")
    }

    func testEventsWithTheSameCallAtTheSameTimeAreOneMeeting() {
        let meetings = UpcomingMeeting.meetings(in: [
            event("Copy", startsIn: 10, link: "https://us02web.zoom.us/j/123456789?pwd=a") {
                $0.participationStatus = .tentative
            },
            event("Original", startsIn: 10, link: "https://acme.zoom.us/j/123456789") {
                $0.participationStatus = .accepted
            },
            event("Later in the same room", startsIn: 60, link: "https://acme.zoom.us/j/123456789"),
        ])
        XCTAssertEqual(meetings.map(\.title), ["Original", "Later in the same room"])
    }

    func testACopyWithAnotherLinkHidesNoOtherMeeting() {
        func invitation(_ title: String, _ identifier: String, link: String) -> CalendarEventSnapshot {
            event(title, startsIn: 10, link: link) { $0.externalIdentifier = identifier }
        }
        let meetings = UpcomingMeeting.meetings(in: [
            invitation("A", "uid-1", link: zoom(1)),
            invitation("B, a copy of A", "uid-1", link: zoom(2)),
            invitation("C", "uid-2", link: zoom(2)),
        ])
        XCTAssertEqual(meetings.map(\.title), ["A", "C"])
        XCTAssertEqual(meetings.map(\.copyIDs.count), [2, 1])
    }

    func testAMeetingWithoutALinkTakesTheOneOfItsCopy() {
        let accepted = event("Accepted", startsIn: 10, link: nil) {
            $0.externalIdentifier = "uid-1"
            $0.hasOtherParticipants = true
            $0.participationStatus = .accepted
        }
        let pending = event("Pending", startsIn: 10, link: zoom(1)) {
            $0.externalIdentifier = "uid-1"
            $0.participationStatus = .pending
        }
        let sameCall = event("Same call", startsIn: 10, link: zoom(1)) { $0.participationStatus = .pending }
        let meetings = UpcomingMeeting.meetings(in: [accepted, pending, sameCall])
        XCTAssertEqual(meetings.map(\.title), ["Accepted"])
        XCTAssertEqual(meetings.first?.joinLink?.url.absoluteString, zoom(1))
        XCTAssertEqual(meetings.first?.copyIDs.count, 3)

        // A call that is shown already does not appear a second time.
        var shown = sameCall
        shown.participationStatus = .accepted
        XCTAssertEqual(
            UpcomingMeeting.meetings(in: [accepted, pending, shown]).compactMap(\.joinLink).count, 1
        )
    }

    func testEveryOccurrenceOfASeriesStandsForItself() {
        let day = 24.0 * 60
        func occurrence(_ minutes: Double, configure: (inout CalendarEventSnapshot) -> Void = { _ in }) -> CalendarEventSnapshot {
            event("series", startsIn: minutes) {
                $0.externalIdentifier = "uid-series"
                configure(&$0)
            }
        }
        let events = [
            occurrence(-day),
            occurrence(5) { $0.isCanceled = true },
            occurrence(day) { $0.participationStatus = .declined },
            occurrence(2 * day),
            occurrence(3 * day),
        ]
        let agenda = agenda(events)
        XCTAssertTrue(agenda.current.isEmpty)
        XCTAssertEqual(agenda.next.map(\.startDate), [now.addingTimeInterval(2 * day * 60)])

        let meetings = UpcomingMeeting.meetings(in: events)
        XCTAssertEqual(Set(meetings.map(\.id)).count, 3)
        XCTAssertEqual(
            agenda.next.first?.id,
            CalendarMeetingOccurrenceDigest.make(
                eventIdentifier: "series",
                occurrenceStart: now.addingTimeInterval(2 * day * 60)
            ),
            "Meeting Automation has to recognize the same occurrence"
        )
    }

    // MARK: - What comes first

    func testAMeetingIsCurrentFromTenMinutesBeforeUntilItsEnd() {
        let events = [event("A", startsIn: 60, lasting: 30)]
        XCTAssertEqual(agenda(events, at: 49).next.map(\.title), ["A"])
        XCTAssertTrue(agenda(events, at: 49).current.isEmpty)
        for minute in [50.0, 60, 75, 89] {
            XCTAssertEqual(agenda(events, at: minute).current.map(\.title), ["A"], "\(minute)")
            XCTAssertTrue(agenda(events, at: minute).next.isEmpty)
        }
        XCTAssertEqual(agenda(events, at: 90), MeetingAgenda(meetings: [], now: now))
    }

    func testTheMeetingAboutToStartComesBeforeTheOneStillRunning() {
        let events = [
            event("Workshop", startsIn: 0, lasting: 480, link: zoom(1)),
            event("Review", startsIn: 60, lasting: 60, link: zoom(2)),
            event("Planning", startsIn: 120, lasting: 30, link: zoom(3)),
        ]
        XCTAssertEqual(agenda(events, at: 30).current.map(\.title), ["Workshop"])
        XCTAssertEqual(agenda(events, at: 30).next.map(\.title), ["Review"])
        XCTAssertEqual(agenda(events, at: 52).current.map(\.title), ["Review"])
        XCTAssertEqual(agenda(events, at: 80).current.map(\.title), ["Review", "Workshop"])
        XCTAssertEqual(agenda(events, at: 111).current.map(\.title), ["Planning"])
    }

    func testMeetingsAtTheSameTimeAreAllOfferedTheLikeliestFirst() {
        let events = [
            event("Pending", startsIn: 5, link: zoom(1)) { $0.participationStatus = .pending },
            event("In a room", startsIn: 5, link: nil) {
                $0.participationStatus = .accepted
                $0.hasOtherParticipants = true
            },
            event("Tentative", startsIn: 5, link: zoom(2)) { $0.participationStatus = .tentative },
            event("Accepted", startsIn: 5, link: zoom(3)) { $0.participationStatus = .accepted },
            event("Afterwards", startsIn: 65, link: zoom(4)),
            event("Also afterwards", startsIn: 65, link: zoom(5)),
        ]
        let agenda = agenda(events)
        XCTAssertEqual(agenda.current.map(\.title), ["Accepted", "In a room", "Tentative", "Pending"])
        XCTAssertEqual(agenda.next.map(\.title), ["Afterwards", "Also afterwards"])
    }

    func testTheNextChangeWalksThroughEveryStage() {
        let events = [event("A", startsIn: 60, lasting: 30)]
        var minute = 0.0
        var changes: [Double] = []
        while let change = agenda(events, at: minute).nextChange {
            minute = change.timeIntervalSince(now) / 60
            changes.append(minute)
        }
        XCTAssertEqual(changes, [50, 60, 75, 90])
    }

    // MARK: - Time zones

    func testTheDayOfAMeetingFollowsTheUsersTimeZone() throws {
        let formatter = ISO8601DateFormatter()
        let now = try XCTUnwrap(formatter.date(from: "2027-03-10T21:30:00Z"))
        let start = try XCTUnwrap(formatter.date(from: "2027-03-10T23:30:00Z"))
        func days(_ zone: String) throws -> Int {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
            return MeetingAgenda.daysUntil(start, from: now, calendar: calendar)
        }
        XCTAssertEqual(try days("Europe/Berlin"), 1)
        XCTAssertEqual(try days("America/New_York"), 0)
        XCTAssertEqual(try days("Asia/Tokyo"), 0)
    }

    func testTheSearchEndsWithTomorrowAlsoWhenTheClocksChange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let formatter = ISO8601DateFormatter()
        // The clocks go forward in the night to Sunday, March 28, 2027.
        let now = try XCTUnwrap(formatter.date(from: "2027-03-27T11:00:00Z"))
        let interval = MeetingAgenda.searchInterval(from: now, calendar: calendar)
        XCTAssertEqual(interval.start, now)
        XCTAssertEqual(interval.end, formatter.date(from: "2027-03-28T22:00:00Z"))
        XCTAssertEqual(MeetingAgenda.daysUntil(interval.end, from: now, calendar: calendar), 2)
    }

    // MARK: - Privacy and EventKit

    func testCalendarDataDoesNotShowUpInDescriptions() throws {
        let snapshot = event("Secret title", startsIn: 5, link: zoom(1)) { $0.notes = "Secret notes" }
        let meeting = try XCTUnwrap(UpcomingMeeting.meetings(in: [snapshot]).first)
        let link = try XCTUnwrap(meeting.joinLink)
        let agenda = agenda([snapshot])
        var dumped = ""
        dump(agenda, to: &dumped)
        dump(snapshot, to: &dumped)
        dump(link, to: &dumped)
        for text in ["\(snapshot)", "\(meeting)", "\(link)", "\(agenda)", String(reflecting: [meeting]), dumped] {
            XCTAssertFalse(text.contains("Secret"), text)
            XCTAssertFalse(text.contains("zoom.us"), text)
        }
    }

    /// An event that was never saved needs no calendar access. It has no identifier yet,
    /// which also shows that such events are skipped.
    func testAnUnsavedEventIsSkipped() {
        let event = EKEvent(eventStore: EKEventStore())
        event.title = "Draft"
        event.startDate = now
        event.endDate = now.addingTimeInterval(60)
        if event.eventIdentifier?.isEmpty != false {
            XCTAssertNil(EventKitCalendarMeetingProvider.snapshot(event))
        }
    }
}

final class UpcomingMeetingMenuTests: XCTestCase {
    /// 2:00 PM on a Monday in UTC.
    private let start = Date(timeIntervalSince1970: 1_800_885_600)
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }()

    private func meeting(
        _ title: String,
        at minutes: Double = 0,
        lasting duration: Double = 45,
        link: String? = "https://meet.google.com/abc-defg-hij",
        status: CalendarMeetingParticipationStatus = .accepted
    ) -> UpcomingMeeting {
        let start = start.addingTimeInterval(minutes * 60)
        var event = CalendarEventSnapshot(
            eventIdentifier: "\(title)-\(minutes)",
            title: title,
            startDate: start,
            endDate: start.addingTimeInterval(duration * 60)
        )
        event.url = link.flatMap(URL.init(string:))
        event.participationStatus = status
        event.hasOtherParticipants = true
        return UpcomingMeeting.meetings(in: [event])[0]
    }

    private func zoom(_ number: Int) -> String { "https://zoom.us/j/\(100_000_000 + number)" }

    private func sections(
        _ meetings: [UpcomingMeeting],
        at minutes: Double,
        recorded: RecordedMeeting? = nil
    ) -> [UpcomingMeetingMenu.Section] {
        let menu = UpcomingMeetingMenu.make(
            isEnabled: true, authorization: .fullAccess, meetings: meetings, recorded: recorded,
            now: start.addingTimeInterval(minutes * 60), calendar: calendar
        )
        guard case .sections(let sections) = menu else { return [] }
        return sections
    }

    private func plain(_ text: String?) -> String? {
        text?.replacingOccurrences(of: "[\u{2009}\u{202F}\u{00A0}]", with: " ", options: .regularExpression)
    }

    func testNothingShowsWhenTurnedOffOrWithoutMeetings() {
        let meetings = [meeting("Design Review")]
        func menu(
            enabled: Bool = true,
            _ authorization: CalendarMeetingCalendarAuthorization,
            _ meetings: [UpcomingMeeting]
        ) -> UpcomingMeetingMenu {
            .make(isEnabled: enabled, authorization: authorization, meetings: meetings, recorded: nil, now: start, calendar: calendar)
        }
        XCTAssertEqual(menu(enabled: false, .fullAccess, meetings), .hidden)
        XCTAssertEqual(menu(enabled: false, .denied, []), .hidden, "The menu asks for access only when turned on")
        XCTAssertEqual(menu(.fullAccess, []), .hidden)
        XCTAssertEqual(menu(.restricted, []), .hidden, "Nobody can allow what a profile forbids")
        for authorization in [CalendarMeetingCalendarAuthorization.notDetermined, .denied, .writeOnly] {
            XCTAssertEqual(menu(authorization, []), .needsCalendarAccess)
        }
    }

    func testTheHeaderCountsDownAndTheMeetingAboutToStartGetsItsAction() {
        let meetings = [meeting("Design Review")]
        let expected: [(minutes: Double, header: String, isDirect: Bool)] = [
            (-30, "Next Meeting", false),
            (-10, "Next Meeting in 10 min", true),
            (-4.5, "Next Meeting in 5 min", true),
            (-0.1, "Next Meeting in 1 min", true),
            (0, "Meeting Now", true),
            (14.9, "Meeting Now", true),
            (15, "Meeting Now", false),
        ]
        for (minutes, header, isDirect) in expected {
            let sections = sections(meetings, at: minutes)
            XCTAssertEqual(sections.map(\.header), [header], "\(minutes)")
            XCTAssertEqual(sections.first?.direct != nil, isDirect, "\(minutes)")
        }
        XCTAssertTrue(sections(meetings, at: 45).isEmpty)
    }

    func testARowNamesTimeServiceDayAndReservation() {
        let row = sections([meeting("Design\n Review")], at: -60).first?.rows.first
        XCTAssertEqual(row?.title, "Design Review")
        XCTAssertEqual(plain(row?.subtitle), "2:00 – 2:45 PM · Google Meet")

        let tomorrow = sections([meeting("Planning", at: 24 * 60, link: nil, status: .tentative)], at: 0).first
        XCTAssertEqual(tomorrow?.header, "Next Meeting")
        XCTAssertEqual(plain(tomorrow?.rows.first?.subtitle), "Tomorrow, 2:00 – 2:45 PM · Tentative")

        let long = sections([meeting(String(repeating: "Quarterly ", count: 20))], at: 0).first?.rows.first?.title
        XCTAssertLessThanOrEqual(long?.count ?? .max, 45)
        XCTAssertEqual(long?.last, "…")
        XCTAssertEqual(sections([meeting(" ")], at: 0).first?.rows.first?.title, "Calendar meeting")
    }

    func testMeetingsAtTheSameTimeShareASectionAndNoneIsPreferred() {
        let same = [meeting("A", link: zoom(1)), meeting("B", link: zoom(2))]
        XCTAssertEqual(sections(same, at: -60).map(\.header), ["Next Meetings"])
        let soon = sections(same, at: -5)
        XCTAssertEqual(soon.map(\.header), ["2 Meetings in 5 min"])
        XCTAssertEqual(soon.first?.rows.map(\.title), ["A", "B"])
        XCTAssertNil(soon.first?.direct)
        XCTAssertEqual(sections(same, at: 1).map(\.header), ["Meetings Now"])

        let overlapping = [meeting("Running", at: -10, link: zoom(1)), meeting("Soon", link: zoom(2))]
        XCTAssertEqual(sections(overlapping, at: -5).map(\.header), ["Meetings"])
    }

    func testALongRunningMeetingLeavesRoomForTheNextOne() {
        let meetings = [meeting("Workshop", at: -120, lasting: 480, link: zoom(1)), meeting("Design Review")]
        let before = sections(meetings, at: -60)
        XCTAssertEqual(before.map(\.header), ["Meeting Now", "Next Meeting"])
        XCTAssertEqual(before.flatMap(\.rows).map(\.title), ["Workshop", "Design Review"])
        XCTAssertEqual(sections(meetings, at: -5).flatMap(\.rows).map(\.title), ["Design Review"])
    }

    func testTheRecordedMeetingComesFirstWithoutARecordAction() {
        let recorded = meeting("Design Review", link: zoom(1))
        let other = meeting("Planning", at: 40, link: zoom(2))
        let state = RecordedMeeting(id: recorded.id, since: start.addingTimeInterval(60))

        let quiet = sections([recorded, other], at: 5, recorded: state)
        XCTAssertEqual(quiet.map(\.header), ["Meeting"])
        XCTAssertEqual(quiet.first?.rows.map(\.isRecorded), [true])
        XCTAssertEqual(plain(quiet.first?.rows.first?.subtitle), "Recording since 2:01 PM")

        let due = sections([recorded, other], at: 35, recorded: state)
        XCTAssertEqual(due.map(\.header), ["Meeting", "Next Meeting in 5 min"])
        XCTAssertNil(due.last?.direct, "Only one recording runs at a time")
    }

    /// The calendar returns nothing that has ended, but the recording goes on.
    func testTheRecordedMeetingStaysWhenItRunsOverItsEnd() {
        let recorded = meeting("Design Review", lasting: 45, link: zoom(1))
        let state = RecordedMeeting(id: recorded.id, since: start, meeting: recorded)
        for others in [[], [meeting("Planning", at: 90, link: zoom(2))]] {
            let sections = sections(others, at: 50, recorded: state)
            XCTAssertEqual(sections.map(\.header), ["Meeting"])
            XCTAssertEqual(sections.first?.rows.map(\.title), ["Design Review"])
            XCTAssertNotNil(sections.first?.rows.first?.meeting.joinLink)
        }
    }

    /// Automation can record the copy from the other calendar.
    func testARecordedCopyIsTheMeetingInTheMenu() throws {
        let copies = ["work", "shared"].map { identifier in
            var event = CalendarEventSnapshot(
                eventIdentifier: identifier, externalIdentifier: "uid-1", title: "Design Review",
                startDate: start, endDate: start.addingTimeInterval(45 * 60)
            )
            event.url = URL(string: zoom(1))
            return event
        }
        let meetings = UpcomingMeeting.meetings(in: copies)
        XCTAssertEqual(meetings.count, 1)
        XCTAssertEqual(meetings.first?.copyIDs.count, 2)
        for id in try XCTUnwrap(meetings.first).copyIDs {
            let sections = sections(meetings, at: 5, recorded: RecordedMeeting(id: id, since: start))
            XCTAssertEqual(sections.flatMap(\.rows).map(\.isRecorded), [true])
        }
    }

    /// Between two updates the menu must not go stale, or the countdown would be wrong.
    func testTheMenuUpdatesWheneverItReadsDifferently() throws {
        let meetings = [
            meeting("Workshop", at: -120, lasting: 300, link: zoom(1)),
            meeting("Design Review"),
            meeting("Planning", at: 24 * 60, link: zoom(2)),
        ]
        func menu(_ now: Date) -> UpcomingMeetingMenu {
            .make(isEnabled: true, authorization: .fullAccess, meetings: meetings, recorded: nil, now: now, calendar: calendar)
        }
        let end = start.addingTimeInterval(26 * 60 * 60)
        var now = start.addingTimeInterval(-130 * 60)
        var updates = 0
        while now < end, let next = UpcomingMeetingMenu.nextUpdate(meetings: meetings, now: now, calendar: calendar) {
            XCTAssertGreaterThan(next, now)
            XCTAssertEqual(menu(now), menu(next.addingTimeInterval(-0.01)), "\(now) to \(next)")
            now = next
            updates += 1
        }
        XCTAssertLessThan(updates, 60, "Every minute counts only right before a meeting")
        XCTAssertNil(UpcomingMeetingMenu.nextUpdate(meetings: [], now: start, calendar: calendar))
    }
}
