#if os(macOS)
import Foundation

nonisolated struct MeetingZoomCallRoster: Equatable, Sendable {
    var startedAt: Date
    var endedAt: Date
    var names: Set<String> = []
    var largestCount = 0
    var ownNames: Set<String> = []

    func merging(_ other: Self) -> Self {
        Self(
            startedAt: min(self.startedAt, other.startedAt),
            endedAt: max(self.endedAt, other.endedAt),
            names: self.names.union(other.names),
            largestCount: max(self.largestCount, other.largestCount),
            ownNames: self.ownNames.union(other.ownNames)
        )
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
