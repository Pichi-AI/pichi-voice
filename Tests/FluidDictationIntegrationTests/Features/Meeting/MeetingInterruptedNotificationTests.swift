@testable import FluidVoice_Debug
import UserNotifications
import XCTest

/// A meeting that stops recording by itself must not end silently.
@MainActor
final class MeetingInterruptedNotificationTests: XCTestCase {
    func testOnlyAnUnexpectedStopNotifiesThePerson() throws {
        let facts = MeetingRecordingFacts(communicationModuleID: nil, mode: .onlineCall, duration: 60)
        func content(_ stop: MeetingRecordingStopKind) -> UNNotificationContent? {
            NotificationService.interruptedMeetingContent(
                for: .recordingFinished(facts, stop: stop, mute: MeetingRecordingMuteFacts())
            )
        }

        let interrupted = try XCTUnwrap(content(.unexpected))
        XCTAssertEqual(interrupted.title, AppLocalization.text("Meeting recording was interrupted"))
        XCTAssertFalse(interrupted.body.isEmpty)
        XCTAssertEqual(interrupted.userInfo[NotificationService.UserInfoKey.kind] as? String,
                       NotificationService.Kind.meetingRecordingInterrupted)
        XCTAssertNil(content(.stopped), "The person pressed Stop")
        XCTAssertNil(content(.stopFailed), "The person pressed Stop and sees the result in the window")
    }

    func testInterruptedMeetingTextIsRussianInTheRussianInterface() {
        let body = AppLocalization.text("The meeting is no longer being recorded. Click to see what was saved.",
                                        language: .russian, bundle: .main)
        XCTAssertEqual(body, "Встреча больше не записывается. Нажмите, чтобы посмотреть, что сохранилось.")
    }
}
