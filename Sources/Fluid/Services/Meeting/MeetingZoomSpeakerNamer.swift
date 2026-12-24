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
        let namesOfOthers = roster.timeline(ownNames: []).map { MeetingCallSpeakerNamer.namesHeardOnlyFromCall(in: session, by: $0) } ?? []
        let savedKeys = Set(settings.meetingZoomOwnNames.map { SettingsStore.meetingZoomNameKey($0) })
        let rejected = Set(namesOfOthers.subtracting(roster.ownNames).map { SettingsStore.meetingZoomNameKey($0) }).intersection(savedKeys)
        let knownNames = settings.meetingZoomOwnNames.filter { !rejected.contains(SettingsStore.meetingZoomNameKey($0)) } + roster.ownNames
        let outcome = self.apply(roster, ownNames: knownNames, to: &session)
        let tracks = MeetingCallSpeakerNamer.voiceTracks(in: session)
        let remote = tracks.values.filter { $0 == .applicationAudio }.count
        logger("zoom_names outcome=\(outcome.rawValue) people=\(roster.largestCount) own_name_detected=\(!roster.ownNames.isEmpty) "
            + "call_voices=\(remote) microphone_voices=\(tracks.count - remote)"
            + (rejected.isEmpty ? "" : " saved_name_rejected=true"))
        let own = Set(knownNames.map { SettingsStore.meetingZoomNameKey($0) })
        let ownInCall = roster.names.filter { own.contains(SettingsStore.meetingZoomNameKey($0)) }
        if outcome == .notTwoPeople, !ownInCall.isEmpty || !rejected.isEmpty, let timeline = roster.timeline(ownNames: ownInCall) {
            let timelines = MeetingCallSpeakerTimelineStore()
            timelines.add(timeline)
            MeetingCallSpeakerNamer.applyTimeline(to: &session, timelines: timelines, logger: logger)
        }
        if !ownInCall.isEmpty, let timeline = roster.timeline(ownNames: ownInCall, includesOwnTurns: true) {
            MeetingCallSpeakerNamer.markUser(in: &session, by: timeline, logger: logger)
        }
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
        let tracks = MeetingCallSpeakerNamer.voiceTracks(in: session)
        let voices = session.activeSpeakers.filter {
            spoken.contains($0.id) && !$0.isLocalUser && (tracks[$0.id] ?? $0.trackKind) == .applicationAudio
        }
        guard voices.count == 1, let index = session.speakers.firstIndex(where: { $0.id == voices[0].id }) else {
            return .notOneVoice
        }
        guard MeetingCallSpeakerNamer.isUnnamed(session.speakers[index]) else { return .alreadyNamed }
        MeetingCallSpeakerNamer.assign(name, source: self.oneOnOneSource, to: index, in: &session)
        return .named
    }
}
#endif
