import Foundation
import XCTest
@testable import TypeWhisper

final class MeetingJoinLinkParserTests: XCTestCase {
    private let parser = MeetingJoinLinkParser()

    private func opened(_ text: String) -> String? {
        parser.joinLink(inText: text)?.url.absoluteString
    }

    func testJoinPagesOfKnownServicesAreFound() {
        let links: [(String, MeetingJoinService)] = [
            ("https://us02web.zoom.us/j/12345678901?pwd=aBc.1", .zoom),
            ("https://acme.zoom.us/my/alex.example", .zoom),
            ("https://zoom.us/w/123456789?tk=abc", .zoom),
            ("https://acme.zoomgov.com/wc/join/1234567890", .zoom),
            ("https://teams.microsoft.com/l/meetup-join/19%3ameeting_AbC%40thread.v2/0?context=%7b%22Tid%22%3a%221%22%7d", .teams),
            ("https://teams.microsoft.com/meet/2345678901234?p=aBcDeF", .teams),
            ("https://teams.live.com/meet/9876543210123?p=x", .teams),
            ("https://meet.google.com/abc-defg-hij", .googleMeet),
            ("https://acme.webex.com/acme/j.php?MTID=m1234abcd", .webex),
            ("https://acme.webex.com/meet/alex.example", .webex),
            ("https://acme.webex.com/wbxmjs/joinservice/sites/acme/meeting/download/abc123", .webex),
            ("https://facetime.apple.com/join#v=1&p=abc&k=def", .faceTime),
            ("https://acme.ktalk.ru/weekly", .konturTalk),
            ("https://global.gotomeeting.com/join/123456789", .goTo),
            ("https://meet.goto.com/123456789", .goTo),
            ("https://v.ringcentral.com/join/123456789", .ringCentral),
            ("https://acme.whereby.com/design", .whereby),
            ("https://meet.jit.si/ExampleRoom", .jitsi),
            ("https://app.slack.com/huddle/T0123/C0456", .slack),
        ]
        for (url, service) in links {
            let link = parser.joinLink(eventURL: URL(string: url), location: nil, notes: nil)
            XCTAssertEqual(link?.service, service, url)
            XCTAssertEqual(link?.url.absoluteString, url, "The link keeps its passcode and is otherwise unchanged")
        }
    }

    func testOnlyJoinPagesOfTheRealHostsAreOpened() {
        for text in [
            "https://zoom.us.evil.example/j/123456789",
            "https://evil-zoom.us/j/123456789",
            "evil-zoom.us/j/123456789",
            "https://zoom.us@evil.example/j/123456789",
            "https://name:secret@zoom.us/j/123456789",
            "https://evil.example\\@zoom.us/j/123456789",
            "https://zoom.us:8443/j/123456789",
            "https://z\u{043E}om.us/j/123456789",
            "https://evil.example/zoom.us/j/123456789",
            "https://evil.example/?next=https://zoom.us/j/123456789",
            "https://zoom.us/pricing",
            "https://zoom.us/j/123456789/../../oauth/authorize",
            "https://zoom.us/j/123456789%2F..%2Foauth",
            "https://teams.microsoft.com/meetingOptions/?threadId=19_meeting",
            "https://teams.microsoft.com/l/app/12345",
            "https://teams.microsoft.com/l/meetup-join/%2e%2e/0",
            "https://meet.google.com/landing",
            "https://help.webex.com/article/abc",
            "https://acme.webex.com/acme/globalcallin.php?MTID=m1",
            "https://acme.webex.com/acme/j.php",
            "https://acme.webex.com/webappng/sites/acme/meeting/../../../../pricing",
            "https://acme.webex.com/webappng/sites/acme/meeting/%2E./pricing",
            "https://meet.jit.si/%2e%2e",
            "https://meet.goto.com/../x",
            "https://facetime.apple.com/join",
            "https://whereby.com/pricing",
            "https://evilwhereby.com/room",
            "https://example.com/agenda",
            "javascript:zoom.us/j/123456789",
            "name@zoom.us/j/123456789",
            "file:///Applications/Calculator.app",
            "facetime:someone@example.com",
            "tel:+15550100",
            "x-evil://zoom.us/j/123456789",
            "",
        ] {
            XCTAssertNil(opened(text), text)
        }
        XCTAssertNil(parser.joinLink(
            eventURL: URL(string: "file:///Applications/Calculator.app"),
            location: "Room 4",
            notes: nil
        ))
    }

    func testEveryLinkOpensAsHTTPS() {
        XCTAssertEqual(opened("http://zoom.us/j/123456789"), "https://zoom.us/j/123456789")
        XCTAssertEqual(opened("Join at acme.zoom.us/j/123456789."), "https://acme.zoom.us/j/123456789")
        XCTAssertEqual(
            opened("zoommtg://zoom.us/join?action=join&confno=123456789&pwd=a%26b&cmd=run"),
            "https://zoom.us/j/123456789?pwd=a%26b",
            "Only the number and the passcode of an app link are used"
        )
        XCTAssertNil(opened("zoommtg://evil.example/join?confno=123456789"))
        XCTAssertNil(opened("zoommtg://meet.goto.com/join?confno=123456789"), "A Zoom link opens Zoom")
        XCTAssertEqual(
            opened("zoommtg://us02web.zoom.us/join?confno=123456789"), "https://us02web.zoom.us/j/123456789"
        )
        XCTAssertEqual(
            opened("msteams:/l/meetup-join/19%3ameeting_a%40thread.v2/0"),
            "https://teams.microsoft.com/l/meetup-join/19%3ameeting_a%40thread.v2/0"
        )
        XCTAssertNil(opened("msteams://evil.example/l/meetup-join/19%3ameeting_a%40thread.v2/0"))
    }

    func testLinkCheckersAreUnwrappedAndTheirTargetPassesTheSameRules() {
        let safeLink = "https://eur01.safelinks.protection.outlook.com/?url="
        XCTAssertEqual(
            opened(safeLink + "https%3A%2F%2Fteams.microsoft.com%2Fmeet%2F2345678901234%3Fp%3DaB&amp;data=05%7C01"),
            "https://teams.microsoft.com/meet/2345678901234?p=aB"
        )
        XCTAssertEqual(
            opened("https://www.google.com/url?q=https%3A%2F%2Fzoom.us%2Fj%2F123456789%3Fpwd%3Dx&sa=D"),
            "https://zoom.us/j/123456789?pwd=x"
        )
        XCTAssertNil(opened(safeLink + "https%3A%2F%2Fevil.example%2F"))
        XCTAssertNil(opened("https://safelinks.protection.outlook.com.evil.example/?url=https%3A%2F%2Fzoom.us%2Fj%2F123456789"))
        let nested = safeLink + (safeLink + "https%3A%2F%2Fzoom.us%2Fj%2F123456789")
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        XCTAssertNil(opened(nested), "Only one level is unwrapped")
    }

    func testTheEventsOwnLinkWinsThenLocationThenTheFirstInTheNotes() {
        let notes = """
        Agenda: https://example.com/doc (from https://zoom.us/pricing)
        Join: <https://zoom.us/j/111111111?pwd=a&amp;from=mail>
        Last week: https://zoom.us/j/222222222
        """
        let meet = "https://meet.google.com/abc-defg-hij"
        let webex = "https://acme.webex.com/meet/alex"

        XCTAssertEqual(
            parser.joinLink(eventURL: URL(string: meet), location: webex, notes: notes)?.service, .googleMeet
        )
        XCTAssertEqual(
            parser.joinLink(eventURL: URL(string: "https://example.com"), location: "Room 4; \(webex)", notes: notes)?.service,
            .webex
        )
        XCTAssertEqual(
            parser.joinLink(eventURL: nil, location: "Room 4", notes: notes)?.url.absoluteString,
            "https://zoom.us/j/111111111?pwd=a&from=mail"
        )
    }

    func testOnlyALinkInATextLosesThePunctuationAfterIt() {
        func link(ofEvent url: String) -> String? {
            parser.joinLink(eventURL: URL(string: url), location: nil, notes: nil)?.url.absoluteString
        }
        XCTAssertEqual(link(ofEvent: "https://zoom.us/j/123456789?pwd=abc*"), "https://zoom.us/j/123456789?pwd=abc*")
        XCTAssertEqual(
            link(ofEvent: "zoommtg://zoom.us/join?confno=123456789&pwd=abc*"), "https://zoom.us/j/123456789?pwd=abc*"
        )
        XCTAssertEqual(
            opened("(https://www.google.com/url?q=https%3A%2F%2Fzoom.us%2Fj%2F123456789%3Fpwd%3Dabc*&sa=D)."),
            "https://zoom.us/j/123456789?pwd=abc*"
        )
        for text in [
            "https://zoom.us/j/123456789?pwd=abc*",
            "Join Zoom Meeting\r\n https://zoom.us/j/123456789?pwd=abc* \r\nMeeting ID: 123 456 789",
            "Join: <https://zoom.us/j/123456789?pwd=abc*>, then wait",
            "<a href=\"https://zoom.us/j/123456789?pwd=abc*\">Join</a>",
        ] {
            XCTAssertEqual(opened(text), "https://zoom.us/j/123456789?pwd=abc*", text)
        }
        XCTAssertEqual(opened("Join (https://zoom.us/j/123456789?pwd=abc)."), "https://zoom.us/j/123456789?pwd=abc")
        XCTAssertEqual(opened("https://zoom.us/j/123456789?pwd=abc, room 4"), "https://zoom.us/j/123456789?pwd=abc")
        XCTAssertEqual(opened("https://zoom.us/j/123456789."), "https://zoom.us/j/123456789")
        XCTAssertEqual(link(ofEvent: "https://zoom.us/j/123456789."), "https://zoom.us/j/123456789")
    }

    func testTheSameCallHasOneIdentityWithoutItsPasscode() throws {
        let regional = try XCTUnwrap(parser.joinLink(inText: "https://us02web.zoom.us/j/123456789?pwd=secret"))
        let vanity = try XCTUnwrap(parser.joinLink(inText: "https://acme.zoom.us/wc/join/123456789"))
        XCTAssertEqual(regional.identity, vanity.identity)
        XCTAssertFalse(regional.identity.contains("secret"))
    }
}
