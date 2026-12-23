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

    /// An unexpected stop queues a transcription, and its mere presence made the page and the menu say that
    /// the transcription was interrupted.
    func testARecordingThatStoppedByItselfIsNamedAsSuchOnThePageAndInTheMenu() throws {
        var session = PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Lost call", state: .interrupted))
        session.events = [.init(id: UUID(), occurredAt: Date(), kind: .captureStoppedUnexpectedly, trackID: nil, detail: nil)]
        let manager = MenuBarManager()
        defer { manager.configureMeetingShortcutForTesting(state: .idle) {} }

        func assertNamed(_ stage: MeetingProcessingStage, title: String, message: String, line: UInt = #line) {
            session.processingAttempts = [MeetingProcessingAttempt(
                id: UUID(), startedAt: Date(), completedAt: nil, stage: stage,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: nil, asrModel: nil,
                diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil
            )]
            let canvas = MeetingFailureCanvas(session: session, message: "", isRetrying: false, onRetrySession: { _ in },
                                              onRevealAudio: { _ in }, onRecordAgain: { _ in }, onClose: nil,
                                              notes: MeetingNotesModel { _, _ in throw CancellationError() })
            XCTAssertEqual(canvas.title, AppLocalization.text(title), line: line)
            XCTAssertEqual(MeetingTranscriptionCanvasState.interruptedMessage(for: session), message, line: line)
            manager.configureMeetingShortcutForTesting(state: .interrupted(session.id), session: session) {}
            XCTAssertEqual(manager.meetingAnnouncementForTesting, title, line: line)
        }
        assertNamed(.pending, title: "Meeting recording was interrupted",
                    message: "Recording was interrupted. Captured audio has been preserved on this Mac.")
        assertNamed(.transcribing, title: "Meeting transcription was interrupted",
                    message: "Transcription was interrupted. Captured audio is ready to retry.")
    }
}
