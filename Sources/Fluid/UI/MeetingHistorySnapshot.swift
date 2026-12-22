import Combine
import Foundation

/// Owned by the window, so leaving FluidMeet does not discard its last loaded history.
@MainActor
final class MeetingHistorySnapshot: ObservableObject, PrivateProfileTransitionParticipant {
    @Published private(set) var sessions: [MeetingSession] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var hasLoaded = false
    private let load: @Sendable () async throws -> [MeetingSession]
    /// A list that shows encrypted meetings as locked rows keeps them; others never receive them.
    private let keepsConcealed: Bool
    private var refreshTask: Task<Void, Never>?
    private var refreshRequested = false
    private let profile = PrivateProfileStorage.current
    private let now: () -> Date
    private let pause: @Sendable (Duration) async throws -> Void
    private var loadedAt: Date?
    private var postponedRefresh: Task<Void, Never>?

    init(keepsConcealed: Bool = false, load: @escaping @Sendable () async throws -> [MeetingSession] = {
        try await MeetingSessionStore.shared.loadHistory()
    }, now: @escaping () -> Date = { Date() },
    pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.keepsConcealed = keepsConcealed
        self.now = now
        self.pause = pause
        self.load = load
        PrivateProfileService.shared.register(self)
    }

    /// The coordinator returns this value only after its store commit succeeds.
    /// Corrections do not require decoding every other meeting before updating UI.
    func applyCommitted(_ session: MeetingSession) {
        guard PrivateProfileStorage.isReadable(self.profile) else { return }
        guard self.keepsConcealed || !session.isLocalContentConcealed else {
            self.sessions.removeAll { $0.id == session.id }
            self.errorMessage = nil; self.hasLoaded = true
            if self.refreshTask != nil { self.refreshRequested = true }
            return
        }
        if let index = self.sessions.firstIndex(where: { $0.id == session.id }) {
            self.sessions[index] = session
        } else {
            self.sessions.append(session)
            self.sessions.sort { $0.startedAt > $1.startedAt }
        }
        self.errorMessage = nil
        self.hasLoaded = true
        // An older in-flight disk read cannot overwrite the committed local value.
        // Its existing owner performs the follow-up, without blocking this action.
        if self.refreshTask != nil { self.refreshRequested = true }
    }

    /// A load decodes every saved meeting, so visits to a page and returns to the app cause at most
    /// one per 30 seconds, as on the Meetings page. One asked for sooner runs when that time is
    /// over, so a meeting that finished in between still appears by itself.
    func refreshIfStale() async {
        guard let loadedAt, case let wait = 30 - self.now().timeIntervalSince(loadedAt), wait > 0, wait <= 30 else {
            await self.refresh()
            return
        }
        guard self.postponedRefresh == nil else { return }
        self.postponedRefresh = Task { [weak self, pause] in
            try? await pause(.seconds(wait))
            guard !Task.isCancelled, let self else { return }
            self.postponedRefresh = nil
            // A load during the wait covers only the requests before it, so later ones get the rest
            // of its own 30 seconds.
            await self.refreshIfStale()
        }
    }

    func refresh(afterRestoring coordinator: MeetingSessionCoordinator? = nil) async {
        guard PrivateProfileStorage.isReadable(self.profile) else { return }
        if let coordinator {
            // Recovery may replace an old processing state with a persisted failure or result.
            await coordinator.ensureRestored()
            guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { return }
        }
        self.refreshRequested = true
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { @MainActor in
            // A mutation during a disk read requests one follow-up, never a competing read.
            while self.refreshRequested {
                self.refreshRequested = false
                let startedAt = self.now()
                do {
                    let sessions = try await self.load()
                    guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { break }
                    guard !self.refreshRequested else { continue }
                    self.sessions = self.keepsConcealed ? sessions : sessions.filter { !$0.isLocalContentConcealed }
                    self.loadedAt = startedAt
                    self.errorMessage = nil
                    self.hasLoaded = true
                } catch {
                    guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { break }
                    guard !self.refreshRequested else { continue }
                    self.errorMessage = AppLocalization.text("Meeting history could not be loaded.")
                    self.hasLoaded = true
                }
            }
            self.refreshTask = nil
        }
        self.refreshTask = task
        await task.value
    }

    func prepareForPrivateProfileTransition() async throws {
        refreshRequested = false
        postponedRefresh?.cancel(); postponedRefresh = nil; loadedAt = nil
        let task = refreshTask; task?.cancel()
        await task?.value
        refreshTask = nil; sessions = []; errorMessage = nil; hasLoaded = false
    }
}
