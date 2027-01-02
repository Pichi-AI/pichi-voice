//
//  AppServices.swift
//  Fluid
//
//  Centralized service container to reduce SwiftUI view type complexity.
//  By holding heavy services here (outside ContentView's @StateObject declarations),
//  we reduce the generic type signature of ContentView, which helps avoid
//  Swift runtime type metadata crashes at app launch.
//
//  DEFENSIVE STRATEGY (2025-12-21):
//  This file implements multiple layers of defense against startup crashes:
//  1. Services are lazily initialized (not created until first access)
//  2. A startup gate prevents any heavy work before UI is ready
//  3. Combined with the 1.5s delay in ContentView for belt-and-suspenders approach
//

import Combine
import Foundation

/// Centralized container for app-wide services.
/// This exists to reduce ContentView's generic type signature complexity,
/// which has been observed to cause EXC_BAD_ACCESS crashes during Swift
/// runtime type metadata resolution at app launch.
@MainActor
final class AppServices: ObservableObject {
    /// Shared singleton instance
    static let shared = AppServices()

    lazy var privateProfiles: PrivateProfileService = {
        let profiles = PrivateProfileService.shared
        do {
            try profiles.configure(isBusy: { [weak self] in
                guard let self else { return true }
                return self._cloudPublicationActivation?.isInstalled != true
                    || MeetingScreenRecorder.shared.phase.busy
                    || self._meetingSessionCoordinator?.isQuiescent == false
                    || self._asr?.canBeginPrivateProfileTransition == false
                    || self._fileTranscriptionService?.isTranscribing == true
                    || PrivateProfileService.shared.hasRetainedCaptureStopHandler
                    || TranscriptionHistoryStore.shared.admittedRecordingWriteCount > 0
            }, isCapturing: { [weak self] in
                guard let self else { return false }
                return self._meetingSessionCoordinator?.isQuiescent == false || self._asr?.isRunningOrStarting == true
                    || MeetingScreenRecorder.shared.phase.busy
                    || PrivateProfileService.shared.hasRetainedCaptureStopHandler
                    || TranscriptionHistoryStore.shared.admittedRecordingWriteCount > 0
            }, prepare: { [weak self] in
                guard let self else { throw AccountError.isolationRequired }
                await self._localAIModelResidency?.shutdown(); self._localAIModelResidency = nil
                MeetingCallObservationService.shared.detachDetection(self._meetingAutoDetector); self._meetingAutoDetector = nil
                MeetingRecordingPillController.shared.deactivate()
                await MeetingExporter.shared.retireProfile()
                try await PrivateProfileSources.prepare(coordinator: self._meetingSessionCoordinator, asr: self._asr)
                self._fileTranscriptionService = nil
                self.summaryControllers.removeAll(); self.activeSummaryControllers.removeAll()
                self.activeMeetingSummarySession = nil
            }, activate: { [weak self] profile in
                guard let self else { throw AccountError.isolationRequired }
                try await PrivateProfileSources.activate(profile,
                    asr: self.isTerminating ? nil : self._asr)
                if !self.isTerminating, self.isUIReady { self.refreshFluidMeetAvailability() }
            }, conceal: { [weak self] in
                guard let self else { throw AccountError.isolationRequired }
                // A screen recording may already be audio-only at this point.
                await MeetingScreenRecorder.shared.finishBeforeExit()
                let warmup = self.privateAIStartupWarmup
                warmup?.cancel(); await warmup?.value
                self.privateAIStartupWarmup = nil
                MeetingCallObservationService.shared.detachDetection(self._meetingAutoDetector); self._meetingAutoDetector = nil
                MeetingRecordingPillController.shared.deactivate()
                await PrivateProfileSources.conceal()
            }, didCommit: { [weak self] profile in
                AnalyticsService.shared.recordInstallationMode(isGuest: profile.isGuest)
                AnalyticsCrashReportSubscriber.shared.recordDeliveredAgain()
                self?.openedHotkeyManager?.adoptProfile(SettingsStore.shared)
                // prepare retired the previous profile's residency with its settings observation.
                // The committed profile gets its own controller, as signalUIReady gives one at startup.
                guard PrivateProfileStorage.acceptsNewWork else { return }
                self?.refreshLocalAIResidency()
                SettingsStore.placeDefaultCleanupTargets(in: profile)
                YearReviewInvitation.shared.prepare(fresh: false)
            }, yieldOptionalWork: { [weak self] in
                await self?._asr?.cancelLaunchModelLoadAndWait()
            }, endsWithProcess: true)
        } catch {
            DebugLogger.shared.warning("Private profile composition unavailable", source: "AppServices")
        }
        PrivateProfileStorage.closeAdmission()
        return profiles
    }()
    lazy var accountSession: AccountSessionService = {
        let service = AccountSessionService.production()
        do { try service.installLifecycle(self.privateProfiles) }
        catch { DebugLogger.shared.warning("Private profile lifecycle unavailable", source: "AppServices") }
        return service
    }()
    private var _cloudPublicationActivation: PichiCloudPublicationActivation?
    var cloudPublication: PichiCloudPublicationService {
        self.cloudPublicationActivation.service
    }
    private var cloudPublicationActivation: PichiCloudPublicationActivation {
        if let existing = _cloudPublicationActivation { return existing }
        let account = self.accountSession
        let http = account.configuration.flatMap { try? PichiPublicationHTTPClient(configuration: $0) }
        let service = PichiCloudPublicationService(account: account, meetings: .shared,
            profiles: privateProfiles, http: http)
        let owner = PichiCloudPublicationActivation(service: service, account: account, profiles: privateProfiles)
        self._cloudPublicationActivation = owner
        return owner
    }
    private var accountRestorationTask: Task<Void, Never>?
    private var accountValidationTask: Task<Void, Never>?
    @Published private(set) var hasRestoredAccount = false

    func restoreAccountBeforePrivateUI() async {
        if self.accountRestorationTask == nil {
            let session = self.accountSession, publication = self.cloudPublicationActivation
            self.accountRestorationTask = Task { @MainActor in
                do { try await publication.install() }
                catch {
                    DebugLogger.shared.warning("Cloud publication composition unavailable", source: "AppServices")
                    return
                }
                guard !Task.isCancelled, !self.isTerminating else { return }
                // The saved profile opens from local data. The server confirms it below, after
                // the window has its content, so a slow network does not hold the launch.
                await session.restore(deferringServerValidation: true)
                guard !Task.isCancelled else { return }
                let current = PrivateProfileStorage.current
                if current.isReadable {
                    PrivateProfileStorage.select(current)
                    AnalyticsService.shared.recordInstallationMode(isGuest: current.isGuest)
                }
                guard !Task.isCancelled, !self.isTerminating else { return }
                self.hasRestoredAccount = true
                YearReviewInvitation.shared.prepare(fresh: YearReviewInvitation.isFirstLaunch)
                self.accountValidationTask = Task { @MainActor in
                    if session.isAwaitingLegacyServerValidation { await session.restoreAfterConnectivity() }
                    guard !Task.isCancelled, !self.isTerminating else { return }
                    await publication.activateAfterAccountCommand()
                }
            }
        }
        await self.accountRestorationTask?.value
    }

    func restorePrivateSourcesAfterCommit() async {
        let profile = PrivateProfileStorage.current
        guard !Task.isCancelled, !self.isTerminating,
              PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else { return }
        await self._meetingSessionCoordinator?.ensureRestored()
        guard !Task.isCancelled, !self.isTerminating,
              PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else { return }
        await self._cloudPublicationActivation?.activateAfterAccountCommand()
        guard !Task.isCancelled, !self.isTerminating,
              PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else { return }
        // Source activation runs with admission closed. Reconcile availability only
        // after the exact new profile commits and its asynchronous restoration joins.
        self.refreshFluidMeetAvailability()
        LocalAPIServer.shared.start()
    }

    var hasActivePrivateCapture: Bool {
        self._meetingSessionCoordinator?.isRecording == true || self._asr?.isRunning == true
            || self.privateProfiles.hasRetainedCaptureStopHandler
    }

    func stopPrivateCaptureAndLogout() async {
        if self._meetingSessionCoordinator?.isRecording == true {
            _ = try? await self._meetingSessionCoordinator?.stopAndTranscribe()
        } else { await self.privateProfiles.requestCaptureStop() }
        await self.logout()
    }

    /// The dictation model may still be reloading after a recording. That must not refuse a sign-out.
    func logout() async {
        await self._asr?.cancelDictationModelRestoreAndWait()
        await self.accountSession.logout()
    }

    func retryPrivateProfileCleanupAndLogout() async {
        await self._asr?.cancelDictationModelRestoreAndWait()
        if !self.privateProfiles.hasRetainedCaptureStopHandler,
           self._meetingSessionCoordinator?.isQuiescent != false,
           self._asr?.canBeginPrivateProfileTransition != false,
           self._fileTranscriptionService?.isTranscribing != true
        {
            try? await TranscriptionHistoryStore.shared.retryAdmittedRecordingWrites()
        }
        await self.accountSession.logout()
    }

    /// Every main window, including the menu bar's reopened window, uses this listener.
    lazy var hotkeyManager: GlobalHotkeyManager = {
        let settings = SettingsStore.shared
        let manager = GlobalHotkeyManager(
            asrService: self.asr,
            primaryShortcuts: settings.primaryDictationShortcuts,
            promptModeShortcut: settings.promptModeHotkeyShortcut,
            commandModeShortcut: settings.commandModeHotkeyShortcut,
            rewriteModeShortcut: settings.rewriteModeHotkeyShortcut,
            promptShortcutAssignments: settings.dictationPromptShortcutAssignments(),
            promptModeShortcutEnabled: settings.promptModeShortcutEnabled,
            commandModeShortcutEnabled: settings.commandModeShortcutEnabled,
            rewriteModeShortcutEnabled: settings.rewriteModeShortcutEnabled
        )
        manager.setHotkeyMode(settings.hotkeyMode)
        manager.registerDebugToggleTriggerIfEnabled()
        self.openedHotkeyManager = manager
        return manager
    }()
    /// Pichi: nil until a window asks for the listener, which then reads the open profile by itself.
    private weak var openedHotkeyManager: GlobalHotkeyManager?

    // MARK: - Startup Gate

    /// Flag indicating the UI has completed its initial render.
    /// Heavy operations should wait until this is true.
    @Published private(set) var isUIReady: Bool = false
    @Published private(set) var meetingAutoDetectHealth: MeetingAutoDetector.Health?
    @Published private(set) var meetingAutomaticTarget: MeetingAutoDetector.ResolvedTarget?

    /// Call this once the main UI has finished its initial layout.
    /// This signals that it's safe to start heavy services.
    func signalUIReady() {
        if !self.isUIReady {
            DebugLogger.shared.info("🚦 UI Ready signal received - services can now initialize", source: "AppServices")
            self.isUIReady = true
            Task { @MainActor in
                await self.restoreAccountBeforePrivateUI()
                guard !self.isTerminating, PrivateProfileStorage.acceptsNewWork else { return }
                self.refreshFluidMeetAvailability()
                self.refreshLocalAIResidency()
                self.prewarmLocalPrivateAIForStartup()
            }
        }
    }

    // MARK: - Lazy Services

    private var _localAIModelResidency: LocalAIModelResidencyController?
    private var privateAIStartupWarmup: Task<Void, Never>?
    private var localAIResidencySlot: SettingsStore.DictationShortcutSlot = .primary
    private var isTerminating = false

    /// Startup warming belongs to the app so closing its window cannot cancel a native load.
    /// The existing service owns artifact selection, cancellation and meeting admission.
    private func prewarmLocalPrivateAIForStartup() {
        guard self.isUIReady, !self.isTerminating, self.privateAIStartupWarmup == nil else { return }
        let appID = DictationAppSession.shared.appID
        let settings = SettingsStore.shared
        let route = DictationProviderRoute.resolve(settings: settings, dictationSlot: .primary, appBundleID: appID)
        guard DictationAIPostProcessingGate.isProviderConfigured(route: route, settings: settings) else { return }
        guard route.usesPrivateAI, PrivateAIIntegrationService.isLocalRuntimeConfigured else { return }
        self.privateAIStartupWarmup = Task {
            await PrivateAIIntegrationService.shared.prewarmDictation(localOnly: true)
        }
    }

    /// Window visibility does not own native model lifetime. Requests before the
    /// startup gate are fulfilled by signalUIReady's initial reconciliation.
    func refreshLocalAIResidency(for slot: SettingsStore.DictationShortcutSlot? = nil) {
        guard self.isUIReady, !self.isTerminating else { return }
        if let slot { self.localAIResidencySlot = slot }
        if self._localAIModelResidency == nil {
            DictationAppSession.shared.start()
            let controller = LocalAIModelResidencyController(dependencies: .init(
                selectedRoute: { [weak self] in
                    guard let self else { return nil }
                    let appID = DictationAppSession.shared.appID
                    let slot = self.localAIResidencySlot
                    let settings = SettingsStore.shared
                    let route = DictationProviderRoute.resolve(settings: settings, dictationSlot: slot, appBundleID: appID)
                    guard DictationAIPostProcessingGate.isProviderConfigured(route: route, settings: settings) else { return nil }
                    return OllamaChatAdapter.supports(route.baseURL) ? route : nil
                },
                canWarm: { [weak self] in
                    guard let self else { return false }
                    return !self.hasActiveMeetingActivity && !self.hasActiveFileTranscriptionActivity
                        && !MeetingModelResidencyCoordinator.shared.isExclusive
                        && !MeetingSummaryActivityCoordinator.shared.isProcessing
                        && MeetingSummaryActivityCoordinator.shared.selectionLock == nil
                        && self.activeMeetingSummarySession == nil
                },
                warm: { try await DictationPostProcessingService.shared.prewarmLocalModel($0) },
                isReady: { try await LocalAIModelResidencyTransport.isReady($0) },
                release: { await LocalAIModelResidencyTransport.releaseWhileIdle($0) },
                releaseForTermination: { await LocalAIModelResidencyTransport.release($0) },
                // Owned by the controller: profile retirement and termination end it with the
                // controller, so an old profile's queued change cannot recreate residency.
                changes: SettingsStore.shared.objectWillChange
                    .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
                    .filter { [weak self] _ in MainActor.assumeIsolated { self?.isTerminating == false } }
                    .eraseToAnyPublisher()
            ))
            self._localAIModelResidency = controller
            controller.start()
        }
        self._localAIModelResidency?.refresh()
    }

    /// Audio hardware observation service (lazily initialized)
    private var _audioObserver: AudioHardwareObserver?
    var audioObserver: AudioHardwareObserver {
        if let existing = self._audioObserver {
            return existing
        }
        DebugLogger.shared.info("🔊 Lazily creating AudioHardwareObserver", source: "AppServices")
        let observer = AudioHardwareObserver()
        self._audioObserver = observer
        self.setupAudioObserverForwarding()
        return observer
    }

    /// Automatic speech recognition service (lazily initialized)
    private var _asr: ASRService?
    var asr: ASRService {
        if let existing = self._asr {
            return existing
        }
        DebugLogger.shared.info("🎤 Lazily creating ASRService", source: "AppServices")
        let service = ASRService()
        self._asr = service
        self.setupASRForwarding()
        return service
    }

    private var _fileTranscriptionService: FileTranscriptionService?
    var fileTranscriptionService: FileTranscriptionService {
        if let existing = self._fileTranscriptionService {
            return existing
        }
        let service = FileTranscriptionService(asrService: self.asr)
        self._fileTranscriptionService = service
        return service
    }

    /// Active summaries outlive navigation. Idle controllers belong to their views;
    /// weak lookup preserves identity across multiple views without retaining every
    /// meeting document visited during the app's lifetime.
    private struct SummaryControllerReference {
        weak var value: PichiMeetingSummaryController?
    }
    private var summaryControllers: [UUID?: SummaryControllerReference] = [:]
    private var activeSummaryControllers: [UUID?: PichiMeetingSummaryController] = [:]
    @Published private(set) var activeMeetingSummarySession: MeetingSession?

    func meetingSummaryController(for sessionID: UUID?, generator: PichiMeetingSummaryGenerator = .init()) -> PichiMeetingSummaryController {
        self.summaryControllers = self.summaryControllers.filter { $0.value.value != nil }
        self.activeSummaryControllers = self.activeSummaryControllers.filter { $0.value.mustStay }
        if let existing = self.summaryControllers[sessionID]?.value { return existing }
        let controller = PichiMeetingSummaryController(sessionID: sessionID, generator: generator)
        controller.summarySaved = { id, language in
            MeetingExporter.shared.groundedSummarySaved(id, language: language)
        }
        controller.generationStateChanged = { [weak self] controller in
            // Selection/activity admission already permits only one active attempt.
            // Release ownership only after inference and resource restoration joined.
            // A failure stays until the next attempt or another model, so returning to the meeting shows it.
            // So does a summary that has no file.
            self?.activeSummaryControllers[sessionID] = controller.mustStay ? controller : nil
            self?.activeMeetingSummarySession = controller.generating ? controller.sourceSession : nil
        }
        self.summaryControllers[sessionID] = SummaryControllerReference(value: controller)
        return controller
    }

    private var _microphonePreferenceCoordinator: MicrophonePreferenceCoordinator?
    var microphonePreferenceCoordinator: MicrophonePreferenceCoordinator {
        if let existing = self._microphonePreferenceCoordinator {
            return existing
        }
        let coordinator = MicrophonePreferenceCoordinator()
        self._microphonePreferenceCoordinator = coordinator
        return coordinator
    }

    private var _meetingAudioActivityArbiter: AudioActivityArbiter?
    var meetingAudioActivityArbiter: AudioActivityArbiter {
        if let existing = self._meetingAudioActivityArbiter {
            return existing
        }
        let arbiter = AudioActivityArbiter { [weak self] in
            guard let self else { throw MeetingCoordinatorError.activityInProgress }
            return self.asr as any ASRActivityLeasing
        }
        self._meetingAudioActivityArbiter = arbiter
        return arbiter
    }

    private let meetingHooks: [any MeetingLifecycleHook] = [MeetingExporter.shared]
    private(set) lazy var meetingSummaryGeneration = MeetingSummaryGeneration(hooks: self.meetingHooks)

    /// Set by the open meeting view so quit can save notes typed in the last second.
    weak var meetingNotes: MeetingNotesModel?

    private var _meetingSessionCoordinator: MeetingSessionCoordinator?
    lazy var meetingLocation = MeetingLocationService()
    var meetingSessionCoordinator: MeetingSessionCoordinator {
        if let existing = self._meetingSessionCoordinator {
            return existing
        }
        DebugLogger.shared.info("Lazily creating MeetingSessionCoordinator", source: "AppServices")
        let pipeline = MeetingProcessingPipeline(
            asrServiceProvider: { AppServices.shared.asr },
            prepareDiarizationDependencies: { try await MeetingDiarizationModelStore.shared.prepare(dependencies: $0) }
        )
        let capture = MeetingCaptureEngine(memoryConsumerFactory: { session, _, track, event in
            try await pipeline.memoryConsumer(for: session.id, track: track, eventHandler: event)
        })
        let coordinator = MeetingSessionCoordinator(
            store: MeetingSessionStore.shared,
            capture: capture,
            processing: pipeline,
            audioArbiter: self.meetingAudioActivityArbiter,
            preferredMicrophoneUID: { [weak self] in
                self?.microphonePreferenceCoordinator.inputDeviceForCapture()?.uid
            },
            speechActivityModel: MeetingSileroActivityArtifacts.open,
            prepareSpeechActivity: { try await MeetingSpeechActivityResources.shared.prepare() },
            locationResolver: self.meetingLocation,
            // The coordinator prepares the frozen speaker dependency profile only when the
            // capture mode needs it; the ASR lifecycle remains owned by the existing service.
            validateRecordingModels: {
                let model = SettingsStore.shared.selectedSpeechModel
                let registered = PichiMeetingProviderFactory.registeredBackendDescriptor(for: model.rawValue) != nil
                guard CPUArchitecture.isAppleSilicon || (registered && !model.requiresAppleSilicon) else {
                    throw MeetingProviderOptionsError.unsupportedArchitecture
                }
            },
            validateFrozenRecordingConfiguration: { configuration in
                try PichiMeetingProviderFactory.validateRecordingConfiguration(
                    configuration,
                    isAppleSilicon: CPUArchitecture.isAppleSilicon
                )
            },
            failureReporter: { operation, error in
                AnalyticsService.shared.recordError(error, area: AnalyticsErrorArea(operation))
            },
            onRecordingStarted: {
                AnalyticsService.shared.recordUsage(mode: .liveMeeting)
            },
            activityReporter: { report in
                AnalyticsService.shared.recordMeetingActivity(report)
                PichiSurveyCoordinator.shared.schedule.noteMeetingActivity(report)
                NotificationService.showInterruptedMeetingIfNeeded(for: report)
            },
            calendarProvider: MeetingCalendarConnection.shared,
            isCalendarEnabled: { MeetingCalendarConnection.shared.recordingCalendarEnabled },
            detectedCallApplication: { [weak self] in
                self?.meetingAutomaticTarget.map {
                    MeetingApplicationIdentity(bundleIdentifier: $0.bundleIdentifier, processID: $0.pid, displayName: $0.bundleIdentifier)
                }
            },
            keepsNewAudioCompact: true,
            compactsEarlierAudio: true,
            hasPowerForCompaction: { MeetingAudioCompaction.hasPower(ProcessInfo.processInfo.thermalState, onBattery: MeetingAudioCompaction.isOnBattery) },
            hooks: self.meetingHooks
        )
        self._meetingSessionCoordinator = coordinator
        PichiMeetingRatingPromptController.shared.observe(coordinator)
        self.setupMeetingCoordinatorForwarding()
        // Attach end monitoring to every captured call, including manual and menu-bar starts.
        // Start-prompt episodes remain consumed until the meeting's own evidence ends.
        coordinator.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak coordinator] _ in
                // Deliveries are queued, so read the state as it is now before calling a recording over.
                Self.synchronizeMeetingEndWatch(
                    state: coordinator?.state,
                    session: coordinator?.activeSession,
                    detector: self?._meetingAutoDetector
                )
                if let currentState = coordinator?.state, MeetingOverlayVisibility.isVisible(for: currentState) {
                    MeetingRecordingSourcePromptController.shared.recordingDidStart()
                }
                MeetingStillRecordingNudgeController.shared.synchronizeRecording(
                    sessionID: Self.recordingSessionID(state: coordinator?.state, session: coordinator?.activeSession)
                )
            }
            .store(in: &self.cancellables)
        Task { @MainActor in
            let profile = PrivateProfileStorage.current
            guard SettingsStore.shared.fluidMeetEnabled,
                  PrivateProfileStorage.acceptsNewWork,
                  PrivateProfileStorage.isReadable(profile) else { return }
            MeetingRecordingPillController.shared.activate(coordinator: coordinator)
            await coordinator.ensureRestored()
            guard SettingsStore.shared.fluidMeetEnabled,
                  PrivateProfileStorage.acceptsNewWork,
                  PrivateProfileStorage.isReadable(profile) else { return }
            await coordinator.sweepExpiredAudio()
            coordinator.nameSavedMeetings { AppleIntelligenceMeetingTitler.supports(languageCode: $0.languageCode) }
        }
        return coordinator
    }

    /// Standalone — activated once, independently of `meetingSessionCoordinator`'s lazy getter.
    private var _meetingAutoDetector: MeetingAutoDetector?
    var meetingAutoDetector: MeetingAutoDetector {
        if let existing = self._meetingAutoDetector {
            return existing
        }
        let detector = MeetingAutoDetector(
            workspaceEvents: WorkspaceEventsMonitor(),
            micActivity: CoreAudioMicActivitySignal(),
            audioProcessActivity: CoreAudioProcessActivityProvider(),
            windowSnapshotProvider: CGWindowSnapshotProvider(),
            browserTabReader: MeetingModuleBrowserTabReader(),
            activityGate: LiveDetectionActivityGate(),
            clock: SystemClock(),
            isNativeDetectionEnabled: { SettingsStore.shared.fluidMeetEnabled && SettingsStore.shared.meetingAutoDetectEnabled },
            isBrowserDetectionEnabled: {
                SettingsStore.shared.fluidMeetEnabled && SettingsStore.shared.meetingAutoDetectEnabled && SettingsStore.shared.meetingAutoDetectBrowserEnabled
            },
            lastSpeechAt: { [weak self] in self?._meetingSessionCoordinator?.lastLiveSpeechAt }
        )
        self._meetingAutoDetector = detector
        self.wireMeetingAutoDetector(detector)
        if SettingsStore.shared.fluidMeetEnabled { MeetingCallObservationService.shared.attachDetection(detector) }
        DebugLogger.shared.info("detector-started", source: "MeetingAutoDetector")
        return detector
    }

    private func wireMeetingAutoDetector(_ detector: MeetingAutoDetector) {
        // The detector is lazy; a manual recording may already be running when it is created.
        Self.synchronizeMeetingEndWatch(
            state: self._meetingSessionCoordinator?.state,
            session: self._meetingSessionCoordinator?.activeSession,
            detector: detector
        )
        detector.onAutomaticTargetChanged = { [weak self, weak detector] target in
            self?.meetingAutomaticTarget = target
            // A cleared target may be detector teardown; never re-arm a watch from it.
            guard target != nil else { return }
            Self.synchronizeMeetingEndWatch(
                state: self?._meetingSessionCoordinator?.state,
                session: self?._meetingSessionCoordinator?.activeSession,
                detector: detector
            )
        }
        // Lock, sleep and user switch drop the end watch; a recording that kept running is watched again.
        detector.onRearmed = { [weak self, weak detector] in
            Self.synchronizeMeetingEndWatch(
                state: self?._meetingSessionCoordinator?.state,
                session: self?._meetingSessionCoordinator?.activeSession,
                detector: detector
            )
        }
        detector.onPromptRequested = { [weak detector] request in
            guard !MeetingRecordingSourcePromptController.shared.isPresented else {
                detector?.timeoutDismissed(episodeID: request.episodeID)
                return
            }
            MeetingDetectionPromptController.shared.present(request)
        }
        detector.onHealthChanged = { [weak self] health in
            self?.meetingAutoDetectHealth = health
        }
        detector.onStillRecordingNudge = { [weak self, weak detector] in
            guard let self, let sessionID = detector?.pendingEndConfirmationSessionID,
                  self.canStopMeetingAfterEndConfirmation(sessionID: sessionID)
            else { return }
            MeetingStillRecordingNudgeController.shared.present(sessionID: sessionID)
        }
        detector.onStillRecordingNudgeWithdrawn = {
            MeetingStillRecordingNudgeController.shared.hide()
        }
        detector.onSuggestDisablingAutoDetect = {
            MeetingAutoDetectDismissalAdvisor.shared.shouldSuggest = true
        }
        detector.onRecordingCommunicationModuleIdentified = { [weak self] sessionID, moduleID in
            self?._meetingSessionCoordinator?.noteCommunicationModule(moduleID, for: sessionID)
        }
        detector.onEpisodeInvalidated = { episodeID in
            MeetingDetectionPromptController.shared.invalidateEpisode(episodeID)
        }
        MeetingDetectionPromptController.shared.onStart = { [weak self] episodeID in
            guard let self else { throw MeetingAutoDetector.StartError.cannotStart }
            try await self.startAutoDetectedRecording(episodeID: episodeID)
        }
        MeetingDetectionPromptController.shared.onSetup = { [weak self] episodeID in
            // Setup is intentionally navigation-only: it must never materialize a recording.
            self?._meetingAutoDetector?.timeoutDismissed(episodeID: episodeID)
            AppNavigationRouter.shared.request(.meetingTranscription)
        }
        MeetingDetectionPromptController.shared.onDismiss = { [weak self] episodeID in
            self?._meetingAutoDetector?.dismissTapped(episodeID: episodeID, at: Date())
        }
        MeetingDetectionPromptController.shared.onTimeout = { [weak self] episodeID in
            self?._meetingAutoDetector?.timeoutDismissed(episodeID: episodeID)
        }
        MeetingStillRecordingNudgeController.shared.onDismiss = { [weak self] sessionID in
            self?._meetingAutoDetector?.stillRecordingNudgeDismissed(sessionID: sessionID)
        }
        MeetingStillRecordingNudgeController.shared.shouldContinueCountdown = { [weak self] sessionID in
            self?.canStopMeetingAfterEndConfirmation(sessionID: sessionID) == true
        }
        MeetingStillRecordingNudgeController.shared.onStop = { [weak self] sessionID in
            Task { @MainActor [weak self] in
                await self?.stopMeetingAfterEndConfirmation(sessionID: sessionID)
            }
        }
    }

    static func recordingSessionID(state: MeetingCoordinatorState?, session: MeetingSession?) -> MeetingSessionID? {
        guard let session, session.mode.capturesComputerAudio else { return nil }
        switch state {
        case let .recording(id), let .recordingDegraded(id):
            return id == session.id ? id : nil
        default:
            return nil
        }
    }

    private func canStopMeetingAfterEndConfirmation(sessionID: MeetingSessionID) -> Bool {
        guard SettingsStore.shared.fluidMeetEnabled,
              Self.recordingSessionID(state: self._meetingSessionCoordinator?.state, session: self._meetingSessionCoordinator?.activeSession) == sessionID
        else { return false }
        return self._meetingAutoDetector?.canStopAfterEndConfirmation(sessionID: sessionID) == true
    }

    private func stopMeetingAfterEndConfirmation(sessionID: MeetingSessionID) async {
        guard self.canStopMeetingAfterEndConfirmation(sessionID: sessionID),
              let coordinator = self._meetingSessionCoordinator
        else { return }
        // Capture/processing failures publish the coordinator's existing recovery state.
        _ = try? await coordinator.stopAndTranscribe()
    }

    /// Watch one positively detected call without narrowing the audio being recorded.
    /// The detector retains this association for the session even if the target changes.
    static func meetingEndWatchApplication(
        session: MeetingSession,
        target: MeetingAutoDetector.ResolvedTarget?
    ) -> MeetingApplicationIdentity? {
        guard session.mode.capturesComputerAudio else { return nil }
        let isSystemAudio = session.mode == .systemAudio
            || (session.mode == .onlineCall && session.effectiveApplicationAudioScope == .systemAudio)
        if !isSystemAudio, session.capturedApplication?.capturesAllInstances != true {
            return session.capturedApplication
        }
        guard let target,
              isSystemAudio || session.capturedApplication?.bundleIdentifier == target.bundleIdentifier
        else { return nil }
        return MeetingApplicationIdentity(
            bundleIdentifier: target.bundleIdentifier,
            processID: target.pid,
            displayName: session.capturedApplication?.displayName ?? target.bundleIdentifier
        )
    }

    /// Inputs must be the coordinator's current snapshot, not a queued state notification.
    static func synchronizeMeetingEndWatch(
        state: MeetingCoordinatorState?,
        session: MeetingSession?,
        detector: MeetingAutoDetector?
    ) {
        guard let detector else { return }
        switch state {
        case .preparing:
            break
        case let .recording(id), let .recordingDegraded(id):
            guard let session, session.id == id else {
                detector.recordingStopped()
                return
            }
            let application = Self.meetingEndWatchApplication(session: session, target: detector.automaticTarget)
            let isSystemAudio = session.mode == .systemAudio
                || (session.mode == .onlineCall && session.effectiveApplicationAudioScope == .systemAudio)
            if application == nil,
               isSystemAudio || (session.mode == .onlineCall && session.capturedApplication?.capturesAllInstances == true)
            {
                detector.awaitDetectedCall(
                    sessionID: id,
                    applicationBundleIdentifier: isSystemAudio ? nil : session.capturedApplication?.bundleIdentifier
                )
            } else {
                detector.recordingStarted(sessionID: id, application: application)
            }
        default:
            detector.recordingStopped()
        }
    }

    private func startAutoDetectedRecording(episodeID: UUID) async throws {
        guard SettingsStore.shared.fluidMeetEnabled else { throw Self.startRefusal("feature_disabled") }
        guard let detector = self._meetingAutoDetector else { throw Self.startRefusal("no_detector") }
        try await Self.startAutoDetectedRecording(
            episodeID: episodeID, detector: detector, coordinator: { self.meetingSessionCoordinator }
        )
        AppNavigationRouter.shared.request(.meetingTranscription)
    }

    private static func startRefusal(_ reason: String) -> MeetingAutoDetector.StartError {
        DebugLogger.shared.info("Meeting start_prompt outcome=refused reason=\(reason)", source: "MeetingAutoDetector")
        return .cannotStart
    }

    /// The detection prompt's Start records the app the prompt named, never a saved fixed source.
    /// The coordinator is materialized only once the episode can still start.
    static func startAutoDetectedRecording(
        episodeID: UUID,
        detector: MeetingAutoDetector,
        coordinator makeCoordinator: () -> MeetingSessionCoordinator
    ) async throws {
        guard let target = detector.resolvedTarget(for: episodeID) else { throw startRefusal("no_target") }
        guard detector.canStart(episodeID: episodeID) else { throw startRefusal("episode_not_startable") }
        let coordinator = makeCoordinator()
        var configuration = try await coordinator.defaultConfiguration(
            mode: .onlineCall,
            title: MeetingTranscriptionSetupDraft.defaultTitle(mode: .onlineCall, applicationDisplayName: nil),
            preferredBundleIdentifier: target.bundleIdentifier,
            preferredWindowID: target.windowID,
            preferredProcessID: target.pid,
            requirePreferredApplication: true
        )
        // The source is known only now. Name the call after it, like a start from the window or the menu.
        configuration.title = MeetingTranscriptionSetupDraft.defaultTitle(
            mode: configuration.mode, applicationDisplayName: configuration.application?.displayName
        )
        try Task.checkCancellation()
        guard await detector.verifyStart(episodeID: episodeID) else { throw startRefusal("episode_ended_during_configuration") }
        _ = try await coordinator.startRecording(configuration: configuration)
        detector.adoptStartedEpisode(episodeID: episodeID)
    }

    /// Read-only meeting check that does not initialize the meeting stack.
    var hasActiveMeetingSessionActivity: Bool {
        guard let coordinator = self._meetingSessionCoordinator else { return false }
        return coordinator.hasPendingStart || coordinator.state.isInProgress
    }

    var hasActiveFileTranscriptionActivity: Bool {
        self._asr?.activeExclusiveActivity == .fileTranscription
    }

    /// Read-only checks for MeetingAutoDetector: never force either lazy service into existence.
    var isMeetingSessionCoordinatorMaterialized: Bool {
        self._meetingSessionCoordinator != nil
    }

    var activeExclusiveActivityIfASRMaterialized: ASRExclusiveActivity? {
        self._asr?.activeExclusiveActivity
    }

    /// Legacy UI guard; ASRService is the atomic source of truth for acquisition.
    var hasActiveMeetingActivity: Bool {
        self.hasActiveMeetingSessionActivity || self._asr?.activeExclusiveActivity == .meeting
    }

    private var cancellables = Set<AnyCancellable>()

    private init() {
        NotificationCenter.default.publisher(for: .fluidMeetEnabledChanged)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshFluidMeetAvailability() }
            }
            .store(in: &self.cancellables)
        // CRITICAL: Services are NOT created here.
        // They are created lazily on first access, which happens AFTER the UI is ready.
        // This ensures SwiftUI's AttributeGraph has finished processing before
        // any heavy audio system work begins.
        DebugLogger.shared.info("📦 AppServices singleton created (services not yet initialized)", source: "AppServices")
    }

    /// Do not abandon an active recording or processing job when changing availability.
    func setFluidMeetEnabled(_ enabled: Bool) {
        guard enabled || !self.hasActiveMeetingSessionActivity else { return }
        SettingsStore.shared.fluidMeetEnabled = enabled
    }

    private func refreshFluidMeetAvailability() {
        guard SettingsStore.shared.fluidMeetEnabled,
              PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(PrivateProfileStorage.current) else {
            MeetingCallObservationService.shared.detachDetection(self._meetingAutoDetector)
            self._meetingAutoDetector = nil
            self.meetingAutomaticTarget = nil
            self.meetingAutoDetectHealth = nil
            MeetingDetectionPromptController.shared.cancelForFeatureDisable()
            MeetingRecordingSourcePromptController.shared.cancel()
            MeetingStillRecordingNudgeController.shared.hide()
            MeetingRecordingPillController.shared.deactivate()
            return
        }
        guard self.isUIReady else { return }
        if let coordinator = self._meetingSessionCoordinator {
            MeetingRecordingPillController.shared.activate(coordinator: coordinator)
        }
        _ = self.meetingAutoDetector
    }

    // MARK: - Change Forwarding

    /// Forward AudioHardwareObserver changes to trigger UI updates
    private func setupAudioObserverForwarding() {
        guard let observer = _audioObserver else { return }
        observer.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &self.cancellables)
    }

    /// Forward ASRService changes to trigger UI updates
    private func setupASRForwarding() {
        guard let asr = _asr else { return }
        MicrophoneUse.shared.follow(asr)
        asr.objectWillChange
            .sink { [weak self, weak asr] _ in
                guard asr?.defersStopUIInvalidation == false else { return }
                self?.objectWillChange.send()
            }
            .store(in: &self.cancellables)
    }

    private func setupMeetingCoordinatorForwarding() {
        guard let coordinator = self._meetingSessionCoordinator else { return }
        MicrophoneUse.shared.follow(coordinator)
        coordinator.changesOutsideLiveText
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &self.cancellables)
    }

    // MARK: - Safe Initialization

    /// Safely initialize all services after the UI is ready.
    /// This is the recommended way to start services - call this from ContentView.onAppear
    /// after the delay has passed.
    func initializeServicesIfNeeded() {
        guard self.isUIReady else {
            DebugLogger.shared.warning("⚠️ initializeServicesIfNeeded called before UI ready - deferring", source: "AppServices")
            return
        }

        // Access the properties to trigger lazy initialization
        _ = self.audioObserver
        _ = self.asr
        self.refreshFluidMeetAvailability()

        DebugLogger.shared.info("✅ All services initialized", source: "AppServices")
    }

    /// Pichi: what was recorded comes first, as in FluidVoice. The other steps then run side by side, so one that never
    /// returns cannot keep the speech model loaded. False when a step was still running at its limit.
    @discardableResult
    func shutdownForTermination() async -> Bool {
        self.isTerminating = true
        MeetingRecordingSourcePromptController.shared.cancel()
        self.accountRestorationTask?.cancel()
        self.accountValidationTask?.cancel()
        self.privateAIStartupWarmup?.cancel()
        MeetingCallObservationService.shared.detachDetection(self._meetingAutoDetector)
        self._meetingAutoDetector = nil
        if let coordinator = self._meetingSessionCoordinator, coordinator.ownsRecordingWork {
            await QuitStep.run("recording", limit: nil) { await coordinator.shutdownForTermination() }
        }
        var finished = true
        if TranscriptionHistoryStore.shared.admittedRecordingWriteCount > 0, self._asr?.isRunning != true {
            finished = await QuitStep.run("dictation") {
                PrivateProfileService.shared.finishStoppedCaptureForQuit()
                while TranscriptionHistoryStore.shared.admittedRecordingWriteCount > 0 {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                await TranscriptionHistoryStore.shared.finishPendingWrites()
            }
        }
        let steps = [
            Task { await QuitStep.run("speech model") {
                // A file is transcribed outside the queue that the speech service joins. `exit` must not meet it running.
                let file = Task { try? await self._fileTranscriptionService?.prepareForPrivateProfileTransition() }
                await self._asr?.shutdownForTermination()
                await file.value
            } },
            Task { await QuitStep.run("meetings") { await self._meetingSessionCoordinator?.shutdownForTermination() } },
            Task {
                // The queue pauses while the account that owns it is still open.
                let cloud = await QuitStep.run("cloud queue") { await self._cloudPublicationActivation?.shutdown() }
                let closing = Task {
                    await self.accountRestorationTask?.value
                    await self.accountValidationTask?.value
                    await self.accountSession.shutdown()
                }
                var account = await QuitStep.run("account") { await closing.value }
                if !account, self.accountSession.isRotatingGrant {
                    // Its own limits are those of the request and of the whole quit: a lost answer means a new sign-in.
                    await QuitStep.run("account refresh", limit: nil) {
                        while self.accountSession.isRotatingGrant { try? await Task.sleep(nanoseconds: 20_000_000) }
                    }
                    account = await QuitStep.run("account") { await closing.value }
                }
                return cloud && account
            },
            // A dictation nobody has read yet lies on the clipboard. What the person had copied exists only in memory.
            Task { await QuitStep.run("clipboard") { try? await self.pasteDelivery.prepareForPrivateProfileTransition() } },
            Task { await QuitStep.run("saves", self.finishSavesBeforeQuit) },
            // A command in the terminal, or copies of private sound in a folder, would outlive the app.
            Task { await QuitStep.run("outside work") { await self.privateProfiles.endOutsideWorkBeforeQuit() } },
            // Between two commands of an update an AI agent has no plugin at all.
            Task {
                guard !self.agentPlugins.changes.isEmpty else { return true }
                return await QuitStep.run("agent plugins") { await self.agentPlugins.finishBeforeQuit() }
            },
            Task { await QuitStep.run("local AI") {
                await self.privateAIStartupWarmup?.value
                await self._localAIModelResidency?.shutdown()
                self._localAIModelResidency = nil
            } },
        ]
        for step in steps {
            let stepFinished = await step.value
            finished = finished && stepFinished
        }
        // Optional export is last. In particular it must never extend the recording.
        let exported = await self.finishExportsBeforeQuit()
        // The closed services stay: the window still asks for them, and would get new ones.
        return finished && exported
    }

    private var finishExportsBeforeQuit: @MainActor () async -> Bool = { await MeetingExporter.shared.finishForQuit() }
    private var finishSavesBeforeQuit: @MainActor () async -> Void = PrivateProfileSources.finishSavesBeforeQuit
    private lazy var pasteDelivery = PasteDeliveryCoordinator.shared
    private lazy var agentPlugins = AgentPluginListModel.shared

    #if DEBUG
    /// Quitting ends the services for good, so a quit test closes its own set of them, never the shared one.
    static func forQuitTests(asr: ASRService, meetings: MeetingSessionCoordinator?, account: AccountSessionService,
                             files: FileTranscriptionService? = nil, pasteDelivery: PasteDeliveryCoordinator? = nil,
                             profiles: PrivateProfileService? = nil, agentPlugins: AgentPluginListModel? = nil,
                             finishExports: @escaping @MainActor () async -> Bool = { true },
                             finishSaves: @escaping @MainActor () async -> Void = {}) -> AppServices {
        let services = AppServices()
        services._asr = asr
        services._meetingSessionCoordinator = meetings
        services.accountSession = account
        services._fileTranscriptionService = files
        if let pasteDelivery { services.pasteDelivery = pasteDelivery }
        if let agentPlugins { services.agentPlugins = agentPlugins }
        services.privateProfiles = profiles ?? PrivateProfileService()
        services.finishExportsBeforeQuit = finishExports
        services.finishSavesBeforeQuit = finishSaves
        return services
    }
    #endif
}

extension MicrophoneUse {
    func follow(_ asr: ASRService) {
        self.follow(.dictation, asr.$isStarting.combineLatest(asr.$isRunning) { $0 || $1 })
    }

    /// The transcription after a meeting needs no microphone, although it keeps the activity of the meeting.
    func follow(_ meetings: MeetingSessionCoordinator) {
        self.follow(.meeting, meetings.$state.map { state in
            switch state {
            case .preparing, .recording, .recordingDegraded, .stopping: true
            case .idle, .processing, .completed, .interrupted, .failed: false
            }
        })
    }

    /// The sample of the owner's own voice. An open meeting offers it in its settings, and that meeting can be playing.
    func follow(_ sample: MeetingOwnerVoiceEnrollmentModel) {
        self.follow(.voiceSample, sample.$phase.map { $0 == .preparing || $0 == .recording })
    }
}
