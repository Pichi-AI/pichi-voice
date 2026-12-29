#if os(macOS)
@testable import FluidVoice_Debug
import Foundation
import XCTest

final class MeetingCalendarAdmissionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let room = "https://meet.google.com/abc-defg-hij"

    private func invite(
        _ fields: [String?], title: String? = "Review", calendar: String = "work",
        offset: Double = 60, id: String? = "test"
    ) -> MeetingCalendarEvent? {
        let summary = MeetingInviteSummary(
            id: id ?? "",
            title: title ?? "",
            start: self.start.addingTimeInterval(offset),
            end: self.start.addingTimeInterval(offset + 1800)
        )
        return EventKitMeetingCalendarProvider.invitation(
            summary,
            calendarID: calendar,
            allDay: false,
            cancelled: false,
            declined: false,
            fields: fields
        )
    }

    func testExcludeBeforeOpeningTheDescriptionOrConstructingAttendees() {
        var reads = 0
        func fields() -> [String?] { reads += 1; return [self.room] }
        for (allDay, cancelled, declined, duration) in [
            (true, false, false, 120), (false, true, false, 120),
            (false, false, true, 120), (false, false, false, 0), (false, false, false, -15)
        ] {
            let summary = MeetingInviteSummary(
                id: "",
                title: "Invite",
                start: self.start,
                end: self.start.addingTimeInterval(Double(duration))
            )
            XCTAssertNil(EventKitMeetingCalendarProvider.invitation(
                summary,
                calendarID: "work",
                allDay: allDay,
                cancelled: cancelled,
                declined: declined,
                fields: fields()
            ))
        }
        XCTAssertEqual(reads, 0)
    }

    func testOnlyAConcreteJoinURLCanReachTheCard() throws {
        for text in ["", "Meet with video", "Zoom 000 000 000", "https://calendar.google.com/calendar/event?eid=test",
                     "https://meet.google.com", "https://zoom.us/recording/details", "sip:abc@example.com"] {
            XCTAssertNil(self.invite([text], title: "Встреча в Teams"))
        }
        for field in 0..<4 {
            var values = [String?](repeating: nil, count: 4)
            values[field] = self.room + "?authuser=example"
            let meeting = try XCTUnwrap(self.invite(values))
            XCTAssertEqual(meeting.callLinks, [.init(service: .googleMeet, room: "abc-defg-hij")])
            XCTAssertTrue(meeting.attendees.isEmpty)
            let json = try XCTUnwrap(String(data: JSONEncoder().encode(meeting), encoding: .utf8))
            XCTAssertFalse(json.contains("authuser"))
        }
        let inTitle = try XCTUnwrap(self.invite([], title: "Grooming \(self.room)?authuser=example"))
        XCTAssertEqual(inTitle.title, "Grooming")
        let noName = try XCTUnwrap(self.invite([self.room], title: nil))
        XCTAssertFalse(noName.title.isEmpty)
    }

    @MainActor
    func testDirectTitlePrivacySurvivesReloadAndKeepsPreviouslyTypedAndAppleTitles() throws {
        let direct = try XCTUnwrap(self.invite([self.room], title: "Sensitive subject", calendar: "direct.41"))
        let apple = try XCTUnwrap(self.invite([self.room], title: "Apple subject", calendar: "work"))
        var session = PichiMeetingUIFixtures.session("Meeting", state: .completed, mode: .onlineCall)
        session.defaultTitleBase = "Meeting"
        session.linkCalendarEvent(direct, source: .automatic)
        let stored = try JSONEncoder().encode(session)
        session = try JSONDecoder().decode(MeetingSession.self, from: stored)
        XCTAssertEqual(session.displayTitle, direct.title)
        XCTAssertEqual(session.titleForProcessing(session.displayTitle), AppLocalization.text("Online call"))
        session.unlinkCalendarEvent(declined: true)
        XCTAssertEqual(session.title, "Meeting")
        session.linkCalendarEvent(apple, source: .automatic)
        XCTAssertEqual(session.titleForProcessing(session.title), apple.title)
        session.unlinkCalendarEvent(declined: true)
        session.defaultTitleBase = nil
        session.title = direct.title
        session.linkCalendarEvent(direct, source: .user)
        XCTAssertNil(session.calendarLink?.replacedTitle)
        XCTAssertEqual(session.titleForProcessing(session.title), direct.title)
    }

    func testCalendarSelectionSeriesAndCrossCalendarCopiesDoNotConfuseRooms() throws {
        let first = try XCTUnwrap(self.invite([self.room], calendar: "personal"))
        let recurring = try XCTUnwrap(self.invite([self.room], calendar: "personal", offset: 86460))
        XCTAssertNotEqual(first.id, recurring.id)
        let other = try XCTUnwrap(self.invite([self.room], calendar: "work", offset: 120))
        var plain = first
        plain.callLinks = []
        var serviceOnly = first
        serviceOnly.callLinks = [MeetingCallLink(service: .zoom)]
        var legacy = first
        legacy.callLinks = nil
        XCTAssertNil(MeetingInviteSummary.nextConference(in: [plain, serviceOnly, legacy], excluding: [], after: self.start))
        XCTAssertNil(MeetingInviteSummary.nextConference(in: [first], excluding: ["personal"], after: self.start))
        let next = MeetingInviteSummary.nextConference(in: [recurring, first, other], excluding: ["personal"], after: self.start)
        XCTAssertEqual(next, MeetingInviteSummary(other))
        let url = "https://us02web.zoom.us/j/81234567890"
        let a = try XCTUnwrap(self.invite([self.room, url], calendar: "personal"))
        let b = try XCTUnwrap(self.invite([url, self.room], calendar: "work"))
        XCTAssertEqual(MeetingCalendarEventMatcher.match(
            events: [a, b],
            recordingStart: self.start,
            call: .init(service: .zoom),
            calendarOrder: ["work"]
        ), .matched(b))
    }
}
#endif
