import Foundation

nonisolated enum PichiCloudPublicationRecordingAction: Equatable, Sendable { case send, retry, reconcile }

/// The one recording action table of desktop and mobile. Typed decisions only; copy never
/// selects behavior. Retry is offered only where the outbox store admits an explicit retry,
/// so neither platform shows a button whose press the store rejects.
nonisolated enum PichiCloudPublicationActionPolicy {
    static func action(for status: PichiCloudPublicationStatus, now: Date = Date()) -> PichiCloudPublicationRecordingAction? {
        switch status {
        case .queued: .send
        case .retryScheduled: .retry
        case let .paused(reason):
            switch reason {
            case .userRequested, .profileTransition, .uncertainDelivery,
                 .retryBudgetExhausted, .transportUnavailable: .retry
            // Review pauses, storage and a server delay that needs review are not retried.
            default: nil
            }
        case let .serverRetryDelay(notBefore):
            PichiPublicationRetryPolicy.explicitRetryWindowIsOpen(notBefore: notBefore, now: now) ? .retry : nil
        case .accepted, .acceptedNeedsReview: .reconcile
        case .localOnly, .waitingForSource, .withheld, .sending, .conflict: nil
        }
    }
}
