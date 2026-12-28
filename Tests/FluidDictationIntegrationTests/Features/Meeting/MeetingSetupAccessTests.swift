import AppKit
import AVFoundation
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingSetupAccessTests: XCTestCase {
    private typealias Issue = MeetingSetupReadiness.SourceIssue

    func testTheCurrentBlockerOwnsTheActionEvenWhenTwoPermissionsAreMissing() {
        let cases: [(AVAuthorizationStatus, Bool, Bool, Issue)] = [
            (.notDetermined, false, false, .requestMicrophone),
            (.denied, false, false, .microphoneSettings),
            (.restricted, false, false, .restricted),
            (.authorized, false, false, .connectMicrophone),
            (.authorized, true, false, .chooseMicrophone),
        ]
        for needsScreen in [false, true] {
            for (status, available, selected, expected) in cases {
                let issue = Issue.first(microphone: status, hasMicrophone: available, selected: selected, needsScreenAccess: needsScreen)
                XCTAssertEqual(issue, expected)
            }
            let ready = Issue.first(microphone: .authorized, hasMicrophone: true, selected: true, needsScreenAccess: needsScreen)
            XCTAssertEqual(ready, needsScreen ? .screenSettings : nil)
        }
        var state = self.readiness(for: .requestMicrophone)
        state.isCheckingSources = true
        XCTAssertNil(state.repairIssue)
        state.isCheckingSources = false
        state.activityReady = false
        XCTAssertNil(state.repairIssue)
    }

    func testBlockedMicrophonesDoNotPresentAnAction() {
        for issue in [Issue.restricted, .unavailable] {
            XCTAssertNil(issue.buttonTitle)
            issue.repair(
                requestMicrophone: { XCTFail("No request") },
                microphoneSettings: { XCTFail("No changes in Settings") },
                screenSettings: { XCTFail("No second permission") },
                recordingSettings: { XCTFail("No source selection") }
            )
        }
    }

    func testSetupButtonRequestsOnlyThePermissionThatItNames() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let cases: [(Issue, String, String)] = [
            (.requestMicrophone, "Allow microphone access", "request"),
            (.microphoneSettings, "Allow microphone access", "microphone"),
            (.screenSettings, "Allow meeting audio access", "screen"),
            (.chooseMicrophone, "Set up microphone…", "setup"),
        ]
        for (issue, title, expected) in cases {
            var events: [String] = []
            let readiness = self.readiness(for: issue)
            let host = self.setup(readiness) {
                readiness.repairIssue?.repair(
                    requestMicrophone: { events.append("request") },
                    microphoneSettings: { events.append("microphone") },
                    screenSettings: { events.append("screen") },
                    recordingSettings: { events.append("setup") }
                )
            }
            defer { host.close() }
            let name = AppLocalization.text(title)
            await host.settle(timeout: 2) { AccessibilityTree.element("meeting.setup.repair", under: host.view) != nil }
            let button = try XCTUnwrap(AccessibilityTree.element("meeting.setup.repair", under: host.view))
            XCTAssertFalse(AccessibilityTree.controls(naming: name, under: host.view).isEmpty)
            XCTAssertTrue(events.isEmpty)
            AccessibilityTree.press(button)
            await host.settle(timeout: 2) { !events.isEmpty }
            XCTAssertEqual(events, [expected])
        }
    }

    func testSettingsOfferTheMatchingPermissionAndNeverStartARecording() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let cases: [(Issue, String)] = [
            (.requestMicrophone, "request-microphone"), (.microphoneSettings, "microphone"), (.screenSettings, "screen"),
        ]
        for (issue, action) in cases {
            var events: [String] = []
            let page = MeetingRecordingSettings(
                draft: .constant(self.draft()),
                retentionPolicy: .constant(.days7),
                applications: [],
                microphones: [],
                readiness: self.readiness(for: issue),
                isFirstSetup: true,
                onRefreshSources: { events.append("request-microphone") },
                onOpenMicrophoneSettings: { events.append("microphone") },
                onOpenScreenRecordingSettings: { events.append("screen") },
                onOpenVoiceEngine: { XCTFail("Unexpected model page") },
                onCancel: { XCTFail("Unexpected cancel") },
                onSave: { XCTFail("Unexpected save"); return false }
            )
            let host = PichiMeetingUIHost(page, size: NSSize(width: 840, height: 2400))
            defer { host.close() }
            let id = "meeting.settings." + action
            await host.settle(timeout: 2) { AccessibilityTree.element(id, under: host.view) != nil }
            XCTAssertTrue(events.isEmpty)
            for (_, other) in cases where other != action {
                XCTAssertNil(AccessibilityTree.element("meeting.settings." + other, under: host.view))
            }
            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(id, under: host.view)))
            await host.settle(timeout: 2) { !events.isEmpty }
            XCTAssertEqual(events, [action])
        }
    }

    private func draft() -> MeetingTranscriptionSetupDraft {
        .init(defaults: .unconfigured, autoDetectEnabled: false, browserDetectionEnabled: false, fallbackLanguageCode: "ru")
    }

    private func readiness(for issue: Issue) -> MeetingSetupReadiness {
        var readiness = MeetingSetupReadiness.checking
        readiness.isCheckingSources = false
        readiness.storageReady = true
        readiness.activityReady = true
        readiness.microphoneReady = issue == .screenSettings || issue == .chooseMicrophone
        readiness.showScreenRecordingSettingsAction = true
        readiness.showMicrophoneSettingsAction = issue == .microphoneSettings
        readiness.sourceIssue = issue
        readiness.blockingMessage = issue.message
        return readiness
    }

    private func setup(_ readiness: MeetingSetupReadiness, onRepair: @escaping () -> Void) -> PichiMeetingUIHost {
        var draft = self.draft()
        draft.mode = .onlineCall
        if readiness.repairIssue == .screenSettings { draft.selectedMicrophoneID = "synthetic" }
        let canvas = MeetingTranscriptionCanvas(
            setupDraft: .constant(draft),
            state: .setup(isStarting: false, recentSession: nil),
            applications: [],
            microphones: [],
            readiness: readiness,
            errorMessage: nil,
            notes: MeetingNotesModel { _, _ in throw CancellationError() },
            onStart: { XCTFail("Do not start a recording") },
            onStop: {},
            onRetrySession: { _ in },
            onRevealAudio: { _ in },
            onRecordAgain: { _ in },
            onCopyTranscript: { _, _ in false },
            onExportTranscript: { _, _, _ in },
            onReassignSegments: { _, _, _ in },
            onNameUnknownSegment: { _, _, _ in },
            onUndoCorrection: { _ in false },
            onRenameSession: { _, _ in },
            onAssignSpeakers: { _, _ in nil },
            canUndoCorrection: { _ in false },
            isQuiescent: true,
            onRepairSetup: onRepair,
            onEditSetup: {},
            isRetrying: false,
            onCloseSelection: nil
        )
        return PichiMeetingUIHost(canvas, size: NSSize(width: 820, height: 610))
    }
}
