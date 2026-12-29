import AppKit
import ApplicationServices
import SwiftUI

enum MeetingVideoHint: String {
    case protected, screenAccess, accessibility, source, retention, reminder

    init(
        isProtected: Bool,
        needsScreenAccess: Bool,
        isAccessibilityAllowed: Bool,
        canRecordSource: Bool,
        retentionPolicy: MeetingAudioRetentionPolicy
    ) {
        if isProtected {
            self = .protected
        } else if needsScreenAccess {
            self = .screenAccess
        } else if !isAccessibilityAllowed {
            self = .accessibility
        } else if !canRecordSource {
            self = .source
        } else {
            self = retentionPolicy == .afterTranscription ? .retention : .reminder
        }
    }

    var text: String {
        switch self {
        case .protected: "Protected meetings are recorded without video."
        case .screenAccess: "Video needs Screen Recording access."
        case .accessibility: "Video needs Accessibility access."
        case .source: "Video works only with the Zoom app for now."
        case .retention: "The video is deleted after transcription."
        case .reminder: "Records the Zoom window. Tell the participants."
        }
    }
}

extension MeetingTranscriptionSetupDraft {
    func canRecordVideo(of application: MeetingApplicationIdentity?) -> Bool {
        let chosen = self.selectedApplicationBundleIdentifier.map { MeetingApplicationIdentity(bundleIdentifier: $0, displayName: $0) }
        guard self.applicationAudioScope == .selectedApplication, let source = application ?? chosen else { return true }
        return MeetingVideoWindowSelector(application: source, modules: MeetingCommunicationModuleHost.snapshot).canFindWindow
    }
}

extension SettingsStore {
    var nextMeetingIsProtected: Bool {
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "", displayName: "")
        let next = self.applyingMeetingRecordingPreferences(to: .init(mode: .onlineCall, title: "", microphone: microphone))
        return MeetingVideoRecorder.isProtected(encrypted: next.requiresEncryptedPersistence, storage: next.audioStorageMode, redacted: next.piiRedactionEnabled)
    }
}

struct MeetingVideoSwitch: View {
    let draft: MeetingTranscriptionSetupDraft
    let application: MeetingApplicationIdentity?
    let isStarting: Bool
    let pageOffersScreenAccess: Bool

    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore
    @StateObject private var screenAccess: DictationScreenPermissionController
    @State private var isAccessibilityAllowed = true
    private let checkAccessibility: @MainActor () -> Bool
    private let openAccessibilitySettings: @MainActor () -> Void

    init(
        draft: MeetingTranscriptionSetupDraft,
        application: MeetingApplicationIdentity?,
        isStarting: Bool,
        pageOffersScreenAccess: Bool,
        settings: SettingsStore? = nil,
        screenAccess: DictationScreenPermissionController? = nil,
        checkAccessibility: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() },
        openAccessibilitySettings: @escaping @MainActor () -> Void = {
            if let url = DeliveryFailureOverlayController.accessibilitySettingsURL { NSWorkspace.shared.open(url) }
        }
    ) {
        self.draft = draft
        self.application = application
        self.isStarting = isStarting
        self.pageOffersScreenAccess = pageOffersScreenAccess
        self.settings = settings ?? .shared
        self._screenAccess = StateObject(wrappedValue: screenAccess ?? DictationScreenPermissionController())
        self.checkAccessibility = checkAccessibility
        self.openAccessibilitySettings = openAccessibilitySettings
    }

    var body: some View {
        if self.draft.mode.capturesComputerAudio {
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
            canRecordSource: self.draft.canRecordVideo(of: self.application),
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
            Button("Open Accessibility Settings", action: self.openAccessibilitySettings)
                .fluidAction()
                .accessibilityIdentifier("meeting.setup.video.allow-accessibility")
        case .protected, .source, .retention, .reminder:
            EmptyView()
        }
    }

    private func refreshAccess() async {
        guard self.settings.meetingVideoEnabled else { return self.screenAccess.cancel() }
        self.isAccessibilityAllowed = self.checkAccessibility()
        await self.screenAccess.refresh()
    }
}
