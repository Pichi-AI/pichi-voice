import Combine
@testable import FluidVoice_Debug
import XCTest

/// Pichi: the dictation key pressed while a meeting, a file or another dictation uses the microphone or the model
/// leaves the front app alone. The menu bar opens the main window on `audioCaptureFailurePresented`.
@MainActor
final class DictationBlockedNoticeTests: XCTestCase {
    func testRefusedDictationKeyDoesNotBringTheMainWindowForward() async throws {
        for activity in [ASRExclusiveActivity.meeting, .dictation, .fileTranscription] {
            let asr = ASRService()
            let lease = try asr.acquireExclusiveActivity(activity)
            defer { asr.releaseExclusiveActivity(lease) }
            var notices = 0
            let subscription = asr.audioCaptureFailurePresented.sink { notices += 1 }
            defer { subscription.cancel() }

            try await self.withDictationContentView(asr: asr) { view in
                await view.beginDictationModeSwitchForTesting()?.value
            }

            XCTAssertEqual(notices, 0, "The window would cover the call and take the keyboard: \(activity)")
            XCTAssertTrue(asr.showError)
            XCTAssertEqual(asr.errorMessage, ASRActivityError.activityInProgress(activity).localizedDescription)
            XCTAssertFalse(asr.isRunningOrStarting)
            asr.showError = false
        }
    }

    func testStartRefusedByAMeetingDoesNotBringTheMainWindowForward() async throws {
        let asr = ASRService()
        asr.micStatus = .authorized
        let lease = try asr.acquireExclusiveActivity(.meeting)
        defer { asr.releaseExclusiveActivity(lease) }
        var notices = 0
        let subscription = asr.audioCaptureFailurePresented.sink { notices += 1 }
        defer { subscription.cancel() }

        let outcome = await asr.start()

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(notices, 0)
        XCTAssertEqual(asr.errorMessage, ASRActivityError.activityInProgress(.meeting).localizedDescription)
        asr.showError = false
    }

    func testCancelledStartShowsNoError() async {
        let asr = ASRService()
        asr.micStatus = .authorized
        let start = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await asr.start()
        }
        let outcome = await start.value

        XCTAssertEqual(outcome, .failed)
        XCTAssertFalse(asr.showError, "The person cancelled the start; the system text of a cancellation explains nothing")
        XCTAssertFalse(asr.isRunningOrStarting)
    }
}
