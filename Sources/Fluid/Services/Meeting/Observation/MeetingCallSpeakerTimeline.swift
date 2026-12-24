#if os(macOS)
import Foundation

nonisolated struct MeetingCallSpeakerTimeline: Equatable, Sendable {
    struct Turn: Equatable, Sendable {
        let name: String
        var start: TimeInterval
        var end: TimeInterval
    }

    static let maximumTurns = 20_000
    static let maximumSampleGap = 2.0

    let startedAt: TimeInterval
    private(set) var endedAt: TimeInterval
    private(set) var turns: [Turn] = []
    private(set) var ownNames: Set<String> = []
    private(set) var sharedNames: Set<String> = []

    init(startedAt: TimeInterval) {
        self.startedAt = startedAt
        self.endedAt = startedAt
    }

    mutating func add(_ tiles: [MeetingCallSpeakerTile], at time: TimeInterval) {
        let previous = self.endedAt
        guard time >= previous else { return }
        self.endedAt = time
        let names = tiles.compactMap(\.name)
        self.sharedNames.formUnion(Dictionary(grouping: names) { $0 }.filter { $0.value.count > 1 }.keys)
        self.ownNames.formUnion(tiles.filter(\.isOwn).compactMap(\.name))
        let speaking = tiles.filter(\.isSpeaking)
        guard time - previous <= Self.maximumSampleGap, speaking.count == 1, let name = speaking[0].name else { return }
        if let last = self.turns.indices.last, self.turns[last].name == name, self.turns[last].end == previous {
            self.turns[last].end = time
        } else if self.turns.count < Self.maximumTurns {
            self.turns.append(Turn(name: name, start: previous, end: time))
        }
    }

    func merging(_ other: Self) -> Self {
        var result = Self(startedAt: min(self.startedAt, other.startedAt))
        result.endedAt = max(self.endedAt, other.endedAt)
        result.turns = (self.turns + other.turns).sorted { $0.start < $1.start }
        result.ownNames = self.ownNames.union(other.ownNames)
        result.sharedNames = self.sharedNames.union(other.sharedNames)
        return result
    }
}

final nonisolated class MeetingCallSpeakerTimelineStore: @unchecked Sendable {
    static let shared = MeetingCallSpeakerTimelineStore()
    static let limit = 8

    private let lock = NSLock()
    private var timelines: [MeetingCallSpeakerTimeline] = []

    func add(_ timeline: MeetingCallSpeakerTimeline) {
        self.lock.withLock {
            self.timelines.append(timeline)
            self.timelines.removeFirst(max(0, self.timelines.count - Self.limit))
        }
    }

    func timeline(from start: TimeInterval, to end: TimeInterval) -> MeetingCallSpeakerTimeline? {
        self.lock.withLock {
            let matching = self.timelines.filter { $0.startedAt < end && $0.endedAt > start }
            guard let first = matching.first else { return nil }
            return matching.dropFirst().reduce(first) { $0.merging($1) }
        }
    }
}
#endif
