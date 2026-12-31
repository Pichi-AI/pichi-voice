import AppKit
import ApplicationServices
import SwiftUI

enum MeetingVideoHint: String, CaseIterable {
    case protected, application, screenAccess, accessibility, reminder

    init(isProtected: Bool, canFindWindow: Bool, needsScreenAccess: Bool, needsAccessibility: Bool) {
        if isProtected {
            self = .protected
        } else if !canFindWindow {
            self = .application
        } else if needsScreenAccess {
            self = .screenAccess
        } else {
            self = needsAccessibility ? .accessibility : .reminder
        }
    }

    var text: String {
        switch self {
        case .protected: AppLocalization.text("Protected meetings are recorded without video.")
        case .application:
            AppLocalization.format(
                "The call window is found in apps: %@. In a browser, only in Chrome: %@. Choose another source in Video.",
                MeetingCallVideoText.applications,
                MeetingCallVideoText.pages
            )
        case .screenAccess: AppLocalization.text("Video needs Screen Recording access.")
        case .accessibility: AppLocalization.text("Video needs Accessibility access.")
        case .reminder: AppLocalization.text("Tell the participants about the video recording.")
        }
    }
}

extension SettingsStore {
    var nextMeetingIsProtected: Bool {
        !MeetingScreenRecorder.preferencesAllowVideo(
            save: self.meetingSaveAudio,
            encrypt: self.meetingEncryptLocalRecordings,
            mask: self.meetingMaskSavedVoices,
            clean: self.meetingPIIRedactionEnabled
        )
    }

    /// What the next recording does when no source is chosen by hand.
    func automaticVideoLabel(
        mode: MeetingCaptureMode,
        microphoneOff: Bool,
        application: MeetingApplicationIdentity?
    ) -> String {
        guard self.nextMeetingHasVideo, mode.capturesComputerAudio, !microphoneOff, !self.nextMeetingIsProtected else {
            return AppLocalization.text("Off")
        }
        return MeetingCallVideoText.canFindWindow(of: application) ? MeetingCallVideoText.source : AppLocalization.text("Choose a source…")
    }
}

enum MeetingCallVideoText {
    static var applications: String {
        self.list(MeetingCommunicationModuleHost.snapshot.callWindowVideoApplications)
    }

    static var pages: String { self.list(MeetingCommunicationModuleHost.snapshot.callPageVideoServices) }

    static var sharing: String {
        AppLocalization.format(
            "When you share your screen or a window in %@, the video includes it too.",
            self.list(MeetingCommunicationModuleHost.snapshot.sharingVideoApplications)
        ) + " " + AppLocalization.text(
            "For calls in Chrome, a shared tab is included too. Begin sharing during the recording. A shared screen also needs macOS 27 or later and a single monitor."
        )
    }

    static var source: String {
        let modules = MeetingCommunicationModuleHost.snapshot, applications = modules.callWindowVideoApplications
        let pages = modules.callPageVideoServices.filter { !applications.contains($0) }
        return AppLocalization.format("Call window, auto (%@)", self.list(applications + pages))
    }

    static var explanation: String {
        AppLocalization.format(
            "Finds the call window in apps: %@. In a browser, records only the call page and only in Chrome: %@. Works when computer audio is recorded. You can choose otherwise for each recording.",
            self.applications,
            self.pages
        ) + " " + self.sharing
    }

    private static func list(_ applications: [String]) -> String {
        applications.formatted(.list(type: .and).locale(AppLocalization.locale))
    }

    /// No application means the sound of the whole computer.
    static func canFindWindow(of application: MeetingApplicationIdentity?) -> Bool {
        MeetingVideoWindowSelector(application: application, modules: MeetingCommunicationModuleHost.snapshot).canFindWindow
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

extension Binding where Value == MeetingVideoWindow? {
    /// Removing the chosen source leaves the recording without any video.
    func turningOff(_ settings: SettingsStore) -> Self {
        Binding(get: { self.wrappedValue }, set: { source in
            self.wrappedValue = source
            if source == nil { settings.nextMeetingHasVideo = false }
        })
    }
}

/// The video of the next recording, wherever it starts. The general setting is where the switch begins, and nothing here changes it.
struct MeetingVideoSwitch: View {
    let mode: MeetingCaptureMode
    let microphoneOff: Bool
    let application: MeetingApplicationIdentity?
    @Binding var source: MeetingVideoWindow?
    let isStarting: Bool
    let pageOffersScreenAccess: Bool
    @ObservedObject var settings: SettingsStore = .shared

    @Environment(\.meetingVideoAccess) private var access

    var body: some View {
        if self.mode.capturesComputerAudio, !self.microphoneOff {
            MeetingVideoSwitchContent(
                title: "Record video",
                explanation: nil,
                identifier: "meeting.setup.video.switch",
                isOn: Binding(
                    get: { self.source != nil || self.settings.nextMeetingHasVideo },
                    set: { isOn in
                        self.settings.nextMeetingHasVideo = isOn
                        if !isOn { self.source = nil }
                    }
                ),
                isAutomatic: self.source == nil,
                canFindWindow: self.source != nil || MeetingCallVideoText.canFindWindow(of: self.application),
                offersScreenAccess: self.source == nil && !self.pageOffersScreenAccess,
                access: self.access,
                settings: self.settings,
                screenAccess: self.access.makeScreenAccess()
            )
            .disabled(self.isStarting)
        }
    }
}

/// The general setting: where the switch of every next recording begins.
struct MeetingVideoSetting: View {
    @ObservedObject var settings: SettingsStore

    @Environment(\.meetingVideoAccess) private var access

    var body: some View {
        MeetingVideoSwitchContent(
            title: "Record the call window automatically",
            explanation: MeetingCallVideoText.explanation,
            identifier: "meeting.settings.video.automatic",
            isOn: self.$settings.meetingVideoEnabled,
            isAutomatic: true,
            canFindWindow: true,
            offersScreenAccess: true,
            access: self.access,
            settings: self.settings,
            screenAccess: self.access.makeScreenAccess()
        )
    }
}

private struct MeetingVideoSwitchContent: View {
    let title: LocalizedStringKey
    let explanation: String?
    let identifier: String
    @Binding var isOn: Bool
    let isAutomatic: Bool
    let canFindWindow: Bool
    let offersScreenAccess: Bool
    let access: MeetingVideoAccess
    @ObservedObject var settings: SettingsStore
    @StateObject var screenAccess: DictationScreenPermissionController

    @Environment(\.theme) private var theme
    @State private var isAccessibilityAllowed = true

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Toggle(self.title, isOn: self.$isOn)
                .fluidSwitch()
                .fluidText(.rowTitle)
                .foregroundStyle(self.theme.look.text)
                .accessibilityIdentifier(self.identifier)
            if let explanation {
                Text(verbatim: explanation)
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let hint = self.hint {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: self.theme.metrics.spacing.md) { self.row(for: hint) }
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) { self.row(for: hint) }
                }
            }
        }
        .task(id: self.isOn) { await self.refreshAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await self.refreshAccess() }
        }
        .onDisappear { self.screenAccess.cancel() }
    }

    private var hint: MeetingVideoHint? {
        guard self.isOn, self.screenAccess.hasChecked else { return nil }
        return MeetingVideoHint(
            isProtected: self.settings.nextMeetingIsProtected,
            canFindWindow: self.canFindWindow,
            needsScreenAccess: self.offersScreenAccess && !self.screenAccess.isAllowed,
            needsAccessibility: self.isAutomatic && !self.isAccessibilityAllowed
        )
    }

    @ViewBuilder private func row(for hint: MeetingVideoHint) -> some View {
        Text(verbatim: hint.text)
            .fluidText(.label)
            .foregroundStyle(self.theme.look.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("\(self.identifier).\(hint.rawValue)")
        switch hint {
        case .screenAccess:
            Button(self.screenAccess.requiresSettings ? "Open System Settings" : "Allow screen access") {
                Task { await self.screenAccess.requestIfNeeded { self.isOn } }
            }
            .fluidAction()
            .disabled(self.screenAccess.isRequesting)
            .accessibilityIdentifier("\(self.identifier).allow-screen")
        case .accessibility:
            Button("Open Accessibility Settings", action: self.access.openAccessibilitySettings)
                .fluidAction()
                .accessibilityIdentifier("\(self.identifier).allow-accessibility")
        case .protected, .application, .reminder:
            EmptyView()
        }
    }

    private func refreshAccess() async {
        guard self.isOn else { return self.screenAccess.cancel() }
        self.isAccessibilityAllowed = self.access.checkAccessibility()
        await self.screenAccess.refresh()
    }
}
