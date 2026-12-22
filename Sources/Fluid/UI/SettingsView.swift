//
//  SettingsView.swift
//  fluid
//
//  App preferences and audio device settings
//

import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var appServices: AppServices
    private var asr: ASRService {
        self.appServices.asr
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var updater = SimpleUpdater.shared
    let selectedSection: SettingsSection
    let searchResults: [SettingsSearchResult]
    let searchScrollRequest: Int
    let meetingSettingsEditor: () -> AnyView
    @ObservedObject var microphonePreferenceCoordinator: MicrophonePreferenceCoordinator
    @Binding var appear: Bool
    @Binding var visualizerNoiseThreshold: Double
    @Binding var selectedInputUID: String
    @Binding var selectedOutputUID: String
    @Binding var inputDevices: [AudioDevice.Device]
    @Binding var outputDevices: [AudioDevice.Device]
    @Binding var accessibilityEnabled: Bool
    @Binding var primaryDictationShortcuts: [HotkeyShortcut]
    @Binding var activeShortcutRecordingTarget: ShortcutRecordingTarget?
    @Binding var shortcutRecordingMessage: String?
    @Binding var commandModeShortcut: HotkeyShortcut?
    @Binding var rewriteShortcut: HotkeyShortcut
    @Binding var cancelRecordingShortcut: HotkeyShortcut?
    @Binding var pasteLastTranscriptionShortcut: HotkeyShortcut?
    @Binding var commandModeShortcutEnabled: Bool
    @Binding var rewriteShortcutEnabled: Bool
    @Binding var pasteLastTranscriptionShortcutEnabled: Bool
    @Binding var hotkeyMode: HotkeyActivationMode
    @Binding var enableStreamingPreview: Bool
    @Binding var copyToClipboard: Bool

    // CRITICAL FIX: Cache default device names to avoid CoreAudio calls during view body evaluation.
    // Querying AudioDevice.getDefaultInputDevice() in the view body triggers HALSystem::InitializeShell()
    // which races with SwiftUI's AttributeGraph metadata processing and causes EXC_BAD_ACCESS crashes.
    @State private var cachedDefaultInputUID: String = ""
    @State private var cachedDefaultOutputName: String = ""

    // Detailed analytics defaults on; the basic daily activity policy is separate.
    @State private var shareDetailedAnalytics: Bool = AnalyticsConfig.fromBundle().isConfigured && SettingsStore.shared.shareDetailedAnalytics
    @State private var showAnalyticsPrivacy: Bool = false
    @State private var pendingDetailedAnalyticsValue: Bool? = nil
    @State private var showDetailedAnalyticsConfirmation: Bool = false
    @State private var rollbackVersion: String = ""
    @State private var isRollingBack: Bool = false
    @State private var rollbackOptions: [SimpleUpdater.ReleaseBuildOption] = []
    @State private var selectedRollbackVersion = ""
    @State private var isLoadingRollbackVersions = false
    @State private var rollbackVersionsLoaded = false
    @State private var rollbackVersionsError: String?
    @State private var audioHistoryBudgetText: String = Self.audioBudgetText(for: SettingsStore.shared.audioHistoryBudgetGB)
    @State private var audioHistoryUsageBytes: Int64 = 0
    @State private var draggedMicrophoneUID: String?
    @State private var hoveredMicrophoneUID: String?
    @State private var searchScrollCoordinator = SettingsSearchScrollCoordinator()

    let hotkeyManager: GlobalHotkeyManager?
    let menuBarManager: MenuBarManager
    let startRecording: () -> Void
    let refreshDevices: () -> Void
    let openAccessibilitySettings: () -> Void
    let restartApp: () -> Void
    let revealAppInFinder: () -> Void
    let openApplicationsFolder: () -> Void

    private func isRecording(_ target: ShortcutRecordingTarget) -> Bool {
        self.activeShortcutRecordingTarget == target
    }

    private var detailedAnalyticsToggleBinding: Binding<Bool> {
        Binding(
            get: {
                self.pendingDetailedAnalyticsValue ?? self.shareDetailedAnalytics
            },
            set: { newValue in
                // User is trying to turn OFF → ask first
                if self.shareDetailedAnalytics, !newValue {
                    self.pendingDetailedAnalyticsValue = false
                    self.showDetailedAnalyticsConfirmation = true

                    return
                }

                // Normal ON path
                self.applyAnalyticsConsentChange(newValue)
            }
        )
    }

    private var detailedAnalyticsConfirmationBinding: Binding<Bool> {
        Binding(
            get: { self.showDetailedAnalyticsConfirmation },
            set: { newValue in
                // Only open modal if we have a pending value
                if newValue {
                    if self.pendingDetailedAnalyticsValue != nil {
                        self.showDetailedAnalyticsConfirmation = true
                    }
                } else {
                    // Closing the modal: reset pending state
                    self.showDetailedAnalyticsConfirmation = false
                    self.pendingDetailedAnalyticsValue = nil
                }
            }
        )
    }

    private var currentAppVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        return UpdateReleaseSelection.displayVersion(version: version,
            tag: Bundle.main.object(forInfoDictionaryKey: "AppReleaseTag") as? String)
    }

    private var appDisplayName: String {
        Bundle.main.fluidAppDisplayName
    }

    private var launchAtStartupBinding: Binding<Bool> {
        Binding(
            get: { self.settings.launchAtStartupEnabled },
            set: { self.settings.setLaunchAtStartup($0) }
        )
    }

    private typealias DictationRouting = DictationShortcutRouting<HotkeyShortcut, SettingsStore.DictationPromptSelection>

    private func dictationStyleTitle(_ style: SettingsStore.DictationPromptSelection) -> String {
        switch style {
        case .off: AppLocalization.text("Basic — No cleanup")
        case .default: SettingsStore.DictationModeLabels.externalDefault
        case .privateAI: SettingsStore.DictationModeLabels.smartWithModel
        case let .profile(id):
            self.settings.promptProfiles(for: .dictate).first(where: { $0.id == id }).map { $0.name.isEmpty ? AppLocalization.text("Untitled") : $0.name } ?? AppLocalization.text("Default")
        }
    }

    private func dictationStylePicker(for package: DictationRouting.Package, routing: DictationRouting) -> some View {
        let profiles = self.settings.promptProfiles(for: .dictate)
        let privateAIAvailable = PrivateAIProviderPromptFormat.isAvailable(settings: self.settings)
        let title = self.dictationStyleTitle(package.style)
        return Menu {
            Section("ON-DEVICE") {
                self.dictationStyleOption(.off, for: package, routing: routing)
                if PrivateFeatures.privateAIProvider {
                    self.dictationStyleOption(.privateAI, for: package, routing: routing, isAvailable: privateAIAvailable)
                }
            }
            Section("CUSTOM STYLES") {
                self.dictationStyleOption(.default, for: package, routing: routing)
                ForEach(profiles) { profile in
                    self.dictationStyleOption(.profile(profile.id), for: package, routing: routing)
                }
            }
        } label: {
            Text(title).lineLimit(1)
        }
        .fluidDropdownStyle(fillsWidth: true)
        .frame(width: Self.dictationStyleColumnWidth)
        .disabled(self.isRecordingAnyShortcut)
        .accessibilityLabel("Cleanup style for \(package.key.displayString)")
        .accessibilityValue(title)
    }

    private func dictationStyleOption(
        _ style: SettingsStore.DictationPromptSelection,
        for package: DictationRouting.Package,
        routing: DictationRouting,
        isAvailable: Bool = true
    ) -> some View {
        let blocker = routing.blocker(moving: package, to: style)
        let name = self.dictationStyleTitle(style)
        let label = switch blocker {
        case let .taken(by: owner)?: AppLocalization.format("%@ · used by %@", name, owner.displayString)
        case .mainKeysOnly?: AppLocalization.format("%@ · keyboard keys only", name)
        case nil: name
        }
        let isSelected = Binding(
            get: { style == package.style },
            set: { isOn in if isOn { self.setDictationStyle(style, for: package) } }
        )
        return Toggle(label, isOn: isSelected)
            .disabled(!isAvailable || blocker != nil)
    }

    var body: some View {
        Group {
            if self.selectedSection == .fluidMeet {
                self.fluidMeetPage
            } else {
                self.settingsScrollView
            }
        }
        .id(self.selectedSection)
        .sheet(isPresented: self.$showAnalyticsPrivacy) {
            AnalyticsPrivacyView()
                .frame(minWidth: 520, minHeight: 520)
                .appTheme(self.theme)
        }
        .sheet(isPresented: self.detailedAnalyticsConfirmationBinding) {
            AnalyticsConfirmationView(
                onConfirm: {
                    if let pending = pendingDetailedAnalyticsValue {
                        self.applyAnalyticsConsentChange(pending)
                    }
                    self.pendingDetailedAnalyticsValue = nil
                    self.showDetailedAnalyticsConfirmation = false
                },
                onCancel: {
                    self.pendingDetailedAnalyticsValue = nil
                    self.showDetailedAnalyticsConfirmation = false
                }
            )
        }
        .task(id: self.selectedSection) {
            await self.prepareSelectedSection()
        }
        .onChange(of: self.visualizerNoiseThreshold) { _, newValue in
            SettingsStore.shared.visualizerNoiseThreshold = newValue
        }
    }

    private var fluidMeetPage: some View {
        VStack(spacing: 0) {
            self.fluidMeetEnableCard
                .padding([.horizontal, .top], FluidPageLayout.inset)
                .padding(.bottom, self.theme.metrics.spacing.sm)
                .frame(maxWidth: FluidPageLayout.Width.form.maximum)
                .frame(maxWidth: .infinity)
                .padding(.trailing, SettingsPersistentScroller.gutterWidth)

            if self.settings.fluidMeetEnabled {
                SettingsPersistentScrollView(
                    theme: self.theme,
                    colorScheme: self.colorScheme,
                    searchScrollCoordinator: self.searchScrollCoordinator,
                    searchScrollTarget: self.selectedSectionSearchResults.first?.target == .meetingIntegrations ? .meetingIntegrations : nil,
                    searchScrollRequest: self.searchScrollRequest
                ) {
                    self.meetingSettingsEditor()
                        .fluidPageContent(width: .form)
                        .environment(\.settingsSearchPresentation, self.settingsSearchPresentation)
                }
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    private var fluidMeetEnableCard: some View {
        FluidSettingsGroup {
            self.switchRow(
                title: "Enable FluidMeet",
                description: "Record and transcribe meetings. Turning this off hides FluidMeet and stops meeting detection. Your saved meetings are kept.",
                footnote: self.appServices.hasActiveMeetingSessionActivity
                    ? "Finish the current meeting recording or processing before turning FluidMeet off." : nil,
                isOn: Binding(
                    get: { self.settings.fluidMeetEnabled },
                    set: { self.appServices.setFluidMeetEnabled($0) }
                )
            )
            .disabled(self.appServices.hasActiveMeetingSessionActivity)
        }
        .settingsSearchTarget(.fluidMeet)
        .environment(\.settingsSearchPresentation, self.settingsSearchPresentation)
    }

    private var settingsScrollView: some View {
        SettingsPersistentScrollView(
            theme: self.theme,
            colorScheme: self.colorScheme,
            searchScrollCoordinator: self.searchScrollCoordinator,
            searchScrollTarget: self.selectedSectionSearchResults.first?.target,
            searchScrollRequest: self.searchScrollRequest
        ) {
            VStack(spacing: 16) {
                self.generalPage
                    .shownInSettingsSection(.general, selectedSection: self.selectedSection)

                // Shortcuts needs Accessibility; without it the page shows how to turn it on.
                if self.selectedSection == .shortcuts {
                    if self.accessibilityEnabled {
                        self.shortcutsPage
                    } else {
                        self.accessibilityAccessGroup
                            .settingsSearchTarget(.globalHotkey)
                            .shownInSettingsSection(.shortcuts, selectedSection: self.selectedSection)
                    }
                }

                self.dictationPage
                    .shownInSettingsSection(.dictation, selectedSection: self.selectedSection)

                if self.selectedSection == .dictationFormatting {
                    self.formattingPage
                }

                // The page title already says these are notifications, so the group has no title.
                FluidSettingsGroup {
                    self.switchRow(
                        title: "AI Enhancement Failures",
                        description: "Notify when AI Enhancement fails and raw transcription is typed.",
                        isOn: Binding(
                            get: { SettingsStore.shared.notifyAIProcessingFailures },
                            set: { SettingsStore.shared.notifyAIProcessingFailures = $0 }
                        )
                    )
                    .settingsSearchTarget(.aiEnhancementFailures)

                    self.switchRow(
                        title: "Microphone Changes",
                        description: "Show an alert when FluidVoice changes or loses its microphone.",
                        isOn: Binding(
                            get: { self.settings.showMicrophoneChangeAlerts },
                            set: { enabled in
                                self.settings.showMicrophoneChangeAlerts = enabled
                                if enabled == false {
                                    MicrophoneChangeOverlayController.shared.hide()
                                }
                            }
                        )
                    )
                    .settingsSearchTarget(.microphoneChanges)

                    self.switchRow(
                        title: "Paste Check",
                        description: "Show a card when FluidVoice can't confirm that pasted text landed.",
                        isOn: Binding(
                            get: { self.settings.showPasteCheckAlerts },
                            set: { self.settings.showPasteCheckAlerts = $0 }
                        )
                    )
                    .settingsSearchTarget(.pasteCheck)
                }
                .shownInSettingsSection(.notifications, selectedSection: self.selectedSection)

                // Audio devices: the microphone order FluidVoice tries, and where sound plays.
                VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
                    FluidSettingsGroup(
                        title: "Microphones",
                        hint: "Tried from top to bottom",
                        footnote: "Drag to reorder; unavailable devices keep their place. This order applies only to FluidVoice and does not change your macOS input."
                    ) {
                        self.microphonePriorityRows
                        if self.selectedInputDevice?.isBluetooth == true {
                            FluidSettingsBlock {
                                Label(
                                    "Bluetooth microphone mode can reduce headphone playback quality. Prefer a wired, USB, or display microphone when available.",
                                    systemImage: "exclamationmark.triangle"
                                )
                                .fluidText(.body)
                                .foregroundStyle(self.theme.look.text)
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        FluidSettingsBlock {
                            HStack(spacing: self.theme.metrics.spacing.sm) {
                                Button("Refresh") {
                                    self.refreshDevices()
                                    // Update cached default device names on refresh
                                    let defaultInput = AudioDevice.getDefaultInputDevice()
                                    self.cachedDefaultInputUID = defaultInput?.uid ?? ""
                                    self.cachedDefaultOutputName = AudioDevice.getDefaultOutputDevice()?.name ?? ""
                                }
                                .fluidAction()
                                if self.settings.suppressedMicrophoneUIDs.isEmpty == false {
                                    Button("Restore Removed") {
                                        self.settings.restoreRemovedMicrophones(with: self.inputDevices)
                                        self.refreshActiveInputSelection()
                                    }
                                    .fluidAction()
                                    .disabled(self.isMicrophonePriorityEditingDisabled)
                                }
                            }
                        }
                    }
                    .settingsSearchTarget(.inputDevicePriority)
                    .onChange(of: self.inputDevices) { _, newDevices in
                        let defaultInput = AudioDevice.getDefaultInputDevice()
                        self.cachedDefaultInputUID = defaultInput?.uid ?? ""
                        guard newDevices.isEmpty == false else { return }
                        if let selectedInput = self.appServices.microphonePreferenceCoordinator
                            .reconcileMicrophoneSelection(
                                availableInputs: newDevices,
                                defaultInputUID: self.cachedDefaultInputUID
                            )
                        {
                            self.selectedInputUID = selectedInput.uid
                        }
                    }

                    FluidSettingsGroup(title: "Output") {
                        FluidSettingsRow(title: "Output Device") {
                            FluidDropdownPicker(
                                "Output device",
                                selectedTitle: self.outputDevices.first(where: { $0.uid == self.selectedOutputUID }).map { Self.outputDeviceDisplayName($0.name, isSystemDefault: $0.name == self.cachedDefaultOutputName) } ?? AppLocalization.text("Loading..."),
                                selection: self.$selectedOutputUID
                            ) {
                                // Handle empty state gracefully
                                if self.outputDevices.isEmpty {
                                    Text("Loading...").tag("")
                                } else {
                                    ForEach(self.outputDevices, id: \.uid) { dev in
                                        // Add "(System Default)" tag using cached name to avoid CoreAudio calls during layout
                                        let isSystemDefault = !self.cachedDefaultOutputName.isEmpty && dev.name == self.cachedDefaultOutputName
                                        Text(Self.outputDeviceDisplayName(dev.name, isSystemDefault: isSystemDefault)).tag(dev.uid)
                                    }
                                }
                            }
                            .fluidDropdownStyle()
                            .frame(width: 240)
                            .disabled(self.asr.isRunning) // Disable device changes during recording
                            .onChange(of: self.selectedOutputUID) { oldUID, newUID in
                                guard !newUID.isEmpty else { return }

                                // Prevent device changes during active recording
                                if self.asr.isRunning {
                                    DebugLogger.shared.warning("Cannot change output device during recording", source: "SettingsView")
                                    // Revert to previous value
                                    self.selectedOutputUID = oldUID
                                    return
                                }

                                SettingsStore.shared.preferredOutputDeviceUID = newUID
                                _ = AudioDevice.setDefaultOutputDevice(uid: newUID)
                            }
                            // Sync selection when devices load or change
                            .onChange(of: self.outputDevices) { _, newDevices in
                                // Update cached default device name when device list changes
                                self.cachedDefaultOutputName = AudioDevice.getDefaultOutputDevice()?.name ?? ""

                                if !newDevices.isEmpty {
                                    let currentValid = newDevices.contains { $0.uid == self.selectedOutputUID }
                                    if !currentValid {
                                        if let prefUID = SettingsStore.shared.preferredOutputDeviceUID,
                                           newDevices.contains(where: { $0.uid == prefUID })
                                        {
                                            self.selectedOutputUID = prefUID
                                        } else if let defaultUID = AudioDevice.getDefaultOutputDevice()?.uid,
                                                  newDevices.contains(where: { $0.uid == defaultUID })
                                        {
                                            self.selectedOutputUID = defaultUID
                                        } else {
                                            self.selectedOutputUID = newDevices.first?.uid ?? ""
                                        }
                                    }
                                }
                            }
                        }
                        .settingsSearchTarget(.outputDevice)
                    }
                }
                .shownInSettingsSection(.audio, selectedSection: self.selectedSection)

                // Overlay: its look (bottom overlay only), where and how it shows, and the visualizer.
                VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
                    if self.settings.overlayPosition == .bottom {
                        FluidSettingsGroup(title: "Look") {
                            self.overlayMaterialSettings
                        }
                    }

                    // Pichi: these settings work during a recording too, so there is no note that they are disabled.
                    FluidSettingsGroup(title: "Placement & Behavior") {
                        FluidSettingsRow(title: "Overlay Position", description: "Where the recording indicator appears on screen.") {
                            FluidDropdownPicker("Overlay position", selectedTitle: AppLocalization.text(self.settings.overlayPosition.displayName), selection: self.$settings.overlayPosition) {
                                ForEach(SettingsStore.OverlayPosition.allCases, id: \.self) { position in
                                    Text(AppLocalization.text(position.displayName)).tag(position)
                                }
                            }
                            .fluidDropdownStyle()
                            .frame(width: 170, alignment: .trailing)
                        }
                        .settingsSearchTarget(.overlayPosition)

                        FluidSettingsRow(
                            title: self.settings.overlayPosition == .bottom ? "Dictation Overlay Size" : "Notch Style",
                            description: self.settings.overlayPosition == .bottom
                                ? "How large the recording indicator appears."
                                : "Choose the regular notch or the compact layout."
                        ) {
                            if self.settings.overlayPosition == .bottom {
                                FluidDropdownPicker("Overlay size", selectedTitle: AppLocalization.text(self.settings.overlaySize.displayName), selection: self.$settings.overlaySize) {
                                    ForEach(SettingsStore.OverlaySize.allCases, id: \.self) { size in
                                        Text(AppLocalization.text(size.displayName)).tag(size)
                                    }
                                }
                                .fluidDropdownStyle()
                                .frame(width: 170, alignment: .trailing)
                            } else {
                                FluidDropdownPicker(
                                    "Notch presentation",
                                    selectedTitle: AppLocalization.text(self.settings.notchPresentationMode.displayName),
                                    selection: self.$settings.notchPresentationMode
                                ) {
                                    ForEach(SettingsStore.NotchPresentationMode.allCases, id: \.self) { mode in
                                        Text(AppLocalization.text(mode.displayName)).tag(mode)
                                    }
                                }
                                .fluidDropdownStyle()
                                .frame(width: 170, alignment: .trailing)
                            }
                        }
                        .settingsSearchTarget(.overlayStyle)

                        if self.settings.overlayPosition == .bottom {
                            FluidSettingsRow(title: "Bottom Offset", description: "Distance from the bottom of the screen.") {
                                HStack(spacing: 6) {
                                    Slider(value: self.$settings.overlayBottomOffset, in: 20...500)
                                        .tint(self.theme.look.switchOn)
                                        .controlSize(.small)
                                        .frame(width: 110)
                                        .accessibilityLabel("Bottom offset")
                                    Text("\(Int(self.settings.overlayBottomOffset)) px")
                                        .fluidText(.label)
                                        .fluidMonospacedDigit()
                                        .foregroundStyle(self.theme.look.secondaryText)
                                        .frame(width: 54, alignment: .trailing)
                                }
                                .frame(width: 170, alignment: .trailing)
                            }
                            .settingsSearchTarget(.bottomOffset)
                        }

                        self.switchRow(
                            title: "Live Preview",
                            description: self.livePreviewNote ?? "Show transcription text in the overlay while you speak.",
                            isOn: self.$enableStreamingPreview
                        )
                        .disabled(self.livePreviewNote != nil)
                        .onChange(of: self.enableStreamingPreview) { _, newValue in
                            SettingsStore.shared.enableStreamingPreview = newValue
                        }
                        .settingsSearchTarget(.livePreview)

                        FluidSettingsRow(title: "Meeting Overlay", description: "Choose the display used when your next meeting starts.") {
                            FluidDropdownPicker(
                                "Meeting overlay",
                                selectedTitle: AppLocalization.text(self.settings.meetingOverlayPreference == .pill ? "Pill" : "Captions"),
                                selection: self.$settings.meetingOverlayPreference
                            ) {
                                ForEach(MeetingOverlayPreference.allCases, id: \.self) { preference in
                                    Text(preference == .pill ? "Pill" : "Captions").tag(preference)
                                }
                            }
                            .fluidDropdownStyle()
                            .frame(width: 170, alignment: .trailing)
                        }
                        .settingsSearchTarget(.meetingOverlay)
                    }

                    FluidSettingsGroup(title: "Visualizer") {
                        VStack(spacing: 0) {
                            FluidSettingsRow(title: "Sensitivity", description: "How strongly the visualizer reacts to sound.") {
                                Button("Reset") {
                                    self.visualizerNoiseThreshold = 0.4
                                    SettingsStore.shared.visualizerNoiseThreshold = self.visualizerNoiseThreshold
                                }
                                .fluidAction()
                            }
                            self.overlaySliderLine(low: AppLocalization.text("scale.more", defaultValue: "More"), high: AppLocalization.text("Less"), value: String(format: "%.2f", self.visualizerNoiseThreshold)) {
                                Slider(value: self.$visualizerNoiseThreshold, in: 0.01...0.8, step: 0.01)
                                    .accessibilityLabel("Sensitivity")
                            }
                        }
                        .settingsSearchTarget(.overlaySensitivity)

                        VStack(spacing: 0) {
                            FluidSettingsRow(
                                title: "Transcription Preview Length",
                                description: self.previewLengthNote ?? "How many recent characters appear in the notch or pill preview."
                            ) {
                                Text("\(self.settings.transcriptionPreviewCharLimit) chars")
                                    .fluidText(.label)
                                    .fluidMonospacedDigit()
                                    .foregroundStyle(self.theme.look.secondaryText)
                            }
                            self.overlaySliderLine(low: AppLocalization.text("Less"), high: AppLocalization.text("scale.more", defaultValue: "More"), value: nil) {
                                Slider(
                                    value: Binding(
                                        get: { Double(self.settings.transcriptionPreviewCharLimit) },
                                        set: { self.settings.transcriptionPreviewCharLimit = Int($0.rounded()) }
                                    ),
                                    in: Double(SettingsStore.transcriptionPreviewCharLimitRange.lowerBound)...Double(SettingsStore.transcriptionPreviewCharLimitRange.upperBound),
                                    step: Double(SettingsStore.transcriptionPreviewCharLimitStep)
                                )
                                .accessibilityLabel("Transcription preview length")
                                .disabled(self.previewLengthNote != nil)
                            }
                        }
                        .settingsSearchTarget(.transcriptionPreviewLength)
                    }
                }
                .shownInSettingsSection(.overlay, selectedSection: self.selectedSection)

                // Data & Diagnostics: backups of your data, and logs for troubleshooting.
                VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
                    FluidSettingsGroup(title: "Backup") {
                        self.backupUtilityRow()
                    }
                    .settingsSearchTarget(.backupAndRestore)

                    FluidSettingsGroup(
                        title: "Logs",
                        footnote: "Crash diagnostics are stored locally. Use Reveal in Finder to find them."
                    ) {
                        self.switchRow(
                            title: "Show Debug Logs in App",
                            description: "File logs are always collected for diagnostics.",
                            isOn: Binding(
                                get: { SettingsStore.shared.enableDebugLogs },
                                set: { SettingsStore.shared.enableDebugLogs = $0 }
                            )
                        )
                        FluidSettingsRow(
                            title: "Debug Log",
                            description: "Detailed information about what the app did, to help with troubleshooting."
                        ) {
                            Button("Reveal in Finder") {
                                let url = FileLogger.shared.currentLogFileURL()
                                if FileManager.default.fileExists(atPath: url.path) {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                } else {
                                    DebugLogger.shared.info("Log file not found at \(url.path)", source: "SettingsView")
                                }
                            }
                            .fluidAction()
                        }
                    }
                    .settingsSearchTarget(.debugLogs)
                }
                .shownInSettingsSection(.dataAndDiagnostics, selectedSection: self.selectedSection)

                // Experimental: features still being tried out.
                VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
                    FluidSettingsGroup {
                        self.returnToStartingFieldToggle
                        DictionaryMatcherExperimentSettings()
                            .disabled(self.asr.isRunningOrStarting)
                            .settingsSearchTarget(.dictionaryMatcherExperiments)
                        self.switchRow(
                            title: "Faster Long Dictation",
                            description: "For long recordings, reuse completed live windows and process only the remaining tail when you stop.",
                            footnote: "Parakeet only. Falls back to normal transcription if reuse is unavailable or fails.",
                            isOn: Binding(
                                get: { SettingsStore.shared.experimentalParakeetUnifiedFinalEnabled },
                                set: { SettingsStore.shared.experimentalParakeetUnifiedFinalEnabled = $0 }
                            )
                        )
                        .settingsSearchTarget(.fasterLongDictation)
                        self.overlayClosingAnimationSetting
                            .settingsSearchTarget(.overlayClosingAnimation)
                        self.switchRow(
                            title: "Show Performance in History",
                            description: "Display transcription time, cleanup time, and Fluid Intelligence speed.",
                            isOn: Binding(
                                get: { SettingsStore.shared.showHistoryPerformanceMetrics },
                                set: { SettingsStore.shared.showHistoryPerformanceMetrics = $0 }
                            )
                        )
                        .settingsSearchTarget(.historyPerformance)
                        self.switchRow(
                            title: "Enable Local API",
                            description: "Let other apps on this Mac transcribe audio, process text with AI, read transcription history and meetings, including one in progress, and edit the dictionary through a local HTTP endpoint at 127.0.0.1.",
                            footnote: "Changes take effect after you restart FluidVoice.",
                            isOn: Binding(
                                get: { SettingsStore.shared.localAPIEnabled },
                                set: { SettingsStore.shared.localAPIEnabled = $0 }
                            )
                        )
                        .settingsSearchTarget(.localAPI)
                    }

                    if !PrivateAIIntegrationService.dictationContextModelIDs.isEmpty {
                        FluidSettingsGroup(title: "On-screen context") {
                            DictationScreenContextSettings(settings: self.settings, isBusy: self.asr.isRunningOrStarting)
                        }
                        .settingsSearchTarget(.dictationScreenContext)
                    }
                }
                .shownInSettingsSection(.experimental, selectedSection: self.selectedSection)
            }
            .padding(.bottom, 28)
            // Settings read best at a fixed width; a bigger popup adds margin, not longer rows.
            .fluidPageContent(width: .form)
            .settingsSearchTarget(self.selectedSection.searchTarget)
            .environment(\.settingsSearchPresentation, self.settingsSearchPresentation)
        }
    }

    private func exportBackup() {
        Task { await self.performBackupExport() }
    }

    private func performBackupExport() async {
        do {
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = BackupService.shared.suggestedFilename()

            guard panel.runModal() == .OK, let url = panel.url else { return }

            let document = try await BackupService.shared.makeBackupDocument()
            let data = try BackupService.shared.encode(document)
            try data.write(to: url, options: .atomic)

            self.presentInfoAlert(
                title: "Backup Exported",
                message: AppBrand.format("Saved your FluidVoice backup to:\n%@", url.path)
            )
        } catch {
            self.presentErrorAlert(
                title: "Backup Export Failed",
                message: error.localizedDescription
            )
        }
    }

    private func importBackup() {
        Task { await self.performBackupImport() }
    }

    static func backupImportConfirmation(exportedAt: Date, fileTranscriptCount: Int?) -> NSAlert {
        let formatter = DateFormatter()
        formatter.locale = AppLocalization.locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        var changes = AppLocalization.text("This replaces your current settings, prompt profiles, and stats history.")
        if let fileTranscriptCount {
            changes += " " + (fileTranscriptCount == 0
                ? AppLocalization.text("This backup has no file transcripts. Importing it will clear your saved file transcripts.")
                : AppLocalization.text("The file transcripts in this backup will replace your saved file transcripts."))
        }

        let confirm = NSAlert()
        confirm.messageText = AppLocalization.text("Import this backup?")
        confirm.informativeText = AppLocalization.format(
            "%@\n\nExported: %@\nAPI keys are not included and will not be changed.",
            changes, formatter.string(from: exportedAt)
        )
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: AppLocalization.text("Import"))
        confirm.addButton(withTitle: AppLocalization.text("Cancel"))
        return confirm
    }

    private func performBackupImport() async {
        do {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [.json]

            guard panel.runModal() == .OK, let url = panel.url else { return }

            let data = try Data(contentsOf: url)
            let document = try BackupService.shared.decode(data)

            let confirm = Self.backupImportConfirmation(
                exportedAt: document.exportedAt, fileTranscriptCount: document.fileTranscriptionHistory?.count
            )
            guard confirm.runModal() == .alertFirstButtonReturn else { return }

            try await BackupService.shared.restore(document)
            self.syncLocalSettingsAfterBackupRestore()

            self.presentInfoAlert(
                title: "Backup Imported",
                message: AppLocalization.text("Your settings, prompt profiles, and stats were restored successfully.")
            )
        } catch {
            self.presentErrorAlert(
                title: "Backup Import Failed",
                message: error.localizedDescription
            )
        }
    }

    private func syncLocalSettingsAfterBackupRestore() {
        self.shareDetailedAnalytics = AnalyticsConfig.fromBundle().isConfigured && SettingsStore.shared.shareDetailedAnalytics
        self.pendingDetailedAnalyticsValue = nil
        self.showDetailedAnalyticsConfirmation = false
        self.refreshAudioHistoryUsage()
    }

    private func refreshAudioHistoryUsage() {
        self.audioHistoryUsageBytes = DictationAudioHistoryStore.shared.audioUsageBytes()
        self.audioHistoryBudgetText = Self.audioBudgetText(for: SettingsStore.shared.audioHistoryBudgetGB)
    }

    private func applyAudioHistoryBudget() {
        let normalized = self.audioHistoryBudgetText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard let value = Double(normalized), value > 0 else {
            self.presentErrorAlert(title: "Invalid Budget", message: AppLocalization.text("Enter a positive number of GB."))
            self.refreshAudioHistoryUsage()
            return
        }

        let newBudget = max(0.1, value)
        let newBudgetBytes = DictationAudioHistoryStore.bytes(forGigabytes: newBudget)
        if self.audioHistoryUsageBytes > newBudgetBytes {
            let confirm = NSAlert()
            confirm.messageText = AppLocalization.text("Prune saved audio?")
            confirm.informativeText = AppLocalization.format("This budget is below current audio usage. %@ will delete the oldest saved audio first and keep transcript history.", AppBrand.appName)
            confirm.alertStyle = .warning
            confirm.addButton(withTitle: AppLocalization.text("Apply and Prune"))
            confirm.addButton(withTitle: AppLocalization.text("Cancel"))
            guard confirm.runModal() == .alertFirstButtonReturn else {
                self.refreshAudioHistoryUsage()
                return
            }
        }

        SettingsStore.shared.audioHistoryBudgetGB = newBudget
        let profile = PrivateProfileStorage.current
        let history = TranscriptionHistoryStore.shared
        Task { @MainActor in
            guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }
            let pruned = await history.pruneAudioToBudget()
            guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }
            self.refreshAudioHistoryUsage()
            if pruned > 0 {
                self.presentInfoAlert(title: "Audio Pruned", message: AppLocalization.format("Deleted oldest saved audio from %lld history entries.", Int64(pruned)))
            }
        }
    }

    private func deleteSavedAudio() {
        let confirm = NSAlert()
        confirm.messageText = AppLocalization.text("Delete saved audio?")
        confirm.informativeText = AppLocalization.text("This removes saved dictation audio only. Transcript history stays intact.")
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: AppLocalization.text("Delete Audio"))
        confirm.addButton(withTitle: AppLocalization.text("Cancel"))
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        let removed = TranscriptionHistoryStore.shared.deleteAllSavedAudio()
        self.refreshAudioHistoryUsage()
        self.presentInfoAlert(title: "Audio Deleted", message: AppLocalization.format("Removed audio from %lld history entries.", Int64(removed)))
    }

    private func exportAudioZip() {
        do {
            guard TranscriptionHistoryStore.shared.entries.contains(where: {
                DictationAudioHistoryStore.shared.audioFileExists(for: $0)
            }) else {
                throw DictationAudioHistoryError.noAudioEntries
            }

            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.allowedContentTypes = [.zip]
            panel.nameFieldStringValue = DictationAudioHistoryStore.shared.suggestedAudioExportFilename()

            guard panel.runModal() == .OK, let url = panel.url else { return }
            try DictationAudioHistoryStore.shared.exportAudioArchive(
                entries: TranscriptionHistoryStore.shared.entries,
                to: url
            )
            self.presentInfoAlert(title: "Audio Export Saved", message: AppLocalization.format("Saved your dictation audio export to:\n%@", url.path))
        } catch {
            self.presentErrorAlert(title: "Audio Export Failed", message: error.localizedDescription)
        }
    }

    private func presentInfoAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = AppLocalization.text(title)
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: AppLocalization.text("OK"))
        alert.runModal()
    }

    private func presentErrorAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = AppLocalization.text(title)
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.addButton(withTitle: AppLocalization.text("OK"))
        alert.runModal()
    }

    private func applyAnalyticsConsentChange(_ enabled: Bool) {
        SettingsStore.shared.shareDetailedAnalytics = enabled
        self.shareDetailedAnalytics = SettingsStore.shared.shareDetailedAnalytics
    }

    // MARK: - Helper Views

    private var livePreviewNote: String? {
        OverlayPreviewSettingNote.livePreview(position: self.settings.overlayPosition, size: self.settings.overlaySize)
    }

    private var previewLengthNote: String? {
        OverlayPreviewSettingNote.previewLength(
            position: self.settings.overlayPosition,
            size: self.settings.overlaySize,
            livePreviewEnabled: self.enableStreamingPreview
        )
    }

    private func backupUtilityRow() -> some View {
        FluidSettingsRow(
            title: "Settings, Profiles, History & Stats",
            description: "Export them to a file, or import a backup. API keys are left out."
        ) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Button("Export", action: self.exportBackup)
                    .fluidAction()
                Button("Import", action: self.importBackup)
                    .fluidAction()
            }
            .fixedSize()
        }
    }

    /// Saved audio use against its budget, with the budget field beside it.
    private var audioStorageRow: some View {
        HStack(alignment: .center, spacing: self.theme.metrics.spacing.md + 2) {
            VStack(alignment: .leading, spacing: 5) {
                LegacyHistoryRecoveryControls()
                Text("Audio Storage")
                    .fluidText(.rowTitle)
                    .foregroundStyle(self.theme.look.text)
                Text(
                    "Audio history: \(DictationAudioHistoryStore.formattedGigabytes(self.audioHistoryUsageBytes)) of \(Self.audioBudgetText(for: SettingsStore.shared.audioHistoryBudgetGB)) GB"
                )
                .fluidText(.body)
                .foregroundStyle(self.theme.look.secondaryText)
                ProgressView(value: self.audioHistoryUsageFraction())
                    .progressViewStyle(.linear)
                    .tint(self.theme.look.switchOn)
                    .frame(maxWidth: 220)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: self.theme.metrics.spacing.sm) {
                Text("Budget")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                TextField("4", text: self.$audioHistoryBudgetText)
                    .textFieldStyle(.plain)
                    .fluidText(.body)
                    .multilineTextAlignment(.trailing)
                    .padding(.horizontal, 8)
                    .frame(width: 58, height: 28)
                    .fluidDropdownSurface(cornerRadius: 8)
                    .accessibilityLabel("Audio budget in gigabytes")
                Text("GB")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                Button("Apply") { self.applyAudioHistoryBudget() }
                    .fluidAction()
            }
            .fixedSize()
        }
        .padding(.horizontal, FluidSettingsLayout.rowInset)
        .padding(.vertical, FluidSettingsLayout.rowVerticalPadding)
    }

    private var audioExportRow: some View {
        FluidSettingsRow(title: "Export Audio", description: "ZIP with manifest.jsonl and WAV audio.") {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Button("Export ZIP") { self.exportAudioZip() }
                    .fluidAction()
                Button("Delete Audio", role: .destructive) { self.deleteSavedAudio() }
                    .fluidAction()
                    .disabled(self.audioHistoryUsageBytes <= 0)
            }
            .fixedSize()
        }
    }

    private static func audioBudgetText(for value: Double) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", value)
            : String(format: "%.1f", value)
    }

    private func audioHistoryUsageFraction() -> Double {
        let budget = SettingsStore.shared.audioHistoryBudgetBytes
        guard budget > 0 else { return 0 }
        return min(1, Double(self.audioHistoryUsageBytes) / Double(budget))
    }

    /// Append owned interface copy without translating or rewriting a CoreAudio device name.
    private static func outputDeviceDisplayName(_ name: String, isSystemDefault: Bool) -> String {
        isSystemDefault ? AppLocalization.format("%@ (System Default)", name) : name
    }

    private var dictationRouting: DictationRouting {
        let profiles = self.settings.promptProfiles(for: .dictate)
        func rank(_ style: SettingsStore.DictationPromptSelection) -> Int {
            switch style {
            case .off: 0
            case .privateAI: 1
            case .default: 2
            case let .profile(id): 3 + (profiles.firstIndex(where: { $0.id == id }) ?? profiles.count)
            }
        }
        let styleKeys = self.settings.dictationPromptShortcutAssignments()
            .filter { $0.selection != .privateAI || PrivateFeatures.privateAIProvider }
            .sorted { rank($0.selection) < rank($1.selection) }
            .map { (style: $0.selection, key: $0.shortcut) }
        return DictationRouting(
            mainKeys: self.primaryDictationShortcuts,
            mainStyle: self.settings.dictationPromptSelection(for: .primary),
            styleKeys: styleKeys,
            keyCanMoveToStyle: { !$0.isMouseShortcut && !$0.requiresModifierForRecording }
        )
    }

    // MARK: - Shortcuts page

    private static var shortcutsGroupInset: CGFloat {
        FluidSettingsLayout.rowInset
    }

    private static let dictationStyleColumnWidth: CGFloat = 184
    private static let dictationAutoSendColumnWidth: CGFloat = 64

    private var shortcutsPage: some View {
        VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
            if let hotkeyManager { ShortcutListenerStatusRow(manager: hotkeyManager) }
            self.shortcutsSection(
                title: "Dictation",
                hint: "Hold or tap a key to dictate",
                footnote: "Auto-send presses your send key after your text is inserted."
            ) {
                self.dictationShortcutRows
            }
            .settingsSearchTarget(.primaryDictationShortcuts)
            DocumentationButton(topic: .dictation)
                .buttonStyle(.link)

            self.shortcutsSection(title: "While You Dictate") {
                self.whileDictatingRows
            }

            self.shortcutsSection(title: "Actions") {
                self.actionShortcutRows
            }
        }
        .padding(.top, 4)
        .settingsSearchTarget(.globalHotkey)
        .shownInSettingsSection(.shortcuts, selectedSection: self.selectedSection)
    }

    private func shortcutsSection<Content: View>(
        title: String,
        hint: String? = nil,
        footnote: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        // Shortcuts draws its own lines, so a row can span the table or carry its warning.
        let rows = content()
        return FluidSettingsGroup(title: title, hint: hint, footnote: footnote, separated: false) { rows }
    }

    /// Hairline between rows, inset from the leading edge like system settings lists.
    private var shortcutsRowDivider: some View {
        FluidHairline().padding(.leading, Self.shortcutsGroupInset)
    }

    @ViewBuilder
    private var dictationShortcutRows: some View {
        let routing = self.dictationRouting
        let packages = routing.packages
        let addTarget = ShortcutRecordingTarget.primaryDictation(.add)
        if !packages.isEmpty {
            HStack(spacing: 14) {
                Text("Key").frame(width: ShortcutKeyField.width, alignment: .center)
                Text("Cleanup").frame(width: Self.dictationStyleColumnWidth, alignment: .leading)
                Text("Auto-send").frame(width: Self.dictationAutoSendColumnWidth, alignment: .center)
                Spacer(minLength: 0)
            }
            .fluidText(.label)
            .foregroundStyle(self.theme.look.tertiaryText)
            .lineLimit(1)
            .padding(.horizontal, Self.shortcutsGroupInset)
            .padding(.top, 10)
            .padding(.bottom, 2)
            .accessibilityHidden(true)
        }
        ForEach(Array(packages.enumerated()), id: \.offset) { index, package in
            if index > 0 { self.shortcutsRowDivider }
            self.dictationPackageRow(package, routing: routing)
        }
        if !packages.isEmpty { self.shortcutsRowDivider }
        if self.isRecording(addTarget) {
            VStack(alignment: .leading, spacing: 6) {
                ShortcutKeyField(
                    shortcut: nil,
                    title: "New dictation",
                    isRecording: true,
                    isLocked: false,
                    onToggleRecording: { self.toggleRecording(addTarget) }
                )
                self.shortcutRecordingWarning(isRecording: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Self.shortcutsGroupInset)
            .padding(.vertical, 9)
        } else {
            Button {
                self.toggleRecording(addTarget)
            } label: {
                Label("Add shortcut", systemImage: "plus")
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.text)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .padding(.horizontal, Self.shortcutsGroupInset)
            }
            .fluidSelectableRow(isSelected: false)
            .disabled(self.isRecordingAnyShortcut)
        }
    }

    private func dictationPackageRow(_ package: DictationRouting.Package, routing: DictationRouting) -> some View {
        let target = self.recordingTarget(for: package)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                if let target {
                    ShortcutKeyField(
                        shortcut: package.key,
                        title: "Dictation",
                        isRecording: self.isRecording(target),
                        isLocked: self.isRecordingAnyShortcut,
                        onToggleRecording: { self.toggleRecording(target) }
                    )
                }
                self.dictationStylePicker(for: package, routing: routing)
                self.autoSendToggle(for: package.key)
                    .labelsHidden()
                    .frame(width: Self.dictationAutoSendColumnWidth, alignment: .center)
                Spacer(minLength: 0)
                let isLastShortcut = routing.packages.count <= 1
                Button {
                    self.removeDictationPackage(package)
                } label: {
                    Image(systemName: "xmark")
                        .font(.fluidSystem(size: 12, weight: .semibold))
                }
                .fluidGlassAction(circular: true, quiet: true)
                .disabled(self.isRecordingAnyShortcut || isLastShortcut)
                .accessibilityLabel("Remove \(package.key.displayString) shortcut")
                .help(isLastShortcut ? "You need at least one dictation shortcut" : "Remove shortcut")
            }
            self.shortcutRecordingWarning(isRecording: target.map(self.isRecording) ?? false)
        }
        .padding(.horizontal, Self.shortcutsGroupInset)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var actionShortcutRows: some View {
        self.actionShortcutRow(
            title: "Edit Mode",
            description: "Speak to edit selected text or write new text",
            shortcut: self.rewriteShortcutEnabled ? self.rewriteShortcut : nil,
            target: .edit,
            onClear: { self.rewriteShortcutEnabled = false }
        )
        .settingsSearchTarget(.editModeShortcut)
        self.shortcutsRowDivider
        self.actionShortcutRow(
            title: "Command Mode",
            description: "Execute voice commands",
            shortcut: self.commandModeShortcutEnabled ? self.commandModeShortcut : nil,
            target: .command,
            onClear: {
                self.commandModeShortcut = nil
                self.commandModeShortcutEnabled = false
            }
        )
        .settingsSearchTarget(.commandModeShortcut)
        self.shortcutsRowDivider
        self.actionShortcutRow(
            title: "Cancel Recording",
            description: "Stop without pasting",
            shortcut: self.cancelRecordingShortcut,
            target: .cancel,
            onClear: { self.cancelRecordingShortcut = nil }
        )
        .settingsSearchTarget(.cancelRecordingShortcut)
        self.shortcutsRowDivider
        self.actionShortcutRow(
            title: "Paste Last Transcription",
            description: "Insert your last dictation again",
            shortcut: self.pasteLastTranscriptionShortcutEnabled ? self.pasteLastTranscriptionShortcut : nil,
            target: .pasteLast,
            onClear: {
                self.pasteLastTranscriptionShortcut = nil
                self.pasteLastTranscriptionShortcutEnabled = false
            }
        )
        .settingsSearchTarget(.pasteLastTranscriptionShortcut)
        self.shortcutsRowDivider
        self.actionShortcutRow(
            title: "Start / Stop Meeting",
            description: self.settings.fluidMeetEnabled
                ? "Pick sources, record, or stop a meeting"
                : "Turn on FluidMeet to use this shortcut",
            shortcut: self.settings.meetingRecordingHotkeyShortcut,
            target: .meeting,
            onClear: { self.settings.meetingRecordingHotkeyShortcut = nil }
        )
        .disabled(!self.settings.fluidMeetEnabled)
        .settingsSearchTarget(.meetingRecordingShortcut)
    }

    private func actionShortcutRow(
        title: String,
        description: String,
        shortcut: HotkeyShortcut?,
        target: ShortcutRecordingTarget,
        onClear: @escaping () -> Void
    ) -> some View {
        let isRecording = self.isRecording(target)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    BrandCopyText(title)
                        .fluidText(.rowTitle)
                        .foregroundStyle(self.theme.look.text)
                    BrandCopyText(description)
                        .fluidText(.body)
                        .foregroundStyle(self.theme.look.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ShortcutKeyField(
                    shortcut: shortcut,
                    title: title,
                    isRecording: isRecording,
                    isLocked: self.isRecordingAnyShortcut,
                    onToggleRecording: { self.toggleRecording(target) },
                    onClear: {
                        if isRecording { self.toggleRecording(target) }
                        onClear()
                    }
                )
            }
            self.shortcutRecordingWarning(isRecording: isRecording)
        }
        .padding(.horizontal, Self.shortcutsGroupInset)
        .padding(.vertical, FluidSettingsLayout.rowVerticalPadding)
    }

    /// Starts recording a shortcut for `target`, or stops if it is already recording.
    private func toggleRecording(_ target: ShortcutRecordingTarget) {
        self.shortcutRecordingMessage = nil
        self.activeShortcutRecordingTarget = self.isRecording(target) ? nil : target
    }

    @ViewBuilder
    private func shortcutRecordingWarning(isRecording: Bool) -> some View {
        if isRecording, let message = self.shortcutRecordingMessage, !message.isEmpty {
            Label(message, systemImage: "exclamationmark.triangle")
                .fluidText(.label)
                .foregroundStyle(self.theme.look.text)
        }
    }

    private func recordingTarget(for package: DictationRouting.Package) -> ShortcutRecordingTarget? {
        switch package.source {
        case let .main(index): .primaryDictation(.replace(index))
        case .style: self.settings.dictationPromptConfigurationKey(for: package.style).map { .dictationPrompt($0) }
        }
    }

    private func setDictationStyleShortcut(_ key: HotkeyShortcut?, for style: SettingsStore.DictationPromptSelection) {
        var configuration = self.settings.dictationPromptConfiguration(for: style)
        configuration.shortcut = key
        self.settings.setDictationPromptConfiguration(configuration, for: style)
    }

    private func setDictationStyle(_ style: SettingsStore.DictationPromptSelection, for package: DictationRouting.Package) {
        if style == .privateAI, !PrivateAIProviderPromptFormat.isAvailable(settings: self.settings) { return }
        let before = self.dictationRouting
        var after = before
        guard after.move(package, to: style) else { return }
        let keepsAutoSend = self.settings.autoSendEnabled(for: package.key)
        func owns(_ routing: DictationRouting, _ entry: (style: SettingsStore.DictationPromptSelection, key: HotkeyShortcut)) -> Bool {
            routing.styleKeys.contains { $0.style == entry.style && $0.key == entry.key }
        }
        // Save the key in its new place before clearing the old one, so auto-send is never pruned.
        for entry in after.styleKeys where !owns(before, entry) {
            self.setDictationStyleShortcut(entry.key, for: entry.style)
        }
        if after.mainKeys != before.mainKeys {
            self.settings.primaryDictationShortcuts = after.mainKeys
            self.primaryDictationShortcuts = after.mainKeys
        }
        for entry in before.styleKeys where !owns(after, entry) {
            self.setDictationStyleShortcut(nil, for: entry.style)
        }
        if after.mainStyle != before.mainStyle {
            self.settings.setDictationPromptSelection(after.mainStyle, for: .primary)
        }
        if keepsAutoSend { self.settings.setAutoSendEnabled(true, for: package.key) }
        NotificationCenter.default.post(name: .dictationPromptShortcutsChanged, object: nil)
    }

    private func removeDictationPackage(_ package: DictationRouting.Package) {
        // Dictation must always have a key, so the last shortcut stays.
        guard self.dictationRouting.packages.count > 1 else { return }
        switch package.source {
        case let .main(index):
            guard self.primaryDictationShortcuts.indices.contains(index), self.primaryDictationShortcuts[index] == package.key else { return }
            self.primaryDictationShortcuts.remove(at: index)
        case .style:
            self.setDictationStyleShortcut(nil, for: package.style)
            NotificationCenter.default.post(name: .dictationPromptShortcutsChanged, object: nil)
        }
    }

    private func autoSendToggle(for shortcut: HotkeyShortcut) -> some View {
        Toggle("Auto-send", isOn: Binding(
            get: { self.settings.autoSendEnabled(for: shortcut) },
            set: { self.settings.setAutoSendEnabled($0, for: shortcut) }
        ))
        .fluidSettingsSwitch()
        .fixedSize()
        .disabled(self.isRecordingAnyShortcut)
        .accessibilityLabel("Auto-send for \(shortcut.displayString)")
        .help("Insert dictation, then press your send key after 1 second. Press Escape to cancel sending.")
    }
}

private extension SettingsView {
    var overlayClosingAnimationSetting: some View {
        self.switchRow(
            title: "Animate overlay closing",
            description: "Off closes immediately. Turn on to try the closing transition.",
            isOn: self.$settings.overlayClosingAnimationEnabled
        )
    }

    var overlayMaterialSettings: some View {
        OverlayAppearanceEditor()
    }

    var isRecordingAnyShortcut: Bool {
        self.activeShortcutRecordingTarget != nil
    }

    var selectedSectionSearchResults: [SettingsSearchResult] {
        self.searchResults.filter { $0.section == self.selectedSection }
    }

    var settingsSearchPresentation: SettingsSearchPresentation? {
        guard let primaryTarget = self.selectedSectionSearchResults.first?.target else { return nil }
        return SettingsSearchPresentation(
            matchedTargets: Set(self.selectedSectionSearchResults.map(\.target)),
            primaryTarget: primaryTarget,
            scrollCoordinator: self.searchScrollCoordinator
        )
    }

    /// One row per microphone in priority order, or one line saying there are none.
    @ViewBuilder
    var microphonePriorityRows: some View {
        if self.settings.microphonePriority.isEmpty {
            FluidSettingsRow(
                title: self.inputDevices.isEmpty ? "No microphones available" : "No microphones in priority"
            )
        } else {
            ForEach(Array(self.settings.microphonePriority.enumerated()), id: \.element.uid) { index, entry in
                self.microphonePriorityRow(entry, rank: index + 1)
            }
        }
    }

    func microphonePriorityRow(
        _ entry: SettingsStore.MicrophonePriorityEntry,
        rank: Int
    ) -> some View {
        let connectedDevice = self.inputDevices.first { $0.uid == entry.uid }
        let isAvailable = connectedDevice.map {
            self.appServices.microphonePreferenceCoordinator.isInputDeviceAvailable($0)
        } ?? false
        let isActive = entry.uid == self.microphonePreferenceCoordinator.confirmedActiveInputUID && isAvailable
        let isHovered = self.hoveredMicrophoneUID == entry.uid

        return HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .font(.fluidSystem(size: 11, weight: .semibold))
                .foregroundStyle(self.theme.look.tertiaryText.opacity(self.isMicrophonePriorityEditingDisabled ? 0.5 : 1))
                .frame(width: 18, height: 30)
                .contentShape(Rectangle())
                .onDrag {
                    self.draggedMicrophoneUID = entry.uid
                    return NSItemProvider(object: entry.uid as NSString)
                } preview: {
                    Image(systemName: "line.3.horizontal")
                        .font(.fluidSystem(size: 11, weight: .semibold))
                        .foregroundStyle(self.theme.look.text)
                        .frame(width: 30, height: 30)
                        .fluidLit(self.theme.look.card, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .allowsHitTesting(self.isMicrophonePriorityEditingDisabled == false)
                .accessibilityHidden(true)

            Text("\(rank).")
                .fluidText(.label)
                .foregroundStyle(self.theme.look.tertiaryText)
                .fluidMonospacedDigit()
                .frame(width: 22, alignment: .trailing)

            Text(entry.name)
                .fluidText(.rowTitle)
                .foregroundStyle(isAvailable ? self.theme.look.text : self.theme.look.secondaryText)
                .lineLimit(1)

            Spacer(minLength: 8)

            if isHovered {
                Button(role: .destructive) {
                    self.removeMicrophonePriorityEntry(entry)
                } label: {
                    Image(systemName: "trash")
                        .font(.fluidSystem(size: 11, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(FluidHoverIconButtonStyle())
                .disabled(self.isMicrophonePriorityEditingDisabled)
                .help("Remove \(entry.name) from microphone priority")
                .accessibilityLabel("Remove \(entry.name)")
                .transition(.opacity)
            } else if isActive {
                // Which microphone FluidVoice is using right now, in words rather than a colored dot.
                FluidStatusLabel(text: "In use")
            } else if isAvailable == false {
                Text("Unavailable")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
            }
        }
        .padding(.horizontal, FluidSettingsLayout.rowInset)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .opacity(isAvailable ? 1 : 0.62)
        .onHover { isHovering in
            let animation: Animation? = self.accessibilityReduceMotion ? nil : .easeOut(duration: 0.12)
            withAnimation(animation) {
                if isHovering {
                    self.hoveredMicrophoneUID = entry.uid
                } else if self.hoveredMicrophoneUID == entry.uid {
                    self.hoveredMicrophoneUID = nil
                }
            }
        }
        .onDrop(
            of: [UTType.plainText.identifier],
            delegate: MicrophonePriorityDropDelegate(
                targetUID: entry.uid,
                settings: self.settings,
                draggedUID: self.$draggedMicrophoneUID,
                reorderAnimation: self.accessibilityReduceMotion ? nil : .easeInOut(duration: 0.16),
                onDropCompleted: self.refreshActiveInputSelection
            )
        )
        .contextMenu {
            Button("Move Up") {
                self.settings.moveMicrophonePriority(uid: entry.uid, by: -1)
                self.refreshActiveInputSelection()
            }
            .disabled(self.isMicrophonePriorityEditingDisabled || rank == 1)

            Button("Move Down") {
                self.settings.moveMicrophonePriority(uid: entry.uid, by: 1)
                self.refreshActiveInputSelection()
            }
            .disabled(self.isMicrophonePriorityEditingDisabled || rank == self.settings.microphonePriority.count)

            Divider()

            Button("Remove from Priority", role: .destructive) {
                self.removeMicrophonePriorityEntry(entry)
            }
            .disabled(self.isMicrophonePriorityEditingDisabled)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Priority \(rank), \(entry.name)")
        .accessibilityValue(isActive ? AppLocalization.text("microphone.active", defaultValue: "Active") : AppLocalization.text(isAvailable ? "Available" : "Unavailable"))
        .accessibilityAction(named: "Move up") {
            guard self.isMicrophonePriorityEditingDisabled == false, rank > 1 else { return }
            self.settings.moveMicrophonePriority(uid: entry.uid, by: -1)
            self.refreshActiveInputSelection()
        }
        .accessibilityAction(named: "Move down") {
            guard self.isMicrophonePriorityEditingDisabled == false,
                  rank < self.settings.microphonePriority.count
            else { return }
            self.settings.moveMicrophonePriority(uid: entry.uid, by: 1)
            self.refreshActiveInputSelection()
        }
        .accessibilityAction(named: "Remove from priority") {
            guard self.isMicrophonePriorityEditingDisabled == false else { return }
            self.removeMicrophonePriorityEntry(entry)
        }
    }

    var isMicrophonePriorityEditingDisabled: Bool {
        self.asr.isRunning || self.asr.isStarting
    }

    func refreshActiveInputSelection() {
        // Reuse the existing off-main hardware refresh so the green active
        // indicator and next capture resolve from live Core Audio.
        self.refreshDevices()
    }

    func removeMicrophonePriorityEntry(_ entry: SettingsStore.MicrophonePriorityEntry) {
        self.hoveredMicrophoneUID = nil
        self.settings.removeMicrophoneFromPriority(
            uid: entry.uid,
            isConnected: self.inputDevices.contains { $0.uid == entry.uid }
        )
        self.refreshActiveInputSelection()
    }

    var selectedInputDevice: AudioDevice.Device? {
        guard let confirmedUID = self.microphonePreferenceCoordinator.confirmedActiveInputUID else {
            return nil
        }
        return self.inputDevices.first { $0.uid == confirmedUID }
    }
}

private extension SettingsView {
    func prepareSelectedSection() async {
        do {
            try await Task.sleep(nanoseconds: self.accessibilityReduceMotion ? 120_000_000 : 240_000_000)
        } catch {
            return
        }

        guard !Task.isCancelled else { return }
        switch self.selectedSection {
        case .general:
            self.refreshRollbackState()
            await self.settings.refreshLaunchAtStartupStatusInBackground()
            await self.loadRollbackVersions()
        case .audio:
            await self.prepareAudioSettings()
        case .dictation:
            await self.refreshAudioHistoryUsageInBackground()
        case .fluidMeet, .dictationFormatting, .shortcuts, .notifications, .overlay, .dataAndDiagnostics, .experimental:
            break
        }
    }

    func prepareAudioSettings() async {
        // Keep Core Audio initialization out of the navigation transaction.
        await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
        await AudioStartupGate.shared.waitUntilOpen()
        guard !Task.isCancelled else { return }

        self.refreshDevices()

        if !self.inputDevices.isEmpty {
            let defaultInput = AudioDevice.getDefaultInputDevice()
            self.cachedDefaultInputUID = defaultInput?.uid ?? ""
            if let selectedInput = self.appServices.microphonePreferenceCoordinator
                .reconcileMicrophoneSelection(
                    availableInputs: self.inputDevices,
                    defaultInputUID: self.cachedDefaultInputUID
                )
            {
                self.selectedInputUID = selectedInput.uid
            }
        }

        if !self.outputDevices.isEmpty {
            let outputValid = self.outputDevices.contains { $0.uid == self.selectedOutputUID }
            if !outputValid || self.selectedOutputUID.isEmpty {
                if let prefUID = SettingsStore.shared.preferredOutputDeviceUID,
                   self.outputDevices.contains(where: { $0.uid == prefUID })
                {
                    self.selectedOutputUID = prefUID
                } else if let defaultUID = AudioDevice.getDefaultOutputDevice()?.uid,
                          self.outputDevices.contains(where: { $0.uid == defaultUID })
                {
                    self.selectedOutputUID = defaultUID
                } else {
                    self.selectedOutputUID = self.outputDevices.first?.uid ?? ""
                }
            }
        }

        // Cache hardware names outside body evaluation to avoid the Core Audio/AttributeGraph race.
        let defaultInput = AudioDevice.getDefaultInputDevice()
        self.cachedDefaultInputUID = defaultInput?.uid ?? ""
        self.cachedDefaultOutputName = AudioDevice.getDefaultOutputDevice()?.name ?? ""
    }

    func refreshAudioHistoryUsageInBackground() async {
        let usageBytes = await Task.detached(priority: .utility) {
            DictationAudioHistoryStore.shared.audioUsageBytes()
        }.value
        guard !Task.isCancelled else { return }

        self.audioHistoryUsageBytes = usageBytes
        self.audioHistoryBudgetText = Self.audioBudgetText(for: SettingsStore.shared.audioHistoryBudgetGB)
    }
}

private struct MicrophonePriorityDropDelegate: DropDelegate {
    let targetUID: String
    let settings: SettingsStore
    @Binding var draggedUID: String?
    let reorderAnimation: Animation?
    let onDropCompleted: () -> Void

    func validateDrop(info _: DropInfo) -> Bool {
        self.draggedUID != nil
    }

    func dropEntered(info _: DropInfo) {
        guard let draggedUID = self.draggedUID,
              draggedUID != self.targetUID
        else { return }

        let entries = self.settings.microphonePriority
        guard let sourceIndex = entries.firstIndex(where: { $0.uid == draggedUID }),
              let targetIndex = entries.firstIndex(where: { $0.uid == self.targetUID })
        else { return }

        withAnimation(self.reorderAnimation) {
            self.settings.reorderMicrophonePriority(
                fromOffsets: IndexSet(integer: sourceIndex),
                toOffset: targetIndex > sourceIndex ? targetIndex + 1 : targetIndex
            )
        }
    }

    func dropUpdated(info _: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info _: DropInfo) -> Bool {
        self.draggedUID = nil
        self.onDropCompleted()
        return true
    }
}

private extension View {
    @ViewBuilder
    func shownInSettingsSection(_ section: SettingsSection, selectedSection: SettingsSection) -> some View {
        if section == selectedSection {
            self
        }
    }
}

// MARK: - Filler Words Editor

struct FillerWordsEditor: View {
    @State private var fillerWords: [String] = SettingsStore.shared.fillerWords
    @State private var newWord: String = ""
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Filler words to remove")
                .fluidText(.label)
                .foregroundStyle(self.theme.look.tertiaryText)

            FlowLayout(spacing: 6) {
                ForEach(self.fillerWords, id: \.self) { word in
                    HStack(spacing: 2) {
                        Text(word)
                            .fluidText(.body)
                            .foregroundStyle(self.theme.look.text)
                        Button {
                            self.removeWord(word)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.fluidSystem(size: 9, weight: .semibold))
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(FluidHoverIconButtonStyle())
                        .accessibilityLabel("Remove \(word)")
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 4)
                    .padding(.vertical, 3)
                    .background(self.theme.look.quietFill, in: Capsule())
                }
            }

            HStack(spacing: 8) {
                TextField("Add word", text: self.$newWord)
                    .textFieldStyle(.plain)
                    .fluidText(.body)
                    .padding(.horizontal, 10)
                    .frame(width: 140, height: 28)
                    .fluidDropdownSurface(cornerRadius: 8)
                    .onSubmit { self.addWord() }

                Button("Add") { self.addWord() }
                    .fluidAction()
                    .disabled(self.newWord.trimmingCharacters(in: .whitespaces).isEmpty)

                Button("Reset") {
                    self.fillerWords = SettingsStore.defaultFillerWords
                    SettingsStore.shared.fillerWords = self.fillerWords
                }
                .fluidAction()
            }
        }
    }

    private func addWord() {
        let word = self.newWord.trimmingCharacters(in: .whitespaces).lowercased()
        guard !word.isEmpty, !self.fillerWords.contains(word) else { return }
        self.fillerWords.append(word)
        SettingsStore.shared.fillerWords = self.fillerWords
        self.newWord = ""
    }

    private func removeWord(_ word: String) {
        self.fillerWords.removeAll { $0 == word }
        SettingsStore.shared.fillerWords = self.fillerWords
    }
}


// MARK: - Shortcuts: While You Dictate

private extension SettingsView {
    /// Extra room before Spoken Send's own rows, so they read as part of it.
    static let shortcutsSubRowIndent: CGFloat = 18

    var whileDictatingRows: some View {
        VStack(spacing: 0) {
            self.shortcutsSettingRow(
                title: "Press Style",
                description: self.hotkeyMode.description
            ) {
                FluidDropdownPicker("Press style", selectedTitle: AppLocalization.text(self.hotkeyMode.displayName), selection: self.$hotkeyMode) {
                    ForEach(HotkeyActivationMode.allCases) { mode in
                        Text(AppLocalization.text(mode.displayName)).tag(mode)
                    }
                }
                .fluidDropdownStyle(fillsWidth: true)
                .frame(width: ShortcutKeyField.width)
            }
            .onChange(of: self.hotkeyMode) { _, newValue in
                SettingsStore.shared.hotkeyMode = newValue
                self.hotkeyManager?.setHotkeyMode(newValue)
            }
            .settingsSearchTarget(.activationMode)

            self.shortcutsRowDivider

            self.shortcutsSettingRow(
                title: "Hold Space to Mute",
                description: "Hold Space to mute, release to resume. A quick tap types a space. Other Space shortcuts take priority."
            ) {
                self.shortcutsSwitch(isOn: self.$settings.holdSpaceToMute, label: "Hold Space to Mute")
            }
            .settingsSearchTarget(.holdSpaceToMute)

            self.shortcutsRowDivider

            // One stack, so a search for Spoken Send highlights these rows as a single block.
            VStack(spacing: 0) {
                self.shortcutsSettingRow(
                    title: "Send Key",
                    description: "The key Auto-send and Spoken Send press. Pick what the app expects."
                ) {
                    FluidDropdownPicker("Send key", selectedTitle: AppLocalization.text(self.settings.spokenSendKey.displayName), selection: Binding(
                        get: { self.settings.spokenSendKey },
                        set: { self.settings.spokenSendKey = $0 }
                    )) {
                        ForEach(SettingsStore.SpokenSendKey.allCases) { key in
                            Text(AppLocalization.text(key.displayName)).tag(key)
                        }
                    }
                    .fluidDropdownStyle(fillsWidth: true)
                    .frame(width: ShortcutKeyField.width)
                }

                self.shortcutsRowDivider

                self.shortcutsSettingRow(
                    title: "Spoken Send",
                    description: "Say the phrase and pause. It stops and sends by itself."
                ) {
                    self.shortcutsSwitch(
                        isOn: Binding(
                            get: { self.settings.spokenSendEnabled },
                            set: { self.settings.spokenSendEnabled = $0 }
                        ),
                        label: "Spoken Send"
                    )
                }

                if self.settings.spokenSendEnabled {
                    self.shortcutsRowDivider
                        .padding(.leading, Self.shortcutsSubRowIndent)

                    self.shortcutsSettingRow(
                        title: "Send Phrase",
                        description: AppLocalization.format("Say “literal %@” to type it instead.", self.settings.spokenSendPhrase),
                        indent: Self.shortcutsSubRowIndent
                    ) {
                        TextField(
                            "send it",
                            text: Binding(
                                get: { self.settings.spokenSendPhrase },
                                set: { self.settings.spokenSendPhrase = $0 }
                            )
                        )
                        .textFieldStyle(.plain)
                        .fluidText(.body)
                        .padding(.horizontal, 10)
                        .frame(width: ShortcutKeyField.width, height: ShortcutKeyField.height)
                        .fluidDropdownSurface(cornerRadius: 10)
                        .accessibilityLabel("Spoken Send phrase")
                    }

                    self.shortcutsRowDivider
                        .padding(.leading, Self.shortcutsSubRowIndent)

                    self.shortcutsSettingRow(
                        title: "Wait Before Sending",
                        description: "How long to stay quiet after the phrase. Talk again to cancel.",
                        indent: Self.shortcutsSubRowIndent
                    ) {
                        FluidDropdownPicker("Wait before sending", selectedTitle: AppLocalization.text(self.settings.spokenSendWait.displayName), selection: Binding(
                            get: { self.settings.spokenSendWait },
                            set: { self.settings.spokenSendWait = $0 }
                        )) {
                            ForEach(SettingsStore.SpokenSendWait.allCases) { wait in
                                Text(AppLocalization.text(wait.displayName)).tag(wait)
                            }
                        }
                        .fluidDropdownStyle(fillsWidth: true)
                        .frame(width: ShortcutKeyField.width)
                    }
                }
            }
            .settingsSearchTarget(.spokenSend)
        }
    }

    /// A titled row in a Shortcuts group, with its control in the same trailing column as the shortcut keys.
    func shortcutsSettingRow<Control: View>(
        title: String,
        description: String,
        indent: CGFloat = 0,
        @ViewBuilder control: () -> Control
    ) -> some View {
        let control = control()
        return FluidSettingsRow(title: title, description: description, indent: indent) { control }
    }

    /// Same size as the Auto-send switches in the Dictation group above.
    func shortcutsSwitch(isOn: Binding<Bool>, label: String) -> some View {
        Toggle(AppLocalization.text(label), isOn: isOn).fluidSettingsSwitch()
    }
}

/// Learning from corrections, and its two follow-up settings while it is on. Returns separate rows
/// so the group draws a line between each.
private struct DictionarySuggestionsSettingsRow: View {
    @ObservedObject private var settings = SettingsStore.shared

    /// Follow-up rows sit a little in, so they read as part of the switch above them.
    private static let subRowIndent: CGFloat = 18

    var body: some View {
        FluidSettingsRow(
            title: "Learn from my corrections",
            description: AppBrand.text("If you retype a word FluidVoice got wrong, it asks to add the right spelling to your dictionary.")
        ) {
            Toggle("Learn from my corrections", isOn: Binding(
                get: { self.settings.automaticDictionaryLearningEnabled },
                set: { enabled in
                    self.settings.automaticDictionaryLearningEnabled = enabled
                    if !enabled {
                        AutomaticDictionaryCorrectionTracker.shared.cancel()
                    }
                }
            ))
            .fluidSettingsSwitch()
        }
        .settingsSearchTarget(.dictionarySuggestions)

        // The threshold only matters while learning is on.
        if self.settings.automaticDictionaryLearningEnabled {
            FluidSettingsRow(
                title: "Ask after",
                description: "Wait until you've fixed the same word this many times. Pick 2 or 3 if it asks too often.",
                indent: Self.subRowIndent
            ) {
                FluidDropdownPicker(
                    "Ask after",
                    selectedTitle: AppLocalization.text(self.settings.automaticDictionarySuggestionFrequency.displayName),
                    selection: self.$settings.automaticDictionarySuggestionFrequency
                ) {
                    ForEach(SettingsStore.AutomaticDictionarySuggestionFrequency.allCases) { frequency in
                        Text(AppLocalization.text(frequency.displayName)).tag(frequency)
                    }
                }
                .fluidDropdownStyle()
                .fixedSize()
            }

            FluidSettingsRow(
                title: "Prompt delay",
                description: "Wait this long after you stop editing. Shorter delays may ask while you're still correcting.",
                indent: Self.subRowIndent
            ) {
                FluidDropdownPicker(
                    "Prompt delay",
                    selectedTitle: AppLocalization.text(self.settings.automaticDictionaryPromptDelay.displayName),
                    selection: self.$settings.automaticDictionaryPromptDelay
                ) {
                    ForEach(SettingsStore.AutomaticDictionaryPromptDelay.allCases) { delay in
                        Text(AppLocalization.text(delay.displayName)).tag(delay)
                    }
                }
                .fluidDropdownStyle()
                .fixedSize()
            }
        }
    }
}

// MARK: - Analytics modal confirmation

struct AnalyticsConfirmationView: View {
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @Environment(\.theme) private var theme

    private var contactInfoText: AttributedString {
        var text = AttributedString(AppLocalization.text("For privacy questions, contact our support team."))
        if let range = text.range(of: AppLocalization.text("support team")) {
            text[range].link = AppBrand.supportURL
            text[range].foregroundColor = self.theme.palette.accentText
        }

        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Stop sharing detailed anonymous analytics?")
                .fluidText(.sheetTitle)

            Text("We never collect audio, transcription text, prompts, or other personal information.")
                .fluidText(.body)
                .foregroundStyle(self.theme.look.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(self.theme.look.sheet)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(self.theme.look.edge.opacity(0.6), lineWidth: 1)
                )

            Text(self.contactInfoText)
                .fluidText(.body)
                .foregroundStyle(self.theme.look.secondaryText)
                .textSelection(.enabled)

            FluidHairline()

            HStack {
                Spacer()

                Button("Cancel") {
                    self.onCancel()
                }
                .fluidAction()

                Button("Stop Detailed Analytics") {
                    self.onConfirm()
                }
                .fluidAction(.primary)
            }
        }
        .padding(20)
        .frame(width: 420)
        .foregroundStyle(self.theme.palette.primaryText)
        .background(self.theme.palette.contentBackground)
    }
}

private extension SettingsView {
    var returnToStartingFieldToggle: some View {
        self.switchRow(
            title: "Return to Starting Field",
            description: "Paste dictation into the field where you started recording, even if you switch apps.",
            footnote: "Off by default. When off, dictation follows your current cursor. Applies to dictation only.",
            isOn: Binding(
                get: { SettingsStore.shared.returnDictationToStartingField },
                set: { SettingsStore.shared.returnDictationToStartingField = $0 }
            )
        )
        .settingsSearchTarget(.returnToStartingField)
    }
}

private extension SettingsView {
    /// A titled setting with a switch, in the shared settings look.
    func switchRow(
        title: String,
        description: String? = nil,
        footnote: String? = nil,
        error: String? = nil,
        isOn: Binding<Bool>
    ) -> some View {
        FluidSettingsRow(title: title, description: description, footnote: footnote, error: error) {
            Toggle(AppBrand.text(title), isOn: isOn)
                .fluidSettingsSwitch()
                .accessibilityLabel(AppBrand.text(title))
        }
    }

    /// A full-width slider under its row, with a word at each end and an optional value.
    private func overlaySliderLine(low: String, high: String, value: String?, @ViewBuilder slider: () -> some View) -> some View {
        HStack(spacing: 10) {
            Text(low)
                .fluidText(.label)
                .foregroundStyle(self.theme.look.secondaryText)
                .fixedSize()
                .frame(minWidth: 36, alignment: .leading)
            slider()
                .tint(self.theme.look.switchOn)
            Text(high)
                .fluidText(.label)
                .foregroundStyle(self.theme.look.secondaryText)
                .fixedSize()
                .frame(minWidth: 36, alignment: .trailing)
            if let value {
                Text(value)
                    .fluidText(.label)
                    .fluidMonospacedDigit()
                    .foregroundStyle(self.theme.look.tertiaryText)
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .padding(.horizontal, FluidSettingsLayout.rowInset)
        .padding(.bottom, FluidSettingsLayout.rowVerticalPadding)
    }

    // MARK: - Dictation Formatting page

    /// Three groups whose first rows already say what they hold, so none needs a title of its own.
    private var formattingPage: some View {
        VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
            FluidSettingsGroup {
                self.switchRow(
                    title: "Lowercase First Letter",
                    description: "Start each transcription with a lowercase letter.",
                    isOn: Binding(
                        get: { self.settings.gaavLowercaseFirstLetterEnabled },
                        set: { self.settings.gaavLowercaseFirstLetterEnabled = $0 }
                    )
                )
                self.switchRow(
                    title: "Remove Trailing Period",
                    description: "Drop a final period from transcriptions.",
                    isOn: Binding(
                        get: { self.settings.gaavRemoveTrailingPeriodEnabled },
                        set: { self.settings.gaavRemoveTrailingPeriodEnabled = $0 }
                    )
                )
                self.switchRow(
                    title: "Slash Commands & @ Formatting",
                    description: "Convert spoken slash commands and supported @ mentions into symbols.",
                    isOn: Binding(
                        get: { self.settings.literalDictationFormattingEnabled },
                        set: { self.settings.literalDictationFormattingEnabled = $0 }
                    )
                )
                self.switchRow(
                    title: "Space Between Dictations",
                    description: "Add spacing when consecutive dictations are joined.",
                    isOn: Binding(
                        get: { self.settings.continuousDictationSpacingEnabled },
                        set: { self.settings.continuousDictationSpacingEnabled = $0 }
                    )
                )
                self.switchRow(
                    title: "Smart Capitalization",
                    description: "Use text before the cursor to choose uppercase or lowercase.",
                    isOn: Binding(
                        get: { self.settings.contextAwareCapitalizationEnabled },
                        set: { self.settings.contextAwareCapitalizationEnabled = $0 }
                    )
                )
            }
            .settingsSearchTarget(.textFormatting)

            // A card like its neighbours, so the row lines up with the other settings groups.
            FluidSettingsGroup {
                FluidSettingsBlock {
                    CustomDictionaryView(formattingOnly: true, revealTarget: .constant(nil))
                }
            }
            .settingsSearchTarget(.spokenFormatting)

            FluidSettingsGroup {
                self.switchRow(
                    title: "Remove Filler Words",
                    description: "Remove filler sounds like ‘um’, ‘uh’, and ‘er’ from dictation and Local API transcripts. Transcribed files and meetings keep every word.",
                    isOn: Binding(
                        get: { self.settings.removeFillerWordsEnabled },
                        set: { self.settings.removeFillerWordsEnabled = $0 }
                    )
                )
                if self.settings.removeFillerWordsEnabled {
                    FluidSettingsBlock { FillerWordsEditor() }
                }
            }
            .settingsSearchTarget(.fillerWords)
        }
    }

    // MARK: - Dictation page

    private var dictationPage: some View {
        VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
            if self.asr.micStatus != .authorized {
                // Only surface microphone permission when the user needs to act.
                self.microphoneAccessGroup
                    .settingsSearchTarget(.microphonePermission)
            }
            if self.accessibilityEnabled {
                self.dictationBehaviorGroups
            } else {
                self.accessibilityAccessGroup
            }
        }
    }

    private var microphoneAccessGroup: some View {
        FluidSettingsGroup {
            FluidSettingsRow(
                title: self.asr.micStatus == .denied ? "Microphone access is off" : "Microphone access isn't set up",
                description: "FluidVoice needs the microphone to hear you."
            ) {
                if self.asr.micStatus == .notDetermined {
                    Button("Grant Access") { self.asr.requestMicAccess() }
                        .fluidAction(.primary)
                } else if self.asr.micStatus == .denied {
                    Button("Open Settings") { self.asr.openSystemSettingsForMic() }
                        .fluidAction(.primary)
                }
            }
            self.accessSteps(
                self.asr.micStatus == .notDetermined
                    ? ["Click **Grant Access** above", "Choose **Allow** in the system dialog"]
                    : [
                        "Click **Open Settings** above",
                        AppBrand.format("Find **%@** in the microphone list", self.appDisplayName),
                        AppBrand.format("Turn **%@** on to allow access", self.appDisplayName),
                    ]
            )
        }
    }

    private var accessibilityAccessGroup: some View {
        FluidSettingsGroup {
            FluidSettingsRow(
                title: "Accessibility access is off",
                description: "FluidVoice needs it for keyboard shortcuts."
            ) {
                Button("Open Accessibility Settings") { self.openAccessibilitySettings() }
                    .fluidAction(.primary)
            }
            self.accessSteps([
                "Click **Open Accessibility Settings** above",
                "In the Accessibility window, click the **+ button**",
                AppBrand.format("Select **%@**; use **Reveal in Finder** below if needed", self.appDisplayName),
                AppBrand.format("Click **Open**, then turn **%@** on in the list", self.appDisplayName),
            ])
            FluidSettingsBlock {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Button("Reveal in Finder") { self.revealAppInFinder() }
                        .fluidAction()
                    Button("Open Applications") { self.openApplicationsFolder() }
                        .fluidAction()
                }
            }
        }
        .settingsSearchTarget(.accessibilityPermission)
    }

    private static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }

    /// Numbered steps for turning on a permission, under the row that asks for it.
    private func accessSteps(_ steps: [String]) -> some View {
        FluidSettingsBlock {
            VStack(alignment: .leading, spacing: 6) {
                Text("To turn it on:")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.tertiaryText)
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1).")
                            .fluidText(.label)
                            .foregroundStyle(self.theme.look.tertiaryText)
                            .frame(width: 16, alignment: .trailing)
                        Text(Self.markdown(AppLocalization.text(step)))
                            .fluidText(.body)
                            .foregroundStyle(self.theme.look.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var dictationBehaviorGroups: some View {
        FluidSettingsGroup(title: "Sound") {
            FluidSettingsRow(
                title: "Transcription Sounds",
                description: "Choose a recording sound. Paired sounds preview start and stop."
            ) {
                FluidDropdownPicker("Transcription sound", selectedTitle: AppLocalization.text(SettingsStore.shared.transcriptionStartSound.displayName), selection: Binding(
                    get: { SettingsStore.shared.transcriptionStartSound },
                    set: { newValue in
                        SettingsStore.shared.transcriptionStartSound = newValue
                        TranscriptionSoundPlayer.shared.playPreview(sound: newValue)
                    }
                )) {
                    ForEach(SettingsStore.TranscriptionStartSound.allCases) { option in
                        Text(AppLocalization.text(option.displayName)).tag(option)
                    }
                }
                .fluidDropdownStyle()
                .frame(width: 170, alignment: .trailing)
            }
            .settingsSearchTarget(.transcriptionSounds)

            if SettingsStore.shared.transcriptionStartSound != .none {
                FluidSettingsRow(title: "Volume", description: "Adjust the recording sound cue volume.") {
                    Slider(
                        value: Binding(
                            get: { Double(SettingsStore.shared.transcriptionSoundVolume) },
                            set: { SettingsStore.shared.transcriptionSoundVolume = Float($0) }
                        ),
                        in: 0...1,
                        step: 0.05
                    ) { editing in
                        if !editing {
                            TranscriptionSoundPlayer.shared.playPreviewAtVolume(SettingsStore.shared.transcriptionSoundVolume)
                        }
                    }
                    .tint(self.theme.look.switchOn)
                    .frame(width: 170)
                    .accessibilityLabel("Volume")
                }
            }
        }
        .settingsSearchTarget(.dictation)

        FluidSettingsGroup(title: "Typing") {
            FluidSettingsRow(
                title: "Text Insertion Mode",
                description: SettingsStore.shared.textInsertionMode.description
            ) {
                FluidDropdownPicker("Text insertion", selectedTitle: AppLocalization.text(SettingsStore.shared.textInsertionMode.displayName), selection: Binding(
                    get: { SettingsStore.shared.textInsertionMode },
                    set: { SettingsStore.shared.textInsertionMode = $0 }
                )) {
                    ForEach(SettingsStore.TextInsertionMode.allCases) { mode in
                        Text(AppLocalization.text(mode.displayName)).tag(mode)
                    }
                }
                .fluidDropdownStyle()
                .fixedSize(horizontal: true, vertical: false)
                .frame(minWidth: 170, alignment: .trailing)
            }
            .settingsSearchTarget(.textInsertionMode)

            self.switchRow(
                title: "Copy to Clipboard",
                description: "Copy transcribed text to the clipboard too, as a backup.",
                isOn: self.$copyToClipboard
            )
            .onChange(of: self.copyToClipboard) { _, newValue in
                SettingsStore.shared.copyTranscriptionToClipboard = newValue
            }
            .settingsSearchTarget(.copyToClipboard)
        }

        FluidSettingsGroup(title: "Recording") {
            self.switchRow(
                title: "Skip Silent Recordings",
                description: "Avoid transcription when a recording up to four seconds contains only clear silence. Off by default to preserve quiet speech.",
                isOn: Binding(
                    get: { SettingsStore.shared.skipSilentRecordingsEnabled },
                    set: { SettingsStore.shared.skipSilentRecordingsEnabled = $0 }
                )
            )
            .settingsSearchTarget(.skipSilentRecordings)

            self.switchRow(
                title: "Pause Media During Transcription",
                description: "Pause playing audio or video when transcription starts. It resumes only if FluidVoice paused it.",
                isOn: Binding(
                    get: { SettingsStore.shared.pauseMediaDuringTranscription },
                    set: { SettingsStore.shared.pauseMediaDuringTranscription = $0 }
                )
            )
            .settingsSearchTarget(.pauseMedia)
        }

        FluidSettingsGroup(title: "History & Stats") {
            self.switchRow(
                title: "Save Transcription History",
                description: "Save dictation and file transcripts for history and stats. Turn off for privacy.",
                isOn: Binding(
                    get: { SettingsStore.shared.saveTranscriptionHistory },
                    set: {
                        SettingsStore.shared.saveTranscriptionHistory = $0
                        self.refreshAudioHistoryUsage()
                    }
                )
            )
            .settingsSearchTarget(.transcriptionHistory)

            self.switchRow(
                title: "Save Audio With History",
                description: "Keep the microphone audio on this Mac with your dictation history. Off by default.",
                isOn: Binding(
                    get: { SettingsStore.shared.saveAudioWithTranscriptionHistory },
                    set: {
                        SettingsStore.shared.saveAudioWithTranscriptionHistory = $0
                        self.refreshAudioHistoryUsage()
                    }
                )
            )
            .disabled(!SettingsStore.shared.saveTranscriptionHistory)
            .settingsSearchTarget(.audioHistory)

            if SettingsStore.shared.saveTranscriptionHistory, SettingsStore.shared.saveAudioWithTranscriptionHistory {
                self.audioStorageRow
                    .settingsSearchTarget(.audioStorage)
                self.audioExportRow
            }

            self.switchRow(
                title: "Weekends Don't Break Streak",
                description: "Skip Saturday and Sunday when counting usage streaks.",
                isOn: Binding(
                    get: { SettingsStore.shared.weekendsDontBreakStreak },
                    set: { SettingsStore.shared.weekendsDontBreakStreak = $0 }
                )
            )
            .settingsSearchTarget(.usageStreak)
        }

        FluidSettingsGroup(title: "Dictionary") {
            DictionarySuggestionsSettingsRow()
        }

        FluidSettingsGroup(title: "Privacy") {
            FluidSettingsRow(
                title: "Share Detailed Anonymous Analytics",
                description: AnalyticsConfig.fromBundle().isConfigured
                    ? "Share anonymous daily feature, insertion performance, onboarding, and model metrics. Never includes transcription text or prompts."
                    : "Telemetry is disabled in this distribution."
            ) {
                HStack(spacing: self.theme.metrics.spacing.md) {
                    Button("What we collect") { self.showAnalyticsPrivacy = true }
                        .fluidAction()
                    Toggle("Share Detailed Anonymous Analytics", isOn: self.detailedAnalyticsToggleBinding)
                        .fluidSettingsSwitch()
                        .disabled(!AnalyticsConfig.fromBundle().isConfigured)
                }
                .fixedSize()
            }
            .settingsSearchTarget(.analyticsPrivacy)
        }
    }

    // MARK: - General page

    private var generalPage: some View {
        VStack(alignment: .leading, spacing: FluidSettingsLayout.groupSpacing) {
            if self.appServices.accountSession.configuration != nil {
                FluidSettingsGroup {
                    FluidSettingsBlock {
                        DesktopAccountView(account: self.appServices.accountSession,
                                           publication: self.appServices.cloudPublication,
                                           signOut: self.appServices.logout)
                    }
                }
            }

            FluidSettingsGroup(title: "Startup") {
                self.switchRow(
                    title: "Launch at startup",
                    description: "Start FluidVoice when you log in.",
                    footnote: self.settings.launchAtStartupStatusMessage,
                    error: self.settings.launchAtStartupErrorMessage,
                    isOn: self.launchAtStartupBinding
                )
                .settingsSearchTarget(.launchAtStartup)

                self.switchRow(
                    title: "Show window when launched at login",
                    description: "When off, FluidVoice starts quietly in the menu bar at login. Opening the app yourself always shows the window.",
                    isOn: Binding(
                        get: { SettingsStore.shared.showMainWindowAtLoginLaunch },
                        set: { SettingsStore.shared.showMainWindowAtLoginLaunch = $0 }
                    )
                )
                .settingsSearchTarget(.showWindowAtLogin)
            }

            FluidSettingsGroup(title: "Appearance") {
                self.switchRow(
                    title: "Hide from Dock & App Switcher",
                    description: "Keep FluidVoice in the menu bar only, without a Dock icon or a Cmd+Tab entry.",
                    footnote: "May need a restart to take effect.",
                    isOn: Binding(
                        get: { SettingsStore.shared.hideFromDockAndAppSwitcher },
                        set: { SettingsStore.shared.hideFromDockAndAppSwitcher = $0 }
                    )
                )
                .settingsSearchTarget(.dockVisibility)

                FluidSettingsRow(title: "Accent Color", description: "Changes the color of highlights and controls.") {
                    self.accentColorSwatches
                }
                .settingsSearchTarget(.accentColor)

                FluidSettingsRow(
                    title: "Interface language",
                    description: "Russian by default. Speech and summary languages are configured separately.",
                    footnote: "Standard macOS menu titles update after restarting the app."
                ) {
                    FluidDropdownPicker(
                        "Interface language",
                        selectedTitle: self.settings.interfaceLanguage.displayName,
                        selection: Binding(
                            get: { self.settings.interfaceLanguage },
                            set: { self.settings.interfaceLanguage = $0 }
                        )
                    ) {
                        ForEach(PichiInterfaceLanguage.allCases) { language in
                            Text(verbatim: language.displayName).tag(language)
                        }
                    }
                    .fluidDropdownStyle()
                    .frame(width: 170, alignment: .trailing)
                }
                .settingsSearchTarget(.interfaceLanguage)
            }

            FluidSettingsGroup {
                FluidSettingsBlock { BrandSettingsSection() }
            }
            .settingsSearchTarget(.appearance)

            self.updatesGroup
        }
    }

    /// The accent color's own values are colors, so this is the one place colors show on the page.
    private var accentColorSwatches: some View {
        HStack(spacing: 2) {
            ForEach(SettingsStore.AccentColorOption.allCases) { option in
                let isSelected = self.settings.customAccentColorHex == nil && self.settings.accentColorOption == option
                Button {
                    self.settings.accentColorOption = option
                } label: {
                    self.accentSwatch(
                        Circle().fill(Color(hex: option.hex) ?? self.theme.look.quietFill),
                        isSelected: isSelected
                    )
                }
                .buttonStyle(FluidHoverIconButtonStyle())
                .accessibilityLabel(AppLocalization.text(option.rawValue))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .help(AppLocalization.text(option.rawValue))
            }

            let isCustom = self.settings.customAccentColorHex != nil
            Button {
                AccentColorPanelTarget.shared.open(with: self.settings.accentColor)
            } label: {
                self.accentSwatch(
                    Circle()
                        .fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                        .overlay(Circle().fill(self.settings.accentColor).frame(width: 7, height: 7).opacity(isCustom ? 1 : 0)),
                    isSelected: isCustom
                )
            }
            .buttonStyle(FluidHoverIconButtonStyle())
            .accessibilityLabel("Custom")
            .accessibilityAddTraits(isCustom ? .isSelected : [])
            .help("Custom")
        }
    }

    /// A swatch with a ring around the chosen one.
    private func accentSwatch(_ swatch: some View, isSelected: Bool) -> some View {
        swatch
            .frame(width: 16, height: 16)
            .padding(3)
            .overlay(Circle().strokeBorder(isSelected ? self.theme.look.text : .clear, lineWidth: 1.5))
            .frame(width: 26, height: 26)
    }

    private var updatesGroup: some View {
        FluidSettingsGroup(title: "Updates") {
            FluidSettingsRow(title: AppLocalization.format("Version %@", self.currentAppVersion), description: self.lastUpdateCheckLabel) {
                self.updateActions
            }

            if !AppBrand.updatesEnabled || self.updater.isCheckingForUpdates || self.updater.isUpdateInProgress || self.updater.availableUpdateVersion != nil {
                FluidSettingsBlock { self.updateCheckStatus }
            }
            if self.updater.downloadState != .idle {
                FluidSettingsBlock { self.updateDownloadStatus }
            }

            Group {
                self.updateSwitches
                self.rollbackControls
            }
            .disabled(!AppBrand.updatesEnabled)
        }
        .settingsSearchTarget(.automaticUpdates)
    }

    @ViewBuilder private var updateSwitches: some View {
            self.switchRow(
                title: "Automatic update checks",
                description: "Check for new versions once per hour.",
                isOn: Binding(
                    get: { self.settings.autoUpdateCheckEnabled },
                    set: { self.settings.autoUpdateCheckEnabled = $0 }
                )
            )
            self.switchRow(
                title: "Download updates automatically",
                description: "Download verified updates in the background. Installation and restart require your approval.",
                isOn: Binding(
                    get: { self.settings.automaticUpdateDownloads },
                    set: { self.settings.automaticUpdateDownloads = $0 }
                )
            )
            self.switchRow(
                title: "Show update pop-ups",
                description: "When off, available updates still appear in the top bar and here.",
                isOn: Binding(
                    get: { self.settings.showUpdatePopups },
                    set: { self.settings.showUpdatePopups = $0 }
                )
            )
            self.switchRow(
                title: "Include beta releases",
                description: "Check stable and preview releases. Preview builds may be less reliable.",
                isOn: Binding(
                    get: { self.settings.betaReleasesEnabled },
                    set: { self.settings.betaReleasesEnabled = $0 }
                )
            )
    }

    private var lastUpdateCheckLabel: String {
        self.settings.lastUpdateCheckDate.map {
            AppLocalization.format("Checked %@", $0.formatted(.dateTime.locale(AppLocalization.locale).month(.abbreviated).day().hour().minute()))
        } ?? AppLocalization.text("Not checked yet")
    }

    /// "View Update" is the page's one main action, and only while an update is waiting.
    private var updateActions: some View {
        HStack(spacing: self.theme.metrics.spacing.sm) {
            Button(AppLocalization.text(self.updateActionTitle)) {
                if self.updater.availableUpdateVersion != nil {
                    self.updater.showAvailableUpdate()
                } else {
                    self.updater.checkForUpdatesManually()
                }
            }
            .fluidAction(self.updater.availableUpdateVersion != nil ? .primary : .secondary)
            .disabled(!AppBrand.updatesEnabled || self.updater.isCheckingForUpdates || self.updater.isUpdateInProgress || self.isRollingBack)

            if self.updater.availableUpdateVersion != nil {
                Button("Check Again") { self.updater.checkForUpdatesManually() }
                    .fluidAction()
                    .disabled(!AppBrand.updatesEnabled || self.updater.isCheckingForUpdates || self.updater.isUpdateInProgress || self.isRollingBack)
            }

            Button("Release Notes") {
                if let url = URL(string: "\(AppBrand.repositoryURL.absoluteString)/releases") {
                    NSWorkspace.shared.open(url)
                }
            }
            .fluidAction()
        }
        .fixedSize()
    }

    private var updateActionTitle: String {
        if self.updater.isUpdateInProgress { return "Installing…" }
        if self.updater.isCheckingForUpdates { return "Checking…" }
        return self.updater.availableUpdateVersion == nil ? "Check for Updates" : "View Update"
    }

    @ViewBuilder private var updateCheckStatus: some View {
        if !AppBrand.updatesEnabled {
            Text("Signed app updates are not configured for this distribution. Install a reviewed build manually.")
                .fluidText(.body)
                .foregroundStyle(self.theme.look.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        } else if self.updater.isCheckingForUpdates || self.updater.isUpdateInProgress {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(AppLocalization.text(self.updater.isUpdateInProgress ? "Installing an update…" : "Checking for updates…"))
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.secondaryText)
            }
        } else if let version = self.updater.availableUpdateVersion {
            Label(AppLocalization.format("Version %@ is available", version), systemImage: "arrow.down.circle")
                .fluidText(.rowTitle)
                .foregroundStyle(self.theme.look.text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var updateDownloadStatus: some View {
        switch self.updater.downloadState {
        case .idle:
            EmptyView()
        case .downloading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Downloading update…")
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.secondaryText)
                Button("Cancel") { Task { await self.updater.cancelPendingUpdate() } }
                    .fluidAction()
                    .accessibilityIdentifier("updater.cancel")
            }
        case .ready:
            Label("Update downloaded and verified. Install when you are ready.", systemImage: "checkmark.shield")
                .fluidText(.body)
                .foregroundStyle(self.theme.look.text)
        case let .failed(message):
            VStack(alignment: .leading, spacing: 2) {
                Text("Update download failed. Try again from View Update.")
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.text)
                Text(message)
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .textSelection(.enabled)
            }
        }
    }

    private var rollbackControls: some View {
        FluidSettingsRow(
            title: "Roll back",
            description: "Choose an earlier version. FluidVoice will restart.",
            footnote: self.rollbackStatusNote
        ) {
            VStack(alignment: .trailing, spacing: self.theme.metrics.spacing.xs) {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    FluidDropdownPicker(
                        "Rollback version",
                        selectedTitle: self.selectedRollbackTitle,
                        selection: self.$selectedRollbackVersion
                    ) {
                        Text("Choose a version").tag("")
                        if !self.rollbackVersion.isEmpty {
                            Text(AppLocalization.format("%@ · Saved on this Mac", self.rollbackVersion)).tag("local")
                        }
                        ForEach(self.rollbackOptions, id: \.version) { option in
                            Text(option.displayVersion).tag(option.version)
                        }
                    }
                    .fluidDropdownStyle()
                    .disabled(self.isRollingBack || self.updater.isUpdateInProgress)
                    Button(AppLocalization.text(self.isRollingBack ? "Rolling Back…" : "Roll Back")) {
                        self.restorePreviousVersion()
                    }
                    .fluidAction()
                    .disabled(self.selectedRollbackVersion.isEmpty || self.isRollingBack || self.updater.isUpdateInProgress)
                }
                if self.rollbackVersionsError != nil {
                    Button("Try Again") { Task { await self.loadRollbackVersions() } }
                        .fluidAction()
                }
            }
            .fixedSize()
        }
    }

    /// Loading, failure or "nothing to roll back to", under the Roll back row.
    private var rollbackStatusNote: String? {
        if self.isLoadingRollbackVersions { return "Loading versions…" }
        if let error = self.rollbackVersionsError { return error }
        if self.rollbackOptions.isEmpty, self.rollbackVersion.isEmpty { return "No earlier versions are available." }
        return nil
    }

    private var selectedRollbackTitle: String {
        if self.selectedRollbackVersion == "local" { return AppLocalization.format("%@ · Saved on this Mac", self.rollbackVersion) }
        return self.selectedRollbackVersion.isEmpty ? AppLocalization.text("Choose a version") : (self.rollbackOptions.first { $0.version == self.selectedRollbackVersion }?.displayVersion ?? self.selectedRollbackVersion)
    }

    private func loadRollbackVersions() async {
        guard AppBrand.updatesEnabled, !self.isLoadingRollbackVersions, !self.rollbackVersionsLoaded else { return }
        self.isLoadingRollbackVersions = true
        self.rollbackVersionsError = nil
        defer { self.isLoadingRollbackVersions = false }
        do {
            let options = try await self.updater.fetchRecentReleaseBuildOptions(
                owner: AppBrand.repositoryOwner,
                repo: AppBrand.repositoryName,
                limit: 12,
                includePrerelease: true,
                olderThanCurrent: true
            )
            try Task.checkCancellation()
            self.rollbackOptions = options.filter {
                $0.version.trimmingCharacters(in: CharacterSet(charactersIn: "v")) != self.rollbackVersion
            }
            self.rollbackVersionsLoaded = true
        } catch {
            self.rollbackVersionsError = self.rollbackVersion.isEmpty
                ? AppLocalization.text("Couldn't load versions. Check your connection and try again.")
                : AppLocalization.text("Couldn't load online versions. Your saved version is still available.")
        }
    }

    private func restorePreviousVersion() {
        guard AppBrand.updatesEnabled, !self.isRollingBack, !self.updater.isUpdateInProgress,
              !self.selectedRollbackVersion.isEmpty else { return }
        let useLocalBackup = self.selectedRollbackVersion == "local"
        let targetVersion = useLocalBackup ? self.rollbackVersion : self.selectedRollbackVersion
        guard !targetVersion.isEmpty else { return }
        let infoText = useLocalBackup ? targetVersion : self.selectedRollbackTitle
        let confirm = NSAlert()
        confirm.messageText = AppLocalization.format("Roll back to %@?", infoText)
        confirm.informativeText = AppBrand.text("This will restore a previous app version and relaunch FluidVoice.")
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: AppLocalization.text("Roll Back"))
        confirm.addButton(withTitle: "Cancel")

        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        self.isRollingBack = true
        Task {
            defer {
                Task { @MainActor in
                    self.isRollingBack = false
                }
            }

            do {
                if useLocalBackup {
                    try await self.updater.rollbackToLatestBackup(expectedVersion: targetVersion)
                } else {
                    try await self.updater.installPreviousRelease(version: targetVersion)
                }
                await MainActor.run {
                    let success = NSAlert()
                    success.messageText = AppLocalization.text("Rollback Successful")
                    success.informativeText = AppBrand.format("Rolled back to %@. FluidVoice will relaunch shortly.", infoText)
                    success.alertStyle = .informational
                    success.addButton(withTitle: AppLocalization.text("OK"))
                    success.runModal()
                }
            } catch {
                await MainActor.run {
                    let fail = NSAlert()
                    fail.messageText = AppLocalization.text("Rollback Failed")
                    fail.informativeText = error.localizedDescription
                    fail.alertStyle = .critical
                    fail.addButton(withTitle: AppLocalization.text("OK"))
                    fail.runModal()
                    self.refreshRollbackState()
                }
            }
        }
    }

    private func refreshRollbackState() {
        self.rollbackVersion = SimpleUpdater.shared.latestRollbackVersion() ?? ""
        if self.selectedRollbackVersion.isEmpty, !self.rollbackVersion.isEmpty {
            self.selectedRollbackVersion = "local"
        } else if self.selectedRollbackVersion == "local", self.rollbackVersion.isEmpty {
            self.selectedRollbackVersion = ""
        }
    }
}

/// Routes the shared color panel's live changes into the custom accent setting.
@MainActor
private final class AccentColorPanelTarget: NSObject {
    static let shared = AccentColorPanelTarget()
    private var profile: PrivateProfileSnapshot?

    func open(with color: Color) {
        guard PrivateProfileStorage.acceptsNewWork else { return }
        self.profile = PrivateProfileStorage.current
        let panel = NSColorPanel.shared
        panel.mode = .wheel
        panel.showsAlpha = false
        panel.setTarget(nil) // avoid writing the seed color back as a custom choice
        panel.color = NSColor(color)
        panel.setTarget(self)
        panel.setAction(#selector(self.colorChanged(_:)))
        panel.orderFront(nil)
    }

    @objc private func colorChanged(_ panel: NSColorPanel) {
        guard let profile, PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }
        SettingsStore.shared.customAccentColorHex = Color(nsColor: panel.color).hexString
    }
}

/// Observes only the recovery status, without making the entire Settings page observe history edits.
private struct LegacyHistoryRecoveryControls: View {
    @ObservedObject private var history = TranscriptionHistoryStore.shared
    @Environment(\.theme) private var theme
    @State private var isRecovering = false

    var body: some View {
        if self.history.audioPruningDeferred {
            VStack(alignment: .leading, spacing: 8) {
                Label("Audio cleanup is paused", systemImage: "exclamationmark.triangle")
                    .fluidText(.rowTitle)
                    .foregroundStyle(self.theme.look.text)
                Text("Older history needs recovery. Your recordings are being kept, even above the storage budget.")
                    .fluidText(.body)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Button(self.isRecovering ? "Saving recovery copy…" : "Review recovery options…", action: self.reviewRecovery)
                    .fluidAction()
                    .disabled(self.isRecovering)
            }
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("history-audio-recovery")
        }
    }

    private func reviewRecovery() {
        let profile = PrivateProfileStorage.current
        guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }
        let history = self.history
        let alert = NSAlert()
        alert.messageText = AppLocalization.text("Resume audio cleanup?")
        alert.informativeText = AppLocalization.text("""
        Restart the app first to import any readable older history. If this warning remains, save the unresolved older history and all saved audio to a recovery folder and resume cleanup.

        Saved transcripts stay intact. Cleanup may remove older audio from the app, but the recovery copy keeps every saved recording and stays outside your audio budget.
        """)
        alert.alertStyle = .warning
        alert.addButton(withTitle: AppLocalization.text("Cancel"))
        alert.addButton(withTitle: AppLocalization.text("Save Recovery Copy and Resume"))
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        self.isRecovering = true
        Task { @MainActor in
            defer { self.isRecovering = false }
            guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }
            do {
                let directory = try await history.archiveLegacyHistoryAndResumeAudioCleanup()
                guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }
                NSWorkspace.shared.open(directory)
            } catch {
                guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else { return }
                let failure = NSAlert()
                failure.messageText = AppLocalization.text("Audio cleanup remains paused")
                failure.informativeText = error.localizedDescription
                failure.runModal()
            }
        }
    }
}

private struct ShortcutListenerStatusRow: View {
    @ObservedObject var manager: GlobalHotkeyManager
    @Environment(\.theme) private var theme

    var body: some View {
        switch self.manager.listenerStatus {
        case .ready:
            EmptyView()
        case .starting:
            HStack(spacing: self.theme.metrics.spacing.sm) {
                ProgressView().controlSize(.small)
                Text("Starting shortcuts…").fluidText(.body)
            }
        case .unavailable:
            FluidSettingsRow(title: "Keyboard shortcuts are unavailable", description: "Check FluidVoice in macOS Accessibility settings, then try again.") {
                Button("Try again") { self.manager.reinitialize() }.fluidGlassAction()
            }
        }
    }
}
