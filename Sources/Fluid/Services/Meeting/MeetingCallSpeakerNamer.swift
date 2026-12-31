#if os(macOS)
import Foundation

nonisolated extension MeetingCallSpeakerMonitor {
    func naming(for sessionID: MeetingSessionID) -> @Sendable (inout MeetingSession) -> Void {
        { session in
            guard self.sessionID == sessionID, session.id == sessionID, session.profileOwnership == self.ownership,
                  !Task.isCancelled, let timeline = self.takeTimeline() else { return }
            MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline, ownNames: self.ownNames) {
                DebugLogger.shared.info($0, source: "MeetingCallSpeakerNamer")
            }
        }
    }
}

/// Gives anonymous voices the names of the call tiles they spoke under, divides a voice that several people
/// share, and marks the user. A real call marks people late and now and then marks the wrong one, so a voice
/// follows the tile that holds most of its time. Names and words the user chose, a known local identity and
/// the voice profile never change.
nonisolated enum MeetingCallSpeakerNamer {
    static let source = "call.activeSpeaker"
    static let minimumSeconds = 3.0
    /// Of the time the call marked anybody while the voice spoke.
    static let minimumShare = 0.7
    /// Of everything the voice said. Markers come late and miss short remarks.
    static let minimumCoverage = 0.4
    /// The same for the only other tile of a call of two: an open microphone says less than a marker.
    static let minimumPresence = 0.7
    /// A smaller remote voice is a fragment, not a second person.
    static let minimumVoiceShare = 0.1
    static let minimumSplitSeconds = 2.0
    static let phrasePause = 0.5
    static let markerDelay = 1.5
    static let maximumOtherVoiceSeconds = 1.0

    private typealias Timeline = MeetingCallSpeakerTimeline
    private typealias Span = (start: TimeInterval, end: TimeInterval)

    private struct Voice {
        let index: Int
        let segments: [MeetingTranscriptSegment]
        let seconds: TimeInterval
        /// The track that holds most of the voice.
        let track: MeetingAudioTrackKind?
    }

    private struct Match {
        var name: String?
        var best = 0.0
        /// Another person spoke with the same voice long enough to be told apart.
        var isMixed = false
    }

    @discardableResult
    static func applyTimeline(to session: inout MeetingSession, timeline: MeetingCallSpeakerTimeline, ownNames: [String] = [],
                              logger: (String) -> Void = { _ in }) -> Int {
        guard let origin = self.origin(of: session), !timeline.isEmpty,
              session.audioStorageMode != .memoryOnly, session.piiRedactionEnabled != true,
              session.maskSavedVoices != true, session.speakerLabelsEnabled != false else { return 0 }
        var timeline = timeline
        let voices = self.voices(in: session)
        let remote = voices.filter { $0.track == .applicationAudio }
        self.recognizeOwnTile(in: &timeline, voices: voices, session: session, ownNames: ownNames, origin: origin)
        let pairAllowed = session.effectiveApplicationAudioScope == .selectedApplication &&
            session.capturedApplication?.capturesAllInstances != true && (session.capturedApplication?.processID ?? 0) > 1
        let remoteSeconds = remote.reduce(0) { $0 + $1.seconds }
        let mainVoices = remote.filter { $0.seconds >= max(self.minimumSeconds, self.minimumVoiceShare * remoteSeconds) }
        let isCallOfTwo = pairAllowed && mainVoices.count == 1 && timeline.hasOneOtherPerson
        // The only other person is the main voice of the call. Somebody beside them needs a marker.
        let main = isCallOfTwo ? mainVoices.first?.index : nil
        let turns = timeline.turns.filter { $0.evidence == .marker || ($0.evidence == .pair && pairAllowed) }

        let taken = Set(session.activeSpeakers.map { Timeline.key($0.displayName) })
        var names: [Int: String] = [:]
        var mixed: [Int] = []
        for voice in voices where self.canName(session.speakers[voice.index], segments: voice.segments) {
            // The microphone also hears the call. Such a voice needs the user's tile to compare with.
            let match: Match
            if voice.track == .applicationAudio {
                match = self.match(voice.segments, turns: voice.index == main ? timeline.turns : turns, origin: origin,
                                   excluded: timeline.excluded, isOnlyOther: voice.index == main)
                // With the user's tile unknown its words would go to a stranger with the user's name.
                if match.isMixed, timeline.knowsOwnTile { mixed.append(voice.index) }
            } else if voice.track == .microphone, timeline.knowsOwnTile, !timeline.marksOnlyCallAudio {
                // Being the only other person in the call says nothing about who spoke at this Mac.
                match = self.match(voice.segments, turns: turns.filter { $0.evidence == .marker }, origin: origin,
                                   excluded: timeline.excluded, own: timeline.ownTurns)
            } else {
                continue
            }
            if let name = match.name, !taken.contains(Timeline.key(name)) { names[voice.index] = name }
        }
        for (index, name) in names { self.assign(name, to: index, in: &session) }
        var named = names.count
        var moved = 0

        let microphone = voices.filter { $0.track == .microphone && names[$0.index] == nil }
        if !session.speakers.contains(where: \.isLocalUser),
           let user = self.userVoice(among: microphone, in: session, origin: origin, timeline: timeline,
                                     remote: isCallOfTwo ? remote : nil) {
            try? session.setLocalUserSpeaker(id: session.speakers[user.index].id, speakerNameFormat: AppLocalization.text("Speaker %lld"))
        }
        for index in mixed {
            let result = self.split(index, turns: turns, excluded: timeline.excluded, timeline: timeline, origin: origin, in: &session)
            named += result.people
            moved += result.moved
        }
        // The call's sound never holds the user, so words there under another tile belong to that person.
        if timeline.knowsOwnTile, let user = session.speakers.firstIndex(where: { $0.isLocalUser && $0.mergedIntoSpeakerID == nil }) {
            let result = self.split(user, turns: turns, excluded: timeline.excluded, timeline: timeline, origin: origin,
                                    allowsDelay: false, in: &session)
            named += result.people
            moved += result.moved
        }
        logger("call_names voices=\(voices.count) remote=\(remote.count) turns=\(timeline.turns.count) own_turns=\(timeline.ownTurns.count) "
            + "own_tile=\(timeline.knowsOwnTile) two=\(isCallOfTwo) named=\(named) mixed=\(mixed.count) moved=\(moved) "
            + "you=\(session.speakers.contains(where: \.isLocalUser))")
        return named
    }

    // MARK: Voices

    private static func voices(in session: MeetingSession) -> [Voice] {
        let kinds = Dictionary(session.audioTracks.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        let spoken = Dictionary(grouping: session.transcriptSegments.lazy.filter {
            !$0.isEcho && $0.hasReadableContent && $0.speakerID != nil
        }, by: \.speakerID)
        return session.speakers.indices.compactMap { index in
            let speaker = session.speakers[index]
            guard speaker.mergedIntoSpeakerID == nil, let segments = spoken[speaker.id] else { return nil }
            var seconds: [MeetingAudioTrackKind: TimeInterval] = [:]
            var total = 0.0
            for segment in segments {
                let length = max(0, segment.end.seconds - segment.start.seconds)
                total += length
                if let kind = kinds[segment.sourceTrackID] { seconds[kind, default: 0] += length }
            }
            let track = seconds.first { $0.value > 0 && $0.value >= self.minimumShare * total }?.key
            return Voice(index: index, segments: segments.sorted { $0.start < $1.start }, seconds: total, track: track)
        }
    }

    /// A lone invitee is a suggestion. It gives way to the tiles, unlike a confirmed, rejected or edited name.
    private static func canName(_ speaker: MeetingSessionSpeaker, segments: [MeetingTranscriptSegment]) -> Bool {
        let unconfirmedInvite = speaker.identityCandidates.count == 1 && speaker.identityCandidates.first.map {
            $0.source == MeetingCalendarSpeakerNamer.oneOnOneSource && $0.displayName == speaker.displayName
                && !$0.rejected && $0.confirmedAt == nil
        } == true
        return !speaker.isLocalUser && speaker.usesCustomDisplayName != true && speaker.identityIsProvisional != true
            && ((speaker.identityCandidates.isEmpty && speaker.generatedParticipantNumber != nil) || unconfirmedInvite)
            && !segments.contains { $0.isUserSpeakerAssigned == true }
    }

    private static func isCertain(_ segment: MeetingTranscriptSegment) -> Bool {
        segment.status == .final && segment.completeness == .complete && segment.overlap == .none
            && (segment.attributionState == nil || segment.attributionState == .assigned)
            && segment.start.timescale > 0 && segment.end.timescale > 0 && segment.start.value >= 0
    }

    // MARK: Matching

    /// Uncertain speech counts as speech, never as evidence. `own` competes for a voice the microphone heard.
    /// `isOnlyOther` is the voice of a call where every reading showed the same single other person.
    private static func match(_ segments: [MeetingTranscriptSegment], turns: [MeetingCallSpeakerTimeline.Turn], origin: TimeInterval,
                              excluded: Set<String>, own: [MeetingCallSpeakerTimeline.Turn] = [], isOnlyOther: Bool = false) -> Match {
        var marked: [String: TimeInterval] = [:]
        var context: [String: TimeInterval] = [:]
        var presence = 0.0
        var ownSeconds = 0.0
        var duration = 0.0
        var through = origin
        for segment in segments {
            // Overlapping words cannot count the same interval twice.
            let span = (start: max(through, origin + segment.start.seconds), end: origin + segment.end.seconds)
            guard span.end > span.start else { continue }
            through = span.end
            duration += span.end - span.start
            guard self.isCertain(segment) else { continue }
            self.visit(span, in: turns) { turn, seconds in
                if turn.evidence == .pair, !isOnlyOther { context[turn.name, default: 0] += seconds } else { marked[turn.name, default: 0] += seconds }
                if turn.evidence != .marker, isOnlyOther { presence += seconds }
            }
            self.visit(span, in: own) { ownSeconds += $1 }
        }
        // A confirmed pair supports the same voice after the call grows, but never replaces the markers themselves.
        guard let best = marked.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), best.value >= self.minimumSeconds else { return Match() }
        let supported = best.value + (context[best.key] ?? 0)
        let everyone = marked.values.reduce(0, +) + context.values.reduce(0, +) + ownSeconds
        let holdsShare = supported >= self.minimumShare * everyone
        var match = Match(best: best.value, isMixed: !holdsShare || everyone - supported >= self.minimumSeconds)
        if holdsShare, supported >= (presence > 0 ? self.minimumPresence : self.minimumCoverage) * duration,
           !excluded.contains(MeetingCallSpeakerTimeline.key(best.key)) { match.name = best.key }
        return match
    }

    private static func visit(_ span: Span, in turns: [MeetingCallSpeakerTimeline.Turn],
                              _ body: (MeetingCallSpeakerTimeline.Turn, TimeInterval) -> Void) {
        var index = self.firstTurn(endingAfter: span.start, in: turns)
        while index < turns.count, turns[index].start < span.end {
            body(turns[index], min(span.end, turns[index].end) - max(span.start, turns[index].start))
            index += 1
        }
    }

    private static func seconds(of segments: [MeetingTranscriptSegment], in turns: [MeetingCallSpeakerTimeline.Turn],
                                origin: TimeInterval) -> TimeInterval {
        var total = 0.0
        for segment in segments {
            self.visit((start: origin + segment.start.seconds, end: origin + segment.end.seconds), in: turns) { total += $1 }
        }
        return total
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

    // MARK: The user

    /// A call that does not show the user's tile still tells it: by the name the user gave for calls, or because
    /// only their microphone voice speaks under it. A namesake whose voice comes from the call is somebody else.
    private static func recognizeOwnTile(in timeline: inout MeetingCallSpeakerTimeline, voices: [Voice], session: MeetingSession,
                                         ownNames: [String], origin: TimeInterval) {
        guard !timeline.knowsOwnTile else { return }
        let turns = timeline.turns.filter { $0.evidence == .marker }
        let remote = voices.filter { $0.track == .applicationAudio }
        let heardFromCall = Set(remote.compactMap {
            self.match($0.segments, turns: turns, origin: origin, excluded: timeline.excluded).name
        }.map(Timeline.key))
        let saved = Set(ownNames.map(Timeline.key)).intersection(timeline.otherKeys).subtracting(heardFromCall)
        if saved.count == 1, let name = saved.first { return timeline.recognizeOwn(name) }
        let microphone = voices.filter { $0.track == .microphone }
        let known = microphone.filter { session.speakers[$0.index].isLocalUser }
        // Fragments match nothing and an echo has the name of a voice of the call, so neither hides the user.
        var held: [String: TimeInterval] = [:]
        for voice in known.isEmpty ? microphone : known {
            let match = self.match(voice.segments, turns: turns, origin: origin, excluded: timeline.excluded)
            if let name = match.name, !heardFromCall.contains(Timeline.key(name)) { held[name, default: 0] += match.best }
        }
        guard let (name, seconds) = held.max(by: { $0.value < $1.value }),
              seconds >= self.minimumShare * held.values.reduce(0, +) else { return }
        let tile = turns.filter { $0.name == name }
        let fromCall = remote.reduce(0) { $0 + self.seconds(of: $1.segments, in: tile, origin: origin) }
        guard fromCall < self.minimumSeconds || seconds >= self.minimumShare * (seconds + fromCall) else { return }
        timeline.recognizeOwn(name)
    }

    /// The call marks one tile for everyone at the same microphone, so it cannot tell two
    /// people in a room apart. With a second voice there nobody is marked.
    private static func userVoice(among microphone: [Voice], in session: MeetingSession, origin: TimeInterval,
                                  timeline: MeetingCallSpeakerTimeline, remote: [Voice]?) -> Voice? {
        let everyone = microphone.reduce(0) { $0 + $1.seconds }
        let voices = microphone.filter { $0.seconds >= max(self.maximumOtherVoiceSeconds, self.minimumVoiceShare * everyone) }
        guard voices.count == 1, let voice = voices.first else { return nil }
        let speaker = session.speakers[voice.index]
        guard speaker.usesCustomDisplayName != true, speaker.identityCandidates.isEmpty, speaker.generatedParticipantNumber != nil,
              speaker.identityIsProvisional != true, !voice.segments.contains(where: { $0.isUserSpeakerAssigned == true }) else { return nil }
        let certain = voice.segments.filter(self.isCertain)
        let duration = certain.reduce(0) { $0 + $1.end.seconds - $1.start.seconds }
        let own = self.seconds(of: certain, in: timeline.ownTurns, origin: origin)
        let others = self.seconds(of: certain, in: timeline.turns.filter { $0.evidence == .marker }, origin: origin)
        if own >= self.minimumSeconds, own >= self.minimumCoverage * duration, own >= self.minimumShare * (own + others) { return voice }
        // In a call of two the other person is the voice of the call. A microphone voice that mostly repeats it is its echo.
        guard let remote, duration >= self.minimumSeconds, others < self.minimumSeconds || own >= self.minimumShare * (own + others) else { return nil }
        let heard = remote.flatMap(\.segments).sorted { $0.start < $1.start }
        var echo: [MeetingCallSpeakerTimeline.Turn] = []
        for segment in heard {
            let start = max(origin + segment.start.seconds, echo.last?.end ?? 0)
            let end = origin + segment.end.seconds
            if end > start { echo.append(.init(name: "", start: start, end: end)) }
        }
        return self.seconds(of: certain, in: echo, origin: origin) < 0.5 * duration ? voice : nil
    }

    // MARK: Dividing a voice

    private static func speaker(of span: Span, turns: [MeetingCallSpeakerTimeline.Turn], timeline: MeetingCallSpeakerTimeline,
                                allowsDelay: Bool) -> String? {
        var totals: [String: TimeInterval] = [:]
        self.visit(span, in: turns) { totals[$0.name, default: 0] += $1 }
        if let best = totals.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), best.value > 0 {
            return best.value >= self.minimumShare * totals.values.reduce(0, +) ? best.key : nil
        }
        // The call marks a person a moment after they start talking.
        let next = self.firstTurn(endingAfter: span.end, in: turns)
        guard allowsDelay, next < turns.count, turns[next].start - span.end <= self.markerDelay,
              !timeline.isInterrupted(from: span.start, to: turns[next].end) else { return nil }
        return turns[next].name
    }

    /// Gives the call's words of one voice to the tiles they were said under, a whole phrase at a time where one tile
    /// holds it. Words without a tile and words the user assigned stay.
    private static func split(_ index: Int, turns: [MeetingCallSpeakerTimeline.Turn], excluded: Set<String>,
                              timeline: MeetingCallSpeakerTimeline, origin: TimeInterval, allowsDelay: Bool = true,
                              in session: inout MeetingSession) -> (people: Int, moved: Int) {
        let voice = session.speakers[index].id
        let callTracks = Set(session.audioTracks.filter { $0.kind == .applicationAudio }.map(\.id))
        let words = session.transcriptSegments.indices.filter {
            let segment = session.transcriptSegments[$0]
            return segment.speakerID == voice && !segment.isEcho && segment.isUserSpeakerAssigned != true
                && segment.status == .final && segment.attributionState != .timingUncertain && callTracks.contains(segment.sourceTrackID)
        }.sorted { session.transcriptSegments[$0].start < session.transcriptSegments[$1].start }
        let times: [Span] = words.map {
            (start: origin + session.transcriptSegments[$0].start.seconds, end: origin + session.transcriptSegments[$0].end.seconds)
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
        // Two people in a call are context. Only time the call marked can take words from a voice.
        var marked: [String: TimeInterval] = [:]
        for time in times { self.visit(time, in: turns) { if $0.evidence != .pair { marked[$0.name, default: 0] += $1 } } }
        var names = [String?](repeating: nil, count: words.count)
        var totals: [String: TimeInterval] = [:]
        for phrase in phrases {
            let whole = (start: times[phrase.lowerBound].start, end: times[phrase.upperBound - 1].end)
            let common = self.speaker(of: whole, turns: turns, timeline: timeline, allowsDelay: allowsDelay)
            for position in phrase {
                guard let name = common ?? self.speaker(of: times[position], turns: turns, timeline: timeline, allowsDelay: allowsDelay),
                      !excluded.contains(MeetingCallSpeakerTimeline.key(name)) else { continue }
                names[position] = name
                totals[name, default: 0] += max(0, times[position].end - times[position].start)
            }
        }
        var targets: [String: SessionSpeakerID] = [:]
        var people = 0
        var moved = 0
        for (position, name) in names.enumerated() {
            guard let name, min(totals[name] ?? 0, marked[name] ?? 0) >= self.minimumSplitSeconds else { continue }
            if targets[name] == nil {
                let key = MeetingCallSpeakerTimeline.key(name)
                if let known = session.activeSpeakers.first(where: { !$0.isLocalUser && MeetingCallSpeakerTimeline.key($0.displayName) == key }) {
                    targets[name] = known.id
                } else if session.speakers.count < MeetingSessionSpeaker.maximumParticipants {
                    let number = (session.speakers.compactMap(\.generatedParticipantNumber).max() ?? 0) + 1
                    let person = MeetingSessionSpeaker(id: UUID(), displayName: name, diarizationClusterID: nil, trackKind: .applicationAudio,
                                                       isLocalUser: false, identityCandidates: [], generatedParticipantNumber: number)
                    session.speakers.append(person)
                    self.assign(name, to: session.speakers.count - 1, in: &session)
                    targets[name] = person.id
                    people += 1
                }
            }
            // The same durable assignment as a correction by hand: rebuilding the paragraphs must not undo it.
            if let target = targets[name], target != voice, session.reassignValidatedSegment(at: words[position], to: target) { moved += 1 }
        }
        return (people, moved)
    }

    private static func origin(of session: MeetingSession) -> TimeInterval? {
        let timebase = session.timebase
        guard session.mode == .onlineCall, timebase.machTimebaseNumerator > 0, timebase.machTimebaseDenominator > 0 else { return nil }
        return Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
            / Double(timebase.machTimebaseDenominator) / 1_000_000_000
    }

    private static func assign(_ name: String, to index: Int, in session: inout MeetingSession) {
        session.speakers[index].displayName = name
        session.speakers[index].identityCandidates = [MeetingIdentityCandidate(
            id: UUID(),
            displayName: name,
            source: self.source,
            rejected: false,
            confirmedAt: nil
        )]
    }
}
#endif
