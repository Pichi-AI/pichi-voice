import AppKit
import SwiftUI

enum MeetingSettingsSection: String, CaseIterable, Identifiable {
    case recording = "Recording"
    case automation = "Automation & storage"
    case integrations = "Integrations"

    var id: String {
        self.rawValue
    }

    var symbol: String {
        switch self {
        case .recording: "waveform"
        case .automation: "slider.horizontal.3"
        case .integrations: "link"
        }
    }

    var guidance: String {
        switch self {
        case .recording: AppLocalization.text("Choose your audio sources and transcript language.")
        case .automation: AppLocalization.text("Choose when to see a recording prompt and how long to keep audio.")
        case .integrations: AppLocalization.text("Connect your calendar and the AI assistants you already use.")
        }
    }
}

struct MeetingRecordingSettingsSheet: View {
    @Binding var draft: MeetingTranscriptionSetupDraft
    @Binding var retentionPolicy: MeetingAudioRetentionPolicy
    @ObservedObject private var dismissalAdvisor = MeetingAutoDetectDismissalAdvisor.shared
    @ObservedObject private var appServices = AppServices.shared
    @ObservedObject private var settings = SettingsStore.shared

    let applications: [MeetingApplicationOption]
    let microphones: [MeetingMicrophoneOption]
    let readiness: MeetingSetupReadiness
    let isFirstSetup: Bool
    let onRefreshSources: () -> Void
    let onModelImported: @MainActor () -> Void
    let onOpenMicrophoneSettings: @MainActor @Sendable () -> Void
    let onOpenScreenRecordingSettings: @MainActor @Sendable () -> Void
    let onOpenVoiceEngine: () -> Void
    let onCancel: () -> Void
    let onSave: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    @State private var selectedSection: MeetingSettingsSection
    /// What the sheet opened with, to tell whether leaving it would throw edits away.
    @State private var openedDraft: MeetingTranscriptionSetupDraft
    @State private var openedRetentionPolicy: MeetingAudioRetentionPolicy

    /// Keeps the existing sheet's bindings and callbacks together at its presentation boundary.
    init(
        draft: Binding<MeetingTranscriptionSetupDraft>,
        retentionPolicy: Binding<MeetingAudioRetentionPolicy>,
        applications: [MeetingApplicationOption],
        microphones: [MeetingMicrophoneOption],
        readiness: MeetingSetupReadiness,
        isFirstSetup: Bool,
        onRefreshSources: @escaping () -> Void,
        onOpenMicrophoneSettings: @escaping @MainActor @Sendable () -> Void,
        onOpenScreenRecordingSettings: @escaping @MainActor @Sendable () -> Void,
        onOpenVoiceEngine: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onModelImported: @escaping @MainActor () -> Void = {},
        initialSection: MeetingSettingsSection = .recording
    ) {
        self._draft = draft
        self._retentionPolicy = retentionPolicy
        self.applications = applications
        self.microphones = microphones
        self.readiness = readiness
        self.isFirstSetup = isFirstSetup
        self.onRefreshSources = onRefreshSources
        self.onModelImported = onModelImported
        self.onOpenMicrophoneSettings = onOpenMicrophoneSettings
        self.onOpenScreenRecordingSettings = onOpenScreenRecordingSettings
        self.onOpenVoiceEngine = onOpenVoiceEngine
        self.onCancel = onCancel
        self.onSave = onSave
        self._selectedSection = State(initialValue: initialSection)
        self._openedDraft = State(initialValue: draft.wrappedValue)
        self._openedRetentionPolicy = State(initialValue: retentionPolicy.wrappedValue)
    }

    private var hasUnsavedChanges: Bool {
        self.draft != self.openedDraft || self.retentionPolicy != self.openedRetentionPolicy
    }

    /// Nothing on Integrations waits for Save, so the button there only closes. With edits made
    /// on another tab still unsaved it would discard them, and has to say so.
    static func dismissTitle(isFirstSetup: Bool, section: MeetingSettingsSection, hasUnsavedChanges: Bool) -> String {
        if isFirstSetup { return "Not now" }
        return section == .integrations && !hasUnsavedChanges ? "Close" : "Cancel"
    }

    /// The model meetings transcribe with. The language list and its checks come from it.
    private var meetingModel: SettingsStore.SpeechModel {
        SettingsStore.SpeechModel(rawValue: PichiMeetingProviderFactory.meetingModelID(for: self.settings))
            ?? self.settings.selectedSpeechModel
    }

    /// The languages the model's registration declares, automatic detection first. An
    /// unregistered model, which Intel keeps and refuses at start, shows the previous list.
    static func languageCodes(modelID: String) -> Set<String> {
        PichiMeetingProviderFactory.registeredLanguageCodes(for: modelID) ?? VoiceEngineLanguageCatalog.parakeetV3LanguageIDs
    }

    static func languageName(_ code: String, locale: Locale) -> String {
        guard code != "auto" else { return AppLocalization.text("Automatic", locale: locale) }
        return locale.localizedString(forIdentifier: code)?.capitalized(with: locale) ?? code
    }

    static func languageOptions(modelID: String, locale: Locale) -> [(code: String, name: String)] {
        self.languageCodes(modelID: modelID).map { (code: $0, name: self.languageName($0, locale: locale)) }
            .sorted { lhs, rhs in
                if lhs.code == "auto" || rhs.code == "auto" { return lhs.code == "auto" }
                return lhs.name.compare(rhs.name, locale: locale) == .orderedAscending
            }
    }

    static func languageDetail(selected: SettingsStore.SpeechModel, meeting: SettingsStore.SpeechModel, locale: Locale) -> String {
        guard PichiMeetingProviderFactory.registeredLanguageCodes(for: meeting.rawValue) != nil else {
            return AppLocalization.text("Select a compatible meeting model for Intel.", locale: locale)
        }
        return selected == meeting
            ? AppLocalization.format("Meetings use %@. The list shows the languages it supports.",
                locale: locale,
                arguments: [meeting.displayName])
            : AppLocalization.format("%@ has no meeting mode, so meetings use %@. The list shows the languages it supports.",
                locale: locale,
                arguments: [selected.displayName, meeting.displayName])
    }

    /// A draft made for another model takes a language this one knows. When the person had not
    /// edited the language, that is not an unsaved edit of theirs.
    private func adoptSupportedLanguage() {
        let modelID = self.meetingModel.rawValue
        guard !Self.languageCodes(modelID: modelID).contains(self.draft.languageCode) else { return }
        let code = PichiMeetingProviderFactory.meetingLanguageCode(saved: self.draft.languageCode, modelID: modelID)
        if self.openedDraft.languageCode == self.draft.languageCode { self.openedDraft.languageCode = code }
        self.draft.languageCode = code
    }

    private var canSave: Bool {
        guard Self.languageCodes(modelID: self.meetingModel.rawValue).contains(self.draft.languageCode) else { return false }
        guard self.microphones.contains(where: { $0.id == self.draft.selectedMicrophoneID }) else { return false }
        return self.draft.mode == .inRoom
            || self.draft.applicationAudioScope == .systemAudio
            || self.draft.usesAutomaticApplication
            || self.applications.contains { $0.id == self.draft.selectedApplicationID }
    }

    private var saveHelp: String? {
        guard !self.canSave else { return nil }
        if !self.microphones.contains(where: { $0.id == self.draft.selectedMicrophoneID }) {
            return AppLocalization.text("Choose an available microphone to save this setup.")
        }
        if self.draft.mode == .onlineCall, self.draft.applicationAudioScope == .selectedApplication, !self.draft.usesAutomaticApplication,
           !self.applications.contains(where: { $0.id == self.draft.selectedApplicationID })
        {
            return AppLocalization.text("Choose an available meeting application to save this setup.")
        }
        return self.readiness.blockingMessage.map(AppLocalization.text)
    }

    var body: some View {
        VStack(spacing: 0) {
            self.header
            Divider()

            HStack(spacing: 0) {
                self.sectionRail
                Divider()
                FluidScrollView {
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                        self.sectionHeading
                        switch self.selectedSection {
                        case .recording:
                            self.recordingSettings
                        case .automation:
                            self.automationSettings
                        case .integrations:
                            self.integrationSettings
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(self.theme.metrics.spacing.xl)
                }
            }

            Divider()
            self.footer
        }
        .frame(width: 820)
        .frame(minHeight: 540, idealHeight: 640)
        .background(self.theme.palette.windowBackground)
        .onAppear { self.adoptSupportedLanguage() }
        .onChange(of: self.settings.selectedSpeechModel) { _, _ in self.adoptSupportedLanguage() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            Text(AppBrand.text("FluidMeet settings"))
                .font(self.theme.typography.sectionTitle)
                .foregroundStyle(self.theme.palette.primaryText)
            Text("Audio and transcripts stay on this Mac.")
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, self.theme.metrics.spacing.xxl)
        .padding(.vertical, self.theme.metrics.spacing.lg)
    }

    private var sectionRail: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            ForEach(MeetingSettingsSection.allCases) { section in
                Button {
                    self.selectedSection = section
                } label: {
                    HStack(spacing: self.theme.metrics.spacing.sm) {
                        Image(systemName: section.symbol)
                            .frame(width: self.theme.metrics.spacing.lg)
                            .foregroundStyle(self.theme.palette.secondaryText)
                        Text(AppLocalization.text(section.rawValue))
                            .font(self.selectedSection == section ? self.theme.typography.bodySmallStrong : self.theme.typography.bodySmall)
                            .foregroundStyle(self.theme.palette.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, self.theme.metrics.spacing.md)
                    .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                    .padding(.vertical, self.theme.metrics.spacing.xs)
                    // The selected tab uses the app's selected-row tint, so it reads as "you are here"
                    // and not as one more hover outline.
                    .background(
                        self.selectedSection == section
                            ? self.theme.palette.accent.opacity(self.theme.metrics.pickerControl.selectedRowOpacity)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm))
                }
                .buttonStyle(.plain)
                // The keyboard focus ring otherwise sits on the first tab whichever tab is open.
                .focusEffectDisabled()
                .meetingHoverFeedback(cornerRadius: self.theme.metrics.corners.sm)
                .accessibilityAddTraits(self.selectedSection == section ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(self.theme.metrics.spacing.sm)
        .padding(.top, self.theme.metrics.spacing.sm)
        .frame(width: 164)
        .frame(maxHeight: .infinity)
        .background(self.theme.palette.sidebarBackground)
    }

    private var sectionHeading: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            Text(AppLocalization.text(self.selectedSection.rawValue))
                .font(self.theme.typography.sectionTitle)
                .foregroundStyle(self.theme.palette.primaryText)
            Text(self.selectedSection.guidance)
                .font(self.theme.typography.bodySmall)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var recordingSettings: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            DocumentationButton(topic: .meetingAudio)
            .buttonStyle(.link)
            FluidManagementGroup(title: AppLocalization.text("Audio sources")) {
                VStack(spacing: 0) {
                    MeetingAdaptiveSetupRow(
                        title: AppLocalization.text("Meeting type"),
                        detail: self.draft.mode == .onlineCall ? AppLocalization.text("Meeting app and microphone.") : AppLocalization.text("Microphone only.")
                    ) {
                        Menu {
                            Picker("Meeting type", selection: self.$draft.mode) {
                                Text("Online call").tag(MeetingCaptureMode.onlineCall)
                                Text("In-room").tag(MeetingCaptureMode.inRoom)
                            }
                            .pickerStyle(.inline)
                        } label: {
                            Text(self.draft.mode == .onlineCall ? AppLocalization.text("Online call") : AppLocalization.text("In-room"))
                        }
                        .fluidDropdownStyle(fillsWidth: true)
                        .accessibilityLabel("Default meeting type")
                    }
                    .onChange(of: self.draft.mode) { _, _ in
                        self.draft.applicationSelectionWasEdited = true
                    }

                    if self.draft.mode == .onlineCall {
                        Divider()
                        MeetingAdaptiveSetupRow(
                            title: AppLocalization.text("Meeting audio"),
                            detail: AppLocalization.text("System audio includes apps opened during recording.")
                        ) {
                            Menu {
                                Button { self.draft.chooseSystemAudio() } label: {
                                    if self.draft.applicationAudioScope == .systemAudio {
                                        Label("System audio · all apps", systemImage: "checkmark")
                                    } else { Text("System audio · all apps") }
                                }
                                Divider()
                                self.applicationMenuEntry(title: AppLocalization.text("Automatic"), id: nil)
                                ForEach(self.meetingApplications) { option in
                                    self.applicationMenuEntry(title: self.applicationDisplayName(option), id: option.id)
                                }
                                if !self.otherApplications.isEmpty {
                                    Divider()
                                    Menu("Other audio sources") {
                                        ForEach(self.otherApplications) { option in
                                            self.applicationMenuEntry(title: self.applicationDisplayName(option), id: option.id)
                                        }
                                    }
                                }
                            } label: {
                                Text(self.selectedApplicationName)
                            }
                            .fluidDropdownStyle(fillsWidth: true)
                            .accessibilityLabel("Meeting audio source")
                        }
                    }

                    Divider()
                    MeetingAdaptiveSetupRow(
                        title: AppLocalization.text("Microphone"),
                        detail: AppLocalization.text("Capture your side of the conversation.")
                    ) {
                        Menu {
                            Picker("Microphone", selection: self.$draft.selectedMicrophoneID) {
                                Text("Choose microphone…").tag(String?.none)
                                ForEach(self.microphones) { option in
                                    Text(option.identity.displayName).tag(Optional(option.id))
                                }
                            }
                            .pickerStyle(.inline)
                        } label: {
                            Text(self.microphones.first(where: { $0.id == self.draft.selectedMicrophoneID })?.identity.displayName ?? AppLocalization.text("Choose microphone…"))
                        }
                        .fluidDropdownStyle(fillsWidth: true)
                        .accessibilityLabel("Default meeting microphone")
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                Button(self.readiness.isCheckingSources ? AppLocalization.text("Refreshing…") : AppLocalization.text("Refresh"), systemImage: "arrow.clockwise", action: self.onRefreshSources)
                    .buttonStyle(.plain)
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.theme.palette.accentText)
                    .disabled(self.readiness.isCheckingSources)
                    .help("Rescan meeting apps and microphones.")
                    .accessibilityLabel("Refresh audio sources")
            }

            FluidManagementGroup(title: AppLocalization.text("Transcript language")) {
                MeetingAdaptiveSetupRow(
                    title: AppLocalization.text("Language"),
                    detail: Self.languageDetail(selected: self.settings.selectedSpeechModel, meeting: self.meetingModel, locale: self.locale)
                ) {
                    Menu {
                        Picker("Meeting language", selection: self.$draft.languageCode) {
                            ForEach(Self.languageOptions(modelID: self.meetingModel.rawValue, locale: self.locale), id: \.code) { language in
                                Text(language.name).tag(language.code)
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Text(Self.languageCodes(modelID: self.meetingModel.rawValue).contains(self.draft.languageCode)
                            ? Self.languageName(self.draft.languageCode, locale: self.locale)
                            : AppLocalization.text("Choose language…"))
                    }
                    .fluidDropdownStyle(fillsWidth: true)
                    .accessibilityLabel("Meeting transcript language")
                }
            }

            let processingMode = self.settings.meetingSpeakerProcessingMode(for: self.draft.mode)
            if let store = PichiMeetingProviderFactory.speakerModelStore(for: self.meetingModel.rawValue,
                speakerProcessingMode: processingMode) {
                MeetingModelSettingsSection(store: store, processingMode: processingMode,
                    onModelImported: self.onModelImported)
            }

            FluidManagementGroup(title: AppLocalization.text("My voice")) {
                MeetingOwnerVoiceSettingsContent(audioArbiter: self.appServices.meetingAudioActivityArbiter,
                    microphone: self.microphones.first { $0.id == self.draft.selectedMicrophoneID }?.identity)
            }

            if self.readiness.showMicrophoneSettingsAction || self.readiness.showScreenRecordingSettingsAction {
                FluidManagementGroup(title: AppLocalization.text("Permissions need attention")) {
                    Text("Allow the requested access in macOS Settings, then refresh your sources.")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.theme.palette.secondaryText)
                    FluidGlassControlGroup {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: self.theme.metrics.spacing.sm) { self.repairActions }
                            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) { self.repairActions }
                        }
                    }
                }
            }
        }
    }

    private var applicationSelection: Binding<String?> {
        Binding(
            get: { self.draft.usesAutomaticApplication ? nil : self.draft.selectedApplicationID },
            set: { id in
                self.draft.chooseApplication(self.applications.first { $0.id == id }?.identity)
            }
        )
    }

    private func applicationMenuEntry(title: String, id: String?) -> some View {
        MeetingApplicationMenuEntry(
            title: title,
            icon: self.applications.first(where: { $0.id == id })?.icon,
            selected: self.draft.applicationAudioScope == .selectedApplication && self.applicationSelection.wrappedValue == id,
            systemImage: id == nil ? "wand.and.stars" : "app"
        ) { self.applicationSelection.wrappedValue = id }
    }

    private var meetingApplications: [MeetingApplicationOption] {
        self.applications.pickerSections.usual
    }

    private var otherApplications: [MeetingApplicationOption] {
        self.applications.pickerSections.others
    }

    private var selectedApplicationName: String {
        if self.draft.applicationAudioScope == .systemAudio { return AppLocalization.text("System audio") }
        guard !self.draft.usesAutomaticApplication else { return AppLocalization.text("Automatic") }
        guard let selected = self.applications.first(where: { $0.id == self.draft.selectedApplicationID }) else {
            return AppLocalization.text("Source unavailable")
        }
        return self.applicationDisplayName(selected)
    }

    private func applicationDisplayName(_ option: MeetingApplicationOption) -> String {
        let name = option.identity.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        let bundleIdentifier = option.identity.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        if !bundleIdentifier.isEmpty { return bundleIdentifier }
        if let processID = option.identity.processID { return AppLocalization.format("Audio source (%d)", processID) }
        return AppLocalization.text("Audio source")
    }

    private var automationSettings: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            FluidManagementGroup(title: AppLocalization.text("Meeting location")) {
                MeetingLocationSettingsContent()
                Text(AppLocalization.text("Location changes apply immediately, including when you close without saving other settings."))
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            FluidManagementGroup(title: AppLocalization.text("Your preferences")) {
                VStack(spacing: 0) {
                    MeetingAdaptiveSetupRow(
                        title: AppLocalization.text("Keep recordings"),
                        detail: AppLocalization.text("Includes past meetings. Transcripts are always kept.")
                    ) {
                        Menu {
                            Picker("Keep audio", selection: self.$retentionPolicy) {
                                ForEach(MeetingAudioRetentionPolicy.allCases, id: \.self) { policy in
                                    Text(AppLocalization.text(policy.displayName)).tag(policy)
                                }
                            }
                            .pickerStyle(.inline)
                        } label: {
                            Text(AppLocalization.text(self.retentionPolicy.displayName))
                        }
                        .fluidDropdownStyle(fillsWidth: true)
                        .accessibilityLabel("Audio retention")
                    }

                    Divider()
                    MeetingAdaptiveSetupRow(
                        title: AppLocalization.text("Detect meetings automatically"),
                        detail: AppLocalization.text("Offer to record Zoom, Teams, and Webex meetings. Recording always starts with you."),
                        trailingSwitch: true
                    ) {
                        Toggle("Detect meetings automatically", isOn: self.$draft.autoDetectEnabled)
                            .labelsHidden()
                            .fluidSwitch()
                            .meetingHoverFeedback()
                            .accessibilityLabel("Detect meetings automatically")
                    }

                    Divider()
                    MeetingAdaptiveSetupRow(
                        title: AppLocalization.text("Sync microphone with call"),
                        detail: AppLocalization.text("In supported calls, muting or unmuting your microphone also pauses or resumes recording your voice. Applies to new recordings."),
                        trailingSwitch: true
                    ) {
                        Toggle(isOn: self.$draft.followCallMicrophone) {
                            Text(AppLocalization.text("Sync microphone with call"))
                        }
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .meetingHoverFeedback()
                        .accessibilityLabel(AppLocalization.text("Sync microphone with call"))
                        .accessibilityIdentifier("meeting.settings.follow-call-microphone")
                    }

                    if self.draft.autoDetectEnabled {
                        Divider()
                        MeetingAdaptiveSetupRow(
                            title: AppLocalization.text("Include browser meetings"),
                            detail: AppLocalization.text("Check the frontmost tab for supported meeting sites. Tab addresses are never stored or sent."),
                            trailingSwitch: true
                        ) {
                            Toggle("Include browser meetings", isOn: self.$draft.browserDetectionEnabled)
                                .labelsHidden()
                                .fluidSwitch()
                                .meetingHoverFeedback()
                                .accessibilityLabel("Also check browser tabs")
                        }
                    }
                }
            }

            if self.draft.autoDetectEnabled,
               self.appServices.meetingAutoDetectHealth == .zoomWindowTitleUnreadable
            {
                MeetingAdaptiveSetupRow(
                    title: AppLocalization.text("Zoom window access needs repair"),
                    detail: AppBrand.text("Screen Recording or Accessibility access is preventing FluidVoice from reading Zoom meeting windows. Recording has not started.")
                ) {
                    Button("Open Screen Recording Settings") {
                        self.onOpenScreenRecordingSettings()
                    }
                    .meetingGlassAction()
                }
            }

            if self.dismissalAdvisor.shouldSuggest {
                FluidManagementGroup(title: AppLocalization.text("Fewer interruptions")) {
                    Text("You’ve dismissed several meeting prompts recently. You can turn off detection and still record manually.")
                        .font(self.theme.typography.bodySmall)
                        .foregroundStyle(self.theme.palette.secondaryText)
                    FluidGlassControlGroup {
                        HStack(spacing: self.theme.metrics.spacing.sm) {
                            Button("Turn off detection") {
                                self.draft.autoDetectEnabled = false
                                self.draft.browserDetectionEnabled = false
                                self.dismissalAdvisor.shouldSuggest = false
                            }
                            .meetingGlassAction()
                            Button("Keep it on") {
                                self.dismissalAdvisor.shouldSuggest = false
                            }
                            .meetingGlassAction()
                        }
                    }
                }
            }

            Text(AppBrand.text("Expired audio is removed while FluidVoice is running."))
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
        }
    }

    private var integrationSettings: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            MeetingCalendarSettings()

            MeetingAgentIntegrations()

            Label("A meeting an agent reads is sent to that agent.", systemImage: "lock.fill")
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            if let saveHelp {
                Label(saveHelp, systemImage: "exclamationmark.circle")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.warning)
            }
            FluidGlassControlGroup {
                HStack(spacing: self.theme.metrics.spacing.md) {
                    Spacer(minLength: self.theme.metrics.spacing.md)
                    Button(action: self.onCancel) {
                        Text(AppLocalization.text(Self.dismissTitle(
                            isFirstSetup: self.isFirstSetup,
                            section: self.selectedSection,
                            hasUnsavedChanges: self.hasUnsavedChanges
                        ))).frame(minWidth: 72)
                    }
                    .meetingGlassAction()
                    .keyboardShortcut(.cancelAction)
                    Button(action: self.onSave) {
                        Text(self.isFirstSetup ? AppLocalization.text("Save setup") : AppLocalization.text("Save")).frame(minWidth: 72)
                    }
                    .meetingGlassAction(prominent: true)
                    .disabled(!self.canSave)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(.horizontal, self.theme.metrics.spacing.xxl)
        .padding(.vertical, self.theme.metrics.spacing.lg)
    }

    @ViewBuilder
    private var repairActions: some View {
        if self.readiness.showMicrophoneSettingsAction {
            Button("Microphone Settings", systemImage: "mic.fill", action: self.onOpenMicrophoneSettings)
                .meetingGlassAction()
        }
        if self.readiness.showScreenRecordingSettingsAction {
            Button(
                "Screen Recording Settings",
                systemImage: "rectangle.inset.filled.and.person.filled",
                action: self.onOpenScreenRecordingSettings
            )
            .meetingGlassAction()
        }
    }
}

private struct MeetingAdaptiveSetupRow<Content: View>: View {
    let title: String
    var detail: String?
    let trailingSwitch: Bool
    @ViewBuilder let content: Content

    @Environment(\.theme) private var theme

    init(
        title: String,
        detail: String? = nil,
        trailingSwitch: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.detail = detail
        self.trailingSwitch = trailingSwitch
        self.content = content()
    }

    var body: some View {
        Group {
            if self.trailingSwitch {
                HStack(alignment: .center, spacing: self.theme.metrics.spacing.lg) {
                    self.label.frame(maxWidth: .infinity, alignment: .leading)
                    self.content.fixedSize()
                }
            } else {
                HStack(alignment: .center, spacing: self.theme.metrics.spacing.xl) {
                    self.label.frame(maxWidth: .infinity, alignment: .leading)
                    self.content
                        .frame(width: 240, alignment: .trailing)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, self.theme.metrics.spacing.sm)
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            Text(self.title)
                .font(self.theme.typography.bodyStrong)
                .foregroundStyle(self.theme.palette.primaryText)
            if let detail {
                Text(detail)
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
