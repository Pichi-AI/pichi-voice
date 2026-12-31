import SwiftUI
import UniformTypeIdentifiers

/// Settings routes belong to the Settings stack, rather than to the selected app section.
enum MobileSettingsDestination: Hashable {
    case recording, participants, models, dictionary, privacy, connectedApps, account, kiosk, about, licenses
    case words(MobileWordList)
}

/// The mobile subset keeps the desktop destinations and their existing preference owner.
/// Each destination has its own symbol and a one-line summary of what it contains; the two
/// app-wide pickers stay on the root instead of behind a separate General page.
struct MobileSettingsRoot: View {
    @ObservedObject var accountSession: AccountSessionService = AppServices.shared.accountSession
    var accountInteraction: MobileAccountInteraction? = nil
    var cloudPublication: PichiCloudPublicationService? = nil
    var cloudInteraction: MobileCloudInteraction? = nil
    @ObservedObject var asr: ASRService
    let privacy: PichiTranscriptPrivacyService
    let microphones: [MeetingMicrophoneIdentity]
    @ObservedObject var required: MobileRequiredResources
    @ObservedObject var privacyActivation: MobilePrivacyActivation
    let publications: MobilePrivatePublicationTasks
    /// Setup replaces the meeting interface, so it is offered only while no meeting, export or
    /// model operation is running.
    let canReplaySetup: Bool
    let reportError: (Error) -> Void
    /// Opens a further page. The path belongs to the owner of the navigation, so an open page outlives a new layout.
    let open: (MobileSettingsDestination) -> Void
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var privateProfile = PrivateProfileService.shared
    @Environment(\.theme) private var theme

    var body: some View {
        List {
            if accountSession.isConfigured {
                Section {
                    NavigationLink(value: MobileSettingsDestination.account) {
                        MobileSettingsRowLabel(AppLocalization.text("account.title", defaultValue: "Account"),
                                               systemImage: "person.crop.circle.fill")
                    }.accessibilityIdentifier("settings.account")
                }
            }
            if privateProfile.isPrivateDataVisible {
                Section {
                    NavigationLink(value: MobileSettingsDestination.recording) {
                        MobileSettingsRowLabel(AppLocalization.text("Recording"),
                            summary: AppLocalization.text("Microphone, language and location"), systemImage: "mic.fill")
                    }.accessibilityIdentifier("settings.recording")
                    NavigationLink(value: MobileSettingsDestination.participants) {
                        MobileSettingsRowLabel(AppLocalization.text("Participants"),
                            summary: AppLocalization.text("Speaker labels and your voice"), systemImage: "person.wave.2.fill")
                    }.accessibilityIdentifier("settings.participants")
                    NavigationLink(value: MobileSettingsDestination.models) {
                        LabeledContent {
                            modelAttention
                        } label: {
                            MobileSettingsRowLabel(AppLocalization.text("Voice Engine"),
                                summary: settings.selectedSpeechModel.displayName, systemImage: "waveform")
                        }
                    }.accessibilityIdentifier("settings.models")
                    NavigationLink(value: MobileSettingsDestination.dictionary) {
                        MobileSettingsRowLabel(AppLocalization.text("Dictionary"),
                            summary: AppLocalization.text("dictionary.summary"), systemImage: "character.book.closed.fill")
                    }.accessibilityIdentifier("settings.dictionary")
                    NavigationLink(value: MobileSettingsDestination.privacy) {
                        LabeledContent {
                            privacyAttention
                        } label: {
                            MobileSettingsRowLabel(AppLocalization.text("Privacy"),
                                summary: AppLocalization.text("Audio storage, cleanup and encryption"), systemImage: "hand.raised.fill")
                        }
                    }.accessibilityIdentifier("settings.privacy")
                    if AppServices.shared.localAPI != nil {
                        NavigationLink(value: MobileSettingsDestination.connectedApps) {
                            MobileSettingsRowLabel(AppLocalization.text("localAPI.settings.title", defaultValue: "Connected apps"),
                                summary: AppLocalization.text("localAPI.settings.summary", defaultValue: "Apps that read live transcripts"),
                                systemImage: "link")
                        }.accessibilityIdentifier("settings.connectedApps")
                    }
                }
                Section {
                    Picker(selection: $settings.interfaceLanguage) {
                        ForEach(PichiInterfaceLanguage.allCases) { Text($0.displayName).tag($0) }
                    } label: {
                        MobileSettingsRowLabel(AppLocalization.text("Interface language"), systemImage: "globe")
                    }.accessibilityIdentifier("settings.interfaceLanguage")
                    Picker(selection: $settings.themePreference) {
                        ForEach(SettingsStore.ThemePreference.allCases) { item in
                            Text(AppLocalization.text(item.displayName)).tag(item)
                        }
                    } label: {
                        MobileSettingsRowLabel(AppLocalization.text("Appearance"), systemImage: "circle.lefthalf.filled")
                    }.accessibilityIdentifier("settings.appearance")
                }
                Section {
                    NavigationLink(value: MobileSettingsDestination.kiosk) {
                        MobileSettingsRowLabel(AppLocalization.text("Restricted mode"),
                            summary: AppLocalization.text("Recording only, full access with a password"), systemImage: "lock.fill")
                    }.accessibilityIdentifier("settings.kiosk")
                }
            }
            Section {
                NavigationLink(value: MobileSettingsDestination.about) {
                    MobileSettingsRowLabel(AppLocalization.text("about.title"),
                        summary: AppLocalization.format("Version %@", MobileAppDetails.current.version), systemImage: "info.circle.fill")
                }
                .accessibilityIdentifier("settings.about")
            }
        }.listStyle(.insetGrouped).mobileSettingsPage().accessibilityIdentifier("settings.root")
            .navigationDestination(for: MobileSettingsDestination.self) { destination in
                if destination == .account {
                    MobileAccountSettings(session: accountSession, interaction: accountInteraction,
                        cloudPublication: cloudPublication, cloudInteraction: cloudInteraction,
                        privacyActivation: privacyActivation)
                } else if destination == .about {
                    MobileAboutSettings(canReplaySetup: canReplaySetup)
                } else if destination == .licenses {
                    MobileLicensesSettings()
                } else if !privateProfile.isPrivateDataVisible {
                    Text(AppLocalization.text("account.profile.unavailable"))
                } else {
                    switch destination {
                    case .account, .about, .licenses: EmptyView()
                    case .recording: MobileRecordingSettings(microphones: microphones)
                    case .participants:
                        MobileParticipantSettings(required: required,
                            microphone: microphones.first { $0.coreAudioUID == settings.meetingRecordingDefaults.microphoneCoreAudioUID })
                    case .models: MobileVoiceEngineSettings(asr: asr, reportError: reportError)
                    case .dictionary: MobileWordDictionarySettings { open(.words($0)) }
                    case let .words(list): MobileWordListPage(list: list)
                    case .privacy:
                        MobilePrivacySettings(
                            activation: privacyActivation,
                            accountSession: accountSession,
                            publications: publications,
                            cloudPublication: cloudPublication,
                            cloudInteraction: cloudInteraction
                        )
                    case .connectedApps:
                        if let bridge = AppServices.shared.localAPI { MobileLocalAPISettings(bridge: bridge) }
                    case .kiosk:
                        MobileKioskSettings(access: .shared,
                            canEnable: canReplaySetup && !privateProfile.isTransitioning
                                && !required.isPreparing && !privacyActivation.isPreparing)
                    }
                }
            }
    }

    /// The page of the models explains it and offers the quicker one.
    @ViewBuilder private var modelAttention: some View {
        if MobileSpeechModelAdvice.quickerModel(settings: settings, available: asr.availableMeetingModels) != nil {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(theme.palette.warning)
                .accessibilityLabel(AppLocalization.format("%@ is too slow for this device", settings.selectedSpeechModel.displayName))
        }
    }

    /// Only states that need attention appear beside Privacy; its page shows the full status.
    @ViewBuilder private var privacyAttention: some View {
        switch privacyActivation.state {
        case .enabling: ProgressView().controlSize(.small)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(theme.palette.warning)
                .accessibilityLabel(AppLocalization.text("Data cleanup is not active"))
        case .active, .off: EmptyView()
        }
    }
}

/// One label for every Settings row: a distinct symbol on the accent tile, the title and an
/// optional one-line summary of the destination. Separators start at the title, as in iOS Settings.
struct MobileSettingsRowLabel: View {
    let title: String
    var summary: String?
    let systemImage: String
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @ScaledMetric(relativeTo: .body) private var tileSize: CGFloat = 30

    init(_ title: String, summary: String? = nil, systemImage: String) {
        self.title = title; self.summary = summary; self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: theme.metrics.spacing.md) {
            Image(systemName: systemImage)
                .font(theme.typography.bodySmallStrong)
                .foregroundStyle(theme.palette.accentForeground)
                .frame(width: tileSize, height: tileSize)
                .background(theme.palette.accent, in: RoundedRectangle(cornerRadius: theme.metrics.corners.sm, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(theme.typography.body).foregroundStyle(theme.palette.primaryText)
                if let summary {
                    Text(summary).font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .padding(.vertical, theme.metrics.spacing.xs)
        .opacity(isEnabled ? 1 : 0.5)
    }
}

/// Explanations live below their group, in the native footer position, instead of inside rows.
struct MobileSettingsFooter: View {
    let paragraphs: [String]
    @Environment(\.theme) private var theme

    init(_ paragraphs: String...) { self.paragraphs = paragraphs }
    init(_ paragraphs: [String]) { self.paragraphs = paragraphs }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.sm) {
            ForEach(paragraphs, id: \.self) { Text($0) }
        }
        .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
    }
}

extension View {
    /// Settings pages keep a readable width in a wide iPad detail column, and their buttons are
    /// action rows: the app-wide outlined style would draw a box inside each grouped row.
    func mobileSettingsPage() -> some View { mobileReadableColumn().buttonStyle(MobileSettingsActionRowStyle()) }

    /// A list keeps a readable, centered width in a wide iPad detail column.
    func mobileReadableColumn() -> some View { modifier(MobileSettingsColumn()) }
}

/// A grouped-row action reads as one: accent text, the outlined style's readable red for a
/// destructive role, and the secondary color while unavailable. The native automatic style keeps
/// the whole row as its touch target and highlight. Replay onboarding keeps its own native row.
private struct MobileSettingsActionRowStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: PrimitiveButtonStyleConfiguration
        @Environment(\.theme) private var theme
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            Button(configuration)
                .buttonStyle(.automatic)
                .foregroundStyle(!isEnabled ? theme.palette.secondaryText
                    : configuration.role == .destructive ? theme.palette.readableText(.red) : theme.palette.accentText)
        }
    }
}

private struct MobileSettingsColumn: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var frameWidth: CGFloat = 0
    /// Includes the grouped list's own row inset on each side.
    private let readableWidth: CGFloat = 760

    func body(content: Content) -> some View {
        // Extra safe area keeps the native insets, scrolling across the full width and a floating
        // sidebar's own inset. The list keeps its identity, so its modifiers stay where they are.
        content
            .safeAreaPadding(.horizontal, horizontalSizeClass == .regular ? max(0, (frameWidth - readableWidth) / 2) : 0)
            .background {
                // The visible width inside the column's own safe area. The background is outside
                // the padded content, so the added padding cannot feed back into it.
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { frameWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in frameWidth = width }
                }
            }
    }
}

/// Configure the next recording through the main Settings navigation.
struct MobileRecordingSettings: View {
    let microphones: [MeetingMicrophoneIdentity]
    @ObservedObject private var settings = SettingsStore.shared

    private var selectedMicrophone: Binding<String> {
        Binding(get: { settings.meetingRecordingDefaults.microphoneCoreAudioUID ?? "" }, set: { selected in
            var value = settings.meetingRecordingDefaults
            value.isConfigured = true; value.mode = .inRoom
            let mic = microphones.first { $0.coreAudioUID == selected }
            value.microphoneCoreAudioUID = mic?.coreAudioUID
            value.microphoneCaptureDeviceID = mic?.captureDeviceID
            value.microphoneRole = .shared
            settings.meetingRecordingDefaults = value
        })
    }
    private var supportedLanguages: [String] { Self.supportedLanguages(settings: settings) }
    private var selectedLanguage: Binding<String> {
        Binding(get: { Self.effectiveLanguageCode(settings: settings) }, set: { code in
            var value = settings.meetingRecordingDefaults
            value.isConfigured = true; value.mode = .inRoom; value.languageCode = code
            settings.meetingRecordingDefaults = value
        })
    }

    private static func supportedLanguages(settings: SettingsStore) -> [String] {
        (PichiMeetingProviderFactory.registeredLanguageCodes(for: settings.selectedSpeechModel.rawValue) ?? []).sorted()
    }

    static func disconnectedMicrophone(saved: String, connected: [MeetingMicrophoneIdentity]) -> String? {
        saved.isEmpty || connected.contains { ($0.coreAudioUID ?? $0.captureDeviceID) == saved } ? nil : saved
    }

    /// The saved language when the selected model supports it, otherwise the model's default.
    private static func effectiveLanguageCode(settings: SettingsStore) -> String {
        settings.meetingRecordingDefaults.languageCode.flatMap { supportedLanguages(settings: settings).contains($0) ? $0 : nil }
            ?? PichiMeetingProviderFactory.defaultLanguageCode(for: settings.selectedSpeechModel.rawValue) ?? "auto"
    }

    /// Language names start with a capital letter, like the interface language on the root.
    private static func languageName(_ code: String) -> String {
        guard code != "auto" else { return AppLocalization.text("Automatic") }
        let name = AppLocalization.locale.localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased(with: AppLocalization.locale) + name.dropFirst()
    }

    var body: some View {
        Form {
            Section {
                Picker(AppLocalization.text("Microphone"), selection: selectedMicrophone) {
                    Text(AppLocalization.text("System Default")).tag("")
                    ForEach(microphones, id: \.captureDeviceID) { microphone in
                        Text(microphone.displayName).tag(microphone.coreAudioUID ?? microphone.captureDeviceID)
                    }
                    // The saved choice stays until the person changes it, so the row says why Start fails.
                    if let missing = Self.disconnectedMicrophone(saved: selectedMicrophone.wrappedValue, connected: microphones) {
                        Text(AppLocalization.text("Microphone unavailable")).tag(missing)
                    }
                }.accessibilityIdentifier("recording.microphone")
                Picker(AppLocalization.text("Transcript language"), selection: selectedLanguage) {
                    ForEach(supportedLanguages, id: \.self) { code in
                        Text(Self.languageName(code)).tag(code)
                    }
                }.accessibilityIdentifier("recording.language")
            }
            Section {
                MeetingLocationSettingsContent(asFormRows: true)
            } header: {
                Text(AppLocalization.text("Recording location"))
            } footer: {
                MobileSettingsFooter(MeetingLocationExplanation.paragraphs)
            }
        }.mobileSettingsPage().navigationTitle(AppLocalization.text("Recording"))
            .accessibilityIdentifier("settings.recording.detail")
    }
}

/// Automatic speaker labels and the owner's voice profile, which labels matching speech as You.
private struct MobileParticipantSettings: View {
    @ObservedObject var required: MobileRequiredResources
    let microphone: MeetingMicrophoneIdentity?

    var body: some View {
        Form {
            Section {
                MobileRequiredResourcesStatus(resources: required)
            } header: {
                Text(AppLocalization.text("Speaker labels"))
            } footer: {
                MobileSettingsFooter(AppLocalization.text("Speaker labels appear automatically while you record. Short or overlapping speech can be uncertain. You can correct participant names later."),
                    AppLocalization.text("Text and participant labels update in fragments. A delay is normal while enough speech is collected."))
            }
            Section(AppLocalization.text("My voice")) {
                MeetingOwnerVoiceSettingsContent(audioArbiter: AppServices.shared.meetingAudioActivityArbiter,
                    microphone: microphone)
            }
        }.mobileSettingsPage().navigationTitle(AppLocalization.text("Participants"))
            .accessibilityIdentifier("settings.participants.detail")
    }
}

/// A quicker speech model for a device on which the selected one falls behind the speech. This is an
/// offer: nothing changes the person's model but their own tap.
@MainActor
enum MobileSpeechModelAdvice {
    static func quickerModel(settings: SettingsStore, available: @autoclosure () -> [SettingsStore.SpeechModel],
                             speed: MeetingRecognizerSpeed = .shared) -> SettingsStore.SpeechModel? {
        let selected = settings.selectedSpeechModel, quicker = SettingsStore.SpeechModel.defaultModel
        guard selected != quicker, speed.speed(of: selected.rawValue) == .slow, speed.speed(of: quicker.rawValue) != .slow,
              available().contains(quicker) else { return nil }
        // Without a chosen language people speak the language of their interface.
        let saved = settings.meetingRecordingDefaults.languageCode.flatMap { $0 == "auto" ? nil : $0 }
        let language = saved ?? AppLocalization.language.rawValue
        return PichiMeetingProviderFactory.registeredLanguageCodes(for: quicker.rawValue)?.contains(language) == true ? quicker : nil
    }
}

struct MobileVoiceEngineSettings: View {
    @ObservedObject var asr: ASRService
    let reportError: (Error) -> Void
    @ObservedObject var settings = SettingsStore.shared
    var speed = MeetingRecognizerSpeed.shared
    @Environment(\.theme) private var theme
    @State private var installed: Set<String> = []
    @State private var importing: SettingsStore.SpeechModel?
    @State private var fileImporter = false
    @State private var activatingModelID: String?
    @State private var pendingDeletion: SettingsStore.SpeechModel?

    var body: some View {
        List {
            if let quicker = MobileSpeechModelAdvice.quickerModel(settings: settings, available: asr.availableMeetingModels, speed: speed) {
                advice(quicker)
            }
            ForEach(asr.availableMeetingModels, id: \.rawValue) { model in
                // Each action is its own row: a native full-width target that cannot trigger its neighbours.
                Section {
                    summary(of: model)
                    MobileModelDetails(modelID: model.id)
                    actions(for: model)
                }
            }
        }.mobileSettingsPage().navigationTitle(AppLocalization.text("Voice Engine"))
            .fileImporter(isPresented: $fileImporter, allowedContentTypes: [.folder]) { result in
                guard let model = importing else { return }
                switch result {
                case .failure(let error): reportError(error)
                case .success(let url):
                    Task {
                        let access = url.startAccessingSecurityScopedResource()
                        defer { if access { url.stopAccessingSecurityScopedResource() } }
                        do { try await asr.importModel(model, from: url); await refresh() } catch { reportError(error) }
                    }
                }
            }
            // A download can end after its page was closed and opened again.
            .task(id: asr.downloadingModelId) { await refresh() }.accessibilityIdentifier("settings.models.detail")
    }

    private func advice(_ quicker: SettingsStore.SpeechModel) -> some View {
        Section {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                Label(AppLocalization.format("%@ is too slow for this device", settings.selectedSpeechModel.displayName),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(theme.typography.bodyStrong)
                    .foregroundStyle(theme.palette.readableText(theme.palette.warning))
                Text(AppLocalization.format("Text appears late, and a recording is ready long after Stop. %@ is made for Russian speech and needs much less work.", quicker.displayName))
                    .font(theme.typography.bodySmall)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, theme.metrics.spacing.xs)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("model.advice")
            if installed.contains(quicker.id) {
                activation(of: quicker, title: AppLocalization.format("Switch to %@", quicker.displayName))
                    .accessibilityIdentifier("model.advice.activate")
            }
        }
    }

    private func activation(of model: SettingsStore.SpeechModel, title: String) -> some View {
        Button {
            activatingModelID = model.id
            Task { @MainActor in
                defer { activatingModelID = nil }
                do { try await asr.activateModel(model); await refresh() }
                catch { reportError(error) }
            }
        } label: {
            if activatingModelID == model.id { ProgressView() }
            else { Text(title) }
        }.disabled(asr.activeExclusiveActivity != nil || activatingModelID != nil)
    }

    private func summary(of model: SettingsStore.SpeechModel) -> some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.displayName).font(theme.typography.sectionTitle)
                Spacer()
                if settings.selectedSpeechModel == model {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.palette.accentText)
                        .accessibilityLabel(AppLocalization.text("Selected"))
                }
            }
            Text(AppLocalization.text(model.cardDescription)).font(theme.typography.bodySmall)
            if let creditLine = model.creditLine {
                Text(AppLocalization.text(creditLine)).font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
            }
            Text(verbatim: AppLocalization.text(model.languageSupport) + " · " + model.downloadSize)
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
            if let processor = model.libraryMetadata?.processor {
                Text(AppLocalization.text(processor))
                    .font(theme.typography.captionStrong).foregroundStyle(theme.palette.accentText)
                    .accessibilityIdentifier("model.computePreference.\(model.id)")
            }
            if let execution = asr.executionStatus(for: model) {
                Label(AppLocalization.format("Configured execution: %@", AppLocalization.text(execution.backend.label)), systemImage: "cpu")
                    .font(theme.typography.captionStrong).foregroundStyle(theme.palette.secondaryText)
                    .accessibilityHint(AppLocalization.text("The configured execution device is not a live utilization measurement."))
                    .accessibilityIdentifier("model.executionStatus.\(model.id)")
                if let reason = execution.fallbackReason {
                    Text(AppLocalization.text(reason)).font(theme.typography.caption)
                        .foregroundStyle(theme.palette.readableText(theme.palette.warning))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("model.executionFallback.\(model.id)")
                }
            }
        }.padding(.vertical, theme.metrics.spacing.xs)
    }

    @ViewBuilder private func actions(for model: SettingsStore.SpeechModel) -> some View {
        if asr.downloadingModelId == model.id {
            Group {
                if let progress = asr.downloadProgress { ProgressView(value: progress) } else { ProgressView() }
            }.padding(.vertical, theme.metrics.spacing.xs)
            Button(AppLocalization.text("Cancel")) { asr.cancelModelDownload() }
        } else {
            if installed.contains(model.id) {
                if settings.selectedSpeechModel == model {
                    Label(AppLocalization.text("Selected for new recordings. Text and speaker labels update during recording."),
                          systemImage: "checkmark.circle.fill")
                        .font(theme.typography.bodySmall).foregroundStyle(theme.palette.secondaryText)
                        .accessibilityIdentifier("model.selected.\(model.id)")
                } else {
                    activation(of: model, title: AppLocalization.text("Use Model"))
                        .accessibilityIdentifier("model.activate.\(model.id)")
                }
                Button(AppLocalization.text("Delete"), role: .destructive) { pendingDeletion = model }
                    .disabled(asr.activeExclusiveActivity != nil).accessibilityIdentifier("model.delete.\(model.id)")
                    // Attached to its own row, so an iPad popover points at the Delete row.
                    .confirmationDialog(model.displayName, isPresented: Binding(
                        get: { pendingDeletion == model }, set: { if !$0 { pendingDeletion = nil } }
                    ), titleVisibility: .visible) {
                        Button(AppLocalization.text("Delete model"), role: .destructive) {
                            pendingDeletion = nil
                            Task { do { try await asr.clearModelCache(for: model); await refresh() } catch { reportError(error) } }
                        }.accessibilityIdentifier("model.delete.confirm")
                    } message: {
                        Text(AppLocalization.text("The model will be removed from this device. Recordings and transcripts stay."))
                    }
            } else if model.supportsAutomaticDownload {
                Button(AppLocalization.text("Download")) {
                    Task {
                        do { try await asr.downloadModel(model, progressHandler: nil); await refresh() }
                        catch { reportError(error) }
                    }
                }.disabled(asr.activeExclusiveActivity != nil || (asr.downloadingModelId != nil))
                    .accessibilityIdentifier("model.download.\(model.id)")
            }
            if model.supportsFolderImport {
                Button(AppLocalization.text("Import")) { importing = model; fileImporter = true }
                    .disabled(asr.activeExclusiveActivity != nil)
            }
        }
    }

    private func refresh() async {
        var values: Set<String> = []
        for model in asr.availableMeetingModels {
            if (try? await asr.modelIsInstalled(model)) == true { values.insert(model.id) }
        }
        installed = values
    }
}

/// Changing the setting schedules the existing audio sweep. Keep a destructive choice
/// out of SettingsStore until the exact request has been confirmed in the same profile.
@MainActor
struct MobileAudioRetentionSelection {
    struct Request {
        let id = UUID()
        let original: MeetingAudioRetentionPolicy
        let proposed: MeetingAudioRetentionPolicy
        let admission: MobilePrivatePublicationTasks.Admission
    }

    private(set) var pending: Request?
    var isPresented = false

    mutating func select(_ proposed: MeetingAudioRetentionPolicy, settings: SettingsStore, publications: MobilePrivatePublicationTasks) {
        cancel()
        let original = settings.meetingAudioRetentionPolicy
        guard original != proposed, let admission = publications.admit(), publications.canPublish(admission) else { return }
        if original.requiresConfirmation(to: proposed) {
            pending = Request(original: original, proposed: proposed, admission: admission)
            isPresented = true
        } else {
            settings.meetingAudioRetentionPolicy = proposed
        }
    }

    mutating func confirm(_ request: Request, settings: SettingsStore, publications: MobilePrivatePublicationTasks) {
        guard pending?.id == request.id else { return }
        cancel()
        guard publications.canPublish(request.admission), settings.meetingAudioRetentionPolicy == request.original else { return }
        settings.meetingAudioRetentionPolicy = request.proposed
    }

    mutating func cancel() {
        pending = nil
        isPresented = false
    }
}

/// Audio storage, transcript data cleanup with its private dictionary, and recording protection.
/// Each explanation is its section footer; the audio footer follows the Save audio recordings choice.
private struct MobilePrivacySettings: View {
    @ObservedObject var activation: MobilePrivacyActivation
    @ObservedObject var accountSession: AccountSessionService
    let publications: MobilePrivatePublicationTasks
    var cloudPublication: PichiCloudPublicationService?
    var cloudInteraction: MobileCloudInteraction?
    @ObservedObject private var settings = SettingsStore.shared
    @State private var dictionaryEdit: MobileSensitiveDictionaryEdit?
    @State private var audioOverride: MobileAudioStorageOverride?
    @State private var retention = MobileAudioRetentionSelection()
    @ObservedObject private var privateProfile = PrivateProfileService.shared

    private var retentionPolicy: Binding<MeetingAudioRetentionPolicy> {
        Binding(get: { settings.meetingAudioRetentionPolicy }, set: { proposed in
            retention.select(proposed, settings: settings, publications: publications)
        })
    }

    var body: some View {
        ScrollViewReader { proxy in
        Form {
            Section {
                MobileAudioPrivacyControls(asFormRows: true, cloudPublication: cloudPublication)
                // Even if new recordings are memory-only, earlier ones may still have audio.
                Picker(AppLocalization.text("Keep recordings"), selection: retentionPolicy) {
                    ForEach(MeetingAudioRetentionPolicy.allCases, id: \.rawValue) { policy in
                        Text(AppLocalization.text(policy.displayName)).tag(policy)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("privacy.retention")
                .alert(
                    retention.pending?.proposed.changeConfirmationTitle ?? "",
                    isPresented: $retention.isPresented,
                    presenting: retention.pending
                ) { request in
                    Button(AppLocalization.text("Change"), role: .destructive) {
                        retention.confirm(request, settings: settings, publications: publications)
                    }.accessibilityIdentifier("privacy.retention.confirm")
                    Button(AppLocalization.text("Cancel"), role: .cancel) { retention.cancel() }
                } message: { request in Text(request.proposed.changeConfirmationMessage) }
            } header: {
                Text(AppLocalization.text("Audio storage"))
            } footer: {
                let explanation = audioOverride?.explanation ?? (settings.meetingSaveAudio
                    ? MobileAudioPrivacyControls.retainedAudioExplanation(maskSavedVoices: settings.meetingMaskSavedVoices)
                    : MobileAudioPrivacyControls.memoryOnlyExplanation)
                MobileSettingsFooter(
                    AppLocalization.text("The retention period also applies to past recordings. Transcripts are always kept."),
                    explanation
                )
            }
            Section {
                MobilePrivacyActivationControls(activation: activation, asFormRows: true)
            } header: {
                Text(AppLocalization.text("Data cleanup"))
            } footer: {
                MobileSettingsFooter(MobilePrivacyActivationControls.explanation)
            }
            // The dictionary refines data cleanup, so it follows that section directly.
            MobileSensitiveDictionarySettings(edit: $dictionaryEdit, revealDraft: { id in
                withAnimation { proxy.scrollTo(id, anchor: .bottom) }
            })
                .id(privateProfile.sourceRevision)
            Section {
                MobileRecordingDataControls(session: accountSession, service: cloudPublication,
                    interaction: cloudInteraction)
            } header: {
                Text(AppLocalization.text("recording.protection.section"))
            } footer: {
                MobileSettingsFooter(AppLocalization.text("recording.settings.scope"))
            }
        }.mobileSettingsPage().navigationTitle(AppLocalization.text("Privacy")).accessibilityIdentifier("settings.privacy.detail")
            .trackingAudioStorageOverride($audioOverride, publication: cloudPublication, settings: settings)
            .onChange(of: settings.meetingAudioRetentionPolicy) { _, _ in retention.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: SettingsStore.privateProfileWillChange)) { _ in
                retention.cancel()
                dictionaryEdit = nil
            }
            .onDisappear {
                retention.cancel()
                dictionaryEdit = nil
            }
        }
    }
}
