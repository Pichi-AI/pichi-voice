import Combine
import Foundation

extension SettingsStore {
    private static let mobileSetupVersionKey = "MobileSetupVersion"
    private static let mobileSetupStepKey = "MobileSetupStep"
    private static let mobileSetupModelKey = "MobileSetupSelectedModel"
    private static let mobileSetupReplayKey = "MobileSetupReplay"
    private static let mobileBehaviorVersionKey = "MobileMeetingBehaviorVersion"
    private static let privacyRequestedKey = "MeetingPIIRedactionRequested"

    var mobileSetupCompleted: Bool {
        get { defaults.integer(forKey: Self.mobileSetupVersionKey) >= 1 }
        set {
            objectWillChange.send()
            defaults.set(newValue ? 1 : 0, forKey: Self.mobileSetupVersionKey)
            if newValue { defaults.removeObject(forKey: Self.mobileSetupReplayKey) }
        }
    }
    var mobileSetupStep: Int {
        get { min(6, max(0, defaults.integer(forKey: Self.mobileSetupStepKey))) }
        set { objectWillChange.send(); defaults.set(min(6, max(0, newValue)), forKey: Self.mobileSetupStepKey) }
    }
    /// Replay starts setup at its first page with the current model preselected. Meetings, models,
    /// privacy, location and the voice profile stay as they are.
    func resetMobileSetupProgress() {
        mobileSetupSelectedModel = nil
        defaults.set(true, forKey: Self.mobileSetupReplayKey)
        mobileSetupStep = 0
        mobileSetupCompleted = false
    }
    /// A replayed setup only revisits choices, so skipping a page keeps what the user set before.
    var isReplayingMobileSetup: Bool { defaults.bool(forKey: Self.mobileSetupReplayKey) }
    var mobileSetupSelectedModel: SpeechModel? {
        get { defaults.string(forKey: Self.mobileSetupModelKey).flatMap(SpeechModel.init(rawValue:)) }
        set { defaults.set(newValue?.rawValue, forKey: Self.mobileSetupModelKey) }
    }
    var meetingPIIRedactionRequested: Bool {
        get { defaults.object(forKey: Self.privacyRequestedKey) as? Bool ?? meetingPIIRedactionEnabled }
        set { objectWillChange.send(); defaults.set(newValue, forKey: Self.privacyRequestedKey) }
    }

    /// Preferences affect only new attempts. Encoded sessions and recovery pins are untouched.
    /// Existing installations keep their model, audio policy, explicit privacy and voice profile.
    func migrateMobileSetup() {
        if defaults.object(forKey: Self.mobileSetupVersionKey) == nil {
            let existing = [Keys.selectedSpeechModel, Keys.meetingRecordingDefaults, Keys.meetingSaveAudio,
                            Keys.meetingPIIRedactionEnabled, Keys.meetingSpeakerLabelsEnabled,
                            Keys.meetingSpeakerProcessingMode].contains { defaults.object(forKey: $0) != nil }
            defaults.set(existing ? 1 : 0, forKey: Self.mobileSetupVersionKey)
        }
        guard defaults.integer(forKey: Self.mobileBehaviorVersionKey) < 1 else { return }
        // Preserve an unknown future value. Known legacy timing choices are retired.
        let raw = defaults.string(forKey: Keys.meetingSpeakerProcessingMode)
        if raw == nil || raw.flatMap(MeetingSpeakerProcessingMode.init(rawValue:)) != nil {
            defaults.removeObject(forKey: Keys.meetingSpeakerProcessingMode)
        }
        defaults.set(true, forKey: Keys.meetingSpeakerLabelsEnabled)
        defaults.set(1, forKey: Self.mobileBehaviorVersionKey)
    }
}

/// Presentation and joining of the existing artifact operations. This owner never loads
/// inference engines or captures PCM. Background setup, onboarding and Start share one job.
@MainActor
final class MobileRequiredResources: ObservableObject {
    enum Phase: Equatable { case idle, speechActivity, speakers, speakerVoice, ready, failed(String) }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var modelID: String?
    private var operation: (id: UUID, modelID: String, includesSpeakers: Bool, task: Task<Void, Never>)?
    private var preparedSpeakers = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var progressObservers: Set<AnyCancellable> = []
    private let speech: MeetingSpeechActivityResources
    private let prepareSpeech: () async throws -> Void
    private let voiceStore: MeetingDiarizationModelStore
    private let speakerStore: @MainActor (String) -> MeetingDiarizationModelStore?
    private let speakerLabelsEnabled: @MainActor () -> Bool

    init(speech: MeetingSpeechActivityResources = .shared,
         prepareSpeech: (() async throws -> Void)? = nil,
         voiceStore: MeetingDiarizationModelStore = .shared,
         speakerStore: @escaping @MainActor (String) -> MeetingDiarizationModelStore? = {
             PichiMeetingProviderFactory.speakerModelStore(for: $0, speakerProcessingMode: .streaming)
         },
         speakerLabelsEnabled: @escaping @MainActor () -> Bool = { true }) {
        self.speech = speech; self.speakerStore = speakerStore; self.voiceStore = voiceStore
        self.speakerLabelsEnabled = speakerLabelsEnabled
        self.prepareSpeech = prepareSpeech ?? { try await speech.prepare() }
    }

    var isPreparing: Bool { operation != nil }
    var progress: Double? {
        switch phase {
        case .speechActivity: return speech.isPreparing ? speech.progress : nil
        case .speakers:
            if let modelID, case .downloading(let fraction) = speakerStore(modelID)?.state { return fraction }
            return nil
        case .speakerVoice:
            if case .downloading(let fraction) = voiceStore.state { return fraction }
            return nil
        default: return nil
        }
    }

    func prepare(modelID requested: String) async throws {
        try Task.checkCancellation()
        if let current = operation {
            try await join()
            try Task.checkCancellation()
            if current.modelID == requested, current.includesSpeakers || !speakerLabelsEnabled() { return }
            return try await prepare(modelID: requested)
        }
        let includesSpeakers = speakerLabelsEnabled()
        if modelID == requested, phase == .ready, preparedSpeakers || !includesSpeakers { return }
        // The existing stores validate and join installs, including enrollment/capture.
        // Cancelling a foreground waiter leaves the app-owned background job intact.
        modelID = requested
        progressObservers.removeAll()
        for publisher in [speech.objectWillChange, speakerStore(requested)?.objectWillChange, voiceStore.objectWillChange].compactMap({ $0 }) {
            publisher.sink { [weak self] in self?.objectWillChange.send() }.store(in: &progressObservers)
        }
        let id = UUID()
        let task = Task { @MainActor in
            let result: Result<Void, Error>
            do {
                self.phase = .speechActivity
                try await self.prepareSpeech()
                try Task.checkCancellation()
                guard let store = self.speakerStore(requested) else { throw MeetingProcessingError.modelUnavailable }
                // Without speaker labels no speaker model or voice encoder is checked or downloaded.
                if includesSpeakers {
                    self.phase = .speakers
                    _ = try await store.ensureInstalled()
                    try Task.checkCancellation()
                    if store.supportsOwnerVoiceVerification {
                        // The same canonical operation as enrollment owns the shared encoder
                        // destination. Profile-specific separation stores must not race it.
                        self.phase = .speakerVoice
                        do { try await self.voiceStore.prepare(dependencies: [.voiceMatching]) }
                        catch {
                            // Owner recognition is optional: streaming capture needs only the speaker graph,
                            // and enrollment and Settings install the encoder themselves.
                            try Task.checkCancellation()
                            DebugLogger.shared.warning("Optional owner voice model preparation failed; recording remains available.",
                                source: "MobileRequiredResources")
                        }
                        try Task.checkCancellation()
                    }
                }
                self.preparedSpeakers = includesSpeakers
                self.phase = .ready
                result = .success(())
            } catch {
                self.phase = .failed(error.localizedDescription)
                result = .failure(error)
            }
            guard self.operation?.id == id else { return }
            self.operation = nil
            let joined = Array(self.waiters.values)
            self.waiters.removeAll()
            for waiter in joined { waiter.resume(with: result) }
        }
        operation = (id, requested, includesSpeakers, task)
        try await join()
        try Task.checkCancellation()
    }

    private func join() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

}

/// The persisted request is separate from committed activation. A cancelled/failed
/// preparation cannot advertise active protection, and a restart resumes a requested enable.
@MainActor
final class MobilePrivacyActivation: ObservableObject {
    enum State: Equatable { case off, enabling, active, failed(String) }
    @Published private(set) var state: State = .off
    @Published private(set) var downloadProgress: Double?
    private let settings: SettingsStore
    private let prepare: (@escaping @Sendable (Double) -> Void) async throws -> Void
    private let canPrepare: () -> Bool
    private var operation: Task<Void, Never>?
    private var isTransitioningPrivateProfile = false
    private var preparationProfile: PrivateProfileSnapshot?
    private var generation = UUID()
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    var isRequested: Bool { settings.meetingPIIRedactionRequested }
    var isPreparing: Bool { state == .enabling }

    init(settings: SettingsStore, canPrepare: @escaping () -> Bool = { true },
         prepare: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Void) {
        self.settings = settings; self.prepare = prepare; self.canPrepare = canPrepare
        if settings.meetingPIIRedactionRequested { state = .enabling }
    }

    func restore(deferringPreparation: Bool = false) {
        if let scoped = settings.defaults as? PrivateProfileDefaults,
           !PrivateProfileStorage.isReadable(scoped.selectedProfile) { return }
        let requested = settings.meetingPIIRedactionRequested
        let profile = (settings.defaults as? PrivateProfileDefaults)?.selectedProfile
        // Activation belongs to the selected profile, even if the model is cached.
        // A previous profile's active phase is not proof of this profile's choice.
        if isTransitioningPrivateProfile || preparationProfile != profile {
            state = .off
        } else if requested, case .failed = state {
            // A recording may already have tried before the screen appeared. Leave retry
            // to the next explicit request instead of starting a second automatic load.
            return
        }
        isTransitioningPrivateProfile = false
        apply(requested, deferringPreparation: deferringPreparation)
    }

    func prepareForPrivateProfileTransition() async {
        isTransitioningPrivateProfile = true
        generation = UUID()
        let retiredGeneration = generation
        let previous = operation
        previous?.cancel()
        downloadProgress = nil
        state = .off
        finishWaiters(.failure(CancellationError()))
        // Preserve the old profile's saved choice and join its preparation before
        // selection changes. Late progress/completion cannot commit into a new scope.
        await previous?.value
        if generation == retiredGeneration { operation = nil; preparationProfile = nil }
    }

    func setEnabled(_ enabled: Bool) {
        apply(enabled, deferringPreparation: false)
    }

    private func apply(_ enabled: Bool, deferringPreparation: Bool) {
        guard !isTransitioningPrivateProfile else { return }
        let profile = (settings.defaults as? PrivateProfileDefaults)?.selectedProfile
        if enabled, preparationProfile == profile, isRequested,
           settings.meetingPIIRedactionEnabled, state == .active { return }
        if enabled, preparationProfile == profile, isRequested, state == .enabling, operation != nil { return }
        finishWaiters(.failure(CancellationError()))
        settings.meetingPIIRedactionRequested = enabled
        settings.meetingPIIRedactionEnabled = false
        let previous = operation
        previous?.cancel()
        generation = UUID()
        let selected = generation
        preparationProfile = profile
        downloadProgress = nil
        state = enabled ? .enabling : .off
        // The profile transition has joined the old operation. Leave the slot free so
        // an early recording can start preparation and the first screen can join it.
        if deferringPreparation, previous == nil { return }
        let prepare = self.prepare
        operation = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled, self.generation == selected else { return }
            guard enabled else { self.operation = nil; return }
            guard self.canPrepare() else {
                self.state = .failed(MeetingModelResidencyError.busy.localizedDescription)
                self.operation = nil
                self.finishWaiters(.failure(MeetingProcessingError.modelUnavailable))
                return
            }
            do {
                try await prepare { value in
                    Task { @MainActor in
                        guard self.generation == selected, self.state == .enabling else { return }
                        self.downloadProgress = max(0, min(1, value))
                    }
                }
                try Task.checkCancellation()
                guard self.generation == selected, self.settings.meetingPIIRedactionRequested else { return }
                self.settings.meetingPIIRedactionEnabled = true
                self.state = .active
            } catch {
                guard self.generation == selected else { return }
                self.state = error is CancellationError ? .off : .failed(error.localizedDescription)
            }
            if self.generation == selected {
                self.operation = nil; self.downloadProgress = nil
                self.finishWaiters(self.state == .active ? .success(()) : .failure(MeetingProcessingError.modelUnavailable))
            }
        }
    }

    func waitUntilReadyIfRequested() async throws {
        try Task.checkCancellation()
        guard !isTransitioningPrivateProfile else { throw CancellationError() }
        guard isRequested else { return }
        if operation == nil, state != .active { setEnabled(true) }
        if state == .active { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters[id] = continuation }
            }
        } onCancel: {
            Task { @MainActor in self.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
        try Task.checkCancellation()
        guard state == .active else { throw MeetingProcessingError.modelUnavailable }
    }

    private func finishWaiters(_ result: Result<Void, Error>) {
        let joined = Array(waiters.values)
        waiters.removeAll()
        for waiter in joined { waiter.resume(with: result) }
    }

    /// Protected delivery refuses to record while data cleanup is off. Cleanup is prepared first
    /// and `dependent` runs only once it is ready. A failed preparation restores the earlier choice,
    /// so asking for delivery cannot leave recording behind a cleanup model that does not load.
    func enable(requiredBy dependent: () async throws -> Void) async throws {
        let wasRequested = isRequested
        setEnabled(true)
        do {
            try await waitUntilReadyIfRequested()
            guard state == .active else { throw MeetingProcessingError.modelUnavailable }
        } catch {
            // Cancellation is either the user turning cleanup off or a profile change; neither is ours to undo.
            if !wasRequested, !(error is CancellationError) { setEnabled(false) }
            throw error
        }
        try await dependent()
    }
}

extension CohereV2SpeechModelCatalog {
    /// The phone ships no Cohere v2 engine, so its Fast mode is never offered there.
    static let fastModeIsSupported = false
}
