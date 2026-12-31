#if os(macOS)
import Foundation

nonisolated extension MeetingCallSpeakerMonitor {
    func naming(for sessionID: MeetingSessionID) -> @Sendable (inout MeetingSession) -> Void {
        { session in
            guard self.sessionID == sessionID, session.id == sessionID, session.profileOwnership == self.ownership,
                  !Task.isCancelled, let timeline = self.takeTimeline() else { return }
            MeetingCallSpeakerNamer.applyTimeline(to: &session, timeline: timeline)
        }
    }
}

/// Name only an existing anonymous remote identity, and mark an anonymous microphone
/// voice as the user only while the call marked the user's own tile. Neither the acoustic
/// assignment nor the user's corrections, a known local identity or the voice profile change.
nonisolated enum MeetingCallSpeakerNamer {
    static let source = "call.activeSpeaker"
    static let minimumSeconds = 3.0
    static let minimumCoverage = 0.7
    static let maximumOtherVoiceSeconds = 1.0

    @discardableResult
    static func applyTimeline(to session: inout MeetingSession, timeline: MeetingCallSpeakerTimeline) -> Int {
        guard let origin = self.origin(of: session), !timeline.isEmpty,
              session.audioStorageMode != .memoryOnly, session.piiRedactionEnabled != true,
              session.maskSavedVoices != true, session.speakerLabelsEnabled != false else { return 0 }
        let remote = Set(session.audioTracks.filter { $0.kind == .applicationAudio }.map(\.id))
        let pairAllowed = session.effectiveApplicationAudioScope == .selectedApplication &&
            session.capturedApplication?.capturesAllInstances != true && (session.capturedApplication?.processID ?? 0) > 1
        let spoken = Dictionary(grouping: session.transcriptSegments.lazy.filter {
            !$0.isEcho && $0.hasReadableContent && $0.speakerID != nil
        }, by: \.speakerID)
        let remoteVoices = session.speakers.lazy.filter { speaker in
            spoken[speaker.id]?.contains { remote.contains($0.sourceTrackID) } == true
        }.count
        let isCallOfTwo = pairAllowed && remoteVoices == 1 && timeline.hasOneOtherPerson
        var candidates: [Int: String] = [:]
        var used = Set(session.activeSpeakers.map { MeetingCallSpeakerTimeline.key($0.displayName) })
        var claimed = Set<String>()
        for index in session.speakers.indices {
            let speaker = session.speakers[index]
            guard speaker.mergedIntoSpeakerID == nil, let segments = spoken[speaker.id],
                  segments.allSatisfy({ remote.contains($0.sourceTrackID) }),
                  let name = self.match(for: segments, origin: origin, in: timeline,
                                        pairAllowed: pairAllowed, isCallOfTwo: isCallOfTwo) else { continue }
            let key = MeetingCallSpeakerTimeline.key(name)
            if !claimed.insert(key).inserted { used.insert(key) }
            // A lone invitee is a suggestion. Preserve it when it agrees with
            // the tiles, and never replace a confirmed, rejected or edited name.
            let unconfirmedInvite = speaker.identityCandidates.count == 1 && speaker.identityCandidates.first.map {
                $0.source == MeetingCalendarSpeakerNamer.oneOnOneSource && $0.displayName == speaker.displayName
                    && !$0.rejected && $0.confirmedAt == nil
            } == true
            guard !speaker.isLocalUser, speaker.usesCustomDisplayName != true,
                  (speaker.identityCandidates.isEmpty && speaker.generatedParticipantNumber != nil) || unconfirmedInvite,
                  speaker.identityIsProvisional != true,
                  !segments.contains(where: { $0.isUserSpeakerAssigned == true }) else { continue }
            candidates[index] = name
        }
        var count = 0
        for (index, name) in candidates where !used.contains(MeetingCallSpeakerTimeline.key(name)) {
            self.assign(name, source: self.source, to: index, in: &session)
            count += 1
        }
        if let user = self.userVoice(in: session, spoken: spoken, origin: origin, timeline: timeline) {
            try? session.setLocalUserSpeaker(id: user, speakerNameFormat: AppLocalization.text("Speaker %lld"))
        }
        return count
    }

    /// The call marks one tile for everyone at the same microphone, so it cannot tell two
    /// people in a room apart. With a second voice there nobody is marked.
    private static func userVoice(in session: MeetingSession, spoken: [SessionSpeakerID?: [MeetingTranscriptSegment]],
                                  origin: TimeInterval, timeline: MeetingCallSpeakerTimeline) -> SessionSpeakerID? {
        guard !timeline.ownTurns.isEmpty, !session.speakers.contains(where: \.isLocalUser) else { return nil }
        let microphone = Set(session.audioTracks.filter { $0.kind == .microphone }.map(\.id))
        let othersTurns = timeline.turns.filter { $0.evidence == .marker }
        let voices = session.speakers.compactMap { speaker -> (speaker: MeetingSessionSpeaker, segments: [MeetingTranscriptSegment])? in
            guard speaker.mergedIntoSpeakerID == nil, let segments = spoken[speaker.id],
                  segments.contains(where: { microphone.contains($0.sourceTrackID) }) else { return nil }
            let seconds = segments.reduce(0) { $0 + max(0, $1.end.seconds - $1.start.seconds) }
            return seconds >= self.maximumOtherVoiceSeconds ? (speaker, segments) : nil
        }
        guard voices.count == 1, let (speaker, segments) = voices.first,
              segments.allSatisfy({ microphone.contains($0.sourceTrackID) && $0.isUserSpeakerAssigned != true }),
              speaker.usesCustomDisplayName != true, speaker.identityCandidates.isEmpty,
              speaker.generatedParticipantNumber != nil, speaker.identityIsProvisional != true else { return nil }
        var own = 0.0
        var others = 0.0
        var duration = 0.0
        var through = origin
        for segment in segments.sorted(by: { $0.start < $1.start }) where self.isCertain(segment) {
            let start = max(through, origin + segment.start.seconds)
            let end = origin + segment.end.seconds
            guard end > start else { continue }
            through = end
            duration += end - start
            own += self.seconds(from: start, to: end, in: timeline.ownTurns)
            others += self.seconds(from: start, to: end, in: othersTurns)
        }
        guard own >= self.minimumSeconds, own >= self.minimumCoverage * duration,
              own >= self.minimumCoverage * (own + others) else { return nil }
        return speaker.id
    }

    private static func isCertain(_ segment: MeetingTranscriptSegment) -> Bool {
        segment.status == .final && segment.completeness == .complete && segment.overlap == .none
            && (segment.attributionState == nil || segment.attributionState == .assigned)
            && segment.start.timescale > 0 && segment.end.timescale > 0 && segment.start.value >= 0
    }

    private static func seconds(from start: TimeInterval, to end: TimeInterval,
                                in turns: [MeetingCallSpeakerTimeline.Turn]) -> TimeInterval {
        var index = self.firstTurn(endingAfter: start, in: turns)
        var total = 0.0
        while index < turns.count, turns[index].start < end {
            total += max(0, min(end, turns[index].end) - max(start, turns[index].start))
            index += 1
        }
        return total
    }

    private static func match(for segments: [MeetingTranscriptSegment], origin: TimeInterval,
                              in timeline: MeetingCallSpeakerTimeline, pairAllowed: Bool, isCallOfTwo: Bool) -> String? {
        var candidate: String?
        var marked = 0.0
        var coverage = 0.0
        var duration = 0.0
        var through = origin
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            guard self.isCertain(segment) else { return nil }
            // Overlapping words cannot count the same interval twice.
            let start = max(through, origin + segment.start.seconds)
            let end = origin + segment.end.seconds
            guard end > start else { continue }
            through = end
            duration += end - start
            var index = self.firstTurn(endingAfter: start, in: timeline.turns)
            while index < timeline.turns.count, timeline.turns[index].start < end {
                let turn = timeline.turns[index]
                index += 1
                if turn.evidence == .pair && !pairAllowed { continue }
                if turn.evidence == .onlyOther && !isCallOfTwo { continue }
                guard candidate == nil || candidate == turn.name else { return nil }
                candidate = turn.name
                let seconds = max(0, min(end, turn.end) - max(start, turn.start))
                if turn.evidence != .pair { marked += seconds }
                coverage += seconds
            }
        }
        // Context from a pair can support the same voice after the call grows,
        // but cannot replace the minimum duration of explicit speech markers. The only other
        // tile of a native call can, while the whole recording held one remote voice.
        guard let candidate, marked >= self.minimumSeconds, coverage >= self.minimumCoverage * duration,
              !timeline.excluded.contains(MeetingCallSpeakerTimeline.key(candidate)) else { return nil }
        return candidate
    }

    private static func origin(of session: MeetingSession) -> TimeInterval? {
        let timebase = session.timebase
        guard session.mode == .onlineCall, timebase.machTimebaseNumerator > 0, timebase.machTimebaseDenominator > 0 else { return nil }
        return Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
            / Double(timebase.machTimebaseDenominator) / 1_000_000_000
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

    private static func assign(_ name: String, source: String, to index: Int, in session: inout MeetingSession) {
        session.speakers[index].displayName = name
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
