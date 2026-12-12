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
        case let .paused(reason, gate):
            switch reason {
            case .userRequested, .profileTransition, .uncertainDelivery,
                 .retryBudgetExhausted, .retryAfterBeyondBudget, .transportUnavailable: gate.admits(now: now) ? .retry : nil
            // Review pauses and storage are not retried.
            default: nil
            }
        case .accepted, .acceptedNeedsReview: .reconcile
        case .localOnly, .waitingForSource, .withheld, .sending, .conflict: nil
        }
    }
}
