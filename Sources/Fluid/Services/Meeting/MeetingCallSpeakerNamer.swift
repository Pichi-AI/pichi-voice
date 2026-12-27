#if os(macOS)
import Foundation

enum MeetingCallSpeakerNamer {
    static let source = "call.activeSpeaker"
    static let minimumSeconds = 3.0
    static let minimumShare = 0.7
    static let minimumCoverage = 0.4
    static let minimumVoiceShare = 0.1
    static let minimumSplitSeconds = 2.0
    static let phrasePause = 0.5
    static let markerDelay = 1.5

    static func applyNames(to session: inout MeetingSession, settings: SettingsStore) {
        MeetingZoomSpeakerNamer.applyNames(to: &session, settings: settings)
        self.applyTimeline(to: &session, userNames: settings.meetingZoomOwnNames)
    }

    @discardableResult
    static func applyTimeline(
        to session: inout MeetingSession,
        timelines: MeetingCallSpeakerTimelineStore = .shared,
        userNames: [String] = [],
        logger: (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingCallSpeakerNamer") }
    ) -> Int {
        let endedAt = session.endedAt ?? session.startedAt.addingTimeInterval(session.duration)
        let dates = DateInterval(start: session.startedAt, end: max(session.startedAt, endedAt))
        guard let origin = self.origin(of: session),
              let seen = timelines.timeline(from: origin, to: origin + session.duration, during: dates)
        else { return 0 }
        let userKeys = Set(userNames.map { SettingsStore.meetingZoomNameKey($0) })
        let namesOfOthers = self.namesHeardOnlyFromCall(in: session, by: seen)
        let checked = seen.checkingPairs(namesOfOthers: namesOfOthers)
        let timeline = checked.recognizingUser {
            userKeys.contains(SettingsStore.meetingZoomNameKey($0)) && !namesOfOthers.contains($0)
        }
        let isNameRejected = checked.ownNames.isEmpty && namesOfOthers.contains { userKeys.contains(SettingsStore.meetingZoomNameKey($0)) }
        let heard = session.transcriptSegments.filter { !$0.isEcho }
        let segments = Dictionary(grouping: heard.filter { $0.speakerID != nil }, by: \.speakerID)
        let tracks = self.speakerTracks(in: session)
        let voices = session.speakers.indices.filter {
            let speaker = session.speakers[$0]
            guard speaker.mergedIntoSpeakerID == nil, !speaker.isLocalUser, segments[speaker.id] != nil else { return false }
            return !timeline.coversOnlyCallAudio || (tracks[speaker.id] ?? speaker.trackKind) == .applicationAudio
        }
        var named = 0
        var details: [String] = []
        var mixedVoices: [(number: Int, index: Int)] = []
        var ownVoices: [Voice] = []
        let remoteVoices = voices.compactMap { index -> (index: Int, seconds: TimeInterval)? in
            let speaker = session.speakers[index]
            guard (tracks[speaker.id] ?? speaker.trackKind) == .applicationAudio else { return nil }
            return (index, (segments[speaker.id] ?? []).reduce(0) { $0 + max(0, $1.end.seconds - $1.start.seconds) })
        }
        let remoteSeconds = remoteVoices.reduce(0) { $0 + $1.seconds }
        let mainRemoteVoices = remoteVoices.filter {
            $0.seconds >= self.minimumSeconds && $0.seconds >= self.minimumVoiceShare * remoteSeconds
        }.map(\.index)
        let usesPairs = timeline.names.count <= 2 && mainRemoteVoices.count <= 1
        var remoteNames = Set<String>()
        var microphoneVoices: [Voice] = []
        for (number, index) in voices.enumerated() {
            let speaker = session.speakers[index]
            let spoken = (segments[speaker.id] ?? []).map {
                (start: origin + $0.start.seconds, end: origin + $0.end.seconds)
            }
            let track = tracks[speaker.id] ?? speaker.trackKind
            let namedByPairs = usesPairs && mainRemoteVoices.contains(index)
            let match = track == .applicationAudio
                ? self.match(for: spoken, in: timeline.forCallAudio(usesPairs: namedByPairs), pairTurns: namedByPairs ? [] : timeline.pairTurns)
                : self.match(for: spoken, in: timeline)
            if track == .applicationAudio {
                if let name = match.name { remoteNames.insert(name) }
            } else if self.isUnnamed(speaker) {
                microphoneVoices.append((id: speaker.id, match: match))
            }
            var outcome = match.outcome
            if !self.isUnnamed(speaker) {
                outcome = .alreadyNamed
            } else if track == .microphone, timeline.ownNames.isEmpty {
                outcome = .ownNameUnknown
            }
            if outcome == .named, let name = match.name {
                self.assign(name, source: self.source, to: index, in: &session)
                named += 1
            }
            let othersSpoke = outcome == .named && match.marked - match.best >= self.minimumSeconds
            if outcome == .severalPeople || othersSpoke { mixedVoices.append((number: number + 1, index: index)) }
            if outcome == .ownName, track == .microphone { ownVoices.append((id: speaker.id, match: match)) }
            details.append("call_voice v\(number + 1) track=\(track.rawValue) outcome=\(outcome.rawValue) "
                + "spoken=\(Int(match.spoken)) marked=\(Int(match.marked)) best=\(Int(match.best))")
        }
        var ownVoice = self.leading(ownVoices)?.id
        var userName: String?
        if !timeline.showsUser, ownVoice == nil,
           let user = self.userVoice(among: microphoneVoices, remoteNames: remoteNames, by: timeline, tracks: tracks, origin: origin, in: session) {
            ownVoice = user.id
            userName = user.match.name
        }
        var marksUser = false
        if let ownVoice, !session.activeSpeakers.contains(where: \.isLocalUser) {
            marksUser = (try? session.setLocalUserSpeaker(
                id: ownVoice,
                speakerNameFormat: AppLocalization.text("Speaker %lld")
            )) != nil
        }
        for voice in mixedVoices where !session.speakers[voice.index].isLocalUser {
            let isRemote = tracks[session.speakers[voice.index].id] == .applicationAudio
            let namedByPairs = usesPairs && mainRemoteVoices.contains(voice.index)
            let source = isRemote ? timeline.forCallAudio(without: userName, usesPairs: namedByPairs) : timeline
            let result = self.split(voice.index, by: source, origin: origin, in: &session)
            named += result.people
            details.append("call_split v\(voice.number) people=\(result.people) moved=\(result.moved) kept=\(result.kept)")
        }
        let splitsByPairs = usesPairs && !timeline.pairTurns.isEmpty
        if !timeline.ownNames.isEmpty || splitsByPairs || timeline.coversOnlyCallAudio,
           let user = session.speakers.firstIndex(where: { $0.isLocalUser && $0.mergedIntoSpeakerID == nil }) {
            let source = splitsByPairs ? timeline.forCallAudio() : timeline
            let result = self.split(user, by: source, origin: origin, onlyCallAudio: true, in: &session)
            named += result.people
            if result.moved > 0 { details.insert("call_split you people=\(result.people) moved=\(result.moved) kept=\(result.kept)", at: 0) }
        }
        logger("call_names voices=\(voices.count) named=\(named) turns=\(timeline.turns.count) own=\(!timeline.ownNames.isEmpty) you=\(marksUser) "
            + "speakers=\(session.speakers.count) segments=\(heard.count) unassigned=\(heard.filter { $0.speakerID == nil }.count)"
            + (isNameRejected ? " saved_name_rejected=true" : ""))
        details.prefix(12).forEach(logger)
        return named
    }

    static func namesHeardOnlyFromCall(in session: MeetingSession, by timeline: MeetingCallSpeakerTimeline) -> Set<String> {
        guard let origin = self.origin(of: session) else { return [] }
        let tracks = self.speakerTracks(in: session)
        let segments = Dictionary(grouping: session.transcriptSegments.filter { !$0.isEcho && $0.speakerID != nil }, by: \.speakerID)
        var fromCall = Set<String>()
        var fromMicrophone = Set<String>()
        for speaker in session.activeSpeakers {
            let spoken = (segments[speaker.id] ?? []).map {
                (start: origin + $0.start.seconds, end: origin + $0.end.seconds)
            }
            guard let name = self.match(for: spoken, in: timeline).name else { continue }
            if tracks[speaker.id] == .applicationAudio, !speaker.isLocalUser {
                fromCall.insert(name)
            } else {
                fromMicrophone.insert(name)
            }
        }
        return fromCall.subtracting(fromMicrophone)
    }

    private static func speakerTracks(in session: MeetingSession) -> [SessionSpeakerID: MeetingAudioTrackKind] {
        let heardOn = self.voiceTracks(in: session)
        return Dictionary(session.speakers.map { ($0.id, heardOn[$0.id] ?? $0.trackKind) }, uniquingKeysWith: { first, _ in first })
    }

    private typealias Voice = (id: SessionSpeakerID, match: Match)

    private static func leading(_ voices: [Voice]) -> Voice? {
        guard let best = voices.max(by: { $0.match.best < $1.match.best }),
              best.match.best >= self.minimumShare * voices.reduce(0, { $0 + $1.match.best })
        else { return nil }
        return best
    }

    private static func callSeconds(
        in session: MeetingSession,
        by timeline: MeetingCallSpeakerTimeline,
        tracks: [SessionSpeakerID: MeetingAudioTrackKind],
        origin: TimeInterval
    ) -> [String: TimeInterval] {
        let kinds = Dictionary(session.audioTracks.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        var totals: [String: TimeInterval] = [:]
        for segment in session.transcriptSegments where !segment.isEcho {
            guard (kinds[segment.sourceTrackID] ?? segment.speakerID.flatMap { tracks[$0] }) == .applicationAudio else { continue }
            let part = (start: origin + segment.start.seconds, end: origin + segment.end.seconds)
            totals.merge(self.overlaps(part, in: timeline.turns), uniquingKeysWith: +)
        }
        return totals
    }

    private static func userVoice(
        among voices: [Voice],
        remoteNames: Set<String>,
        by timeline: MeetingCallSpeakerTimeline,
        tracks: [SessionSpeakerID: MeetingAudioTrackKind],
        origin: TimeInterval,
        in session: MeetingSession
    ) -> Voice? {
        if timeline.ownNames.isEmpty {
            let fromCall = self.callSeconds(in: session, by: timeline, tracks: tracks, origin: origin)
            let alone = voices.filter { voice in
                guard let name = voice.match.name, !remoteNames.contains(name) else { return false }
                let others = fromCall[name] ?? 0
                return others < self.minimumSeconds || voice.match.best >= self.minimumShare * (voice.match.best + others)
            }
            if !alone.isEmpty { return self.leading(alone) }
        }
        guard voices.count == 1,
              self.speaksInCallOfTwo(voices[0].id, origin: origin, timeline: timeline, tracks: tracks, in: session)
        else { return nil }
        return voices[0]
    }

    private static func speaksInCallOfTwo(
        _ id: SessionSpeakerID,
        origin: TimeInterval,
        timeline: MeetingCallSpeakerTimeline,
        tracks: [SessionSpeakerID: MeetingAudioTrackKind],
        in session: MeetingSession
    ) -> Bool {
        let kinds = Dictionary(session.audioTracks.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        var spoken: [(start: TimeInterval, end: TimeInterval)] = []
        var remote = MeetingCallSpeakerTimeline(startedAt: origin, dates: timeline.dates)
        for segment in session.transcriptSegments.sorted(by: { $0.start.seconds < $1.start.seconds }) where !segment.isEcho {
            let part = (start: origin + segment.start.seconds, end: origin + segment.end.seconds)
            if (kinds[segment.sourceTrackID] ?? segment.speakerID.flatMap { tracks[$0] }) == .applicationAudio {
                remote.addTurn("remote", from: max(part.start, remote.endedAt), to: part.end)
            } else if segment.speakerID == id {
                spoken.append(part)
            }
        }
        let inPair = spoken.flatMap { self.parts(of: $0, during: timeline.pairTurns) }
        let spokenSeconds = spoken.reduce(0) { $0 + max(0, $1.end - $1.start) }
        let pairSeconds = inPair.reduce(0) { $0 + $1.end - $1.start }

        let echoed = self.totals(for: spoken, in: remote.turns).values.reduce(0, +)
        let echoedInPair = self.totals(for: inPair, in: remote.turns).values.reduce(0, +)
        guard echoed < 0.5 * spokenSeconds, echoedInPair < 0.5 * pairSeconds else { return false }

        let ownNames = timeline.ownNames.subtracting(timeline.sharedNames)
        let marks = self.totals(for: spoken, in: timeline.turns)
        let marked = marks.values.reduce(0, +)
        let own = marks.filter { ownNames.contains($0.key) }.values.reduce(0, +)
        guard marked - own < self.minimumSeconds || own >= self.minimumShare * marked else { return false }

        let ownInPair = self.totals(for: inPair, in: timeline.turns).filter { ownNames.contains($0.key) }.values.reduce(0, +)
        return pairSeconds >= self.minimumSeconds && pairSeconds + own - ownInPair >= self.minimumCoverage * spokenSeconds
    }

    @discardableResult
    static func markUser(
        in session: inout MeetingSession,
        by timeline: MeetingCallSpeakerTimeline,
        logger: (String) -> Void
    ) -> Bool {
        guard let origin = self.origin(of: session), !session.activeSpeakers.contains(where: \.isLocalUser) else { return false }
        let tracks = self.voiceTracks(in: session)
        let matches = session.activeSpeakers.filter { tracks[$0.id] == .microphone && self.isUnnamed($0) }.map { speaker in
            let spoken = session.transcriptSegments.filter { $0.speakerID == speaker.id && !$0.isEcho }.map {
                (start: origin + $0.start.seconds, end: origin + $0.end.seconds)
            }
            return (id: speaker.id, match: self.match(for: spoken, in: timeline))
        }
        let own = self.leading(matches.filter { $0.match.outcome == .ownName })
        let marked = own.map { voice in
            (try? session.setLocalUserSpeaker(id: voice.id, speakerNameFormat: AppLocalization.text("Speaker %lld"))) != nil
        } ?? false
        logger("call_user you=\(marked) microphone_voices=\(matches.count)")
        for (number, voice) in matches.prefix(4).enumerated() {
            logger("call_user_voice v\(number + 1) outcome=\(voice.match.outcome.rawValue) spoken=\(Int(voice.match.spoken)) "
                + "marked=\(Int(voice.match.marked)) best=\(Int(voice.match.best))")
        }
        return marked
    }

    private static func origin(of session: MeetingSession) -> TimeInterval? {
        let timebase = session.timebase
        guard session.mode == .onlineCall, timebase.machTimebaseDenominator > 0 else { return nil }
        return Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
            / Double(timebase.machTimebaseDenominator) / 1_000_000_000
    }

    enum Outcome: String {
        case named
        case alreadyNamed = "already_named"
        case ownNameUnknown = "own_name_unknown"
        case ownName = "own_name"
        case sharedName = "shared_name"
        case notMarked = "not_marked"
        case tooShort = "too_short"
        case severalPeople = "several_people"
        case lowCoverage = "low_coverage"
    }

    struct Match {
        var name: String?
        var outcome: Outcome
        var spoken: TimeInterval
        var marked: TimeInterval = 0
        var best: TimeInterval = 0
    }

    static func match(
        for spoken: [(start: TimeInterval, end: TimeInterval)],
        in timeline: MeetingCallSpeakerTimeline,
        pairTurns: [MeetingCallSpeakerTimeline.Turn] = []
    ) -> Match {
        let totals = self.totals(for: spoken, in: timeline.turns)
        let duration = spoken.reduce(0) { $0 + max(0, $1.end - $1.start) }
        guard let best = totals.max(by: { $0.value < $1.value }), best.value > 0 else {
            return Match(outcome: .notMarked, spoken: duration)
        }
        let marked = totals.values.reduce(0, +)
        let beside = self.totals(for: spoken, in: pairTurns)[best.key] ?? 0
        let outcome: Outcome
        if timeline.sharedNames.contains(best.key) {
            outcome = .sharedName
        } else if best.value < self.minimumSeconds {
            outcome = .tooShort
        } else if best.value < self.minimumShare * marked {
            outcome = .severalPeople
        } else if best.value + beside < self.minimumCoverage * duration {
            outcome = .lowCoverage
        } else if timeline.ownNames.contains(best.key) {
            outcome = .ownName
        } else {
            outcome = .named
        }
        return Match(
            name: outcome == .named ? best.key : nil,
            outcome: outcome,
            spoken: duration,
            marked: marked,
            best: best.value
        )
    }

    private static func firstTurn(endingAfter time: TimeInterval, in turns: [MeetingCallSpeakerTimeline.Turn]) -> Int {
        var low = 0
        var high = turns.count
        while low < high {
            let middle = (low + high) / 2
            if turns[middle].end <= time { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func overlaps(
        _ part: (start: TimeInterval, end: TimeInterval),
        in turns: [MeetingCallSpeakerTimeline.Turn]
    ) -> [String: TimeInterval] {
        var totals: [String: TimeInterval] = [:]
        var index = self.firstTurn(endingAfter: part.start, in: turns)
        while index < turns.count, turns[index].start < part.end {
            let turn = turns[index]
            totals[turn.name, default: 0] += max(0, min(part.end, turn.end) - max(part.start, turn.start))
            index += 1
        }
        return totals
    }

    private static func totals(
        for spoken: [(start: TimeInterval, end: TimeInterval)],
        in turns: [MeetingCallSpeakerTimeline.Turn]
    ) -> [String: TimeInterval] {
        spoken.reduce(into: [:]) { $0.merge(self.overlaps($1, in: turns), uniquingKeysWith: +) }
    }

    private static func parts(
        of part: (start: TimeInterval, end: TimeInterval),
        during turns: [MeetingCallSpeakerTimeline.Turn]
    ) -> [(start: TimeInterval, end: TimeInterval)] {
        turns[self.firstTurn(endingAfter: part.start, in: turns)...].prefix { $0.start < part.end }.map {
            (start: max(part.start, $0.start), end: min(part.end, $0.end))
        }
    }

    private static func speaker(
        of part: (start: TimeInterval, end: TimeInterval),
        in timeline: MeetingCallSpeakerTimeline,
        allowsDelay: Bool
    ) -> String? {
        let totals = self.overlaps(part, in: timeline.turns)
        if let best = totals.max(by: { $0.value < $1.value }), best.value > 0 {
            return best.value >= self.minimumShare * totals.values.reduce(0, +) ? best.key : nil
        }
        guard allowsDelay else { return nil }
        // The call page marks a person a moment after they start talking.
        let next = self.firstTurn(endingAfter: part.end, in: timeline.turns)
        guard next < timeline.turns.count, timeline.turns[next].start - part.end <= self.markerDelay,
              !timeline.isInterrupted(from: part.start, to: timeline.turns[next].end)
        else { return nil }
        return timeline.turns[next].name
    }

    private static func split(
        _ index: Int,
        by timeline: MeetingCallSpeakerTimeline,
        origin: TimeInterval,
        onlyCallAudio: Bool = false,
        in session: inout MeetingSession
    ) -> (people: Int, moved: Int, kept: Int) {
        let voice = session.speakers[index]
        let callTracks = Set(session.audioTracks.filter { $0.kind == .applicationAudio }.map(\.id))
        let words = session.transcriptSegments.indices.filter {
            let segment = session.transcriptSegments[$0]
            return segment.speakerID == voice.id && !segment.isEcho && segment.isUserSpeakerAssigned != true
                && (!onlyCallAudio || callTracks.contains(segment.sourceTrackID))
        }.sorted { session.transcriptSegments[$0].start.seconds < session.transcriptSegments[$1].start.seconds }
        let times = words.map { word in
            let segment = session.transcriptSegments[word]
            return (start: origin + segment.start.seconds, end: origin + segment.end.seconds)
        }
        var phrases: [Range<Int>] = []
        for position in times.indices {
            if let last = phrases.last, times[position].start - times[position - 1].end <= self.phrasePause,
               !timeline.isInterrupted(from: times[position - 1].start, to: times[position].end) {
                phrases[phrases.count - 1] = last.lowerBound..<(position + 1)
            } else {
                phrases.append(position..<(position + 1))
            }
        }
        var names = [String?](repeating: nil, count: words.count)
        for phrase in phrases {
            let whole = (start: times[phrase.lowerBound].start, end: times[phrase.upperBound - 1].end)
            let common = self.speaker(of: whole, in: timeline, allowsDelay: !onlyCallAudio)
            for position in phrase {
                names[position] = common ?? self.speaker(of: times[position], in: timeline, allowsDelay: !onlyCallAudio)
            }
        }
        var totals: [String: TimeInterval] = [:]
        for (position, name) in names.enumerated() {
            if let name { totals[name, default: 0] += max(0, times[position].end - times[position].start) }
        }
        let accepted = Set(totals.filter { $0.value >= self.minimumSplitSeconds }.keys).subtracting(timeline.sharedNames)
        var targets: [String: SessionSpeakerID] = [:]
        var people = 0
        var moved = 0
        for (position, name) in names.enumerated() {
            guard let name, accepted.contains(name) else { continue }
            if targets[name] == nil {
                if timeline.ownNames.contains(name) {
                    targets[name] = session.activeSpeakers.first(where: \.isLocalUser)?.id
                } else if let known = session.activeSpeakers.first(where: { !$0.isLocalUser && $0.displayName == name }) {
                    targets[name] = known.id
                } else if session.speakers.count < MeetingSessionSpeaker.maximumParticipants {
                    let id = UUID()
                    session.speakers.append(MeetingSessionSpeaker(
                        id: id,
                        displayName: name,
                        diarizationClusterID: nil,
                        trackKind: onlyCallAudio ? .applicationAudio : voice.trackKind,
                        isLocalUser: false,
                        identityCandidates: []
                    ))
                    self.assign(name, source: self.source, to: session.speakers.count - 1, in: &session)
                    targets[name] = id
                    people += 1
                }
            }
            guard let target = targets[name], target != voice.id else { continue }
            if session.reassignValidatedSegment(at: words[position], to: target) { moved += 1 }
        }
        return (people: people, moved: moved, kept: words.count - moved)
    }

    static func voiceTracks(in session: MeetingSession) -> [SessionSpeakerID: MeetingAudioTrackKind] {
        let kinds = Dictionary(session.audioTracks.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        var counts: [SessionSpeakerID: [MeetingAudioTrackKind: Int]] = [:]
        for segment in session.transcriptSegments where !segment.isEcho {
            guard let speakerID = segment.speakerID, let kind = kinds[segment.sourceTrackID] else { continue }
            counts[speakerID, default: [:]][kind, default: 0] += 1
        }
        return counts.compactMapValues { $0.max { $0.value < $1.value }?.key }
    }

    static func isUnnamed(_ speaker: MeetingSessionSpeaker) -> Bool {
        speaker.identityCandidates.isEmpty && !speaker.isLocalUser && speaker.usesCustomDisplayName != true
    }

    static func assign(_ name: String, source: String, to index: Int, in session: inout MeetingSession) {
        session.speakers[index].displayName = name
        session.speakers[index].usesCustomDisplayName = true
        session.speakers[index].identityCandidates = [MeetingIdentityCandidate(
            id: UUID(),
            displayName: name,
            source: source,
            rejected: false,
            confirmedAt: nil
        )]
    }
}
#endif
