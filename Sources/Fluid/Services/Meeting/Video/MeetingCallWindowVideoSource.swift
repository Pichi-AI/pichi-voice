import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Why a recording has no picture of its call at this moment.
nonisolated enum MeetingCallVideoReason: String, CaseIterable, Sendable {
    case protectedMeeting, unsupportedApplication
    case windowNotFound, windowHidden, starting, paused, accessibilityDenied, failed
    case stoppedInSystem, turnedOff
}

nonisolated extension MeetingVideoEncoding {
    /// A call changes little and lasts long, so its key frames are rare. The canvas never changes: one movie holds windows of any size.
    static let callWindow = Self(callPicture: MeetingVideoCapture.pictureSize)

    private init(callPicture: CGSize) {
        self.width = Int(callPicture.width)
        self.height = Int(callPicture.height)
        self.bitsPerSecond = 200_000
        self.fps = Int32(MeetingVideoCapture.framesPerSecond)
        self.keyFrameSeconds = 20
    }
}

/// Finds the window of the recorded call, or what is shared instead of it, and gives its pictures to the movie.
/// The window is known by its number and process, never by its title.
///
/// Every source, pause and failure gets a capture of its own. While there is no picture from the current one, `verify`
/// throws `waiting`, the movie keeps its last picture, and `restart` then gives it the first one of the new capture.
final nonisolated class MeetingCallWindowVideoSource: MeetingWindowVideoSource, @unchecked Sendable {
    typealias Status = MeetingWindowMovie.Status
    typealias MakeObservation = @MainActor @Sendable (@escaping @MainActor (MeetingVideoWindowStatus) -> Void) -> MeetingVideoWindowObservation

    private let makeObservation: MakeObservation
    private let hasScreenAccess: @Sendable () -> Bool
    private let open: MeetingVideoCapture.Open
    private let now: @Sendable () -> CMTime
    private let onReason: @Sendable (MeetingCallVideoReason) -> Void

    private let lock = NSLock()
    private var input: MeetingWindowVideoInput?
    private var observation: MeetingVideoWindowObservation?
    private var found = MeetingVideoWindowStatus.waiting
    private var isPaused = false
    private var isOver = false
    /// Events of an earlier capture count for nothing.
    private var attempt = 0
    private var openedAt: CMTime?
    private var stream: (any MeetingVideoCaptureStream)?
    private var picture: CVPixelBuffer?
    private var offeredAt = CMTime.zero
    /// Holds the pictures of a page until the page is known to have been there around them.
    private var gate: MeetingVideoPageGate<CVPixelBuffer>?
    private var repeatedAt = CMTime.zero
    private var failure: MeetingCallVideoReason?
    private var failures = 0
    private var retryAt: CMTime?
    private var reported: MeetingCallVideoReason?

    init(
        makeObservation: @escaping MakeObservation,
        hasScreenAccess: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        open: @escaping MeetingVideoCapture.Open = MeetingVideoCapture.system,
        now: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) },
        onReason: @escaping @Sendable (MeetingCallVideoReason) -> Void = { _ in }
    ) {
        self.makeObservation = makeObservation
        self.hasScreenAccess = hasScreenAccess
        self.open = open
        self.now = now
        self.onReason = onReason
    }

    var reason: MeetingCallVideoReason? { self.lock.withLock { self.currentReason } }

    private var currentReason: MeetingCallVideoReason? {
        if self.failure == .stoppedInSystem { return .stoppedInSystem }
        guard !self.isOver, self.picture == nil else { return nil }
        if self.isPaused { return .paused }
        switch self.found {
        case .accessibilityDenied: return .accessibilityDenied
        case .waiting: return .windowNotFound
        case .source: return self.failure ?? .windowHidden
        case .shared, .sharedFromPage: return self.failure ?? .starting
        }
    }

    func start(_ input: MeetingWindowVideoInput, quality: MeetingVideoQuality) async throws -> MeetingVideoEncoding {
        let isFirst = self.lock.withLock {
            defer { self.input = self.isOver ? nil : input }
            return self.input == nil
        }
        if isFirst {
            guard self.hasScreenAccess() else { throw Status.permission }
            await self.observe()
        }
        try self.verify()
        return .callWindow
    }

    /// A still window sends its picture only once, so the movie gets it from here after a hold.
    func restart(_ input: MeetingWindowVideoInput) async throws {
        self.lock.withLock {
            if let picture = self.picture { self.offer(picture, at: self.now(), to: input) }
            if self.gate?.isWaiting == true { input.beganCheckingPicture() }
        }
    }

    /// A new picture can be taken before a restart and arrive after it. The movie drops a time that does not rise.
    private func offer(_ picture: CVPixelBuffer, at time: CMTime, to input: MeetingWindowVideoInput?) {
        self.offeredAt = max(time, self.offeredAt + CMTime(value: 1, timescale: 1000))
        input?.offer(picture, at: self.offeredAt)
    }

    func verify() throws {
        guard self.hasScreenAccess() else { throw Status.permission }
        let (hasPicture, isRetryDue) = self.lock.withLock {
            if self.gate?.isWaiting == false { self.repeatedAt = self.now() }
            return (self.picture != nil, self.retryAt.map { self.now() >= $0 } ?? false)
        }
        if isRetryDue { self.renew() }
        guard hasPicture else { throw Status.waiting }
    }

    func acceptCurrentTitle() {}

    func stop() async {
        let observation = self.lock.withLock {
            defer { self.observation = nil }
            self.isOver = true
            self.input = nil
            return self.observation
        }
        self.renew()
        await observation?.stop()
    }

    /// Returns when nothing captured from now on can reach the movie.
    func setPaused(_ isPaused: Bool) {
        let isNew = self.lock.withLock {
            defer { self.isPaused = isPaused }
            return self.isPaused != isPaused
        }
        if isNew { self.renew() }
    }

    @MainActor
    private func observe() {
        let observation = self.makeObservation { [weak self] in self?.follow($0) }
        let isWanted = self.lock.withLock {
            if !self.isOver { self.observation = observation }
            return !self.isOver
        }
        observation.pageUser = self
        if isWanted { observation.start() }
    }

    private func follow(_ status: MeetingVideoWindowStatus) {
        self.lock.withLock {
            self.found = status
            self.failures = 0
        }
        self.renew()
    }

    /// Ends the capture that runs and opens the next one when there is something to capture.
    private func renew(keepsGate: Bool = false) {
        let (old, next, observation) = self.lock.withLock { () -> ((any MeetingVideoCaptureStream)?, (source: MeetingVideoSource, attempt: Int)?, MeetingVideoWindowObservation?) in
            let old = self.stream
            self.attempt += 1
            self.stream = nil
            self.picture = nil
            self.openedAt = nil
            self.retryAt = nil
            if self.failure != .stoppedInSystem { self.failure = nil }
            if self.gate != nil { self.input?.stoppedCheckingPicture() }
            if !keepsGate { self.gate = nil }
            guard !self.isOver, !self.isPaused else { return (old, nil, nil) }
            switch self.found {
            case .source(.page), .shared(.page), .sharedFromPage:
                if self.gate == nil { self.gate = .init() }
                return (old, nil, self.observation)
            case let .source(source), let .shared(source):
                self.openedAt = self.now()
                return (old, (source, self.attempt), nil)
            case .waiting, .accessibilityDenied:
                return (old, nil, nil)
            }
        }
        old?.stop()
        if let next { self.open(next.source, attempt: next.attempt) }
        observation?.pageNeedsChecks()
        self.reportReason()
    }

    private func open(_ source: MeetingVideoSource, attempt: Int) {
        do {
            let stream = try self.open(source) { [weak self] in self?.receive($0, attempt: attempt) }
            let isCurrent = self.lock.withLock {
                guard self.attempt == attempt, self.openedAt != nil else { return false }
                self.stream = stream
                return true
            }
            if !isCurrent { stream.stop() }
        } catch {
            self.fail(code: (error as NSError).code, attempt: attempt)
        }
    }

    private func receive(_ event: MeetingVideoCaptureEvent, attempt: Int) {
        switch event {
        case .started:
            break
        case let .picture(picture, time):
            let observation = self.lock.withLock { () -> MeetingVideoWindowObservation? in
                guard self.attempt == attempt, let openedAt = self.openedAt, time >= openedAt else { return nil }
                guard let isWaiting = self.gate?.isWaiting else {
                    self.show(picture, at: time)
                    return nil
                }
                self.gate?.hold(picture, at: time)
                self.input?.beganCheckingPicture()
                return isWaiting ? nil : self.observation
            }
            observation?.pageNeedsChecks()
        case let .failed(code):
            self.fail(code: code, attempt: attempt)
        }
    }

    private func show(_ picture: CVPixelBuffer, at time: CMTime) {
        self.picture = picture
        self.failures = 0
        self.reported = nil
        self.offer(picture, at: time, to: self.input)
    }

    private func fail(code: Int, attempt: Int) {
        let end = self.lock.withLock { () -> (MeetingWindowVideoInput?, Status)? in
            guard self.attempt == attempt, self.openedAt != nil else { return nil }
            self.stream = nil
            self.picture = nil
            self.openedAt = nil
            if self.gate != nil {
                self.gate = .init()
                self.input?.stoppedCheckingPicture()
            }
            // The sound's capture does not come back after these two either.
            switch SCStreamError.Code(rawValue: code) {
            case .userStopped:
                self.failure = .stoppedInSystem
                return (self.input, .windowChanged)
            case .userDeclined:
                return (self.input, .permission)
            case .noCaptureSource:
                switch self.found {
                case .shared, .sharedFromPage: self.failure = .failed
                default: self.failure = .windowNotFound
                }
            default:
                self.failure = .failed
            }
            self.failures += 1
            self.retryAt = self.now() + CMTime(value: min(60, 1 << min(self.failures, 6)), timescale: 1)
            return nil
        }
        if let (input, status) = end { input?.stop(status) }
        self.reportReason()
    }

    private func reportReason() {
        let news = self.lock.withLock { () -> MeetingCallVideoReason? in
            guard let reason = self.currentReason, reason != self.reported else { return nil }
            self.reported = reason
            return reason
        }
        if let news { self.onReason(news) }
    }
}

nonisolated extension MeetingCallWindowVideoSource: MeetingCallPageUser {
    private enum Step { case nothing, renew, open(MeetingVideoSource, attempt: Int) }

    var needsPageChecks: Bool {
        self.lock.withLock { self.gate.map { $0.isWaiting || (self.openedAt == nil && self.retryAt == nil) } ?? false }
    }

    func pageChanged(at time: CMTime, isTitle: Bool) {
        self.lock.withLock {
            if case .source(.page) = self.found { self.gate?.noteChange(at: time, isTitle: isTitle) }
        }
    }

    func pageChecked(_ check: MeetingCallPageCheck) {
        self.accept(check) { found, place in
            if case let .source(.page(page)) = found { Self.source(page, at: place) } else { nil }
        }
    }

    private static func source(_ page: MeetingCallPage, at place: MeetingVideoPageGate<CVPixelBuffer>.Place?) -> MeetingVideoSource {
        var page = page
        page.windowSize = place?.windowSize ?? .zero
        page.area = place?.area ?? .zero
        return .page(page)
    }

    func sharingChanged(at time: CMTime, isTitle: Bool) {
        self.lock.withLock {
            if case .sharedFromPage(.page) = self.found { self.gate?.noteChange(at: time, isTitle: isTitle) }
        }
    }

    func sharingChecked(_ check: MeetingCallPageCheck) {
        self.accept(check) { found, place in
            switch found {
            case let .sharedFromPage(.page(page)): Self.source(page, at: place)
            case let .sharedFromPage(source): source
            default: nil
            }
        }
    }

    /// `source` gives nil when the check is about something else than what is found now.
    private func accept(_ check: MeetingCallPageCheck, source: (MeetingVideoWindowStatus, MeetingVideoPageGate<CVPixelBuffer>.Place?) -> MeetingVideoSource?) {
        let step = self.lock.withLock { () -> Step in
            guard source(self.found, nil) != nil, let decision = self.gate?.accept(check) else { return .nothing }
            switch decision {
            case .wait: break
            case .lost: if self.openedAt != nil { return .renew }
            case let .release(pictures):
                for (picture, time) in pictures {
                    // A repeat that overtook this picture is already in the movie, which drops a time that does not rise.
                    self.show(picture, at: max(time, self.repeatedAt + CMTime(value: 1, timescale: 1000)))
                }
                if self.gate?.isWaiting == true { self.input?.beganCheckingPicture() }
            }
            guard self.openedAt == nil, self.retryAt == nil, let place = self.gate?.readyPlace,
                  let next = source(self.found, place) else { return .nothing }
            self.openedAt = self.now()
            return .open(next, attempt: self.attempt)
        }
        switch step {
        case .nothing: break
        case .renew: self.renew(keepsGate: true)
        case let .open(source, attempt): self.open(source, attempt: attempt)
        }
    }
}

/// What the automatic video asks of the app and the system.
nonisolated struct MeetingCallVideoParts: Sendable {
    /// A recording begins outside the main actor.
    var isEnabled: @Sendable () -> Bool = { PrivateProfileDefaults.shared.bool(forKey: SettingsStore.Keys.meetingVideoEnabled) }
    var nextChoice = MeetingNextVideoChoice.shared
    var windows = MeetingVideoWindowSources()
    var service: @MainActor @Sendable () -> MeetingCallObservationService = { .shared }
    var hasScreenAccess: @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() }
    var open: MeetingVideoCapture.Open = MeetingVideoCapture.system
    var now: @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }

    func isWanted(for configuration: MeetingCaptureConfiguration) -> Bool {
        configuration.applicationAudioSource != nil && (configuration.recordsCallWindow ?? self.nextChoice.value ?? self.isEnabled())
    }

    /// The choice for the next recording is used up by the first call that begins after it.
    func takeWanted(for configuration: MeetingCaptureConfiguration) -> Bool {
        defer { if configuration.applicationAudioSource != nil { self.nextChoice.value = nil } }
        return self.isWanted(for: configuration)
    }

    func refusal(for session: MeetingSession) -> MeetingCallVideoReason? {
        // The meeting itself is asked: a policy can protect it whatever the settings say.
        if session.requiresEncryptedPersistence == true || session.audioStorageMode != .retainedFiles
            || session.maskSavedVoices == true || session.piiRedactionEnabled == true { return .protectedMeeting }
        let selector = MeetingVideoWindowSelector(application: session.capturedApplication, modules: self.windows.modules)
        return selector.canFindWindow ? nil : .unsupportedApplication
    }

    func source(for session: MeetingSession) -> MeetingCallWindowVideoSource {
        let id = session.id, application = session.capturedApplication
        return MeetingCallWindowVideoSource(
            makeObservation: { [windows, service] in
                MeetingVideoWindowObservation(service: service(), application: application, sources: windows, onChange: $0)
            },
            hasScreenAccess: self.hasScreenAccess,
            open: self.open,
            now: self.now,
            onReason: { reason in
                DebugLogger.shared.info("Meeting window_video target=callWindow reason=\(reason.rawValue)", source: "MeetingWindowVideoCapture")
                Task { @MainActor in MeetingWindowVideoIndicator.shared.explain(session: id) }
            }
        )
    }
}
