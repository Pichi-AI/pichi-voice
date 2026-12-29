import AppKit
import ApplicationServices
import SwiftUI

enum MeetingVideoHint: String {
    case protected, screenAccess, accessibility, retention, reminder

    init(
        isProtected: Bool,
        needsScreenAccess: Bool,
        isAccessibilityAllowed: Bool,
        retentionPolicy: MeetingAudioRetentionPolicy
    ) {
        if isProtected {
            self = .protected
        } else if needsScreenAccess {
            self = .screenAccess
        } else if !isAccessibilityAllowed {
            self = .accessibility
        } else {
            self = retentionPolicy == .afterTranscription ? .retention : .reminder
        }
    }

    var text: String {
        switch self {
        case .protected: "Protected meetings are recorded without video."
        case .screenAccess: "Video needs Screen Recording access."
        case .accessibility: "Video needs Accessibility access."
        case .retention: "The video is deleted after transcription."
        case .reminder: "Tell the participants about the video recording."
        }
    }
}

extension SettingsStore {
    var nextMeetingIsProtected: Bool {
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "", displayName: "")
        let next = self.applyingMeetingRecordingPreferences(to: .init(mode: .onlineCall, title: "", microphone: microphone))
        return MeetingVideoRecorder.isProtected(encrypted: next.requiresEncryptedPersistence, storage: next.audioStorageMode, redacted: next.piiRedactionEnabled)
    }
}

nonisolated struct MeetingVideoAccess {
    var makeScreenAccess: @MainActor () -> DictationScreenPermissionController = { DictationScreenPermissionController() }
    var checkAccessibility: @MainActor () -> Bool = { AXIsProcessTrusted() }
    var openAccessibilitySettings: @MainActor () -> Void = {
        if let url = DeliveryFailureOverlayController.accessibilitySettingsURL { NSWorkspace.shared.open(url) }
    }
}

extension EnvironmentValues {
    @Entry var meetingVideoAccess = MeetingVideoAccess()
}

struct MeetingVideoSwitch: View {
    let mode: MeetingCaptureMode
    let isStarting: Bool
    let pageOffersScreenAccess: Bool
    var settings: SettingsStore = .shared

    @Environment(\.meetingVideoAccess) private var access

    var body: some View {
        MeetingVideoSwitchContent(
            mode: self.mode,
            isStarting: self.isStarting,
            pageOffersScreenAccess: self.pageOffersScreenAccess,
            access: self.access,
            settings: self.settings,
            screenAccess: self.access.makeScreenAccess()
        )
    }
}

private struct MeetingVideoSwitchContent: View {
    let mode: MeetingCaptureMode
    let isStarting: Bool
    let pageOffersScreenAccess: Bool
    let access: MeetingVideoAccess
    @ObservedObject var settings: SettingsStore
    @StateObject var screenAccess: DictationScreenPermissionController

    @Environment(\.theme) private var theme
    @State fileprivate var isAccessibilityAllowed = true

    var body: some View {
        if self.mode.capturesComputerAudio {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                Toggle("Record video", isOn: self.$settings.meetingVideoEnabled)
                    .fluidSwitch()
                    .fluidText(.rowTitle)
                    .foregroundStyle(self.theme.look.text)
                    .accessibilityIdentifier("meeting.setup.video")
                if let hint = self.hint {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: self.theme.metrics.spacing.md) { self.row(for: hint) }
                        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) { self.row(for: hint) }
                    }
                }
            }
            .disabled(self.isStarting)
            .task(id: self.settings.meetingVideoEnabled) { await self.refreshAccess() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                Task { await self.refreshAccess() }
            }
            .onDisappear { self.screenAccess.cancel() }
        }
    }

    private var hint: MeetingVideoHint? {
        guard self.settings.meetingVideoEnabled, self.screenAccess.hasChecked else { return nil }
        return MeetingVideoHint(
            isProtected: self.settings.nextMeetingIsProtected,
            needsScreenAccess: !self.screenAccess.isAllowed && !self.pageOffersScreenAccess,
            isAccessibilityAllowed: self.isAccessibilityAllowed,
            retentionPolicy: self.settings.meetingAudioRetentionPolicy
        )
    }

    @ViewBuilder private func row(for hint: MeetingVideoHint) -> some View {
        BrandCopyText(hint.text)
            .fluidText(.label)
            .foregroundStyle(self.theme.look.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("meeting.setup.video.\(hint.rawValue)")
        switch hint {
        case .screenAccess:
            Button(self.screenAccess.requiresSettings ? "Open System Settings" : "Allow screen access") {
                Task { await self.screenAccess.requestIfNeeded { self.settings.meetingVideoEnabled } }
            }
            .fluidAction()
            .disabled(self.screenAccess.isRequesting)
            .accessibilityIdentifier("meeting.setup.video.allow-screen")
        case .accessibility:
            Button("Open Accessibility Settings", action: self.access.openAccessibilitySettings)
                .fluidAction()
                .accessibilityIdentifier("meeting.setup.video.allow-accessibility")
        case .protected, .retention, .reminder:
            EmptyView()
        }
    }

    private func refreshAccess() async {
        guard self.settings.meetingVideoEnabled else { return self.screenAccess.cancel() }
        self.isAccessibilityAllowed = self.access.checkAccessibility()
        await self.screenAccess.refresh()
    }
}
