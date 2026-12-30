import CoreGraphics
import CoreMedia

/// Lets out only pictures of the call page. The title and the address change before the picture does, both when the user
/// leaves the tab and when they come back, so a picture waits until the page has been there for a while around it.
/// Any doubt loses the pictures: the movie repeats its last one for as long as another tab stays open.
nonisolated struct MeetingVideoPageGate<Picture> {
    typealias Waiting = (picture: Picture, capturedAt: CMTime)

    enum Decision {
        case wait
        /// The pictures are dropped. The capture has to be opened anew, a still page sends its picture only once.
        case lost
        case release([Waiting])
    }

    struct Place: Equatable {
        let windowSize: CGSize
        let area: CGRect
        var isInside: Bool {
            self.area.width > 0 && self.area.height > 0
                && CGRect(origin: .zero, size: self.windowSize).insetBy(dx: -1, dy: -1).contains(self.area)
        }
    }

    /// On both sides of a picture, in seconds.
    static var margin: Double { 0.5 }
    static var longestAnswer: Double { 0.1 }
    static var longestSilence: Double { 0.5 }
    /// Without waiting pictures. The first of them asks for a check at once.
    static var longestRest: Double { 2.5 }
    static var capacity: Int { 4 }

    private var place: Place?
    /// The page has been seen without a doubt from here to the last check.
    private var since: CMTime?
    private var lastCheck: CMTime?
    private var shiftedSince: CMTime?
    private var changes: (first: CMTime, last: CMTime)?
    private var lastTitle: CMTime?
    private var hasTwoTitles = false
    private var waiting: [Waiting] = []

    var isWaiting: Bool { !self.waiting.isEmpty }

    /// Where to capture the page. Nil until it has been there long enough.
    var readyPlace: Place? {
        guard let since = self.since, let last = self.lastCheck, self.shiftedSince == nil,
              (last - since).seconds >= Self.margin else { return nil }
        return self.place
    }

    /// When full, the newest gives way: the oldest is let out first, and the last one may be a slide that stays.
    mutating func hold(_ picture: Picture, at time: CMTime) {
        if self.waiting.count >= Self.capacity { self.waiting.removeLast() }
        self.waiting.append((picture, time))
    }

    /// Two new titles in a row can be another tab that was opened and left before a check of it began.
    mutating func noteChange(at time: CMTime, isTitle: Bool) {
        if isTitle {
            if let lastTitle, (time - lastTitle).seconds < Self.margin { self.hasTwoTitles = true }
            self.lastTitle = time
        }
        self.changes = (self.changes?.first ?? time, time)
    }

    mutating func accept(_ check: MeetingCallPageCheck) -> Decision {
        let begunAt = check.begunAt
        guard case let .shown(windowSize, area) = check.reading else {
            if check.reading == .unanswered, !self.isSilent(at: begunAt) { return .wait }
            self.begin(nil, check)
            return .lost
        }
        let place = Place(windowSize: windowSize, area: area)
        guard let known = self.place, known.windowSize == windowSize, known.area.size == area.size else {
            let isNew = self.place == nil && !self.isWaiting
            self.begin(place, check)
            return isNew ? .wait : .lost
        }
        if self.isSilent(at: begunAt) || self.hasMissedChange(at: begunAt) {
            let isHarmless = place == known && !self.isWaiting
            self.begin(place, check)
            return isHarmless ? .wait : .lost
        }
        self.lastCheck = begunAt
        self.answerChanges(at: begunAt)
        // The window and the page are read one after the other, so a window that is being moved seems to shift its page.
        guard place == known else {
            let shiftedSince = self.shiftedSince ?? begunAt
            self.shiftedSince = shiftedSince
            guard (begunAt - shiftedSince).seconds >= Self.margin else { return .wait }
            self.begin(place, check)
            return .lost
        }
        self.shiftedSince = nil
        guard let since = self.since, let first = self.waiting.first else { return .wait }
        guard (first.capturedAt - since).seconds >= Self.margin else {
            self.begin(place, check)
            return .lost
        }
        let released = Array(self.waiting.prefix { (begunAt - $0.capturedAt).seconds >= Self.margin })
        guard !released.isEmpty else { return .wait }
        self.waiting.removeFirst(released.count)
        return .release(released)
    }

    private func isSilent(at time: CMTime) -> Bool {
        guard let last = self.lastCheck else { return false }
        if (time - last).seconds > Self.longestRest { return true }
        return self.waiting.first.map { (time - max(last, $0.capturedAt)).seconds > Self.longestSilence } ?? false
    }

    private func hasMissedChange(at time: CMTime) -> Bool {
        guard let first = self.changes?.first, time >= first else { return false }
        return self.hasTwoTitles || (time - first).seconds > Self.longestAnswer
    }

    private mutating func answerChanges(at time: CMTime) {
        guard let changes = self.changes, time >= changes.first else { return }
        self.changes = time >= changes.last ? nil : (changes.last, changes.last)
        self.hasTwoTitles = false
    }

    private mutating func begin(_ place: Place?, _ check: MeetingCallPageCheck) {
        let isUsable = place?.isInside == true
        self.place = isUsable ? place : nil
        self.since = isUsable ? check.endedAt : nil
        self.lastCheck = isUsable ? check.begunAt : nil
        self.shiftedSince = nil
        self.waiting = []
        self.answerChanges(at: check.begunAt)
    }
}
