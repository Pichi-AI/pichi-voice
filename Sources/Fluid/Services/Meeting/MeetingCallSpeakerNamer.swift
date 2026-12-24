#if os(macOS)
import Foundation

enum MeetingCallSpeakerNamer {
    static let source = "call.activeSpeaker"
    static let minimumSeconds = 3.0
    static let minimumShare = 0.7
    static let minimumCoverage = 0.4

    static func applyNames(to session: inout MeetingSession, settings: SettingsStore) {
        MeetingZoomSpeakerNamer.applyNames(to: &session, settings: settings)
        self.applyTimeline(to: &session)
    }

    @discardableResult
    static func applyTimeline(
        to session: inout MeetingSession,
        timelines: MeetingCallSpeakerTimelineStore = .shared,
        logger: (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingCallSpeakerNamer") }
    ) -> Int {
        let timebase = session.timebase
        guard session.mode == .onlineCall, timebase.machTimebaseDenominator > 0 else { return 0 }
        let origin = Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
            / Double(timebase.machTimebaseDenominator) / 1_000_000_000
        guard let timeline = timelines.timeline(from: origin, to: origin + session.duration) else { return 0 }
        let segments = Dictionary(grouping: session.transcriptSegments.filter { !$0.isEcho && $0.speakerID != nil }, by: \.speakerID)
        let voices = session.speakers.indices.filter {
            let speaker = session.speakers[$0]
            return speaker.mergedIntoSpeakerID == nil && speaker.trackKind == .applicationAudio && segments[speaker.id] != nil
        }
        var named = 0
        for index in voices where self.isUnnamed(session.speakers[index]) {
            let spoken = (segments[session.speakers[index].id] ?? []).map {
                (start: origin + $0.start.seconds, end: origin + $0.end.seconds)
            }
            guard let name = self.name(for: spoken, in: timeline) else { continue }
            self.assign(name, source: self.source, to: index, in: &session)
            named += 1
        }
        logger("call_names voices=\(voices.count) named=\(named) turns=\(timeline.turns.count) own=\(!timeline.ownNames.isEmpty)")
        return named
    }

    static func name(for spoken: [(start: TimeInterval, end: TimeInterval)], in timeline: MeetingCallSpeakerTimeline) -> String? {
        var totals: [String: TimeInterval] = [:]
        for part in spoken {
            var low = 0
            var high = timeline.turns.count
            while low < high {
                let middle = (low + high) / 2
                if timeline.turns[middle].end <= part.start { low = middle + 1 } else { high = middle }
            }
            while low < timeline.turns.count, timeline.turns[low].start < part.end {
                let turn = timeline.turns[low]
                totals[turn.name, default: 0] += max(0, min(part.end, turn.end) - max(part.start, turn.start))
                low += 1
            }
        }
        guard let best = totals.max(by: { $0.value < $1.value }), best.value >= self.minimumSeconds,
              best.value >= self.minimumShare * totals.values.reduce(0, +),
              best.value >= self.minimumCoverage * spoken.reduce(0, { $0 + max(0, $1.end - $1.start) }),
              !timeline.ownNames.contains(best.key), !timeline.sharedNames.contains(best.key)
        else { return nil }
        return best.key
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
