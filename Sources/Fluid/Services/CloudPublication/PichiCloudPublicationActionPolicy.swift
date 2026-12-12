import Foundation

nonisolated enum PichiCloudPublicationRecordingAction: Equatable, Sendable { case send, retry, reconcile }

/// The one recording action table of desktop and mobile. Typed decisions only; copy never
/// selects behavior. Retry is offered only while the record's explicit-retry gate, the same
/// one the outbox store checks, admits it, so neither platform shows a button the store rejects.
nonisolated enum PichiCloudPublicationActionPolicy {
    static func action(for status: PichiCloudPublicationStatus, now: Date = Date()) -> PichiCloudPublicationRecordingAction? {
        switch status {
        case .queued: .send
        case let .retryScheduled(_, gate): gate.admits(now: now) ? .retry : nil
        case let .paused(reason, gate): Self.retries(reason) && gate.admits(now: now) ? .retry : nil
        case .accepted, .acceptedNeedsReview: .reconcile
        case .localOnly, .waitingForSource, .withheld, .sending, .conflict: nil
        }
    }

    /// Every pause reason is decided here on purpose, with no default: a new reason does not
    /// compile until someone decides whether pressing Retry may resolve it.
    static func retries(_ reason: PichiPublicationPauseReason) -> Bool {
        switch reason {
        case .userRequested, .profileTransition, .uncertainDelivery,
             .retryBudgetExhausted, .retryAfterBeyondBudget, .transportUnavailable: true
        // Reviews, a rejected or conflicting source and storage need more than another attempt.
        case .authenticationRequired, .accountReview, .permissionReview, .receiptReview,
             .validationRejected, .sourceConflict, .storageUnavailable: false
        }
    }
}
