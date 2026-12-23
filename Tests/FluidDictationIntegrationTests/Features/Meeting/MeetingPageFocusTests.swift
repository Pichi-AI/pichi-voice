@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: what the page may show and offer while the coordinator finishes a meeting.
@MainActor
final class MeetingPageFocusTests: XCTestCase {
    private let busy = PichiMeetingUIFixtures.session("Busy", state: .processing, startedAt: Date())

    private func finishing(_ id: MeetingSessionID) -> [MeetingCoordinatorState] {
        [.stopping(id), .processing(id, .transcribing)]
    }

    func testOnlyLiveCaptureKeepsThePage() {
        let id = self.busy.id
        for state in self.finishing(id) + [.idle, .completed(id), .interrupted(id)] {
            XCTAssertTrue(MeetingPageFocus(state: state).canNavigate, "\(state)")
        }
        for state in [MeetingCoordinatorState.preparing(id), .recording(id), .recordingDegraded(id)] {
            XCTAssertFalse(MeetingPageFocus(state: state).canNavigate, "\(state)")
            XCTAssertNil(MeetingPageFocus(state: state).busySessionID)
            XCTAssertFalse(MeetingPageFocus(state: state, leftSessionIDs: [id]).isLeft, "Capture shows even if its page was left before")
        }
    }

    func testALeftMeetingStaysBehindThePageThroughItsResult() {
        let id = self.busy.id
        for state in self.finishing(id) + [.completed(id), .interrupted(id)] {
            XCTAssertTrue(MeetingPageFocus(state: state, leftSessionIDs: [id]).isLeft, "\(state)")
            XCTAssertFalse(MeetingPageFocus(state: state, leftSessionIDs: [UUID()]).isLeft, "\(state)")
            XCTAssertFalse(MeetingPageFocus(state: state).isLeft, "\(state)")
            XCTAssertTrue(MeetingPageFocus(state: state, isWaiting: { $0 == id }).isLeft, "\(state)")
        }
        XCTAssertFalse(MeetingPageFocus(state: .idle, leftSessionIDs: [id]).isLeft)
    }

    /// The person left one meeting, and another one continued by itself: neither may come back to the page.
    func testSeveralMeetingsStayBehindThePage() {
        let first = UUID(), second = UUID()
        for id in [first, second] {
            XCTAssertTrue(MeetingPageFocus(state: .processing(id, .transcribing), leftSessionIDs: [first, second]).isLeft)
            XCTAssertTrue(MeetingPageFocus(state: .completed(id), leftSessionIDs: [first, second]).isLeft)
        }
    }

    func testFinishingMeetingIsKnownWhateverItsOutcome() {
        let id = self.busy.id
        let failure = MeetingSessionFailure(id: UUID(), occurredAt: Date(), domain: .processing, code: "MeetingProbe.1",
                                            message: "Synthetic", recoverable: true)
        for state in self.finishing(id) + [.completed(id), .interrupted(id), .failed(id, failure)] {
            XCTAssertEqual(MeetingPageFocus(state: state).finishingSessionID, id, "\(state)")
        }
        for state in [MeetingCoordinatorState.idle, .preparing(id), .recording(id)] {
            XCTAssertNil(MeetingPageFocus(state: state).finishingSessionID, "\(state)")
        }
    }

    func testListShowsWhatEachUnfinishedMeetingIsDoing() {
        let id = self.busy.id
        let stage = MeetingCoordinatorState.processing(id, .identifyingSpeakers)
        XCTAssertEqual(MeetingPageFocus.activityText(for: id, state: stage, isWaiting: false),
                       MeetingProcessingCanvas.title(for: .identifyingSpeakers))
        XCTAssertEqual(MeetingPageFocus.activityText(for: id, state: .stopping(id), isWaiting: false),
                       MeetingProcessingCanvas.title(for: .saving))
        XCTAssertNil(MeetingPageFocus.activityText(for: UUID(), state: stage, isWaiting: false))
        XCTAssertEqual(MeetingPageFocus.activityText(for: UUID(), state: stage, isWaiting: true),
                       MeetingProcessingCanvas.title(for: .pending))
    }

    func testListHoldsTheLiveCopyOfTheMeetingBeingFinished() {
        let older = PichiMeetingUIFixtures.session("Older", state: .completed, startedAt: Date().addingTimeInterval(-3600))
        let state = MeetingCoordinatorState.processing(self.busy.id, .transcribing)
        XCTAssertEqual(MeetingPageFocus.listed([older], live: self.busy, state: state).map(\.id), [self.busy.id, older.id],
                       "A meeting history has not loaded yet is listed in its place")
        var renamed = self.busy
        renamed.title = "Renamed"
        XCTAssertEqual(MeetingPageFocus.listed([self.busy, older], live: renamed, state: state).map(\.title), ["Renamed", "Older"])
        XCTAssertEqual(MeetingPageFocus.listed([older], live: self.busy, state: .recording(self.busy.id)).map(\.id), [older.id])
        XCTAssertEqual(MeetingPageFocus.listed([older], live: nil, state: state).map(\.id), [older.id])
    }

    func testFinishingPagesOfferBackAndTheNextRecording() {
        let canvases: [MeetingTranscriptionCanvasState] = [
            .stopping(session: self.busy, trackHealth: [:], liveTranscript: .empty),
            .processing(session: self.busy, stage: .transcribing),
        ]
        for canvas in canvases {
            let actions = MeetingHeaderActions(screen: .canvas(canvas), isQuiescent: true, isSummaryRunning: false)
            XCTAssertTrue(actions.showsBack)
            XCTAssertTrue(actions.canGoBack)
            XCTAssertTrue(actions.showsNewRecording)
            XCTAssertTrue(actions.canStartRecording)
            XCTAssertFalse(actions.showsSettings)
            let closing = MeetingHeaderActions(screen: .canvas(canvas), isQuiescent: false, isSummaryRunning: false)
            XCTAssertTrue(closing.canGoBack, "Leaving never waits")
            XCTAssertFalse(closing.canStartRecording, "Start waits while the microphone is still closing")
        }
    }

    // MARK: - Meetings that wait for their turn

    func testWaitingMeetingsContinueInOrderAfterTheOneOnTheActiveSlot() {
        let first = UUID(), second = UUID()
        var waiting = MeetingWaitingProcessing()
        XCTAssertTrue(waiting.isEmpty)
        XCTAssertNil(waiting.next(activeSessionID: nil))
        waiting.add(.init(sessionID: first, languageCode: "ru"))
        waiting.add(.init(sessionID: second, languageCode: nil))
        waiting.add(.init(sessionID: first, languageCode: "en"))
        XCTAssertEqual(waiting.entries.map(\.sessionID), [first, second])
        waiting.add(.init(sessionID: first, languageCode: nil))
        XCTAssertEqual(waiting.next(activeSessionID: nil)?.languageCode, "en", "A later language choice wins")
        XCTAssertEqual(waiting.next(activeSessionID: second)?.sessionID, second)
        XCTAssertEqual(waiting.next(activeSessionID: UUID())?.sessionID, first)
        waiting.remove(first)
        XCTAssertFalse(waiting.contains(first))
        XCTAssertEqual(waiting.next(activeSessionID: nil)?.sessionID, second)
    }

    func testOnlyBusyResourcesAreWorthAnotherTry() {
        for error in [MeetingCoordinatorError.activityInProgress, .maintenanceInProgress, .dictationActive, .summaryInProgress] {
            XCTAssertTrue(MeetingWaitingProcessing.isTemporaryRefusal(error), "\(error)")
        }
        XCTAssertTrue(MeetingWaitingProcessing.isTemporaryRefusal(MeetingModelResidencyError.busy))
        XCTAssertTrue(MeetingWaitingProcessing.isTemporaryRefusal(ASRActivityError.activityInProgress(.fileTranscription)))
        for error in [MeetingCoordinatorError.noRecoverableAudio, .noActiveMeeting, .featureDisabled] {
            XCTAssertFalse(MeetingWaitingProcessing.isTemporaryRefusal(error), "\(error)")
        }
        XCTAssertFalse(MeetingWaitingProcessing.isTemporaryRefusal(CancellationError()))
    }
}
