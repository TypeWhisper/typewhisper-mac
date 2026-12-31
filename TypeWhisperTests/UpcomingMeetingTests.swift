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
