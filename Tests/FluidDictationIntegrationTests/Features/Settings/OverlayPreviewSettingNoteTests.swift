@testable import FluidVoice_Debug
import XCTest

/// Pichi: the Overlay page says why the live preview rows cannot work, and only then.
@MainActor
final class OverlayPreviewSettingNoteTests: XCTestCase {
    func testOnlyASizeWithoutRoomForTextTurnsLivePreviewOff() {
        for size in SettingsStore.OverlaySize.allCases {
            let hasRoom = BottomOverlayView.LayoutConstants.get(for: size).showsPreview
            XCTAssertEqual(OverlayPreviewSettingNote.livePreview(position: .bottom, size: size) == nil, hasRoom, size.rawValue)
            // The notch shows text whatever size was last chosen for the bottom overlay.
            XCTAssertNil(OverlayPreviewSettingNote.livePreview(position: .top, size: size), size.rawValue)
        }
        XCTAssertNotNil(OverlayPreviewSettingNote.livePreview(position: .bottom, size: .pill))
    }

    func testPreviewLengthNamesTheReasonThatAppliesFirst() {
        func note(_ size: SettingsStore.OverlaySize, livePreview: Bool) -> String? {
            OverlayPreviewSettingNote.previewLength(position: .bottom, size: size, livePreviewEnabled: livePreview)
        }
        XCTAssertNil(note(.medium, livePreview: true))
        let turnedOff = note(.medium, livePreview: false)
        XCTAssertNotNil(turnedOff)
        // Live Preview itself is switched off in the page here, so asking to turn it on would lead nowhere.
        XCTAssertEqual(note(.pill, livePreview: false), OverlayPreviewSettingNote.livePreview(position: .bottom, size: .pill))
        XCTAssertNotEqual(note(.pill, livePreview: false), turnedOff)
    }
}
