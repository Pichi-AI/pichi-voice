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
        let heard = session.transcriptSegments.filter { !$0.isEcho }
        let segments = Dictionary(grouping: heard.filter { $0.speakerID != nil }, by: \.speakerID)
        let voices = session.speakers.indices.filter {
            let speaker = session.speakers[$0]
            return speaker.mergedIntoSpeakerID == nil && !speaker.isLocalUser && segments[speaker.id] != nil
        }
        var named = 0
        var details: [String] = []
        var ownVoice: (id: SessionSpeakerID, best: TimeInterval)?
        for (number, index) in voices.enumerated() {
            let speaker = session.speakers[index]
            let spoken = (segments[speaker.id] ?? []).map {
                (start: origin + $0.start.seconds, end: origin + $0.end.seconds)
            }
            let match = self.match(for: spoken, in: timeline)
            var outcome = match.outcome
            if !self.isUnnamed(speaker) {
                outcome = .alreadyNamed
            } else if speaker.trackKind == .microphone, timeline.ownNames.isEmpty {
                outcome = .ownNameUnknown
            }
            if outcome == .named, let name = match.name {
                self.assign(name, source: self.source, to: index, in: &session)
                named += 1
            }
            if outcome == .ownName, speaker.trackKind == .microphone, match.best > ownVoice?.best ?? 0 {
                ownVoice = (id: speaker.id, best: match.best)
            }
            details.append("call_voice v\(number + 1) track=\(speaker.trackKind.rawValue) outcome=\(outcome.rawValue) "
                + "spoken=\(Int(match.spoken)) marked=\(Int(match.marked)) best=\(Int(match.best))")
        }
        var marksUser = false
        if let ownVoice, !session.activeSpeakers.contains(where: \.isLocalUser) {
            marksUser = (try? session.setLocalUserSpeaker(
                id: ownVoice.id,
                speakerNameFormat: AppLocalization.text("Speaker %lld")
            )) != nil
        }
        logger("call_names voices=\(voices.count) named=\(named) turns=\(timeline.turns.count) own=\(!timeline.ownNames.isEmpty) you=\(marksUser) "
            + "speakers=\(session.speakers.count) segments=\(heard.count) unassigned=\(heard.filter { $0.speakerID == nil }.count)")
        details.prefix(12).forEach(logger)
        return named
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

    static func match(for spoken: [(start: TimeInterval, end: TimeInterval)], in timeline: MeetingCallSpeakerTimeline) -> Match {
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
        let duration = spoken.reduce(0) { $0 + max(0, $1.end - $1.start) }
        guard let best = totals.max(by: { $0.value < $1.value }), best.value > 0 else {
            return Match(outcome: .notMarked, spoken: duration)
        }
        let marked = totals.values.reduce(0, +)
        let outcome: Outcome
        if timeline.sharedNames.contains(best.key) {
            outcome = .sharedName
        } else if best.value < self.minimumSeconds {
            outcome = .tooShort
        } else if best.value < self.minimumShare * marked {
            outcome = .severalPeople
        } else if best.value < self.minimumCoverage * duration {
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
