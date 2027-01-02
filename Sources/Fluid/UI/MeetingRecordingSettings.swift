import AppKit
import SwiftUI

enum MeetingSettingsSection: String {
    case recording = "Recording"
    case automation = "Automation & storage"
    case integrations = "Integrations"
}

struct MeetingRecordingSettings: View {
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
    let onSave: () -> Bool
    let onSaveRetentionOnly: (() -> Bool)?

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    /// The most recently loaded or saved recording preferences.
    @State private var openedDraft: MeetingTranscriptionSetupDraft
    @State private var openedRetentionPolicy: MeetingAudioRetentionPolicy
    @State private var pendingSave: Save?
    @State private var confirmingSave = false
    @State private var microphoneEdit: MicrophoneEdit?

    /// An explicit selection can also be "Choose microphone…" (nil).
    private struct MicrophoneEdit {
        let selectedID: String?
    }

    /// A confirmation covers only the exact proposal presented to this editor.
    private struct Save: Identifiable {
        let id = UUID()
        let draft: MeetingTranscriptionSetupDraft
        let current: MeetingAudioRetentionPolicy
        let proposed: MeetingAudioRetentionPolicy
        let retentionOnly: Bool
    }

    /// The caller owns the recording preferences and applies changes when saved.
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
        onSave: @escaping () -> Bool,
        onSaveRetentionOnly: (() -> Bool)? = nil,
        onModelImported: @escaping @MainActor () -> Void = {}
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
        self.onSaveRetentionOnly = onSaveRetentionOnly
        self._openedDraft = State(initialValue: draft.wrappedValue)
        self._openedRetentionPolicy = State(initialValue: retentionPolicy.wrappedValue)
    }

    /// Reopening the app or unplugging a mic refreshes the resolved source IDs.
    /// Only the pickers express an intent to change those settings.
    private var hasSetupChanges: Bool {
        guard self.microphoneEdit == nil else { return true }
        var opened = self.openedDraft
        opened.adoptMicrophone(of: self.draft)
        if !self.draft.applicationSelectionWasEdited { opened.selectedApplicationID = self.draft.selectedApplicationID }
        return self.draft != opened
    }

    private var hasUnsavedChanges: Bool {
        self.hasSetupChanges || self.retentionPolicy != self.openedRetentionPolicy
    }

    static func showsSaveActions(isFirstSetup: Bool, hasUnsavedChanges: Bool) -> Bool {
        hasUnsavedChanges || isFirstSetup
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

    private var retentionOnly: Bool {
        self.onSaveRetentionOnly != nil && !self.hasSetupChanges && self.retentionPolicy != self.openedRetentionPolicy
    }

    private var selectedMicrophone: MeetingMicrophoneOption? {
        // A refreshed fallback cannot stand in for a device the user explicitly picked.
        if let microphoneEdit, microphoneEdit.selectedID != self.draft.selectedMicrophoneID { return nil }
        return self.microphones.first { $0.id == self.draft.selectedMicrophoneID }
    }

    private var canSave: Bool {
        if self.retentionOnly { return true }
        guard Self.languageCodes(modelID: self.meetingModel.rawValue).contains(self.draft.languageCode) else { return false }
        guard self.selectedMicrophone != nil else { return false }
        return self.draft.mode == .inRoom
            || self.draft.applicationAudioScope == .systemAudio
            || self.draft.usesAutomaticApplication
            || self.applications.contains { $0.id == self.draft.selectedApplicationID }
    }

    private var saveHelp: String? {
        guard !self.canSave else { return nil }
        if self.selectedMicrophone == nil {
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
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            self.sectionHeading(.recording)
            self.recordingSettings
            self.sectionHeading(.automation)
            self.automationSettings
            if Self.showsSaveActions(isFirstSetup: self.isFirstSetup, hasUnsavedChanges: self.hasUnsavedChanges) {
                self.settingsActions
            }
            self.sectionHeading(.integrations)
                .settingsSearchTarget(.meetingIntegrations)
            self.integrationSettings
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { self.adoptSupportedLanguage() }
        .onChange(of: self.settings.selectedSpeechModel) { _, _ in self.adoptSupportedLanguage() }
        .onChange(of: self.settings.meetingAudioRetentionPolicy) { _, current in
            self.cancelConfirmation()
            self.openedRetentionPolicy = current
            self.retentionPolicy = current
        }
        .onChange(of: self.draft) { _, _ in self.cancelConfirmation() }
        .onChange(of: self.retentionPolicy) { _, _ in self.cancelConfirmation() }
        .onDisappear { self.cancelConfirmation() }
        .alert(
            self.pendingSave?.proposed.changeConfirmationTitle ?? "",
            isPresented: self.$confirmingSave,
            presenting: self.pendingSave
        ) { proposal in
            Button(AppLocalization.text("Cancel"), role: .cancel) { self.cancelConfirmation() }
            Button(AppLocalization.text("Change"), role: .destructive) {
                guard self.pendingSave?.id == proposal.id else { return }
                self.cancelConfirmation()
                self.commit(proposal)
            }
        } message: { proposal in
            Text(proposal.proposed.changeConfirmationMessage)
        }
    }

    private func sectionHeading(_ section: MeetingSettingsSection) -> some View {
        Text(AppLocalization.text(section.rawValue))
            .fluidText(.groupTitle)
            .accessibilityAddTraits(.isHeader)
    }

    private var proposedSave: Save {
        Save(
            draft: self.draft,
            current: self.settings.meetingAudioRetentionPolicy,
            proposed: self.retentionPolicy,
            retentionOnly: self.retentionOnly
        )
    }

    private func cancelConfirmation() {
        self.confirmingSave = false
        self.pendingSave = nil
    }

    private func commit(_ proposal: Save) {
        guard self.canSave, proposal.draft == self.draft, proposal.retentionOnly == self.retentionOnly,
              proposal.current == self.settings.meetingAudioRetentionPolicy, proposal.proposed == self.retentionPolicy else { return }
        let saved = proposal.retentionOnly ? self.onSaveRetentionOnly?() == true : self.onSave()
        guard saved else { return }
        self.microphoneEdit = nil
        self.openedDraft = self.draft
        self.openedRetentionPolicy = self.retentionPolicy
    }

    private var settingsActions: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            if let saveHelp {
                Text(saveHelp)
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Spacer(minLength: 0)
                if self.hasUnsavedChanges {
                    Button("Cancel") {
                        self.onCancel()
                        self.microphoneEdit = nil
                        self.openedDraft = self.draft
                        self.openedRetentionPolicy = self.retentionPolicy
                        self.adoptSupportedLanguage()
                    }
                    .fluidAction()
                }
                Button(self.isFirstSetup && !self.retentionOnly ? "Save setup" : "Save") {
                    guard self.canSave else { return }
                    let proposal = self.proposedSave
                    if proposal.current.requiresConfirmation(to: proposal.proposed) {
                        self.pendingSave = proposal
                        self.confirmingSave = true
                    } else {
                        self.commit(proposal)
                    }
                }
                .fluidAction(.primary)
                .accessibilityIdentifier("meeting.settings.save")
                .disabled(!self.canSave)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var recordingSettings: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            DocumentationButton(topic: .meetingAudio)
                .buttonStyle(.link)
            VStack(alignment: .leading, spacing: 0) {
                FluidGroupHeader(title: "Audio sources") {
                    Button(action: self.onRefreshSources) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .fluidAction(size: .icon, quiet: true)
                    .disabled(self.readiness.isCheckingSources)
                    .accessibilityLabel("Refresh audio sources")
                    .accessibilityValue(self.readiness.isCheckingSources ? "Refreshing" : "")
                    .help("Rescan meeting apps and microphones.")
                }
                MeetingSettingsGroup {
                    VStack(spacing: 0) {
                        MeetingAdaptiveSetupRow(
                            title: "Meeting type",
                            detail: self.draft.mode == .onlineCall ? "Meeting app and microphone." : "Microphone only."
                        ) {
                            Menu {
                                Picker("Meeting type", selection: self.$draft.mode) {
                                    Text("Online call").tag(MeetingCaptureMode.onlineCall)
                                    Text("In-room").tag(MeetingCaptureMode.inRoom)
                                }
                                .pickerStyle(.inline)
                            } label: {
                                Text(AppLocalization.text(self.draft.mode == .onlineCall ? "Online call" : "In-room"))
                            }
                            .fluidDropdownStyle(fillsWidth: true)
                            .accessibilityLabel("Default meeting type")
                        }
                        .onChange(of: self.draft.mode) { _, _ in
                            self.draft.applicationSelectionWasEdited = true
                        }

                        if self.draft.mode == .onlineCall {
                            FluidHairline()
                            MeetingAdaptiveSetupRow(
                                title: "Meeting audio",
                                detail: "System audio includes apps opened during recording."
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

                        FluidHairline()
                        MeetingAdaptiveSetupRow(
                            title: "Microphone",
                            detail: "Capture your side of the conversation."
                        ) {
                            Menu {
                                Picker("Microphone", selection: self.microphoneSelection) {
                                    Text("Choose microphone…").tag(String?.none)
                                    ForEach(self.microphones) { option in
                                        Text(option.identity.displayName).tag(Optional(option.id))
                                    }
                                }
                                .pickerStyle(.inline)
                            } label: {
                                Text(self.selectedMicrophone?.identity.displayName ?? AppLocalization.text("Choose microphone…"))
                            }
                            .fluidDropdownStyle(fillsWidth: true)
                            .accessibilityLabel("Default meeting microphone")
                        }
                    }
                }
            }

            MeetingSettingsGroup(title: "Transcript language") {
                MeetingAdaptiveSetupRow(
                    title: "Language",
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
            if let store = PichiMeetingProviderFactory.speakerModelStore(
                for: self.meetingModel.rawValue,
                speakerProcessingMode: processingMode
            ) {
                MeetingModelSettingsSection(store: store, processingMode: processingMode, onModelImported: self.onModelImported)
            }

            MeetingSettingsGroup(title: "My voice") {
                MeetingOwnerVoiceSettingsContent(
                    audioArbiter: self.appServices.meetingAudioActivityArbiter,
                    microphone: self.selectedMicrophone?.identity
                )
            }

            if let issue = self.readiness.repairIssue, issue != .connectMicrophone, issue != .chooseMicrophone {
                MeetingSettingsGroup(title: "Permissions need attention") {
                    Text(issue.message)
                        .fluidText(.body)
                        .foregroundStyle(self.theme.look.secondaryText)
                    self.repairActions
                }
            }
        }
    }

    private var microphoneSelection: Binding<String?> {
        Binding(
            get: { self.selectedMicrophone?.id },
            set: { id in
                self.microphoneEdit = id == self.openedDraft.selectedMicrophoneID ? nil : MicrophoneEdit(selectedID: id)
                self.draft.chooseMicrophone(self.microphones.first { $0.id == id }?.identity)
            }
        )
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
            MeetingSettingsGroup(title: "Meeting location") {
                MeetingLocationSettingsContent()
                Text("Location changes apply immediately, without saving.")
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            MeetingSettingsGroup(title: "Window video") {
                MeetingVideoStorageSettings()
            }

            MeetingSettingsGroup(title: "Your preferences") {
                VStack(spacing: 0) {
                    MeetingAdaptiveSetupRow(
                        title: "Keep audio",
                        detail: "Includes past meetings. Video and transcripts are kept separately."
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

                    FluidHairline()
                    MeetingAdaptiveSetupRow(
                        title: "Detect meetings automatically",
                        detail: "Offer to record Zoom, Teams, and Webex meetings. Recording always starts with you.",
                        trailingSwitch: true
                    ) {
                        Toggle("Detect meetings automatically", isOn: self.$draft.autoDetectEnabled)
                            .fluidSettingsSwitch()
                            .accessibilityLabel("Detect meetings automatically")
                    }

                    FluidHairline()
                    MeetingAdaptiveSetupRow(
                        title: "Sync microphone with call",
                        detail: "In supported calls, muting or unmuting your microphone also pauses or resumes recording your voice. Applies to new recordings.",
                        trailingSwitch: true
                    ) {
                        Toggle("Sync microphone with call", isOn: self.$draft.followCallMicrophone)
                            .fluidSettingsSwitch()
                            .accessibilityLabel("Sync microphone with call")
                            .accessibilityIdentifier("meeting.settings.follow-call-microphone")
                    }

                    if self.draft.followCallMicrophone {
                        FluidHairline()
                        MeetingAdaptiveSetupRow(
                            title: "Use names from call tiles",
                            detail: "Match voices to tiles in Zoom, Google Meet and Telemost. Zoom window images are checked in memory only. Matched names are saved in the transcript.",
                            trailingSwitch: true
                        ) {
                            Toggle("Use names from call tiles", isOn: self.$draft.useCallSpeakerNames)
                                .fluidSettingsSwitch()
                                .accessibilityIdentifier("meeting.settings.call-speaker-names")
                        }
                        if self.draft.useCallSpeakerNames {
                            FluidHairline()
                            MeetingAdaptiveSetupRow(title: "Your name in calls", detail: "The name other people see for you. It helps tell you apart when the call does not mark your tile, and stays on this Mac. Separate several names with a semicolon.") {
                                FluidTextField("Name in the call", text: self.$draft.callOwnNames)
                                    .accessibilityIdentifier("meeting.settings.call-own-names")
                            }
                        }
                    }

                    if self.draft.autoDetectEnabled {
                        FluidHairline()
                        MeetingAdaptiveSetupRow(
                            title: "Include browser meetings",
                            detail: "Check the frontmost tab for supported meeting sites. Tab addresses are never stored or sent.",
                            trailingSwitch: true
                        ) {
                            Toggle("Include browser meetings", isOn: self.$draft.browserDetectionEnabled)
                                .fluidSettingsSwitch()
                                .accessibilityLabel("Also check browser tabs")
                        }
                    }
                }
            }

            if self.draft.autoDetectEnabled,
               self.appServices.meetingAutoDetectHealth == .zoomWindowTitleUnreadable
            {
                MeetingAdaptiveSetupRow(
                    title: "Zoom window access needs repair",
                    detail: "Screen Recording or Accessibility access is preventing FluidVoice from reading Zoom meeting windows. Recording has not started."
                ) {
                    Button("Open Screen Recording Settings") {
                        self.onOpenScreenRecordingSettings()
                    }
                    .fluidAction()
                }
            }

            if self.dismissalAdvisor.shouldSuggest {
                MeetingSettingsGroup(title: "Fewer interruptions") {
                    Text("You’ve dismissed several meeting prompts recently. You can turn off detection and still record manually.")
                        .fluidText(.body)
                        .foregroundStyle(self.theme.look.secondaryText)
                    FluidGlassControlGroup {
                        HStack(spacing: self.theme.metrics.spacing.sm) {
                            Button("Turn off detection") {
                                self.draft.autoDetectEnabled = false
                                self.draft.browserDetectionEnabled = false
                                self.dismissalAdvisor.shouldSuggest = false
                            }
                            .fluidAction()
                            Button("Keep it on") {
                                self.dismissalAdvisor.shouldSuggest = false
                            }
                            .fluidAction()
                        }
                    }
                }
            }

            Text(AppBrand.text("Expired audio is removed while FluidVoice is running."))
                .fluidText(.label)
                .foregroundStyle(self.theme.look.secondaryText)
        }
    }

    private var integrationSettings: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            MeetingBrowserSettings()
            MeetingCalendarSettings()
            if MeetingExporter.shared.offersDestinations { MeetingExportSettings() }
        }
    }

    @ViewBuilder
    private var repairActions: some View {
        switch self.readiness.repairIssue {
        case .requestMicrophone:
            Button("Allow microphone access", systemImage: "mic.fill", action: self.onRefreshSources)
                .fluidAction()
                .accessibilityIdentifier("meeting.settings.request-microphone")
        case .microphoneSettings:
            Button("Microphone Settings", systemImage: "mic.fill", action: self.onOpenMicrophoneSettings)
                .fluidAction()
                .accessibilityIdentifier("meeting.settings.microphone")
        case .screenSettings:
            Button(
                "Screen Recording Settings",
                systemImage: "rectangle.inset.filled.and.person.filled",
                action: self.onOpenScreenRecordingSettings
            )
            .fluidAction()
            .accessibilityIdentifier("meeting.settings.screen")
        default:
            EmptyView()
        }
    }
}

struct MeetingAdaptiveSetupRow<Content: View>: View {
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
            BrandCopyText(self.title)
                .fluidText(.rowTitle)
                .foregroundStyle(self.theme.look.text)
            if let detail {
                BrandCopyText(detail)
                    .fluidText(.label)
                    .foregroundStyle(self.theme.look.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A titled card of meeting settings on the shared look.
private struct MeetingSettingsGroup<Content: View>: View {
    @Environment(\.theme) private var theme
    var title: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        FluidSettingsGroup(title: self.title, separated: false) {
            FluidSettingsBlock {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg, content: self.content)
            }
        }
    }
}
