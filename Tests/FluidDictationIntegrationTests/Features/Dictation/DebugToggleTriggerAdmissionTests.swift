@testable import FluidVoice_Debug
import XCTest

/// The distributed-notification trigger starts dictation and pastes, so a defaults flag that any
/// process of the user can write must not enable it in a shipped build.
final class DebugToggleTriggerAdmissionTests: XCTestCase {
    func testDefaultsFlagEnablesTheTriggerOnlyInDiagnosticsBuilds() {
        XCTAssertFalse(GlobalHotkeyManager.debugTriggerAllowed(diagnosticsEnabled: false, flag: true),
                       "A shipped build ignores the defaults flag")
        XCTAssertFalse(GlobalHotkeyManager.debugTriggerAllowed(diagnosticsEnabled: false, flag: false))
        XCTAssertFalse(GlobalHotkeyManager.debugTriggerAllowed(diagnosticsEnabled: true, flag: false),
                       "Diagnostics builds still require the local opt-in flag")
        XCTAssertTrue(GlobalHotkeyManager.debugTriggerAllowed(diagnosticsEnabled: true, flag: true))
    }
}
