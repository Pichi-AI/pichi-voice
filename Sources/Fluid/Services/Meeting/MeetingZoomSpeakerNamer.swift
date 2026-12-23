#if os(macOS)
import Foundation

enum MeetingZoomSpeakerNamer {
    enum Outcome: String {
        case named
        case noRoster = "no_roster"
        case notTwoPeople = "not_two_people"
        case ownNameUnknown = "own_name_unknown"
        case notOneVoice = "not_one_voice"
        case alreadyNamed = "already_named"
    }

    static let oneOnOneSource = "zoom.oneOnOne"

    @discardableResult
    static func applyNames(
        to session: inout MeetingSession,
        settings: SettingsStore,
        rosters: MeetingZoomCallRosterStore = .shared,
        logger: (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingZoomSpeakerNamer") }
    ) -> Outcome {
        guard session.mode == .onlineCall, let endedAt = session.endedAt,
              let roster = rosters.roster(from: session.startedAt, to: endedAt)
        else { return .noRoster }
        for name in roster.ownNames.sorted() {
            settings.addMeetingZoomOwnName(name)
        }
        let outcome = self.apply(roster, ownNames: settings.meetingZoomOwnNames + roster.ownNames, to: &session)
        logger("zoom_names outcome=\(outcome.rawValue) people=\(roster.largestCount) own_name_detected=\(!roster.ownNames.isEmpty)")
        return outcome
    }

    private static func apply(
        _ roster: MeetingZoomCallRoster,
        ownNames: [String],
        to session: inout MeetingSession
    ) -> Outcome {
        guard roster.names.count == 2, roster.largestCount == 2 else { return .notTwoPeople }
        let own = Set(ownNames.map { SettingsStore.meetingZoomNameKey($0) })
        let others = roster.names.filter { !own.contains(SettingsStore.meetingZoomNameKey($0)) }
        guard others.count == 1, let name = others.first else { return .ownNameUnknown }
        let spoken = Set(session.transcriptSegments.filter { !$0.isEcho }.compactMap(\.speakerID))
        let voices = session.activeSpeakers.filter { spoken.contains($0.id) && $0.trackKind == .applicationAudio }
        guard voices.count == 1, let index = session.speakers.firstIndex(where: { $0.id == voices[0].id }) else {
            return .notOneVoice
        }
        guard session.speakers[index].identityCandidates.isEmpty, !session.speakers[index].isLocalUser,
              session.speakers[index].usesCustomDisplayName != true
        else { return .alreadyNamed }
        session.speakers[index].displayName = name
        session.speakers[index].usesCustomDisplayName = true
        session.speakers[index].identityCandidates = [MeetingIdentityCandidate(
            id: UUID(),
            displayName: name,
            source: self.oneOnOneSource,
            rejected: false,
            confirmedAt: nil
        )]
        return .named
    }
}
#endif
