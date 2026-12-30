import Combine
import Foundation

nonisolated enum MeetingModelResidencyError: LocalizedError {
    case busy
    case staleGrant
    case terminating
    case unsupportedProvider

    var errorDescription: String? {
        switch self {
        case .busy: return AppLocalization.text("Models are busy. Wait for the current model operation to finish.")
        case .staleGrant: return AppLocalization.text("This model operation no longer owns meeting processing.")
        case .terminating: return AppLocalization.text("The app is shutting down.")
        case .unsupportedProvider: return AppLocalization.text("This Fluid provider needs an update before meeting model switching can run.")
        }
    }
}

nonisolated struct MeetingResidentModel: Equatable {
    let id: String
    let configuration: String
}

@MainActor
struct MeetingModelParticipant {
    let owner: String
    let snapshot: () async throws -> MeetingResidentModel?
    let suspend: () async throws -> Void
    let restore: (MeetingResidentModel) async throws -> Void
    var finish: () async -> Void = {}
}

nonisolated struct MeetingModelGrant {
    let attempt: UUID
    let generation: UUID
    let owner: String
    let modelID: String
}

nonisolated enum MeetingModelContext {
    @TaskLocal static var grant: MeetingModelGrant?
    /// Pichi: the meeting's result does not wait while models unloaded for it load again.
    @TaskLocal static var deliversResultFirst = false
}

/// Admission and restoration have one owner. Snapshots contain values, never model references.
@MainActor
final class MeetingModelResidencyCoordinator {
    static let shared = MeetingModelResidencyCoordinator()

    enum Phase: String {
        case normal, suspending, transcription, summary, cleaning, restoring, terminating
    }

    private(set) var phase: Phase = .normal
    private(set) var restorationErrors: [String] = []
    private var attempt: UUID?
    private var generation = UUID()
    private var operations: [UUID: String] = [:]
    private var vetoedOwners: Set<String> = []
    /// Owners that keep normal admission during the current attempt because it never unloads them.
    private var exemptOwners: Set<String> = []
    private var terminating = false
    private struct IdlePreparation {
        let token: MeetingIdlePreparationToken
        let identity: String
        let adopt: () -> MeetingIdlePreparedResourceClaim?
        let retire: () async -> Void
    }
    private var idlePreparation: IdlePreparation?
    private var idleDrain: Task<Void, Never>?
    private var priorityAdmissions = 0
    /// Pichi: models still loading again after a result was delivered.
    private var restoration: Task<Void, Never>?
    /// Native resource operations use executable admission. Foreground readiness observes
    /// their completion to retry once, without a timer or feedback from idle loads themselves.
    let ordinaryOperationEvents = PassthroughSubject<Void, Never>()
    var hasOrdinaryOperations: Bool {
        !self.operations.isEmpty || self.priorityAdmissions > 0
    }

    var isExclusive: Bool {
        self.attempt != nil || self.terminating
    }

    func isExclusive(for owner: String) -> Bool {
        self.terminating || (self.attempt != nil && !self.exemptOwners.contains(owner))
    }

    var warmupGeneration: UUID? {
        self.isExclusive ? nil : self.generation
    }

    func canRunWarmup(_ generation: UUID?) -> Bool {
        generation != nil && generation == self.warmupGeneration
    }

    func warmupGeneration(for owner: String) -> UUID? {
        self.isExclusive(for: owner) ? nil : self.generation
    }

    func canRunWarmup(_ generation: UUID?, for owner: String) -> Bool {
        generation != nil && generation == self.warmupGeneration(for: owner)
    }

    func beginOperation(owner: String, modelID: String) throws -> UUID {
        guard !self.terminating else { throw MeetingModelResidencyError.terminating }
        guard self.idlePreparation == nil, self.idleDrain == nil else { throw MeetingModelResidencyError.busy }
        if let attempt, !self.exemptOwners.contains(owner) {
            guard self.phase == .restoring || (self.phase == .transcription && owner == "speech"),
                  let grant = MeetingModelContext.grant,
                  grant.attempt == attempt, grant.generation == self.generation, grant.owner == owner, grant.modelID == modelID,
                  !self.vetoedOwners.contains(owner)
            else { throw MeetingModelResidencyError.busy }
        } else if let grant = MeetingModelContext.grant, grant.attempt != self.attempt {
            throw MeetingModelResidencyError.staleGrant
        }
        let token = UUID()
        self.operations[token] = owner
        self.ordinaryOperationEvents.send()
        return token
    }

    func endOperation(_ token: UUID) {
        if self.operations.removeValue(forKey: token) != nil { self.ordinaryOperationEvents.send() }
    }

    /// Pichi: the handback of the microphone and the next model work wait here instead of the result.
    /// The restoration itself carries a grant and never waits for itself.
    func joinRestoration() async {
        guard MeetingModelContext.grant == nil else { return }
        while let restoration { await restoration.value }
    }

    func beginIdlePreparation(
        token: MeetingIdlePreparationToken,
        identity: String,
        adopt: @escaping () -> MeetingIdlePreparedResourceClaim?,
        retire: @escaping () async -> Void
    ) throws {
        guard !self.terminating, self.attempt == nil, self.operations.isEmpty, self.priorityAdmissions == 0, MeetingModelContext.grant == nil,
              self.idlePreparation == nil, self.idleDrain == nil else { throw MeetingModelResidencyError.busy }
        self.idlePreparation = .init(token: token, identity: identity, adopt: adopt, retire: retire)
    }

    func endIdlePreparation(_ token: MeetingIdlePreparationToken) {
        if self.idlePreparation?.token == token { self.idlePreparation = nil }
    }

    func retireIdlePreparation() async {
        if let idleDrain { await idleDrain.value; return }
        guard let selected = idlePreparation else { return }
        self.idlePreparation = nil
        let task = Task { @MainActor in await selected.retire() }
        idleDrain = task
        await task.value
        idleDrain = nil
    }

    /// Real service entry points use this admission. Native idle calls are joined before
    /// the unchanged ordinary busy/grant checks run; no user retry is required for warmup.
    func beginOperationRetiringIdle(owner: String, modelID: String) async throws -> UUID {
        self.priorityAdmissions += 1
        defer { priorityAdmissions -= 1; ordinaryOperationEvents.send() }
        await self.retireIdlePreparation()
        await self.joinRestoration()
        try Task.checkCancellation()
        return try self.beginOperation(owner: owner, modelID: modelID)
    }

    func vetoOrBeginOperationRetiringIdle(owner: String, modelID: String, vetoDuringMeeting: Bool) async throws -> UUID? {
        self.priorityAdmissions += 1
        defer { priorityAdmissions -= 1; ordinaryOperationEvents.send() }
        await self.retireIdlePreparation()
        return try self.vetoOrBeginOperation(owner: owner, modelID: modelID, vetoDuringMeeting: vetoDuringMeeting)
    }

    /// Decide whether an unload belongs to the meeting or ordinary work in one actor turn.
    /// Separate checks allow a meeting to start between checking exclusivity and admission.
    func vetoOrBeginOperation(owner: String, modelID: String, vetoDuringMeeting: Bool) throws -> UUID? {
        if self.isExclusive(for: owner) {
            if vetoDuringMeeting { self.vetoRestoration(owner: owner) }
            return nil
        }
        return try self.beginOperation(owner: owner, modelID: modelID)
    }

    /// Background enrollment may hold a second ASR model outside the transcription executor.
    /// Keep admission until the actual model call returns, even when its caller is cancelled.
    func withBackgroundOperation<T>(owner: String, modelID: String, work: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let token: UUID
        do { token = try await self.beginOperationRetiringIdle(owner: owner, modelID: modelID) } catch { throw CancellationError() } // Optional background work must remain retryable.
        defer { self.endOperation(token) }
        let result = try await work()
        try Task.checkCancellation()
        return result
    }

    /// Explicit unload/disable may remove restoration eligibility, never add a new model.
    func vetoRestoration(owner: String) {
        if self.attempt != nil { self.vetoedOwners.insert(owner) }
    }

    func beginTermination() {
        self.terminating = true
        self.phase = .terminating
    }

    nonisolated static func ordinary<T: Sendable>(
        owner: String, modelID: String, work: () async throws -> T
    ) async throws -> T {
        let token = try await self.shared.beginOperationRetiringIdle(owner: owner, modelID: modelID)
        do {
            let value = try await work()
            await self.shared.endOperation(token)
            return value
        } catch {
            await self.shared.endOperation(token)
            throw error
        }
    }

    /// Compatibility backend uses the selected speech provider inside the exclusive meeting scope.
    /// This capability never admits Fluid models or ordinary warmups from another task.
    func withLegacySpeechModel<T>(modelID: String, work: () async throws -> T) async throws -> T {
        guard let attempt, self.phase == .transcription else { throw MeetingModelResidencyError.staleGrant }
        let grant = MeetingModelGrant(attempt: attempt, generation: self.generation, owner: "speech", modelID: modelID)
        return try await MeetingModelContext.$grant.withValue(grant, operation: work)
    }

    func markSummary() throws {
        guard self.attempt != nil, self.phase == .transcription else { throw MeetingModelResidencyError.staleGrant }
        self.phase = .summary
    }

    /// `exemptOwners` keep running and loading their models throughout; they must not be participants.
    func withExclusive<T>(
        attemptID: UUID, participants: [MeetingModelParticipant], exemptOwners: Set<String> = [],
        acceptsCompletedCancellation: (T) -> Bool = { _ in false }, work: () async throws -> T
    ) async throws -> T {
        try await self.withExclusive(
            attemptID: attemptID,
            participants: participants,
            exemptOwners: exemptOwners,
            idleResourceIdentity: nil,
            acceptsCompletedCancellation: acceptsCompletedCancellation
        ) { _ in try await work() }
    }

    func withExclusive<T>(
        attemptID: UUID, participants: [MeetingModelParticipant], exemptOwners: Set<String> = [], idleResourceIdentity: String?,
        acceptsCompletedCancellation: (T) -> Bool = { _ in false },
        work: (MeetingIdlePreparedResourceClaim?) async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard !self.terminating else { throw MeetingModelResidencyError.terminating }
        let owners = Set(participants.map(\.owner))
        guard owners.count == participants.count, owners.isDisjoint(with: exemptOwners) else { throw MeetingModelResidencyError.busy }
        self.priorityAdmissions += 1
        defer { priorityAdmissions -= 1 }
        await self.joinRestoration()
        var prepared: MeetingIdlePreparedResourceClaim?
        if let identity = idleResourceIdentity, let idle = idlePreparation, idle.identity == identity,
           attempt == nil, operations.isEmpty, idleDrain == nil {
            // Transfer and close ordinary admission in this same actor turn. There is no
            // suspended gap in which Settings/dictation can retire an adopted resource.
            if let claim = idle.adopt() {
                prepared = claim
                self.idlePreparation = nil
            } else {
                // Foreground retirement may already have removed the owner's slot while
                // its native cleanup is still running. A missing claim is not readiness.
                await self.retireIdlePreparation()
            }
        } else {
            await self.retireIdlePreparation()
        }
        do {
            try Task.checkCancellation()
            guard !self.terminating else { throw MeetingModelResidencyError.terminating }
            // Work in flight for an exempt owner does not block this attempt; any other owner's does.
            guard self.attempt == nil, self.operations.values.allSatisfy({ exemptOwners.contains($0) })
            else { throw MeetingModelResidencyError.busy }
        } catch {
            await prepared?.cleanup()
            throw error
        }
        self.generation = UUID()
        self.attempt = attemptID
        self.exemptOwners = exemptOwners
        self.phase = .suspending
        self.vetoedOwners.removeAll()
        self.restorationErrors.removeAll()
        var snapshots: [(MeetingModelParticipant, MeetingResidentModel)] = []
        var suspendedOwners: Set<String> = []
        do {
            // Close admission before any await, then snapshot everyone before unloading anyone.
            for participant in participants {
                if let snapshot = try await participant.snapshot() { snapshots.append((participant, snapshot)) }
                try Task.checkCancellation()
            }
            for participant in participants {
                suspendedOwners.insert(participant.owner)
                try await participant.suspend()
                try Task.checkCancellation()
                guard !self.terminating else { throw MeetingModelResidencyError.terminating }
            }
            self.phase = .transcription
            let value = try await work(prepared)
            if !acceptsCompletedCancellation(value) { try Task.checkCancellation() }
            await prepared?.cleanup()
            let suspended = snapshots.filter { suspendedOwners.contains($0.0.owner) }
            if MeetingModelContext.deliversResultFirst, !suspended.isEmpty {
                // The attempt stays closed to other work until its models are back.
                self.restoration = Task { @MainActor in
                    await self.finish(attemptID: attemptID, snapshots: suspended, participants: participants)
                    self.restoration = nil
                }
                return value
            }
            await self.finish(attemptID: attemptID, snapshots: suspended, participants: participants)
            return value
        } catch {
            await prepared?.cleanup()
            await self.finish(attemptID: attemptID, snapshots: snapshots.filter { suspendedOwners.contains($0.0.owner) }, participants: participants)
            throw error
        }
    }

    private func finish(attemptID: UUID, snapshots: [(MeetingModelParticipant, MeetingResidentModel)], participants: [MeetingModelParticipant]) async {
        guard self.attempt == attemptID else { return }
        self.phase = self.terminating ? .terminating : .cleaning
        // An unstructured joined task does not inherit the caller's cancelled status. Restoration
        // must run after a cancelled meeting, but never after termination has been requested.
        let cleanup = Task { @MainActor in
            for (participant, model) in snapshots {
                guard !self.terminating else { break }
                guard !self.vetoedOwners.contains(participant.owner) else { continue }
                self.phase = .restoring
                let grant = MeetingModelGrant(attempt: attemptID, generation: self.generation, owner: participant.owner, modelID: model.id)
                do {
                    try await MeetingModelContext.$grant.withValue(grant) {
                        try await participant.restore(model)
                    }
                    if self.vetoedOwners.contains(participant.owner) || self.terminating {
                        try await participant.suspend()
                    }
                } catch {
                    // A failed load may still own partial allocations. Drain them before another
                    // participant restores, and report the unloaded fallback without losing output.
                    try? await participant.suspend()
                    self.restorationErrors.append("\(participant.owner): \(error.localizedDescription)")
                    DebugLogger.shared.warning("Meeting saved; \(participant.owner) model could not reload: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))", source: "MeetingModelResidency")
                }
            }
        }
        await cleanup.value
        for participant in participants {
            await participant.finish()
        }
        guard self.attempt == attemptID else { return }
        self.attempt = nil
        self.exemptOwners.removeAll()
        self.vetoedOwners.removeAll()
        self.phase = self.terminating ? .terminating : .normal
    }
}
