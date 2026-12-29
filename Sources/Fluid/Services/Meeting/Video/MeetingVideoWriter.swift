import CoreMedia
import Foundation

nonisolated enum MeetingVideoAbsence: String {
    case protectedMeeting, noComputerAudio
    case screenAccessDenied, accessibilityDenied
    case windowNotFound, notEnoughSpace, failed, failedForGood
    case stoppedInSystem, turnedOff
}

nonisolated struct MeetingVideoSources: Sendable {
    var openCapture: MeetingVideoCapture.Open = MeetingVideoCapture.system
    var makeEncoderSession: @Sendable () throws -> any MeetingVideoEncoder.Session = { try MeetingVideoEncoder.HardwareSession() }
    var write: MeetingVideoFile.Write = { pwrite($0, $1.baseAddress, $1.count, $2) }
    var freeBytes: @Sendable (URL) -> Int64? = MeetingVideoStoragePolicy.freeBytes
    var now: @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }
    var makeQueue: @Sendable () -> DispatchQueue = { DispatchQueue(label: "ai.pichi.voice.meeting-video", qos: .utility) }
    /// One call after some seconds. Returns what cancels it.
    var after: @Sendable (Double, DispatchQueue, @escaping @Sendable () -> Void) -> @Sendable () -> Void = { seconds, queue, call in
        let item = DispatchWorkItem(block: call)
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }
}

/// Records the call window of one meeting, or what is shared instead of it, into its file.
///
/// The methods may be called from the main thread: they note the time, shut the capture and leave the rest to a queue
/// of this meeting. A hung capture, encoder or disk therefore holds up only this video.
final nonisolated class MeetingVideoWriter: @unchecked Sendable {
    struct Status: Equatable {
        var absence: MeetingVideoAbsence?
        /// Nothing more is recorded for this meeting.
        var isOver = false
        /// The file is closed too, or given up.
        var isClosed = false
    }

    static let longestRetryDelay = 60.0
    static let closingRetries = 3
    /// A shorter refusal of the disk loses nothing and is not shown.
    static let longestQuietRefusal = CMTime(value: 5, timescale: 1)
    /// How long a picture stands before it is handed to the disk.
    static let settlingTime = CMTime(value: 1, timescale: 1)

    static func retryDelay(attempt: Int) -> Double { min(pow(2, Double(attempt)), self.longestRetryDelay) }

    private struct Gate {
        var openCapture: Int?
        var stream: (any MeetingVideoCaptureStream)?
        /// Only the newest picture waits for the queue.
        var arrived: (picture: CVPixelBuffer, capturedAt: CMTime)?
        /// Interruptions that the queue has not reached yet. Nothing is released meanwhile.
        var pendingStops = 0
        var encodedCapture = 0
        var isClosed = false
        var isAbandoned = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let sources: MeetingVideoSources
    private let report: @Sendable (MeetingVideoWriter, Status) -> Void
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var gate = Gate()

    // Everything below belongs to the queue.
    private var file: MeetingVideoFile?
    private var encoder: MeetingVideoEncoder?
    private var directory: URL?
    private var admission = MeetingVideoAdmission<CVPixelBuffer>()
    private var status: Status?
    private var source: MeetingVideoSource?
    private var isPaused: Bool
    private var isOver = false

    private var captureCount = 0
    private var isCapturing = false
    private var capturingSince = CMTime.zero
    private var hasWritten = false
    private var failures = 0
    private var retryAt: CMTime?

    /// The last admitted picture. It may be compressed again while its source is still the right one.
    private var lastPicture: CVPixelBuffer?
    private var lastPictureIsLost = false
    private var compressedTime: CMTime?
    private var writtenTime: CMTime?
    private var refusals = 0
    private var settleAt: CMTime?
    private var diskRefusal: (since: CMTime, isShown: Bool)?

    private var spaceCheckedAt = CMTime.zero
    private var wake: (at: CMTime, cancel: @Sendable () -> Void)?

    init(sources: MeetingVideoSources, isPaused: Bool, report: @escaping @Sendable (MeetingVideoWriter, Status) -> Void) {
        self.sources = sources
        self.queue = sources.makeQueue()
        self.isPaused = isPaused
        self.report = report
    }

    // MARK: - Any thread

    func begin(in directory: URL?) { self.queue.async { self.start(in: directory) } }

    func show(_ source: MeetingVideoSource?, absence: MeetingVideoAbsence = .windowNotFound) {
        self.interrupt(.sourceUnavailable) {
            if source != self.source { self.failures = 0 }
            self.source = source
            if source == nil { self.show(.init(absence: absence)) }
        }
    }

    func setPaused(_ paused: Bool) {
        if paused {
            self.interrupt(.paused) { self.isPaused = true }
        } else {
            self.queue.async {
                self.isPaused = false
                self.step()
            }
        }
    }

    func finish() {
        let time = self.stopTaking()
        self.queue.async { self.end(nil, at: time) }
    }

    /// Returns when the file is closed. After `seconds` gives it up: what still waits for the encoder is not written then.
    func waitUntilClosed(atMost seconds: Double) async {
        let cancel = self.sources.after(seconds, .global(qos: .utility)) {
            self.lock.withLock { self.gate.isAbandoned = true }
            self.resumeWaiting()
        }
        await withCheckedContinuation { continuation in
            let isDone = self.lock.withLock {
                guard !self.gate.isClosed, !self.gate.isAbandoned else { return true }
                self.gate.waiting.append(continuation)
                return false
            }
            if isDone { continuation.resume() }
        }
        cancel()
    }

    private func resumeWaiting() {
        let waiting = self.lock.withLock {
            defer { self.gate.waiting = [] }
            return self.gate.waiting
        }
        waiting.forEach { $0.resume() }
    }

    private func interrupt(_ reason: MeetingVideoFile.Interruption, then change: @escaping @Sendable () -> Void) {
        let time = self.stopTaking()
        self.queue.async {
            self.lock.withLock { self.gate.pendingStops -= 1 }
            guard !self.isOver else { return }
            change()
            self.stopCapture(reason, at: time)
            self.step()
        }
    }

    /// The time from which nothing is recorded until the queue has taken the interruption in.
    private func stopTaking() -> CMTime {
        self.shutCapture(isPending: true)
        return self.sources.now()
    }

    private func shutCapture(isPending: Bool = false) {
        let stream = self.lock.withLock {
            defer {
                self.gate.openCapture = nil
                self.gate.stream = nil
                self.gate.arrived = nil
                if isPending { self.gate.pendingStops += 1 }
            }
            return self.gate.stream
        }
        if let stream { Self.stop(stream) }
    }

    /// Neither the main thread nor the closing of the file waits for the system's capture.
    private static func stop(_ stream: any MeetingVideoCaptureStream) {
        DispatchQueue.global(qos: .utility).async { stream.stop() }
    }

    // MARK: - Capture

    private func start(in directory: URL?) {
        guard !self.isOver, self.file == nil else { return }
        guard let directory else { return self.end(.failedForGood, at: self.sources.now()) }
        self.spaceCheckedAt = self.sources.now()
        guard let free = self.sources.freeBytes(directory), MeetingVideoStoragePolicy.canStart(freeBytes: free) else {
            return self.end(.notEnoughSpace, at: self.sources.now())
        }
        let file = MeetingVideoFile(sessionDirectory: directory, write: self.sources.write)
        self.directory = directory
        self.file = file
        self.encoder = MeetingVideoEncoder(makeSession: self.sources.makeEncoderSession) { [weak self] result in
            self?.receive(result, into: file)
        }
        self.show(.init(absence: .windowNotFound))
        self.step()
    }

    private func open(_ source: MeetingVideoSource, at now: CMTime) {
        self.captureCount += 1
        let id = self.captureCount
        self.isCapturing = true
        self.capturingSince = now
        self.hasWritten = false
        self.retryAt = nil
        self.admission.start(at: now)
        self.lock.withLock {
            self.gate.encodedCapture = id
            if self.gate.pendingStops == 0 { self.gate.openCapture = id }
        }
        do {
            let stream = try self.sources.openCapture(source) { [weak self] event in self?.receive(event, from: id) }
            let isWanted = self.lock.withLock {
                guard self.gate.openCapture == id else { return false }
                self.gate.stream = stream
                return true
            }
            if !isWanted { Self.stop(stream) }
        } catch {
            self.fail(.captureFailed, code: (error as NSError).code)
        }
    }

    private func receive(_ event: MeetingVideoCaptureEvent, from id: Int) {
        switch event {
        case let .picture(picture, capturedAt):
            let isFirst = self.lock.withLock {
                guard self.gate.openCapture == id else { return false }
                defer { self.gate.arrived = (picture, capturedAt) }
                return self.gate.arrived == nil
            }
            if isFirst { self.queue.async { self.takeArrived() } }
        case .started:
            self.queue.async {
                // After a failure only a written picture shows that recording works again.
                guard self.isCapturing, self.captureCount == id, self.status?.absence != .failed else { return }
                self.show(.init(absence: self.diskRefusal?.isShown == true ? .failed : nil))
            }
        case let .failed(code):
            self.queue.async {
                guard !self.isOver, self.captureCount == id else { return }
                if let absence = MeetingVideoCapture.finalAbsence(code: code) {
                    self.end(absence, at: self.sources.now())
                } else {
                    self.fail(.captureFailed, code: code)
                    self.step()
                }
            }
        }
    }

    private func takeArrived() {
        let arrived = self.lock.withLock {
            defer { self.gate.arrived = nil }
            return self.gate.arrived
        }
        guard let arrived, self.isCapturing, let directory = self.directory else { return }
        let now = self.sources.now()
        if now - self.spaceCheckedAt >= MeetingVideoStoragePolicy.checkInterval {
            self.spaceCheckedAt = now
            guard let free = self.sources.freeBytes(directory), MeetingVideoStoragePolicy.canContinue(freeBytes: free) else {
                return self.end(.notEnoughSpace, at: now)
            }
        }
        // The first picture of a still window can be older than its capture. The capture is new, so it shows the window as it is now.
        self.admission.add(arrived.picture, capturedAt: max(arrived.capturedAt, self.capturingSince), now: now)
        self.step()
    }

    // MARK: - Work that is due

    private func step() {
        let now = self.sources.now()
        guard !self.isOver, self.lock.withLock({ self.gate.pendingStops == 0 }) else { return self.cancelWake() }
        if !self.isCapturing, !self.isPaused, self.file != nil, let source = self.source, self.retryAt.map({ $0 <= now }) ?? true {
            self.open(source, at: now)
        }
        for admitted in self.admission.release(at: now) where self.isCapturing {
            self.compress(admitted.picture, at: admitted.time, now: now)
        }
        if let settleAt = self.settleAt, settleAt <= now { self.settle(at: now) }
        self.scheduleWake()
    }

    /// The only delayed call. There is none while nothing waits for it.
    private func scheduleWake() {
        guard let next = [self.admission.nextRelease, self.settleAt, self.retryAt].compactMap({ $0 }).min() else {
            return self.cancelWake()
        }
        guard self.wake?.at != next else { return }
        self.cancelWake()
        let seconds = max(0, (next - self.sources.now()).seconds)
        self.wake = (next, self.sources.after(seconds, self.queue) { [weak self] in
            self?.wake = nil
            self?.step()
        })
    }

    private func cancelWake() {
        self.wake?.cancel()
        self.wake = nil
    }

    private func compress(_ picture: CVPixelBuffer, at time: CMTime, now: CMTime) {
        guard let encoder = self.encoder else { return }
        self.lastPicture = picture
        do {
            self.lastPictureIsLost = try !encoder.encode(picture, at: time)
            if !self.lastPictureIsLost { self.compressedTime = time }
            self.settleAt = now + (self.refusals == 0 ? Self.settlingTime : Self.time(Self.retryDelay(attempt: self.refusals)))
        } catch {
            self.fail(.encodingFailed, code: Self.code(error))
        }
    }

    /// The picture has stood still for a while. Nothing else writes its fragment, or repeats it if it did not reach the file.
    private func settle(at now: CMTime) {
        self.settleAt = nil
        if self.lastPictureIsLost || self.writtenTime != self.compressedTime {
            guard let picture = self.lastPicture, self.admission.waitingCount == 0 else { return }
            self.refusals += 1
            return self.compress(picture, at: self.admission.settle(at: now), now: now)
        }
        do {
            guard let status = try self.file?.flush(at: self.admission.settle(at: now)) else { return }
            self.noteDisk(status)
            guard status.diskError != nil else { return self.showWritten() }
            self.refusals += 1
            self.settleAt = now + Self.time(Self.retryDelay(attempt: self.refusals))
        } catch {
            self.handleFileFailure(error, isCurrent: true)
        }
    }

    // MARK: - Compressed pictures

    /// On the encoder's thread, so that `finish` of the encoder returns after the last frame is in the file.
    private func receive(_ result: Result<MeetingVideoFile.Frame, MeetingVideoEncoder.Failure>, into file: MeetingVideoFile) {
        let (capture, isAbandoned) = self.lock.withLock { (self.gate.encodedCapture, self.gate.isAbandoned) }
        guard !isAbandoned else { return }
        switch result {
        case let .success(frame):
            do {
                let status = try file.append(frame)
                self.queue.async { self.didWrite(frame.time, status, of: capture) }
            } catch {
                self.queue.async {
                    self.handleFileFailure(error, isCurrent: self.captureCount == capture)
                    self.step()
                }
            }
        case let .failure(error):
            self.queue.async {
                guard self.captureCount == capture else { return }
                self.fail(.encodingFailed, code: Self.code(error))
                self.step()
            }
        }
    }

    private func didWrite(_ time: CMTime, _ status: MeetingVideoFile.Status, of capture: Int) {
        guard self.isCapturing, self.captureCount == capture else { return }
        self.noteDisk(status)
        guard !status.needsKeyFrame else {
            self.encoder?.requestKeyFrame()
            self.lastPictureIsLost = true
            return
        }
        self.writtenTime = time
        guard status.diskError == nil else { return }
        self.hasWritten = true
        if self.refusals > 0 {
            self.refusals = 0
            self.settleAt = self.sources.now() + Self.settlingTime
            self.scheduleWake()
        }
        self.showWritten()
    }

    private func showWritten() {
        if self.status?.absence == .failed { self.show(.init()) }
    }

    private func noteDisk(_ status: MeetingVideoFile.Status) {
        guard let error = status.diskError else { return self.diskRefusal = nil }
        let now = self.sources.now(), refusal = self.diskRefusal ?? (now, false)
        self.diskRefusal = refusal
        guard self.source != nil, !refusal.isShown, status.needsKeyFrame || now - refusal.since >= Self.longestQuietRefusal else { return }
        self.diskRefusal?.isShown = true
        self.log("disk", Int(error))
        self.show(.init(absence: .failed))
    }

    // MARK: - Ends

    private func handleFileFailure(_ error: any Error, isCurrent: Bool) {
        guard !self.isOver else { return }
        switch error as? MeetingVideoFile.Failure {
        // The person has deleted the sound or the meeting, or the place is taken: nothing is created again.
        case .removed, .cannotOpen(ENOENT), .cannotOpen(ENOTDIR), .cannotOpen(EEXIST):
            self.log("file", Self.code(error))
            self.end(.failedForGood, at: self.sources.now())
        default:
            if isCurrent { self.fail(.diskBehind, code: Self.code(error)) }
        }
    }

    private func fail(_ reason: MeetingVideoFile.Interruption, code: Int) {
        guard !self.isOver, self.isCapturing else { return }
        let now = self.sources.now()
        // One picture before every failure is not success: retries would never slow down.
        if self.hasWritten, now - self.capturingSince >= Self.time(Self.longestRetryDelay) { self.failures = 0 }
        self.failures += 1
        let delay = Self.retryDelay(attempt: self.failures)
        self.retryAt = now + Self.time(delay)
        self.log(reason.rawValue, code, retry: delay)
        self.diskRefusal = nil
        self.stopCapture(reason, at: now)
        if !self.isOver { self.show(.init(absence: .failed)) }
    }

    private func stopCapture(_ reason: MeetingVideoFile.Interruption, at time: CMTime) {
        if reason == .paused || reason == .sourceUnavailable { self.retryAt = nil }
        guard self.isCapturing else { return }
        let stoppedAt = self.release(at: time)
        do {
            guard let status = try self.file?.interrupt(reason, at: stoppedAt) else { return }
            let wasRefusalShown = self.diskRefusal?.isShown == true
            self.noteDisk(status)
            guard status.diskError != nil else { return wasRefusalShown ? self.showWritten() : () }
            // After a failure the next capture writes what waits.
            guard self.retryAt == nil else { return }
            self.refusals = 1
            self.settleAt = self.sources.now() + Self.time(Self.retryDelay(attempt: self.refusals))
        } catch {
            self.handleFileFailure(error, isCurrent: false)
        }
    }

    /// Lets the capture and the system's encoder go. Returns until when the last picture stands.
    private func release(at time: CMTime) -> CMTime {
        self.isCapturing = false
        self.shutCapture()
        self.lastPicture = nil
        self.lastPictureIsLost = false
        self.compressedTime = nil
        self.writtenTime = nil
        self.refusals = 0
        self.settleAt = nil
        if self.diskRefusal?.isShown == false { self.diskRefusal = nil }
        let stoppedAt = self.admission.stop(at: time)
        do { try self.encoder?.finish() } catch { self.log("finish", Self.code(error)) }
        return stoppedAt
    }

    private func end(_ absence: MeetingVideoAbsence?, at time: CMTime) {
        guard !self.isOver else { return }
        self.isOver = true
        self.retryAt = nil
        self.cancelWake()
        let stoppedAt = self.release(at: time)
        self.encoder = nil
        self.closeFile(absence, at: stoppedAt)
    }

    private func closeFile(_ absence: MeetingVideoAbsence?, at time: CMTime, retry: Int = 0) {
        do {
            // Nothing is written any more into a profile that may be left already.
            if !self.lock.withLock({ self.gate.isAbandoned }) { try self.file?.close(at: time) }
        } catch {
            if case MeetingVideoFile.Failure.writeFailed = error, retry < Self.closingRetries {
                let delay = Self.retryDelay(attempt: retry)
                self.log("close", Self.code(error), retry: delay)
                self.show(.init(absence: absence, isOver: true))
                _ = self.sources.after(delay, self.queue) { self.closeFile(absence, at: time, retry: retry + 1) }
                return
            }
            self.log("close", Self.code(error))
        }
        self.file = nil
        self.lock.withLock { self.gate.isClosed = true }
        self.show(.init(absence: absence, isOver: true, isClosed: true))
        self.resumeWaiting()
    }

    private func show(_ status: Status) {
        guard self.status != status else { return }
        self.status = status
        self.report(self, status)
    }

    // MARK: - Log

    private func log(_ area: String, _ code: Int, retry: Double? = nil) {
        let retry = retry.map { " retrySeconds=\(Int($0))" } ?? ""
        DebugLogger.shared.warning("Meeting video failure area=\(area) code=\(code)\(retry)", source: "MeetingVideo")
    }

    private static func code(_ error: any Error) -> Int {
        switch error {
        case let MeetingVideoEncoder.Failure.cannotStart(status), let MeetingVideoEncoder.Failure.frameFailed(status): Int(status)
        case let MeetingVideoFile.Failure.cannotOpen(number), let MeetingVideoFile.Failure.writeFailed(number): Int(number)
        default: (error as NSError).code
        }
    }

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 1000) }
}
