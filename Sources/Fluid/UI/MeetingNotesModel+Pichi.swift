import Foundation

/// Pichi: a meeting's notes are identified by the meeting and the profile that owns it. Another
/// profile can hold a meeting with the same ID, and notes typed for one never save into the other.
nonisolated struct MeetingNotesID: Hashable {
    let sessionID: MeetingSessionID
    let owner: MeetingProfileOwnership

    init(_ session: MeetingSession) {
        self.sessionID = session.id
        self.owner = session.profileOwnership ?? .guest
    }

    /// The meeting ID alone spreads the keys; equality still compares the owner.
    func hash(into hasher: inout Hasher) { hasher.combine(self.sessionID) }
}

extension MeetingNotesModel {
    /// The parent's form, which names no profile: for tests and previews over a single store.
    convenience init(debounce: Duration = .seconds(1), retryDelay: Duration = .seconds(2), save: @escaping Save) {
        self.init(debounce: debounce, retryDelay: retryDelay) { id, text, _ in try await save(id, text) }
    }

    /// The meeting view's model. Each save names the profile that owned the meeting when its notes
    /// were typed, and the coordinator refuses it for another profile's meeting with the same ID.
    static func meetingView(coordinator: MeetingSessionCoordinator, historySnapshot: MeetingHistorySnapshot) -> MeetingNotesModel {
        MeetingNotesModel { [coordinator, historySnapshot] id, text, owner in
            let saved = try await coordinator.updateNotes(sessionID: id, to: text, expectedOwnership: owner)
            // Keeps the home list's notes icon and reopened meetings current.
            historySnapshot.applyCommitted(saved)
            return saved
        }
    }
}

/// Notes typed just before a profile switch are saved while the outgoing profile still admits
/// writes. The meeting view closes that profile's meeting itself, so there is nothing else to join.
extension MeetingNotesModel: PrivateProfileTransitionSaving {
    func saveBeforePrivateProfileTransition() async { await self.flushAndWait() }
    func prepareForPrivateProfileTransition() async throws {}
}
