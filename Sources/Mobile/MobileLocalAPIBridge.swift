import Combine
import Foundation

/// The recording owner as the Local API drives it. Production adapts `MeetingSessionCoordinator`.
@MainActor
protocol MobileLocalAPIRecording: AnyObject {
    var state: MeetingCoordinatorState { get }
    var liveTranscript: MeetingLiveTranscriptSnapshot { get }
    var statePublisher: AnyPublisher<MeetingCoordinatorState, Never> { get }
    var transcriptPublisher: AnyPublisher<MeetingLiveTranscriptSnapshot, Never> { get }
    var activeSessionID: UUID? { get }
    var activeSessionStartedAt: Date? { get }
    /// The reference its start link gave the active recording; nil when the user started it.
    var activeSessionExternalID: String? { get }
    var elapsedTime: TimeInterval { get }
    /// Whether a start works now: nothing runs, or what is left of the last recording can wait.
    var canStartNewRecording: Bool { get }
    /// The recording whose microphone has stopped and whose sound is saved, while its stop goes on.
    var audioSavedPublisher: AnyPublisher<UUID, Never> { get }
    /// Starts an in-room recording the way the Record button does; returns once capture runs.
    func start(_ details: MobileLocalAPI.RecordingDetails) async throws -> UUID
    /// The same start, telling `capturing` as soon as the microphone records, before it returns.
    func start(_ details: MobileLocalAPI.RecordingDetails,
               capturing: @escaping @MainActor @Sendable (UUID) -> Void) async throws -> UUID
    /// Writes words of the live text as the person's dictionaries do; nil when it stays as heard.
    func liveCorrection() -> Task<MobileWordDictionary.LiveCorrection, Never>?
    /// Stops capture and joins final processing. The period is set when it passed without a sign
    /// from the app that started the recording; it is stored as the reason of the end.
    func stop(expiredKeepAliveSeconds: Int?) async throws
    /// The recording as Pichi keeps it now; nil when it was deleted or cannot be read.
    func savedText(of id: UUID) async -> MobileLocalAPISavedText?
    /// Transcribes the saved sound of a recording that was cut off before its text was finished.
    func finishText(of id: UUID) async throws
    /// Joins what Pichi still does by itself with a recording whose capture broke off, or whose text has made
    /// room for a newer recording.
    func joinInterrupted(_ id: UUID) async
}

struct MobileLocalAPISavedText {
    let startedAt: Date
    let duration: TimeInterval
    let externalID: String?
    let text: MeetingLiveTranscriptSnapshot
    /// Pichi has finished this text. Otherwise it holds the words recognized so far.
    let isFinal: Bool
    /// Nobody stopped the recording: the microphone was lost, or Pichi was closed while it recorded.
    var brokeOff = false
}

extension MobileLocalAPIRecording {
    func start(_ details: MobileLocalAPI.RecordingDetails,
               capturing: @escaping @MainActor @Sendable (UUID) -> Void) async throws -> UUID {
        try await start(details)
    }
}

enum MobileLocalAPIStartError: Error, Equatable {
    case unavailable
}

/// The same preparation, admission and coordinator operations as the Record button.
@MainActor
final class MobileLocalAPICoordinatorRecording: MobileLocalAPIRecording {
    private let coordinator: MeetingSessionCoordinator
    private let required: MobileRequiredResources
    private let privacyActivation: MobilePrivacyActivation
    private let settings: SettingsStore
    private let publications: MobilePrivatePublicationTasks
    private let store: any MeetingSessionStoring
    private let wordDictionary: @MainActor () -> MobileWordDictionary
    private let modelsInstalled: @MainActor () -> Bool

    init(coordinator: MeetingSessionCoordinator, required: MobileRequiredResources,
         privacyActivation: MobilePrivacyActivation, settings: SettingsStore,
         publications: MobilePrivatePublicationTasks, store: any MeetingSessionStoring,
         wordDictionary: @escaping @MainActor () -> MobileWordDictionary,
         modelsInstalled: (@MainActor () -> Bool)? = nil) {
        self.coordinator = coordinator
        self.required = required
        self.privacyActivation = privacyActivation
        self.settings = settings
        self.publications = publications
        self.store = store
        self.wordDictionary = wordDictionary
        self.modelsInstalled = modelsInstalled ?? {
            PichiMeetingProviderFactory.registeredModelsExistOnDisk(
                for: PichiMeetingProviderFactory.meetingModelID(for: settings)) == true
        }
    }

    var state: MeetingCoordinatorState { coordinator.state }
    var liveTranscript: MeetingLiveTranscriptSnapshot { coordinator.liveTranscript }
    var statePublisher: AnyPublisher<MeetingCoordinatorState, Never> { coordinator.$state.eraseToAnyPublisher() }
    var transcriptPublisher: AnyPublisher<MeetingLiveTranscriptSnapshot, Never> {
        coordinator.$liveTranscript.eraseToAnyPublisher()
    }
    var activeSessionID: UUID? { coordinator.activeSession?.id }
    var activeSessionStartedAt: Date? { coordinator.activeSession?.startedAt }
    var activeSessionExternalID: String? { coordinator.activeSession?.externalID }
    var elapsedTime: TimeInterval { coordinator.elapsedTime }
    var canStartNewRecording: Bool { coordinator.canStartNewRecording }
    var audioSavedPublisher: AnyPublisher<UUID, Never> {
        NotificationCenter.default.publisher(for: .pichiMeetingAudioSaved)
            .compactMap { $0.object as? UUID }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    func start(_ details: MobileLocalAPI.RecordingDetails) async throws -> UUID {
        try await start(details) { _ in }
    }

    func start(_ details: MobileLocalAPI.RecordingDetails,
               capturing: @escaping @MainActor @Sendable (UUID) -> Void) async throws -> UUID {
        guard let admission = publications.admit() else { throw MobileLocalAPIStartError.unavailable }
        // The previous completed recording stays in the list, as with the Record button.
        if case .completed = coordinator.state, coordinator.isQuiescent { try coordinator.resetForNewMeeting() }
        try await MeetingSessionCoordinator.$captureStarted.withValue(capturing) {
            try await MobileMeetingRecordingActions.start(coordinator: coordinator, required: required,
                privacyActivation: privacyActivation, settings: settings, details: details,
                waitsForModels: !modelsInstalled(),
                mayAskForLocationAccess: false,
                canStart: { [publications] in publications.canPublish(admission) })
        }
        guard let id = coordinator.activeSession?.id, coordinator.isRecording else {
            throw MobileLocalAPIStartError.unavailable
        }
        return id
    }

    func liveCorrection() -> Task<MobileWordDictionary.LiveCorrection, Never>? {
        // Private data has already left this text. A dictionary could write a name back that was
        // only hidden by a misspelling, so such a recording is corrected after it, before the cleanup.
        guard let session = coordinator.activeSession, session.piiRedactionEnabled != true else { return nil }
        return wordDictionary().liveCorrection(languageCode: session.languageCode)
    }

    func stop(expiredKeepAliveSeconds: Int?) async throws {
        _ = try await coordinator.stopAndTranscribe(expiredKeepAliveSeconds: expiredKeepAliveSeconds)
    }

    func savedText(of id: UUID) async -> MobileLocalAPISavedText? {
        // After a launch the recordings that were cut off are known as such only once this has run.
        await coordinator.ensureRestored()
        guard let session = await recording(id), !session.isLocalContentConcealed,
              let text = try? await MeetingSessionCoordinator.protectedLiveHistory(session: session, revision: 1, preview: nil)
        else { return nil }
        let brokeOff = session.events.contains { $0.kind == .captureStoppedUnexpectedly }
        return .init(startedAt: session.startedAt, duration: session.duration, externalID: session.externalID,
                     text: text, isFinal: session.state == .completed, brokeOff: brokeOff)
    }

    func finishText(of id: UUID) async throws {
        // Its text has made room for a newer recording: Pichi goes on with it by itself.
        await coordinator.joinWaitingProcessing(id)
        // A finished recording is never transcribed again.
        guard let session = await recording(id), session.offersTranscriptionRetry else { return }
        // Pichi finishes another one now: this one takes its turn after it.
        if coordinator.queueProcessing(sessionID: id) { return await coordinator.joinWaitingProcessing(id) }
        _ = try await MeetingSessionCoordinator.$keepsDisplacedOffer.withValue(true) {
            try await coordinator.retryProcessing(sessionID: id)
        }
    }

    func joinInterrupted(_ id: UUID) async {
        await coordinator.joinInterruptedRecording(id)
        await coordinator.joinWaitingProcessing(id)
    }

    private func recording(_ id: UUID) async -> MeetingSession? {
        for session in [coordinator.activeSession, coordinator.latestCompletedSession] {
            if let session, session.id == id { return session }
        }
        return (try? await store.loadTranscript(id: id)) ?? nil
    }
}

/// What the bridge cannot own itself: the system UI, app switching and process state.
struct MobileLocalAPIEnvironment {
    /// Returns once a cold start has restored the private profile, or after a bounded wait.
    var waitUntilReady: @MainActor () async -> Void
    /// The readable, visible private profile; nil while private data is hidden or changing.
    var visibleProfileID: @MainActor () -> String?
    /// Why the Local API is closed now, as a reason code (restricted_mode, setup_required).
    var refusal: @MainActor () -> String?
    var confirm: @MainActor (MobileLocalAPIBridge.ConsentRequest) async -> Bool
    var open: @MainActor (URL) -> Void
    var microphoneDenied: @MainActor () -> Bool
    /// From the background iOS starts no recording and opens no other app.
    var isInFront: @MainActor () -> Bool
    /// Keeps the process running briefly in the background; call the result to release it. The closure passed
    /// runs when iOS gives no more time.
    var beginBackgroundActivity: @MainActor (String, @escaping @MainActor () -> Void) -> (@MainActor () -> Void)
    /// The one line of the app's log about each start and stop link.
    var logLink: @MainActor (String) -> Void = { DebugLogger.shared.info($0, source: "MobileLocalAPI") }
}

/// What Pichi does for the link it is answering.
enum MobileLinkPhase: Equatable {
    case starting, stopping
}

/// Milliseconds from the arrival of a start or stop link to each step of its answer, for one line
/// of the log. It holds no text, title, id or key.
struct MobileLocalAPILinkTiming {
    let command: String
    private let received = ContinuousClock.now
    private(set) var marks: [(step: String, milliseconds: Int)] = []

    init(command: String) { self.command = command }

    /// Only the first time a step is reached counts.
    mutating func mark(_ step: String) {
        guard !marks.contains(where: { $0.step == step }) else { return }
        let elapsed = received.duration(to: .now).components
        marks.append((step, Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)))
    }

    func line(outcome: String) -> String {
        (["Local API link command=\(command) outcome=\(outcome)"] + marks.map { "\($0.step)=\($0.milliseconds)" })
            .joined(separator: " ")
    }
}

/// Owns the Local API on iPhone and iPad: `pichivoice://` links, allowed apps' access, the
/// loopback server and the record of what each recording published while it ran.
@MainActor
final class MobileLocalAPIBridge: ObservableObject, MobileLocalAPIRouteHost, PrivateProfileTransitionParticipant {
    struct ConsentRequest: Equatable {
        let returnScheme: String
    }

    /// Connected apps of the visible profile.
    @Published private(set) var grants: [MobileLocalAPI.Grant] = []
    @Published private(set) var servingPort: UInt16? {
        didSet { keepAliveTimer.isReachable = servingPort != nil }
    }
    /// Set from the arrival of a start or stop link until the person is back in Pichi: meanwhile
    /// Pichi shows one line instead of its screens and reads no list of recordings.
    @Published private(set) var linkPhase: MobileLinkPhase?

    let sessions = MobileLocalAPISessionHub()
    private let recorder: any MobileLocalAPIRecording
    private let grantStore: any MobileLocalAPIGrantStoring
    private let environment: MobileLocalAPIEnvironment
    private let ports: [UInt16]
    private let heartbeat: Duration
    private let stopAnswerLimit: Duration
    private let startWaitLimit: Duration
    private let endedRecordingGrace: Duration
    private let linkScreenLimit: Duration
    private let linkScreenLinger: Duration
    private let keepAliveTimer: MobileLocalAPIKeepAlive
    private lazy var router = MobileLocalAPIRouter(host: self, heartbeat: heartbeat)
    private lazy var server = makeServer()
    private var allGrants: [MobileLocalAPI.Grant] = []
    private var lastState: MeetingCoordinatorState = .idle
    /// Clients know the port only from an answer, so a restarted server takes the same one if it can.
    private var lastPort: UInt16?
    /// The recording that began while the API was closed. Restricted mode can be switched off
    /// during it, but what was said before that must not become readable.
    private var closedRecordingID: UUID?
    /// The reference of the start link being served, until its recording appears.
    private var startingReference: (externalID: String, owner: MobileLocalAPI.Grant.ID)?
    private var linkQueue: Task<Void, Never>?
    /// The link being answered now; links run one at a time.
    private var timing: MobileLocalAPILinkTiming?
    private var unansweredLinks = 0
    /// The caller has been sent its answer: the screen goes once Pichi was left and opened again.
    private var linkAnswered = false
    private var leftAfterAnswer = false
    private var isSceneActive = true
    private var linkScreenTask: Task<Void, Never>?
    private var savedAudioID: UUID?
    private var isServerStarted = false
    private var serverGeneration = 0
    private var graceTask: Task<Void, Never>?
    /// Recordings whose end a task of this bridge brings to clients, whatever the recorder does meanwhile.
    private var ending: Set<UUID> = []
    /// Held from the end of capture until clients have the end of the text.
    private var releaseEnding: (@MainActor () -> Void)?
    /// iOS is about to suspend Pichi, or has done it. Nothing opens the server again until Pichi is opened or records.
    private var isOutOfTime = false
    private var stopTask: Task<Void, Never>?
    private var stopTaskSessionID: UUID?
    private var observers = Set<AnyCancellable>()

    init(recorder: any MobileLocalAPIRecording, grantStore: any MobileLocalAPIGrantStoring,
         environment: MobileLocalAPIEnvironment, ports: [UInt16] = MobileLocalAPI.ports,
         heartbeat: Duration = MobileLocalAPI.heartbeat, stopAnswerLimit: Duration = MobileLocalAPI.stopAnswerLimit,
         startWaitLimit: Duration = MobileLocalAPI.startWaitLimit,
         endedRecordingGrace: Duration = MobileLocalAPI.endedRecordingGrace,
         linkScreenLimit: Duration = MobileLocalAPI.startWaitLimit + .seconds(5), linkScreenLinger: Duration = .seconds(2),
         keepAliveTimer: MobileLocalAPIKeepAlive? = nil) {
        precondition(!ports.isEmpty)
        self.recorder = recorder
        self.grantStore = grantStore
        self.environment = environment
        self.ports = ports
        self.heartbeat = heartbeat
        self.stopAnswerLimit = stopAnswerLimit
        self.startWaitLimit = startWaitLimit
        self.endedRecordingGrace = endedRecordingGrace
        self.linkScreenLimit = linkScreenLimit
        self.linkScreenLinger = linkScreenLinger
        self.keepAliveTimer = keepAliveTimer ?? MobileLocalAPIKeepAlive()
        self.lastState = recorder.state
        self.keepAliveTimer.onSilence = { [weak self] in
            self?.requestStop(sessionID: $0.sessionID, expiredKeepAliveSeconds: $0.seconds)
        }
        // @Published delivers the new value before the property changes: use the value, never
        // re-read the coordinator's state in these handlers.
        recorder.statePublisher.dropFirst().sink { [weak self] in self?.recorderStateChanged($0) }
            .store(in: &observers)
        recorder.transcriptPublisher.dropFirst().sink { [weak self] in self?.transcriptChanged($0) }
            .store(in: &observers)
        recorder.audioSavedPublisher.sink { [weak self] in self?.audioSaved($0) }.store(in: &observers)
        reloadGrants()
    }

    /// Follows profile visibility; a profile change ends every stream and forgets recordings.
    /// `restored` turns true when the saved profile has opened after launch: a guest's profile opens
    /// without a change that the profile service would report.
    func observe(_ profiles: PrivateProfileService, restored: some Publisher<Bool, Never>) {
        profiles.register(self)
        restored.filter { $0 }.sink { [weak self] _ in
            Task { @MainActor in self?.profileVisibilityChanged(true) }
        }.store(in: &observers)
        profiles.$isPrivateDataVisible.dropFirst().sink { [weak self] visible in
            Task { @MainActor in self?.profileVisibilityChanged(visible) }
        }.store(in: &observers)
        profiles.$projectionRevision.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.profileVisibilityChanged(true) }
        }.store(in: &observers)
    }

    // MARK: Links

    /// Accepts `pichivoice://` links. Links run one at a time, in arrival order.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == MobileLocalAPI.scheme else { return false }
        isOutOfTime = false
        let previous = linkQueue
        // Both begin on arrival: the time counts from here, and on a cold start the screen is
        // set before Pichi's own screens appear.
        let timing = Self.command(of: url).map { MobileLocalAPILinkTiming(command: $0.command) }
        let phase = environment.refusal() == nil ? Self.command(of: url)?.phase : nil
        if let phase { showLinkScreen(phase) }
        linkQueue = Task { @MainActor in
            await previous?.value
            self.timing = timing
            await self.perform(url)
            self.timing = nil
            if phase != nil { self.linkFinished() }
        }
        return true
    }

    private static func command(of url: URL) -> (command: String, phase: MobileLinkPhase)? {
        switch MobileLocalAPI.parse(url) {
        case .success(.start): return ("start", .starting)
        case .success(.stop): return ("stop", .stopping)
        case .failure: return nil
        }
    }

    /// Completes once every link received so far has been answered.
    func waitForLinks() async { await linkQueue?.value }

    private func perform(_ url: URL) async {
        await environment.waitUntilReady()
        timing?.mark("readyMs")
        reloadGrants()
        switch MobileLocalAPI.parse(url) {
        case let .failure(failure):
            if let returnURL = failure.returnURL { reply(returnURL, ["status": "error", "reason": failure.reason]) }
        case let .success(.start(request)): await start(request)
        case let .success(.stop(request)): await stop(request)
        }
    }

    /// The last words of the previous recording are still written down, its processing cannot be put aside, or it is
    /// complete and the recorder takes no new one for another moment.
    private var isHeldByLastRecording: Bool {
        guard !recorder.canStartNewRecording else { return false }
        if case .completed = lastState { return true }
        return Self.isFinishing(lastState)
    }

    /// For a start right after a stop. The person sees Pichi meanwhile, and what it waits for, which is
    /// better than an error and a second try. False if the person did not stay until the end.
    private func waitForLastRecording() async -> Bool {
        guard isHeldByLastRecording else { return true }
        if linkPhase != nil { linkPhase = .stopping }
        let deadline = ContinuousClock.now.advanced(by: startWaitLimit)
        while isHeldByLastRecording, ContinuousClock.now < deadline {
            _ = await sessions.waitForChange(since: sessions.version,
                                             timeout: min(deadline - ContinuousClock.now, .milliseconds(250)))
        }
        if linkPhase != nil { linkPhase = .starting }
        return environment.isInFront()
    }

    private func start(_ request: MobileLocalAPI.Start) async {
        // Before the checks: access, the profile and Restricted mode can change while it waits.
        if environment.refusal() == nil {
            guard await waitForLastRecording() else { return fail(request.returnURL, "unavailable") }
        }
        if let reason = environment.refusal() { return fail(request.returnURL, reason) }
        guard let profileID = environment.visibleProfileID() else { return fail(request.returnURL, "unavailable") }
        let returnScheme = MobileLocalAPI.returnScheme(request.returnURL)
        let allowed = request.token.flatMap { grant(forToken: $0, returnScheme: returnScheme) }
        if Self.isCapturing(lastState) || Self.isStarting(lastState) {
            // Repeating the same start (same external_id) answers with the recording it started.
            guard let allowed, let id = Self.sessionID(lastState), let log = sessions.log(id), !log.state.isEnded,
                  let externalID = request.details.externalID, log.externalID(for: allowed.id) == externalID else {
                return fail(request.returnURL, "busy")
            }
            return await answerRecording(request, id: id, app: allowed.id, newToken: nil)
        }
        // No question for a start that Pichi cannot make.
        if isHeldByLastRecording { return fail(request.returnURL, "busy") }

        // The first start, or access removed since: the user decides, once.
        var newToken: String?
        let access: MobileLocalAPI.Grant
        if let allowed { access = allowed } else {
            // The question is asked over Pichi's own screen, as it always was.
            linkPhase = nil
            let isAllowed = await environment.confirm(.init(returnScheme: returnScheme))
            guard isAllowed else { return reply(request.returnURL, ["status": "denied"]) }
            if unansweredLinks > 0 {
                linkPhase = .starting
                releaseLinkScreen(after: linkScreenLimit)
            }
            guard environment.visibleProfileID() == profileID else { return fail(request.returnURL, "unavailable") }
            let token = MobileLocalAPI.makeToken()
            let created = MobileLocalAPI.Grant(returnScheme: returnScheme, profileID: profileID,
                                               tokenSHA256: MobileLocalAPI.tokenDigest(token), createdAt: Date())
            do { try grantStore.save(created) } catch {
                DebugLogger.shared.warning("Local API access could not be saved", source: "MobileLocalAPI")
                return fail(request.returnURL, "storage_failed")
            }
            reloadGrants()
            newToken = token
            access = created
        }

        if let externalID = request.details.externalID { startingReference = (externalID, access.id) }
        defer { startingReference = nil }
        // The answer leaves as soon as the microphone records; the start goes on to save the meeting.
        var answer: Task<Void, Never>?
        let token = newToken
        do {
            let id = try await recorder.start(request.details) { [weak self] id in
                guard answer == nil else { return }
                answer = Task { @MainActor in
                    await self?.answerRecording(request, id: id, app: access.id, newToken: token)
                }
            }
            if let answer { await answer.value }
            else { await answerRecording(request, id: id, app: access.id, newToken: newToken) }
        } catch {
            // Already answered: what went wrong reaches the app as the events of its recording.
            if let answer {
                await answer.value
                DebugLogger.shared.warning("Local API start failed after its answer: \(type(of: error))",
                                           source: "MobileLocalAPI")
                return
            }
            let reason: String
            if environment.microphoneDenied() { reason = "microphone_denied" }
            else if error is CancellationError || error as? MobileLocalAPIStartError == .unavailable { reason = "unavailable" }
            else if let coordinatorError = error as? MeetingCoordinatorError,
                    coordinatorError == .activityInProgress || coordinatorError == .recordingAlreadyActive { reason = "busy" }
            else { reason = "start_failed" }
            DebugLogger.shared.warning("Local API start failed: \(reason)", source: "MobileLocalAPI")
            // Access the user has just allowed outlives a failed start.
            reply(request.returnURL, ["status": "error", "reason": reason, "token": newToken])
        }
    }

    /// The token is sent only when it is new. Without a port, or after the user has disconnected the
    /// app while its recording was being prepared, the app could give no sign: then its
    /// `keepalive_s` changes nothing and the answer leaves it out.
    private func answerRecording(_ request: MobileLocalAPI.Start, id: UUID, app: MobileLocalAPI.Grant.ID,
                                 newToken: String?) async {
        let port = await ensureServerReady()
        if port != nil { timing?.mark("portMs") }
        var keepAliveSeconds: Int?
        if port != nil, isRunning(id), grants.contains(where: { $0.id == app }) {
            keepAliveSeconds = request.keepAliveSeconds ?? keepAliveTimer.seconds(of: id, for: app)
        }
        reply(request.returnURL, ["status": "recording", "session_id": id.uuidString, "port": port.map { String($0) },
                                  "keepalive_s": keepAliveSeconds.map { String($0) },
                                  "session_token": port == nil ? nil : sessionToken(id, for: app), "token": newToken])
        // Counted from here: the question to the user and loading the model take nothing from it.
        if let keepAliveSeconds { keepAliveTimer.begin(.init(sessionID: id, app: app, seconds: keepAliveSeconds)) }
        remember(id, for: app)
    }

    private func stop(_ request: MobileLocalAPI.Stop) async {
        if let reason = environment.refusal() { return fail(request.returnURL, reason) }
        guard environment.visibleProfileID() != nil else { return fail(request.returnURL, "unavailable") }
        guard let app = grant(forToken: request.token, returnScheme: MobileLocalAPI.returnScheme(request.returnURL)) else {
            return fail(request.returnURL, "unauthorized")
        }
        let isStopping = Self.isStopping(lastState)
        let current = isStopping ? Self.sessionID(lastState) : activeSessionID
        // Without an id also the recording whose last words Pichi still writes down.
        let unfinished = sessions.logs.last { !$0.state.isEnded && $0.isKnown(to: app.id) }?.id
        guard let target = request.sessionID ?? current ?? unfinished else { return fail(request.returnURL, "not_recording") }
        guard target == current else { return await answerAfterItsEnd(target, request: request, app: app) }
        // The user, or an earlier link, may already be stopping it: then only wait for the end. The link has brought
        // Pichi to the front, so iOS gives it time anew.
        if isStopping { holdUntilTextEnds(anew: true) } else { requestStop(sessionID: target) }
        // Answers once the text has ended, so the caller's own stream already saw `stopped`.
        let deadline = ContinuousClock.now.advanced(by: stopAnswerLimit)
        // A recording with a file also answers as soon as its microphone has stopped and its sound
        // is saved: what is left of the text is finished behind the caller.
        while !hasEnded(target), savedAudioID != target, ContinuousClock.now < deadline {
            _ = await sessions.waitForChange(since: sessions.version, timeout: deadline - ContinuousClock.now)
        }
        if !isRunning(target) {
            timing?.mark("microphoneMs")
            sessions.rememberEnded(target)
        }
        // The server was closed if Pichi slept meanwhile.
        let port = await ensureServerReady()
        answerStopped(target, request: request, app: app, port: port)
    }

    /// Nothing more comes of this recording: its text has ended, or no app may read it and capture is over.
    private func hasEnded(_ id: UUID) -> Bool { sessions.log(id)?.state.isEnded ?? !isRunning(id) }

    /// `stopping` while words can still come, otherwise `stopped`; the port and the key as long as there is a text
    /// for this app to read.
    private func answerStopped(_ id: UUID, request: MobileLocalAPI.Stop, app: MobileLocalAPI.Grant, port: UInt16?) {
        let key = port == nil ? nil : sessions.log(id)?.key(for: app.id)
        reply(request.returnURL, ["status": hasEnded(id) ? "stopped" : "stopping", "session_id": id.uuidString,
                                  "port": key == nil ? nil : port.map { String($0) }, "session_token": key])
    }

    /// A stop link for a recording that runs no more. It may only repeat an earlier one, or the app missed
    /// the end of the text: it was asleep, or Pichi was closed first. The app this recording belongs to
    /// reads it again, now as Pichi has saved it.
    private func answerAfterItsEnd(_ id: UUID, request: MobileLocalAPI.Stop, app: MobileLocalAPI.Grant) async {
        if let log = sessions.log(id), !log.state.isEnded, log.isKnown(to: app.id) {
            // As above: time anew, and the server again.
            holdUntilTextEnds(anew: true)
            let port = await ensureServerReady()
            return answerStopped(id, request: request, app: app, port: port)
        }
        guard app.recordings?.contains(id) == true else {
            guard sessions.hasEnded(id) else { return fail(request.returnURL, "not_recording") }
            return answerStopped(id, request: request, app: app, port: servingPort)
        }
        let saved = await recorder.savedText(of: id)
        // The access, the profile or Restricted mode can have changed while the recording was read.
        guard isOpenToApps, let now = grants.first(where: { $0.id == app.id }) else { return fail(request.returnURL, "unavailable") }
        // The app has confirmed the whole text meanwhile, so nothing opens it again.
        guard now.recordings?.contains(id) == true else { return answerStopped(id, request: request, app: app, port: nil) }
        guard let saved else {
            sessions.forget(id)
            return answerStopped(id, request: request, app: app, port: nil)
        }
        if sessions.log(id)?.isComplete != true {
            let log = sessions.reopen(id, startedAt: saved.startedAt)
            if let externalID = saved.externalID { log.setExternalID(externalID, owner: app.id) }
            log.beginFinishing(duration: saved.duration)
            log.takeSavedText(saved.text, duration: saved.duration, isFinal: saved.isFinal)
            if saved.isFinal { log.transition(to: saved.brokeOff ? .interrupted : .stopped) }
            // Pichi may be at it already; then the recorder's own state ends this log.
            else if Self.sessionID(lastState) != id || !Self.isFinishing(lastState) { finishText(of: log) }
            sessions.didChange()
        }
        let isWhole = sessions.log(id)?.state.isEnded == true
        if isWhole { holdAfterRecordingEnded() }
        holdUntilTextEnds()
        let port = await ensureServerReady()
        // The app has the whole time from the answer on, however long the server took.
        if isWhole, sessions.log(id) != nil { holdAfterRecordingEnded() }
        // The user can have disconnected the app meanwhile.
        _ = sessionToken(id, for: app.id)
        answerStopped(id, request: request, app: app, port: port)
    }

    /// A recording that was cut off is transcribed from its saved sound, as with Pichi's own button.
    private func finishText(of log: MobileLocalAPISessionLog) {
        ending.insert(log.id)
        Task { @MainActor in
            do { try await self.recorder.finishText(of: log.id) } catch {
                DebugLogger.shared.warning("Local API could not finish a text: \(type(of: error))", source: "MobileLocalAPI")
            }
            await self.end(log)
        }
    }

    private func reply(_ returnURL: URL, _ answer: KeyValuePairs<String, String?>) {
        let status = answer.first(where: { $0.key == "status" })?.value
        let reason = answer.first(where: { $0.key == "reason" })?.value
        if var line = timing {
            line.mark("openMs")
            environment.logLink(line.line(outcome: [status, reason].compactMap { $0 }.joined(separator: ":")))
            timing = nil
        }
        // With nothing recorded or stopped, the person stays with Pichi's ordinary screen.
        if status == "recording" || status == "stopped" || status == "stopping" {
            linkAnswered = true
            leftAfterAnswer = false
        } else if unansweredLinks <= 1 { linkPhase = nil }
        environment.open(MobileLocalAPI.callbackURL(returnURL, answer))
    }

    private func fail(_ returnURL: URL, _ reason: String) {
        reply(returnURL, ["status": "error", "reason": reason])
    }

    // MARK: Access

    func grant(forToken token: String) -> MobileLocalAPI.Grant? {
        guard let profileID = environment.visibleProfileID() else { return nil }
        let digest = MobileLocalAPI.tokenDigest(token)
        return allGrants.first { $0.profileID == profileID && Self.constantTimeEquals($0.tokenSHA256, digest) }
    }

    /// The key with which an app reads this recording; nil when it may not, or not any more.
    private func sessionToken(_ id: UUID, for app: MobileLocalAPI.Grant.ID) -> String? {
        grants.contains { $0.id == app } ? sessions.log(id)?.openAccess(to: app) : nil
    }

    func reader(withKey key: String) -> (app: MobileLocalAPI.Grant.ID, log: MobileLocalAPISessionLog)? {
        guard let profileID = environment.visibleProfileID() else { return nil }
        for log in sessions.logs {
            guard let app = log.reader(withKey: key) else { continue }
            return allGrants.contains { $0.id == app && $0.profileID == profileID } ? (app, log) : nil
        }
        return nil
    }

    /// The app has all of the text, so its key ends here, nothing of the recording is kept for it, and no link
    /// brings the text back.
    func received(_ sessionID: UUID, by app: MobileLocalAPI.Grant.ID) {
        sessions.forget(sessionID)
        updateRecordings(of: app) { $0.filter { $0 != sessionID } }
    }

    /// A token in a link counts only when the answer goes back to the scheme it was issued to.
    private func grant(forToken token: String, returnScheme: String) -> MobileLocalAPI.Grant? {
        grant(forToken: token).flatMap { $0.returnScheme == returnScheme ? $0 : nil }
    }

    func revoke(_ grant: MobileLocalAPI.Grant) {
        do { try grantStore.delete(grant) } catch {
            DebugLogger.shared.warning("Local API access could not be removed", source: "MobileLocalAPI")
        }
        reloadGrants()
        // Access given to the app anew must not bring an old key back.
        sessions.logs.forEach { $0.closeAccess(of: grant.id) }
        if grants.isEmpty { forgetRecordings() }
        // Pichi keeps recording for the user, and the app can no longer give a sign.
        if keepAliveTimer.watch?.app == grant.id { keepAliveTimer.end() }
        // Closes every open stream; the apps still connected reconnect with their own tokens.
        if isServerStarted {
            stopServer()
            refreshServer()
        }
    }

    /// Lets the app that began this recording ask for its text after its end, until it has all of it. Access removed
    /// meanwhile stays removed, and a recording that no app may read is not remembered.
    private func remember(_ id: UUID, for app: MobileLocalAPI.Grant.ID) {
        guard sessions.log(id) != nil else { return }
        updateRecordings(of: app) { $0.contains(id) ? $0 : ($0 + [id]).suffix(MobileLocalAPI.rememberedRecordings) }
    }

    private func updateRecordings(of app: MobileLocalAPI.Grant.ID, _ change: ([UUID]) -> [UUID]) {
        guard var access = grants.first(where: { $0.id == app }) else { return }
        let recordings = change(access.recordings ?? [])
        guard recordings != access.recordings ?? [] else { return }
        access.recordings = recordings
        do { try grantStore.save(access) } catch {
            DebugLogger.shared.warning("Local API access could not be updated", source: "MobileLocalAPI")
        }
        reloadGrants()
    }

    private func reloadGrants() {
        do { allGrants = try grantStore.loadAll() } catch {
            // A locked device before first unlock keeps the access already loaded.
            DebugLogger.shared.warning("Local API access unavailable", source: "MobileLocalAPI")
        }
        let profileID = environment.visibleProfileID()
        let visible = allGrants.filter { $0.profileID == profileID }
        if visible != grants { grants = visible }
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8), right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: Route host

    var activeSessionID: UUID? {
        Self.isCapturing(lastState) || Self.isStarting(lastState) ? Self.sessionID(lastState) : nil
    }

    private func isRunning(_ id: UUID) -> Bool {
        Self.sessionID(lastState) == id
            && (Self.isCapturing(lastState) || Self.isStarting(lastState) || Self.isStopping(lastState))
    }

    func liveElapsed(for sessionID: UUID) -> TimeInterval? {
        recorder.activeSessionID == sessionID ? recorder.elapsedTime : nil
    }

    func keepAliveSeconds(of sessionID: UUID, for app: MobileLocalAPI.Grant.ID) -> Int? {
        keepAliveTimer.seconds(of: sessionID, for: app)
    }

    func keepAlive(_ sessionID: UUID, by app: MobileLocalAPI.Grant.ID) -> Int? {
        guard let seconds = keepAliveSeconds(of: sessionID, for: app) else { return nil }
        keepAliveTimer.restart()
        return seconds
    }

    private func requestStop(sessionID: UUID, expiredKeepAliveSeconds: Int? = nil) {
        // Keyed by the recording: the last one may still be processed when the next one is stopped.
        guard stopTaskSessionID != sessionID, Self.sessionID(lastState) == sessionID else { return }
        stopTaskSessionID = sessionID
        // Stopping from the background must still deliver `stopped` and finish what it can.
        let release = holdBackgroundTime("stop")
        stopTask = Task { @MainActor in
            defer {
                release()
                if self.stopTaskSessionID == sessionID {
                    self.stopTask = nil
                    self.stopTaskSessionID = nil
                }
                self.refreshServer()
            }
            // The user began this recording in Pichi and its capture is not running yet. Stopping
            // now would leave Pichi without a microphone until its next launch, so wait for it.
            while Self.isStarting(self.lastState), Self.sessionID(self.lastState) == sessionID {
                _ = await self.sessions.waitForChange(since: self.sessions.version, timeout: .seconds(1))
            }
            guard Self.isCapturing(self.lastState), Self.sessionID(self.lastState) == sessionID else { return }
            if let expiredKeepAliveSeconds {
                DebugLogger.shared.info("Local API heard no keep-alive for \(expiredKeepAliveSeconds) s, stopping the recording",
                                        source: "MobileLocalAPI")
            }
            do { try await self.recorder.stop(expiredKeepAliveSeconds: expiredKeepAliveSeconds) } catch {
                DebugLogger.shared.warning("Local API stop failed: \(type(of: error))", source: "MobileLocalAPI")
            }
        }
    }

    // MARK: Link screen

    private func showLinkScreen(_ phase: MobileLinkPhase) {
        unansweredLinks += 1
        linkAnswered = false
        leftAfterAnswer = false
        linkPhase = phase
        releaseLinkScreen(after: linkScreenLimit)
    }

    private func linkFinished() {
        unansweredLinks -= 1
        guard unansweredLinks == 0, linkPhase != nil else { return }
        // Normally Pichi is left at once; otherwise the answer opened nothing and it stays here.
        if linkAnswered, !leftAfterAnswer { releaseLinkScreen(after: linkScreenLinger) }
        // Also back in Pichi already, while the start was still saving its meeting.
        else if !linkAnswered || isSceneActive { linkPhase = nil }
    }

    /// A link that hangs, or an answer that opens nothing, must not leave the screen there.
    private func releaseLinkScreen(after delay: Duration) {
        linkScreenTask?.cancel()
        linkScreenTask = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            self?.linkPhase = nil
        }
    }

    private func linkScreenFollows(sceneActive: Bool) {
        isSceneActive = sceneActive
        guard linkAnswered, linkPhase != nil else { return }
        if !sceneActive {
            leftAfterAnswer = true
            linkScreenTask?.cancel()
        } else if leftAfterAnswer, unansweredLinks == 0 {
            linkPhase = nil
        }
    }

    // MARK: Recording

    private func audioSaved(_ id: UUID) {
        guard Self.sessionID(lastState) == id else { return }
        savedAudioID = id
        if timing?.command == "stop" { timing?.mark("microphoneMs") }
        sessions.didChange()
    }

    private func recorderStateChanged(_ state: MeetingCoordinatorState) {
        lastState = state
        if Self.isStarting(state) || Self.isCapturing(state) { isOutOfTime = false }
        if timing?.command == "start" {
            if Self.isStarting(state) { timing?.mark("sessionMs") }
            if Self.isCapturing(state) { timing?.mark("microphoneMs") }
        }
        let current = Self.sessionID(state)
        var ended = false
        // A recording the coordinator moved past without telling us has ended too.
        for log in sessions.logs where !log.state.isEnded && log.id != current && !ending.contains(log.id) {
            ended = log.transition(to: log.state == .starting ? .failed : .stopped) || ended
        }
        switch state {
        case .idle:
            break
        case let .preparing(id):
            log(for: id)?.transition(to: .starting)
        case let .recording(id), let .recordingDegraded(id):
            guard let log = log(for: id) else { break }
            if log.state == .starting { writeWords(in: log) }
            if case .recordingDegraded = state { log.transition(to: .recording, degraded: true) }
            else { log.transition(to: .recording) }
            log.ingest(recorder.liveTranscript)
        case let .stopping(id):
            sessions.log(id)?.transition(to: .stopping)
        case let .processing(id, _):
            sessions.log(id)?.beginFinishing(duration: duration(of: id))
        case let .completed(id):
            if let log = sessions.log(id), !log.state.isEnded, ending.insert(id).inserted {
                Task { @MainActor in await self.end(log) }
            }
        case let .interrupted(id):
            ended = endCutOff(id, as: .interrupted) || ended
        case let .failed(id, _):
            if let id { ended = endCutOff(id, as: .failed) || ended }
        }
        if let watch = keepAliveTimer.watch, !isRunning(watch.sessionID) { keepAliveTimer.end() }
        sessions.didChange()
        if ended { holdAfterRecordingEnded() }
        holdUntilTextEnds()
        refreshServer()
    }

    /// Capture broke off, or it ended well and only the final text could not be made: then the recording
    /// itself has stopped as usual. Either way the words of its last seconds can still be on their way, and
    /// Pichi begins the pass over the saved sound by itself, so clients wait for what comes of it.
    /// Returns true when the recording never ran and has ended here.
    private func endCutOff(_ id: UUID, as state: MobileLocalAPISessionLog.State) -> Bool {
        guard let log = sessions.log(id), !log.state.isEnded, !ending.contains(id) else { return false }
        if log.state == .starting { return log.transition(to: state, duration: duration(of: id)) }
        let last = log.isFinishing ? .stopped : state
        log.beginFinishing(duration: duration(of: id))
        ending.insert(id)
        Task { @MainActor in
            await self.recorder.joinInterrupted(id)
            await self.end(log, as: last)
        }
        return false
    }

    /// The last thing clients get is the text that Pichi has saved. `state` tells how the recording ended.
    private func end(_ log: MobileLocalAPISessionLog, as state: MobileLocalAPISessionLog.State = .stopped) async {
        let saved = await recorder.savedText(of: log.id)
        ending.remove(log.id)
        // Forgotten meanwhile: the profile was closed, or no app is connected any more.
        guard sessions.contains(log) else { return holdUntilTextEnds() }
        if let saved, environment.refusal() == nil {
            log.takeSavedText(saved.text, duration: saved.duration, isFinal: saved.isFinal)
        }
        // Read again, the recording still says how it ended.
        log.transition(to: state == .stopped && saved?.brokeOff == true ? .interrupted : state)
        sessions.didChange()
        holdAfterRecordingEnded()
        holdUntilTextEnds()
        refreshServer()
    }

    private func writeWords(in log: MobileLocalAPISessionLog) {
        guard let correction = recorder.liveCorrection() else { return }
        Task { @MainActor [weak self] in
            if log.write(with: await correction.value) { self?.sessions.didChange() }
        }
    }

    private func transcriptChanged(_ snapshot: MeetingLiveTranscriptSnapshot) {
        guard Self.isCapturing(lastState) || Self.isStopping(lastState),
              let id = Self.sessionID(lastState), let log = sessions.log(id) else { return }
        if log.ingest(snapshot) { sessions.didChange() }
    }

    /// Nil when no app may read the recording: then nothing is kept.
    private func log(for id: UUID) -> MobileLocalAPISessionLog? {
        if environment.refusal() != nil { closedRecordingID = id }
        guard isOpenToApps, id != closedRecordingID else { return nil }
        let isActive = recorder.activeSessionID == id
        let log = sessions.ensureLog(id: id, startedAt: (isActive ? recorder.activeSessionStartedAt : nil) ?? Date())
        // Never on a recording the user began while the link was being served.
        if let startingReference, isActive, recorder.activeSessionExternalID == startingReference.externalID {
            log.setExternalID(startingReference.externalID, owner: startingReference.owner)
        }
        return log
    }

    private func duration(of id: UUID) -> TimeInterval? {
        recorder.activeSessionID == id ? recorder.elapsedTime : nil
    }

    /// Recording keeps Pichi running in the background; from the end of capture until the text has ended
    /// iOS has to be asked for that time, also when the person stopped in Pichi and went back to the app.
    /// The time is limited and counts from the moment Pichi was left, so it is asked for `anew` each time
    /// Pichi is in front.
    private func holdUntilTextEnds(anew: Bool = false) {
        // While the next recording runs, an earlier text may wait for it: that takes none of the time.
        let isRecording = Self.isCapturing(lastState) || Self.isStarting(lastState)
        let isEnding = !isRecording && sessions.logs.contains { $0.state == .stopping }
        let earlier = releaseEnding
        if anew || !isEnding { releaseEnding = nil }
        if isEnding, releaseEnding == nil {
            releaseEnding = holdBackgroundTime("last words")
        }
        if anew || !isEnding { earlier?() }
    }

    /// iOS suspends Pichi when the time is up. Clients could still connect then and would wait for an answer that
    /// does not come, so the server closes first: they learn at once that Pichi sleeps, and a stop link wakes it.
    private func holdBackgroundTime(_ purpose: String) -> @MainActor () -> Void {
        environment.beginBackgroundActivity("Pichi Local API \(purpose)") { [weak self] in
            // While it records, iOS lets Pichi run on.
            guard let self, !self.isOutOfTime, !Self.isCapturing(self.lastState), !Self.isStarting(self.lastState) else { return }
            self.isOutOfTime = true
            guard self.isServerStarted else { return }
            DebugLogger.shared.info("Local API closes until Pichi is opened again: no more time in the background",
                                    source: "MobileLocalAPI")
            self.stopServer()
        }
    }

    /// Streams get the final events before the server may stop in the background; then the
    /// text is forgotten.
    private func holdAfterRecordingEnded() {
        graceTask?.cancel()
        // Also with Pichi in front: a stop link returns to the caller at once.
        let release = holdBackgroundTime("final events")
        let grace = endedRecordingGrace
        graceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: grace)
            release()
            guard !Task.isCancelled, let self else { return }
            self.graceTask = nil
            self.sessions.forgetEnded()
            self.refreshServer()
        }
    }

    static func sessionID(_ state: MeetingCoordinatorState) -> UUID? {
        switch state {
        case .idle: return nil
        case let .preparing(id), let .recording(id), let .recordingDegraded(id), let .stopping(id),
             let .processing(id, _), let .completed(id), let .interrupted(id): return id
        case let .failed(id, _): return id
        }
    }

    static func isCapturing(_ state: MeetingCoordinatorState) -> Bool {
        switch state {
        case .recording, .recordingDegraded: return true
        default: return false
        }
    }

    static func isStarting(_ state: MeetingCoordinatorState) -> Bool {
        if case .preparing = state { return true }
        return false
    }

    static func isStopping(_ state: MeetingCoordinatorState) -> Bool {
        if case .stopping = state { return true }
        return false
    }

    /// The recording has ended or is ending, and Pichi cannot start another one yet.
    static func isFinishing(_ state: MeetingCoordinatorState) -> Bool {
        if case .processing = state { return true }
        return isStopping(state)
    }

    // MARK: Server lifetime

    /// Some app is allowed to read. Restricted mode closes transcripts to connected apps as well.
    private var isOpenToApps: Bool {
        !grants.isEmpty && environment.refusal() == nil && environment.visibleProfileID() != nil
    }

    /// Serves only for an allowed app and only while a recording runs, its text is finished or has just ended.
    private var shouldServe: Bool {
        guard isOpenToApps, !isOutOfTime else { return false }
        return Self.isCapturing(lastState) || Self.isStarting(lastState) || Self.isStopping(lastState) || graceTask != nil
            || sessions.logs.contains { !$0.state.isEnded }
    }

    private func makeServer() -> MobileLocalAPIServer {
        let server = MobileLocalAPIServer(router: router)
        server.onListenerLost = { [weak self] in
            guard let self else { return }
            self.stopServer()
            self.refreshServer()
        }
        return server
    }

    func setSceneActive(_ active: Bool) {
        linkScreenFollows(sceneActive: active)
        if active {
            isOutOfTime = false
            reloadGrants()
            holdUntilTextEnds(anew: true)
        }
        refreshServer()
    }

    private func refreshServer() {
        if shouldServe {
            guard !isServerStarted else { return }
            isServerStarted = true
            serverGeneration += 1
            let generation = serverGeneration
            server.start(ports: [lastPort].compactMap { $0 } + ports.filter { $0 != lastPort })
            Task { @MainActor [weak self, server] in
                let port = await server.waitUntilReady()
                guard let self, generation == self.serverGeneration else { return }
                self.servingPort = port
                if let port { self.lastPort = port } else {
                    self.isServerStarted = false
                    DebugLogger.shared.warning("Local API has no free port", source: "MobileLocalAPI")
                }
            }
        } else if isServerStarted {
            stopServer()
        }
    }

    private func stopServer() {
        serverGeneration += 1
        isServerStarted = false
        servingPort = nil
        server.stop()
    }

    private func ensureServerReady() async -> UInt16? {
        refreshServer()
        guard isServerStarted else { return nil }
        return await server.waitUntilReady()
    }

    // MARK: Profile

    func prepareForPrivateProfileTransition() async throws {
        if isServerStarted {
            serverGeneration += 1
            isServerStarted = false
            servingPort = nil
            await server.stop().value
        }
        forgetRecordings()
    }

    private func profileVisibilityChanged(_ visible: Bool) {
        if !visible {
            if isServerStarted { stopServer() }
            forgetRecordings()
        }
        reloadGrants()
        refreshServer()
    }

    /// No app can read or name the recording from now on, so none is waited for either.
    private func forgetRecordings() {
        sessions.removeAll()
        keepAliveTimer.end()
        holdUntilTextEnds()
    }

    #if DEBUG
    var isServingForTesting: Bool { isServerStarted }
    #endif
}
