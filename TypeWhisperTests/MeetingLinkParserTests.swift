import Foundation
import XCTest
@testable import TypeWhisper

final class MeetingLinkParserTests: XCTestCase {
    private let parser = MeetingLinkParser()

    func testZoomVariantsCanonicalizeWithoutTrackingData() throws {
        let links = parser.parse(
            eventURL: URL(string: "https://acme.zoom.us/j/123456789?pwd=secret&utm_source=test#fragment"),
            location: "Also https://zoomgov.com/wc/join/987654321?tk=ignored",
            notes: "Vanity: acme.zoom.us/my/Weekly-Room. Duplicate https://acme.zoom.us/j/123456789"
        )

        XCTAssertEqual(Set(links), [
            CalendarMeetingCanonicalLink(provider: .zoom, identity: "j/123456789"),
            CalendarMeetingCanonicalLink(provider: .zoom, identity: "j/987654321"),
            CalendarMeetingCanonicalLink(provider: .zoom, identity: "my/weekly-room"),
        ])
    }

    func testZoomDeepLinkAcceptsDuplicateQueryKeysWithoutCrashing() {
        let links = parser.parse(text: "zoommtg://zoom.us/join?confno=123456&confno=999999&pwd=secret")

        XCTAssertEqual(links, [
            CalendarMeetingCanonicalLink(provider: .zoom, identity: "j/123456")
        ])
    }

    func testZoomStartAndJoinPathsShareCanonicalMeetingIdentity() {
        let join = parser.parse(text: "https://example.zoom.us/j/123456789")
        let start = parser.parse(text: "https://example.zoom.us/s/123-456-789")
        let webClient = parser.parse(text: "https://zoom.us/wc/join/123%20456%20789")

        XCTAssertEqual(join, start)
        XCTAssertEqual(start, webClient)
    }

    func testTeamsWebAndDeepLinksCanonicalize() {
        let web = parser.parse(text: "https://TEAMS.MICROSOFT.COM/l/meetup-join/19%3ameeting_ABC%40thread.v2/0?context=x")
        let live = parser.parse(text: "https://teams.live.com/meet/1234567890123?p=tracking")
        let deep = parser.parse(text: "msteams:/l/meetup-join/19%3ameeting_ABC%40thread.v2/0?foo=bar")

        XCTAssertEqual(web.first?.provider, .teams)
        XCTAssertEqual(web.first?.identity, "teams.microsoft.com/l/meetup-join/19:meeting_ABC@thread.v2/0")
        XCTAssertEqual(live.first?.identity, "teams.live.com/meet/1234567890123")
        XCTAssertEqual(deep.first?.identity, "teams.microsoft.com/l/meetup-join/19:meeting_ABC@thread.v2/0")
    }

    func testTeamsRouteCasingDoesNotChangeCanonicalIdentity() {
        let lowercase = parser.parse(
            text: "https://teams.microsoft.com/l/meetup-join/19%3ameeting_ABC%40thread.v2/0"
        )
        let mixedCase = parser.parse(
            text: "https://teams.microsoft.com/L/MEETUP-JOIN/19%3ameeting_ABC%40thread.v2/0"
        )
        let deepLink = parser.parse(
            text: "msteams:/L/MEETUP-JOIN/19%3ameeting_ABC%40thread.v2/0"
        )

        XCTAssertEqual(mixedCase, lowercase)
        XCTAssertEqual(deepLink, lowercase)
    }

    func testShortTeamsLinksCanonicalizeWithoutTheirPasscode() {
        let expected = CalendarMeetingCanonicalLink(
            provider: .teams,
            identity: "teams.microsoft.com/meet/2345678901234"
        )
        let invitation = """
        Microsoft Teams meeting
        Join: https://teams.microsoft.com/meet/2345678901234?p=aBcDeF123
        Meeting ID: 234 567 890 123 4
        For organizers: https://teams.microsoft.com/meetingOptions/?organizerId=1
        """

        XCTAssertEqual(parser.parse(eventURL: nil, location: nil, notes: invitation), [expected])
        XCTAssertEqual(
            parser.parse(url: URL(string: "https://TEAMS.microsoft.com/Meet/2345678901234/?p=other")!),
            expected,
            "The address in a browser tab has to match the event"
        )
    }

    func testShortTeamsLinksNeedTheRealHostAndANumber() {
        for text in [
            "https://teams.microsoft.com/meet/",
            "https://teams.microsoft.com/meet/now",
            "https://teams.microsoft.com/meet/2345678901234/chat",
            "https://teams.microsoft.com/meet/2345678901234%2F..%2Fchat",
            "https://teams.microsoft.com/meet/2345678901234%0A",
            "https://teams.microsoft.com/v2/meet/2345678901234",
            "https://teams.microsoft.com.evil.example/meet/2345678901234",
            "https://teams.microsoft.com@evil.example/meet/2345678901234",
            "https://evil.example/?next=https://teams.microsoft.com/meet/2345678901234",
        ] {
            XCTAssertTrue(parser.parse(text: text).isEmpty, text)
        }
    }

    func testLinksReplacedByALinkCheckerAreRecognized() {
        let safeLink = "https://eur01.safelinks.protection.outlook.com/?url="
        let cases: [(String, MeetingProvider, String)] = [
            (
                safeLink + "https%3A%2F%2Fteams.microsoft.com%2Fmeet%2F2345678901234%3Fp%3DaB&data=05%7C01&reserved=0",
                .teams, "teams.microsoft.com/meet/2345678901234"
            ),
            (
                safeLink + "https%3A%2F%2Fteams.microsoft.com%2Fl%2Fmeetup-join%2F19%253ameeting_ABC%2540thread.v2%2F0%3Fcontext%3Dx&amp;data=05",
                .teams, "teams.microsoft.com/l/meetup-join/19:meeting_ABC@thread.v2/0"
            ),
            ("https://www.google.com/url?q=https%3A%2F%2Fzoom.us%2Fj%2F123456789%3Fpwd%3Dx&sa=D", .zoom, "j/123456789"),
            ("https://www.google.com/url?sa=D&amp;q=https://meet.google.com/abc-defg-hij&amp;ust=1", .googleMeet, "abc-defg-hij"),
        ]
        for (text, provider, identity) in cases {
            let expected = [CalendarMeetingCanonicalLink(provider: provider, identity: identity)]
            XCTAssertEqual(parser.parse(text: "Join <\(text)>"), expected, text)
            XCTAssertEqual(parser.parse(eventURL: URL(string: text), location: nil, notes: nil), expected, text)
        }
        XCTAssertEqual(
            parser.parse(text: "https://zoom.us/j/123456789 or \(cases[2].0)").count, 1,
            "The original link and its replacement are one call"
        )
    }

    func testTheTargetOfALinkCheckerPassesTheSameRules() {
        let safeLink = "https://eur01.safelinks.protection.outlook.com/?url="
        let zoom = "https%3A%2F%2Fzoom.us%2Fj%2F123456789"
        let nested = (safeLink + zoom).addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        for text in [
            safeLink + "https%3A%2F%2Fevil.example%2Fj%2F123456789",
            safeLink + "https%3A%2F%2Fzoom.us.evil.example%2Fj%2F123456789",
            safeLink + "javascript%3Ahttps%3A%2F%2Fzoom.us%2Fj%2F123456789",
            safeLink + nested,
            "https://safelinks.protection.outlook.com.evil.example/?url=" + zoom,
            "https://eur01.safelinks.protection.outlook.com@evil.example/?url=" + zoom,
            "https://www.google.com.evil.example/url?q=" + zoom,
            "https://www.google.com/search?q=" + zoom,
            "https://evil.example/url?q=" + zoom,
        ] {
            XCTAssertTrue(parser.parse(text: text).isEmpty, text)
        }
    }

    func testABrowserTabWithALinkCheckerIsNoCall() {
        let tab = "https://www.google.com/url?q=https%3A%2F%2Fzoom.us%2Fj%2F123456789"
        XCTAssertNil(parser.parse(url: URL(string: tab)!))
    }

    func testGoogleMeetCodeAndLookupCanonicalize() {
        XCTAssertEqual(
            parser.parse(text: "Join https://meet.google.com/ABC-defg-HIJ?authuser=1.").first,
            CalendarMeetingCanonicalLink(provider: .googleMeet, identity: "abc-defg-hij")
        )
        XCTAssertEqual(
            parser.parse(text: "https://meet.google.com/lookup/Weekly-Planning?hs=122").first,
            CalendarMeetingCanonicalLink(provider: .googleMeet, identity: "lookup/weekly-planning")
        )
        XCTAssertEqual(
            parser.parse(text: "https://meet.google.com/meet/FPK-vsmc-dju?ijlm=1761596000&hs=187").first,
            CalendarMeetingCanonicalLink(provider: .googleMeet, identity: "fpk-vsmc-dju")
        )
    }

    func testFaceTimeWebPayloadIsOrderIndependentAndDeepLinkNormalizesTarget() {
        let first = parser.parse(text: "https://facetime.apple.com/join?token=abc&groupId=123&utm_source=calendar")
        let second = parser.parse(text: "https://facetime.apple.com/join?groupId=123&token=abc")
        let deep = parser.parse(text: "facetime://Alice%40Example.com")

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.first?.identity, "join/groupid=123&token=abc")
        XCTAssertEqual(deep.first, CalendarMeetingCanonicalLink(
            provider: .faceTime,
            identity: "target/alice@example.com"
        ))
    }

    func testKonturTalkRoomLinksCanonicalizePerSpace() {
        XCTAssertEqual(
            parser.parse(text: "Join https://Acme.ktalk.ru/Weekly-Sync?pincode=1234.").first,
            CalendarMeetingCanonicalLink(provider: .konturTalk, identity: "acme.ktalk.ru/weekly-sync")
        )
        XCTAssertEqual(
            parser.parse(text: "Room: acme.ktalk.ru/k6v8zhtvwgxr/"),
            [CalendarMeetingCanonicalLink(provider: .konturTalk, identity: "acme.ktalk.ru/k6v8zhtvwgxr")]
        )
        XCTAssertNotEqual(
            parser.parse(text: "https://acme.ktalk.ru/weekly-sync"),
            parser.parse(text: "https://other.ktalk.ru/weekly-sync"),
            "Rooms with the same name in different spaces are different meetings"
        )
    }

    func testKonturTalkRejectsAppPagesAndLookalikes() {
        let text = """
        https://acme.ktalk.ru/
        https://acme.ktalk.ru/chats
        https://acme.ktalk.ru/calendar
        https://acme.ktalk.ru/recordings/abc123
        https://acme.ktalk.ru/room.name
        https://ktalk.ru/weekly-sync
        https://acme.ktalk.ru.evil.example/weekly-sync
        https://acme.other.ktalk.ru/weekly-sync
        https://acmektalk.ru/weekly-sync
        """

        XCTAssertTrue(parser.parse(text: text).isEmpty)
    }

    func testRejectsLookalikesHomepagesTitlesAndInvalidSchemes() {
        let text = """
        Zoom meeting
        https://zoom.us/
        https://zoom.us/j/not-a-meeting
        https://zoom.us.evil.example/j/123
        https://teams.microsoft.com/
        https://meet.google.com/not-a-code
        https://meet.google.com/meet/not-a-code
        javascript:https://meet.google.com/abc-defg-hij
        """

        XCTAssertTrue(parser.parse(text: text).isEmpty)
        XCTAssertTrue(parser.parse(eventURL: nil, location: "Zoom", notes: nil).isEmpty)
    }

    func testOccurrenceDigestUsesStableIdentifierAndActualStartOnly() {
        let start = Date(timeIntervalSince1970: 2_000_000_000.125)
        let first = makeCalendarMeetingTestOccurrence(eventID: "series", start: start, title: "First")
        let renamed = makeCalendarMeetingTestOccurrence(eventID: "series", start: start, title: "Renamed")
        let moved = makeCalendarMeetingTestOccurrence(
            eventID: "series",
            start: start.addingTimeInterval(60),
            title: "First"
        )

        XCTAssertEqual(first.occurrenceDigest, renamed.occurrenceDigest)
        XCTAssertNotEqual(first.occurrenceDigest, moved.occurrenceDigest)
        XCTAssertEqual(first.occurrenceDigest.count, 64)
        XCTAssertFalse(first.occurrenceDigest.contains("series"))
    }
}

final class RecordingTranscriptMarkdownRendererTests: XCTestCase {
    func testRendersFlatObsidianPropertiesAndTranscriptBody() throws {
        let metadata = makeCalendarMeetingTranscriptMetadata(
            title: "Planning: \"Q3\"\nReview",
            location: "Room A\\B\nFloor 2"
        )
        let document = RecordingTranscriptDocument(
            text: "First line\n\n- Action item",
            calendarEvent: metadata
        )
        let timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))

        let markdown = RecordingTranscriptMarkdownRenderer.render(
            document,
            timeZone: timeZone
        )

        XCTAssertEqual(markdown, #"""
        ---
        type: "meeting-transcript"
        schemaVersion: 1
        title: "Planning: \"Q3\"\nReview"
        date: 2033-05-18
        startDate: 2033-05-18T03:33:20
        endDate: 2033-05-18T04:33:20
        timeZone: "GMT"
        location: "Room A\\B\nFloor 2"
        organizer: "Ada Organizer <ada@example.com> (accepted)"
        attendees:
          - "Marco Attendee <marco@example.com> (accepted, current-user)"
        eventIdentifier: "event-1"
        ---

        # Planning: "Q3" Review

        First line

        - Action item

        """#)
    }
}

func makeCalendarMeetingTestOccurrence(
    eventID: String = "event-1",
    start: Date = Date(timeIntervalSince1970: 2_000_000_000),
    duration: TimeInterval = 3_600,
    title: String = "Planning",
    calendarID: String = "calendar-1",
    participation: CalendarMeetingParticipationStatus = .accepted,
    links: [CalendarMeetingCanonicalLink] = [
        CalendarMeetingCanonicalLink(provider: .zoom, identity: "j/123456789")
    ],
    hasOtherParticipants: Bool = true
) -> CalendarMeetingOccurrence {
    CalendarMeetingOccurrence(
        eventIdentifier: eventID,
        occurrenceStart: start,
        startDate: start,
        endDate: start.addingTimeInterval(duration),
        title: title,
        calendarID: calendarID,
        participationStatus: participation,
        meetingLinks: links,
        hasOtherParticipants: hasOtherParticipants
    )
}

func makeCalendarMeetingTranscriptMetadata(
    eventIdentifier: String = "event-1",
    title: String = "Planning",
    startDate: Date = Date(timeIntervalSince1970: 2_000_000_000),
    endDate: Date = Date(timeIntervalSince1970: 2_000_003_600),
    location: String? = "Conference Room",
    organizer: CalendarMeetingParticipant? = CalendarMeetingParticipant(
        name: "Ada Organizer",
        emailAddress: "ada@example.com",
        status: .accepted,
        isCurrentUser: false
    ),
    attendees: [CalendarMeetingParticipant] = [
        CalendarMeetingParticipant(
            name: "Marco Attendee",
            emailAddress: "marco@example.com",
            status: .accepted,
            isCurrentUser: true
        )
    ]
) -> CalendarMeetingTranscriptMetadata {
    CalendarMeetingTranscriptMetadata(
        eventIdentifier: eventIdentifier,
        title: title,
        startDate: startDate,
        endDate: endDate,
        location: location,
        organizer: organizer,
        attendees: attendees
    )
}

final class RecordingMeetingMatchingTests: XCTestCase {
    /// Issue #1081: of two meetings back to back, the one the recording mostly falls
    /// into comes first, also when the recording started a few minutes late.
    func testEventsDuringTheRecordingComeFirstTheBestMatchFirst() {
        let base = Date(timeIntervalSince1970: 2_000_000_000)
        func event(_ title: String, _ startMinute: Double, _ endMinute: Double) -> CalendarMeetingTranscriptMetadata {
            makeCalendarMeetingTranscriptMetadata(
                eventIdentifier: title,
                title: title,
                startDate: base.addingTimeInterval(startMinute * 60),
                endDate: base.addingTimeInterval(endMinute * 60)
            )
        }
        let recording = DateInterval(start: base.addingTimeInterval(3 * 60), end: base.addingTimeInterval(65 * 60))
        let events = [
            event("Lunch", 120, 180),
            event("Next meeting", 60, 120),
            event("Focus block", -60, 240),
            event("Planning", 0, 60),
            event("Breakfast", -120, -60),
            event("Planning", 0, 60),
        ]

        XCTAssertEqual(
            RecordingMeetingMatching.sorted(events, recording: recording).map(\.title),
            ["Planning", "Focus block", "Next meeting", "Lunch", "Breakfast"]
        )
        XCTAssertTrue(RecordingMeetingMatching.overlaps(event("Next meeting", 60, 120), recording: recording))
        XCTAssertFalse(RecordingMeetingMatching.overlaps(event("Lunch", 120, 180), recording: recording))
    }

    func testSearchCoversEveryDayTheRecordingTouches() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let start = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 23, minute: 30)))
        let interval = RecordingMeetingMatching.searchInterval(
            for: DateInterval(start: start, duration: 60 * 60),
            calendar: calendar
        )

        XCTAssertEqual(interval.start, calendar.date(from: DateComponents(year: 2026, month: 12, day: 15)))
        XCTAssertEqual(interval.end, calendar.date(from: DateComponents(year: 2026, month: 12, day: 17)))
    }
}

/// Issue #2212: a meeting that is in no selected calendar, entered by hand.
final class ManualMeetingTests: XCTestCase {
    func testAttendeesAreReadAsNamesAndEmailAddresses() {
        let attendees = ManualMeetingAttendees.parse(
            "Anna Berg, ben@example.com; Carla Diaz <carla@example.com>\r\n\n anna berg ,BEN@example.com, <>"
        )

        XCTAssertEqual(attendees.map(\.name), ["Anna Berg", nil, "Carla Diaz"])
        XCTAssertEqual(attendees.map(\.emailAddress), [nil, "ben@example.com", "carla@example.com"])
        XCTAssertTrue(attendees.allSatisfy { $0.status == .unknown && !$0.isCurrentUser })
        XCTAssertEqual(
            ManualMeetingAttendees.text(of: attendees),
            "Anna Berg, ben@example.com, Carla Diaz <carla@example.com>"
        )
        XCTAssertEqual(ManualMeetingAttendees.parse(ManualMeetingAttendees.text(of: attendees)), attendees)
    }

    func testAManualMeetingTakesTheRecordingsTimeAndKeepsItsIdentityWhenEdited() throws {
        let recording = DateInterval(start: Date(timeIntervalSince1970: 2_000_000_000), duration: 25 * 60)
        let attendees = ManualMeetingAttendees.parse("Anna Berg, ben@example.com")

        XCTAssertNil(CalendarMeetingTranscriptMetadata.manual(title: "  \n", attendees: attendees, recording: recording))
        let meeting = try XCTUnwrap(
            CalendarMeetingTranscriptMetadata.manual(title: " Design review ", attendees: attendees, recording: recording)
        )
        XCTAssertEqual(meeting.title, "Design review")
        XCTAssertEqual(meeting.startDate, recording.start)
        XCTAssertEqual(meeting.endDate, recording.end)
        XCTAssertNil(meeting.organizer)
        XCTAssertNil(meeting.location)
        XCTAssertEqual(meeting.attendees, attendees)
        XCTAssertTrue(meeting.isManual)
        XCTAssertFalse(makeCalendarMeetingTranscriptMetadata(title: "Weekly sync").isManual)

        let edited = try XCTUnwrap(CalendarMeetingTranscriptMetadata.manual(
            title: "Design review 2",
            attendees: [],
            recording: recording,
            identifier: meeting.eventIdentifier
        ))
        XCTAssertEqual(edited.eventIdentifier, meeting.eventIdentifier)

        let markdown = RecordingTranscriptMarkdownRenderer.render(
            RecordingTranscriptDocument(text: "Hello.", calendarEvent: meeting),
            timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        )
        XCTAssertTrue(markdown.contains(#"title: "Design review""#), markdown)
        XCTAssertTrue(markdown.contains("attendees:\n  - \"Anna Berg"), markdown)
        XCTAssertTrue(markdown.contains("  - \"ben@example.com"), markdown)
    }
}
