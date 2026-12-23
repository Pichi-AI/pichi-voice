import Combine
import Foundation

/// Owned by the window, so leaving FluidMeet does not discard its last loaded history.
@MainActor
final class MeetingHistorySnapshot: ObservableObject, PrivateProfileTransitionParticipant {
    /// A title just typed is part of its meeting here before the save ends.
    var sessions: [MeetingSession] {
        self.typedTitles.isEmpty ? self.saved : self.saved.map(self.titled)
    }
    @Published private var saved: [MeetingSession] = []
    @Published private var typedTitles: [MeetingSessionID: TypedTitle] = [:]
    private var isSavingTitle = false
    private var waitingTitleSaves: [CheckedContinuation<Void, Never>] = []
    /// Titles on screen as accepted whose save has not ended, in every window.
    private static var unsavedTitles = 0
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
            self.saved.removeAll { $0.id == session.id }
            self.errorMessage = nil; self.hasLoaded = true
            if self.refreshTask != nil { self.refreshRequested = true }
            return
        }
        if let index = self.saved.firstIndex(where: { $0.id == session.id }) {
            self.saved[index] = session
        } else {
            self.saved.append(session)
            self.saved.sort { $0.startedAt > $1.startedAt }
        }
        self.errorMessage = nil
        self.hasLoaded = true
        // An older in-flight disk read cannot overwrite the committed local value.
        // Its existing owner performs the follow-up, without blocking this action.
        if self.refreshTask != nil { self.refreshRequested = true }
    }

    // MARK: - Renaming

    /// A title the person confirmed, shown in place of the saved one until its save ends.
    struct TypedTitle {
        fileprivate let id: MeetingSessionID
        fileprivate let title: String
        fileprivate let token = UUID()
    }

    /// One rename at a time holds every meeting's edits, and the next one takes its turn after it,
    /// so a rename in progress is no reason to lock the other titles.
    var isRenaming: Bool { !self.typedTitles.isEmpty }

    /// The meeting as every list and page shows it. Saving reads and writes the whole meeting and can
    /// take a second, so the old title must not come back meanwhile.
    func titled(_ session: MeetingSession) -> MeetingSession {
        guard let typed = self.typedTitles[session.id], !session.isLocalContentConcealed else { return session }
        var session = session
        session.title = typed.title
        session.defaultTitleBase = nil
        session.automaticTitle = nil
        return session
    }

    /// Call it from the action itself, before any await. Nil for a title without text.
    func showTitle(_ title: String, for id: MeetingSessionID) -> TypedTitle? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, PrivateProfileStorage.isReadable(self.profile) else { return nil }
        let typed = TypedTitle(id: id, title: trimmed)
        self.typedTitles[id] = typed
        return typed
    }

    /// Saves after the renames before it, then the saved meeting takes over. A failed save brings the
    /// saved title back. A title typed over this one meanwhile stays, and only that one is saved.
    func saveTitle(_ typed: TypedTitle, by save: @MainActor () async throws -> MeetingSession) async throws {
        Self.unsavedTitles += 1
        defer { Self.unsavedTitles -= 1 }
        if self.isSavingTitle {
            await withCheckedContinuation { self.waitingTitleSaves.append($0) }
        } else {
            self.isSavingTitle = true
        }
        defer {
            self.dropTitle(typed)
            // The turn is handed over directly, so a rename started now cannot overtake a waiting one.
            if self.waitingTitleSaves.isEmpty { self.isSavingTitle = false } else { self.waitingTitleSaves.removeFirst().resume() }
        }
        guard self.typedTitles[typed.id]?.token == typed.token else { return }
        self.applyCommitted(try await save())
    }

    /// Quitting waits for titles the person already saw as accepted, but not for a save that never ends.
    static func finishSavingTitles(within limit: Duration = .seconds(5)) async {
        let end = ContinuousClock.now + limit
        while self.unsavedTitles > 0, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The save never started, or it ended.
    func dropTitle(_ typed: TypedTitle) {
        if self.typedTitles[typed.id]?.token == typed.token { self.typedTitles[typed.id] = nil }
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
                    self.saved = self.keepsConcealed ? sessions : sessions.filter { !$0.isLocalContentConcealed }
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
        refreshTask = nil; saved = []; typedTitles = [:]; errorMessage = nil; hasLoaded = false
    }
}
