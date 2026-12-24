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
    private(set) var coversOnlyCallAudio = false

    init(
        startedAt: TimeInterval,
        ownNames: Set<String> = [],
        sharedNames: Set<String> = [],
        coversOnlyCallAudio: Bool = false
    ) {
        self.startedAt = startedAt
        self.endedAt = startedAt
        self.ownNames = ownNames
        self.sharedNames = sharedNames
        self.coversOnlyCallAudio = coversOnlyCallAudio
    }

    mutating func addTurn(_ name: String?, from start: TimeInterval, to end: TimeInterval) {
        guard start >= self.startedAt, end > start else { return }
        self.endedAt = max(self.endedAt, end)
        guard let name else { return }
        if let last = self.turns.indices.last, self.turns[last].name == name, self.turns[last].end == start {
            self.turns[last].end = end
        } else if self.turns.count < Self.maximumTurns {
            self.turns.append(Turn(name: name, start: start, end: end))
        }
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
        self.addTurn(name, from: previous, to: time)
    }

    func merging(_ other: Self) -> Self {
        var result = Self(startedAt: min(self.startedAt, other.startedAt))
        result.endedAt = max(self.endedAt, other.endedAt)
        result.turns = (self.turns + other.turns).sorted { $0.start < $1.start }
        result.ownNames = self.ownNames.union(other.ownNames)
        result.sharedNames = self.sharedNames.union(other.sharedNames)
        result.coversOnlyCallAudio = self.coversOnlyCallAudio || other.coversOnlyCallAudio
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
