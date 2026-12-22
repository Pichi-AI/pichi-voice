@testable import FluidVoice_Debug
import XCTest

/// Pichi: Auto-send is set per key, so changing the key during a recording changes it too.
@MainActor
final class AutoSendModeSwitchTests: XCTestCase {
    func testTheKeyPressedLastDecidesWhetherTheTextIsSent() async throws {
        let state = NotchContentState.shared
        let previous = (state.isAutoSendArmed, state.mode, state.activeDictationShortcutSlot, state.isPromptModeActive)
        defer {
            state.isAutoSendArmed = previous.0
            state.mode = previous.1
            state.activeDictationShortcutSlot = previous.2
            state.isPromptModeActive = previous.3
        }
        let asr = ASRService()
        asr.isRunning = true
        let lease = try asr.acquireExclusiveActivity(.dictation)
        asr.configureDictationModeSwitchForTesting(ownedLease: lease)
        defer {
            asr.isRunning = false
            asr.configureDictationModeSwitchForTesting(ownedLease: nil)
            asr.releaseExclusiveActivity(lease)
        }
        XCTAssertTrue(asr.canSwitchOwnedDictationCaptureMode, "The recording belongs to dictation and can change its mode")

        try await self.withDictationContentView(asr: asr, hasActiveMode: true) { view in
            for sends in [true, false, true] {
                XCTAssertNil(view.beginDictationModeSwitchForTesting(autoSend: sends), "The same recording goes on")
                XCTAssertEqual(view.isAutoSendActiveForTesting, sends)
                XCTAssertEqual(state.isAutoSendArmed, sends, "The overlay shows what will happen")
            }
            await view.beginCommandModeSwitchForTesting()
            XCTAssertFalse(view.isAutoSendActiveForTesting)
            XCTAssertNil(view.beginDictationModeSwitchForTesting(autoSend: true))
            XCTAssertTrue(view.isAutoSendActiveForTesting, "Coming back from Command arms the key's Auto-send again")
        }
    }
}
