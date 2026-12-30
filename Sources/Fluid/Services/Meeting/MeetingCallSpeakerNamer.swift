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

/// Name only an existing anonymous remote identity. Neither the acoustic
/// assignment nor the user's corrections, local identity or voice profile change.
nonisolated enum MeetingCallSpeakerNamer {
    static let source = "call.activeSpeaker"
    static let minimumSeconds = 3.0
    static let minimumCoverage = 0.7

    @discardableResult
    static func applyTimeline(to session: inout MeetingSession, timeline: MeetingCallSpeakerTimeline) -> Int {
        guard let origin = self.origin(of: session), !timeline.turns.isEmpty,
              session.audioStorageMode != .memoryOnly, session.piiRedactionEnabled != true,
              session.maskSavedVoices != true, session.speakerLabelsEnabled != false else { return 0 }
        let remote = Set(session.audioTracks.filter { $0.kind == .applicationAudio }.map(\.id))
        let pairAllowed = session.effectiveApplicationAudioScope == .selectedApplication &&
            session.capturedApplication?.capturesAllInstances != true && (session.capturedApplication?.processID ?? 0) > 1
        let spoken = Dictionary(grouping: session.transcriptSegments.lazy.filter {
            !$0.isEcho && $0.hasReadableContent && $0.speakerID != nil
        }, by: \.speakerID)
        var candidates: [Int: String] = [:]
        var used = Set(session.activeSpeakers.map { MeetingCallSpeakerTimeline.key($0.displayName) })
        var claimed = Set<String>()
        for index in session.speakers.indices {
            let speaker = session.speakers[index]
            guard speaker.mergedIntoSpeakerID == nil, let segments = spoken[speaker.id],
                  segments.allSatisfy({ remote.contains($0.sourceTrackID) }),
                  let name = self.match(for: segments, origin: origin, in: timeline, pairAllowed: pairAllowed) else { continue }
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
        return count
    }

    private static func match(for segments: [MeetingTranscriptSegment], origin: TimeInterval,
                              in timeline: MeetingCallSpeakerTimeline, pairAllowed: Bool) -> String? {
        var candidate: String?
        var marked = 0.0
        var coverage = 0.0
        var duration = 0.0
        var through = origin
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            guard segment.status == .final, segment.completeness == .complete, segment.overlap == .none,
                  segment.attributionState == nil || segment.attributionState == .assigned,
                  segment.start.timescale > 0, segment.end.timescale > 0, segment.start.value >= 0 else { return nil }
            // Overlapping words cannot count the same interval twice.
            let start = max(through, origin + segment.start.seconds)
            let end = origin + segment.end.seconds
            guard end > start else { continue }
            through = end
            duration += end - start
            var index = self.firstTurn(endingAfter: start, in: timeline)
            while index < timeline.turns.count, timeline.turns[index].start < end {
                let turn = timeline.turns[index]
                index += 1
                if turn.pairContext && !pairAllowed { continue }
                guard candidate == nil || candidate == turn.name else { return nil }
                candidate = turn.name
                let seconds = max(0, min(end, turn.end) - max(start, turn.start))
                if !turn.pairContext { marked += seconds }
                coverage += seconds
            }
        }
        // Context from a pair can support the same voice after the call grows,
        // but cannot replace the minimum duration of explicit speech markers.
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

    private static func firstTurn(endingAfter time: TimeInterval, in timeline: MeetingCallSpeakerTimeline) -> Int {
        var low = 0
        var high = timeline.turns.count
        while low < high {
            let middle = (low + high) / 2
            if timeline.turns[middle].end <= time { low = middle + 1 } else { high = middle }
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
