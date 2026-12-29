#if os(macOS)
import Foundation

nonisolated struct MeetingZoomCallRoster: Equatable, Sendable {
    var startedAt: Date
    var endedAt: Date
    var names: Set<String> = []
    var largestCount = 0
    var ownNames: Set<String> = []
    var sharedNames: Set<String> = []
    var moments: [MeetingZoomSpeakingMoment] = []
    var resumes: [TimeInterval] = []

    func merging(_ other: Self) -> Self {
        Self(
            startedAt: min(self.startedAt, other.startedAt),
            endedAt: max(self.endedAt, other.endedAt),
            names: self.names.union(other.names),
            largestCount: max(self.largestCount, other.largestCount),
            ownNames: self.ownNames.union(other.ownNames),
            sharedNames: self.sharedNames.union(other.sharedNames),
            moments: (self.moments + other.moments).sorted { $0.start < $1.start },
            resumes: (self.resumes + other.resumes).sorted()
        )
    }

    func timeline(ownNames: Set<String>, includesOwnTurns: Bool = false) -> MeetingCallSpeakerTimeline? {
        guard let first = self.moments.first else { return nil }
        var timeline = MeetingCallSpeakerTimeline(
            startedAt: first.start,
            dates: DateInterval(start: self.startedAt, end: max(self.startedAt, self.endedAt)),
            ownNames: ownNames,
            sharedNames: self.sharedNames,
            coversOnlyCallAudio: true,
            resumes: self.resumes
        )
        for moment in self.moments {
            let own = includesOwnTurns ? moment.ownName(in: ownNames) : nil
            timeline.addTurn(own ?? moment.speaker(ownNames: ownNames), from: moment.start, to: moment.end)
        }
        return timeline
    }
}

nonisolated struct MeetingZoomSpeakingMoment: Equatable, Sendable {
    static let maximumCount = 20_000

    let start: TimeInterval
    var end: TimeInterval
    let framed: String?
    let openMicrophones: Set<String>?

    func speaker(ownNames: Set<String>) -> String? {
        if let framed { return ownNames.contains(framed) ? nil : framed }
        guard let others = self.openMicrophones?.subtracting(ownNames), others.count == 1 else { return nil }
        return others.first
    }

    func ownName(in ownNames: Set<String>) -> String? {
        if let framed { return ownNames.contains(framed) ? framed : nil }
        guard let open = self.openMicrophones, open.count == 1, let name = open.first else { return nil }
        return ownNames.contains(name) ? name : nil
    }
}

final nonisolated class MeetingZoomCallRosterStore: @unchecked Sendable {
    static let shared = MeetingZoomCallRosterStore()
    static let limit = 8

    private let lock = NSLock()
    private var rosters: [MeetingZoomCallRoster] = []

    func add(_ roster: MeetingZoomCallRoster) {
        self.lock.withLock {
            self.rosters.append(roster)
            self.rosters.removeFirst(max(0, self.rosters.count - Self.limit))
        }
    }

    func roster(from start: Date, to end: Date) -> MeetingZoomCallRoster? {
        self.lock.withLock {
            let matching = self.rosters.filter { $0.startedAt < end && $0.endedAt > start }
            guard let first = matching.first else { return nil }
            return matching.dropFirst().reduce(first) { $0.merging($1) }
        }
    }
}

nonisolated struct MeetingZoomOwnNameDetector {
    private struct Sample: Equatable {
        let own: MeetingZoomParticipant.Microphone
        let microphones: [String: MeetingZoomParticipant.Microphone]
    }

    private var previous: Sample?
    private var isSteady = false
    private var candidate: (name: String, sample: Sample)?

    mutating func observe(
        ownMicrophone: MeetingZoomParticipant.Microphone,
        tiles: [MeetingZoomParticipant]
    ) -> String? {
        let microphones = Dictionary(tiles.map { ($0.name, $0.microphone) }) { first, _ in first }
        guard ownMicrophone != .unknown, tiles.count >= 2, microphones.count == tiles.count,
              !microphones.values.contains(.unknown)
        else {
            self = Self()
            return nil
        }
        let sample = Sample(own: ownMicrophone, microphones: microphones)
        defer {
            self.isSteady = self.previous == sample
            self.previous = sample
        }
        if let candidate = self.candidate {
            self.candidate = nil
            if candidate.sample == sample { return candidate.name }
        }
        guard self.isSteady, let previous = self.previous, previous.own != sample.own,
              Set(previous.microphones.keys) == Set(microphones.keys)
        else { return nil }
        let changed = microphones.filter { previous.microphones[$0.key] != $0.value }
        guard changed.count == 1, let change = changed.first,
              change.value == sample.own, previous.microphones[change.key] == previous.own
        else { return nil }
        self.candidate = (change.key, sample)
        return nil
    }
}
#endif
