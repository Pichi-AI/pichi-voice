import AppKit
import Combine
import CoreGraphics
import SwiftUI

/// A single snapshot keeps the app shown in the confirmation identical to the app recorded.
nonisolated struct MeetingRecordingSourceSnapshot {
    var defaults: MeetingRecordingDefaults
    var applications: [MeetingApplicationIdentity]
    var microphones: MeetingMicrophoneCatalogSnapshot
    var selectedApplication: MeetingApplicationIdentity?
    var selectedMicrophoneID: String?
    var sourceMessage: String?
    var recentApplication: MeetingApplicationIdentity?
    var installedApplications: [MeetingInstalledCallApplication] = []
    var applicationIcons: [String: MeetingApplicationIcon] = [:]
    var hasMeetingAudioAccess = true
    var audioStorageMode: MeetingAudioStorageMode = .retainedFiles
    var speakerLabelsEnabled = true
    var inRoomSpeakerProcessingMode: MeetingSpeakerProcessingMode = .afterRecording
    var onlineCallSpeakerProcessingMode: MeetingSpeakerProcessingMode = .afterRecording
    var piiRedactionEnabled = false
    var profile = PrivateProfileStorage.current
    var windowVideo: MeetingVideoWindow?
    var recordsCallWindow: Bool?
    var pageMicrophone: MeetingRecordingSourcePromptController.PageMicrophone?

    /// Both policies belong to this discovery snapshot. Changing the selected source must
    /// use its topology's policy without following later model or preference changes.
    var speakerProcessingMode: MeetingSpeakerProcessingMode {
        self.defaults.mode == .inRoom ? self.inRoomSpeakerProcessingMode : self.onlineCallSpeakerProcessingMode
    }

    var microphoneSelectionLabel: String {
        if let selected = self.microphones.identities.first(where: { $0.captureDeviceID == self.selectedMicrophoneID }) {
            return selected.displayName
        }
        return AppLocalization.text(self.microphones.identities.isEmpty ? "No microphone available" : "Choose a microphone…")
    }

    var availableRecentApplication: MeetingApplicationIdentity? {
        guard let recentApplication else { return nil }
        return try? MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: MeetingRecordingSource(application: recentApplication), target: nil, applications: self.applications
        )
    }

    func applicationLabel(_ application: MeetingApplicationIdentity) -> String {
        let name = application.displayName.isEmpty ? AppLocalization.format("Audio source (%lld)", Int64(application.processID ?? 0)) : application.displayName
        guard self.recentApplication?.bundleIdentifier == application.bundleIdentifier,
              let recent = self.availableRecentApplication,
              recent.bundleIdentifier == application.bundleIdentifier, recent.processID == application.processID else { return name }
        return AppLocalization.format("%@ (Last picked)", name)
    }

    static func suggestedApplication(
        defaults: MeetingRecordingDefaults,
        target: MeetingAutoDetector.ResolvedTarget?,
        foreground: MeetingApplicationIdentity?,
        applications: [MeetingApplicationIdentity]
    ) -> MeetingApplicationIdentity? {
        guard defaults.mode == .onlineCall, defaults.effectiveApplicationAudioScope == .selectedApplication else { return nil }
        let source = MeetingRecordingSource(defaults: defaults)
        if let application = try? MeetingRecordingSourceResolver.resolve(mode: .onlineCall, source: source, target: target, applications: applications) {
            return application
        }
        // A missing saved choice must stay missing, rather than silently choosing a different app.
        guard source == .automatic, let foreground,
              MeetingAppRegistry.pickerRank(forBundleIdentifier: foreground.bundleIdentifier) != nil else { return nil }
        return try? MeetingRecordingSourceResolver.resolve(
            mode: .onlineCall, source: MeetingRecordingSource(application: foreground), target: nil, applications: applications
        )
    }

    func configuration(applications: [MeetingApplicationIdentity], microphones: [MeetingMicrophoneIdentity]) throws -> MeetingCaptureConfiguration {
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(self.profile) else { throw CancellationError() }
        guard var microphone = microphones.first(where: { $0.captureDeviceID == self.selectedMicrophoneID }) else {
            throw MeetingCaptureError.microphoneUnavailable
        }
        if let choice = self.pageMicrophone, self.selectedMicrophoneID == choice.microphone.captureDeviceID,
           !choice.matches(microphone) { throw MeetingCaptureError.microphoneUnavailable }
        microphone.role = .unknown
        var application: MeetingApplicationIdentity?
        if self.defaults.mode == .onlineCall, self.defaults.effectiveApplicationAudioScope == .selectedApplication {
            guard let selectedApplication = self.selectedApplication else { throw MeetingCaptureError.applicationNotSelected }
            application = try MeetingRecordingSourceResolver.resolve(
                mode: .onlineCall, source: MeetingRecordingSource(application: selectedApplication), target: nil, applications: applications
            )
            application?.windowID = selectedApplication.windowID
        }
        var request = MeetingCaptureConfiguration(
            mode: self.defaults.mode,
            title: MeetingTranscriptionSetupDraft.defaultTitle(mode: self.defaults.mode, applicationDisplayName: application?.displayName),
            languageCode: self.defaults.languageCode ?? MeetingFinalProcessingConfiguration.defaultLanguageCode,
            platform: application.map { MeetingPlatformProfile(identifier: $0.bundleIdentifier, displayName: $0.displayName) },
            application: application,
            applicationAudioScope: self.defaults.mode == .onlineCall ? self.defaults.effectiveApplicationAudioScope : nil,
            microphone: microphone,
            timestampDefaultTitle: true,
            audioStorageMode: self.audioStorageMode,
            speakerLabelsEnabled: self.speakerLabelsEnabled,
            speakerProcessingMode: self.speakerProcessingMode,
            piiRedactionEnabled: self.piiRedactionEnabled
        )
        if request.mode == .onlineCall, self.audioStorageMode == .retainedFiles {
            request.windowVideo = self.windowVideo
            request.recordsCallWindow = self.recordsCallWindow
        }
        return request
    }
}

@MainActor
final class MeetingRecordingSourcePromptController: ObservableObject, PrivateProfileTransitionParticipant {
    static let shared = MeetingRecordingSourcePromptController()
    /// Settings and the recording page have separate drafts. Only an explicit pick bridges the two.
    nonisolated struct PageMicrophone: Equatable {
        let id = UUID()
        let microphone: MeetingMicrophoneIdentity

        func matches(_ device: MeetingMicrophoneIdentity) -> Bool {
            device.captureDeviceID == self.microphone.captureDeviceID && device.coreAudioUID == self.microphone.coreAudioUID
        }
    }

    private(set) var pageMicrophone: PageMicrophone?
    private var presentedPageMicrophone: PageMicrophone?
    private var restoreSubscription: AnyCancellable?
    typealias Loader = (MeetingApplicationIdentity?) async throws -> MeetingRecordingSourceSnapshot
    typealias Starter = (MeetingRecordingSourceSnapshot) async throws -> Void

    @Published private(set) var isPresented = false
    @Published private(set) var isLoading = false
    @Published private(set) var isStarting = false
    @Published private(set) var snapshot: MeetingRecordingSourceSnapshot?
    @Published private(set) var errorMessage: String?
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var ownedTasks: [UUID: Task<Void, Never>] = [:]
    private var profileSubscription: AnyCancellable?
    private var presentationProfile: PrivateProfileSnapshot?
    private var panel: MeetingFloatingCaptionsPanel?
    private var refreshSelection: MeetingRecordingSourceSnapshot?
    private var refreshMicrophoneID: String?
    private var refreshWindowVideo: MeetingVideoWindow?
    private let load: Loader
    private let start: Starter
    private let showsPanel: Bool

    init(showsPanel: Bool = true, load: @escaping Loader = MeetingRecordingSourcePromptController.loadSnapshot, start: @escaping Starter = { try await MeetingRecordingSourcePromptController.startSnapshot($0) }) {
        self.showsPanel = showsPanel
        self.load = load
        self.start = start
        PrivateProfileService.shared.register(self)
        self.profileSubscription = NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.concealPrivatePresentation() }
            }
        self.restoreSubscription = NotificationCenter.default.publisher(for: .settingsBackupDidRestore)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.rememberPageMicrophone(nil) }
            }
    }

    func rememberPageMicrophone(_ microphone: MeetingMicrophoneIdentity?) {
        if self.presentedPageMicrophone != nil, !self.isStarting { self.cancel() }
        self.pageMicrophone = microphone.map { PageMicrophone(microphone: $0) }
    }

    /// Recheck after flushing notes. Failed starts keep the selection. A newer save of
    /// the same device still applies to the next recording.
    func startFromPage(
        _ choice: PageMicrophone?,
        microphone: MeetingMicrophoneIdentity,
        available: () async -> [MeetingMicrophoneIdentity],
        start: () async throws -> Void
    ) async throws {
        if let choice {
            let devices = await available()
            guard choice.matches(microphone), devices.contains(where: choice.matches) else { throw MeetingCaptureError.microphoneUnavailable }
        }
        try Task.checkCancellation()
        guard choice == self.pageMicrophone else { throw CancellationError() }
        try await start()
        if self.pageMicrophone == choice { self.pageMicrophone = nil }
    }

    private var canPresentCurrentProfile: Bool {
        guard let presentationProfile else { return false }
        return PrivateProfileService.shared.isPrivateDataVisible &&
            PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(presentationProfile)
    }

    private func runTask(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        let task = Task { @MainActor in
            defer { self.ownedTasks.removeValue(forKey: id) }
            await operation()
        }
        self.ownedTasks[id] = task
        self.task = task
    }

    private func concealPrivatePresentation() {
        self.pageMicrophone = nil
        // An admitted start retains its recording owner. Conceal and join its caller,
        // while discovery can be cancelled immediately.
        if !self.isStarting { self.task?.cancel() }
        self.dismiss()
        self.panel?.contentView = nil
        self.panel = nil
    }

    func prepareForPrivateProfileTransition() async throws {
        self.concealPrivatePresentation()
        for task in Array(self.ownedTasks.values) { await task.value }
        self.concealPrivatePresentation()
    }

    var canConfirm: Bool {
        guard self.canPresentCurrentProfile, let snapshot, !self.isLoading, !self.isStarting else { return false }
        let sourceReady = snapshot.defaults.mode == .inRoom || (snapshot.hasMeetingAudioAccess &&
            (snapshot.defaults.effectiveApplicationAudioScope == .systemAudio || snapshot.selectedApplication != nil))
        return snapshot.selectedMicrophoneID != nil && sourceReady
    }

    /// Called only after the shortcut/menu has checked that no recording or dictation is active.
    func handleShortcut(
        foreground: MeetingApplicationIdentity? = nil,
        restoring selection: MeetingRecordingSourceSnapshot? = nil,
        microphoneID: String? = nil,
        pageMicrophone: PageMicrophone? = nil,
        windowVideo: MeetingVideoWindow? = nil
    ) {
        guard SettingsStore.shared.fluidMeetEnabled else { self.cancel(); return }
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileService.shared.isPrivateDataVisible else {
            self.concealPrivatePresentation(); return
        }
        if let pageMicrophone, pageMicrophone != self.pageMicrophone { return }
        if self.isPresented {
            guard pageMicrophone == nil || pageMicrophone == self.presentedPageMicrophone else { return }
            self.confirm()
            return
        }
        // Read before creating a key panel, so the popup cannot become its own fallback.
        let app = NSWorkspace.shared.frontmostApplication
        let foreground = foreground ?? app.flatMap { app in
            app.bundleIdentifier.map { MeetingApplicationIdentity(bundleIdentifier: $0, processID: app.processIdentifier, displayName: app.localizedName ?? $0) }
        }
        self.generation = UUID()
        self.presentationProfile = PrivateProfileStorage.current
        let generation = self.generation
        self.refreshSelection = selection
        self.refreshMicrophoneID = microphoneID
        self.refreshWindowVideo = windowVideo
        self.presentedPageMicrophone = pageMicrophone
        self.snapshot = nil
        self.errorMessage = nil
        self.isLoading = true
        self.isPresented = true
        if self.showsPanel, !self.showPanel() {
            self.cancel()
            return
        }
        self.runTask { [weak self] in
            guard let self, self.canPresentCurrentProfile else { return }
            do {
                var snapshot = try await self.load(foreground)
                guard !Task.isCancelled, self.generation == generation, self.canPresentCurrentProfile else { return }
                guard PrivateProfileStorage.isReadable(snapshot.profile) else { return }
                snapshot.defaults.languageCode = snapshot.defaults.languageCode ?? MeetingTranscriptionSetupDraft(settings: .shared).languageCode
                snapshot.recentApplication = SettingsStore.shared.meetingRecentApplication
                // Recency is written only by explicit picker choices, never by detection
                // or foreground changes. A missing last pick requires a new choice.
                if snapshot.defaults.mode == .onlineCall, snapshot.defaults.effectiveApplicationAudioScope == .selectedApplication, snapshot.recentApplication != nil {
                    snapshot.selectedApplication = snapshot.availableRecentApplication
                    if snapshot.selectedApplication == nil, snapshot.sourceMessage == nil, let recent = snapshot.recentApplication {
                        snapshot.sourceMessage = AppLocalization.format("%@, your last picked app, is unavailable. Choose an app or refresh sources.", recent.displayName)
                    }
                }
                snapshot.recordsCallWindow = selection?.recordsCallWindow
                if let video = selection.map(\.windowVideo) ?? windowVideo, video.screenSelection != nil,
                   video.generation == snapshot.profile.generation {
                    snapshot.windowVideo = video
                }
                if let selection {
                    snapshot.defaults.mode = selection.defaults.mode
                    snapshot.defaults.applicationAudioScope = selection.defaults.applicationAudioScope
                    if let selected = selection.selectedApplication {
                        snapshot.selectedApplication = try? MeetingRecordingSourceResolver.resolve(
                            mode: selection.defaults.mode,
                            source: MeetingRecordingSource(application: selected),
                            target: nil,
                            applications: snapshot.applications
                        )
                    } else {
                        snapshot.selectedApplication = nil
                    }
                    // A refresh must not replace a disconnected or absent selection
                    // with the newly discovered default microphone.
                    snapshot.selectedMicrophoneID = snapshot.microphones.identities.contains(where: { $0.captureDeviceID == selection.selectedMicrophoneID })
                        ? selection.selectedMicrophoneID : nil
                }
                if let microphoneID {
                    // A page selection is explicit. If it disappeared, require another
                    // choice instead of replacing it with the system's default input.
                    snapshot.selectedMicrophoneID = snapshot.microphones.identities.contains(where: { $0.captureDeviceID == microphoneID }) ? microphoneID : nil
                }
                snapshot.pageMicrophone = pageMicrophone
                if let pageMicrophone, selection == nil || snapshot.selectedMicrophoneID == pageMicrophone.microphone.captureDeviceID {
                    snapshot.selectedMicrophoneID = snapshot.microphones.identities.first(where: pageMicrophone.matches)?.captureDeviceID
                }
                guard !Task.isCancelled, self.generation == generation, self.isPresented, self.canPresentCurrentProfile else { return }
                self.refreshSelection = nil
                self.refreshMicrophoneID = nil
                self.refreshWindowVideo = nil
                self.snapshot = snapshot
                self.errorMessage = snapshot.sourceMessage
                self.isLoading = false
            } catch {
                guard !Task.isCancelled, self.generation == generation, self.canPresentCurrentProfile else { return }
                self.errorMessage = error.localizedDescription
                self.isLoading = false
            }
        }
    }

    func selectApplication(_ application: MeetingApplicationIdentity?) {
        guard self.canPresentCurrentProfile, !self.isStarting, self.snapshot != nil else { return }
        if self.snapshot?.windowVideo?.screenSelection == nil { self.snapshot?.windowVideo = nil }
        self.snapshot?.defaults.mode = application == nil ? .inRoom : .onlineCall
        if application != nil { self.snapshot?.defaults.applicationAudioScope = .selectedApplication }
        self.snapshot?.selectedApplication = application
        var defaults = SettingsStore.shared.meetingRecordingDefaults
        defaults.mode = application == nil ? .inRoom : .onlineCall
        defaults.isConfigured = true
        if let application {
            defaults.applicationAudioScope = .selectedApplication
            defaults.applicationBundleIdentifier = application.bundleIdentifier
            defaults.applicationDisplayName = application.displayName
            defaults.applicationCapturesAllInstances = application.capturesAllInstances == true ? true : nil
            self.snapshot?.recentApplication = application
        }
        SettingsStore.shared.saveMeetingRecordingSource(defaults, recentApplication: self.snapshot?.recentApplication)
        self.errorMessage = nil
    }

    func selectSystemAudio() {
        guard self.canPresentCurrentProfile, !self.isStarting, self.snapshot != nil else { return }
        if self.snapshot?.windowVideo?.screenSelection == nil { self.snapshot?.windowVideo = nil }
        self.snapshot?.defaults.mode = .onlineCall
        self.snapshot?.defaults.applicationAudioScope = .systemAudio
        self.snapshot?.selectedApplication = nil
        var defaults = SettingsStore.shared.meetingRecordingDefaults
        defaults.isConfigured = true
        defaults.mode = .onlineCall
        defaults.applicationAudioScope = .systemAudio
        defaults.applicationBundleIdentifier = nil
        defaults.applicationDisplayName = nil
        defaults.applicationCapturesAllInstances = nil
        self.snapshot?.recentApplication = nil
        SettingsStore.shared.saveMeetingRecordingSource(defaults, recentApplication: nil)
        self.errorMessage = nil
    }

    func selectWindowVideo(_ video: MeetingVideoWindow?) {
        guard self.canPresentCurrentProfile, !self.isStarting, let snapshot,
              snapshot.defaults.mode == .onlineCall, snapshot.audioStorageMode == .retainedFiles else { return }
        if let video {
            guard video.generation == snapshot.profile.generation, video.belongs(to: snapshot.selectedApplication) else { return }
        }
        self.snapshot?.windowVideo = video
    }

    func selectCallWindow(_ isRecorded: Bool?) {
        guard self.canPresentCurrentProfile, !self.isStarting else { return }
        self.snapshot?.recordsCallWindow = isRecorded
    }

    func selectMicrophone(_ id: String) {
        guard self.canPresentCurrentProfile, !self.isStarting else { return }
        self.snapshot?.selectedMicrophoneID = id
    }

    func refresh() {
        guard self.canPresentCurrentProfile, !self.isStarting, !self.isLoading else { return }
        let selection = self.snapshot ?? self.refreshSelection
        let microphoneID = self.refreshMicrophoneID
        let choice = self.presentedPageMicrophone
        let windowVideo = self.refreshWindowVideo
        self.cancel()
        self.handleShortcut(
            foreground: selection?.selectedApplication,
            restoring: selection,
            microphoneID: microphoneID,
            pageMicrophone: choice,
            windowVideo: windowVideo
        )
    }

    func confirm() {
        guard SettingsStore.shared.fluidMeetEnabled else { self.cancel(); return }
        guard self.canPresentCurrentProfile, self.isPresented, self.canConfirm, let snapshot else { return }
        self.isStarting = true
        self.errorMessage = nil
        let generation = self.generation
        self.runTask { [weak self] in
            guard let self, !Task.isCancelled, self.generation == generation, self.canPresentCurrentProfile else { return }
            if let choice = snapshot.pageMicrophone, choice != self.pageMicrophone {
                self.dismiss()
                return
            }
            do {
                try await self.start(snapshot)
                guard !Task.isCancelled, self.generation == generation, self.canPresentCurrentProfile else { return }
                if let choice = snapshot.pageMicrophone, choice == self.pageMicrophone { self.pageMicrophone = nil }
                self.dismiss()
            } catch {
                guard !Task.isCancelled, self.generation == generation, self.canPresentCurrentProfile else { return }
                self.isStarting = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func recordingDidStart() {
        // The start task owns its own dismissal. Cancelling it here could interrupt capture.
        if self.isPresented, !self.isStarting { self.cancel() }
    }

    func cancel() {
        self.task?.cancel()
        self.dismiss()
    }

    private func dismiss() {
        self.generation = UUID()
        self.task = nil
        self.presentationProfile = nil
        self.isPresented = false
        self.isLoading = false
        self.isStarting = false
        self.snapshot = nil
        self.refreshSelection = nil
        self.refreshMicrophoneID = nil
        self.refreshWindowVideo = nil
        self.presentedPageMicrophone = nil
        self.panel?.orderOut(nil)
    }

    private static func loadSnapshot(foreground: MeetingApplicationIdentity?) async throws -> MeetingRecordingSourceSnapshot {
        guard PrivateProfileStorage.acceptsNewWork else { throw CancellationError() }
        let profile = PrivateProfileStorage.current
        async let installedApplications = MeetingInstalledCallApplications.snapshot()
        var defaults = SettingsStore.shared.meetingRecordingDefaults.preferringLastPickedApplication(SettingsStore.shared.meetingRecentApplication)
        defaults.languageCode = defaults.languageCode ?? MeetingTranscriptionSetupDraft(settings: .shared).languageCode
        let audioStorageMode: MeetingAudioStorageMode = SettingsStore.shared.meetingSaveAudio ? .retainedFiles : .memoryOnly
        let speakerLabelsEnabled = SettingsStore.shared.meetingSpeakerLabelsEnabled
        let inRoomSpeakerProcessingMode = SettingsStore.shared.meetingSpeakerProcessingMode(for: .inRoom)
        let onlineCallSpeakerProcessingMode = SettingsStore.shared.meetingSpeakerProcessingMode(for: .onlineCall)
        let piiRedactionEnabled = SettingsStore.shared.meetingPIIRedactionEnabled
        let target = AppServices.shared.meetingAutomaticTarget
        let preferredInputUID = SettingsStore.shared.preferredInputDeviceUID
        let microphones = await MeetingCaptureSourceCatalog.microphoneSnapshot()
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile) else { throw CancellationError() }
        var applications: [MeetingApplicationIdentity] = []
        var sourceMessage: String?
        let hasMeetingAudioAccess = CGPreflightScreenCaptureAccess()
        if hasMeetingAudioAccess {
            do {
                applications = try await MeetingCaptureSourceCatalog.availableApplications()
            } catch {
                if !(error is CancellationError) {
                    DebugLogger.shared.info(
                        "Meeting source_applications outcome=failed errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                        source: "MeetingRecordingSourcePrompt"
                    )
                }
                AnalyticsService.shared.recordError(error, area: .meetingSourceApplications)
                sourceMessage = error.localizedDescription
            }
        } else if defaults.mode == .onlineCall {
            sourceMessage = AppLocalization.text("Allow Screen & System Audio access in System Settings, then refresh sources to choose an app.")
        }
        try Task.checkCancellation()
        let savedMicrophone = defaults.savedMicrophone(in: microphones.identities)
        let selection = MeetingMicrophonePreselection.select(
            identities: microphones.identities,
            savedDeviceID: savedMicrophone?.captureDeviceID,
            savedRole: defaults.microphoneRole,
            systemDefaultUID: microphones.defaultCoreAudioUID,
            preferredInputUID: preferredInputUID,
            systemDefaultCaptureID: nil
        )
        let installed = await installedApplications
        let icons = await MeetingApplicationIcon.snapshot(bundleIdentifiers: applications.map(\.bundleIdentifier) + installed.map(\.bundleIdentifier))
        try Task.checkCancellation()
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile) else { throw CancellationError() }
        return MeetingRecordingSourceSnapshot(
            defaults: defaults,
            applications: applications,
            microphones: microphones,
            selectedApplication: MeetingRecordingSourceSnapshot.suggestedApplication(
                defaults: defaults, target: target, foreground: foreground, applications: applications
            ),
            selectedMicrophoneID: selection.deviceID,
            sourceMessage: sourceMessage,
            installedApplications: installed,
            applicationIcons: icons,
            hasMeetingAudioAccess: hasMeetingAudioAccess,
            audioStorageMode: audioStorageMode,
            speakerLabelsEnabled: speakerLabelsEnabled,
            inRoomSpeakerProcessingMode: inRoomSpeakerProcessingMode,
            onlineCallSpeakerProcessingMode: onlineCallSpeakerProcessingMode,
            piiRedactionEnabled: piiRedactionEnabled,
            profile: profile
        )
    }

    static func startSnapshot(
        _ snapshot: MeetingRecordingSourceSnapshot,
        log: (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingRecordingSourcePrompt") },
        report: @MainActor (Error) -> Void = { AnalyticsService.shared.recordError($0, area: .meetingStartConfiguration) }
    ) async throws {
        var configuration: MeetingCaptureConfiguration
        do {
            guard SettingsStore.shared.fluidMeetEnabled else { throw MeetingCoordinatorError.featureDisabled }
            guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(snapshot.profile) else { throw CancellationError() }
            let microphones = await MeetingCaptureSourceCatalog.microphoneSnapshot()
            let applications = try await snapshot.defaults.mode == .onlineCall && snapshot.defaults.effectiveApplicationAudioScope == .selectedApplication
                ? MeetingCaptureSourceCatalog.availableApplications() : []
            try Task.checkCancellation()
            guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(snapshot.profile) else { throw CancellationError() }
            configuration = try snapshot.configuration(applications: applications, microphones: microphones.identities)
            if !SettingsStore.shared.meetingSaveAudio || SettingsStore.shared.meetingEncryptLocalRecordings ||
                SettingsStore.shared.meetingPIIRedactionEnabled || SettingsStore.shared.meetingMaskSavedVoices {
                configuration.windowVideo = nil
            }
        } catch {
            if !(error is CancellationError) {
                log(
                    "Meeting start_configuration outcome=failed source=prompt mode=\(snapshot.defaults.mode.rawValue) " +
                        "scope=\(snapshot.defaults.effectiveApplicationAudioScope.rawValue) errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))"
                )
            }
            report(error)
            throw error
        }
        _ = try await AppServices.shared.meetingSessionCoordinator.startRecording(configuration: configuration)
    }

    private func showPanel() -> Bool {
        MeetingDetectionPromptController.shared.dismissForSourceSelection()
        if self.panel == nil {
            let content = AnyView(AdaptiveAppTheme(accent: SettingsStore.shared.accentColor) {
                MeetingRecordingSourcePromptContent(controller: self)
                    .environment(\.locale, AppLocalization.locale)
            })
            self.panel = MeetingFloatingPanelFactory.make(
                size: NSSize(width: 392, height: 348), resizable: false, content: content, allowsKeyboardFocus: true
            )
        }
        guard let panel = self.panel, let screen = OverlayScreenResolver.screenForCurrentPointer() ?? NSScreen.main else { return false }
        panel.setFrame(MeetingDetectionPromptController.defaultFrame(panelSize: panel.frame.size, visibleFrame: screen.visibleFrame), display: false)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        return true
    }
}

struct MeetingRecordingSourcePromptContent: View {
    @ObservedObject var controller: MeetingRecordingSourcePromptController
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record this meeting?").font(self.theme.typography.bodyStrong)
            Text("Choose what to record. Your source choice is saved.")
                .font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText)
            if self.controller.isLoading {
                ProgressView("Finding audio sources…").controlSize(.small)
            } else if let snapshot = self.controller.snapshot {
                self.sourceSelector(snapshot)
                self.microphoneSelector(snapshot)
                if snapshot.defaults.mode == .onlineCall, snapshot.audioStorageMode == .retainedFiles,
                   !SettingsStore.shared.meetingEncryptLocalRecordings, !snapshot.piiRedactionEnabled,
                   !SettingsStore.shared.meetingMaskSavedVoices,
                   snapshot.defaults.effectiveApplicationAudioScope == .systemAudio || snapshot.selectedApplication != nil {
                    MeetingWindowVideoPicker(selected: Binding(get: { self.controller.snapshot?.windowVideo },
                                                              set: self.controller.selectWindowVideo),
                                             recordsCallWindow: Binding(get: { self.controller.snapshot?.recordsCallWindow },
                                                                        set: self.controller.selectCallWindow),
                                             application: snapshot.selectedApplication)
                        .disabled(self.controller.isStarting)
                }
            }
            if let error = self.controller.errorMessage {
                FluidWarningLabel(error)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(self.recordingDescription)
                    .font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText)
            }
            Spacer(minLength: 0)
            FluidGlassControlGroup {
                HStack {
                    Button("Cancel") { self.controller.cancel() }.keyboardShortcut(.cancelAction).fluidAction()
                    Button("Refresh") { self.controller.refresh() }.fluidAction()
                        .disabled(self.controller.isLoading || self.controller.isStarting)
                    Spacer()
                    Button(AppLocalization.text(self.controller.isStarting ? "Starting…" : "Record")) { self.controller.confirm() }
                        .keyboardShortcut(.defaultAction).fluidAction(.primary)
                        .disabled(!self.controller.canConfirm)
                }
            }
            Text("Press the meeting shortcut again or Return to record.")
                .font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText)
        }
        .padding(16)
        .frame(width: 392, height: 348, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 16).fill(self.theme.palette.contentBackground))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(self.theme.palette.separator.opacity(0.55), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Choose meeting recording sources")
    }

    private var recordingDescription: String {
        guard let snapshot = self.controller.snapshot else { return AppLocalization.text("Nothing is recording yet.") }
        if snapshot.defaults.mode == .inRoom { return AppLocalization.text("Only your microphone will be recorded.") }
        if snapshot.defaults.effectiveApplicationAudioScope == .systemAudio {
            return AppLocalization.text("System audio and your mic will be recorded, including apps opened during the meeting.")
        }
        if snapshot.selectedApplication == nil { return AppLocalization.text("Choose an app, or In person for mic only.") }
        return AppLocalization.text("App audio and your microphone will be recorded.")
    }

    private func sourceSelector(_ snapshot: MeetingRecordingSourceSnapshot) -> some View {
        let recent = snapshot.availableRecentApplication
        let sections = MeetingAppRegistry.pickerSections(
            MeetingAppPickerEntry.entries(applications: MeetingRecordingSourceResolver.applicationChoices(from: snapshot.applications), installed: snapshot.installedApplications)
                .filter { $0.application != recent || recent == nil },
            bundleIdentifier: { $0.bundleIdentifier },
            name: { $0.displayName },
            isBackgroundItem: { _ in false }
        )
        return Menu {
            if let recent {
                self.applicationEntry(MeetingApplicationOption(identity: recent), snapshot: snapshot)
                Divider()
            }
            Button("In person · mic only") { self.controller.selectApplication(nil) }
            Button("System audio · all apps") { self.controller.selectSystemAudio() }
            Divider()
            ForEach(sections.usual) { option in
                self.pickerEntry(option, snapshot: snapshot)
            }
            if !sections.others.isEmpty {
                Menu("Other apps") {
                    ForEach(sections.others) { option in
                        self.pickerEntry(option, snapshot: snapshot)
                    }
                }
            }
            Divider()
            Button("Refresh apps") { self.controller.refresh() }
        } label: {
            Text(self.sourceSelectionLabel(snapshot))
                .lineLimit(1).truncationMode(.middle)
        }
        .fluidDropdownStyle(fillsWidth: true)
        .accessibilityLabel("App to record")
        .accessibilityValue(self.sourceSelectionLabel(snapshot))
        .disabled(self.controller.isStarting)
    }

    private func sourceSelectionLabel(_ snapshot: MeetingRecordingSourceSnapshot) -> String {
        if snapshot.defaults.mode == .inRoom { return AppLocalization.text("In person · mic only") }
        if snapshot.defaults.effectiveApplicationAudioScope == .systemAudio { return AppLocalization.text("System audio · all apps") }
        return snapshot.selectedApplication.map(snapshot.applicationLabel) ?? AppLocalization.text("Choose an app…")
    }

    @ViewBuilder
    private func pickerEntry(_ entry: MeetingAppPickerEntry, snapshot: MeetingRecordingSourceSnapshot) -> some View {
        if let application = entry.application {
            self.applicationEntry(MeetingApplicationOption(identity: application), snapshot: snapshot)
        } else {
            MeetingApplicationMenuEntry(title: entry.unavailableLabel, icon: snapshot.applicationIcons[entry.bundleIdentifier]) {}.disabled(true)
        }
    }

    private func applicationEntry(_ option: MeetingApplicationOption, snapshot: MeetingRecordingSourceSnapshot) -> some View {
        let name = snapshot.applicationLabel(option.identity)
        return MeetingApplicationMenuEntry(
            title: name,
            icon: snapshot.applicationIcons[option.identity.bundleIdentifier],
            selected: snapshot.selectedApplication?.bundleIdentifier == option.identity.bundleIdentifier
                && snapshot.selectedApplication?.processID == option.identity.processID
                && snapshot.selectedApplication?.capturesAllInstances == option.identity.capturesAllInstances
        ) { self.controller.selectApplication(option.identity) }
    }

    private func microphoneSelector(_ snapshot: MeetingRecordingSourceSnapshot) -> some View {
        Menu {
            ForEach(snapshot.microphones.identities, id: \.captureDeviceID) { microphone in
                Button(microphone.displayName) { self.controller.selectMicrophone(microphone.captureDeviceID) }
            }
        } label: {
            Text(snapshot.microphoneSelectionLabel)
                .lineLimit(1).truncationMode(.middle)
        }
        .fluidDropdownStyle(fillsWidth: true)
        .accessibilityLabel("Microphone to record")
        .accessibilityValue(snapshot.microphoneSelectionLabel)
        .disabled(self.controller.isStarting)
    }
}

/// Native menu state keeps the checkmark separate from the application's icon.
struct MeetingApplicationMenuEntry: View {
    let title: String
    var icon: MeetingApplicationIcon?
    var selected = false
    var systemImage = "app"
    let action: () -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { self.selected }, set: { _ in self.action() })) {
            Label {
                Text(self.title)
            } icon: {
                if let icon {
                    Image(nsImage: icon.image)
                } else {
                    Image(systemName: self.systemImage)
                }
            }
        }
    }
}
