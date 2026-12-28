import AppKit
import ApplicationServices
import SwiftUI

/// Applies at once, unlike the recording preferences around it, which wait for Save.
struct MeetingVideoSettings: View {
    let retentionPolicy: MeetingAudioRetentionPolicy

    @ObservedObject private var settings: SettingsStore
    @StateObject private var screenAccess: DictationScreenPermissionController
    @State private var isAccessibilityAllowed = true
    private let checkAccessibility: @MainActor () -> Bool
    private let openAccessibilitySettings: @MainActor () -> Void

    init(
        retentionPolicy: MeetingAudioRetentionPolicy,
        settings: SettingsStore? = nil,
        screenAccess: DictationScreenPermissionController? = nil,
        checkAccessibility: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() },
        openAccessibilitySettings: @escaping @MainActor () -> Void = {
            if let url = DeliveryFailureOverlayController.accessibilitySettingsURL { NSWorkspace.shared.open(url) }
        }
    ) {
        self.retentionPolicy = retentionPolicy
        self.settings = settings ?? .shared
        self._screenAccess = StateObject(wrappedValue: screenAccess ?? DictationScreenPermissionController())
        self.checkAccessibility = checkAccessibility
        self.openAccessibilitySettings = openAccessibilitySettings
    }

    var body: some View {
        FluidSettingsGroup(title: "Call video", hint: "Trial feature") {
            FluidSettingsRow(
                title: "Record call video",
                description: "Records the call window, for now only in the Zoom app. It can show faces, chat and a screen that another participant shares, so tell the participants.",
                footnote: "Your own screen sharing is not recorded yet. The video is not encrypted and lies next to the sound: choose Reveal Audio in the meeting menu. Meetings with encryption, sensitive data removal or no saved audio have no video. Applies from the next recording, without saving."
            ) {
                Toggle("Record call video", isOn: self.$settings.meetingVideoEnabled)
                    .fluidSettingsSwitch()
                    .accessibilityIdentifier("meeting.settings.video")
            }
            if self.settings.meetingVideoEnabled {
                if self.retentionPolicy == .afterTranscription {
                    FluidSettingsBlock {
                        FluidWarningLabel("Recordings are kept until transcription: once it succeeds, the video is deleted with the sound.")
                            .accessibilityIdentifier("meeting.settings.video.retention")
                    }
                }
                self.missingAccess
            }
        }
        .task(id: self.settings.meetingVideoEnabled) { await self.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await self.refreshAccess() }
        }
        .onDisappear { self.screenAccess.cancel() }
    }

    @ViewBuilder private var missingAccess: some View {
        if self.screenAccess.hasChecked, !self.screenAccess.isAllowed {
            FluidSettingsRow(title: "Screen Recording is not allowed", description: "Without it there is no video.") {
                Button(self.screenAccess.requiresSettings ? "Open System Settings" : "Allow screen access") {
                    Task { await self.screenAccess.requestIfNeeded { self.settings.meetingVideoEnabled } }
                }
                .fluidAction()
                .disabled(self.screenAccess.isRequesting)
                .accessibilityIdentifier("meeting.settings.video.screen-access")
            }
        }
        if !self.isAccessibilityAllowed {
            FluidSettingsRow(
                title: "Accessibility access is off",
                description: "FluidVoice finds the call window through it. Without it there is no video."
            ) {
                Button("Open Accessibility Settings", action: self.openAccessibilitySettings)
                    .fluidAction()
                    .accessibilityIdentifier("meeting.settings.video.accessibility")
            }
        }
    }

    private func refreshAccess() async {
        guard self.settings.meetingVideoEnabled else { return self.screenAccess.cancel() }
        self.isAccessibilityAllowed = self.checkAccessibility()
        await self.screenAccess.refresh()
    }
}
