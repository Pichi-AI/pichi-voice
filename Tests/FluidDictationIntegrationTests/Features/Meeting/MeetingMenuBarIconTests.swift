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

    /// Recording all computer audio has no single app; the menu used to call it an in-room meeting, in English.
    func testMenuNamesTheRecordedSourceLikeThePageDoes() throws {
        let meetingsEnabled = SettingsStore.shared.fluidMeetEnabled
        defer { SettingsStore.shared.fluidMeetEnabled = meetingsEnabled }
        SettingsStore.shared.fluidMeetEnabled = true
        let manager = MenuBarManager()
        let menu = try XCTUnwrap(manager.menuForTesting)
        let zoom = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", processID: 100, displayName: "zoom.us")
        let cases: [(MeetingCaptureMode, MeetingApplicationAudioScope?, MeetingApplicationIdentity?, String)] = [
            (.onlineCall, .systemAudio, nil, AppLocalization.text("System audio")),
            (.onlineCall, .selectedApplication, zoom, "zoom.us"),
            (.inRoom, nil, nil, AppLocalization.text("In-room meeting")),
        ]
        for (mode, scope, application, name) in cases {
            let session = MeetingSession(
                configuration: .init(mode: mode, title: "Synthetic", application: application, applicationAudioScope: scope,
                                     microphone: .init(captureDeviceID: "mic", displayName: "Mic")),
                timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
            XCTAssertEqual(session.captureSourceName, name)
            manager.configureMeetingShortcutForTesting(state: .recording(session.id), session: session) {}
            let expected = AppLocalization.format("Recording %@ · %@", name, "")
            XCTAssertTrue(menu.items.contains { !$0.isHidden && $0.title.hasPrefix(expected) }, "\(menu.items.map(\.title))")
        }
        manager.configureMeetingShortcutForTesting(state: .idle) {}
    }
}
