import AppKit
@testable import FluidVoice_Debug
import XCTest

/// Pichi: the menu bar icon tells that a meeting is being recorded, and dictation leaves it alone.
@MainActor
final class MeetingMenuBarIconTests: XCTestCase {
    func testIconFollowsTheMeetingAndIsNotRedrawnOtherwise() throws {
        let manager = MenuBarManager()
        let id = UUID()
        let idle = manager.menuBarIconForTesting
        let idleImage = try XCTUnwrap(idle.image)

        manager.configureMeetingShortcutForTesting(state: .recording(id)) {}
        let recording = manager.menuBarIconForTesting
        let recordingImage = try XCTUnwrap(recording.image)
        XCTAssertFalse(recordingImage === idleImage, "Recording a meeting must change the icon")
        XCTAssertEqual(recording.label, AppBrand.text("FluidVoice, meeting recording"))

        manager.configureMeetingShortcutForTesting(state: .recording(id)) {}
        XCTAssertTrue(manager.menuBarIconForTesting.image === recordingImage, "An unchanged meeting state must not redraw the icon")

        manager.configureMeetingShortcutForTesting(state: .idle) {}
        XCTAssertEqual(manager.menuBarIconForTesting.label, idle.label)
        XCTAssertFalse(manager.menuBarIconForTesting.image === recordingImage, "The recording badge must not stay after the meeting")
    }
}
