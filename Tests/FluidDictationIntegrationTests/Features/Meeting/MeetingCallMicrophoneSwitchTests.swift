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

    func testTheNameInCallsIsTypedInTheSettingsAndReachesTheNextRecording() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let suite = "MeetingCallOwnName-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults, initializeDesktop: false)
        for usesNames in [false, true] {
            var draft = MeetingTranscriptionSetupDraft(settings: store)
            draft.mode = .onlineCall
            draft.followCallMicrophone = true
            draft.useCallSpeakerNames = usesNames
            let before = draft
            let host = PichiMeetingUIHost(MeetingRecordingSettings(
                draft: Binding(get: { draft }, set: { draft = $0 }),
                retentionPolicy: .constant(.days7),
                applications: [], microphones: [], readiness: self.readiness, isFirstSetup: false,
                onRefreshSources: {}, onOpenMicrophoneSettings: {}, onOpenScreenRecordingSettings: {},
                onOpenVoiceEngine: {}, onCancel: {}, onSave: { true }
            ), size: NSSize(width: 820, height: 1400))
            defer { host.close() }
            await host.settle(timeout: usesNames ? 5 : 1) { host.descendants(NSTextField.self).contains(where: \.isEditable) }
            let field = host.descendants(NSTextField.self).first(where: \.isEditable)
            guard usesNames else {
                XCTAssertNil(field, "Without names from tiles there is nothing to compare with")
                continue
            }
            try host.type("Имя А; Nick", into: XCTUnwrap(field))
            await host.settle(timeout: 2) { draft.callOwnNames == "Имя А; Nick" }
            XCTAssertEqual(draft.callOwnNames, "Имя А; Nick")

            draft.saveCallObservationChanges(from: before, to: store)
            store.meetingUseCallSpeakerNames = true
            var configuration = MeetingCaptureConfiguration(mode: .onlineCall, title: "Synthetic call", applicationAudioScope: .systemAudio,
                microphone: .init(captureDeviceID: "fixture", displayName: "Mic"))
            store.applyCallObservation(to: &configuration)
            XCTAssertEqual(configuration.callOwnNames, ["Имя А", "Nick"])
        }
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
