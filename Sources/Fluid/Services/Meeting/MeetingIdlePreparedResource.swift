import Foundation

/// An optional registered adapter can retain installed weights before a session exists.
/// The generic owner sees immutable identity and joined cleanup, never model-specific types.
nonisolated protocol MeetingIdlePreparedResource: Sendable {
    var configurationIdentity: String { get }
    func cleanup() async
}

nonisolated struct MeetingIdlePreparationToken: Equatable, Sendable { let id: UUID }

/// One-shot transfer of an idle preparation into an actual exclusive attempt. The loader
/// may still be running; callers join it only after microphone capture has been admitted.
@MainActor
final class MeetingIdlePreparedResourceClaim {
    let identity: String
    private let task: Task<(any MeetingIdlePreparedResource)?, Error>
    private var cleanupTask: Task<Void, Never>?

    init(identity: String, task: Task<(any MeetingIdlePreparedResource)?, Error>) {
        self.identity = identity; self.task = task
    }

    func resource() async throws -> (any MeetingIdlePreparedResource)? {
        guard cleanupTask == nil else { throw CancellationError() }
        let resource = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard cleanupTask == nil else { throw CancellationError() }
        if let resource, resource.configurationIdentity != identity { throw MeetingModelResidencyError.staleGrant }
        return resource
    }

    func cleanup() async {
        if let cleanupTask { await cleanupTask.value; return }
        let task = self.task
        task.cancel()
        let cleanup = Task {
            if let resource = try? await task.value { await resource.cleanup() }
        }
        cleanupTask = cleanup
        await cleanup.value
    }
}

/// A single installed-resource preparation slot. Its coordinator token closes idle
/// admission during a native load and while ready weights are parked. Real work either
/// atomically adopts its claim or cancels and joins it before ordinary admission.
@MainActor
final class MeetingIdlePreparedResourceOwner {
    private struct Slot {
        let token: MeetingIdlePreparationToken
        let claim: MeetingIdlePreparedResourceClaim
    }
    private let residency: MeetingModelResidencyCoordinator
    private var slot: Slot?
    private var draining: Task<Void, Never>?

    init(residency: MeetingModelResidencyCoordinator = .shared) { self.residency = residency }

    func prepare(identity: String,
                 load: @escaping @MainActor @Sendable () async throws -> (any MeetingIdlePreparedResource)?) async throws -> MeetingIdlePreparationToken? {
        try Task.checkCancellation()
        guard slot == nil, draining == nil else { return nil }
        let token = MeetingIdlePreparationToken(id: UUID())
        // The coordinator retains this owner while its token is parked. A disappearing
        // UI/pipeline cannot orphan native work behind a weak retirement callback.
        try residency.beginIdlePreparation(token: token, identity: identity,
            adopt: { self.take(token) }, retire: { await self.cancel(token) })
        let task = Task(priority: .utility) {
            try await MeetingModelContext.$grant.withValue(nil) { try await load() }
        }
        let claim = MeetingIdlePreparedResourceClaim(identity: identity, task: task)
        slot = Slot(token: token, claim: claim)
        do {
            let resource = try await withTaskCancellationHandler { try await task.value } onCancel: {
                Task { @MainActor in await self.cancel(token) }
            }
            try Task.checkCancellation()
            guard slot?.token == token else { return nil }
            guard resource?.configurationIdentity == identity else {
                await cancel(token)
                return nil
            }
            return token
        } catch {
            await cancel(token)
            throw error
        }
    }

    private func take(_ token: MeetingIdlePreparationToken) -> MeetingIdlePreparedResourceClaim? {
        guard slot?.token == token else { return nil }
        let claim = slot?.claim
        slot = nil
        return claim
    }

    func cancel(_ token: MeetingIdlePreparationToken) async {
        if let draining { await draining.value; return }
        guard slot?.token == token else { return }
        // swiftlint:disable:next force_unwrapping
        let claim = slot!.claim
        // Remove only the exact slot. Admission stays closed until its cleanup has joined.
        slot = nil
        let residency = self.residency
        let task = Task { @MainActor in
            await claim.cleanup()
            residency.endIdlePreparation(token)
        }
        draining = task
        await task.value
        draining = nil
    }
}
