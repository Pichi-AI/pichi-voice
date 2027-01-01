import Combine
import Foundation

/// Owned by the window, so leaving FluidMeet does not discard its last loaded history.
/// Pichi: with a `read` only the open meeting, and one whose correction is still being saved, has its transcript here.
/// The others are `MeetingSession.listed` values.
@MainActor
final class MeetingHistorySnapshot: ObservableObject, PrivateProfileTransitionParticipant {
    /// An edit just confirmed is part of its meeting here before the save ends.
    var sessions: [MeetingSession] {
        self.typedEdits.isEmpty ? self.saved : self.saved.map(self.edited)
    }
    @Published private var saved: [MeetingSession] = []
    @Published private var typedEdits: [TypedEdit] = []
    private var isSavingEdit = false
    private var waitingSaves: [CheckedContinuation<Void, Never>] = []
    /// Edits on screen as accepted whose save has not ended, in every window.
    private static var unsavedEdits = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var hasLoaded = false
    private let load: @Sendable () async throws -> [MeetingSession]
    private let recent: (@Sendable () async throws -> [MeetingSession])?
    /// The exact row replaced by readOpened. Never carry it across a commit or refresh.
    private var openedRow: MeetingSession?
    private let read: (@Sendable (MeetingSessionID) async throws -> MeetingSession?)?
    private var openedID: MeetingSessionID?
    /// The open meeting whose transcript could not be read.
    @Published private(set) var unreadableID: MeetingSessionID?
    private var reading: (id: MeetingSessionID, task: Task<Void, Never>)?
    /// A list that shows encrypted meetings as locked rows keeps them; others never receive them.
    private let keepsConcealed: Bool
    private var refreshTask: Task<Void, Never>?
    private var refreshRequested = false
    // A title or transcript saved in another iPad window need not change the
    // coordinator's state. Share only a counter, never rows or tasks, between windows.
    private static var editRevision = 0
    private var readingEditRevision = 0

    /// A write can also finish after another visit has joined the current read.
    /// Retry once for all edits since that read began, including during recovery.
    private func canPublishRead() -> Bool {
        if self.recent != nil, !self.hasLoaded, self.readingEditRevision != Self.editRevision {
            self.refreshRequested = true
        }
        return !self.refreshRequested
    }
    private let profile = PrivateProfileStorage.current
    private let now: () -> Date
    private let pause: @Sendable (Duration) async throws -> Void
    private var loadedAt: Date?
    private var postponedRefresh: Task<Void, Never>?

    init(keepsConcealed: Bool = false, load: @escaping @Sendable () async throws -> [MeetingSession],
         read: (@Sendable (MeetingSessionID) async throws -> MeetingSession?)? = nil,
         recent: (@Sendable () async throws -> [MeetingSession])? = nil,
         now: @escaping () -> Date = { Date() },
         pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.keepsConcealed = keepsConcealed
        self.now = now
        self.pause = pause
        self.load = load
        self.read = read
        self.recent = recent
        PrivateProfileService.shared.register(self)
    }

    convenience init(store: any MeetingSessionStoring, keepsConcealed: Bool = false, firstPageSize: Int? = nil) {
        let first: (@Sendable () async throws -> [MeetingSession])?
        if let firstPageSize, firstPageSize > 0 {
            first = { try await store.loadRecentHistory(limit: firstPageSize) }
        } else { first = nil }
        self.init(
            keepsConcealed: keepsConcealed,
            load: { try await store.loadHistoryList() },
            read: { try await store.loadTranscript(id: $0) },
            recent: first
        )
    }

    #if os(macOS)
    // Menu bar recordings can finish while Home is the only page the user has opened.
    // Listen to saved results, without instantiating the meetings page or observing live captions.
    private weak var savedMeetingSource: MeetingSessionCoordinator?
    private var savedMeetings: AnyCancellable?

    func followSavedMeetings(from coordinator: MeetingSessionCoordinator) {
        guard PrivateProfileStorage.isReadable(self.profile), self.savedMeetingSource !== coordinator else { return }
        self.savedMeetingSource = coordinator
        self.savedMeetings = coordinator.$latestCompletedSession
            .dropFirst()
            .compactMap { $0 }
            .merge(with: coordinator.generatedTitleSaved)
            .merge(with: MeetingScreenRecorder.shared.savedRecording)
            .sink { [weak self] session in
                guard let self, session.state == .completed, PrivateProfileStorage.acceptsNewWork,
                      PrivateProfileStorage.isReadable(self.profile) else { return }
                // A single event cannot stand in for an unloaded catalog or clear a read failure.
                guard self.loadedAt != nil, self.errorMessage == nil else {
                    if self.refreshTask != nil { self.refreshRequested = true }
                    return
                }
                let owner = session.profileOwnership ?? .guest
                if let row = self.saved.first(where: { $0.id == session.id }) {
                    guard owner.matchesPersistedOwner(row.profileOwnership), row.updatedAt <= session.updatedAt else { return }
                    // The latest meeting and the title notification can deliver the same save.
                    if row == (row.needsTranscript ? session.listed : session) { return }
                } else {
                    // Only the profile's catalog can introduce a shared guest row into an account.
                    guard owner.matches(self.profile) else { return }
                }
                self.applyCommitted(session)
            }
    }
    #endif

    // MARK: - The transcript of the open meeting

    /// The page shows the listed meeting at once and its transcript when it is read. Nil lets the last one go.
    func open(_ id: MeetingSessionID?) {
        guard self.read != nil, PrivateProfileStorage.isReadable(self.profile) else { return }
        guard id != self.openedID else { return }
        self.openedID = id
        self.unreadableID = nil
        self.releaseTranscripts()
        self.readOpened()
    }

    func readOpenedAgain() {
        self.unreadableID = nil
        self.readOpened()
    }

    /// The whole meeting, as the list shows it, for a file made from the list.
    func withTranscript(_ session: MeetingSession) async throws -> MeetingSession {
        guard session.needsTranscript else { return session }
        guard !session.isLocalContentConcealed, let stored = try await self.read?(session.id),
              self.canShow(stored, for: session) else { throw MeetingDomainError.transcriptNotLoaded }
        return self.edited(stored)
    }

    /// A correction is taken back or refused by what stood in the transcript, so that stays until the save ends.
    private func keepsTranscript(of id: MeetingSessionID) -> Bool { id == self.openedID || self.isSavingCorrections(of: id) }

    private func releaseTranscripts() {
        guard self.read != nil else { return }
        for index in self.saved.indices where !self.saved[index].transcriptSegments.isEmpty && !self.keepsTranscript(of: self.saved[index].id) {
            if let row = self.openedRow, row.id == self.saved[index].id {
                self.saved[index] = row
                self.openedRow = nil
            } else {
                self.saved[index] = self.saved[index].listed
            }
        }
    }

    /// Keeping a locked row in the list never grants access to its words. A refresh or a
    /// profile transition may have replaced the row while its transcript was being read.
    private func canShow(_ session: MeetingSession, for row: MeetingSession) -> Bool {
        session.id == row.id && !session.needsTranscript && !session.isLocalContentConcealed && !row.isLocalContentConcealed
            && (row.profileOwnership ?? .guest).matchesPersistedOwner(session.profileOwnership)
            && session.updatedAt >= row.updatedAt
    }

    private func readOpened() {
        let previous = self.reading
        guard let read, let id = self.openedID, self.saved.contains(where: { $0.id == id && $0.needsTranscript && !$0.isLocalContentConcealed }) else {
            previous?.task.cancel()
            return
        }
        guard previous?.id != id || previous?.task.isCancelled == true else { return }
        previous?.task.cancel()
        let task = Task { @MainActor in
            // Opening one meeting after another reads the last one, not all of them.
            await previous?.task.value
            guard !Task.isCancelled else { return }
            // A newer row can replace the preview during either disk I/O or
            // projection. Re-read only if the same route still needs that new row.
            defer { if !Task.isCancelled { self.reading = nil } }
            while self.openedID == id, !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile),
                  let original = self.saved.first(where: { $0.id == id && $0.needsTranscript && !$0.isLocalContentConcealed }) {
                let session = try? await read(id)
                guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { return }
                let row = await session?.listProjection()
                guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile), self.openedID == id,
                      let position = self.saved.firstIndex(where: { $0.id == id && $0.needsTranscript }) else { return }
                guard self.saved[position] == original else { continue }
                guard let session, self.canShow(session, for: original) else {
                    self.unreadableID = id
                    return
                }
                self.openedRow = row
                self.saved[position] = session
                self.unreadableID = nil
                return
            }
        }
        self.reading = (id, task)
    }

    /// The list as it was loaded, with the transcripts that stay. One that is another meeting on the disk now is read
    /// before the page changes; one that nobody has read yet does not hold up the list.
    private func withKeptTranscripts(_ sessions: [MeetingSession]) async -> [MeetingSession] {
        guard let read else { return sessions }
        let kept = { (listed: MeetingSession) in
            listed.needsTranscript && !listed.isLocalContentConcealed && self.keepsTranscript(of: listed.id)
                ? self.saved.first { $0.id == listed.id && !$0.needsTranscript && !$0.isLocalContentConcealed } : nil
        }
        var changed: [MeetingSessionID: MeetingSession] = [:]
        for listed in sessions {
            guard let shown = kept(listed) else { continue }
            let previous = self.openedRow.flatMap { $0.id == shown.id ? $0 : nil } ?? shown.listed
            guard previous != listed else { continue }
            // On a failed read fall back to the new row. The old transcript no longer belongs to it.
            changed[listed.id] = listed
            if let session = try? await read(listed.id), self.canShow(session, for: listed) {
                changed[listed.id] = session
            }
        }
        return sessions.map { changed[$0.id] ?? kept($0) ?? $0 }
    }

    /// A confirmed deletion must not wait for the older pages. A new catalog
    /// can still reveal a guest meeting that had been shadowed by the deleted one.
    func didDelete(_ session: MeetingSession) {
        guard PrivateProfileStorage.isReadable(self.profile) else { return }
        if self.recent != nil { Self.editRevision &+= 1 }
        if self.refreshTask != nil { self.refreshRequested = true }
        guard let index = self.saved.firstIndex(where: { $0.id == session.id }),
              (session.profileOwnership ?? .guest).matchesPersistedOwner(self.saved[index].profileOwnership) else { return }
        if self.openedID == session.id { self.open(nil) }
        if self.openedRow?.id == session.id { self.openedRow = nil }
        self.saved.remove(at: index)
    }

    /// Only update a recording this window already knows. A guest recording and an account
    /// recording can have the same id. Never insert or unhide one from another window.
    @discardableResult
    func applyAudioDeletion(_ session: MeetingSession) -> Bool {
        guard session.retention.audioDeletedAt != nil, PrivateProfileStorage.isReadable(self.profile),
              !session.isLocalContentConcealed else { return false }
        // An older first read may still contain the audio. The catalog decides which rows exist.
        if self.refreshTask != nil { self.refreshRequested = true }
        guard let row = self.saved.first(where: { $0.id == session.id }),
              !row.isLocalContentConcealed, (session.profileOwnership ?? .guest).matchesPersistedOwner(row.profileOwnership)
        else { return false }
        self.applyCommitted(session)
        return true
    }

    /// The coordinator returns this value only after its store commit succeeds.
    /// Corrections do not require decoding every other meeting before updating UI.
    func applyCommitted(_ session: MeetingSession) {
        guard PrivateProfileStorage.isReadable(self.profile) else { return }
        if self.recent != nil { Self.editRevision &+= 1 }
        if self.openedRow?.id == session.id { self.openedRow = nil }
        let session = self.read == nil || self.keepsTranscript(of: session.id) ? session : session.listed
        // Editing one of the visible rows says nothing about missing pages.
        if self.recent == nil {
            self.errorMessage = nil
            self.hasLoaded = true
        }
        guard self.keepsConcealed || !session.isLocalContentConcealed else {
            self.saved.removeAll { $0.id == session.id }
            if self.refreshTask != nil { self.refreshRequested = true }
            return
        }
        if let index = self.saved.firstIndex(where: { $0.id == session.id }) {
            self.saved[index] = session
        } else {
            self.saved.append(session)
            self.saved.sort(by: MeetingSession.historyPrecedes)
        }
        if self.unreadableID == session.id { self.unreadableID = nil }
        // An older in-flight disk read cannot overwrite the committed local value.
        // Its existing owner performs the follow-up, without blocking this action.
        if self.refreshTask != nil { self.refreshRequested = true }
    }

    // MARK: - Edits shown before they are saved

    /// What the person confirmed, shown over the saved meeting until its save ends.
    final class TypedEdit {
        fileprivate let id: MeetingSessionID
        fileprivate let kind: Kind
        fileprivate var isBeingSaved = false
        fileprivate var isSaved = false
        /// Taken back before it was saved, so nobody needs to hear how its save ended.
        fileprivate(set) var isUndone = false
        private let change: (inout MeetingSession) throws -> Void
        /// Every update of a page asks for the meeting again, and a long transcript is not copied for each.
        private var last: (session: MeetingSession, edited: MeetingSession)?

        /// Only the last title typed for a meeting is saved. Corrections are all saved, in their order.
        /// An undo takes back the last saved correction, or the one it names, which was being saved then.
        fileprivate enum Kind { case title, correction, undo(TypedEdit?) }

        fileprivate init(id: MeetingSessionID, kind: Kind = .correction, change: @escaping (inout MeetingSession) throws -> Void) {
            self.id = id
            self.kind = kind
            self.change = change
        }

        fileprivate var isTitle: Bool { if case .title = self.kind { true } else { false } }

        fileprivate func edited(_ session: MeetingSession) throws -> MeetingSession {
            if let last, last.session == session { return last.edited }
            var edited = session
            try self.change(&edited)
            // Taking an edit back needs the transcript it was made in.
            if !session.needsTranscript { self.last = (session, edited) }
            return edited
        }

        /// Puts back what stood where this edit changed something, unless that was changed again since.
        fileprivate func takeBack(from session: inout MeetingSession) {
            guard let last else { return }
            let changed = zip(last.session.transcriptSegments, last.edited.transcriptSegments).filter { $0 != $1 }
            let previous = Dictionary(changed.map { ($1.id, (new: $1, old: $0)) }, uniquingKeysWith: { first, _ in first })
            for index in session.transcriptSegments.indices {
                guard let segment = previous[session.transcriptSegments[index].id], segment.new == session.transcriptSegments[index] else { continue }
                session.transcriptSegments[index] = segment.old
            }
            if session.speakers == last.edited.speakers { session.speakers = last.session.speakers }
        }
    }

    /// One save at a time holds every meeting's edits, and the next one takes its turn after it,
    /// so an edit being saved is no reason to lock the others.
    var isSavingEdits: Bool { !self.typedEdits.isEmpty }

    /// Something the person can undo in this meeting is shown but not stored yet. A title cannot be undone.
    func isSavingCorrections(of id: MeetingSessionID) -> Bool { self.typedEdits.contains { $0.id == id && !$0.isTitle } }

    /// The meeting as every list and page shows it. Saving reads and writes the whole meeting and can
    /// take a second, so what stood there before must not come back meanwhile.
    func edited(_ session: MeetingSession) -> MeetingSession {
        guard !session.isLocalContentConcealed else { return session }
        // A saved meeting that already has the edit refuses it again and stays as it is.
        return self.typedEdits.reduce(session) { shown, edit in
            edit.id == session.id ? (try? edit.edited(shown)) ?? shown : shown
        }
    }

    /// The stored meeting and its folder, for a file made from it. The store has the old title and words until a save
    /// ends, and nobody sends out what the screen no longer shows.
    func storedSource(of session: MeetingSession, in store: any MeetingSessionStoring) async throws -> (session: MeetingSession, directory: URL)? {
        let source = try await store.loadExistingSource(id: session.id, expectedOwnership: session.profileOwnership ?? .guest)
        return source.map { (self.edited($0.session), $0.directory) }
    }

    /// Call it from the action itself, before any await, with the meeting as the page shows it. Throws when it cannot
    /// be edited so. Nil when its profile is gone.
    func showEdit(of session: MeetingSession, _ change: @escaping (inout MeetingSession) throws -> Void) throws -> TypedEdit? {
        try self.show(TypedEdit(id: session.id, change: change), in: session)
    }

    /// Takes the last correction of a meeting back at once, saved or not. One that still waits for its save is given up,
    /// and nothing is left to save: nil. One that is being saved now is taken back after that. `undoSaved` takes back
    /// the last saved one.
    func showUndo(in session: MeetingSession, ofSaved undoSaved: @escaping (inout MeetingSession) -> Void) -> TypedEdit? {
        guard let last = self.typedEdits.last(where: { $0.id == session.id && !$0.isTitle }) else {
            return try? self.show(TypedEdit(id: session.id, kind: .undo(nil), change: undoSaved), in: session)
        }
        // One undo at a time: what an undo took away is not brought back by the next one.
        if case .undo = last.kind { return nil }
        last.isUndone = true
        guard last.isBeingSaved else { self.dropEdit(last); return nil }
        return try? self.show(TypedEdit(id: session.id, kind: .undo(last), change: last.takeBack), in: session)
    }

    private func show(_ edit: TypedEdit, in session: MeetingSession) throws -> TypedEdit? {
        guard PrivateProfileStorage.isReadable(self.profile) else { return nil }
        guard !session.needsTranscript else { throw MeetingDomainError.transcriptNotLoaded }
        _ = try edit.edited(session)
        self.typedEdits.append(edit)
        return edit
    }

    /// Saves after the edits before it, then the saved meeting takes over. A failed save brings the saved meeting
    /// back. A title typed over this one meanwhile stays, and only that one is saved.
    func saveEdit(_ edit: TypedEdit, by save: @MainActor () async throws -> MeetingSession) async throws {
        Self.unsavedEdits += 1
        defer { Self.unsavedEdits -= 1 }
        if self.isSavingEdit {
            await withCheckedContinuation { self.waitingSaves.append($0) }
        } else {
            self.isSavingEdit = true
        }
        defer {
            self.dropEdit(edit)
            // The turn is handed over directly, so an edit confirmed now cannot overtake a waiting one.
            if self.waitingSaves.isEmpty { self.isSavingEdit = false } else { self.waitingSaves.removeFirst().resume() }
        }
        guard self.typedEdits.contains(where: { $0 === edit }) else { return }
        // The correction this one takes back was refused, so there is nothing to take back.
        if case let .undo(correction?) = edit.kind, !correction.isSaved { return }
        edit.isBeingSaved = true
        self.applyCommitted(try await save())
        edit.isSaved = true
    }

    /// Quitting waits for edits the person already saw as accepted, but not for a save that never ends.
    static func finishSavingEdits(within limit: Duration = .seconds(5)) async {
        let end = ContinuousClock.now + limit
        while self.unsavedEdits > 0, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The save never started, or it ended.
    func dropEdit(_ edit: TypedEdit) {
        if let index = self.typedEdits.firstIndex(where: { $0 === edit }) { self.typedEdits.remove(at: index) }
        if edit.id != self.openedID { self.releaseTranscripts() }
    }

    // MARK: - Titles

    /// Call it from the action itself, before any await. Nil for a title without text.
    func showTitle(_ title: String, for id: MeetingSessionID) -> TypedEdit? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, PrivateProfileStorage.isReadable(self.profile) else { return nil }
        let edit = TypedEdit(id: id, kind: .title) { session in
            session.title = trimmed
            session.defaultTitleBase = nil
            session.automaticTitle = nil
        }
        self.typedEdits.removeAll { $0.id == id && $0.isTitle }
        self.typedEdits.append(edit)
        return edit
    }

    // The iPhone and iPad app edits only titles this way.
    var isRenaming: Bool { self.isSavingEdits }
    func titled(_ session: MeetingSession) -> MeetingSession { self.edited(session) }
    func saveTitle(_ title: TypedEdit, by save: @MainActor () async throws -> MeetingSession) async throws { try await self.saveEdit(title, by: save) }
    func dropTitle(_ title: TypedEdit) { self.dropEdit(title) }

    /// A load decodes every saved meeting, so visits to a page and returns to the app cause at most
    /// one per 30 seconds, as on the Meetings page. One asked for sooner runs when that time is
    /// over, so a meeting that finished in between still appears by itself.
    func refreshIfStale() async {
        // A second visit needs the whole initial catalog, even with the preview visible.
        // Joining leaves any explicit refresh or committed change pending.
        if self.recent != nil, !self.hasLoaded, self.readingEditRevision == Self.editRevision, let refreshTask {
            guard PrivateProfileStorage.isReadable(self.profile) else { return }
            await refreshTask.value
            return
        }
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
                self.readingEditRevision = Self.editRevision
                let startedAt = self.now()
                do {
                    if let recent = self.recent, !self.hasLoaded, self.saved.isEmpty {
                        let page = try? await recent()
                        guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile),
                              PrivateProfileStorage.acceptsNewWork else { break }
                        guard self.canPublishRead() else { continue }
                        if let page, !page.isEmpty, !self.hasLoaded, self.saved.isEmpty {
                            // Only the complete load can dismiss an open route, report no
                            // search result or mark the library fresh.
                            self.saved = self.keepsConcealed ? page : page.filter { !$0.isLocalContentConcealed }
                            self.readOpened()
                            await Task.yield()
                            guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { break }
                            guard self.canPublishRead() else { continue }
                        }
                    }
                    let sessions = try await self.load()
                    guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { break }
                    guard self.canPublishRead() else { continue }
                    let shown = await self.withKeptTranscripts(self.keepsConcealed ? sessions : sessions.filter { !$0.isLocalContentConcealed })
                    guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { break }
                    guard self.canPublishRead() else { continue }
                    if let row = self.openedRow, !sessions.contains(row) { self.openedRow = nil }
                    self.saved = shown
                    self.loadedAt = startedAt
                    self.errorMessage = nil
                    self.hasLoaded = true
                    // The page may have moved on during the reads.
                    self.releaseTranscripts()
                    self.readOpened()
                } catch {
                    guard !Task.isCancelled, PrivateProfileStorage.isReadable(self.profile) else { break }
                    guard self.canPublishRead() else { continue }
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
        #if os(macOS)
        self.savedMeetings = nil
        self.savedMeetingSource = nil
        #endif
        refreshRequested = false
        postponedRefresh?.cancel(); postponedRefresh = nil; loadedAt = nil
        openedID = nil
        openedRow = nil
        let task = refreshTask, read = reading?.task
        task?.cancel(); read?.cancel()
        await task?.value
        await read?.value
        refreshTask = nil; reading = nil; unreadableID = nil; saved = []; typedEdits = []; errorMessage = nil; hasLoaded = false
    }
}

private extension MeetingSession {
    /// Compose long transcripts away from the main actor, under the lifetime of the read.
    nonisolated func listProjection() async -> MeetingSession {
        let work = Task.detached(priority: .userInitiated) { self.listed }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}
