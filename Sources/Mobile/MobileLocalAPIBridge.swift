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
    /// Starts an in-room recording the way the Record button does; returns once capture runs.
    func start(_ details: MobileLocalAPI.RecordingDetails) async throws -> UUID
    /// Stops capture and joins final processing. The period is set when it passed without a sign
    /// from the app that started the recording; it is stored as the reason of the end.
    func stop(expiredKeepAliveSeconds: Int?) async throws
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

    init(coordinator: MeetingSessionCoordinator, required: MobileRequiredResources,
         privacyActivation: MobilePrivacyActivation, settings: SettingsStore,
         publications: MobilePrivatePublicationTasks) {
        self.coordinator = coordinator
        self.required = required
        self.privacyActivation = privacyActivation
        self.settings = settings
        self.publications = publications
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

    func start(_ details: MobileLocalAPI.RecordingDetails) async throws -> UUID {
        guard let admission = publications.admit() else { throw MobileLocalAPIStartError.unavailable }
        // The previous completed recording stays in the list, as with the Record button.
        if case .completed = coordinator.state, coordinator.isQuiescent { try coordinator.resetForNewMeeting() }
        try await MobileMeetingRecordingActions.start(coordinator: coordinator, required: required,
            privacyActivation: privacyActivation, settings: settings, details: details,
            canStart: { [publications] in publications.canPublish(admission) })
        guard let id = coordinator.activeSession?.id, coordinator.isRecording else {
            throw MobileLocalAPIStartError.unavailable
        }
        return id
    }

    func stop(expiredKeepAliveSeconds: Int?) async throws {
        _ = try await coordinator.stopAndTranscribe(expiredKeepAliveSeconds: expiredKeepAliveSeconds)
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
    /// Keeps the process running briefly in the background; call the result to release it.
    var beginBackgroundActivity: @MainActor (String) -> (@MainActor () -> Void)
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

    let sessions = MobileLocalAPISessionHub()
    private let recorder: any MobileLocalAPIRecording
    private let grantStore: any MobileLocalAPIGrantStoring
    private let environment: MobileLocalAPIEnvironment
    private let ports: [UInt16]
    private let heartbeat: Duration
    private let stopAnswerLimit: Duration
    private let endedRecordingGrace: Duration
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
    private var isServerStarted = false
    private var serverGeneration = 0
    private var graceTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var observers = Set<AnyCancellable>()

    init(recorder: any MobileLocalAPIRecording, grantStore: any MobileLocalAPIGrantStoring,
         environment: MobileLocalAPIEnvironment, ports: [UInt16] = MobileLocalAPI.ports,
         heartbeat: Duration = MobileLocalAPI.heartbeat, stopAnswerLimit: Duration = MobileLocalAPI.stopAnswerLimit,
         endedRecordingGrace: Duration = MobileLocalAPI.endedRecordingGrace,
         keepAliveTimer: MobileLocalAPIKeepAlive? = nil) {
        precondition(!ports.isEmpty)
        self.recorder = recorder
        self.grantStore = grantStore
        self.environment = environment
        self.ports = ports
        self.heartbeat = heartbeat
        self.stopAnswerLimit = stopAnswerLimit
        self.endedRecordingGrace = endedRecordingGrace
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
        let previous = linkQueue
        linkQueue = Task { @MainActor in
            await previous?.value
            await self.perform(url)
        }
        return true
    }

    /// Completes once every link received so far has been answered.
    func waitForLinks() async { await linkQueue?.value }

    private func perform(_ url: URL) async {
        await environment.waitUntilReady()
        reloadGrants()
        switch MobileLocalAPI.parse(url) {
        case let .failure(failure):
            if let returnURL = failure.returnURL { reply(returnURL, ["status": "error", "reason": failure.reason]) }
        case let .success(.start(request)): await start(request)
        case let .success(.stop(request)): await stop(request)
        }
    }

    private func start(_ request: MobileLocalAPI.Start) async {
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
        // Pichi still ends the previous recording, or cannot put its processing aside; no question for a start it cannot make.
        if Self.isFinishing(lastState), !recorder.canStartNewRecording { return fail(request.returnURL, "busy") }

        // The first start, or access removed since: the user decides, once.
        var newToken: String?
        let access: MobileLocalAPI.Grant
        if let allowed { access = allowed } else {
            guard await environment.confirm(.init(returnScheme: returnScheme)) else {
                return reply(request.returnURL, ["status": "denied"])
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
        do {
            let id = try await recorder.start(request.details)
            await answerRecording(request, id: id, app: access.id, newToken: newToken)
        } catch {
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
        var keepAliveSeconds: Int?
        if port != nil, isRunning(id), grants.contains(where: { $0.id == app }) {
            keepAliveSeconds = request.keepAliveSeconds ?? keepAliveTimer.seconds(of: id, for: app)
        }
        reply(request.returnURL, ["status": "recording", "session_id": id.uuidString, "port": port.map { String($0) },
                                  "keepalive_s": keepAliveSeconds.map { String($0) },
                                  "session_token": port == nil ? nil : sessionToken(id, for: app), "token": newToken])
        // Counted from here: the question to the user and loading the model take nothing from it.
        if let keepAliveSeconds { keepAliveTimer.begin(.init(sessionID: id, app: app, seconds: keepAliveSeconds)) }
    }

    private func stop(_ request: MobileLocalAPI.Stop) async {
        if let reason = environment.refusal() { return fail(request.returnURL, reason) }
        guard environment.visibleProfileID() != nil else { return fail(request.returnURL, "unavailable") }
        guard grant(forToken: request.token, returnScheme: MobileLocalAPI.returnScheme(request.returnURL)) != nil else {
            return fail(request.returnURL, "unauthorized")
        }
        let isStopping = Self.isStopping(lastState)
        let current = isStopping ? Self.sessionID(lastState) : activeSessionID
        guard let target = request.sessionID ?? current else { return fail(request.returnURL, "not_recording") }
        if sessions.hasEnded(target) {
            return reply(request.returnURL, ["status": "stopped", "session_id": target.uuidString])
        }
        guard target == current else { return fail(request.returnURL, "not_recording") }
        // The user, or an earlier link, may already be stopping it: then only wait for the end.
        if !isStopping { requestStop(sessionID: target) }
        // Answers once capture has ended, so the caller's own stream already saw `stopped`.
        let deadline = ContinuousClock.now.advanced(by: stopAnswerLimit)
        while isRunning(target), ContinuousClock.now < deadline {
            _ = await sessions.waitForChange(since: sessions.version, timeout: deadline - ContinuousClock.now)
        }
        let ended = !isRunning(target)
        if ended { sessions.rememberEnded(target) }
        reply(request.returnURL, ["status": ended ? "stopped" : "stopping", "session_id": target.uuidString])
    }

    private func reply(_ returnURL: URL, _ answer: KeyValuePairs<String, String?>) {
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

    /// The app has all of the text, so its key ends here and nothing of the recording is kept for it.
    func received(_ sessionID: UUID, by app: MobileLocalAPI.Grant.ID) {
        sessions.forget(sessionID)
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
        guard stopTask == nil, Self.sessionID(lastState) == sessionID else { return }
        // Stopping from the background must still deliver `stopped` and finish what it can.
        let release = environment.beginBackgroundActivity("Pichi Local API stop")
        stopTask = Task { @MainActor in
            defer {
                release()
                self.stopTask = nil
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

    // MARK: Recording

    private func recorderStateChanged(_ state: MeetingCoordinatorState) {
        lastState = state
        let current = Self.sessionID(state)
        var ended = false
        // A recording the coordinator moved past without telling us has ended too.
        for log in sessions.logs where !log.state.isEnded && log.id != current {
            ended = log.transition(to: log.state == .starting ? .failed : .stopped) || ended
        }
        switch state {
        case .idle:
            break
        case let .preparing(id):
            log(for: id)?.transition(to: .starting)
        case let .recording(id), let .recordingDegraded(id):
            guard let log = log(for: id) else { break }
            if case .recordingDegraded = state { log.transition(to: .recording, degraded: true) }
            else { log.transition(to: .recording) }
            log.ingest(recorder.liveTranscript)
        case let .stopping(id):
            sessions.log(id)?.transition(to: .stopping)
        case let .processing(id, _), let .completed(id):
            ended = sessions.log(id)?.transition(to: .stopped, duration: duration(of: id)) == true || ended
        case let .interrupted(id):
            ended = sessions.log(id)?.transition(to: .interrupted, duration: duration(of: id)) == true || ended
        case let .failed(id, _):
            if let id { ended = sessions.log(id)?.transition(to: .failed, duration: duration(of: id)) == true || ended }
        }
        if let watch = keepAliveTimer.watch, !isRunning(watch.sessionID) { keepAliveTimer.end() }
        sessions.didChange()
        if ended { holdAfterRecordingEnded() }
        refreshServer()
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

    /// Streams get the final events before the server may stop in the background; then the
    /// text is forgotten.
    private func holdAfterRecordingEnded() {
        graceTask?.cancel()
        // Also with Pichi in front: a stop link returns to the caller at once.
        let release = environment.beginBackgroundActivity("Pichi Local API final events")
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

    /// Serves only for an allowed app and only while a recording runs or has just ended.
    private var shouldServe: Bool {
        guard isOpenToApps else { return false }
        return Self.isCapturing(lastState) || Self.isStarting(lastState) || Self.isStopping(lastState) || graceTask != nil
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
        if active { reloadGrants() }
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
    }

    #if DEBUG
    var isServingForTesting: Bool { isServerStarted }
    #endif
}
