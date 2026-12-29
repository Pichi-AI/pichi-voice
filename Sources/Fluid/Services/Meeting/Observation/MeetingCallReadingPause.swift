#if os(macOS)
import Foundation

final nonisolated class MeetingCallReadingPause: @unchecked Sendable {
    struct Period: Equatable, Sendable {
        let number: Int
        let resumedAt: TimeInterval?
    }

    static let shared = MeetingCallReadingPause()

    private let lock = NSLock()
    private var number = 0
    private var period: Period? = Period(number: 0, resumedAt: nil)

    var current: Period? { self.lock.withLock { self.period } }

    func setPaused(_ paused: Bool, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.lock.withLock {
            if paused {
                self.period = nil
            } else if self.period == nil {
                self.begin(resumedAt: time)
            }
        }
    }

    func reset() { self.lock.withLock { self.begin(resumedAt: nil) } }

    private func begin(resumedAt: TimeInterval?) {
        self.number += 1
        self.period = Period(number: self.number, resumedAt: resumedAt)
    }
}
#endif
