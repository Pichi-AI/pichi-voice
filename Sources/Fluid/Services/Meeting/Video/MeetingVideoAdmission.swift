import CoreMedia

/// Decides which captured pictures are recorded, and at what time.
///
/// A picture waits until the right source is known to have been there for `margin` before and after it.
/// All times are on the host clock. It belongs to one queue and starts nothing by itself: the caller
/// comes back with `release` at `nextRelease`.
nonisolated struct MeetingVideoAdmission<Picture> {
    struct Admitted {
        var picture: Picture
        var time: CMTime
    }

    static var margin: CMTime { CMTime(value: 1, timescale: 2) }
    static var maximumWaiting: Int { 4 }
    /// More than one tick of `MeetingVideoFile`, so times stay apart after rounding.
    private static var step: CMTime { CMTime(value: 1, timescale: 1000) }

    private var waiting: [(picture: Picture, capturedAt: CMTime)] = []
    private var validSince: CMTime?
    private var lostAt = CMTime.zero
    private var newestCapture: CMTime?
    /// No picture gets an earlier time: this much was released already or promised by `settle` and `stop`.
    private var earliestTime = CMTime.zero

    var waitingCount: Int { self.waiting.count }

    /// Nil when nothing waits: no call is needed then.
    var nextRelease: CMTime? { self.waiting.first.map { $0.capturedAt + Self.margin } }

    /// The capture of the right window begins or the pause ends. Without `stop` before it, it counts as a new source too.
    mutating func start(at time: CMTime) {
        self.waiting = []
        self.validSince = time.isNumeric ? max(time, self.lostAt) : nil
    }

    /// A pause, a lost source or the end. What waits is dropped for good. Returns the time for `interrupt` or `close` of the file.
    @discardableResult
    mutating func stop(at time: CMTime) -> CMTime {
        self.waiting = []
        self.validSince = nil
        if time.isNumeric {
            self.lostAt = max(self.lostAt, time)
            self.earliestTime = max(self.earliestTime, time)
        }
        return self.earliestTime
    }

    mutating func add(_ picture: Picture, capturedAt time: CMTime, now: CMTime) {
        guard let validSince = self.validSince, now.isNumeric, time >= validSince, time <= now + Self.margin else { return }
        if let newest = self.newestCapture, time <= newest { return }
        self.newestCapture = time
        if let last = self.waiting.last, last.capturedAt < self.earliest(validSince) || self.waiting.count == Self.maximumWaiting {
            self.waiting.removeLast()
        }
        self.waiting.append((picture, time))
    }

    mutating func release(at now: CMTime) -> [Admitted] {
        guard let validSince = self.validSince, now.isNumeric else { return [] }
        var admitted: [Admitted] = []
        while let next = self.nextRelease, next <= now {
            let (picture, capturedAt) = self.waiting.removeFirst()
            // A still window sends one picture right after the start and then nothing: it is shown from the first safe moment.
            let time = max(capturedAt, self.earliest(validSince))
            admitted.append(.init(picture: picture, time: time))
            self.earliestTime = time + Self.step
        }
        return admitted
    }

    /// Until when the last released picture surely stands, for `flush` of the file. Later pictures get no earlier time.
    mutating func settle(at now: CMTime) -> CMTime {
        guard let validSince = self.validSince, now.isNumeric else { return self.earliestTime }
        var time = now - Self.margin
        if let next = self.waiting.first { time = min(time, max(next.capturedAt, self.earliest(validSince))) }
        self.earliestTime = max(self.earliestTime, time)
        return self.earliestTime
    }

    private func earliest(_ validSince: CMTime) -> CMTime { max(validSince + Self.margin, self.earliestTime) }
}
