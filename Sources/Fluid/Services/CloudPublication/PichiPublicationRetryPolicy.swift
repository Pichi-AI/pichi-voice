import Foundation

nonisolated enum PichiPublicationRetryAfter: Equatable, Sendable {
    case seconds(TimeInterval)
    case beyondAutomaticWindow
}

nonisolated enum PichiPublicationRetryPause: String, Codable, Sendable {
    case retryBudgetExhausted, retryAfterBeyondBudget
}

nonisolated enum PichiPublicationRetryDecision: Equatable, Sendable {
    case retry(afterSeconds: TimeInterval)
    case pause(PichiPublicationRetryPause)
}

/// When the outbox store admits an explicit retry of one record: never, or from one instant on.
/// The store guards explicitRetry with it and the shared action table offers Retry by it, so a
/// button is never shown for a retry the store rejects at that time.
nonisolated struct PichiPublicationExplicitRetryGate: Equatable, Sendable {
    /// nil: no explicit retry at any time (review, a lost source or the attempt ceiling).
    let opensAt: Date?

    static let never = Self(opensAt: nil)
    static let open = Self(opensAt: .distantPast)

    func admits(now: Date) -> Bool {
        guard let opensAt, now.timeIntervalSince1970.isFinite else { return false }
        return now >= opensAt
    }
}

/// No timers or hidden retries. The durable worker must persist the attempt count and
/// obey this decision for the same operation. Cancellation never enters this policy.
nonisolated enum PichiPublicationRetryPolicy {
    static let maximumAutomaticAttempts = 5
    static let maximumAutomaticDelay: TimeInterval = 3_600

    /// Account-context delivery remains queued across a long offline interval. Each
    /// request and delay is bounded; lack of connectivity cannot spend a finite burst
    /// budget and strand a protected source permanently after a few minutes.
    static func automaticContextDecision(afterAttempt attempt: Int,
        retryAfter: PichiPublicationRetryAfter?) -> PichiPublicationRetryDecision {
        guard attempt > 0 else { return .pause(.retryBudgetExhausted) }
        let backoff = min(60, 5 * pow(2, Double(min(10, attempt - 1))))
        switch retryAfter {
        case .beyondAutomaticWindow: return .pause(.retryAfterBeyondBudget)
        case .seconds(let delay):
            guard delay.isFinite, delay >= 0, delay <= maximumAutomaticDelay else { return .pause(.retryAfterBeyondBudget) }
            return .retry(afterSeconds: max(backoff, delay))
        case nil: return .retry(afterSeconds: backoff)
        }
    }

    static func decision(afterAttempt attempt: Int, retryAfter: PichiPublicationRetryAfter?) -> PichiPublicationRetryDecision {
        guard (1..<self.maximumAutomaticAttempts).contains(attempt) else { return .pause(.retryBudgetExhausted) }
        let backoff = 5 * pow(2, Double(attempt - 1))
        switch retryAfter {
        case .beyondAutomaticWindow: return .pause(.retryAfterBeyondBudget)
        case let .seconds(value):
            guard value.isFinite, value >= 0, value <= self.maximumAutomaticDelay else { return .pause(.retryAfterBeyondBudget) }
            return .retry(afterSeconds: max(backoff, value))
        case nil: return .retry(afterSeconds: backoff)
        }
    }

    static func parseRetryAfter(_ header: String?, now: Date) -> PichiPublicationRetryAfter? {
        guard let header, !header.isEmpty, now.timeIntervalSince1970.isFinite else { return nil }
        guard header.utf8.count <= 128 else { return .beyondAutomaticWindow }
        let value = header.trimmingCharacters(in: .whitespaces)
        let delay: TimeInterval
        if !value.isEmpty && value.utf8.allSatisfy({ (48...57).contains($0) }) {
            guard let parsed = Double(value), parsed.isFinite else { return .beyondAutomaticWindow }
            delay = parsed
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            formatter.isLenient = false
            guard let date = formatter.date(from: value), formatter.string(from: date) == value else { return nil }
            delay = max(0, date.timeIntervalSince(now))
        }
        // Retain a representable server deadline even when automatic delivery must
        // pause. Manual retry and a later login must obey the same lower bound.
        guard delay.isFinite, now.addingTimeInterval(delay) <= .distantFuture else { return .beyondAutomaticWindow }
        return .seconds(delay)
    }
}
