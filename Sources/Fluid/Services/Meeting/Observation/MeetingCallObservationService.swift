#if os(macOS)
import Foundation

/// The single owner of call-discovery and active microphone-observation scheduling.
/// Platform adapters receive ticks; they do not add another production polling loop.
@MainActor
protocol MeetingCallDetectionDriving: AnyObject {
    func installDetectionWakeup(_ wakeup: (() -> Void)?)
    func startManagedObservation()
    func stopManagedObservation()
    func pollManagedObservation() async
}

extension MeetingCallDetectionDriving {
    func installDetectionWakeup(_ wakeup: (() -> Void)?) {}
}

nonisolated protocol MeetingMicrophoneObservationPolling: AnyObject, Sendable {
    func start()
    func start(browser: MeetingBrowserMuteSample?)
    func receiveBrowser(_ sample: MeetingBrowserMuteSample)
    func requestPoll()
    func handleSharedPTT(_ event: MeetingMutePTTListener.Event)
    func stop() async
}

nonisolated extension MeetingMicrophoneObservationPolling {
    func start(browser: MeetingBrowserMuteSample?) { self.start() }
    func receiveBrowser(_ sample: MeetingBrowserMuteSample) {}
}

nonisolated protocol MeetingCallKeyListening: AnyObject, Sendable {
    func start() -> Bool
    func stop()
}

@MainActor
final class MeetingCallObservationService {
    static let shared = MeetingCallObservationService(browserSignals: .shared)
    typealias MicrophoneFactory = @Sendable (MeetingApplicationIdentity?, MeetingCallSpeakerMonitor?, @escaping MeetingMicrophoneMuteMonitor.StatusHandler,
        @escaping MeetingMicrophoneMuteMonitor.Handler) -> any MeetingMicrophoneObservationPolling
    typealias KeyListenerFactory = @Sendable (@escaping @Sendable (MeetingMutePTTListener.Event) -> Void) -> any MeetingCallKeyListening

    private weak var detectionDriver: (any MeetingCallDetectionDriving)?
    private let microphoneFactory: MicrophoneFactory
    private let keyListenerFactory: KeyListenerFactory
    private let automaticScheduling: Bool
    private let browserSignals: MeetingBrowserSignals?
    private struct ActiveObservation {
        let driver: any MeetingMicrophoneObservationPolling
        let delivery: DeliveryFence
        let speakers: MeetingCallSpeakerMonitor?
    }
    private var microphones: [UUID: ActiveObservation] = [:]
    private var stoppingMicrophones: [UUID: Task<Void, Never>] = [:]
    private var scheduler: Task<Void, Never>?
    private var scheduledIntervalNanoseconds: UInt64?
    private var detectionPoll: Task<Void, Never>?
    private var detectionPollID: UUID?
    private weak var videoWindow: MeetingVideoWindowObservation?
    private(set) var videoWindowPoll: Task<Void, Never>?
    private var detectionPending = false
    private var generation: UInt64 = 0
    private var lastDetectionPoll = -Double.infinity
    private var shuttingDown = false
    private let keyRouter = KeyRouter()
    private var keyListener: (any MeetingCallKeyListening)?

    private final nonisolated class DeliveryFence: @unchecked Sendable {
        private let lock = NSLock()
        private var open = true
        private var draining = false
        func beginDraining() { self.lock.withLock { self.draining = true } }
        func close() { self.lock.withLock { self.open = false } }
        func deliver(_ observation: MeetingMicrophoneMuteObservation,
                     to handler: MeetingMicrophoneMuteMonitor.Handler) {
            self.lock.withLock {
                guard self.open else { return }
                let subtractsApproval = observation.state == .muted ||
                    (observation.unsafeStartHostTime != nil && observation.refinementUntilHostTime != nil)
                if !self.draining || subtractsApproval { handler(observation) }
            }
        }
        func deliverStatus(_ status: MeetingCallObservationStatus, to onStatus: MeetingMicrophoneMuteMonitor.StatusHandler) {
            self.lock.withLock {
                if self.open, !self.draining { onStatus(status) }
            }
        }
    }

    /// Keyboard releases must reach audio admission without waiting behind the UI actor.
    private final nonisolated class KeyRouter: @unchecked Sendable {
        private let lock = NSLock()
        private var recipients: [UUID: any MeetingMicrophoneObservationPolling] = [:]
        func add(_ recipient: any MeetingMicrophoneObservationPolling, id: UUID) {
            self.lock.withLock { self.recipients[id] = recipient }
        }
        func remove(id: UUID) { self.lock.withLock { _ = self.recipients.removeValue(forKey: id) } }
        func route(_ event: MeetingMutePTTListener.Event) {
            let recipients = self.lock.withLock { Array(self.recipients.values) }
            for recipient in recipients { recipient.handleSharedPTT(event) }
        }
    }

    init(automaticScheduling: Bool = true, browserSignals: MeetingBrowserSignals? = nil,
         microphoneFactory: @escaping MicrophoneFactory = { application, speakers, onStatus, handler in
             MeetingCommunicationModuleHost.makeMicrophoneDriver(application: application, speakers: speakers, onStatus: onStatus, handler: handler)
         }, keyListenerFactory: @escaping KeyListenerFactory = { MeetingMutePTTListener(keyCodes: MeetingCommunicationModuleHost.observedKeyCodes, handler: $0) }) {
        self.automaticScheduling = automaticScheduling
        self.browserSignals = browserSignals
        self.microphoneFactory = microphoneFactory
        self.keyListenerFactory = keyListenerFactory
    }

    var activeMicrophoneObservationCount: Int { self.microphones.count }
    var hasDetectionDriver: Bool { self.detectionDriver != nil }
    var pollingIntervalNanoseconds: UInt64? {
        guard self.detectionDriver != nil || self.videoWindow != nil || !self.microphones.isEmpty else { return nil }
        guard self.microphones.isEmpty else { return 250_000_000 }
        return self.videoWindow?.pageInterval.map { UInt64($0 * 1_000_000_000) } ?? 2_000_000_000
    }

    func attachDetection(_ driver: any MeetingCallDetectionDriving) {
        guard !self.shuttingDown else { return }
        if let existing = self.detectionDriver, existing === driver { return }
        self.detectionDriver?.installDetectionWakeup(nil)
        self.detectionDriver?.stopManagedObservation()
        self.detectionPending = false
        self.detectionPoll?.cancel()
        self.detectionDriver = driver
        self.lastDetectionPoll = -Double.infinity
        driver.installDetectionWakeup { [weak self, weak driver] in
            guard let self, let driver, self.detectionDriver === driver else { return }
            self.requestDetection(at: ProcessInfo.processInfo.systemUptime, immediate: true)
        }
        driver.startManagedObservation()
        self.reconcileScheduler()
    }

    func detachDetection(_ driver: (any MeetingCallDetectionDriving)?) {
        guard let driver, self.detectionDriver === driver else { return }
        driver.installDetectionWakeup(nil)
        self.detectionPending = false
        driver.stopManagedObservation()
        self.detectionDriver = nil
        // Retain the task slot until its bounded native work returns. Restarting detection
        // cannot accumulate old HAL/AX requests while cancellation is being joined.
        self.detectionPoll?.cancel()
        self.reconcileScheduler()
    }

    /// One recording at a time shows its call. A later observation retires the earlier one.
    func attachVideoWindow(_ observation: MeetingVideoWindowObservation) {
        guard !self.shuttingDown, self.videoWindow !== observation else { return }
        self.videoWindow?.stop()
        self.videoWindow = observation
        self.reconcileScheduler()
    }

    func detachVideoWindow(_ observation: MeetingVideoWindowObservation) {
        guard self.videoWindow === observation else { return }
        self.videoWindow = nil
        self.reconcileScheduler()
    }

    func videoPageIntervalChanged(of observation: MeetingVideoWindowObservation) {
        if self.videoWindow === observation { self.reconcileScheduler() }
    }

    func makeMicrophoneObservation(application: MeetingApplicationIdentity?, speakers: MeetingCallSpeakerMonitor? = nil,
        onStatus: @escaping MeetingMicrophoneMuteMonitor.StatusHandler = { _ in },
        handler: @escaping MeetingMicrophoneMuteMonitor.Handler) -> MeetingCallMicrophoneObservation {
        MeetingCallMicrophoneObservation(service: self, application: application, speakers: speakers, onStatus: onStatus, handler: handler)
    }

    fileprivate func startMicrophone(id: UUID, application: MeetingApplicationIdentity?, speakers: MeetingCallSpeakerMonitor?,
        onStatus: @escaping MeetingMicrophoneMuteMonitor.StatusHandler,
        handler: @escaping MeetingMicrophoneMuteMonitor.Handler) throws {
        guard self.microphones[id] == nil else { return }
        guard !self.shuttingDown, self.microphones.count + self.stoppingMicrophones.count < 8 else { throw MeetingCaptureError.captureAlreadyActive }
        let delivery = DeliveryFence()
        let microphone = self.microphoneFactory(application, speakers, { delivery.deliverStatus($0, to: onStatus) }) { observation in
            delivery.deliver(observation, to: handler)
        }
        self.microphones[id] = ActiveObservation(driver: microphone, delivery: delivery, speakers: speakers)
        self.keyRouter.add(microphone, id: id)
        let initial = self.browserSignals?.observeMicrophone(id: id, application: application) { [weak microphone] sample in
            microphone?.receiveBrowser(sample)
        }
        microphone.start(browser: initial)
        if self.keyListener == nil {
            let router = self.keyRouter
            let listener = self.keyListenerFactory { event in router.route(event) }
            self.keyListener = listener
            _ = listener.start()
        }
        self.reconcileScheduler()
    }

    fileprivate func stopMicrophone(id: UUID) async {
        if let stopping = self.stoppingMicrophones[id] { await stopping.value; return }
        guard let observation = self.microphones.removeValue(forKey: id) else { return }
        observation.delivery.beginDraining()
        self.browserSignals?.removeMicrophone(id: id)
        self.keyRouter.remove(id: id)
        if self.microphones.isEmpty {
            self.keyListener?.stop()
            self.keyListener = nil
        }
        self.reconcileScheduler()
        let stopping = Task {
            await observation.driver.stop()
            observation.delivery.close()
            await observation.speakers?.stop()
        }
        self.stoppingMicrophones[id] = stopping
        await stopping.value
        self.stoppingMicrophones[id] = nil
    }

    /// The pause control stops tile sampling for this recording only. The
    /// microphone observer still needs to remember any mute during the pause.
    func setSpeakerObservationPaused(_ paused: Bool, sessionID: MeetingSessionID?) {
        guard let sessionID else { return }
        for observation in self.microphones.values where observation.speakers?.sessionID == sessionID {
            observation.speakers?.setPaused(paused)
        }
    }

    /// The same scheduling seam is driven with deterministic clocks and fakes in XCTest.
    func pollOnce(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if self.pollingIntervalNanoseconds == nil { self.reconcileScheduler(); return }
        for microphone in self.microphones.values { microphone.driver.requestPoll() }
        self.videoWindow?.pollPage(at: uptime)
        self.pollVideoWindow(at: uptime)
        self.requestDetection(at: uptime, immediate: false)
    }

    /// One serial slot for both the safety tick and input changes. A burst arriving
    /// during a slow read needs only one follow-up, never a queue of stale scans.
    private func requestDetection(at uptime: TimeInterval, immediate: Bool) {
        guard let driver = self.detectionDriver, !self.shuttingDown else { return }
        guard self.detectionPoll == nil else {
            if immediate { self.detectionPending = true }
            return
        }
        guard immediate || uptime - self.lastDetectionPoll >= 2 else { return }
        // A Join event can precede the toolbar. Do not postpone the next
        // regular poll when the event-driven read was too early.
        if !immediate { self.lastDetectionPoll = uptime }
        let id = UUID()
        self.detectionPollID = id
        self.detectionPoll = Task { [weak self, weak driver] in
            await driver?.pollManagedObservation()
            guard let self, self.detectionPollID == id else { return }
            self.detectionPollID = nil
            self.detectionPoll = nil
            if self.detectionPending {
                self.detectionPending = false
                self.requestDetection(at: ProcessInfo.processInfo.systemUptime, immediate: true)
            }
        }
    }

    private func pollVideoWindow(at uptime: TimeInterval) {
        guard self.videoWindowPoll == nil, let videoWindow = self.videoWindow, videoWindow.isDue(at: uptime) else { return }
        self.videoWindowPoll = Task { [weak self] in
            await videoWindow.poll(at: uptime)
            self?.videoWindowPoll = nil
        }
    }

    func shutdown() async {
        self.shuttingDown = true
        self.detectionDriver?.installDetectionWakeup(nil)
        self.detectionPending = false
        self.detectionDriver?.stopManagedObservation()
        self.detectionDriver = nil
        self.generation &+= 1
        self.scheduler?.cancel()
        let scheduler = self.scheduler
        self.scheduler = nil
        self.scheduledIntervalNanoseconds = nil
        let pageChecks = self.videoWindow?.pageChecks ?? []
        self.videoWindow?.stop()
        self.detectionPoll?.cancel()
        let poll = self.detectionPoll
        let ids = Set(self.microphones.keys).union(self.stoppingMicrophones.keys)
        for id in ids { await self.stopMicrophone(id: id) }
        await poll?.value
        await self.videoWindowPoll?.value
        for check in pageChecks { await check.value }
        await scheduler?.value
        MeetingCommunicationAXProbe.shared.invalidate()
        self.shuttingDown = false
    }

    private func reconcileScheduler() {
        let desired = self.shuttingDown ? nil : self.pollingIntervalNanoseconds
        guard desired != self.scheduledIntervalNanoseconds else { return }
        self.scheduledIntervalNanoseconds = desired
        self.generation &+= 1
        let generation = self.generation
        self.scheduler?.cancel()
        self.scheduler = nil
        guard self.automaticScheduling, let nanos = desired else { return }
        self.scheduler = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == generation else { return }
                self.pollOnce()
                do { try await Task.sleep(nanoseconds: nanos) }
                catch { return }
            }
        }
    }
}

/// Attempt-scoped ownership. The capture owner joins stop before retiring its audio sinks.
@MainActor
final class MeetingCallMicrophoneObservation {
    nonisolated let speakers: MeetingCallSpeakerMonitor?
    private let id = UUID()
    private let service: MeetingCallObservationService
    private let application: MeetingApplicationIdentity?
    private let onStatus: MeetingMicrophoneMuteMonitor.StatusHandler
    private let handler: MeetingMicrophoneMuteMonitor.Handler
    private var stopped = false

    init(service: MeetingCallObservationService, application: MeetingApplicationIdentity?, speakers: MeetingCallSpeakerMonitor?,
         onStatus: @escaping MeetingMicrophoneMuteMonitor.StatusHandler,
         handler: @escaping MeetingMicrophoneMuteMonitor.Handler) {
        self.speakers = speakers
        self.service = service; self.application = application; self.onStatus = onStatus; self.handler = handler
    }

    nonisolated deinit {
        let service = self.service, id = self.id
        Task { @MainActor in await service.stopMicrophone(id: id) }
    }

    func start() throws {
        guard !self.stopped else { return }
        try self.service.startMicrophone(id: self.id, application: self.application, speakers: self.speakers, onStatus: self.onStatus, handler: self.handler)
    }

    func stop() async {
        self.stopped = true
        await self.service.stopMicrophone(id: self.id)
    }
}

extension MeetingAutoDetector: MeetingCallDetectionDriving {
    func installDetectionWakeup(_ wakeup: (() -> Void)?) { self.onDetectionWakeup = wakeup }
    func startManagedObservation() { self.start(externallyDriven: true) }
    func stopManagedObservation() { self.stop() }
    func pollManagedObservation() async { await self.pollTick() }
}

extension MeetingMicrophoneMuteMonitor: MeetingMicrophoneObservationPolling {}
extension MeetingMutePTTListener: MeetingCallKeyListening {}
#endif
