@testable import FluidVoice_Debug
import XCTest

/// Pichi: Escape pressed before the model request exists must still keep the text away from the model.
@MainActor
final class EscapeCancelsCleanupTests: XCTestCase {
    func testEscapeDuringRecognitionSkipsTheCleanup() async throws {
        try await self.withDictationContentView(asr: ASRService()) { view in
            view.blockDictationModeSwitchForTesting(processing: true)
            XCTAssertFalse(view.isCleanupCancelledForTesting)
            XCTAssertEqual(view.pressCancelShortcutForTesting(), .cancelled)
            XCTAssertTrue(view.isCleanupCancelledForTesting, "The request does not exist yet, so the press must be remembered")
            view.blockDictationModeSwitchForTesting()
        }
    }

    func testSecondEscapeWhileACancelledRecordingIsRecognizedSkipsTheCleanup() async throws {
        try await self.withDictationContentView(asr: ASRService()) { view in
            view.blockDictationModeSwitchForTesting(savingCancellation: true)
            XCTAssertFalse(view.isCleanupCancelledForTesting, "The first press keeps the cleanup for History")
            XCTAssertEqual(view.pressCancelShortcutForTesting(), .cancelled)
            XCTAssertTrue(view.isCleanupCancelledForTesting)
            view.blockDictationModeSwitchForTesting()
        }
    }
}
