@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingInviteLinkTests: XCTestCase {
    private let meet = MeetingCallLink(service: .googleMeet, room: "abc-defg-hij")

    func testCalendarInvitationAndBrowserTabUseTheSameIdentity() throws {
        for (link, service, room) in [
            ("https://meet.google.com/abc-defg-hij?authuser=1", MeetingCallService.googleMeet, "abc-defg-hij"),
            ("HTTPS://MEET.GOOGLE.COM:443/meet/ABC-DEFG-HIJ/", .googleMeet, "abc-defg-hij"),
            ("https://us02web.zoom.us/j/81234567890?pwd=not-saved", .zoom, "81234567890"),
            ("https://zoom.us/s/123456789", .zoom, "123456789"),
            ("https://app.zoom.us/wc/1234567890/join", .zoom, "1234567890"),
            ("https://zoom.us/wc/join/1234567890", .zoom, "1234567890"),
            ("https://example.zoom.us/my/Planning", .zoom, "my/planning"),
            ("https://teams.microsoft.com/l/meetup-join/19%3Ameeting_ABC%40thread.v2/0?context=not-saved", .teams, "19:meeting_abc@thread.v2"),
            ("https://teams.microsoft.com/meet/1234567890123?p=not-saved", .teams, "1234567890123"),
            ("https://teams.live.com/meet/1234567890123", .teams, "1234567890123"),
            ("https://teams.live.com/v2/meet/1234567890123", .teams, "1234567890123"),
            ("https://telemost.yandex.ru/j/1234567890", .yandexTelemost, "1234567890"),
            ("https://telemost.yandex.com/j/12345678901234?ticket=not-saved", .yandexTelemost, "12345678901234"),
            ("https://sample.ktalk.ru/team-room", .konturTalk, "sample/team-room"),
            ("https://sample.webex.com/meet/user.one", .webex, "sample/user.one"),
            ("https://sample.webex.com/join/weekly", .webex, "sample/weekly"),
            ("https://my.mts-link.ru/j/12345678/1234567", .mtsLink, "12345678/1234567")
        ] {
            let url = try XCTUnwrap(URL(string: link))
            let invitation = try XCTUnwrap(MeetingCallLink.invitationLink(url), link)
            XCTAssertEqual(invitation, MeetingCallLink(service: service, room: room))
            XCTAssertEqual(invitation, MeetingCallLink(host: try XCTUnwrap(url.host), path: url.path))
            XCTAssertEqual(MeetingCallLink.invitationLinks(in: link), [invitation])
        }
    }

    func testAnExplicitHTTPSRoomIsRequiredEvenOnAnApprovedDomain() throws {
        for address in [
            "https://meet.google.com/", "https://meet.google.com/lookup/signup", "https://meet.google.com/123-4567-890",
            "https://meet.google.com/xxx-xxxx-xxx", "https://zoom.us/j/0000000000", "https://sample.ktalk.ru/placeholder",
            "https://meet.google.com/abc-defg-hij/more", "https://meet.google.com//abc-defg-hij",
            "https://meet.google.com/meet%2Fabc-defg-hij", "https://meet.google.com/abc-defg-hij%0A",
            "https://zoom.us/j", "https://zoom.us/j/000", "https://zoom.us/j/123456789/password",
            "https://zoom.us/wc/doc/123456789", "https://zoom.us/wc/123456789/login", "https://zoom.us/test",
            "https://teams.microsoft.com/l/meetup-join/placeholder/0", "https://teams.live.com/meet/join",
            "https://teams.microsoft.com/meeting", "https://teams.microsoft.com/v2/",
            "https://telemost.yandex.ru/j/not-a-room", "https://telemost.yandex.ru/j/1234567890/test",
            "https://telemost.yandex.ru/j", "https://ktalk.ru/room", "https://sample.ktalk.ru/",
            "https://help.ktalk.ru/weekly", "https://sample.ktalk.ru/settings", "https://sample.ktalk.ru/test-webrtc",
            "https://sample.ktalk.ru/redirect?next=meeting", "https://sample.ktalk.ru/admin/weekly",
            "https://webex.com/", "https://sample.webex.com/meeting", "https://help.webex.com/meet/foo",
            "https://my.mts-link.ru/j/123", "https://events.mts-link.ru/test/123/456",
            "https://meet.google.com.example.org/abc-defg-hij", "https://fauxzoom.us/j/123456789",
            "https://person@meet.google.com/abc-defg-hij", "https://meet.google.com@other.invalid/abc-defg-hij",
            "https://meet.google.com:444/abc-defg-hij", "https://x:example@sample.ktalk.ru/weekly",
            "meet.google.com/abc-defg-hij", "http://meet.google.com/abc-defg-hij", "//meet.google.com/abc-defg-hij"
        ] {
            XCTAssertNil(MeetingCallLink.invitationLink(try XCTUnwrap(URL(string: address))), address)
            XCTAssertEqual(MeetingCallLink.invitationLinks(in: address), [], address)
        }
    }

    func testPlainTextHTMLAndDuplicatesAcrossCalendarFields() {
        let notes = """
        Тема на русском. Ссылка на звонок (https://meet.google.com/abc-defg-hij).
        https://meet.google.com/abc-defg-hij?authuser=1.
        <a href="https://us02web.zoom.us/j/81234567890?pwd=private&amp;src=calendar">Join Zoom</a>
        <A target='_blank' HREF = 'https://telemost.yandex.ru/j/1234567890'><b>Войти</b></A>
        <https://team.ktalk.ru/call-1>
        """
        XCTAssertEqual(MeetingCallLink.invitationLinks(in: notes), [
            self.meet, .init(service: .zoom, room: "81234567890"), .init(service: .yandexTelemost, room: "1234567890"),
            .init(service: .konturTalk, room: "team/call-1")
        ])
        XCTAssertEqual(MeetingCallLink.invitationLinks(in: "https://meet.google.com/abc-defg-hij."), [self.meet])
        XCTAssertEqual(MeetingCallLink.invitationLinks(in: "https://team.ktalk.ru/call-1 https://other.ktalk.ru/call-1").count, 2)
    }

    func testDoNotReadNestedURLsRedirectsOrAnAnchorsDisplayTextAsRooms() {
        let direct = "https://meet.google.com/abc-defg-hij"
        for notes in [
            "https://example.invalid/?to=\(direct)", "https://example.invalid/redirect/\(direct)",
            "https://example.invalid/?to=https%3A%2F%2Fmeet.google.com%2Fabc-defg-hij",
            "mailto:person@example.invalid?body=\(direct)", "https://meet.google.com/?next=\(direct)",
            "<a href=\"https://example.invalid\">\(direct)</a>", "<a href='https://example.invalid/?to=\(direct)'>Join</a>",
            "<!-- \(direct) -->", "<img src='\(direct)'>", "Google Meet, Teams, Zoom, Контур.Толк"
        ] {
            XCTAssertEqual(MeetingCallLink.invitationLinks(in: notes), [], notes)
        }
    }

    func testLegacyRecordAndNewLinkDoNotPersistQueryOrFragment() throws {
        let old = try JSONDecoder().decode(MeetingCallLink.self, from: Data(#"{"service":"zoom"}"#.utf8))
        XCTAssertNil(old.room)
        let invitation = try XCTUnwrap(MeetingCallLink.invitationLinks(in: "https://zoom.us/j/123456789?pwd=synthetic#fragment").first)
        let data = try JSONEncoder().encode(invitation)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(object, ["service": "zoom", "room": "123456789"])
    }
}
