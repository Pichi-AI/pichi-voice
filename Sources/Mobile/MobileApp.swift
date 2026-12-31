import Combine
import SwiftUI
import UIKit

/// iOS host composition of the same application services. Every domain operation remains in
/// the existing coordinator, pipeline, registry, settings, resource and storage owners.
@MainActor
final class AppServices: ObservableObject {
    /// Only the process composition owns ActivityKit presentation.
    static let shared = AppServices(recordingActivity: MobileRecordingActivityOwner())
    let accountSession: AccountSessionService
    let privateProfiles: PrivateProfileService
    private var cloudPublicationActivation: PichiCloudPublicationActivation?
    var cloudPublication: PichiCloudPublicationService? { cloudPublicationActivation?.service }
    let asr: ASRService
    let meetingSessionCoordinator: MeetingSessionCoordinator
    let meetingProcessingPipeline: MeetingProcessingPipeline
    let meetingStore: any MeetingSessionStoring
    let meetingAudioActivityArbiter: AudioActivityArbiter
    let meetingLocation: MeetingLocationService
    let transcriptPrivacy: PichiTranscriptPrivacyService
    let requiredResources: MobileRequiredResources
    let privacyActivation: MobilePrivacyActivation
    let recordingActivity: MobileRecordingActivityOwner?
    /// Other apps on this device read live transcripts through it. Production composition only.
    private(set) var localAPI: MobileLocalAPIBridge?
    private var requiredPreparationTask: Task<Void, Never>?
    private var launchChores: Task<Void, Never>?
    /// True from a launch until it has looked at the model files.
    private var owesModelCheck = false
    private let wordDictionary: @MainActor () -> MobileWordDictionary
    /// Words of the person's own that only their sound tells.
    private(set) var soundCorrections: MobileSoundCorrections?
    @Published private(set) var isUIReady = false
    @Published private(set) var hasRestoredAccount = false
    private var accountRestorationTask: Task<Void, Never>?
    private var initialRecoveryTask: Task<Void, Never>?
    private var isTerminating = false
    private var accountValidationTask: Task<Void, Never>?
    private static var didCleanExportStaging = false
    private let settings: SettingsStore
    private let meetingModelResidency: MeetingModelResidencyCoordinator
    private var idlePreparationObservers: Set<AnyCancellable> = []
    private var idleResourceObservers: Set<AnyCancellable> = []
    private var observedSpeakerStore: MeetingDiarizationModelStore?
    private var idleResourceRevision = UUID()
    private var idleResourceUpdateTask: Task<Void, Never>?
    private var pendingIdleResourceEvent = false
    private var isSceneActive = false
    private var hasRestoredInitialState = false
    private var lastIdleDecision: [String: String]?
    private let speakerPreparation: MobileSpeakerPreparation?
    private lazy var idlePreparation = MeetingIdlePreparationController<MeetingIdlePreparationToken>(
        prepare: { [settings, transcriptPrivacy, meetingProcessingPipeline, speakerPreparation] in
            MeetingTimelineTrace.shared?.record("idle_preparation_request")
            do {
                let token = try await MobileSpeakerPreparation.$current.withValue(speakerPreparation) {
                    try await meetingProcessingPipeline.prepareSelectedIdleResources(prepareFirst: {
                        guard await settings.meetingPIIRedactionEnabled,
                              let token = try await transcriptPrivacy.prepareInstalledForIdle() else { return nil }
                        return { await transcriptPrivacy.releaseIdlePreparation(token) }
                    })
                }
                MeetingTimelineTrace.shared?.record("idle_preparation_result", fields: ["outcome": token == nil ? "no_resource" : "resource_ready"])
                return token
            } catch {
                MeetingTimelineTrace.shared?.record("idle_preparation_result", fields: [
                    "outcome": error is CancellationError ? "cancelled" : "failed",
                    "errorType": String(reflecting: type(of: error))])
                throw error
            }
        }, release: { [meetingProcessingPipeline] token in await meetingProcessingPipeline.releaseIdleResources(token) })

    init(store: (any MeetingSessionStoring)? = nil,
         capture injectedCapture: (any MeetingCaptureControlling)? = nil,
         settings: SettingsStore? = nil,
         meetingModelResidency: MeetingModelResidencyCoordinator? = nil,
         accountSession: AccountSessionService? = nil,
         privateProfiles: PrivateProfileService? = nil,
         publicationHTTP: (any PichiPublicationHTTPPerforming)? = nil,
         recordingCipher: (@MainActor @Sendable (PrivateProfileSnapshot) async throws -> MeetingRecordingCipher)? = nil,
         privacy: PichiTranscriptPrivacyService? = nil,
         privacyRedactor: (any TranscriptTextRedacting)? = nil,
         microphoneResolver: (@MainActor (String?) async throws -> MeetingMicrophoneIdentity)? = nil,
         recordingActivity: MobileRecordingActivityOwner? = nil,
         requiredResources: MobileRequiredResources? = nil,
         wordDictionary: @escaping @MainActor () -> MobileWordDictionary = { .shared }) {
        self.wordDictionary = wordDictionary
        let isProductionComposition = store == nil && settings == nil && accountSession == nil
            && privateProfiles == nil && injectedCapture == nil && privacy == nil && privacyRedactor == nil
            && microphoneResolver == nil && publicationHTTP == nil && recordingCipher == nil
            && meetingModelResidency == nil
        self.speakerPreparation = isProductionComposition && !Self.isHostedUnitTest
            ? MobileSpeakerPreparation.makeIfSupported() : nil
        // Before anything here can open a model.
        if isProductionComposition { MobileCompiledModelCache.remove(MobileCompiledModelCache.retireEarlierVersions()) }
        // Only a deliberate facade injection can install an observer in a fixture.
        // A generic test store must never touch the global facade or production HTTP.
        let publicationStore = isProductionComposition ? PrivateProfileMeetingStore.shared
            : store as? PrivateProfileMeetingStore
        // A cold-start operation only. Additional service compositions must not remove
        // files currently being used by an already-open native share sheet.
        if !Self.didCleanExportStaging {
            try? MeetingSharePayload.cleanupAbandonedShares()
            Self.didCleanExportStaging = true
        }
        self.accountSession = accountSession ?? .production()
        self.privateProfiles = privateProfiles ?? (isProductionComposition ? .shared : .init())
        let settings = settings ?? SettingsStore.shared
        self.settings = settings
        self.meetingLocation = MeetingLocationService(settings: settings)
        settings.migrateMobileSetup()
        let store = store ?? MeetingSessionStore.shared
        // The process composition shares one residency owner. Other hosts can supply
        // an owned lifetime without terminating another composition's admission.
        let residency = meetingModelResidency ?? .shared
        self.meetingModelResidency = residency
        let asr = ASRService(meetingModelResidency: residency, settings: settings)
        let privacy = privacy ?? PichiTranscriptPrivacyService(beginOrdinaryWork: {
            // An admitted recording joins its matching preparation on the deferred worker.
            // Other privacy operations retire the optional lease before native work begins.
            if await MainActor.run(body: { asr.activeExclusiveActivity == .meeting || residency.isExclusive }) { return nil }
            return try await residency.beginOperationRetiringIdle(owner: "text-privacy", modelID: "selected-text-privacy")
        }, endOrdinaryWork: { token in await residency.endOperation(token) })
        // A host can decorate the prepared privacy service without replacing its
        // installation/readiness lifecycle or the shared publication contract.
        let meetingRedactor: any TranscriptTextRedacting = privacyRedactor ?? privacy
        let resolveMicrophone = microphoneResolver ?? { try await IOSMeetingCaptureEngine.defaultMicrophone(preferredUID: $0) }
        self.asr = asr; self.meetingStore = store; self.transcriptPrivacy = privacy
        self.recordingActivity = recordingActivity
        self.requiredResources = requiredResources
            ?? MobileRequiredResources(speakerLabelsEnabled: { settings.meetingSpeakerLabelsEnabled })
        self.privacyActivation = MobilePrivacyActivation(settings: settings, canPrepare: {
            asr.activeExclusiveActivity == nil && !asr.hasActiveModelPreparation
                && !residency.isExclusive
        }, prepare: { progress in
            try await privacy.prepare(progress: progress)
        })
        let pipeline = MeetingProcessingPipeline(asrServiceProvider: { asr }, settings: settings,
            privacyRedactorProvider: { try settings.transcriptPrivacyRedactor(wrapping: meetingRedactor) },
            prepareDiarizationModel: { _ = try await MeetingDiarizationModelStore.shared.ensureInstalled(includingVoiceEncoder: true) },
            prepareDiarizationDependencies: { try await MeetingDiarizationModelStore.shared.prepare(dependencies: $0) },
            // The person's words are found in any case form here, not as the literal phrases of the Mac app.
            dictionaryEntriesProvider: { [] }, wordCorrectionProvider: { wordDictionary().correction() })
        self.meetingProcessingPipeline = pipeline
        let capture = injectedCapture ?? IOSMeetingCaptureEngine(memoryConsumerFactory: { session, _, track, event in
            try await pipeline.memoryConsumer(for: session.id, track: track, eventHandler: event)
        })
        let arbiter = AudioActivityArbiter { asr }
        self.meetingAudioActivityArbiter = arbiter
        self.meetingSessionCoordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: pipeline, audioArbiter: arbiter,
            preferredMicrophoneUID: { settings.meetingRecordingDefaults.microphoneCoreAudioUID },
            speechActivityModel: MeetingSileroActivityArtifacts.open,
            settings: settings,
            locationResolver: injectedCapture == nil ? self.meetingLocation : nil,
            defaultConfigurationResolver: { mode, title in
                // Preferences are one immutable request snapshot. Async discovery/preparation
                // cannot substitute later Settings values into a running meeting.
                let profile = publicationStore.map { _ in PrivateProfileStorage.current }
                let preferences = settings.meetingRecordingDefaults
                let modelID = settings.selectedSpeechModel.rawValue
                let savedBackendID = settings.meetingTranscriptionBackendID
                let storageMode: MeetingAudioStorageMode = settings.meetingSaveAudio ? .retainedFiles : .memoryOnly
                let maskSavedVoices = settings.meetingMaskSavedVoices
                let speakerLabelsEnabled = settings.meetingSpeakerLabelsEnabled
                let speakerProcessingMode = settings.meetingSpeakerProcessingMode(for: mode)
                let piiRedactionEnabled = settings.meetingPIIRedactionRequested
                let supported = PichiMeetingProviderFactory.registeredLanguageCodes(for: modelID) ?? []
                let language = preferences.languageCode.flatMap { supported.contains($0) ? $0 : nil }
                    ?? PichiMeetingProviderFactory.defaultLanguageCode(for: modelID) ?? "auto"
                let microphone = try await resolveMicrophone(preferences.microphoneCoreAudioUID)
                try Task.checkCancellation()
                guard settings.selectedSpeechModel.rawValue == modelID,
                      settings.meetingTranscriptionBackendID == savedBackendID,
                      profile.map({ PrivateProfileStorage.isReadable($0) && PrivateProfileStorage.acceptsNewWork }) != false
                else { throw CancellationError() }
                let configuration = PichiMeetingProviderFactory.applyingTranscriptOnlyStreamingSupport(to:
                    MeetingCaptureConfiguration(mode: mode, title: title, languageCode: language,
                        microphone: microphone, timestampDefaultTitle: true, audioStorageMode: storageMode, maskSavedVoices: maskSavedVoices,
                        speakerLabelsEnabled: speakerLabelsEnabled, speakerProcessingMode: speakerProcessingMode,
                        piiRedactionEnabled: piiRedactionEnabled), selectedModelID: modelID,
                    isAppleSilicon: CPUArchitecture.isAppleSilicon)
                // Deployment admission uses the frozen privacy request. The processing owner
                // prepares its pinned text redactor before recognizing or publishing speech.
                if storageMode == .memoryOnly || configuration.effectiveSpeakerProcessingMode == .streaming {
                    let backendID = PichiMeetingProviderFactory.selectedBackendID(languageCode: language,
                        selectedModelID: modelID, savedBackendID: savedBackendID)
                    _ = try pipeline.validateMemoryAudioInput(configuration: configuration, backendID: backendID)
                }
                try Task.checkCancellation()
                guard settings.selectedSpeechModel.rawValue == modelID,
                      settings.meetingTranscriptionBackendID == savedBackendID else { throw CancellationError() }
                return configuration
            },
            redactorProvider: { try settings.transcriptPrivacyRedactor(wrapping: meetingRedactor) },
            validateRecordingModels: {
                try await asr.prepareSelectedModelForRecording()
            },
            prepareRecordingDependencies: { try await MeetingDiarizationModelStore.shared.prepare(dependencies: $0) },
            validateFrozenRecordingConfiguration: {
                try PichiMeetingProviderFactory.validateRecordingConfiguration($0, isAppleSilicon: CPUArchitecture.isAppleSilicon)
            }
        )
        // Live words and pending speech do not change which resources a recording needs.
        for publisher in [
            settings.objectWillChange.eraseToAnyPublisher(),
            asr.objectWillChange.eraseToAnyPublisher(),
            meetingSessionCoordinator.changesOutsideLiveText,
            self.requiredResources.objectWillChange.eraseToAnyPublisher(),
        ] {
            publisher.sink { [weak self] in
                Task { @MainActor in
                    // objectWillChange arrives before its new setting/activity is committed.
                    await Task.yield()
                    await self?.updateIdlePreparation()
                }
            }.store(in: &idlePreparationObservers)
        }
        residency.ordinaryOperationEvents.sink { [weak self] in
            Task { @MainActor in await self?.idleResourcesChanged() }
        }.store(in: &idlePreparationObservers)
        observeIdleResourceStores()
        let recordingKeys = isProductionComposition
            ? MeetingRecordingKeychainStore(namespace: MeetingRecordingKeychainStore.defaultNamespace) : nil
        let resolveRecordingCipher: @MainActor @Sendable (PrivateProfileSnapshot, Bool) async throws -> MeetingRecordingCipher? = { profile, create in
            guard let publicationStore else { return nil }
            guard PrivateProfileStorage.isReadable(profile) else { throw AccountError.staleOperation }
            let cipher: MeetingRecordingCipher?
            if let recordingCipher { cipher = try await recordingCipher(profile) }
            else if let recordingKeys {
                if let existing = try await recordingKeys.load(profileID: profile.id) { cipher = existing }
                else {
                    let sourceExists = try await publicationStore.hasEncryptedPersistenceData(in: profile)
                    let outboxExists = profile.isGuest ? false : try PichiPublicationOutboxStore.hasEncryptedPersistenceData(in: profile)
                    guard !sourceExists, !outboxExists else { throw MeetingRecordingCipher.Failure.unavailableKey }
                    cipher = create ? try await recordingKeys.loadOrCreate(profileID: profile.id) : nil
                }
            } else { cipher = nil }
            guard PrivateProfileStorage.isReadable(profile) else { throw AccountError.staleOperation }
            if let cipher { try await publicationStore.installEncryptionCipher(cipher, for: profile) }
            return cipher
        }
        do {
            try self.privateProfiles.configure(isBusy: { [weak self] in
                guard let self else { return true }
                return (publicationStore != nil && self.cloudPublicationActivation?.isInstalled != true)
                    || !self.meetingSessionCoordinator.isQuiescent || !self.asr.canBeginPrivateProfileTransition
                    || self.privateProfiles.hasRetainedCaptureStopHandler
            }, isCapturing: { [weak self] in
                guard let self else { return false }
                return !self.meetingSessionCoordinator.isQuiescent || self.privateProfiles.hasRetainedCaptureStopHandler
            }, prepare: { [weak self] in
                guard let self else { throw AccountError.isolationRequired }
                await self.cancelLaunchChores()
                await self.updateIdlePreparation()
                await MobileWordDictionary.shared.prepareForProfileTransition()
                try await PrivateProfileSources.prepare(coordinator: self.meetingSessionCoordinator, asr: self.asr)
            }, activate: { [weak self] profile in
                guard let self else { throw AccountError.isolationRequired }
                _ = try await resolveRecordingCipher(profile, false)
                try await PrivateProfileSources.activate(profile, asr: self.asr)
                // Apply the profile's choice now. On launch, restoreInitialLocalStateIfReady
                // starts automatic preparation once the UI and recovery are ready.
                self.privacyActivation.restore(deferringPreparation: !self.hasRestoredInitialState)
            }, conceal: { [weak self] in
                guard let self else { throw AccountError.isolationRequired }
                await self.privacyActivation.prepareForPrivateProfileTransition()
                await self.recordingActivity?.conceal(admittedSessionID: self.meetingSessionCoordinator.activeSession?.id)
                await PrivateProfileSources.conceal()
            })
            try self.accountSession.installLifecycle(self.privateProfiles)
            if isProductionComposition { PrivateProfileStorage.closeAdmission() }
        } catch {
            DebugLogger.shared.warning("Private profile lifecycle unavailable", source: "MobileAppServices")
        }
        if let publicationStore {
            let http: (any PichiPublicationHTTPPerforming)? = isProductionComposition
                ? self.accountSession.configuration.flatMap { try? PichiPublicationHTTPClient(configuration: $0) }
                : publicationHTTP
            let service = PichiCloudPublicationService(account: self.accountSession, meetings: publicationStore,
                profiles: self.privateProfiles, http: http, savesDraftsOnly: true,
                requiredSharingDisclosure: MobileCloudSharingDisclosure.version,
                recordingCipher: { profile in
                    guard let cipher = try await resolveRecordingCipher(profile, true) else { throw MeetingRecordingCipher.Failure.unavailableKey }
                    return cipher
                }, localEncryptionRequested: { profile in
                    guard PrivateProfileStorage.isReadable(profile) else { return false }
                    return settings.meetingEncryptLocalRecordings
                }, deleteAcceptedRecording: { [weak self] id, owner, expectedSourceSHA256 in
                    guard let self else { throw AccountError.staleOperation }
                    let profile = PrivateProfileStorage.current
                    guard owner.matches(profile), PrivateProfileStorage.isReadable(profile),
                          self.privateProfiles.isPrivateDataVisible, !self.privateProfiles.isTransitioning else { throw AccountError.staleOperation }
                    try await self.meetingSessionCoordinator.deleteSession(id: id, expectedOwnership: owner, validating: { source in
                        try Task.checkCancellation()
                        guard try PichiProtectedPublicationSource.localFingerprint(for: source) == expectedSourceSHA256 else {
                            throw PichiPublicationOutboxFailure.receiptConflict
                        }
                    })
                })
            self.cloudPublicationActivation = PichiCloudPublicationActivation(service: service,
                account: self.accountSession, profiles: self.privateProfiles)
        }
        meetingSessionCoordinator.transcribesAfterUnexpectedStop = true
        soundCorrections = MobileSoundCorrections(coordinator: meetingSessionCoordinator, store: store, dictionary: wordDictionary)
        recordingActivity?.observe(meetingSessionCoordinator)
        if isProductionComposition && !Self.isHostedUnitTest {
            let grantStore = MobileLocalAPIKeychainGrantStore()
            grantStore.forgetEarlierInstallation(settings)
            let bridge = MobileLocalAPIBridge(
                recorder: MobileLocalAPICoordinatorRecording(coordinator: meetingSessionCoordinator,
                    required: self.requiredResources, privacyActivation: privacyActivation, settings: settings,
                    publications: .visibleProfile(self.privateProfiles), store: store, wordDictionary: wordDictionary),
                grantStore: grantStore,
                environment: .production(services: self, settings: settings, kiosk: .shared))
            bridge.observe(self.privateProfiles, restored: $hasRestoredAccount)
            localAPI = bridge
        }
    }

    /// Hosted unit tests compose their own services; the app process must not serve beside them.
    private static var isHostedUnitTest: Bool {
        #if DEBUG
        NSClassFromString("XCTestCase") != nil
        #else
        false
        #endif
    }

    func signalUIReady() async {
        guard !isUIReady else { return }
        isUIReady = true
        await restoreAccountBeforePrivateUI()
        await restoreInitialLocalStateIfReady()
    }

    private func restoreInitialLocalStateIfReady() async {
        guard isUIReady, !isTerminating, !hasRestoredInitialState, hasRestoredAccount, PrivateProfileStorage.acceptsNewWork else { return }
        let profile = PrivateProfileStorage.current
        await meetingSessionCoordinator.ensureRestored()
        // The launch and a protected-data notification can both join the same
        // recovery scan. Only the first to resume owns the remaining startup work.
        guard !isTerminating, !hasRestoredInitialState, PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else { return }
        hasRestoredInitialState = true
        privacyActivation.restore()
        owesModelCheck = true
        // Its own task: the screen that asked may go away while the chores wait for a recording to end.
        launchChores = Task { @MainActor [weak self] in await self?.runLaunchChores(profile) }
        await updateIdlePreparation()
    }

    /// The work a launch owes beside its screen. It reads the whole history and loads and checks model
    /// files, which a recording asked for by a link needs right after the link is answered.
    private func runLaunchChores(_ profile: PrivateProfileSnapshot) async {
        guard await waitUntilFreeForLaunchChores(profile) else { return await finishModelCheck() }
        // Read and indexed now, so the first recording's live text does not wait for it.
        _ = await wordDictionary().active.prepared()
        await meetingSessionCoordinator.sweepExpiredAudio()
        // A link may have arrived while the history was read.
        guard await waitUntilFreeForLaunchChores(profile) else { return await finishModelCheck() }
        requiredPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Artifact installation only. ASR follows explicit selection; optional privacy
            // has its own requested transaction and is never downloaded here.
            try? await requiredResources.prepare(modelID: settings.selectedSpeechModel.rawValue)
            await finishModelCheck()
        }
    }

    /// The check counts as other work on the model and lets a prepared one go, so the model is prepared
    /// ahead only after it. Prepared earlier, it would be loaded twice at every launch.
    private func finishModelCheck() async {
        owesModelCheck = false
        await updateIdlePreparation()
    }

    /// False once the chores are cancelled or their profile is closed.
    private func waitUntilFreeForLaunchChores(_ profile: PrivateProfileSnapshot) async -> Bool {
        while !Task.isCancelled {
            await localAPI?.waitForLinks()
            if meetingSessionCoordinator.isQuiescent, !meetingSessionCoordinator.hasPendingStart { break }
            try? await Task.sleep(for: .seconds(1))
        }
        return !Task.isCancelled && PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile)
    }

    func restoreAccountBeforePrivateUI() async {
        guard !isTerminating else { return }
        if accountRestorationTask == nil {
            accountRestorationTask = Task { @MainActor in
                if let publication = cloudPublicationActivation {
                    do { try await publication.install() }
                    catch {
                        DebugLogger.shared.warning("Cloud publication composition unavailable", source: "MobileAppServices")
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                // The saved profile opens from local data; the server confirms it below.
                await accountSession.restore(deferringServerValidation: true)
                guard !Task.isCancelled else { return }
                let current = PrivateProfileStorage.current
                if current.isReadable { PrivateProfileStorage.select(current) }
                // Keep private UI/recovery closed instead of silently skipping
                // encrypted guest manifests while their key is unavailable.
                guard await cloudPublication?.openEncryptedLocalStorage() ?? true else {
                    DebugLogger.shared.warning("Local recording encryption key unavailable", source: "MobileAppServices")
                    return
                }
                guard !Task.isCancelled, !isTerminating else { return }
                hasRestoredAccount = true
                // Let the store scan while the first screen is built. A profile that changed
                // during unlock gets its own check and recovery after commit.
                initialRecoveryTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled, !self.isTerminating, !self.hasRestoredInitialState,
                          self.privateProfiles.isPrivateDataVisible, !self.privateProfiles.isTransitioning,
                          PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(current) else { return }
                    await self.meetingSessionCoordinator.ensureRestored()
                }
                accountValidationTask = Task { @MainActor in
                    if accountSession.isAwaitingLegacyServerValidation { await accountSession.restoreAfterConnectivity() }
                    guard !Task.isCancelled else { return }
                    await cloudPublicationActivation?.activateAfterAccountCommand()
                }
            }
        }
        await accountRestorationTask?.value
    }
    func restorePrivateSourcesAfterCommit() async {
        let profile = PrivateProfileStorage.current
        guard !Task.isCancelled, PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else { return }
        guard await cloudPublication?.openEncryptedLocalStorage() ?? true,
              PrivateProfileStorage.isReadable(profile) else { return }
        await meetingSessionCoordinator.ensureRestored()
        guard !Task.isCancelled, PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else { return }
        // A recording started meanwhile appears on the Lock Screen without waiting for the server.
        await recordingActivity?.resumeAfterProfileCommit()
        guard !Task.isCancelled, PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else { return }
        // The server may have replaced a saved account while startup was
        // waiting for its recovery scan. Only the committed profile can resume it.
        if isUIReady, !hasRestoredInitialState {
            await restoreInitialLocalStateIfReady()
            guard !Task.isCancelled, PrivateProfileStorage.acceptsNewWork,
                  PrivateProfileStorage.isReadable(profile) else { return }
        }
        await cloudPublicationActivation?.activateAfterAccountCommand()
        guard !Task.isCancelled, PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else { return }
        await updateIdlePreparation()
    }

    func setSceneActive(_ active: Bool) async {
        isSceneActive = active
        localAPI?.setSceneActive(active)
        await cloudPublication?.notifySceneActive(active)
        await updateIdlePreparation()
    }

    func protectedDataDidBecomeAvailable() async {
        guard !isTerminating else { return }
        if !hasRestoredAccount {
            let observed = accountRestorationTask
            await observed?.value
            guard !isTerminating, !Task.isCancelled else { return }
            if !hasRestoredAccount {
                // Another window may already be retrying after the same failed attempt.
                if accountRestorationTask == observed { accountRestorationTask = nil }
                await restoreAccountBeforePrivateUI()
            }
            guard !isTerminating, !Task.isCancelled else { return }
            await restoreInitialLocalStateIfReady()
        }
        if !isTerminating { await cloudPublication?.notifyServerAvailabilityChanged() }
    }

    func didReceiveMemoryWarning() async {
        await idlePreparation.didReceiveMemoryWarning()
        await speakerPreparation?.retire()
    }

    private func cancelLaunchChores() async {
        initialRecoveryTask?.cancel()
        launchChores?.cancel()
        await launchChores?.value
        launchChores = nil
        requiredPreparationTask?.cancel()
        await requiredPreparationTask?.value
        requiredPreparationTask = nil
        await initialRecoveryTask?.value
        initialRecoveryTask = nil
    }

    func shutdownForTermination() async {
        isTerminating = true
        await recordingActivity?.shutdown()
        accountRestorationTask?.cancel(); await accountRestorationTask?.value
        accountRestorationTask = nil
        accountValidationTask?.cancel(); await accountValidationTask?.value
        accountValidationTask = nil
        await cloudPublicationActivation?.shutdown()
        await accountSession.shutdown()
        await cancelLaunchChores()
        await idlePreparation.shutdown()
        await speakerPreparation?.retire(terminating: true)
        await meetingSessionCoordinator.shutdownForTermination()
        await asr.shutdownForTermination()
    }

    var hasActivePrivateCapture: Bool {
        meetingSessionCoordinator.isRecording || privateProfiles.hasRetainedCaptureStopHandler
    }
    func stopPrivateCaptureAndLogout() async {
        if meetingSessionCoordinator.isRecording { _ = try? await meetingSessionCoordinator.stopAndTranscribe() }
        else { await privateProfiles.requestCaptureStop() }
        await accountSession.logout()
    }
    func retryPrivateProfileCleanupAndLogout() async { await accountSession.logout() }

    private func updateIdlePreparation() async {
        observeIdleResourceStores()
        let coordinator = meetingSessionCoordinator
        let meetingActivity = coordinator.hasPendingStart || coordinator.isRecording || coordinator.isProcessing
            || asr.activeExclusiveActivity == .meeting
        let otherWork = !coordinator.isQuiescent && !meetingActivity
            || (asr.activeExclusiveActivity != nil && asr.activeExclusiveActivity != .meeting)
            || asr.hasActiveModelPreparation
            || (meetingModelResidency.isExclusive && !meetingActivity)
            || meetingModelResidency.hasOrdinaryOperations
            || isPreparingIdleResources || owesModelCheck
        let identity = [transcriptPrivacy.checkpointIdentity ?? "", settings.selectedSpeechModel.rawValue,
                        settings.meetingTranscriptionBackendID.rawValue,
                        settings.meetingRecordingDefaults.languageCode ?? "",
                        String(settings.meetingPIIRedactionEnabled), String(settings.meetingSpeakerLabelsEnabled),
                        settings.meetingSpeakerProcessingMode(for: .inRoom).rawValue, String(settings.meetingSaveAudio)].joined(separator: "|")
        let enabled = settings.meetingPIIRedactionEnabled || settings.meetingSpeakerProcessingMode(for: .inRoom) == .streaming
        if MeetingTimelineTrace.enabled {
            let decision = ["sceneActive": String(isSceneActive), "uiReady": String(isUIReady),
                "restoreComplete": String(hasRestoredInitialState), "quiescent": String(coordinator.isQuiescent),
                "recordingActivity": String(meetingActivity), "otherWork": String(otherWork), "enabled": String(enabled),
                "speakerOrVADResourceWork": String(isPreparingIdleResources),
                "ordinaryResidencyWork": String(meetingModelResidency.hasOrdinaryOperations),
                "adoptionSupported": String(asr.supportsPreparedProviderAdoption), "hasResidencyOwner": String(asr.idleModelResidency != nil)]
            if decision != lastIdleDecision {
                lastIdleDecision = decision
                MeetingTimelineTrace.shared?.record("idle_preparation_decision", fields: decision)
            }
        }
        await idlePreparation.update(.init(isSceneActive: isSceneActive, isUIReady: isUIReady && hasRestoredInitialState && PrivateProfileStorage.acceptsNewWork,
            preparationEnabled: enabled, configurationIdentity: identity,
            hasRecordingActivity: meetingActivity, hasOtherModelWork: otherWork, resourceRevision: idleResourceRevision))
        if !PrivateProfileStorage.acceptsNewWork || !settings.meetingSpeakerLabelsEnabled ||
            settings.meetingSpeakerProcessingMode(for: .inRoom) != .streaming {
            await speakerPreparation?.retire()
        } else if !isSceneActive && !meetingActivity {
            await speakerPreparation?.retire(keepFile: true)
        }
    }

    private var isPreparingIdleResources: Bool {
        if requiredResources.isPreparing || MeetingSpeechActivityResources.shared.isPreparing { return true }
        switch observedSpeakerStore?.state {
        case .checking?, .downloading?: return true
        default: return false
        }
    }

    private func observeIdleResourceStores() {
        let store = PichiMeetingProviderFactory.speakerModelStore(for: settings.selectedSpeechModel.rawValue,
            speakerProcessingMode: settings.meetingSpeakerProcessingMode(for: .inRoom))
        guard idleResourceObservers.isEmpty || store !== observedSpeakerStore else { return }
        observedSpeakerStore = store
        idleResourceObservers.removeAll()
        let publishers = [store?.objectWillChange, MeetingSpeechActivityResources.shared.objectWillChange,
                          MeetingDiarizationModelStore.shared.objectWillChange].compactMap { $0 }
        for publisher in publishers {
            publisher.sink { [weak self] in
                Task { @MainActor in await Task.yield(); await self?.idleResourcesChanged() }
            }.store(in: &idleResourceObservers)
        }
    }

    private func idleResourcesChanged() async {
        pendingIdleResourceEvent = true
        guard idleResourceUpdateTask == nil else { return }
        idleResourceUpdateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            repeat {
                pendingIdleResourceEvent = false
                await Task.yield()
                // A recording's readiness checks publish store state too. Preserve its
                // admitted claim; the normal adapter revalidates it before adoption.
                if !meetingSessionCoordinator.hasPendingStart, !meetingSessionCoordinator.isRecording,
                   !meetingSessionCoordinator.isProcessing, asr.activeExclusiveActivity != .meeting {
                    idleResourceRevision = UUID()
                }
                await updateIdlePreparation()
            } while pendingIdleResourceEvent
            idleResourceUpdateTask = nil
        }
    }
}

@main
struct PichiVoiceMobileApp: App {
    @StateObject private var services = AppServices.shared
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var kiosk = MobileKioskAccess.shared
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG && targetEnvironment(simulator)
    /// Hosted fixtures own their service composition and the shared profile scope.
    /// Keep the hosted app inert so its UI cannot restore another account concurrently.
    private var isHostedFixtureHost: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["PICHI_MOBILE_HOSTED_FIXTURE"] == "1"
            || environment["PICHI_NATIVE_HTTP_ACCEPTANCE"] == "1"
            || environment["PICHI_NATIVE_QA_ACCEPTANCE"] == "1"
    }
    #endif

    var body: some Scene {
        WindowGroup {
            AdaptiveAppTheme(accent: settings.accentColor) {
                #if DEBUG && targetEnvironment(simulator)
                if isHostedFixtureHost { Color.clear.accessibilityHidden(true) }
                else if MobileAutomaticSettingsReview.isRequested { MobileAutomaticSettingsReview() }
                else if MobileSharedGuestHistoryReview.isRequested { MobileSharedGuestHistoryReview() }
                else { ordinaryRoot }
                #else
                ordinaryRoot
                #endif
            }.task {
                #if DEBUG && targetEnvironment(simulator)
                if isHostedFixtureHost || MobileAutomaticSettingsReview.isRequested || MobileSharedGuestHistoryReview.isRequested { return }
                #endif
                #if DEBUG
                // Hosted unit probes own their injected model operations. The ordinary
                // UI-test application runs in another process and retains real startup.
                if NSClassFromString("XCTestCase") != nil { return }
                if ProcessInfo.processInfo.environment["PICHI_UI_CAPTION_REVIEW"] == "1" { return }
                #if targetEnvironment(simulator)
                // Saved-meeting presentation tests use the normal root/store while
                // skipping unrelated launch-time artifact installation and inference.
                if ProcessInfo.processInfo.environment["PICHI_UI_SAVED_MEETING_REVIEW"] == "1" { return }
                #endif
                #endif
                await services.signalUIReady()
            }
            // The initial task may outlive a scene transition while restoration joins.
            // This one source owns both initial and later phase values, so its old
            // captured scene cannot overwrite a newer foreground event after restore.
            .onChange(of: scenePhase, initial: true) { _, phase in
                #if DEBUG && targetEnvironment(simulator)
                if isHostedFixtureHost || MobileAutomaticSettingsReview.isRequested || MobileSharedGuestHistoryReview.isRequested { return }
                #endif
                Task { await services.setSceneActive(phase == .active) }
            }
            // `pichivoice://` links from connected apps; the account callback uses its own session.
            .onOpenURL { url in services.localAPI?.handle(url) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                #if DEBUG && targetEnvironment(simulator)
                if isHostedFixtureHost || MobileAutomaticSettingsReview.isRequested || MobileSharedGuestHistoryReview.isRequested { return }
                #endif
                Task { await services.protectedDataDidBecomeAvailable() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                #if DEBUG && targetEnvironment(simulator)
                if isHostedFixtureHost || MobileAutomaticSettingsReview.isRequested || MobileSharedGuestHistoryReview.isRequested { return }
                #endif
                Task { await services.didReceiveMemoryWarning() }
            }
        }
    }

    @ViewBuilder private var ordinaryRoot: some View {
        #if DEBUG
        if ProcessInfo.processInfo.environment["PICHI_UI_CAPTION_REVIEW"] == "1" { MobileCaptionScrollReview() }
        else { meetingRoot }
        #else
        meetingRoot
        #endif
    }

    @ViewBuilder private var meetingRoot: some View {
        PrivateProfileRoot(services: services, profiles: services.privateProfiles) { privateMeetingContent }
            .modifier(MobileLinkCover(bridge: services.localAPI))
    }

    @ViewBuilder private var privateMeetingContent: some View {
        if kiosk.isEnabled {
            MobileKioskRoot(coordinator: services.meetingSessionCoordinator, required: services.requiredResources,
                privacyActivation: services.privacyActivation, access: kiosk,
                audioArbiter: services.meetingAudioActivityArbiter)
        } else if !settings.mobileSetupCompleted {
            MobileOnboarding(accountSession: services.accountSession, cloudPublication: services.cloudPublication,
                asr: services.asr, required: services.requiredResources, privacy: services.privacyActivation,
                audioArbiter: services.meetingAudioActivityArbiter)
        } else {
                MobileMeetingRoot(coordinator: services.meetingSessionCoordinator, asr: services.asr,
                    store: services.meetingStore, privacy: services.transcriptPrivacy,
                    required: services.requiredResources, privacyActivation: services.privacyActivation,
                    accountSession: services.accountSession, cloudPublication: services.cloudPublication,
                    microphones: { await IOSMeetingCaptureEngine.microphoneSnapshot() })
        }
    }
}

#if DEBUG
/// Isolated UI automation uses the production caption viewport without a microphone,
/// model or stored meeting. It cannot be selected in a distributed Release app.
private struct MobileCaptionScrollReview: View {
    @State private var rows: [MeetingLiveBubbleComposer.Row] = (0..<100).map { index in
        .init(id: UUID(), speaker: .you,
              text: "Проверка \(index). Русский и English текст продолжаются в одном разговоре.",
              isPartial: false, showsLabel: index == 0)
    }

    var body: some View {
        MeetingLiveBubbleScrollList(rows: rows, documentStyle: true)
            .padding(24)
            .task {
                while !Task.isCancelled, rows.count < 180 {
                    do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
                    rows.append(.init(id: UUID(), speaker: .you, text: "Продолжение \(rows.count). New words keep arriving.",
                                      isPartial: false, showsLabel: false))
                }
            }
    }
}
#endif
