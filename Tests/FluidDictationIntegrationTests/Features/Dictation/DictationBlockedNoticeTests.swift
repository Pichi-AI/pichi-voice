import Combine
@testable import FluidVoice_Debug
import XCTest

/// Pichi: the dictation key pressed while a meeting, a file or the Local API uses the microphone or the model
/// says so even when the main window is closed. The menu bar opens the window on `audioCaptureFailurePresented`.
@MainActor
final class DictationBlockedNoticeTests: XCTestCase {
    func testDictationKeyRefusedByAMeetingReachesTheClosedWindow() async throws {
        let asr = ASRService()
        let lease = try asr.acquireExclusiveActivity(.meeting)
        defer { asr.releaseExclusiveActivity(lease) }
        var notices = 0
        let subscription = asr.audioCaptureFailurePresented.sink { notices += 1 }
        defer { subscription.cancel() }

        try await self.withDictationContentView(asr: asr) { view in
            await view.beginDictationModeSwitchForTesting()?.value
        }

        XCTAssertEqual(notices, 1, "Without the notice the key press looks dead")
        XCTAssertTrue(asr.showError)
        XCTAssertEqual(asr.errorMessage, ASRActivityError.activityInProgress(.meeting).localizedDescription)
        XCTAssertFalse(asr.isRunningOrStarting)
        asr.showError = false
    }
}
