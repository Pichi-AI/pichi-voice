import AppKit
import AVFoundation
import Combine
import CoreGraphics
import SwiftUI

nonisolated struct MeetingApplicationOption: Identifiable, Equatable {
    let id: String
    let identity: MeetingApplicationIdentity
    var icon: MeetingApplicationIcon?

    init(identity: MeetingApplicationIdentity, icon: MeetingApplicationIcon? = nil) {
        self.identity = identity
        self.icon = icon
        let scope = identity.capturesAllInstances == true ? "all-instances" : String(identity.processID ?? 0)
        self.id = "\(identity.bundleIdentifier)-\(scope)"
    }
}

extension [MeetingApplicationOption] {
    /// The usual meeting sources first, then the rest with background helpers last.
    @MainActor
    var pickerSections: (usual: [MeetingApplicationOption], others: [MeetingApplicationOption]) {
        let choices = self.filter { $0.identity.capturesAllInstances == true }
        return MeetingAppRegistry.pickerSections(
            choices.isEmpty ? self : choices,
            bundleIdentifier: { $0.identity.bundleIdentifier },
            name: { $0.identity.displayName },
            isBackgroundItem: { _ in false }
        )
    }
}

struct MeetingMicrophoneOption: Identifiable, Equatable {
    let id: String
    let identity: MeetingMicrophoneIdentity

    init(identity: MeetingMicrophoneIdentity) {
        self.identity = identity
        self.id = identity.captureDeviceID
    }
}

struct MeetingTranscriptionSetupDraft: Equatable {
    var mode: MeetingCaptureMode = .onlineCall
    var title: String = Self.defaultTitle(mode: .onlineCall, applicationDisplayName: nil)
    var selectedApplicationID: String?
    /// Stable intent survives source refreshes; the process ID is resolved before admission.
    var selectedApplicationBundleIdentifier: String?
    var applicationAudioScope: MeetingApplicationAudioScope = .systemAudio
    var usesAutomaticApplication = true
    var applicationSelectionWasEdited = false
    var selectedMicrophoneID: String?
    private(set) var editedMicrophone: MeetingMicrophoneIdentity?
    /// Once true, the default title stops following the selected application/mode.
    var languageCode: String
    var titleWasEdited = false
    var autoDetectEnabled: Bool
    var browserDetectionEnabled: Bool
    var followCallMicrophone = true
    var useCallSpeakerNames = false
    var callOwnNames = ""

    func saveCallObservationChanges(from original: Self, to settings: SettingsStore) {
        if self.followCallMicrophone != original.followCallMicrophone {
            settings.meetingFollowCallMicrophone = self.followCallMicrophone
        }
        if self.useCallSpeakerNames != original.useCallSpeakerNames {
            settings.meetingUseCallSpeakerNames = self.useCallSpeakerNames
        }
        if self.callOwnNames != original.callOwnNames {
            settings.meetingCallOwnNames = self.callOwnNames
        }
    }

    init(settings: SettingsStore = .shared) {
        self.init(
            defaults: settings.meetingRecordingDefaults.preferringLastPickedApplication(settings.meetingRecentApplication),
            autoDetectEnabled: settings.meetingAutoDetectEnabled,
            browserDetectionEnabled: settings.meetingAutoDetectBrowserEnabled,
            fallbackLanguageCode: PichiMeetingProviderFactory.defaultLanguageCode(for: settings.selectedSpeechModel.rawValue) ?? "ru"
        )
        self.followCallMicrophone = settings.meetingFollowCallMicrophone
        self.useCallSpeakerNames = settings.meetingUseCallSpeakerNames
        self.callOwnNames = settings.meetingCallOwnNames
        if self.mode == .onlineCall, self.applicationAudioScope == .selectedApplication,
           !self.usesAutomaticApplication,
           let recent = settings.meetingRecentApplication,
           recent.bundleIdentifier == self.selectedApplicationBundleIdentifier,
           recent.capturesAllInstances == true || (recent.processID ?? 0) > 0 {
            self.selectedApplicationID = MeetingApplicationOption(identity: recent).id
        }
    }

    init(
        defaults: MeetingRecordingDefaults,
        autoDetectEnabled: Bool,
        browserDetectionEnabled: Bool,
        fallbackLanguageCode: String
    ) {
        self.autoDetectEnabled = autoDetectEnabled
        self.browserDetectionEnabled = browserDetectionEnabled
        self.languageCode = defaults.languageCode
            ?? fallbackLanguageCode
        // The existing setup UI separates meeting kind from computer-audio scope.
        // Adapt the upstream combined mode at this boundary, preserving mic-only intent.
        self.mode = defaults.mode == .systemAudio ? .onlineCall : defaults.mode
        self.applicationAudioScope = defaults.effectiveApplicationAudioScope
        self.title = Self.defaultTitle(mode: self.mode, applicationDisplayName: nil)
        self.usesAutomaticApplication = defaults.usesAutomaticApplication
        self.selectedApplicationBundleIdentifier = defaults.usesAutomaticApplication ? nil : defaults.applicationBundleIdentifier
        self.selectedApplicationID = nil
        if defaults.applicationCapturesAllInstances == true, let bundle = defaults.applicationBundleIdentifier {
            var identity = MeetingApplicationIdentity(bundleIdentifier: bundle, displayName: defaults.applicationDisplayName ?? bundle)
            identity.capturesAllInstances = true
            self.selectedApplicationID = MeetingApplicationOption(identity: identity).id
        }
        // Left unset here: selectPreferredMicrophone decides once identities load.
        self.selectedMicrophoneID = nil
    }

    mutating func chooseApplication(_ application: MeetingApplicationIdentity?) {
        self.applicationSelectionWasEdited = true
        self.applicationAudioScope = .selectedApplication
        self.usesAutomaticApplication = application == nil
        self.selectedApplicationID = application.map { MeetingApplicationOption(identity: $0).id }
        self.selectedApplicationBundleIdentifier = application?.bundleIdentifier
    }

    mutating func chooseSystemAudio() {
        self.applicationSelectionWasEdited = true
        self.applicationAudioScope = .systemAudio
        self.usesAutomaticApplication = false
        self.selectedApplicationID = nil
        self.selectedApplicationBundleIdentifier = nil
    }

    mutating func chooseMicrophone(_ microphone: MeetingMicrophoneIdentity?) {
        self.editedMicrophone = microphone
        self.selectedMicrophoneID = microphone?.captureDeviceID
    }

    /// Compare everything but the microphone, whose picker tracks its own edit.
    mutating func adoptMicrophone(of other: Self) {
        self.selectedMicrophoneID = other.selectedMicrophoneID
        self.editedMicrophone = other.editedMicrophone
    }

    /// A catalog refresh can hide an unavailable choice. It must never substitute a different input.
    mutating func applyExplicitMicrophone(_ saved: MeetingMicrophoneIdentity?, from identities: [MeetingMicrophoneIdentity]) -> Bool {
        guard let choice = self.editedMicrophone ?? saved else { return false }
        self.selectedMicrophoneID = identities.first {
            $0.captureDeviceID == choice.captureDeviceID && $0.coreAudioUID == choice.coreAudioUID
        }?.captureDeviceID
        return true
    }

    mutating func commitMicrophoneChoice(to prompt: MeetingRecordingSourcePromptController) {
        guard let editedMicrophone else { return }
        prompt.rememberPageMicrophone(editedMicrophone)
        self.editedMicrophone = nil
    }

    mutating func refreshApplicationSelection(
        from identities: [MeetingApplicationIdentity],
        automaticTarget: MeetingAutoDetector.ResolvedTarget?
    ) {
        guard self.applicationAudioScope == .selectedApplication else { self.selectedApplicationID = nil; return }
        let options = identities.map { MeetingApplicationOption(identity: $0) }
        if self.usesAutomaticApplication {
            self.selectedApplicationID = options.first {
                $0.identity.bundleIdentifier == automaticTarget?.bundleIdentifier && $0.identity.processID == automaticTarget?.pid
            }?.id
        } else if self.selectedApplicationID == nil {
            // A legacy saved bundle without explicit app-wide intent stays process-narrow.
            let matches = options.filter {
                $0.identity.bundleIdentifier == self.selectedApplicationBundleIdentifier && ($0.identity.processID ?? 0) > 0
            }
            self.selectedApplicationID = matches.count == 1 ? matches.first?.id : nil
        }
    }

    func resolvedRecordingApplication(
        from identities: [MeetingApplicationIdentity],
        automaticTarget: MeetingAutoDetector.ResolvedTarget?
    ) throws -> MeetingApplicationIdentity? {
        if self.mode == .onlineCall, self.applicationAudioScope == .systemAudio { return nil }
        let selected = identities.first { MeetingApplicationOption(identity: $0).id == self.selectedApplicationID }
        if self.mode == .onlineCall, !self.usesAutomaticApplication, let selected, selected.capturesAllInstances == true {
            return try MeetingRecordingSourceResolver.resolve(
                mode: self.mode, source: MeetingRecordingSource(application: selected), target: nil, applications: identities
            )
        }
        if self.mode == .onlineCall, self.usesAutomaticApplication {
            guard let selected, let automaticTarget,
                  selected.bundleIdentifier == automaticTarget.bundleIdentifier,
                  selected.processID == automaticTarget.pid else { throw MeetingCaptureError.applicationNotSelected }
        }
        return try MeetingCaptureSourceCatalog.resolveRecordingApplication(
            mode: self.mode,
            usesAutomaticApplication: self.usesAutomaticApplication,
            selectedApplication: selected,
            automaticTarget: automaticTarget,
            applications: identities
        )
    }

    func recordingDefaults(
        microphone: MeetingMicrophoneIdentity,
        applications: [MeetingApplicationIdentity]
    ) throws -> MeetingRecordingDefaults {
        let application = applications.first { MeetingApplicationOption(identity: $0).id == self.selectedApplicationID }
        if self.mode == .onlineCall, self.applicationAudioScope == .selectedApplication, !self.usesAutomaticApplication, application == nil {
            throw MeetingCaptureError.applicationNotSelected
        }
        let savedApplication = self.mode == .onlineCall && self.applicationAudioScope == .selectedApplication && !self.usesAutomaticApplication ? application : nil
        return MeetingRecordingDefaults(
            isConfigured: true,
            mode: self.mode,
            applicationBundleIdentifier: savedApplication?.bundleIdentifier,
            applicationDisplayName: savedApplication?.displayName,
            applicationAudioScope: self.mode == .onlineCall ? self.applicationAudioScope : nil,
            applicationCapturesAllInstances: savedApplication?.capturesAllInstances == true ? true : nil,
            microphoneCaptureDeviceID: microphone.captureDeviceID,
            microphoneCoreAudioUID: microphone.coreAudioUID,
            microphoneRole: .unknown,
            languageCode: self.languageCode
        )
    }

    static func defaultTitle(mode: MeetingCaptureMode, applicationDisplayName: String?) -> String {
        if mode == .systemAudio { return AppLocalization.text("Meeting") }
        guard mode == .onlineCall else { return AppLocalization.text("In-room meeting") }
        guard let applicationDisplayName, !applicationDisplayName.isEmpty else { return AppLocalization.text("Meeting") }
        return AppLocalization.format("%@ call", applicationDisplayName)
    }

    func applyingSource(to previous: MeetingRecordingDefaults, application: MeetingApplicationIdentity?) -> MeetingRecordingDefaults {
        var defaults = previous
        defaults.isConfigured = true
        defaults.mode = self.mode
        // In-person capture is mic-only; keep the prior online source as a profile preference.
        if self.mode == .inRoom { return defaults }
        defaults.applicationAudioScope = self.mode == .onlineCall ? self.applicationAudioScope : nil
        if self.mode != .onlineCall || self.applicationAudioScope == .systemAudio || self.usesAutomaticApplication {
            defaults.applicationBundleIdentifier = nil
            defaults.applicationDisplayName = nil
            defaults.applicationCapturesAllInstances = nil
        } else {
            let bundleIdentifier = application?.bundleIdentifier ?? self.selectedApplicationBundleIdentifier
            defaults.applicationBundleIdentifier = bundleIdentifier
            defaults.applicationDisplayName = application?.displayName
                ?? (previous.applicationBundleIdentifier == bundleIdentifier ? previous.applicationDisplayName : nil)
            if let application {
                defaults.applicationCapturesAllInstances = application.capturesAllInstances == true ? true : nil
            } else if previous.applicationBundleIdentifier != bundleIdentifier {
                defaults.applicationCapturesAllInstances = nil
            }
        }
        return defaults
    }
}

struct MeetingSetupReadiness: Equatable {
    var isCheckingSources: Bool
    var meetingAudioStatus: String
    var meetingAudioReady: Bool
    var microphoneStatus: String
    var microphoneReady: Bool
    var modelStatus: String
    var modelReady: Bool
    var storageStatus: String
    var storageReady: Bool
    var activityStatus: String
    var activityReady: Bool
    var showMicrophoneSettingsAction: Bool
    var showScreenRecordingSettingsAction: Bool
    var blockingMessage: String?
    var sourceIssue: SourceIssue?

    static let checking = Self(
        isCheckingSources: true,
        meetingAudioStatus: "Checking…",
        meetingAudioReady: false,
        microphoneStatus: "Checking…",
        microphoneReady: false,
        modelStatus: "Available after recording",
        modelReady: false,
        storageStatus: "Checking…",
        storageReady: false,
        activityStatus: "Checking…",
        activityReady: false,
        showMicrophoneSettingsAction: false,
        showScreenRecordingSettingsAction: false,
        blockingMessage: "Checking recording access and sources."
    )
}

/// Registers only this meeting's saved corrections with the window's native Undo command.
@MainActor
final class MeetingCorrectionUndoRegistration: ObservableObject {
    private weak var manager: UndoManager?
    private var sessionID: MeetingSessionID?
    private var isEnabled = false
    private var action: (@MainActor () async -> Bool)?
    private var task: Task<Void, Never>?
    private var generation = UUID()

    func refresh(manager: UndoManager?, sessionID: MeetingSessionID, isEnabled: Bool, action: @escaping @MainActor () async -> Bool) {
        if self.manager !== manager || self.sessionID != sessionID { self.detach() }
        self.manager = manager
        self.sessionID = sessionID
        self.isEnabled = isEnabled
        self.action = action
        if self.task == nil { self.install() }
    }

    func detach() {
        self.manager?.removeAllActions(withTarget: self)
        self.manager = nil
        self.sessionID = nil
        self.action = nil
        self.isEnabled = false
        self.generation = UUID()
        // An authorized save may finish after navigation, but must never register Undo in
        // the next meeting or another page. Do not cancel persistence mid-write.
        self.task = nil
    }

    private func install() {
        guard let manager = self.manager else { return }
        manager.removeAllActions(withTarget: self)
        guard self.isEnabled else { return }
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: self) { $0.performUndo() }
        manager.setActionName(AppLocalization.text("Meeting Correction"))
        manager.endUndoGrouping()
    }

    private func performUndo() {
        guard self.isEnabled, self.task == nil, let action = self.action else { return }
        let generation = self.generation
        self.task = Task { @MainActor in
            let hasMore = await action()
            guard self.generation == generation else { return }
            self.task = nil
            self.isEnabled = self.isEnabled && hasMore
            // Register after the async save, outside UndoManager's undo callback. This is
            // another correction to undo, not a redo. A failed save remains retryable.
            self.install()
        }
    }
}

struct MeetingTranscriptionView: View {
    @ObservedObject var coordinator: MeetingSessionCoordinator
    @ObservedObject var asrService: ASRService
    @ObservedObject private var appServices = AppServices.shared
    @StateObject private var privateState = MeetingViewPrivateProjection()
    @State private var windowVideo: MeetingVideoWindow?
    @ObservedObject private var profileService = PrivateProfileService.shared
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var summaryActivity = MeetingSummaryActivityCoordinator.shared
    let onOpenVoiceEngine: () -> Void
    let onOpenSettings: (MeetingSettingsSection) -> Void
    let isSettingsEditor: Bool
    let resumingSummarySessionID: MeetingSessionID?

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.fluidPageToolbarVisible) private var isPageVisible

    @State private var didLoadSettingsSources = false
    @State private var cachedSystemDefaultMicrophoneUID: String?
    @State private var applications: [MeetingApplicationOption] = []
    @State private var microphones: [MeetingMicrophoneOption] = []
    @State private var isRefreshingSources = false
    @State private var lastSourceRefresh: Date?
    @State private var isStarting = false
    @State private var isStopping = false
    @State private var isRetrying = false
    @State private var cachedMicrophoneStatus: AVAuthorizationStatus = .notDetermined
    @State private var cachedScreenCaptureAccess = false
    @State private var screenPermissionGuideID: UUID?
    @State private var cachedModelReady = false
    @State private var cachedSpeakerModelReady = false
    @State private var modelReadinessRevision = 0
    @State private var cachedStorageStatus: MeetingStorageStatus = .checking
    @State private var cachedStorageReady = false
    @State private var storageReadinessRevision = 0
    @Environment(\.fluidPagePrewarmState) private var prewarmState
    @State private var isRecordingPillHidden = MeetingRecordingPillController.shared.pillVisibility.isDismissed
    @ObservedObject var historySnapshot: MeetingHistorySnapshot
    /// `route` keeps the open meeting in `privateState`, which clears it with the other private payloads.
    @State private var isNewRecordingRoute = false
    @Binding private var requestedRoute: MeetingRoute?
    /// Held without observing: only the editor and Copy button re-render as notes change, not this page.
    @State private var notes: MeetingNotesModel
    @State private var notesTabSessionID: MeetingSessionID?

    init(
        coordinator: MeetingSessionCoordinator,
        asrService: ASRService,
        historySnapshot: MeetingHistorySnapshot,
        requestedRoute: Binding<MeetingRoute?> = .constant(nil),
        resumingSummarySessionID: MeetingSessionID? = nil,
        onOpenVoiceEngine: @escaping () -> Void,
        onOpenSettings: @escaping (MeetingSettingsSection) -> Void,
        isSettingsEditor: Bool = false
    ) {
        self.coordinator = coordinator
        self.asrService = asrService
        self.historySnapshot = historySnapshot
        // Pichi: each notes save names the profile that owned the meeting when the notes were typed.
        self._notes = State(initialValue: .meetingView(coordinator: coordinator, historySnapshot: historySnapshot))
        self._requestedRoute = requestedRoute
        self.resumingSummarySessionID = resumingSummarySessionID
        self.onOpenVoiceEngine = onOpenVoiceEngine
        self.onOpenSettings = onOpenSettings
        self.isSettingsEditor = isSettingsEditor
        if let resumingSummarySessionID, coordinator.state != .completed(resumingSummarySessionID) {
            // The selection lives in the private projection, which owns this view's private payloads.
            self._privateState = StateObject(wrappedValue: {
                let state = MeetingViewPrivateProjection()
                state.selectedHistorySessionID = resumingSummarySessionID
                return state
            }())
        }
    }

    var body: some View {
        if self.isSettingsEditor {
            self.settingsEditor()
        } else {
            self.workspace
        }
    }

    private var workspace: some View {
        let projection = self.privateState.capture()
        let activeSessionID = self.coordinator.activeSession?.id
        return self.meetingPresentation(projection: projection, activeSessionID: activeSessionID)
            .onChange(of: self.privateState.selectedHistorySessionID, initial: true) { _, id in self.historySnapshot.open(id) }
            .environment(\.meetingTrackLevels, self.coordinator.trackLevels)
            .alert(
                "Delete Meeting?",
                isPresented: self.deleteMeetingIsPresented
            ) {
                self.deleteMeetingActions(projection: projection)
            } message: {
                Text("The recording and transcript will be permanently deleted from this Mac.")
            }
            .alert(
                "Delete Audio?",
                isPresented: self.deleteAudioIsPresented
            ) {
                self.deleteAudioActions(projection: projection)
            } message: {
                Text("The transcript stays; the audio files are deleted from this Mac.")
            }
            .onDisappear {
                if let requestID = self.screenPermissionGuideID {
                    PermissionDragGuideController.shared.dismiss(requestID: requestID)
                    self.screenPermissionGuideID = nil
                }
            }
    }

    @ViewBuilder
    private func concealedCaptureControls(activeSessionID: MeetingSessionID?) -> some View {
        if !self.profileService.isPrivateDataVisible {
            // Conceal transcript and history while the admitted recording keeps its
            // original writer. Its stop control must survive logout without private text.
            switch self.coordinator.state {
            case .recording, .recordingDegraded:
                Button("Stop & Transcribe") { self.stopAndTranscribe(expectedSessionID: activeSessionID) }
                    .font(self.theme.typography.body)
                    .disabled(self.isStopping)
            default:
                EmptyView()
            }
        }
    }

    private func meetingLayout(projection: MeetingViewPrivateProjection.Stamp?, activeSessionID: MeetingSessionID?) -> some View {
        let screen = self.screen
        let actions = MeetingHeaderActions(
            screen: screen,
            isQuiescent: self.coordinator.canStartNewRecording,
            isSummaryRunning: self.summaryActivity.selectionLock != nil
        )
        let isShowingHome = if case .home = screen { true } else { false }
        return ZStack {
            // A page that begins with a meeting does not wait for the list to be built behind it.
            if isShowingHome || self.privateState.hasShownHome {
                FluidKeptList(isShown: isShowingHome, stamp: KeptHomeStamp(profiles: self.profileService)) {
                    self.homeList(canStartRecording: actions.canStartRecording && self.isPageVisible)
                }
                .onAppear { self.privateState.hasShownHome = true }
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
            if case let .canvas(state) = screen {
                VStack(spacing: 0) {
                    if actions.showsBack {
                        Button("Back to \(SidebarItem.meetingTranscription.title)", systemImage: "chevron.left") {
                            if self.privateState.accepts(projection) { self.goHome() }
                        }
                        .fluidAction()
                        .disabled(!self.isPageVisible)
                        .keyboardShortcut("[", modifiers: .command)
                        .help(AppLocalization.text("Back to your meetings"))
                        .accessibilityHint("Return to the meeting list; the current meeting stays saved")
                        .fluidBackBar()
                    }
                    self.canvas(for: state)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(self.pageAnimation, value: isShowingHome)
        .opacity(self.profileService.isPrivateDataVisible ? 1 : 0)
        .allowsHitTesting(self.profileService.isPrivateDataVisible)
        .disabled(!self.profileService.isPrivateDataVisible)
        .accessibilityHidden(!self.profileService.isPrivateDataVisible)
        .overlay {
            self.concealedCaptureControls(activeSessionID: activeSessionID)
        }
        .fluidPageActions(enabled: self.profileService.isPrivateDataVisible && (actions.showsNewRecording || actions.showsSettings)) {
            if actions.showsNewRecording {
                Button(AppLocalization.text("New recording"), systemImage: "plus") {
                    if self.privateState.accepts(projection) { self.openRecordingView() }
                }
                .disabled(!actions.canStartRecording)
                .keyboardShortcut("n", modifiers: .command)
                // The toolbar draws only the symbol, which has no name of its own.
                .accessibilityLabel(AppLocalization.text("New recording"))
                .help(AppLocalization.text(self.summaryActivity.selectionLock == nil ? "New recording" : "Finish or cancel the summary before starting a new recording"))
                .accessibilityHint(AppLocalization.text("Open the recording view to start a new meeting"))
            }
            // Pichi: a meeting being finished offers the next recording, but keeps its settings.
            if actions.showsSettings {
                Button(AppBrand.text("FluidMeet settings"), systemImage: "gearshape") {
                    if self.privateState.accepts(projection) { self.openMeetingSettings() }
                }
                .accessibilityLabel(AppBrand.text("FluidMeet settings"))
                .help(AppBrand.text("FluidMeet settings"))
                .accessibilityHint(AppLocalization.text("Change the saved recording application, microphone, and meeting defaults"))
            }
        }
    }

    private func meetingPresentation(projection: MeetingViewPrivateProjection.Stamp?, activeSessionID: MeetingSessionID?) -> some View {
        self.meetingLayout(projection: projection, activeSessionID: activeSessionID)
            // The list and detail paint their own seasonal surfaces above the same opaque base during transitions.
            .background(self.theme.palette.contentBackground)
            .onChange(of: self.profileService.projectionRevision) { _, _ in
                self.windowVideo = nil
                self.privateState.clearPayloads()
            }
            .clipped()
            .onAppear { self.reattachActiveSummary() }
            .onChange(of: self.appServices.activeMeetingSummarySession?.id) { _, _ in self.reattachActiveSummary() }
            .onFluidPagePresented {
                if CPUArchitecture.isAppleSilicon && !self.isRegisteredMeetingProviderSelected {
                    MeetingDiarizationModelStore.shared.prepareInBackground()
                }
            }
            .onReceive(MeetingRecordingPillController.shared.$pillVisibility.map(\.isDismissed).removeDuplicates()) {
                self.isRecordingPillHidden = $0
            }
            .task { await self.prepareMeetingPresentation() }
            .task(id: self.requestedRoute) {
                guard let requestedRoute = self.requestedRoute else { return }
                self.requestedRoute = nil
                // A route requested while the profile is hidden is dropped, like other page actions.
                guard self.privateState.capture() != nil else { return }
                switch requestedRoute {
                case .home:
                    if case .completed = self.coordinator.state, !self.pageFocus.isLeft {
                        guard self.startNewMeeting() else { return }
                    }
                    self.leaveBusyMeeting()
                    self.privateState.actionErrorMessage = nil
                    self.route = .home
                case .newRecording: self.openRecordingView()
                case let .meeting(id): self.openMeeting(id)
                }
            }
            .onChange(of: self.settings.selectedSpeechModel) { _, _ in
                guard self.privateState.capture() != nil else { return }
                if self.coordinator.isQuiescent {
                    self.privateState.setupDraft.languageCode = PichiMeetingProviderFactory.meetingLanguageCode(
                        saved: self.settings.meetingRecordingDefaults.languageCode
                            ?? PichiMeetingProviderFactory.defaultLanguageCode(for: self.settings.selectedSpeechModel.rawValue) ?? "ru",
                        modelID: self.meetingModel.rawValue)
                }
                self.privateState.run { _ in await self.refreshModelReadiness() }
            }
            .onChange(of: self.privateState.setupDraft.mode) { _, _ in
                self.privateState.run { _ in await self.refreshSources(requestPermissions: false) }
                self.regenerateDefaultTitleIfNeeded()
            }
            .onReceive(MeetingCalendarConnection.shared.$revision) { _ in
                self.coordinator.removeUnavailableCalendarChoices()
            }
            .onReceive(NotificationCenter.default.publisher(for: .meetingRecordingSetupDidSave)) { _ in
                guard self.privateState.capture() != nil else { return }
                self.privateState.pendingBackupSetupRefresh = true
                self.applyPendingBackupSetupRefresh()
                self.privateState.run { _ in await self.refreshModelReadiness() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .settingsBackupDidRestore)) { _ in
                guard self.privateState.capture() != nil else { return }
                // The page may receive the restore before the prompt observes it.
                MeetingRecordingSourcePromptController.shared.rememberPageMicrophone(nil)
                self.privateState.pendingBackupSetupRefresh = true
                self.applyPendingBackupSetupRefresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .meetingRecordingSourceChoiceDidChange)) { _ in
                guard self.privateState.capture() != nil else { return }
                self.privateState.pendingSourceChoiceRefresh = true
                self.applyPendingSourceChoiceRefresh()
            }
            .onChange(of: self.canRefreshSetupAfterBackupRestore) { _, canRefresh in
                if canRefresh {
                    self.applyPendingBackupSetupRefresh()
                    self.applyPendingSourceChoiceRefresh()
                }
            }
            .onChange(of: self.privateState.setupDraft.selectedApplicationID) { _, _ in
                self.regenerateDefaultTitleIfNeeded()
            }
            .onChange(of: self.privateState.setupDraft.applicationAudioScope) { _, _ in
                self.selectPreferredApplication(from: self.applications.map(\.identity))
                self.regenerateDefaultTitleIfNeeded()
            }
            .onChange(of: self.privateState.setupDraft.usesAutomaticApplication) { _, automatic in
                guard automatic, self.privateState.setupDraft.applicationAudioScope == .selectedApplication else { return }
                self.selectPreferredApplication(from: self.applications.map(\.identity))
            }
            .onChange(of: self.appServices.meetingAutomaticTarget) { _, _ in
                guard self.privateState.setupDraft.applicationAudioScope == .selectedApplication, self.privateState.setupDraft.usesAutomaticApplication,
                      self.coordinator.canStartNewRecording, !self.isStarting else { return }
                self.selectPreferredApplication(from: self.applications.map(\.identity))
                self.privateState.run { _ in await self.refreshSources(requestPermissions: false) }
            }
            .onChange(of: self.coordinator.state) { _, state in
                if MeetingTranscriptionCanvasState.reloadsHistory(on: state) {
                    self.privateState.run { _ in await self.loadMeetingHistory() }
                }
            }
            .onChange(of: self.unseenFailureID, initial: true) { _, id in
                if let id { self.coordinator.setAsideUnseenFailure(id) }
            }
            .onChange(of: MeetingPageWork(resumed: self.coordinator.resumedProcessing, busySessionID: self.pageFocus.busySessionID),
                      initial: true) { old, new in
                if old == new || old.resumed != new.resumed { self.keepPage(whileContinuing: new.resumed) }
                self.followOpenedMeeting(new.busySessionID)
            }
            .onChange(of: self.notesSession.map(MeetingNotesSessionKey.init), initial: true) { _, _ in
                if let session = self.notesSession {
                    self.notes.show(session)
                } else {
                    self.notes.flush()
                    // Only the hand-off from recording to its result opens on Notes, not later visits.
                    self.notesTabSessionID = nil
                }
            }
            .onAppear {
                self.historySnapshot.followSavedMeetings(from: self.coordinator)
                self.appServices.meetingNotes = self.notes
                // Pichi: notes typed just before a profile switch are saved for the profile that owns them.
                self.profileService.register(self.notes)
            }
            .onDisappear {
                self.notes.flush()
                // A newer meeting view may already have registered its own model.
                if self.appServices.meetingNotes === self.notes { self.appServices.meetingNotes = nil }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                self.refreshMeetingPresentationOnActivation()
            }
    }

    private var deleteMeetingIsPresented: Binding<Bool> {
        Binding(
            get: { self.privateState.pendingDeleteSession != nil },
            set: { if !$0 { self.privateState.pendingDeleteSession = nil } }
        )
    }

    private var deleteAudioIsPresented: Binding<Bool> {
        Binding(
            get: { self.privateState.pendingDeleteAudioSession != nil },
            set: { if !$0 { self.privateState.pendingDeleteAudioSession = nil } }
        )
    }

    @ViewBuilder
    private func deleteMeetingActions(projection: MeetingViewPrivateProjection.Stamp?) -> some View {
        Button("Cancel", role: .cancel) { self.privateState.pendingDeleteSession = nil }
        Button("Delete", role: .destructive) {
            if self.privateState.accepts(projection), let source = self.privateState.pendingDeleteSession { self.deleteSession(source: source) }
        }
    }

    @ViewBuilder
    private func deleteAudioActions(projection: MeetingViewPrivateProjection.Stamp?) -> some View {
        Button("Cancel", role: .cancel) { self.privateState.pendingDeleteAudioSession = nil }
        Button("Delete Audio", role: .destructive) {
            if self.privateState.accepts(projection), let source = self.privateState.pendingDeleteAudioSession { self.deleteAudio(source: source) }
        }
    }

    /// Keep owned lifecycle tasks outside the large SwiftUI expression so each
    /// async-let scope is type-checked independently of the view's modifier chain.
    /// The private projection owns the page load, so a profile transition cancels and
    /// joins it; leaving the page still cancels it through the view's task.
    private func prepareMeetingPresentation() async {
        guard !Task.isCancelled else { return }
        guard self.settings.fluidMeetEnabled else {
            if let prewarmState, prewarmState.isPrewarming {
                prewarmState.whenPresented { Task { await self.prepareMeetingPresentation() } }
            }
            return
        }
        _ = await self.privateState.result { _ -> Bool? in
            await self.refreshPageData()
            return nil
        }
    }

    private func refreshMeetingPresentationOnActivation() {
        self.privateState.run { _ in
            async let sources: Void = self.refreshSources(requestPermissions: false)
            await self.loadMeetingHistory()
            await sources
        }
    }

    /// The parent's route. The open meeting stays in the private projection, which clears it
    /// with the other private payloads on a profile transition.
    private var route: MeetingRoute {
        get { Self.route(openMeetingID: self.privateState.selectedHistorySessionID, isNewRecording: self.isNewRecordingRoute) }
        nonmutating set {
            self.privateState.selectedHistorySessionID = newValue.meetingID
            self.isNewRecordingRoute = newValue == .newRecording
            // What was searched for belongs to the meeting that opened with it.
            if !self.privateState.searchText.isEmpty { self.privateState.searchText = "" }
        }
    }

    static func route(openMeetingID: MeetingSessionID?, isNewRecording: Bool) -> MeetingRoute {
        if let openMeetingID { return .meeting(openMeetingID) }
        return isNewRecording ? .newRecording : .home
    }

    /// The list behind an open meeting is renewed at once when the profile changes or its data is concealed.
    private struct KeptHomeStamp: Equatable {
        let revision: UUID
        let isPrivateDataVisible: Bool

        @MainActor
        init(profiles: PrivateProfileService) {
            self.revision = profiles.projectionRevision
            self.isPrivateDataVisible = profiles.isPrivateDataVisible
        }
    }

    private var screen: MeetingScreen {
        MeetingScreen(route: self.route, canvasState: self.canvasState)
    }

    /// The meeting whose notes are on screen, if any. A concealed meeting's notes stay off screen.
    private var notesSession: MeetingSession? {
        guard case let .canvas(state) = self.screen else { return nil }
        switch state {
        case let .recording(session, _, _), let .stopping(session, _, _), let .processing(session, _), let .result(session):
            return session.isLocalContentConcealed ? nil : session
        case let .failed(session, _):
            return session?.isLocalContentConcealed == false ? session : nil
        case .setup:
            return nil
        }
    }

    private var pageAnimation: Animation? {
        FluidPageLayout.detailAnimation(reduceMotion: self.reduceMotion)
    }

    private var listedSessions: [MeetingSession] {
        MeetingPageFocus.listed(self.historySnapshot.sessions, live: self.coordinator.activeSession.map(self.historySnapshot.edited),
                                state: self.coordinator.state)
    }

    private func homeList(canStartRecording: Bool) -> some View {
        MeetingHomeList(
            sessions: self.profileService.isPrivateDataVisible ? self.listedSessions : [],
            historyErrorMessage: self.historySnapshot.errorMessage,
            actionErrorMessage: self.privateState.actionErrorMessage,
            isLoading: !self.historySnapshot.hasLoaded,
            isQuiescent: self.coordinator.isQuiescent,
            canStartRecording: canStartRecording,
            actions: self.homeActions,
            canRenameSession: { self.historySnapshot.isSavingEdits || self.coordinator.canRenameSession($0) },
            canMutateSession: { self.coordinator.canMutateSession($0) },
            canDeleteAudio: { self.coordinator.canDeleteAudio(of: $0) },
            canRetry: self.coordinator.isQuiescent || self.coordinator.canQueueProcessing,
            activityText: {
                if self.isSummarized($0) { return AppLocalization.text("Summarizing…") }
                return MeetingPageFocus.activityText(for: $0, state: self.coordinator.state,
                                                     isWaiting: self.coordinator.waitingProcessing.contains($0))
            },
            titlesBeingGenerated: self.coordinator.titlesBeingGenerated,
            recordingsBegun: self.coordinator.recordingsBegun,
            onOpenFound: { self.privateState.searchText = $0 }
        )
        // The list keeps its search and rename drafts in view state; a profile change starts them over.
        .id(self.profileService.projectionRevision)
    }

    private var homeActions: MeetingHomeActions {
        let projection = self.privateState.capture()
        let listed = { self.listedSessions }
        return MeetingHomeActions(
            openMeeting: { self.openMeeting($0) },
            startRecording: { self.openRecordingView() },
            retry: { id in
                let session = self.historySnapshot.sessions.first { $0.id == id }
                self.retryProcessingSession(
                    id: id,
                    languageCode: session.flatMap(MeetingRetranscriptionLanguage.failedAttemptLanguage(for:))
                )
            },
            revealAudio: { self.revealCapturedAudio($0) },
            exportAudio: { self.exportAudio($0) },
            exportTranscript: { self.exportTranscript($0, format: $1, includeEchoes: false) },
            // Deletion and rename keep the listed session, whose profile ownership the store checks.
            requestAudioDeletion: MeetingHomeActions.forListedSession(in: listed) { self.privateState.pendingDeleteAudioSession = $0 },
            requestDeletion: MeetingHomeActions.forListedSession(in: listed) { self.privateState.pendingDeleteSession = $0 },
            rename: MeetingHomeActions.renamingListedSession(in: listed) { self.renameMeetingSession(source: $0, to: $1) },
            recordAgain: { self.recordAgain($0) },
            openIntegrations: self.openMeetingIntegrations,
            autoGenerateTitle: self.autoGenerateTitleAction.map { MeetingHomeActions.forListedSession(in: listed, $0) }
        )
        .admitted { self.privateState.accepts(projection) }
    }

    /// Nil where this macOS has no on-device model.
    private var autoGenerateTitleAction: ((MeetingSession) -> Void)? {
        AppleIntelligenceMeetingTitler.isSupported ? { self.autoGenerateMeetingTitle(source: $0) } : nil
    }

    private func canvas(for state: MeetingTranscriptionCanvasState) -> some View {
        let projection = self.privateState.capture()
        let activeSessionID = self.coordinator.activeSession?.id
        let readiness = self.readiness
        return MeetingTranscriptionCanvas(
            setupDraft: self.$privateState.setupDraft,
            windowVideo: self.$windowVideo,
            onScreenStarted: { if self.privateState.accepts(projection) { self.route = .home } },
            state: state,
            pendingSpeech: self.profileService.isPrivateDataVisible ? self.coordinator.pendingSpeech : .empty,
            microphoneMuteState: self.coordinator.microphoneMuteState,
            isWaitingForCallMicrophone: self.coordinator.isWaitingForCallMicrophone,
            onToggleMicrophone: self.coordinator.isMicrophoneControlPending ? nil : {
                Task { await self.coordinator.toggleMicrophoneRecording(expectedSessionID: activeSessionID) }
            },
            applications: self.applications,
            microphones: self.microphones,
            readiness: readiness,
            errorMessage: self.privateState.actionErrorMessage,
            notes: self.notes,
            notesTabSessionID: self.$notesTabSessionID,
            onStart: { if self.privateState.accepts(projection) { self.startRecording() } },
            onStop: { self.stopAndTranscribe(expectedSessionID: activeSessionID) },
            onRetrySession: { if self.privateState.accepts(projection) { self.retryProcessingSession(id: $0.id, languageCode: MeetingRetranscriptionLanguage.failedAttemptLanguage(for: $0)) } },
            onRestartSession: { if self.privateState.accepts(projection) { self.retryProcessingSession(id: $0.id, restarting: true) } },
            onRetranscribe: { if self.privateState.accepts(projection) { self.retryProcessingSession(id: $0, languageCode: $1) } },
            onRevealAudio: { if self.privateState.accepts(projection) { self.revealCapturedAudio($0) } },
            onRecordAgain: { if self.privateState.accepts(projection) { self.recordAgain($0) } },
            onCopyTranscript: { self.privateState.accepts(projection) && self.copyTranscript($0, includeEchoes: $1) },
            onExportTranscript: { if self.privateState.accepts(projection) { self.exportTranscript($0, format: $1, includeEchoes: $2) } },
            onReassignSegments: { if self.privateState.accepts(projection) { self.reassignSegments(source: $0, segmentIDs: $1, to: $2) } },
            onEditTranscriptSegments: { source, edits, speakerID in
                guard self.privateState.accepts(projection) else { return nil }
                return await self.editTranscriptSegments(source: source, edits: edits, speakerID: speakerID)
            },
            // The page tells it on every tab, and the list tells it to a reader who has left the meeting.
            onLoseDraft: { if self.privateState.accepts(projection) { self.privateState.actionErrorMessage = $0 } },
            onNameUnknownSegment: { if self.privateState.accepts(projection) { self.nameUnknownSegment(source: $0, segmentIDs: $1, displayName: $2) } },
            onUndoCorrection: { source in
                guard self.privateState.accepts(projection) else { return false }
                return await self.undoTranscriptCorrection(source: source)
            },
            onRenameSession: { if self.privateState.accepts(projection) { self.renameMeetingSession(source: $0, to: $1) } },
            onAssignSpeakers: { source, edits in
                guard self.privateState.accepts(projection) else { return nil }
                return self.assignSpeakers(source: source, edits: edits)
            },
            canUndoCorrection: {
                self.privateState.accepts(projection)
                    && (self.historySnapshot.isSavingCorrections(of: $0) || self.coordinator.canUndoCorrection(sessionID: $0))
            },
            isQuiescent: self.coordinator.isQuiescent && self.summaryActivity.selectionLock == nil,
            canRenameSession: {
                self.privateState.accepts(projection) && (self.historySnapshot.isSavingEdits || self.coordinator.canRenameSession($0))
            },
            canEditSession: {
                self.privateState.accepts(projection)
                    && self.coordinator.canMutateSession($0, afterOtherEdits: self.historySnapshot.isSavingEdits)
            },
            isWaitingForProcessing: { self.coordinator.waitingProcessing.contains($0) },
            onRepairSetup: {
                guard self.privateState.accepts(projection) else { return }
                guard let issue = readiness.repairIssue else { self.openMeetingSettings(); return }
                guard issue == self.readiness.repairIssue else { return }
                issue.repair(
                    requestMicrophone: { self.privateState.run { _ in await self.refreshSources(requestPermissions: true, for: issue) } },
                    microphoneSettings: Self.openMicrophoneSettings,
                    screenSettings: self.openScreenRecordingSettings,
                    recordingSettings: self.openMeetingSettings
                )
            },
            onOpenScreenAccess: { if self.privateState.accepts(projection) { self.openScreenRecordingSettings() } },
            onEditSetup: { if self.privateState.accepts(projection) { self.openMeetingSettings() } },
            canRetranscribe: (self.coordinator.isQuiescent || self.coordinator.canQueueProcessing)
                && self.summaryActivity.selectionLock == nil,
            // Another meeting opened meanwhile is not the one being retried.
            isRetrying: self.isRetrying && !self.pageFocus.isLeft,
            onCloseSelection: self.closeCanvasAction.map { action in
                { if self.privateState.accepts(projection) { action() } }
            },
            summaryASRService: self.asrService,
            onOpenIntegrations: self.openMeetingIntegrations,
            onSetLocalUserSpeaker: { if self.privateState.accepts(projection) { self.setLocalUserSpeaker(source: $0, speakerID: $1) } },
            isPaused: self.coordinator.isPaused,
            onTogglePause: {
                guard self.coordinator.activeSession?.id == activeSessionID else { return }
                self.coordinator.setPaused(!self.coordinator.isPaused)
            },
            isPillHidden: self.isRecordingPillHidden,
            onShowPill: { MeetingRecordingPillController.shared.restorePill() },
            calendarChoices: self.coordinator.calendarChoices,
            onChooseCalendarEvent: { if self.privateState.accepts(projection) { self.chooseCalendarEvent(source: $0, event: $1) } },
            onDeclineCalendarEvent: { if self.privateState.accepts(projection) { self.declineCalendarEvent(source: $0) } },
            resumingSummarySessionID: self.resumingSummarySessionID,
            onAutoGenerateTitle: self.autoGenerateTitleAction.map { action in
                { if self.privateState.accepts(projection) { action($0) } }
            },
            titlesBeingGenerated: self.coordinator.titlesBeingGenerated
        )
        .searched(for: self.privateState.searchText, in: self.privateState.selectedHistorySessionID)
        .environment(\.readTranscriptAgain, self.historySnapshot.unreadableID == nil ? nil : { self.historySnapshot.readOpenedAgain() })
    }

    private var canvasState: MeetingTranscriptionCanvasState {
        self.savedCanvasState.showing(self.historySnapshot.edited)
    }

    private var savedCanvasState: MeetingTranscriptionCanvasState {
        guard self.profileService.isPrivateDataVisible else { return .setup(isStarting: false, recentSession: nil) }
        if let selectedMeeting, self.isCaptureIdle || self.pageFocus.isLeft {
            return .history(selectedMeeting)
        }
        // The meeting works on behind the list, another meeting or the setup of the next recording.
        if self.pageFocus.isLeft { return .setup(isStarting: self.isStarting, recentSession: nil) }

        return MeetingTranscriptionCanvasState.coordinatorCanvas(
            state: self.coordinator.state,
            activeSession: self.coordinator.activeSession,
            latestCompletedSession: self.coordinator.latestCompletedSession,
            trackHealth: self.coordinator.trackHealth,
            liveTranscript: self.coordinator.liveTranscript,
            isStarting: self.isStarting,
            isStopping: self.isStopping
        )
    }

    static func summarySessionSelection(active: MeetingSession?, selectedID: MeetingSessionID?,
                                        history: [MeetingSession], resumed: MeetingSession?) -> MeetingSession? {
        guard let selectedID else { return nil }
        // The meeting being summarized shows before history loads, and also when it is kept only in memory.
        let whole = [active, resumed].compactMap { $0 }.filter { $0.id == selectedID && !$0.isLocalContentConcealed }
        guard let listed = history.first(where: { $0.id == selectedID && !$0.isLocalContentConcealed }) else { return whole.first }
        // Pichi: a result that just finished is still whole there while the list has to read its transcript.
        return listed.needsTranscript ? whole.first { $0.updatedAt == listed.updatedAt } ?? listed : listed
    }

    private var selectedMeeting: MeetingSession? {
        Self.summarySessionSelection(
            active: self.appServices.activeMeetingSummarySession.map(self.historySnapshot.edited),
            selectedID: self.route.meetingID,
            history: self.historySnapshot.sessions,
            // A result that just finished may not be in the loaded history yet.
            resumed: (self.coordinator.latestCompletedSession.flatMap { $0.id == self.route.meetingID ? $0 : nil }
                ?? self.privateState.resumedSummarySession).map(self.historySnapshot.edited)
        )
    }

    private func reattachActiveSummary() {
        guard self.privateState.capture() != nil else { return }
        guard let session = self.appServices.activeMeetingSummarySession, !session.isLocalContentConcealed,
              self.privateState.leftSummarySessionID != session.id else { return }
        self.privateState.resumedSummarySession = session
        self.route = .meeting(session.id)
    }

    private var closeCanvasAction: (() -> Void)? {
        guard self.isCaptureIdle || self.pageFocus.isLeft else { return nil }
        return self.goHome
    }

    /// A running summary reads this meeting, so its words and files wait. Every other meeting is free.
    private func isSummarized(_ id: MeetingSessionID) -> Bool {
        let templates = self.appServices.meetingSummaryGeneration
        return self.appServices.activeMeetingSummarySession?.id == id || (templates.isRunning && templates.request?.sessionID == id)
    }

    /// A page left while its summary is written does not come back by itself.
    private func leaveSummary(for opened: MeetingSessionID? = nil) {
        let active = self.appServices.activeMeetingSummarySession?.id
        self.privateState.leftSummarySessionID = active == opened ? nil : active
    }

    private var pageFocus: MeetingPageFocus {
        MeetingPageFocus(state: self.coordinator.state, leftSessionIDs: self.privateState.leftSessionIDs,
                         isWaiting: { self.coordinator.waitingProcessing.contains($0) })
    }

    /// A transcription that failed while the page showed something else.
    private var unseenFailureID: MeetingSessionID? {
        guard self.pageFocus.isLeft, self.coordinator.isQuiescent else { return nil }
        switch self.coordinator.state {
        case let .interrupted(id), let .failed(.some(id), _): return id
        default: return nil
        }
    }

    private var isCaptureIdle: Bool {
        switch self.coordinator.state {
        case .idle, .completed, .interrupted, .failed:
            return true
        case .preparing, .recording, .recordingDegraded, .stopping, .processing:
            return false
        }
    }

    private var effectiveCaptureMode: MeetingCaptureMode {
        self.privateState.setupDraft.mode
    }

    private var readiness: MeetingSetupReadiness {
        let microphoneStatus = self.cachedMicrophoneStatus
        let microphoneReady = microphoneStatus == .authorized
        let applicationResolved = self.privateState.setupDraft.applicationAudioScope == .systemAudio || (try? self.privateState.setupDraft.resolvedRecordingApplication(
            from: self.applications.map(\.identity),
            automaticTarget: self.appServices.meetingAutomaticTarget
        )) != nil
        let meetingAudioReady = self.privateState.setupDraft.mode == .inRoom || (applicationResolved && self.cachedScreenCaptureAccess)
        let modelReady = self.cachedModelReady
        // A transcription makes room for the recording, so it is not a reason to wait.
        let conflictingActivity = self.asrService.activeExclusiveActivity.flatMap {
            $0 == .meeting && self.coordinator.canStartNewRecording ? nil : $0
        }
        let activityReady = conflictingActivity == nil

        let microphoneStatusText: String
        switch microphoneStatus {
        case .authorized:
            microphoneStatusText = self.microphones.isEmpty ? AppLocalization.text("No microphone found") : AppLocalization.text("Ready")
        case .notDetermined:
            microphoneStatusText = AppLocalization.text("Access required")
        case .denied:
            microphoneStatusText = AppLocalization.text("Access denied")
        case .restricted:
            microphoneStatusText = AppLocalization.text("Access restricted")
        @unknown default:
            microphoneStatusText = AppLocalization.text("Access unavailable")
        }

        let needsScreenAccess = self.privateState.setupDraft.mode == .onlineCall && !self.cachedScreenCaptureAccess
        let sourceIssue = MeetingSetupReadiness.SourceIssue.first(
            microphone: microphoneStatus,
            hasMicrophone: !self.microphones.isEmpty,
            selected: self.privateState.setupDraft.selectedMicrophoneID != nil,
            needsScreenAccess: needsScreenAccess
        )
        let blockingMessage: String?
        if self.isRefreshingSources {
            blockingMessage = AppLocalization.text("Checking recording access and sources.")
        } else if let conflictingActivity {
            blockingMessage = AppLocalization.format("Wait for the active %@ to finish.", AppLocalization.text(conflictingActivity.displayName))
        } else if let sourceIssue {
            blockingMessage = sourceIssue.message
        } else if self.privateState.setupDraft.mode == .onlineCall && !applicationResolved {
            blockingMessage = self.privateState.setupDraft.usesAutomaticApplication
                ? AppLocalization.text("Choose an app under Computer audio or turn it off to record in the room.")
                : AppLocalization.text("Open the selected app or choose another computer audio source.")
        } else if !self.cachedStorageReady {
            let trackCount = MeetingPCMStoragePolicy.trackCount(for: self.effectiveCaptureMode)
            blockingMessage = AppLocalization.format("Free at least %@ of storage before recording.", MeetingPCMStoragePolicy.requiredFreeSpaceDescription(trackCount: trackCount))
        } else if !CPUArchitecture.isAppleSilicon
            && (!self.isRegisteredMeetingProviderSelected || self.meetingModel.requiresAppleSilicon) {
            blockingMessage = AppLocalization.text("Select a compatible meeting model for Intel.")
        } else {
            blockingMessage = nil
        }

        return MeetingSetupReadiness(
            isCheckingSources: self.isRefreshingSources,
            meetingAudioStatus: meetingAudioReady ? AppLocalization.text("Ready")
                : (self.cachedScreenCaptureAccess ? AppLocalization.text("Source unavailable") : AppLocalization.text("Access required")),
            meetingAudioReady: meetingAudioReady,
            microphoneStatus: microphoneStatusText,
            microphoneReady: microphoneReady && !self.microphones.isEmpty,
            modelStatus: self.isRegisteredMeetingProviderSelected
                ? (modelReady
                    ? (self.cachedSpeakerModelReady
                        ? AppLocalization.format("%@ and speaker model installed", self.meetingModel.displayName)
                        : AppLocalization.format("%@ installed · automatic speaker separation unavailable", self.meetingModel.displayName))
                    : AppLocalization.format("Import %@ in Speech & AI before transcription", self.meetingModel.displayName))
                : (modelReady ? AppLocalization.text("Speaker model installed · transcription prepares after Stop") : AppLocalization.text("Speaker model downloads before transcription")),
            modelReady: modelReady,
            storageStatus: self.cachedStorageStatus.text(language: PichiInterfaceLanguage(rawValue: self.interfaceLocale.identifier) ?? .russian),
            storageReady: self.cachedStorageReady,
            activityStatus: conflictingActivity.map { AppLocalization.format("Wait for %@", AppLocalization.text($0.displayName)) } ?? AppLocalization.text("Ready"),
            activityReady: activityReady,
            showMicrophoneSettingsAction: sourceIssue == .microphoneSettings,
            showScreenRecordingSettingsAction: needsScreenAccess,
            blockingMessage: blockingMessage,
            sourceIssue: sourceIssue
        )
    }

    /// The model meetings transcribe with, which differs from a dictation-only selection.
    private var meetingModel: SettingsStore.SpeechModel {
        SettingsStore.SpeechModel(rawValue: PichiMeetingProviderFactory.meetingModelID(for: self.settings))
            ?? self.settings.selectedSpeechModel
    }

    private var isRegisteredMeetingProviderSelected: Bool {
        PichiMeetingProviderFactory.registeredLanguageCodes(for: self.meetingModel.rawValue) != nil
    }

    private func refreshSourcesFromUserAction() {
        let issue = self.readiness.repairIssue
        self.privateState.run { _ in await self.refreshSources(requestPermissions: true, for: issue) }
    }

    @MainActor
    private func refreshModelReadiness() async {
        guard let stamp = self.privateState.capture() else { return }
        self.modelReadinessRevision += 1
        let revision = self.modelReadinessRevision
        let selectedModelID = self.settings.selectedSpeechModel.rawValue
        let meetingModel = self.meetingModel
        let meetingModelID = meetingModel.rawValue
        let registered = PichiMeetingProviderFactory.registeredBackendDescriptor(for: meetingModelID) != nil
        let requiresAppleSilicon = meetingModel.requiresAppleSilicon
        let (ready, speakerReady) = await Task.detached(priority: .utility) {
            let speakerReady = CPUArchitecture.isAppleSilicon && (try? MeetingNemotronModelLocator().locate()) != nil
            let providerReady = registered ? (await PichiMeetingProviderFactory.registeredModelsExistOnDisk(for: meetingModelID) ?? false) : speakerReady
            return (providerReady && (!requiresAppleSilicon || CPUArchitecture.isAppleSilicon), speakerReady)
        }.value
        // An older check must not overwrite an import completion's newer result.
        guard self.privateState.accepts(stamp), self.modelReadinessRevision == revision,
              self.settings.selectedSpeechModel.rawValue == selectedModelID else { return }
        self.cachedModelReady = ready
        self.cachedSpeakerModelReady = speakerReady
    }

    /// How a page visit refreshes its data. The parent checks again at most every 30 seconds.
    enum PageRefresh: Equatable {
        case full, afterSettling, skip
    }

    /// A profile transition empties the history snapshot, so the next visit loads it in full.
    static func pageRefresh(lastRefresh: Date?, historyLoaded: Bool, now: Date = Date()) -> PageRefresh {
        guard let lastRefresh, historyLoaded else { return .full }
        return now.timeIntervalSince(lastRefresh) >= 30 ? .afterSettling : .skip
    }

    @MainActor
    private func refreshPageData() async {
        switch Self.pageRefresh(lastRefresh: self.lastSourceRefresh, historyLoaded: self.historySnapshot.hasLoaded) {
        case .skip:
            return
        case .afterSettling:
            // The cached setup is on screen, so the check can wait for the page to settle.
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
        case .full:
            self.privateState.pendingSourceChoiceRefresh = true
            self.applyPendingSourceChoiceRefresh()
        }
        guard !Task.isCancelled, self.settings.fluidMeetEnabled else { return }
        self.lastSourceRefresh = Date()
        async let sources: Void = self.refreshSources(requestPermissions: false)
        await self.loadMeetingHistory()
        await sources
    }

    @MainActor
    private func refreshSources(requestPermissions: Bool, for issue: MeetingSetupReadiness.SourceIssue? = nil) async {
        guard let stamp = self.privateState.capture() else { return }
        guard SettingsStore.shared.fluidMeetEnabled, !self.isRefreshingSources else { return }
        self.isRefreshingSources = true
        await self.refreshModelReadiness()
        guard self.privateState.accepts(stamp) else { self.isRefreshingSources = false; return }
        self.refreshCachedReadiness()
        defer {
            self.refreshCachedReadiness()
            self.isRefreshingSources = false
        }

        self.privateState.actionErrorMessage = nil

        if requestPermissions, issue == .requestMicrophone, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await Self.requestMicrophoneAccess()
            guard self.privateState.accepts(stamp) else { return }
        }

        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            let snapshot = await MeetingCaptureSourceCatalog.microphoneSnapshot()
            guard self.privateState.accepts(stamp) else { return }
            let identities = snapshot.identities
            self.cachedSystemDefaultMicrophoneUID = snapshot.defaultCoreAudioUID
            self.microphones = identities.map(MeetingMicrophoneOption.init)
            self.selectPreferredMicrophone(from: identities, systemDefaultUID: snapshot.defaultCoreAudioUID)
        } else {
            self.microphones = []
            self.privateState.setupDraft.selectedMicrophoneID = nil
        }

        // The audio menu is available even when computer audio is currently off.
        // Never prompt for screen permission merely because an in-room source was chosen.
        if requestPermissions, issue == .screenSettings, self.privateState.setupDraft.mode == .onlineCall,
           self.cachedMicrophoneStatus == .authorized, !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }

        guard CGPreflightScreenCaptureAccess() else {
            self.applications = []
            return
        }

        do {
            let identities = try await MeetingCaptureSourceCatalog.availableApplications()
            let icons = await MeetingApplicationIcon.snapshot(bundleIdentifiers: identities.map(\.bundleIdentifier))
            guard self.privateState.accepts(stamp) else { return }
            let choices = MeetingRecordingSourceResolver.applicationChoices(from: identities)
            self.applications = (identities + choices).map { MeetingApplicationOption(identity: $0, icon: icons[$0.bundleIdentifier]) }
            self.selectPreferredApplication(from: identities)
        } catch {
            guard self.privateState.accepts(stamp) else { return }
            self.applications = []
            self.privateState.actionErrorMessage = error.localizedDescription
        }
    }

    /// Keeps the title following the selected app/mode until the user types their own.
    private func regenerateDefaultTitleIfNeeded() {
        guard self.privateState.capture() != nil else { return }
        guard !self.privateState.setupDraft.titleWasEdited else { return }
        let applicationName = self.applications.first(where: { $0.id == self.privateState.setupDraft.selectedApplicationID })?.identity.displayName
        self.privateState.setupDraft.title = MeetingTranscriptionSetupDraft.defaultTitle(
            mode: self.privateState.setupDraft.mode,
            applicationDisplayName: applicationName
        )
    }

    private func resetDraftTitleToDefault() {
        self.privateState.setupDraft.titleWasEdited = false
        self.regenerateDefaultTitleIfNeeded()
    }

    private func selectPreferredMicrophone(
        from identities: [MeetingMicrophoneIdentity],
        systemDefaultUID: String?
    ) {
        let savedChoice = MeetingRecordingSourcePromptController.shared.pageMicrophone?.microphone
        if self.privateState.setupDraft.applyExplicitMicrophone(savedChoice, from: identities) { return }
        if let selectedID = self.privateState.setupDraft.selectedMicrophoneID,
           identities.contains(where: { $0.captureDeviceID == selectedID })
        {
            return
        }

        let defaults = SettingsStore.shared.meetingRecordingDefaults
        let savedMicrophone = defaults.savedMicrophone(in: identities)
        let preferredInputUID = SettingsStore.shared.preferredInputDeviceUID
        // Default preselection follows the system's current input, not the remembered device.
        let selection = MeetingMicrophonePreselection.select(
            identities: identities,
            savedDeviceID: savedMicrophone?.captureDeviceID,
            savedRole: defaults.microphoneRole,
            systemDefaultUID: systemDefaultUID,
            preferredInputUID: preferredInputUID,
            systemDefaultCaptureID: nil
        )
        self.privateState.setupDraft.selectedMicrophoneID = selection.deviceID
    }

    private func selectPreferredApplication(from identities: [MeetingApplicationIdentity]) {
        self.privateState.setupDraft.refreshApplicationSelection(from: identities, automaticTarget: self.appServices.meetingAutomaticTarget)
    }

    private func startRecording() {
        guard let stamp = self.privateState.capture() else { return }
        guard !self.isStarting, !MeetingScreenRecorder.shared.phase.busy else { return }
        let prompt = MeetingRecordingSourcePromptController.shared
        self.privateState.setupDraft.commitMicrophoneChoice(to: prompt)
        let choice = prompt.pageMicrophone
        if self.privateState.setupDraft.mode == .onlineCall,
           self.privateState.setupDraft.applicationAudioScope == .selectedApplication,
           self.privateState.setupDraft.selectedApplicationID == nil {
            prompt.handleShortcut(
                microphoneID: self.privateState.setupDraft.selectedMicrophoneID,
                pageMicrophone: choice,
                windowVideo: self.windowVideo
            )
            return
        }
        let readiness = self.readiness
        guard readiness.activityReady,
              readiness.storageReady,
              readiness.microphoneReady,
              readiness.meetingAudioReady,
              let configuration = self.captureConfiguration,
              let recordingDefaults = try? self.privateState.setupDraft.recordingDefaults(
                  microphone: configuration.microphone,
                  applications: self.applications.map(\.identity)
              )
        else {
            self.privateState.actionErrorMessage = readiness.blockingMessage.map(AppLocalization.text) ?? AppLocalization.text("Finish meeting setup before recording.")
            return
        }
        self.isStarting = true
        self.windowVideo = nil
        self.privateState.actionErrorMessage = nil
        let defaultsBeforeStart = self.settings.meetingRecordingDefaults

        Task {
            defer { self.isStarting = false }
            guard self.privateState.accepts(stamp) else { return }
            do {
                await self.notes.flushAndWait()
                try await prompt.startFromPage(choice, microphone: configuration.microphone, available: {
                    await MeetingCaptureSourceCatalog.microphoneSnapshot().identities
                }) {
                    guard self.privateState.accepts(stamp), !self.privateState.pendingBackupSetupRefresh else { throw CancellationError() }
                    _ = try await self.coordinator.startRecording(configuration: configuration)
                }
                guard self.privateState.accepts(stamp) else { return }
                // A restore or another window's settings change supersedes this older start.
                if !self.privateState.pendingBackupSetupRefresh, self.settings.meetingRecordingDefaults == defaultsBeforeStart {
                    self.settings.meetingRecordingDefaults = recordingDefaults
                }
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
        }
    }

    private var captureConfiguration: MeetingCaptureConfiguration? {
        let title = self.privateState.setupDraft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty,
              let microphoneOption = self.microphones.first(where: { $0.id == self.privateState.setupDraft.selectedMicrophoneID })
        else {
            return nil
        }

        var microphone = microphoneOption.identity
        microphone.role = .unknown

        let application: MeetingApplicationIdentity?
        do {
            application = try self.privateState.setupDraft.resolvedRecordingApplication(
                from: self.applications.map(\.identity),
                automaticTarget: self.appServices.meetingAutomaticTarget
            )
        } catch { return nil }

        var configuration = MeetingCaptureConfiguration(
            mode: self.privateState.setupDraft.mode,
            title: title,
            languageCode: self.privateState.setupDraft.languageCode,
            platform: application.map {
                MeetingPlatformProfile(identifier: $0.bundleIdentifier, displayName: $0.displayName)
            },
            application: application,
            applicationAudioScope: self.privateState.setupDraft.mode == .onlineCall ? self.privateState.setupDraft.applicationAudioScope : nil,
            microphone: microphone,
            timestampDefaultTitle: !self.privateState.setupDraft.titleWasEdited
        )
        if let video = self.windowVideo {
            guard MeetingScreenRecorder.allowed, video.generation == PrivateProfileStorage.current.generation,
                  configuration.mode == .onlineCall || video.screenTarget != nil else { return nil }
            configuration.windowVideo = video
        }
        return self.settings.applyingMeetingRecordingPreferences(to: configuration)
    }

    private func stopAndTranscribe(expectedSessionID: MeetingSessionID?) {
        guard let expectedSessionID, self.coordinator.activeSession?.id == expectedSessionID else { return }
        let stamp = self.privateState.capture()
        guard !self.isStopping else { return }
        self.notes.flush()
        self.isStopping = true
        self.privateState.actionErrorMessage = nil
        // Stop is an explicit "show me my meeting"; an open meeting must not hijack the outcome.
        self.route = .home
        self.privateState.leftSessionIDs = []
        Task {
            defer { self.isStopping = false }
            guard self.coordinator.activeSession?.id == expectedSessionID else { return }
            do {
                _ = try await self.coordinator.stopAndTranscribe()
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func retryProcessingSession(id: MeetingSessionID, restarting: Bool = false, languageCode: String? = nil) {
        guard let stamp = self.privateState.capture() else { return }
        guard self.summaryActivity.selectionLock == nil else { return MeetingSummaryActivityCoordinator.presentBusyError() }
        if self.coordinator.canQueueProcessing, id != self.pageFocus.busySessionID {
            self.queueProcessing(id: id, restarting: restarting, languageCode: languageCode)
            return
        }
        guard !self.isRetrying else { return }
        self.isRetrying = true
        self.privateState.actionErrorMessage = nil
        self.route = .home
        self.privateState.leftSessionIDs = []
        Task {
            defer { self.isRetrying = false }
            guard self.privateState.accepts(stamp) else { return }
            do {
                await self.notes.flushAndWait()
                if restarting {
                    _ = try await self.coordinator.restartProcessing(sessionID: id)
                } else {
                    _ = try await self.coordinator.retryProcessing(sessionID: id, languageCode: languageCode)
                }
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
            guard self.privateState.accepts(stamp) else { return }
            await self.loadMeetingHistory()
        }
    }

    /// The list shows the queued meeting as waiting; it starts by itself after the one being finished.
    private func queueProcessing(id: MeetingSessionID, restarting: Bool, languageCode: String?) {
        // Starting over discards saved steps, so it is never left to happen later unattended.
        guard !restarting, self.coordinator.queueProcessing(sessionID: id, languageCode: languageCode) else {
            self.privateState.actionErrorMessage = MeetingCoordinatorError.activityInProgress.localizedDescription
            return
        }
        self.privateState.actionErrorMessage = nil
        self.leaveBusyMeeting()
        self.route = .home
    }

    // MARK: - Corrections

    /// Pichi: a correction is on the page from here on, wherever its meeting is shown. Saving it takes its turn after
    /// the ones before it, and neither the page nor the next correction waits for that. Answers why the meeting cannot
    /// be corrected so; a save that fails later brings the saved meeting back and is told by the page.
    @discardableResult
    private func correct(
        _ source: MeetingSession, _ change: @escaping (inout MeetingSession) throws -> Void,
        saving save: @escaping @MainActor (MeetingProfileOwnership) async throws -> MeetingSession
    ) -> String? {
        self.privateState.actionErrorMessage = nil
        do {
            if let edit = try self.historySnapshot.showEdit(of: source, change) { self.saveBehind(edit, of: source, by: save) }
            return nil
        } catch {
            self.privateState.actionErrorMessage = error.localizedDescription
            return error.localizedDescription
        }
    }

    private func saveBehind(_ edit: MeetingHistorySnapshot.TypedEdit, of source: MeetingSession,
                            by save: @escaping @MainActor (MeetingProfileOwnership) async throws -> MeetingSession) {
        Task { if let error = await self.save(edit, of: source, by: save) { self.privateState.actionErrorMessage = error } }
    }

    /// Answers why the edit was not saved.
    private func save(_ edit: MeetingHistorySnapshot.TypedEdit, of source: MeetingSession,
                      by save: @escaping @MainActor (MeetingProfileOwnership) async throws -> MeetingSession) async -> String? {
        defer { self.historySnapshot.dropEdit(edit) }
        return await self.privateState.result { stamp in
            do {
                try await self.historySnapshot.saveEdit(edit) {
                    await self.notes.flushAndWait()
                    await self.coordinator.waitForOtherEdits()
                    let saved = try await save(source.profileOwnership ?? .guest)
                    guard self.privateState.accepts(stamp) else { throw CancellationError() }
                    return saved
                }
                return nil
            } catch {
                guard self.privateState.accepts(stamp) else { return nil }
                // Trying again needs the meeting that is stored now.
                self.privateState.run { _ in await self.loadMeetingHistory() }
                return edit.isUndone ? nil : error.localizedDescription
            }
        }
    }

    private func reassignSegments(source: MeetingSession, segmentIDs: [MeetingTranscriptSegmentID], to speakerID: SessionSpeakerID) {
        self.correct(source) {
            // A paragraph offers only the participants it is not read under.
            _ = try $0.reassignSegments(ids: segmentIDs, to: speakerID) { _ in true }
        } saving: {
            try await self.coordinator.reassignSegments(sessionID: source.id, segmentIDs: segmentIDs, to: speakerID, expectedOwnership: $0)
        }
    }

    private func setLocalUserSpeaker(source: MeetingSession, speakerID: SessionSpeakerID?) {
        self.correct(source) {
            try $0.setLocalUserSpeaker(id: speakerID, speakerNameFormat: AppLocalization.text("Speaker %lld"))
        } saving: {
            try await self.coordinator.setLocalUserSpeaker(sessionID: source.id, speakerID: speakerID, expectedOwnership: $0)
        }
    }

    private func nameUnknownSegment(source: MeetingSession, segmentIDs: [MeetingTranscriptSegmentID], displayName: String) {
        let speakerID = SessionSpeakerID()
        self.correct(source) {
            _ = try $0.nameUnknownSegments(ids: segmentIDs, displayName: displayName, speakerID: speakerID)
        } saving: {
            try await self.coordinator.nameUnknownSegments(sessionID: source.id, segmentIDs: segmentIDs, displayName: displayName,
                                                           speakerID: speakerID, expectedOwnership: $0)
        }
    }

    /// The field waits for the save, so a refusal finds the draft untouched.
    private func editTranscriptSegments(source: MeetingSession, edits: [MeetingTranscriptTextEdit], speakerID: SessionSpeakerID?) async -> String? {
        do {
            let shown = try self.historySnapshot.showEdit(of: source) {
                // Where personal data is hidden, no copy or summary may get the words before the filter has seen them.
                if $0.piiRedactionEnabled != true { _ = try $0.apply(edits, shownUnder: speakerID) }
            }
            guard let edit = shown else { return nil }
            return await self.save(edit, of: source) {
                try await self.coordinator.editTranscriptTexts(sessionID: source.id, edits: edits, shownUnder: speakerID, expectedOwnership: $0)
            }
        } catch {
            return error.localizedDescription
        }
    }

    /// Named under the same profile check as a rename, because the title is saved with the meeting.
    private func autoGenerateMeetingTitle(source: MeetingSession) {
        self.privateState.actionErrorMessage = nil
        self.privateState.run { stamp in
            do {
                await self.notes.flushAndWait()
                let saved = try await self.coordinator.autoGenerateTitle(sessionID: source.id, expectedOwnership: source.profileOwnership ?? .guest)
                guard self.privateState.accepts(stamp) else { return }
                self.historySnapshot.applyCommitted(saved)
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
        }
    }

    /// Calendar choices change only the live recording, under the same profile check as a rename.
    private func chooseCalendarEvent(source: MeetingSession, event: MeetingCalendarEvent) {
        self.privateState.actionErrorMessage = nil
        self.privateState.run { stamp in
            do {
                await self.notes.flushAndWait()
                let saved = try await self.coordinator.chooseCalendarEvent(event, sessionID: source.id, expectedOwnership: source.profileOwnership ?? .guest)
                guard self.privateState.accepts(stamp) else { return }
                self.historySnapshot.applyCommitted(saved)
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func declineCalendarEvent(source: MeetingSession) {
        self.privateState.actionErrorMessage = nil
        self.privateState.run { stamp in
            do {
                await self.notes.flushAndWait()
                let saved = try await self.coordinator.declineCalendarEvent(sessionID: source.id, expectedOwnership: source.profileOwnership ?? .guest)
                guard self.privateState.accepts(stamp) else { return }
                self.historySnapshot.applyCommitted(saved)
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func assignSpeakers(source: MeetingSession, edits: MeetingSpeakerEdits) -> String? {
        let refusal = self.correct(source) {
            try $0.apply(edits)
        } saving: {
            try await self.coordinator.editSpeakers(sessionID: source.id, edits: edits, expectedOwnership: $0)
        }
        // The window with the names tells it.
        self.privateState.actionErrorMessage = nil
        return refusal
    }

    private func renameMeetingSession(source: MeetingSession, to title: String) {
        // The title is on screen from here on, wherever this meeting is shown.
        guard let typed = self.historySnapshot.showTitle(title, for: source.id) else { return }
        self.privateState.actionErrorMessage = nil
        self.saveBehind(typed, of: source) {
            try await self.coordinator.renameSession(sessionID: source.id, to: title, expectedOwnership: $0)
        }
    }

    /// Answers whether there is more to undo.
    private func undoTranscriptCorrection(source: MeetingSession) async -> Bool {
        let stamp = self.privateState.capture()
        self.privateState.actionErrorMessage = nil
        if let edit = self.historySnapshot.showUndo(in: source, ofSaved: self.coordinator.correctionUndo(sessionID: source.id)),
           let error = await self.save(edit, of: source, by: {
               try await self.coordinator.undoTranscriptCorrection(sessionID: source.id, expectedOwnership: $0)
           }) { self.privateState.actionErrorMessage = error }
        return self.privateState.accepts(stamp)
            && (self.historySnapshot.isSavingCorrections(of: source.id) || self.coordinator.canUndoCorrection(sessionID: source.id))
    }

    private func deleteSession(source: MeetingSession) {
        guard !self.isSummarized(source.id) else { return MeetingSummaryActivityCoordinator.presentBusyError() }
        self.privateState.pendingDeleteSession = nil
        self.privateState.actionErrorMessage = nil
        self.privateState.run { stamp in
            do {
                await self.notes.flushAndWait()
                try await self.coordinator.deleteSession(id: source.id, expectedOwnership: source.profileOwnership ?? .guest)
                guard self.privateState.accepts(stamp) else { return }
                if self.route == .meeting(source.id) { self.route = .home }
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
            guard self.privateState.accepts(stamp) else { return }
            await self.loadMeetingHistory()
        }
    }

    private func deleteAudio(source: MeetingSession) {
        guard !self.isSummarized(source.id) else { return MeetingSummaryActivityCoordinator.presentBusyError() }
        self.privateState.pendingDeleteAudioSession = nil
        self.privateState.actionErrorMessage = nil
        self.privateState.run { stamp in
            do {
                await self.notes.flushAndWait()
                _ = try await self.coordinator.deleteAudio(sessionID: source.id, expectedOwnership: source.profileOwnership ?? .guest)
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
            guard self.privateState.accepts(stamp) else { return }
            await self.loadMeetingHistory()
        }
    }

    private func recordAgain(_ session: MeetingSession) {
        guard !session.isLocalContentConcealed else { return }
        guard let stamp = self.privateState.capture() else { return }
        guard self.summaryActivity.selectionLock == nil else { return MeetingSummaryActivityCoordinator.presentBusyError() }
        guard let configuration = self.recordAgainConfiguration(from: session) else { return }
        self.privateState.actionErrorMessage = nil
        Task {
            guard self.privateState.accepts(stamp) else { return }
            do {
                await self.notes.flushAndWait()
                _ = try await self.coordinator.recordAgain(from: session.id, configuration: configuration)
                guard self.privateState.accepts(stamp) else { return }
                self.route = .home
                self.resetDraftTitleToDefault()
                await self.loadMeetingHistory()
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = error.localizedDescription
            }
        }
    }

    private func recordAgainConfiguration(from session: MeetingSession) -> MeetingCaptureConfiguration? {
        guard let microphone = self.resolvedMicrophone(for: session) else {
            self.privateState.actionErrorMessage = AppLocalization.text("microphone unavailable")
            return nil
        }
        var application: MeetingApplicationIdentity?
        if session.mode == .onlineCall, session.effectiveApplicationAudioScope == .selectedApplication {
            guard let bundleIdentifier = session.capturedApplication?.bundleIdentifier,
                  let resolved = self.applications.first(where: { $0.identity.bundleIdentifier == bundleIdentifier })
            else {
                self.privateState.actionErrorMessage = AppLocalization.text("app not running")
                return nil
            }
            application = resolved.identity
        }
        let configuration = MeetingCaptureConfiguration(
            mode: session.mode,
            title: session.automaticTitleBase ?? session.title,
            languageCode: session.languageCode,
            platform: session.platform,
            application: application,
            applicationAudioScope: session.applicationAudioScope,
            microphone: microphone,
            timestampDefaultTitle: session.automaticTitleBase != nil
        )
        return self.settings.applyingMeetingRecordingPreferences(to: configuration)
    }

    private func resolvedMicrophone(for session: MeetingSession) -> MeetingMicrophoneIdentity? {
        if let coreAudioUID = session.selectedMicrophone.coreAudioUID,
           let match = self.microphones.first(where: { $0.identity.coreAudioUID == coreAudioUID })
        {
            var identity = match.identity
            identity.role = .unknown
            return identity
        }
        guard let match = self.microphones.first(where: { $0.identity.captureDeviceID == session.selectedMicrophone.captureDeviceID }) else {
            return nil
        }
        var identity = match.identity
        identity.role = .unknown
        return identity
    }

    private func revealCapturedAudio(_ session: MeetingSession) {
        guard !session.isLocalContentConcealed else { return }
        self.privateState.run { stamp in
            do {
                // Reload fresh: the passed-in session may predate a since-completed audio deletion.
                let loaded = try await MeetingSessionStore.shared.loadExistingSource(id: session.id,
                    expectedOwnership: session.profileOwnership ?? .guest)
                guard self.privateState.accepts(stamp) else { return }
                guard let source = loaded else {
                    self.privateState.actionErrorMessage = AppLocalization.text("Captured audio could not be revealed: recording no longer on disk.")
                    return
                }
                let freshSession = source.session
                guard !freshSession.isLocalContentConcealed,
                      freshSession.retention.audioDeletedAt == nil,
                      freshSession.hasFinalizedAudio
                else {
                    self.privateState.actionErrorMessage = AppLocalization.text("Captured audio could not be revealed: audio for this recording has been deleted.")
                    return
                }
                let directory = source.directory
                guard let firstAudioURL = MeetingAudioPresentation.firstPlaybackURL(
                    in: freshSession,
                    directory: directory
                ) else {
                    self.privateState.actionErrorMessage = AppLocalization.text("Captured audio is still preparing or is no longer available on disk.")
                    return
                }
                NSWorkspace.shared.activateFileViewerSelecting([firstAudioURL])
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = AppLocalization.format("Captured audio could not be revealed: %@", error.localizedDescription)
            }
        }
    }

    private func exportAudio(_ session: MeetingSession) {
        guard !session.isLocalContentConcealed else { return }
        guard let projection = self.privateState.capture() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = AppLocalization.text("Choose")
        self.privateState.retainPanel(panel)
        defer { self.privateState.releasePanel() }
        guard panel.runModal() == .OK, self.privateState.accepts(projection), let destinationFolder = panel.url else { return }

        self.privateState.actionErrorMessage = nil
        self.privateState.run(isExport: true) { stamp in
            // Pichi: taken before the files are looked up, so none of them is replaced during the export.
            let reading = MeetingAudioReading(session.id)
            defer { withExtendedLifetime(reading) {} }
            do {
                // Reload fresh: the passed-in session may predate a since-completed audio deletion.
                let loaded = try await self.historySnapshot.storedSource(of: session, in: MeetingSessionStore.shared)
                guard self.privateState.accepts(stamp) else { return }
                guard let source = loaded else {
                    self.privateState.actionErrorMessage = AppLocalization.text("Export failed: recording no longer on disk.")
                    return
                }
                let freshSession = source.session
                guard !freshSession.isLocalContentConcealed,
                      freshSession.retention.audioDeletedAt == nil,
                      freshSession.hasFinalizedAudio
                else {
                    self.privateState.actionErrorMessage = AppLocalization.text("Export failed: audio for this recording has been deleted.")
                    return
                }
                let sourceDirectory = source.directory
                let profile = stamp.profile
                let exported = try await Self.exportAudioFiles(
                    of: freshSession, from: sourceDirectory, into: destinationFolder,
                    copyItem: { source, destination in
                        guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.current == profile else { throw CancellationError() }
                        try FileManager.default.copyItem(at: source, to: destination)
                    },
                    validatePublication: {
                        guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.current == profile else { throw CancellationError() }
                    }
                )
                guard self.privateState.accepts(stamp) else { return }
                NSWorkspace.shared.activateFileViewerSelecting([exported])
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = AppLocalization.format("Export failed: %@", error.localizedDescription)
            }
        }
    }

    @discardableResult
    nonisolated static func exportAudioFiles(
        of session: MeetingSession, from sourceDirectory: URL, into destinationFolder: URL,
        copyItem: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
        validatePublication: @escaping @Sendable () throws -> Void = {}
    ) async throws -> URL {
        try await MeetingAudioExporter.export(of: session, from: sourceDirectory, into: destinationFolder,
                                              copyItem: copyItem, validatePublication: validatePublication)
    }

    private nonisolated static func sanitizedExportName(_ title: String) -> String {
        MeetingAudioExporter.sanitizedExportName(title)
    }

    private func openMeeting(_ id: MeetingSessionID) {
        guard self.pageFocus.canNavigate else { return }
        self.leaveSummary(for: id)
        self.privateState.actionErrorMessage = nil
        if self.pageFocus.busySessionID == id {
            // The live page shows its progress and then its result.
            self.privateState.leftSessionIDs.remove(id)
            self.route = .home
            return
        }
        self.leaveBusyMeeting()
        self.route = .meeting(id)
    }

    private func openRecordingView() {
        guard self.summaryActivity.selectionLock == nil else { return MeetingSummaryActivityCoordinator.presentBusyError() }
        if self.pageFocus.busySessionID != nil {
            guard self.coordinator.canStartNewRecording, self.privateState.capture() != nil else { return }
            self.leaveBusyMeeting()
            self.prepareNewMeetingDraft()
        } else {
            guard self.isCaptureIdle, self.startNewMeeting() else { return }
        }
        self.route = .newRecording
        self.windowVideo = nil
    }

    /// Stopping and transcription go on without the page.
    private func leaveBusyMeeting() {
        if let id = self.pageFocus.busySessionID { self.privateState.leftSessionIDs.insert(id) }
    }

    /// A transcription that continued after a recording works behind whatever the page shows now,
    /// including the result of that recording.
    private func keepPage(whileContinuing resumed: MeetingWaitingProcessing.Resumed?) {
        guard let resumed, self.profileService.isPrivateDataVisible else { return }
        // The open page waits for exactly this and follows it once it starts.
        guard self.route.meetingID != resumed.sessionID else { return }
        if self.route.meetingID == nil, let finished = resumed.finishedSessionID,
           !self.privateState.leftSessionIDs.contains(finished),
           self.coordinator.latestCompletedSession?.id == finished {
            self.route = .meeting(finished)
        }
        self.privateState.leftSessionIDs.insert(resumed.sessionID)
    }

    /// The meeting opened on the page is transcribed now: the page shows its progress and then its result.
    private func followOpenedMeeting(_ busySessionID: MeetingSessionID?) {
        guard let busySessionID, busySessionID == self.route.meetingID else { return }
        self.privateState.leftSessionIDs.remove(busySessionID)
        self.route = .home
    }

    /// Leaving an open meeting must not resolve a recovery offer waiting underneath it.
    private func goHome() {
        self.leaveSummary()
        // The page of a meeting that has just ended stays under its running summary, and is left with it.
        if case let .completed(finished) = self.coordinator.state, finished == self.route.meetingID, !self.pageFocus.isLeft {
            guard self.startNewMeeting() else { return }
        }
        if self.route.meetingID != nil || self.pageFocus.busySessionID != nil {
            self.privateState.actionErrorMessage = nil
            self.leaveBusyMeeting()
            self.route = .home
        } else if self.startNewMeeting() {
            self.route = .home
        }
    }

    private func startNewMeeting() -> Bool {
        guard self.privateState.capture() != nil else { return false }
        // The result is saved, only the microphone and dictation are still being returned.
        if let id = self.pageFocus.finishingSessionID, !self.coordinator.isQuiescent, self.coordinator.canStartNewRecording {
            self.privateState.leftSessionIDs.insert(id)
            self.prepareNewMeetingDraft()
            return true
        }
        if let id = self.unseenFailureID { self.coordinator.setAsideUnseenFailure(id) }
        do {
            try self.coordinator.resetForNewMeeting()
            self.prepareNewMeetingDraft()
            return true
        } catch {
            self.privateState.actionErrorMessage = error.localizedDescription
            return false
        }
    }

    private func prepareNewMeetingDraft() {
        self.privateState.setupDraft.selectedMicrophoneID = nil
        self.selectPreferredMicrophone(from: self.microphones.map(\.identity), systemDefaultUID: self.cachedSystemDefaultMicrophoneUID)
        self.selectPreferredApplication(from: self.applications.map(\.identity))
        self.resetDraftTitleToDefault()
        self.privateState.actionErrorMessage = nil
    }

    @MainActor
    private func loadMeetingHistory() async {
        guard !Task.isCancelled, self.settings.fluidMeetEnabled else { return }
        guard let stamp = self.privateState.capture() else { return }
        await self.historySnapshot.refresh(afterRestoring: self.coordinator)
        guard self.privateState.accepts(stamp), self.historySnapshot.errorMessage == nil else { return }
        if let id = self.route.meetingID, !self.historySnapshot.sessions.contains(where: { $0.id == id }),
           self.privateState.resumedSummarySession?.id != id
        {
            self.route = .home
        }
    }

    /// Restore updates future setup only; a running meeting
    /// keeps its draft until the existing activity/dismissal events reach a safe point.
    private var canRefreshSetupAfterBackupRestore: Bool {
        self.coordinator.isQuiescent && !self.isStarting && !self.isStopping &&
            !self.isRetrying && !self.isRefreshingSources
    }

    /// Refresh only the future app choice. An open sheet or active capture keeps
    /// its current input until it closes; rapid changes coalesce to the latest choice.
    private func applyPendingSourceChoiceRefresh() {
        guard self.privateState.capture() != nil, self.privateState.pendingSourceChoiceRefresh, self.canRefreshSetupAfterBackupRestore else { return }
        self.privateState.pendingSourceChoiceRefresh = false
        let restored = MeetingTranscriptionSetupDraft(settings: .shared)
        self.privateState.setupDraft.mode = restored.mode
        self.privateState.setupDraft.applicationAudioScope = restored.applicationAudioScope
        self.privateState.setupDraft.usesAutomaticApplication = restored.usesAutomaticApplication
        self.privateState.setupDraft.selectedApplicationBundleIdentifier = restored.selectedApplicationBundleIdentifier
        self.privateState.setupDraft.selectedApplicationID = restored.selectedApplicationID
        self.privateState.setupDraft.applicationSelectionWasEdited = false
        self.selectPreferredApplication(from: self.applications.map(\.identity))
        self.regenerateDefaultTitleIfNeeded()
    }

    private func applyPendingBackupSetupRefresh() {
        guard self.privateState.pendingBackupSetupRefresh, self.canRefreshSetupAfterBackupRestore else { return }
        self.privateState.pendingBackupSetupRefresh = false
        self.loadSavedSetup()
    }

    private func loadSavedSetup() {
        var restoredDraft = MeetingTranscriptionSetupDraft(settings: .shared)
        if self.privateState.setupDraft.titleWasEdited {
            restoredDraft.title = self.privateState.setupDraft.title
            restoredDraft.titleWasEdited = true
        }
        self.privateState.setupDraft = restoredDraft
        self.selectPreferredMicrophone(
            from: self.microphones.map(\.identity),
            systemDefaultUID: self.cachedSystemDefaultMicrophoneUID
        )
        self.selectPreferredApplication(from: self.applications.map(\.identity))
        self.regenerateDefaultTitleIfNeeded()
        self.privateState.setupDraft.applicationSelectionWasEdited = false
        self.privateState.setupDraftBeforeEditing = self.privateState.setupDraft
        self.privateState.draftMeetingAudioRetentionPolicy = SettingsStore.shared.meetingAudioRetentionPolicy
    }

    private func finishRestoredMeetingSettingsIfPending() -> Bool {
        guard self.privateState.pendingBackupSetupRefresh else { return false }
        // A restored backup supersedes the recording preferences currently being edited.
        self.privateState.pendingBackupSetupRefresh = false
        self.loadSavedSetup()
        self.privateState.actionErrorMessage = AppLocalization.text("Settings were restored from a backup. Review them before saving.")
        return true
    }

    private func settingsEditor() -> some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            if let actionErrorMessage = self.privateState.actionErrorMessage {
                Text(actionErrorMessage)
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if self.didLoadSettingsSources {
                self.recordingSettings
                    .id(self.profileService.projectionRevision)
            } else {
                ProgressView(AppBrand.text("Loading FluidMeet settings"))
            }
        }
        // A hidden private profile saves nothing, so its recording settings wait for the unlock.
        .disabled(!self.profileService.isPrivateDataVisible)
        .task(id: self.profileService.projectionRevision) {
            guard !self.didLoadSettingsSources else { return }
            await self.refreshSources(requestPermissions: false)
            guard !Task.isCancelled else { return }
            self.privateState.setupDraftBeforeEditing = self.privateState.setupDraft
            self.didLoadSettingsSources = true
        }
        .onChange(of: self.profileService.projectionRevision) { _, _ in
            // Another profile starts from its own saved setup, never from the previous draft.
            self.privateState.clearPayloads()
            self.didLoadSettingsSources = false
        }
        .onChange(of: self.privateState.setupDraft.mode) { _, _ in
            self.privateState.run { _ in await self.refreshSources(requestPermissions: false) }
        }
        .onChange(of: self.privateState.setupDraft.usesAutomaticApplication) { _, automatic in
            if automatic { self.selectPreferredApplication(from: self.applications.map(\.identity)) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            self.privateState.run { _ in await self.refreshSources(requestPermissions: false) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .settingsBackupDidRestore)) { _ in
            guard self.privateState.capture() != nil else { return }
            self.privateState.pendingBackupSetupRefresh = true
        }
    }

    private var recordingSettings: some View {
        let projection = self.privateState.capture()
        return MeetingRecordingSettings(
            draft: self.$privateState.setupDraft,
            retentionPolicy: self.$privateState.draftMeetingAudioRetentionPolicy,
            applications: self.applications,
            microphones: self.microphones,
            readiness: self.readiness,
            isFirstSetup: !SettingsStore.shared.meetingRecordingDefaults.isConfigured,
            onRefreshSources: self.refreshSourcesFromUserAction,
            onOpenMicrophoneSettings: { Self.openMicrophoneSettings() },
            onOpenScreenRecordingSettings: { self.openScreenRecordingSettings() },
            onOpenVoiceEngine: self.onOpenVoiceEngine,
            onCancel: self.cancelMeetingSettings,
            onSave: { self.privateState.accepts(projection) && self.saveMeetingSettings() },
            onSaveRetentionOnly: { self.privateState.accepts(projection) && self.saveRetentionOnly() },
            onModelImported: { self.privateState.run { _ in await self.refreshModelReadiness() } }
        )
    }

    private func openMeetingIntegrations() {
        self.onOpenSettings(.integrations)
    }

    private func openMeetingSettings() {
        self.onOpenSettings(.recording)
    }

    private func cancelMeetingSettings() {
        if self.finishRestoredMeetingSettingsIfPending() { return }
        self.privateState.setupDraft = self.privateState.setupDraftBeforeEditing
        self.privateState.draftMeetingAudioRetentionPolicy = SettingsStore.shared.meetingAudioRetentionPolicy
        self.privateState.run { _ in await self.refreshSources(requestPermissions: false) }
    }

    /// A storage edit does not configure capture, select inputs or prepare a model.
    private func saveRetentionOnly() -> Bool {
        guard self.settings.fluidMeetEnabled, !self.finishRestoredMeetingSettingsIfPending(),
              self.privateState.capture() != nil else { return false }
        self.applyRetention(previous: self.settings.meetingAudioRetentionPolicy)
        self.privateState.actionErrorMessage = nil
        return true
    }

    private func applyRetention(previous: MeetingAudioRetentionPolicy) {
        let proposed = self.privateState.draftMeetingAudioRetentionPolicy
        guard previous != proposed else { return }
        self.settings.meetingAudioRetentionPolicy = proposed
        self.privateState.run { _ in await self.coordinator.sweepExpiredAudio() }
    }

    private func saveMeetingSettings() -> Bool {
        guard SettingsStore.shared.fluidMeetEnabled, !self.finishRestoredMeetingSettingsIfPending() else { return false }
        guard let microphone = self.microphones.first(where: { $0.id == self.privateState.setupDraft.selectedMicrophoneID }) else {
            self.privateState.actionErrorMessage = AppLocalization.text("Choose an available microphone before saving.")
            return false
        }

        // Persist explicit intent by stable bundle; Automatic clears the saved manual source.
        let settings = SettingsStore.shared
        guard self.privateState.capture() != nil else { return false }
        let application = self.applications.first { $0.id == self.privateState.setupDraft.selectedApplicationID }?.identity
        if self.privateState.setupDraft.applicationSelectionWasEdited,
           self.privateState.setupDraft.mode == .onlineCall,
           self.privateState.setupDraft.applicationAudioScope == .selectedApplication,
           !self.privateState.setupDraft.usesAutomaticApplication, application == nil
        {
            self.privateState.actionErrorMessage = AppLocalization.text("Choose an available audio source or Automatic before saving.")
            return false
        }
        // Preserve a source chosen elsewhere unless this sheet explicitly edited it.
        var defaults = settings.meetingRecordingDefaults.preferringLastPickedApplication(settings.meetingRecentApplication)
        var recentApplication = settings.meetingRecentApplication
        if self.privateState.setupDraft.applicationSelectionWasEdited {
            defaults = self.privateState.setupDraft.applyingSource(to: defaults, application: application)
            if self.privateState.setupDraft.mode == .onlineCall {
                recentApplication = self.privateState.setupDraft.applicationAudioScope == .selectedApplication &&
                    !self.privateState.setupDraft.usesAutomaticApplication ? application : nil
            }
        }
        defaults.isConfigured = true
        defaults.microphoneCaptureDeviceID = microphone.identity.captureDeviceID
        defaults.microphoneCoreAudioUID = microphone.identity.coreAudioUID
        defaults.microphoneRole = .unknown
        defaults.languageCode = self.privateState.setupDraft.languageCode
        settings.saveMeetingRecordingSource(defaults, recentApplication: recentApplication)
        self.privateState.setupDraft.commitMicrophoneChoice(to: .shared)
        let previousRetentionPolicy = settings.meetingAudioRetentionPolicy
        // A detection prompt can change these preferences while Settings is open.
        // Save only switches changed in the current settings visit.
        if self.privateState.setupDraft.autoDetectEnabled != self.privateState.setupDraftBeforeEditing.autoDetectEnabled {
            settings.meetingAutoDetectEnabled = self.privateState.setupDraft.autoDetectEnabled
        }
        if self.privateState.setupDraft.browserDetectionEnabled != self.privateState.setupDraftBeforeEditing.browserDetectionEnabled {
            settings.meetingAutoDetectBrowserEnabled = self.privateState.setupDraft.browserDetectionEnabled
        }
        self.privateState.setupDraft.saveCallObservationChanges(from: self.privateState.setupDraftBeforeEditing, to: settings)
        self.applyRetention(previous: previousRetentionPolicy)
        NotificationCenter.default.post(name: .meetingRecordingSetupDidSave, object: nil)

        self.privateState.setupDraft.applicationSelectionWasEdited = false
        self.privateState.setupDraftBeforeEditing = self.privateState.setupDraft
        self.privateState.actionErrorMessage = nil
        self.selectPreferredApplication(from: self.applications.map(\.identity))
        // Import is applied immediately inside Settings; Save must rediscover the installed
        // model even when no source selection changed and no app-activation event follows.
        self.privateState.run { _ in await self.refreshSources(requestPermissions: false) }
        return true
    }

    private func copyTranscript(_ session: MeetingSession, includeEchoes: Bool) -> Bool {
        guard !session.isLocalContentConcealed, self.privateState.capture() != nil else { return false }
        guard !session.needsTranscript else {
            self.privateState.run { stamp in
                let whole = try? await self.historySnapshot.withTranscript(session)
                guard self.privateState.accepts(stamp) else { return }
                if let whole { _ = self.copyTranscript(whole, includeEchoes: includeEchoes); return }
                self.privateState.actionErrorMessage = MeetingDomainError.transcriptNotLoaded.localizedDescription
            }
            // A pending history read has no confirmed clipboard write yet.
            return false
        }
        let text = MeetingTranscriptExporter.text(for: session, includeEchoes: includeEchoes, language: AppLocalization.language)
        return ClipboardService.copyToClipboard(text)
    }

    private func exportTranscript(_ session: MeetingSession, format: MeetingTranscriptExportFormat, includeEchoes: Bool) {
        guard !session.isLocalContentConcealed else { return }
        guard let projection = self.privateState.capture() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(Self.sanitizedExportName(session.displayTitle)).\(format.fileExtension)"
        panel.message = AppBrand.text("Exported transcripts are outside FluidVoice's retention controls and may be indexed or synced by other apps.")
        self.privateState.retainPanel(panel)
        defer { self.privateState.releasePanel() }
        guard panel.runModal() == .OK, self.privateState.accepts(projection), let url = panel.url else { return }
        self.privateState.actionErrorMessage = nil
        self.privateState.run(isExport: true) { stamp in
            do {
                // The list has the meeting without its transcript.
                let session = try await self.historySnapshot.withTranscript(session)
                guard self.privateState.accepts(stamp) else { return }
                let data = try await Self.transcriptFile(of: session, format: format, includeEchoes: includeEchoes)
                guard self.privateState.accepts(stamp) else { return }
                try data.write(to: url, options: .atomic)
            } catch {
                guard self.privateState.accepts(stamp) else { return }
                self.privateState.actionErrorMessage = AppLocalization.format("Export failed: %@", error.localizedDescription)
            }
        }
    }

    /// The text of a long meeting takes a noticeable time to build, so it is made off the main thread.
    nonisolated static func transcriptFile(of session: MeetingSession, format: MeetingTranscriptExportFormat, includeEchoes: Bool) async throws -> Data {
        guard !session.needsTranscript else { throw MeetingDomainError.transcriptNotLoaded }
        let language = AppLocalization.language
        return try await Task.detached(priority: .userInitiated) {
            switch format {
            case .text: Data(MeetingTranscriptExporter.text(for: session, includeEchoes: includeEchoes, language: language).utf8)
            case .markdown: Data(MeetingTranscriptExporter.markdown(for: session, includeEchoes: includeEchoes, language: language).utf8)
            case .json: try MeetingTranscriptExporter.json(for: session)
            }
        }.value
    }

    private static func requestMicrophoneAccess() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private static func openMicrophoneSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        else { return }
        NSWorkspace.shared.open(url)
    }

    private func openScreenRecordingSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        else { return }
        self.screenPermissionGuideID = PermissionDragGuideController.shared.present(
            instruction: AppLocalization.format("Drag %@ into the Screen & System Audio Recording list as shown", Bundle.main.fluidAppDisplayName),
            settingsPaneURL: url,
            isGranted: { CGPreflightScreenCaptureAccess() },
            onGranted: { [self] in
                self.screenPermissionGuideID = nil
                self.refreshCachedReadiness()
                self.privateState.run { _ in await self.refreshSources(requestPermissions: false) }
            }
        )
    }

    private func refreshCachedReadiness() {
        self.cachedMicrophoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        self.cachedScreenCaptureAccess = CGPreflightScreenCaptureAccess()
        self.storageReadinessRevision += 1
        let revision = self.storageReadinessRevision
        let trackCount = MeetingPCMStoragePolicy.trackCount(for: self.effectiveCaptureMode)
        Task {
            // Volume capacity queries can block, so keep them off the main thread.
            let storage = await Task.detached(priority: .userInitiated) {
                Self.storageReadiness(trackCount: trackCount)
            }.value
            guard self.storageReadinessRevision == revision else { return }
            self.cachedStorageStatus = storage.status
            self.cachedStorageReady = storage.ready
        }
    }

    private nonisolated static func storageReadiness(trackCount: Int) -> (status: MeetingStorageStatus, ready: Bool) {
        guard let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first,
            let capacity = try? applicationSupport.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            ).volumeAvailableCapacityForImportantUsage
        else {
            return (.unavailable, false)
        }
        let requiredBytes = MeetingPCMStoragePolicy.requiredFreeBytes(trackCount: trackCount)
        return (.available(bytes: capacity), capacity >= requiredBytes)
    }
}

enum MeetingTranscriptExportFormat {
    case text
    case markdown
    case json

    var fileExtension: String {
        switch self {
        case .text: return "txt"
        case .markdown: return "md"
        case .json: return "json"
        }
    }
}

/// What `MeetingNotesModel.show` needs to see: a new meeting, or an update to the shown one.
private struct MeetingNotesSessionKey: Equatable {
    let id: MeetingSessionID
    let notes: String?
    let state: MeetingSessionState
    let updatedAt: Date

    init(_ session: MeetingSession) {
        self.id = session.id
        self.notes = session.notes
        self.state = session.state
        self.updatedAt = session.updatedAt
    }
}

enum MeetingTranscriptionCanvasState {
    case setup(isStarting: Bool, recentSession: MeetingSession?)
    case recording(
        session: MeetingSession,
        trackHealth: [MeetingAudioTrackKind: MeetingTrackHealth],
        liveTranscript: MeetingLiveTranscriptSnapshot
    )
    case stopping(
        session: MeetingSession,
        trackHealth: [MeetingAudioTrackKind: MeetingTrackHealth],
        liveTranscript: MeetingLiveTranscriptSnapshot
    )
    case processing(session: MeetingSession, stage: MeetingProcessingStage)
    case result(MeetingSession)
    case failed(session: MeetingSession?, message: String)

    /// The same screen with its meeting as `presented` shows it.
    func showing(_ presented: (MeetingSession) -> MeetingSession) -> Self {
        switch self {
        case let .setup(isStarting, session): .setup(isStarting: isStarting, recentSession: session.map(presented))
        case let .recording(session, health, live): .recording(session: presented(session), trackHealth: health, liveTranscript: live)
        case let .stopping(session, health, live): .stopping(session: presented(session), trackHealth: health, liveTranscript: live)
        case let .processing(session, stage): .processing(session: presented(session), stage: stage)
        case let .result(session): .result(presented(session))
        case let .failed(session, message): .failed(session: session.map(presented), message: message)
        }
    }

    /// Terminal coordinator states change what history may show, so the list reloads on them.
    static func reloadsHistory(on state: MeetingCoordinatorState) -> Bool {
        switch state {
        case .completed, .failed, .interrupted: return true
        default: return false
        }
    }

    static func coordinatorCanvas(
        state: MeetingCoordinatorState,
        activeSession: MeetingSession?,
        latestCompletedSession: MeetingSession?,
        trackHealth: [MeetingAudioTrackKind: MeetingTrackHealth],
        liveTranscript: MeetingLiveTranscriptSnapshot,
        isStarting: Bool,
        isStopping: Bool
    ) -> Self {
        switch state {
        case .idle:
            return .setup(isStarting: isStarting, recentSession: latestCompletedSession)
        case .preparing:
            return .setup(isStarting: true, recentSession: latestCompletedSession)
        case .recording, .recordingDegraded:
            guard let session = activeSession else {
                return .failed(session: nil, message: "The active meeting could not be loaded.")
            }
            if isStopping {
                return .stopping(session: session, trackHealth: trackHealth, liveTranscript: liveTranscript)
            }
            return .recording(session: session, trackHealth: trackHealth, liveTranscript: liveTranscript)
        case .stopping:
            guard let session = activeSession else {
                return .failed(session: nil, message: "The meeting is stopping, but its session could not be loaded.")
            }
            return .stopping(session: session, trackHealth: trackHealth, liveTranscript: liveTranscript)
        case let .processing(_, stage):
            guard let session = activeSession else {
                return .failed(session: nil, message: "The meeting is processing, but its session could not be loaded.")
            }
            return .processing(session: session, stage: stage)
        case .completed:
            guard let session = latestCompletedSession else {
                return .failed(session: nil, message: "The completed transcript could not be loaded.")
            }
            return .result(session)
        case .interrupted:
            return .interrupted(activeSession)
        case let .failed(_, failure):
            return .failed(session: activeSession, message: failure.message)
        }
    }

    static func history(_ session: MeetingSession) -> Self {
        switch session.state {
        case .failed:
            return .failed(session: session, message: session.failures.last?.message ?? "This meeting failed.")
        case .interrupted:
            return .interrupted(session)
        default:
            return .result(session)
        }
    }

    static func interrupted(_ session: MeetingSession?) -> Self {
        .failed(session: session, message: self.interruptedMessage(for: session))
    }

    /// Wording follows the same processing-attempt predicate as the canvas title, so a recording
    /// interruption never reads as a transcription one.
    static func interruptedMessage(for session: MeetingSession?) -> String {
        guard let session else { return "Transcription was interrupted." }
        let transcription = !session.stoppedRecordingByItself && session.endedAt != nil && !session.processingAttempts.isEmpty
        if session.hasRetryableAudio {
            return transcription
                ? "Transcription was interrupted. Captured audio is ready to retry."
                : "Recording was interrupted. Captured audio has been preserved on this Mac."
        }
        return transcription ? "Transcription was interrupted." : "Recording was interrupted."
    }
}

/// Where the user navigated; live capture and unresolved sessions can still take over the screen.
enum MeetingRoute: Equatable {
    case home
    case newRecording
    case meeting(MeetingSessionID)

    var meetingID: MeetingSessionID? {
        if case let .meeting(id) = self { id } else { nil }
    }
}

enum MeetingScreen {
    case home
    case canvas(MeetingTranscriptionCanvasState)

    init(route: MeetingRoute, canvasState: MeetingTranscriptionCanvasState) {
        if route != .newRecording, case .setup(isStarting: false, _) = canvasState {
            self = .home
        } else {
            self = .canvas(canvasState)
        }
    }
}

/// Pichi: the meeting page binds the parent's list actions to its private projection.
extension MeetingHomeActions {
    /// Every action runs only while `admits()` holds. The page passes its projection stamp check,
    /// so actions captured before a profile switch do nothing afterwards.
    func admitted(when admits: @escaping () -> Bool) -> MeetingHomeActions {
        MeetingHomeActions(
            openMeeting: { if admits() { self.openMeeting($0) } },
            startRecording: { if admits() { self.startRecording() } },
            retry: { if admits() { self.retry($0) } },
            revealAudio: { if admits() { self.revealAudio($0) } },
            exportAudio: { if admits() { self.exportAudio($0) } },
            exportTranscript: { if admits() { self.exportTranscript($0, $1) } },
            requestAudioDeletion: { if admits() { self.requestAudioDeletion($0) } },
            requestDeletion: { if admits() { self.requestDeletion($0) } },
            rename: { if admits() { self.rename($0, $1) } },
            recordAgain: { if admits() { self.recordAgain($0) } },
            openIntegrations: { if admits() { self.openIntegrations() } },
            autoGenerateTitle: self.autoGenerateTitle.map { action in { if admits() { action($0) } } }
        )
    }

    /// Resolves a listed id to its session, so the action carries the profile ownership the session
    /// was listed with. An id that is no longer listed does nothing.
    static func forListedSession(
        in sessions: @escaping () -> [MeetingSession],
        _ action: @escaping (MeetingSession) -> Void
    ) -> (MeetingSessionID) -> Void {
        { id in
            if let session = sessions().first(where: { $0.id == id }) { action(session) }
        }
    }

    static func renamingListedSession(
        in sessions: @escaping () -> [MeetingSession],
        _ rename: @escaping (MeetingSession, String) -> Void
    ) -> (MeetingSessionID, String) -> Void {
        { id, title in
            if let session = sessions().first(where: { $0.id == id }) { rename(session, title) }
        }
    }
}

struct MeetingTranscriptionCanvas: View {
    @Binding var setupDraft: MeetingTranscriptionSetupDraft
    var windowVideo: Binding<MeetingVideoWindow?> = .constant(nil)
    var onScreenStarted: () -> Void = {}

    let state: MeetingTranscriptionCanvasState
    var pendingSpeech: MeetingPendingSpeechSnapshot = .empty
    var microphoneMuteState: MeetingMicrophoneMuteState = .notApplicable
    var isWaitingForCallMicrophone = false
    var onToggleMicrophone: (() -> Void)? = nil
    let applications: [MeetingApplicationOption]
    let microphones: [MeetingMicrophoneOption]
    let readiness: MeetingSetupReadiness
    let errorMessage: String?
    let notes: MeetingNotesModel
    var notesTabSessionID: Binding<MeetingSessionID?> = .constant(nil)
    let onStart: () -> Void
    let onStop: () -> Void
    let onRetrySession: (MeetingSession) -> Void
    var onRestartSession: ((MeetingSession) -> Void)? = nil
    var onRetranscribe: (MeetingSessionID, String) -> Void = { _, _ in }
    let onRevealAudio: (MeetingSession) -> Void
    let onRecordAgain: (MeetingSession) -> Void
    let onCopyTranscript: (MeetingSession, Bool) -> Bool
    let onExportTranscript: (MeetingSession, MeetingTranscriptExportFormat, Bool) -> Void
    let onReassignSegments: (MeetingSession, [MeetingTranscriptSegmentID], SessionSpeakerID) -> Void
    var onEditTranscriptSegments: (MeetingSession, [MeetingTranscriptTextEdit], SessionSpeakerID?) async -> String? = { _, _, _ in AppLocalization.text("Transcript editing is unavailable.") }
    var onLoseDraft: (String) -> Void = { _ in }
    let onNameUnknownSegment: (MeetingSession, [MeetingTranscriptSegmentID], String) -> Void
    let onUndoCorrection: (MeetingSession) async -> Bool
    let onRenameSession: (MeetingSession, String) -> Void
    let onAssignSpeakers: (MeetingSession, MeetingSpeakerEdits) async -> String?
    let canUndoCorrection: (MeetingSessionID) -> Bool
    let isQuiescent: Bool
    var canRenameSession: ((MeetingSessionID) -> Bool)? = nil
    var canEditSession: ((MeetingSessionID) -> Bool)? = nil
    var isWaitingForProcessing: (MeetingSessionID) -> Bool = { _ in false }
    let onRepairSetup: () -> Void
    var onOpenScreenAccess: () -> Void = {}
    var onEditSetup: (() -> Void)? = nil
    var canRetranscribe: Bool? = nil
    let isRetrying: Bool
    let onCloseSelection: (() -> Void)?
    var summaryASRService: ASRService? = nil
    var onOpenIntegrations: (() -> Void)? = nil
    var onSetLocalUserSpeaker: ((MeetingSession, SessionSpeakerID?) -> Void)? = nil
    var isPaused = false
    var onTogglePause: (() -> Void)? = nil
    var isPillHidden = false
    var onShowPill: (() -> Void)? = nil
    var calendarChoices: [MeetingCalendarEvent] = []
    var onChooseCalendarEvent: (MeetingSession, MeetingCalendarEvent) -> Void = { _, _ in }
    var onDeclineCalendarEvent: (MeetingSession) -> Void = { _ in }
    var resumingSummarySessionID: MeetingSessionID? = nil
    var onAutoGenerateTitle: ((MeetingSession) -> Void)? = nil
    var titlesBeingGenerated: Set<MeetingSessionID> = []

    @Environment(\.theme) private var theme
    @State private var titleDraft = EditableTitleDraft()

    var body: some View {
        Group {
            switch self.state {
            // A concealed result shows only the concealment notice, which scrolls with the default inset.
            case .result where self.concealedSettledSession == nil:
                self.canvasContent
            case .recording, .stopping:
                // The live transcript owns its scroller and fills the remaining height.
                self.canvasContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(FluidPageLayout.inset)
            default:
                FluidScrollView {
                    self.canvasContent
                        .fluidPageContent()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fluidCanvas(base: self.theme.palette.contentBackground)
        // A title being typed stays open while saving, transcription and the result replace each other.
        .environment(\.editableTitleDraft, self.titleDraft)
        .onChange(of: self.state.editableTitleID) { _, id in self.titleDraft.discard(unlessFor: id) }
    }

    private var concealedSettledSession: MeetingSession? {
        switch self.state {
        case let .result(session) where session.isLocalContentConcealed: return session
        case let .failed(session, _) where session?.isLocalContentConcealed == true: return session
        default: return nil
        }
    }

    private var canvasContent: some View {
        Group {
            if let session = concealedSettledSession {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                    MeetingLocalContentConcealmentView()
                    DesktopCloudRecordingStatusView(sessionID: session.id,
                        publication: AppServices.shared.cloudPublication, account: AppServices.shared.accountSession,
                        profiles: .shared, showsActions: false)
                }
            } else {
                switch self.state {
                case let .setup(isStarting, recentSession):
                    MeetingSetupCanvas(
                        draft: self.$setupDraft,
                        windowVideo: self.windowVideo,
                        onScreenStarted: self.onScreenStarted,
                        applications: self.applications,
                        microphones: self.microphones,
                        readiness: self.readiness,
                        isStarting: isStarting,
                        errorMessage: self.errorMessage,
                        recentSession: recentSession?.isLocalContentConcealed == false ? recentSession : nil,
                        onStart: self.onStart,
                        onRepairSetup: self.onRepairSetup,
                        onOpenScreenAccess: self.onOpenScreenAccess,
                        onEditSetup: self.onEditSetup ?? self.onRepairSetup
                    )
                // One branch for both, so Stop keeps the canvas (and its open Notes tab) instead of replacing it.
                case let .recording(session, trackHealth, liveTranscript), let .stopping(session, trackHealth, liveTranscript):
                    let isStopping = if case .stopping = self.state { true } else { false }
                    MeetingRecordingCanvas(
                        session: session,
                        trackHealth: trackHealth,
                        liveTranscript: liveTranscript,
                        pendingSpeech: self.pendingSpeech,
                        microphoneMuteState: self.microphoneMuteState,
                        isWaitingForCallMicrophone: self.isWaitingForCallMicrophone,
                        onToggleMicrophone: isStopping ? nil : self.onToggleMicrophone,
                        isStopping: isStopping,
                        isPaused: self.isPaused,
                        onTogglePause: self.onTogglePause,
                        isPillHidden: self.isPillHidden,
                        onShowPill: self.onShowPill,
                        notes: self.notes,
                        onStop: self.onStop,
                        // Stopping keeps the title editable; the coordinator carries the edit.
                        onRename: isStopping ? self.renameAction(for: session) : { self.onRenameSession(session, $0) },
                        calendarChoices: isStopping ? [] : self.calendarChoices,
                        onChooseCalendarEvent: { self.onChooseCalendarEvent(session, $0) },
                        onDeclineCalendarEvent: { self.onDeclineCalendarEvent(session) },
                        errorMessage: isStopping ? nil : self.errorMessage,
                        notesTabSessionID: self.notesTabSessionID
                    )
                case let .processing(session, stage):
                    MeetingProcessingCanvas(session: session, stage: stage, notes: self.notes, onRename: self.renameAction(for: session))
                case let .result(session) where session.isScreenRecording == true:
                    MeetingScreenDetail(session: session, notes: self.notes, onRename: self.renameAction(for: session))
                        .id(session.id)
                case let .result(session):
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                        // The result canvas pads itself, so notices above it take the action error's inset.
                        DesktopCloudRecordingStatusView(
                            sessionID: session.id,
                            publication: AppServices.shared.cloudPublication,
                            account: AppServices.shared.accountSession,
                            profiles: .shared
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, FluidPageLayout.inset)
                        .padding(.top, FluidPageLayout.inset)
                        if let errorMessage, !errorMessage.isEmpty {
                            FluidWarningLabel(errorMessage)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, FluidPageLayout.inset)
                                .padding(.top, FluidPageLayout.inset)
                                .accessibilityIdentifier("meeting-result-action-error")
                        }
                        if PichiMeetingProviderFactory.isTranscriptOnlyDiarizationFingerprint(session.processingAttempts.last?.diarizationModel),
                           !MeetingMissingSpeakersNotice.applies(to: session) {
                            Label("Automatic speaker separation was unavailable. Source tracks and transcript timing are preserved.", systemImage: "person.crop.circle.badge.questionmark")
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, FluidPageLayout.inset)
                                .padding(.top, FluidPageLayout.inset)
                                .accessibilityIdentifier("meeting-speaker-separation-unavailable")
                        }
                        if self.isWaitingForProcessing(session.id) {
                            Label(AppLocalization.text("Your recording is waiting to be processed."), systemImage: "clock")
                                .font(self.theme.typography.bodySmall)
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, FluidPageLayout.inset)
                                .padding(.top, FluidPageLayout.inset)
                                .accessibilityIdentifier("meeting-result-waiting")
                        }
                        PichiMeetingRatingView(session: session)
                        MeetingResultCanvas(
                            session: session,
                            isQuiescent: self.isQuiescent,
                            canUndo: self.canUndoCorrection(session.id),
                            notes: self.notes,
                            canRename: self.canRenameSession?(session.id),
                            canEdit: self.canEditSession?(session.id),
                            canRetranscribe: self.canRetranscribe,
                            isWaiting: self.isWaitingForProcessing(session.id),
                            onCopyTranscript: self.onCopyTranscript,
                            onExportTranscript: self.onExportTranscript,
                            onReassignSegments: { segmentIDs, speakerID in
                                self.onReassignSegments(session, segmentIDs, speakerID)
                            },
                            onEditTranscriptSegments: { edits, speakerID in
                                await self.onEditTranscriptSegments(session, edits, speakerID)
                            },
                            onLoseDraft: self.onLoseDraft,
                            onNameUnknownSegment: { segmentIDs, name in
                                self.onNameUnknownSegment(session, segmentIDs, name)
                            },
                            onUndo: { await self.onUndoCorrection(session) },
                            onRenameSession: { title in self.onRenameSession(session, title) },
                            onAutoGenerateTitle: self.onAutoGenerateTitle.map { action in { action(session) } },
                            isGeneratingTitle: self.titlesBeingGenerated.contains(session.id),
                            onRetranscribe: { languageCode in self.onRetranscribe(session.id, languageCode) },
                            onAssignSpeakers: { names in await self.onAssignSpeakers(session, names) },
                            onClose: self.onCloseSelection,
                            summaryASRService: self.summaryASRService,
                            isRetranscribing: self.isRetrying,
                            onOpenIntegrations: self.onOpenIntegrations,
                            onSetLocalUserSpeaker: self.onSetLocalUserSpeaker.map { callback in
                                { speakerID in callback(session, speakerID) }
                            },
                            resumesSummary: session.id == self.resumingSummarySessionID,
                            resumesNotes: session.id == self.notesTabSessionID.wrappedValue
                        )
                    }
                case let .failed(session, message):
                    let isWaiting = session.map { self.isWaitingForProcessing($0.id) } ?? false
                    MeetingFailureCanvas(
                        session: session,
                        message: self.errorMessage ?? (isWaiting ? "Your recording is waiting to be processed." : message),
                        isRetrying: self.isRetrying,
                        isWaiting: isWaiting,
                        onRetrySession: self.onRetrySession,
                        onRestartSession: self.onRestartSession,
                        onRevealAudio: self.onRevealAudio,
                        onRecordAgain: self.onRecordAgain,
                        onClose: self.onCloseSelection,
                        notes: self.notes,
                        onRename: session.flatMap(self.renameAction(for:))
                    )
                }
            }
        }
    }
}

extension MeetingTranscriptionCanvas {
    /// Stopping, processing and a failure keep the title editable; the coordinator carries the edit.
    func renameAction(for session: MeetingSession) -> ((String) -> Void)? {
        guard self.canRenameSession?(session.id) == true else { return nil }
        return { self.onRenameSession(session, $0) }
    }
}

struct MeetingHeaderActions: Equatable {
    let showsBack: Bool
    let showsNewRecording: Bool
    let canStartRecording: Bool
    let showsSettings: Bool

    init(screen: MeetingScreen, isQuiescent: Bool, isSummaryRunning: Bool) {
        let offersRecording: Bool
        switch screen {
        case .home:
            self.showsBack = false
            self.showsNewRecording = false
            self.showsSettings = true
            offersRecording = true
        case .canvas(.result), .canvas(.failed):
            self.showsBack = true
            self.showsNewRecording = true
            self.showsSettings = true
            offersRecording = true
        case let .canvas(.setup(isStarting, _)):
            self.showsBack = !isStarting
            self.showsNewRecording = false
            self.showsSettings = !isStarting
            offersRecording = false
        // Pichi: a meeting being finished needs nobody, so its page can be left.
        case .canvas(.stopping), .canvas(.processing):
            self.showsBack = true
            self.showsNewRecording = true
            self.showsSettings = false
            offersRecording = true
        case .canvas(.recording):
            self.showsBack = false
            self.showsNewRecording = false
            self.showsSettings = false
            offersRecording = false
        }
        self.canStartRecording = offersRecording && isQuiescent && !isSummaryRunning
    }
}

private struct MeetingSetupCanvas: View {
    @Binding var draft: MeetingTranscriptionSetupDraft
    @Binding var windowVideo: MeetingVideoWindow?
    let onScreenStarted: () -> Void
    @State private var microphoneOff = false
    @State private var showVideoSources = false
    @State private var showOptions = false
    @StateObject private var countdown = MeetingRecordingCountdown()
    @ObservedObject private var recorder = MeetingScreenRecorder.shared
    @ObservedObject private var settings = SettingsStore.shared

    let applications: [MeetingApplicationOption]
    let microphones: [MeetingMicrophoneOption]
    let readiness: MeetingSetupReadiness
    let isStarting: Bool
    let errorMessage: String?
    let recentSession: MeetingSession?
    let onStart: () -> Void
    let onRepairSetup: () -> Void
    let onOpenScreenAccess: () -> Void
    let onEditSetup: () -> Void

    @Environment(\.theme) private var theme

    private var selection: MeetingRecordingSelection? {
        MeetingRecordingSelection(
            draft: self.draft,
            microphoneOff: self.microphoneOff,
            microphones: self.microphones,
            applications: self.applications,
            video: self.windowVideo,
            quality: self.settings.meetingVideoQuality
        )
    }

    private var canStart: Bool {
        guard !self.isStarting, !self.recorder.phase.busy, !self.readiness.isCheckingSources,
              self.readiness.activityReady, self.readiness.storageReady, self.readiness.meetingAudioReady,
              self.windowVideo == nil || MeetingScreenRecorder.allowed,
              let selection = self.selection else { return false }
        if self.microphoneOff { return selection.movieWithoutMicrophone != nil }
        return self.readiness.microphoneReady && !self.draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var resolvedApplication: MeetingApplicationOption? {
        guard self.draft.mode == .onlineCall, self.draft.applicationAudioScope == .selectedApplication else { return nil }
        return self.applications.first(where: { $0.id == self.draft.selectedApplicationID })
    }

    private var sourceLabel: String {
        if self.draft.mode == .inRoom { return AppLocalization.text("Off") }
        if self.draft.applicationAudioScope == .systemAudio { return AppLocalization.text("All system audio") }
        if let app = self.resolvedApplication { return app.identity.displayName }
        return AppLocalization.text(self.draft.usesAutomaticApplication ? "Automatic" : "Source unavailable")
    }

    private var microphoneLabel: String {
        if self.microphoneOff { return AppLocalization.text("Off") }
        return self.microphones.first(where: { $0.id == self.draft.selectedMicrophoneID })?.identity.displayName
            ?? AppLocalization.text("Choose a microphone…")
    }

    private var videoLabel: String {
        guard let video = self.windowVideo else {
            return self.settings.automaticVideoLabel(
                mode: self.draft.mode,
                microphoneOff: self.microphoneOff,
                application: self.resolvedApplication?.identity
            )
        }
        return video.sourceLabel
    }

    private var audioOptions: [MeetingApplicationOption] {
        guard self.microphoneOff else { return self.applications }
        return self.applications.filter { ($0.identity.processID ?? 0) > 1 && $0.identity.capturesAllInstances != true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            MeetingDocumentTitle(title: AppLocalization.text("New recording"))
            ThemedCard(style: .standard, padding: self.theme.metrics.spacing.xl) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                    self.inputs
                        .disabled(self.countdown.seconds != nil || self.isStarting || self.recorder.phase.busy)
                    self.message
                    if self.selection?.warnsAboutCallMute == true {
                        FluidWarningLabel(AppLocalization.text("Computer audio is off. Muting the call will not mute the recorded microphone."))
                            .accessibilityIdentifier("meeting.setup.independentMicrophone")
                    }
                    self.actions
                    MeetingVideoSwitch(
                        mode: self.draft.mode,
                        microphoneOff: self.microphoneOff,
                        application: self.resolvedApplication?.identity,
                        source: self.$windowVideo,
                        isStarting: self.countdown.seconds != nil || self.isStarting || self.recorder.phase.busy,
                        pageOffersScreenAccess: self.readiness.showScreenRecordingSettingsAction
                    )
                }
            }
            if let recentSession {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Image(systemName: "clock.arrow.circlepath").accessibilityLabel("Last recording")
                    Text(verbatim: recentSession.displayTitle).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: self.theme.metrics.spacing.sm)
                    Text(MeetingTranscriptExporter.durationText(recentSession.duration))
                        .font(self.theme.typography.codeCaption)
                        .fixedSize()
                }
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.look.secondaryText)
            }
        }
        .frame(maxWidth: 610, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(isPresented: self.$showVideoSources) { MeetingScreenPanel(selected: self.$windowVideo.turningOff(self.settings)) }
        .onChange(of: self.selection) { _, _ in self.countdown.cancel() }
        .onChange(of: self.canStart) { _, ready in if !ready { self.countdown.cancel() } }
        .onReceive(NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)) { _ in
            self.cancelSelection()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            self.countdown.cancel()
            if self.windowVideo?.displayID != nil { self.windowVideo = nil }
        }
        .onDisappear { self.cancelSelection() }
    }

    private func cancelSelection() {
        self.countdown.cancel()
        self.showVideoSources = false
        self.showOptions = false
        self.windowVideo = nil
    }

    private var inputs: some View {
        VStack(spacing: self.theme.metrics.spacing.sm) {
            MeetingAdaptiveSetupRow(title: "Microphone") { self.microphoneMenu }
            FluidHairline()
            MeetingAdaptiveSetupRow(title: "Computer audio") { self.sourceMenu }
            FluidHairline()
            MeetingAdaptiveSetupRow(title: "Video") {
                Button { self.showVideoSources = true } label: {
                    Text(verbatim: self.videoLabel).lineLimit(1).truncationMode(.middle)
                }
                .fluidDropdownStyle(fillsWidth: true)
                .help(self.videoLabel)
                .accessibilityLabel("Video")
                .accessibilityValue(Text(verbatim: self.videoLabel))
                .accessibilityIdentifier("meeting.setup.video")
            }
        }
    }

    private var microphoneMenu: some View {
        Menu {
            self.sourceEntry(AppLocalization.text("Off"), systemImage: "mic.slash", selected: self.microphoneOff) {
                self.microphoneOff = true
            }
            if !self.microphones.isEmpty {
                Divider()
                ForEach(self.microphones) { item in
                    self.sourceEntry(item.identity.displayName, systemImage: "mic", selected: !self.microphoneOff && self.draft.selectedMicrophoneID == item.id) {
                        self.microphoneOff = false
                        self.draft.chooseMicrophone(item.identity)
                    }
                }
            } else {
                Button("Set up microphone…") {
                    self.microphoneOff = false
                    self.onRepairSetup()
                }
            }
        } label: {
            Text(verbatim: self.microphoneLabel).lineLimit(1)
        }
        .fluidDropdownStyle(fillsWidth: true)
        .accessibilityLabel("Microphone")
        .accessibilityValue(Text(verbatim: self.microphoneLabel))
        .accessibilityIdentifier("meeting.setup.microphone")
    }

    @ViewBuilder private var message: some View {
        if let errorMessage, !errorMessage.isEmpty {
            FluidWarningLabel(errorMessage)
        } else if self.windowVideo != nil && !MeetingScreenRecorder.allowed {
            FluidWarningLabel(MeetingWindowMovie.Status.restricted.message)
        } else if self.readiness.isCheckingSources {
            ProgressView("Checking your setup…").controlSize(.small)
        } else if self.microphoneOff && self.windowVideo == nil {
            Text("Choose a video source or turn on the microphone.").fluidText(.label)
        } else if self.microphoneOff && self.readiness.showScreenRecordingSettingsAction {
            Text("Allow Screen & System Audio access, then refresh sources.").fluidText(.label)
        } else if self.microphoneOff && self.selection == nil {
            Text("Choose an available app or turn off computer audio.").fluidText(.label)
        } else if self.microphoneOff && !self.readiness.activityReady {
            FluidWarningLabel(self.readiness.activityStatus)
        } else if self.microphoneOff && !self.readiness.storageReady {
            FluidWarningLabel(self.readiness.storageStatus)
        } else if !self.microphoneOff, !self.canStart, !self.isStarting, let blocked = self.readiness.blockingMessage {
            FluidWarningLabel(blocked)
        } else if self.microphoneOff {
            if self.windowVideo?.screenTarget == .window {
                Text("Video is on hold while the window shows another tab or page, and ends if it closes.")
                    .fluidText(.label).foregroundStyle(self.theme.look.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            Text("Saved in meeting history. Sound stays in the video until you delete the recording. No camera or automatic upload.")
                .fluidText(.label).foregroundStyle(self.theme.look.secondaryText).fixedSize(horizontal: false, vertical: true)
        } else if self.windowVideo?.screenTarget == .window {
            Text("Video is on hold while the window shows another tab or page, and ends if it closes.")
                .fluidText(.label).foregroundStyle(self.theme.look.secondaryText).fixedSize(horizontal: false, vertical: true)
        } else if self.draft.mode == .inRoom && self.windowVideo == nil {
            Text("Your mic will record the room.").fluidText(.label).foregroundStyle(self.theme.look.secondaryText)
        }
    }

    @ViewBuilder private var actions: some View {
        if let seconds = self.countdown.seconds {
            HStack(spacing: self.theme.metrics.spacing.lg) {
                Text(AppLocalization.format("Recording starts in %lld", Int64(seconds)))
                    .font(self.theme.typography.bodyStrong).monospacedDigit()
                    .accessibilityIdentifier("meeting.setup.countdown")
                Spacer()
                Button("Cancel") { self.countdown.cancel() }.keyboardShortcut(.cancelAction).fluidAction()
            }
        } else {
            HStack(spacing: self.theme.metrics.spacing.md) {
                Button(action: self.begin) {
                    Label(self.isStarting ? AppLocalization.text("Starting…") : AppLocalization.text("Start recording"),
                          systemImage: self.isStarting ? "hourglass" : "record.circle")
                }
                .fluidAction(.primary, size: .large)
                .disabled(!self.canStart)
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("meeting.setup.begin")
                if let issue = self.readiness.accessIssue(microphoneOff: self.microphoneOff), let title = issue.buttonTitle {
                    Button(title, systemImage: issue.symbol) {
                        self.readiness.repairAccess(microphoneOff: self.microphoneOff, repair: self.onRepairSetup, screen: self.onOpenScreenAccess)
                    }
                    .fluidAction()
                    .disabled(self.isStarting)
                    .accessibilityIdentifier("meeting.setup.repair")
                }
                Spacer()
                Button { self.showOptions.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                    .fluidAction()
                    .accessibilityLabel("Recording settings")
                    .help("Recording settings")
                    .popover(isPresented: self.$showOptions) { self.options }
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            Picker("Video countdown", selection: self.$settings.meetingVideoCountdownSeconds) {
                Text("Off").tag(0)
                Text("3 seconds").tag(3)
                Text("5 seconds").tag(5)
            }
            Picker("Video quality", selection: self.$settings.meetingVideoQuality) {
                Text("720p · Compact").tag(MeetingVideoQuality.p720)
                Text("1080p · More detail").tag(MeetingVideoQuality.p1080)
            }
            FluidHairline()
            MeetingScreenImport(onStarted: self.onScreenStarted)
            Button("More settings…") {
                self.showOptions = false
                self.onEditSetup()
            }.buttonStyle(.link)
        }
        .padding(self.theme.metrics.spacing.lg)
        .frame(width: 355)
    }

    private func begin() {
        guard self.canStart, let reviewed = self.selection else { return }
        let profile = PrivateProfileStorage.current
        self.countdown.begin(delay: reviewed.video == nil ? 0 : self.settings.meetingVideoCountdownSeconds, admitted: {
            PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile)
                && self.canStart && self.selection == reviewed
        }) {
            if reviewed.microphone != nil {
                self.onStart()
            } else if let request = reviewed.movieWithoutMicrophone {
                self.recorder.start(request)
                if self.recorder.phase.busy { self.onScreenStarted() }
            }
        }
    }

    private var sourceMenu: some View {
        let sections = self.audioOptions.pickerSections
        return Menu {
            self.sourceEntry(AppLocalization.text("Off"), systemImage: "speaker.slash", selected: self.draft.mode == .inRoom) {
                self.draft.mode = .inRoom
                self.draft.applicationSelectionWasEdited = true
                self.persistSourceChoice()
            }
            self.sourceEntry(AppLocalization.text("System audio · all apps"), systemImage: "speaker.wave.2", selected: self.draft.mode == .onlineCall && self.draft.applicationAudioScope == .systemAudio) {
                self.draft.mode = .onlineCall
                self.draft.chooseSystemAudio()
                self.persistSourceChoice()
            }
            self.sourceEntry(
                AppLocalization.text("Automatic · follows a detected call"),
                systemImage: "wand.and.stars",
                selected: self.draft.mode == .onlineCall && self.draft.applicationAudioScope == .selectedApplication && self.draft.usesAutomaticApplication
            ) {
                self.draft.mode = .onlineCall
                self.draft.chooseApplication(nil)
                self.persistSourceChoice()
            }
            if !sections.usual.isEmpty {
                Divider()
                ForEach(sections.usual) { option in
                    self.applicationEntry(option)
                }
            }
            if !sections.others.isEmpty {
                Divider()
                Menu("Other audio sources") {
                    ForEach(sections.others) { option in
                        self.applicationEntry(option)
                    }
                }
            }
            if self.readiness.accessIssue(microphoneOff: self.microphoneOff) == .screenSettings {
                Divider()
                Button("Allow meeting audio access…", systemImage: "arrow.up.right", action: self.onOpenScreenAccess)
            }
        } label: {
            Text(verbatim: self.sourceLabel).lineLimit(1)
        }
        .fluidDropdownStyle(fillsWidth: true)
        .accessibilityLabel("Computer audio")
        .accessibilityValue(Text(verbatim: self.sourceLabel))
        .accessibilityIdentifier("meeting.setup.audio")
    }

    private func applicationEntry(_ option: MeetingApplicationOption) -> some View {
        let selected = self.draft.mode == .onlineCall && self.draft.applicationAudioScope == .selectedApplication && !self.draft.usesAutomaticApplication && self.draft.selectedApplicationID == option.id
        let duplicate = self.microphoneOff && self.audioOptions.filter { $0.identity.bundleIdentifier == option.identity.bundleIdentifier }.count > 1
        let name = duplicate ? option.identity.displayName + " (#\(option.identity.processID ?? 0))" : option.identity.displayName
        return MeetingApplicationMenuEntry(title: name, icon: option.icon, selected: selected) {
            self.draft.mode = .onlineCall
            self.draft.chooseApplication(option.identity)
            self.persistSourceChoice()
        }
    }

    private func persistSourceChoice() {
        guard PrivateProfileStorage.acceptsNewWork else { return }
        let application = self.draft.mode == .onlineCall && self.draft.applicationAudioScope == .selectedApplication &&
            !self.draft.usesAutomaticApplication ? self.resolvedApplication?.identity : nil
        let defaults = self.draft.applyingSource(
            to: SettingsStore.shared.meetingRecordingDefaults,
            application: application
        )
        let recent = self.draft.mode == .inRoom ? SettingsStore.shared.meetingRecentApplication : application
        SettingsStore.shared.saveMeetingRecordingSource(defaults, recentApplication: recent)
    }

    private func sourceEntry(_ title: String, systemImage: String, selected: Bool, action: @escaping () -> Void) -> some View {
        MeetingApplicationMenuEntry(title: title, selected: selected, systemImage: systemImage, action: action)
    }

}

private extension Notification.Name {
    static let meetingRecordingSetupDidSave = Self("MeetingRecordingSetupDidSave")
}
