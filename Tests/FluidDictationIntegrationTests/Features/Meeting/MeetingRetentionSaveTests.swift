import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// No microphone or audio directory is present. Observe the exact save callbacks of the settings sheet.
@MainActor
final class MeetingRetentionSaveTests: XCTestCase {
    private typealias Policy = MeetingAudioRetentionPolicy

    private final class Changes: ObservableObject {
        @Published var draft = MeetingTranscriptionSetupDraft(
            defaults: .unconfigured,
            autoDetectEnabled: false,
            browserDetectionEnabled: false,
            fallbackLanguageCode: "ru"
        )
        @Published var retention = Policy.days7
        var saved: [Policy] = []
        var setups = 0
    }

    private struct Editor: View {
        @ObservedObject var changes: Changes
        let hasMicrophone: Bool

        var body: some View {
            let microphone = MeetingMicrophoneOption(identity: .init(captureDeviceID: "test", displayName: "Test"))
            MeetingRecordingSettings(
                draft: self.$changes.draft,
                retentionPolicy: self.$changes.retention,
                applications: [],
                microphones: self.hasMicrophone ? [microphone] : [],
                readiness: .checking,
                isFirstSetup: true,
                onRefreshSources: { XCTFail("A storage edit never asks for permissions") },
                onOpenMicrophoneSettings: { XCTFail("Unexpected microphone prompt") },
                onOpenScreenRecordingSettings: { XCTFail("Unexpected screen prompt") },
                onOpenVoiceEngine: { XCTFail("Unexpected model changes") },
                onCancel: { XCTFail("Cancelling the alert must leave the edited draft open") },
                onSave: { self.changes.setups += 1; return true },
                onSaveRetentionOnly: { self.changes.saved.append(self.changes.retention); return true }
            )
        }
    }

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        self.addTeardownBlock { @MainActor in profile.restore() }
        let previous = PichiKeptSettings(\.meetingAudioRetentionPolicy, \.selectedSpeechModel)
        self.addTeardownBlock { @MainActor in previous.restore() }
        SettingsStore.shared.meetingAudioRetentionPolicy = .days7
        SettingsStore.shared.selectedSpeechModel = .gigaam
    }

    private func editor(_ changes: Changes, hasMicrophone: Bool = false) async -> PichiMeetingUIHost {
        if hasMicrophone { changes.draft.selectedMicrophoneID = "test" }
        let host = PichiMeetingUIHost(Editor(changes: changes, hasMicrophone: hasMicrophone), size: NSSize(width: 840, height: 2400))
        self.addTeardownBlock { @MainActor in host.close() }
        await host.settle(timeout: 3) { self.save(in: host) != nil }
        return host
    }

    private func save(in host: PichiMeetingUIHost) -> NSObject? {
        AccessibilityTree.element("meeting.settings.save", under: host.view)
    }

    private func pressSave(in host: PichiMeetingUIHost) async throws {
        let available = await host.settle(timeout: 3) {
            self.save(in: host).map { AccessibilityTree.isEnabled($0) == true } == true
        }
        XCTAssertTrue(available)
        AccessibilityTree.press(try XCTUnwrap(self.save(in: host)))
    }

    func testKeepingAudioLongerDoesNotRequireOrSaveARecordingSetup() async throws {
        let changes = Changes()
        let host = await self.editor(changes)
        XCTAssertEqual(AccessibilityTree.isEnabled(try XCTUnwrap(self.save(in: host))), false)
        changes.retention = .days30
        try await self.pressSave(in: host)
        await host.settle(timeout: 2) { !changes.saved.isEmpty }
        XCTAssertEqual(changes.saved, [.days30])
        XCTAssertEqual(changes.setups, 0)
        XCTAssertNil(host.window.attachedSheet)
        XCTAssertNil(changes.draft.selectedMicrophoneID)
    }

    func testShorteningRetentionWaitsForConfirmationAndCancelDoesNotSave() async throws {
        let watchdog = PichiModalWatchdog()
        defer { watchdog.stop() }
        let changes = Changes()
        let host = await self.editor(changes)
        changes.retention = .afterTranscription
        try await self.pressSave(in: host)
        let first = await host.presentedSheet()
        let alert = try XCTUnwrap(first)
        XCTAssertTrue(changes.saved.isEmpty)
        let cancel = try XCTUnwrap(PichiMeetingUIHost.alertButtons(in: alert).first { $0.keyEquivalent == "\u{1b}" })
        cancel.performClick(nil)
        await host.settle(timeout: 2) { host.window.attachedSheet == nil }
        XCTAssertTrue(changes.saved.isEmpty)
        XCTAssertEqual(changes.retention, .afterTranscription)
        try await self.pressSave(in: host)
        let second = await host.presentedSheet()
        let confirmation = try XCTUnwrap(second)
        try XCTUnwrap(PichiMeetingUIHost.actionButton(in: confirmation)).performClick(nil)
        await host.settle(timeout: 2) { !changes.saved.isEmpty }
        XCTAssertEqual(changes.saved, [.afterTranscription])
        XCTAssertEqual(changes.setups, 0)
    }

    func testChangingAnotherPreferenceCannotBypassSetupOrTheRetentionWarning() async throws {
        let watchdog = PichiModalWatchdog()
        defer { watchdog.stop() }
        let changes = Changes()
        let host = await self.editor(changes, hasMicrophone: true)
        changes.draft.followCallMicrophone.toggle()
        changes.retention = .afterTranscription
        await host.settle(timeout: 0.2)
        try await self.pressSave(in: host)
        let first = await host.presentedSheet()
        let alert = try XCTUnwrap(first)
        XCTAssertTrue(changes.saved.isEmpty)
        XCTAssertEqual(changes.setups, 0)
        try XCTUnwrap(PichiMeetingUIHost.actionButton(in: alert)).performClick(nil)
        await host.settle(timeout: 2) { changes.setups > 0 }
        XCTAssertEqual(changes.setups, 1)
        XCTAssertTrue(changes.saved.isEmpty)
    }

    func testChangedCurrentPolicyInvalidatesAnOpenConfirmation() async throws {
        let watchdog = PichiModalWatchdog()
        defer { watchdog.stop() }
        let changes = Changes()
        let host = await self.editor(changes)
        changes.retention = .afterTranscription
        try await self.pressSave(in: host)
        let alert = await host.presentedSheet()
        XCTAssertNotNil(alert)
        SettingsStore.shared.meetingAudioRetentionPolicy = .never
        await host.settle(timeout: 2) { host.window.attachedSheet == nil && changes.retention == .never }
        XCTAssertNil(host.window.attachedSheet)
        XCTAssertEqual(changes.retention, .never)
        XCTAssertTrue(changes.saved.isEmpty)
        XCTAssertEqual(changes.setups, 0)
    }
}
