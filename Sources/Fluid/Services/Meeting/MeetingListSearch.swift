import SwiftUI

/// What the meeting list search looks at, shared by the Mac and mobile lists. Titles,
/// applications and names are matched as the reader types. The words said are matched off
/// the main actor, because a long history holds far more text than its titles.
nonisolated enum MeetingListSearch {
    struct Revision: Equatable, Sendable {
        let id: UUID
        let updatedAt: Date
        let owner: MeetingProfileOwnership?
        let concealed: Bool

        init(_ session: MeetingSession) {
            self.id = session.id
            self.updatedAt = session.updatedAt
            self.owner = session.profileOwnership
            self.concealed = session.isLocalContentConcealed
        }
    }

    /// Meetings whose transcript or notes matched `query`.
    struct Found: Equatable, Sendable {
        var query = ""
        var sessionIDs: Set<UUID> = []
        private var revisions: [UUID: Revision]

        init(query: String = "", sessionIDs: Set<UUID> = [], revisions: [Revision] = []) {
            self.query = query
            self.sessionIDs = sessionIDs
            self.revisions = Dictionary(revisions.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        }

        func contains(_ session: MeetingSession) -> Bool {
            self.sessionIDs.contains(session.id) && self.revisions[session.id] == Revision(session)
        }

        /// Even for a stable query, a newly arrived page needs its own search.
        func isSearching(_ text: String, in sessions: [MeetingSession]) -> Bool {
            let text = MeetingListSearch.normalized(text)
            return !text.isEmpty && (text != self.query || self.revisions.count != sessions.count
                || sessions.contains { self.revisions[$0.id] != Revision($0) })
        }
    }

    static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// While new words are still being matched, the previous matches stay only if the reader
    /// is typing or erasing the same search. Matches for replaced words are never shown.
    private static func stillApplies(_ found: Found, to query: String) -> Bool {
        query.localizedStandardContains(found.query) || found.query.localizedStandardContains(query)
    }

    /// Resolve the query once per display pass. With no search the list can share
    /// its input buffer. A locked account row still requires the caller's approval.
    static func matching(
        _ sessions: [MeetingSession], query: String, found: Found,
        showLocked: (MeetingSession) -> Bool = { _ in false }
    ) -> [MeetingSession] {
        let text = self.normalized(query)
        if text.isEmpty {
            guard sessions.contains(where: { $0.isLocalContentConcealed }) else { return sessions }
            return sessions.filter { !$0.isLocalContentConcealed || (query.isEmpty && showLocked($0)) }
        }
        let previous = self.stillApplies(found, to: text) ? found : nil
        return sessions.filter { self.matches($0, query: text, previous: previous) }
    }

    private static func matches(_ session: MeetingSession, query: String, previous: Found?) -> Bool {
        guard !session.isLocalContentConcealed else { return false }
        let isNamed = { (speaker: MeetingSessionSpeaker) in speaker.displayName.localizedCaseInsensitiveContains(query) }
        return previous?.contains(session) == true
            || session.displayTitle.localizedCaseInsensitiveContains(query)
            || session.capturedApplication?.displayName.localizedCaseInsensitiveContains(query) == true
            // Finding who actually spoke reads the whole transcript, so only a matching name asks for it.
            || (session.speakers.contains(where: isNamed) && session.readableSpeakers.contains(where: isNamed))
    }

    /// The Mac list already holds a compact search string per meeting. A full
    /// transcript still needs a per-segment scan, so coalesce bursts in that case.
    static func shouldDebounce(_ sessions: [MeetingSession]) -> Bool {
        #if os(macOS)
        sessions.contains { !$0.isLocalContentConcealed && !$0.transcriptSegments.isEmpty }
        #else
        true
        #endif
    }

    typealias Scan = @MainActor (String, [MeetingSession]) async -> Set<UUID>

    @MainActor
    static func scan(_ query: String, in sessions: [MeetingSession]) async -> Set<UUID> {
        let search = Task.detached(priority: .userInitiated) {
            self.transcriptMatches(query, in: sessions)
        }
        return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
    }

    /// Only the notes and the transcript shown on screen are read: no echo, no text from before a redaction
    /// or correction, and nothing from an encrypted meeting whose content is concealed.
    static func transcriptMatches(_ query: String, in sessions: [MeetingSession]) -> Set<UUID> {
        let query = self.normalized(query)
        guard !query.isEmpty else { return [] }
        var matches = Set<UUID>()
        for session in sessions where !session.isLocalContentConcealed {
            guard !Task.isCancelled else { break }
            if session.notes?.localizedStandardContains(query) == true
                || session.transcriptDigest?.text.localizedStandardContains(query) == true
                || session.transcriptSegments.contains(where: { !$0.isEcho && $0.text.localizedStandardContains(query) }) {
                matches.insert(session.id)
            }
        }
        return matches
    }
}

private struct MeetingTranscriptSearching: ViewModifier {
    private struct Key: Equatable {
        let query: String
        let revisions: [MeetingListSearch.Revision]
    }

    let query: String
    let sessions: [MeetingSession]
    @Binding var found: MeetingListSearch.Found
    let scan: MeetingListSearch.Scan

    func body(content: Content) -> some View {
        let query = MeetingListSearch.normalized(self.query)
        let revisions = query.isEmpty ? [] : self.sessions.map(MeetingListSearch.Revision.init)
        content.task(id: Key(query: query, revisions: revisions)) {
            guard !query.isEmpty else { self.found = .init(); return }
            let sessions = self.sessions
            if MeetingListSearch.shouldDebounce(sessions) {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let matches = await self.scan(query, sessions)
            guard !Task.isCancelled else { return }
            self.found = .init(query: query, sessionIDs: matches, revisions: revisions)
        }
    }
}

extension View {
    /// Keeps `found` current for the search field above a meeting list.
    func meetingTranscriptSearch(
        _ query: String,
        in sessions: [MeetingSession],
        found: Binding<MeetingListSearch.Found>,
        scan: @escaping MeetingListSearch.Scan = MeetingListSearch.scan
    ) -> some View {
        self.modifier(MeetingTranscriptSearching(query: query, sessions: sessions, found: found, scan: scan))
    }
}
