@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: following the call's microphone is a setting of its own. It works with automatic detection off,
/// and its switch changes nothing else in the meeting settings.
@MainActor
final class MeetingCallMicrophoneSwitchTests: XCTestCase {
    func testSwitchChangesOnlyItsOwnSettingWhenDetectionIsOff() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        var draft = MeetingTranscriptionSetupDraft()
        draft.mode = .onlineCall
        draft.autoDetectEnabled = false
        draft.browserDetectionEnabled = false
        draft.followCallMicrophone = true
        let before = draft
        let settings = MeetingRecordingSettings(
            draft: Binding(get: { draft }, set: { draft = $0 }),
            retentionPolicy: .constant(.days7),
            applications: [], microphones: [], readiness: self.readiness, isFirstSetup: false,
            onRefreshSources: {}, onOpenMicrophoneSettings: {}, onOpenScreenRecordingSettings: {},
            onOpenVoiceEngine: {}, onCancel: {}, onSave: { true }
        )
        let size = NSSize(width: 820, height: 1400)
        let host = NSHostingView(rootView: settings.frame(width: size.width, height: size.height).appTheme(.light))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        let id = "meeting.settings.follow-call-microphone"
        var control: NSObject?
        let deadline = Date().addingTimeInterval(3)
        while control == nil, Date() < deadline {
            host.layoutSubtreeIfNeeded()
            control = AccessibilityTree.element(id, under: host)
            try await Task.sleep(for: .milliseconds(20))
        }
        AccessibilityTree.press(try XCTUnwrap(control, "The settings offer the switch with detection off"))

        XCTAssertFalse(draft.followCallMicrophone)
        var expected = before
        expected.followCallMicrophone = false
        XCTAssertEqual(draft, expected, "The switch changes no other setting")
    }

    private var readiness: MeetingSetupReadiness {
        MeetingSetupReadiness(
            isCheckingSources: false,
            meetingAudioStatus: "Ready", meetingAudioReady: true,
            microphoneStatus: "Ready", microphoneReady: true,
            modelStatus: "Speaker model installed", modelReady: true,
            storageStatus: "120 GB available", storageReady: true,
            activityStatus: "Ready", activityReady: true,
            showMicrophoneSettingsAction: false, showScreenRecordingSettingsAction: false,
            blockingMessage: nil
        )
    }
}
