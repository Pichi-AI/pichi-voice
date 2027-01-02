import Combine
import Foundation

/// Keeps summary admission separate from ordinary processing, including cloud calls that
/// do not own a local-model residency token. Tokens survive cancellation until work drains.
@MainActor
final class MeetingSummaryActivityCoordinator: ObservableObject {
    static let shared = MeetingSummaryActivityCoordinator()
    private var processing: Set<UUID> = []
    private var optionalProcessing: [UUID: @MainActor () async -> Void] = [:]
    @Published private(set) var isProcessing = false
    private var summary: UUID?
    private var remoteSummary: UUID?
    @Published private(set) var selectionLock: UUID?
    private let isMeetingActive: @MainActor () -> Bool

    var isSummarizing: Bool {
        self.summary != nil
    }

    init(isMeetingActive: @escaping @MainActor () -> Bool = { AppServices.shared.asr.activeExclusiveActivity == .meeting }) {
        self.isMeetingActive = isMeetingActive
    }

    /// Acquired synchronously by the button action, before generation's task starts.
    func lockSelection() -> UUID? {
        guard self.selectionLock == nil else { return nil }
        let token = UUID()
        self.selectionLock = token
        return token
    }

    func unlockSelection(_ token: UUID) {
        guard self.selectionLock == token else { return }
        self.selectionLock = nil
    }

    func beginProcessing() -> UUID? {
        guard self.summary == nil else { return nil }
        let token = UUID()
        self.processing.insert(token)
        self.isProcessing = true
        return token
    }

    func endProcessing(_ token: UUID) {
        self.optionalProcessing.removeValue(forKey: token)
        self.processing.remove(token)
        self.isProcessing = !self.processing.isEmpty
    }

    /// Optional preparation must yield to an explicit summary. Its owner supplies
    /// a joined cancellation, so admission never opens while work still drains.
    func beginOptionalProcessing(cancelAndJoin: @escaping @MainActor () async -> Void) -> UUID? {
        guard let token = self.beginProcessing() else { return nil }
        self.optionalProcessing[token] = cancelAndJoin
        return token
    }

    static func presentBusyError() {
        let asr = AppServices.shared.asr
        asr.errorTitle = "Summary in Progress"
        asr.errorMessage = "Wait for the meeting summary to finish, then try again."
        asr.showError = true
    }

    /// Cloud summaries hold neither the audio lease nor the processing gate that on-device
    /// summaries need, so dictation, Command Mode, and Rewrite keep working while a provider responds.
    func withRemoteSummary<T>(work: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard self.remoteSummary == nil, self.summary == nil else { throw MeetingModelResidencyError.busy }
        let token = UUID()
        self.remoteSummary = token
        defer {
            if self.remoteSummary == token {
                self.remoteSummary = nil
            }
        }
        return try await work()
    }

    /// On-device summaries only contend with the local LLM, so they take no audio lease and
    /// leave speech recognition loaded: dictation keeps working while a summary runs.
    func withSummary<T>(work: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard self.summary == nil, self.remoteSummary == nil else { throw MeetingModelResidencyError.busy }
        // Meeting processing needs exclusive model residency; the arbiter refuses new meetings while this runs.
        guard !self.isMeetingActive() else { throw ASRActivityError.activityInProgress(.meeting) }
        // Pichi: summaries no longer take the audio lease, which checked private-profile admission; keep its check and error.
        guard PrivateProfileStorage.acceptsNewWork else { throw ASRActivityError.settingsRestoreUnavailable }
        let token = UUID()
        self.summary = token
        defer { if self.summary == token { self.summary = nil } }
        // Close admission before awaiting cancellation. Ordinary processing is
        // never preempted, and a second summary cannot enter during this drain.
        let optional = self.optionalProcessing
        for (activity, cancelAndJoin) in optional {
            await cancelAndJoin()
            self.endProcessing(activity)
        }
        try Task.checkCancellation()
        guard self.processing.isEmpty else { throw MeetingModelResidencyError.busy }
        return try await work()
    }

    /// Unloads only the local LLM for the duration of `work`, then restores it.
    static func withSummaryModelResidency<T>(work: () async throws -> T) async throws -> T {
        try await MeetingModelResidencyCoordinator.shared.withExclusive(
            attemptID: UUID(),
            participants: [PrivateAIIntegrationService.meetingResidencyParticipant()],
            exemptOwners: ["speech", "dictionary-vad"],
            work: work
        )
    }
}

@MainActor
final class MeetingSummaryController: ObservableObject, PrivateProfileTransitionParticipant {
    private let privateProfile = PrivateProfileStorage.current
    private var profileRefreshOperation: Task<Void, Never>?
    private var profileRefreshID: UUID?

    @Published private(set) var installed = false
    @Published private(set) var checking = true
    @Published private(set) var downloading = false
    @Published private(set) var deleting = false
    @Published private(set) var progress: PrivateAIModelDownloadProgress?
    @Published private(set) var output = ""
    @Published private(set) var outputProvenance = ""
    @Published private(set) var outputNotice = ""
    /// The transcript or speaker names changed after the shown summary was written.
    @Published private(set) var outputIsOutdated = false
    @Published private(set) var error: String?
    private var operation: Task<Void, Never>?
    private var generation = UUID()
    private let store: any MeetingSessionStoring
    /// The job holding encrypted meetings' summaries; nil uses the app-wide one.
    private let summaryGeneration: MeetingSummaryGeneration?

    init(store: any MeetingSessionStoring = MeetingSessionStore.shared, summaryGeneration: MeetingSummaryGeneration? = nil) {
        self.store = store
        self.summaryGeneration = summaryGeneration
        PrivateProfileService.shared.register(self)
    }

    var busy: Bool {
        self.downloading || self.deleting
    }

    var model: PrivateAIRegisteredModel? {
        PrivateAIModelRegistry.modelIDs(for: .meetingSummary).first.flatMap { PrivateAIModelRegistry.model(id: $0) }
    }

    typealias SavedSummary = MeetingSavedSummary

    func refresh(session: MeetingSession?, kind: MeetingSummaryKind) async {
        guard PrivateProfileStorage.isReadable(privateProfile) else { return }
        let prior = profileRefreshOperation
        prior?.cancel(); await prior?.value
        let id = UUID()
        let task = Task { await self.refreshBound(session: session, kind: kind) }
        profileRefreshOperation = task
        profileRefreshID = id
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if profileRefreshID == id { profileRefreshOperation = nil; profileRefreshID = nil }
    }

    private func refreshBound(session: MeetingSession?, kind: MeetingSummaryKind) async {
        guard PrivateProfileStorage.isReadable(privateProfile), !Task.isCancelled else { return }
        guard !self.busy else { return }
        let generation = UUID()
        self.generation = generation
        self.show(nil)
        self.error = nil
        self.checking = true
        let model = self.model
        let store = self.store
        // An encrypted meeting writes no summary file; the app-wide job keeps its latest summary in memory.
        let memoryOnly = session?.requiresEncryptedPersistence == true
            ? (self.summaryGeneration ?? AppServices.shared.meetingSummaryGeneration).memoryOnlySummary(sessionID: session?.id, kind: kind)
            : nil
        let snapshot = await Task.detached(priority: .utility) { () -> (installed: Bool, saved: SavedSummary?, isOutdated: Bool) in
            let installed = model.map { PrivateAIIntegrationService.isModelInstalled($0) } ?? false
            if let session, let memoryOnly { return (installed, memoryOnly, memoryOnly.isOutdated(for: session)) }
            guard let session, session.requiresEncryptedPersistence != true,
                  let directory = try? await store.existingSessionDirectory(for: session.id),
                  let data = try? Data(contentsOf: directory.appendingPathComponent("manual-summary-\(kind.rawValue).json")),
                  let saved = try? JSONDecoder().decode(SavedSummary.self, from: data),
                  saved.isShown
            else { return (installed, nil, false) }
            return (installed, saved, saved.isOutdated(for: session))
        }.value
        guard self.generation == generation, !Task.isCancelled else { return }
        self.installed = snapshot.installed
        self.show(snapshot.saved, isOutdated: snapshot.isOutdated)
        self.checking = false
    }

    private func show(_ saved: SavedSummary?, isOutdated: Bool = false) {
        self.output = saved?.text ?? ""
        self.outputProvenance = saved?.provenance ?? ""
        self.outputNotice = saved?.notice ?? ""
        self.outputIsOutdated = isOutdated
    }

    func download() {
        guard PrivateProfileStorage.isReadable(privateProfile), PrivateProfileStorage.acceptsNewWork else { return }
        guard !self.busy, let model else { return }
        self.downloading = true
        self.error = nil
        self.progress = .init(initialExpectedBytes: model.artifact.byteCount)
        self.operation = Task { [weak self] in
            guard let self else { return }
            defer { self.downloading = false; self.operation = nil }
            do {
                _ = try await PrivateAIIntegrationService.prepareModel(model) { [weak self] progress in
                    await self?.receiveProgress(progress)
                }
                try Task.checkCancellation()
                self.installed = true
            } catch is CancellationError {
                self.error = nil
            } catch {
                self.error = Task.isCancelled ? nil : error.localizedDescription
            }
        }
    }

    func deleteModel() {
        guard PrivateProfileStorage.isReadable(privateProfile), PrivateProfileStorage.acceptsNewWork else { return }
        guard !self.busy, !self.checking, self.installed, let model else { return }
        self.generation = UUID()
        self.deleting = true
        self.error = nil
        self.operation = Task { [weak self] in
            guard let self else { return }
            defer { self.deleting = false; self.operation = nil }
            do {
                try await MeetingSummaryActivityCoordinator.shared.withSummary {
                    try await MeetingSummaryActivityCoordinator.withSummaryModelResidency {
                        try Task.checkCancellation()
                        try await Task.detached(priority: .utility) {
                            try PrivateAIIntegrationService.removeInstalledModel(model)
                        }.value
                    }
                }
            } catch {
                self.error = Task.isCancelled ? nil : error.localizedDescription
            }
            // Reconcile partial removal too; saved summaries and selections stay untouched.
            self.installed = await Task.detached(priority: .utility) {
                PrivateAIIntegrationService.isModelInstalled(model)
            }.value
        }
    }

    private func receiveProgress(_ progress: PrivateAIModelDownloadProgress) {
        self.progress = progress
    }

    func cancelModelOperation() {
        self.operation?.cancel()
    }

    func prepareForPrivateProfileTransition() async throws {
        generation = UUID()
        profileRefreshID = nil
        let refresh = profileRefreshOperation; refresh?.cancel()
        let task = operation; task?.cancel()
        await refresh?.value
        await task?.value
        profileRefreshOperation = nil
        operation = nil; show(nil); error = nil; checking = false
    }
}

/// One app-wide summary job. Views can disappear while the model runs and reattach to its state.
@MainActor
final class MeetingSummaryGeneration: ObservableObject, PrivateProfileTransitionParticipant {
    struct Request {
        let sessionID: MeetingSessionID
        let kind: MeetingSummaryKind
        let promptHash: String?
    }

    @Published private(set) var request: Request?
    @Published private(set) var isRunning = false
    @Published private(set) var savedRevision = 0
    @Published private(set) var error: String?
    /// The latest summary of an encrypted meeting, which never writes a summary file.
    private var memoryOnly: (sessionID: MeetingSessionID, kind: MeetingSummaryKind, summary: MeetingSummaryController.SavedSummary)?
    private var operation: Task<Void, Never>?
    private let store: any MeetingSessionStoring
    private let remoteService: MeetingSummaryRemoteService
    private let activity: MeetingSummaryActivityCoordinator
    private let logger: @MainActor (String) -> Void
    private let errorReporter: @MainActor (Error) -> Void
    private let hooks: [any MeetingLifecycleHook]

    init(
        store: any MeetingSessionStoring = MeetingSessionStore.shared,
        remoteService: MeetingSummaryRemoteService = .shared,
        activity: MeetingSummaryActivityCoordinator = .shared,
        logger: @escaping @MainActor (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingSummaryController") },
        errorReporter: @escaping @MainActor (Error) -> Void = { AnalyticsService.shared.recordError($0, area: .summary) },
        hooks: [any MeetingLifecycleHook] = []
    ) {
        self.store = store
        self.remoteService = remoteService
        self.activity = activity
        self.logger = logger
        self.errorReporter = errorReporter
        self.hooks = hooks
        PrivateProfileService.shared.register(self)
    }

    func summarize(session: MeetingSession, kind: MeetingSummaryKind, route: MeetingSummaryRoute, customPrompt: String) {
        let failureLog = MeetingSummaryFailureLog(kind: .manual, route: .remote, provider: route.providerID,
                                                  model: route.modelID, session: session.id)
        self.start(session: session, kind: kind, customPrompt: customPrompt, failureLog: failureLog) { instructions, promptHash in
            try await self.activity.withRemoteSummary {
                let (transcript, contentHash) = try await Self.input(for: session)
                try Task.checkCancellation()
                let text = try await self.remoteService.generate(
                    transcript: transcript, kind: kind, route: route, customInstructions: instructions,
                    languageCode: session.languageCode
                )
                try await self.save(
                    .init(
                        transcriptHash: contentHash,
                        modelID: route.modelID,
                        text: text,
                        providerID: route.providerID,
                        providerName: route.providerName,
                        configurationHash: route.configurationHash,
                        promptVersion: MeetingSummaryInput.currentPromptVersion,
                        generatedAt: Date(),
                        promptHash: promptHash,
                        transcriptHashVersion: MeetingSummaryController.SavedSummary.currentTranscriptHashVersion
                    ),
                    session: session,
                    kind: kind
                )
            }
        }
    }

    func summarizeOnDevice(
        session: MeetingSession,
        kind: MeetingSummaryKind,
        model: PrivateAIRegisteredModel,
        customPrompt: String,
        thinking: Bool
    ) {
        let failureLog = MeetingSummaryFailureLog(kind: .manual, route: .onDevice, provider: MeetingSummaryOnDevice.providerID,
                                                  model: model.id, session: session.id)
        self.start(session: session, kind: kind, customPrompt: customPrompt, failureLog: failureLog) { instructions, promptHash in
            try await self.activity.withSummary {
                let (transcript, contentHash) = try await Self.input(
                    for: session, maximumBytes: MeetingSummaryOnDevice.maximumTranscriptBytes
                )
                guard kind != .custom || !instructions.isEmpty else {
                    throw LLMError.invalidRequest(AppLocalization.text("Write a custom prompt before generating."))
                }
                try Task.checkCancellation()
                let text = try await MeetingSummaryActivityCoordinator.withSummaryModelResidency {
                    try MeetingModelResidencyCoordinator.shared.markSummary()
                    return try await PrivateAIIntegrationService.summarizeMeeting(
                        transcript, style: kind.rawValue, instructions: instructions, thinking: thinking
                    )
                }
                try Task.checkCancellation()
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw MeetingPostProcessingError.invalidOutput }
                try await self.save(
                    .init(
                        transcriptHash: contentHash,
                        modelID: model.id,
                        text: text,
                        providerID: MeetingSummaryOnDevice.providerID,
                        providerName: MeetingSummaryOnDevice.providerName,
                        configurationHash: MeetingSummaryInput.fingerprint("\(MeetingSummaryOnDevice.providerID)|\(model.id)|\(thinking)"),
                        promptVersion: MeetingSummaryInput.currentPromptVersion,
                        generatedAt: Date(),
                        promptHash: promptHash,
                        modelName: model.displayName,
                        transcriptHashVersion: MeetingSummaryController.SavedSummary.currentTranscriptHashVersion
                    ),
                    session: session,
                    kind: kind
                )
            }
        }
    }

    func cancel() {
        self.operation?.cancel()
    }

    /// The summary this app run wrote for an encrypted meeting, if it is still the latest one.
    func memoryOnlySummary(sessionID: MeetingSessionID?, kind: MeetingSummaryKind) -> MeetingSummaryController.SavedSummary? {
        guard let memoryOnly, memoryOnly.sessionID == sessionID, memoryOnly.kind == kind else { return nil }
        return memoryOnly.summary
    }

    private func start(
        session: MeetingSession,
        kind: MeetingSummaryKind,
        customPrompt: String,
        failureLog: MeetingSummaryFailureLog,
        work: @escaping (String, String?) async throws -> Void
    ) {
        guard PrivateProfileStorage.acceptsNewWork else { return }
        guard !self.isRunning, let selectionLock = self.activity.lockSelection() else { return }
        let instructions = kind == .custom ? customPrompt.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let promptHash = kind == .custom ? MeetingSummaryInput.fingerprint(instructions) : nil
        self.request = Request(sessionID: session.id, kind: kind, promptHash: promptHash)
        self.memoryOnly = nil
        self.error = nil
        self.isRunning = true
        self.operation = Task {
            defer {
                self.operation = nil
                self.isRunning = false
                self.activity.unlockSelection(selectionLock)
            }
            do {
                try await work(instructions, promptHash)
                self.savedRevision += 1
                guard session.savesAudio, session.requiresEncryptedPersistence != true else { return }
                for hook in self.hooks {
                    hook.meetingSummarized(session.id, kind: kind)
                }
            } catch is CancellationError {
                self.error = nil
            } catch {
                self.error = Task.isCancelled ? nil : error.localizedDescription
                if !Task.isCancelled {
                    self.logger(failureLog.line(error: error))
                    self.errorReporter(error)
                }
            }
        }
    }

    private static func input(for session: MeetingSession, maximumBytes: Int? = nil) async throws -> (String, String) {
        try await Task.detached(priority: .utility) {
            let transcript = MeetingSummaryInput.transcript(for: session)
            if let maximumBytes, transcript.utf8.count > maximumBytes {
                throw MeetingPostProcessingError.inputTooLarge
            }
            guard session.transcriptSegments.contains(where: { !$0.isEcho && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw MeetingPostProcessingError.invalidOutput
            }
            return (transcript, MeetingSummaryInput.contentFingerprint(for: session))
        }.value
    }

    private func save(_ summary: MeetingSummaryController.SavedSummary, session: MeetingSession, kind: MeetingSummaryKind) async throws {
        try Task.checkCancellation()
        guard session.requiresEncryptedPersistence != true else {
            self.memoryOnly = (session.id, kind, summary)
            return
        }
        guard let directory = try await self.store.existingSessionDirectory(for: session.id) else {
            throw MeetingPostProcessingError.checkpointFailed
        }
        try Task.checkCancellation()
        try await Task.detached(priority: .utility) {
            try JSONEncoder().encode(summary).write(
                to: directory.appendingPathComponent("manual-summary-\(kind.rawValue).json"), options: .atomic
            )
        }.value
    }

    func prepareForPrivateProfileTransition() async throws {
        let task = self.operation; task?.cancel()
        await task?.value
        self.operation = nil
        self.request = nil
        self.memoryOnly = nil
        self.error = nil
    }
}

nonisolated struct MeetingSummaryFailureLog: Sendable {
    enum Kind: String { case pichi, manual }
    enum Route: String { case local, remote, onDevice = "on_device" }

    let kind: Kind
    let route: Route
    let model: AnalyticsModelDescriptor
    let session: MeetingSessionID

    init(kind: Kind, route: Route, provider: String, model: String, session: MeetingSessionID) {
        self.kind = kind
        self.route = route
        self.model = AnalyticsModelDescriptor(provider: provider, model: model)
        self.session = session
    }

    func line(error: any Error) -> String {
        var fields = "errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))"
        var cause = (error as? PichiMeetingSummaryCleanupError)?.underlying
        switch (cause ?? error) as? LLMError {
        case let .httpError(status, _)?: fields += " httpStatus=\(status)"
        case let .networkError(network)?: cause = network
        default: break
        }
        if let cause { fields += " underlyingCode=\(MeetingSessionFailure.diagnosticCode(for: cause))" }
        return self.line(fields: fields)
    }

    func line(code: String) -> String { self.line(fields: "errorCode=\(code)") }

    private func line(fields: String) -> String {
        "Meeting summary outcome=failed kind=\(self.kind.rawValue) route=\(self.route.rawValue) "
            + "provider=\(self.model.provider) model=\(self.model.model) session=\(self.session) \(fields)"
    }
}

extension MeetingSavedSummary {
    var provenance: String {
        "\(self.providerName ?? "Fluid Intelligence") · \(self.modelName ?? self.modelID)"
    }

    nonisolated var notice: String {
        self.providerID == MeetingSummaryOnDevice.providerID
            ? "Generated by AI on your Mac. May contain mistakes."
            : "Generated by AI. May contain mistakes."
    }
}
