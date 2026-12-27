#if os(macOS)
import Foundation

nonisolated struct MeetingCallSpeakerTimeline: Equatable, Sendable {
    struct Turn: Equatable, Sendable {
        let name: String
        var start: TimeInterval
        var end: TimeInterval

        func outside(_ other: Self) -> [Self] {
            [
                Self(name: self.name, start: self.start, end: min(self.end, other.start)),
                Self(name: self.name, start: max(self.start, other.end), end: self.end),
            ].filter { $0.end > $0.start }
        }
    }

    struct Pair: Equatable, Sendable {
        let names: Set<String>
        let start: TimeInterval
        let end: TimeInterval
    }

    static let maximumTurns = 20_000
    static let maximumSampleGap = 2.0

    let startedAt: TimeInterval
    var dates: DateInterval
    private(set) var endedAt: TimeInterval
    private(set) var names: Set<String> = []
    private(set) var turns: [Turn] = []
    private(set) var pairTurns: [Turn] = []
    private(set) var undecidedPairs: [Pair] = []
    private(set) var ownNames: Set<String> = []
    private(set) var pairOwnNames: Set<String> = []
    private(set) var sharedNames: Set<String> = []
    private(set) var coversOnlyCallAudio = false
    private(set) var showsUser = true
    private(set) var resumes: [TimeInterval] = []

    init(
        startedAt: TimeInterval,
        dates: DateInterval,
        ownNames: Set<String> = [],
        sharedNames: Set<String> = [],
        coversOnlyCallAudio: Bool = false,
        showsUser: Bool = true,
        resumes: [TimeInterval] = []
    ) {
        self.startedAt = startedAt
        self.dates = dates
        self.endedAt = startedAt
        self.ownNames = ownNames
        self.sharedNames = sharedNames
        self.coversOnlyCallAudio = coversOnlyCallAudio
        self.showsUser = showsUser
        self.resumes = resumes
    }

    func isInterrupted(from start: TimeInterval, to end: TimeInterval) -> Bool {
        self.resumes.contains { start < $0 && $0 < end }
    }

    mutating func addTurn(_ name: String?, from start: TimeInterval, to end: TimeInterval) {
        guard start >= self.startedAt, end > start else { return }
        self.endedAt = max(self.endedAt, end)
        guard let name else { return }
        Self.extend(&self.turns, with: Turn(name: name, start: start, end: end))
    }

    private static func extend(_ turns: inout [Turn], with turn: Turn) {
        if let last = turns.indices.last, turns[last].name == turn.name, turns[last].end == turn.start {
            turns[last].end = turn.end
        } else if turns.count < Self.maximumTurns {
            turns.append(turn)
        }
    }

    func forCallAudio(without userName: String? = nil, usesPairs: Bool = true) -> Self {
        var result = self
        let hidden = (self.showsUser ? [] : self.ownNames).union(userName.map { [$0] } ?? [])
        result.turns = self.turns.filter { !hidden.contains($0.name) }
        guard usesPairs else { return result }
        for pair in self.pairTurns {
            result.turns = result.turns.flatMap { $0.outside(pair) }
        }
        result.turns = (result.turns + self.pairTurns).sorted { $0.start < $1.start }
        return result
    }

    func checkingPairs(namesOfOthers: Set<String>) -> Self {
        guard !self.pairOwnNames.isEmpty else { return self }
        var result = self
        if self.pairOwnNames.count == 1, self.pairOwnNames.isDisjoint(with: namesOfOthers) {
            result.ownNames.formUnion(self.pairOwnNames)
        } else {
            result.pairTurns = []
        }
        return result
    }

    func recognizingUser(_ isUser: (String) -> Bool) -> Self {
        guard self.ownNames.isEmpty else { return self }
        var result = self
        let names = self.undecidedPairs.reduce(into: Set(self.turns.map(\.name))) { $0.formUnion($1.names) }
        result.ownNames = names.filter(isUser)
        for pair in self.undecidedPairs {
            let others = pair.names.subtracting(result.ownNames)
            guard others.count == 1, let other = others.first else { continue }
            Self.extend(&result.pairTurns, with: Turn(name: other, start: pair.start, end: pair.end))
        }
        result.pairTurns.sort { $0.start < $1.start }
        return result
    }

    mutating func add(_ tiles: [MeetingCallSpeakerTile], at time: TimeInterval, resumedAt: TimeInterval? = nil) {
        let previous = self.endedAt
        guard time >= previous else { return }
        self.endedAt = time
        if let resumedAt { self.resumes.append(resumedAt) }
        let names = tiles.compactMap(\.name)
        self.names.formUnion(names)
        self.sharedNames.formUnion(Dictionary(grouping: names) { $0 }.filter { $0.value.count > 1 }.keys)
        let own = tiles.filter(\.isOwn).compactMap(\.name)
        if tiles.contains(where: \.isOnlyOther) { self.pairOwnNames.formUnion(own) } else { self.ownNames.formUnion(own) }
        guard resumedAt == nil, time - previous <= Self.maximumSampleGap else { return }
        if time > previous, let other = tiles.first(where: \.isOnlyOther)?.name {
            Self.extend(&self.pairTurns, with: Turn(name: other, start: previous, end: time))
        } else if time > previous, !self.showsUser, tiles.count == 2, Set(names).count == 2, self.undecidedPairs.count < Self.maximumTurns {
            self.undecidedPairs.append(Pair(names: Set(names), start: previous, end: time))
        }
        let speaking = tiles.filter(\.isSpeaking)
        guard speaking.count == 1, let name = speaking[0].name else { return }
        self.addTurn(name, from: previous, to: time)
    }

    func merging(_ other: Self) -> Self {
        let dates = DateInterval(start: min(self.dates.start, other.dates.start), end: max(self.dates.end, other.dates.end))
        var result = Self(startedAt: min(self.startedAt, other.startedAt), dates: dates)
        result.endedAt = max(self.endedAt, other.endedAt)
        result.turns = (self.turns + other.turns).sorted { $0.start < $1.start }
        result.names = self.names.union(other.names)
        result.ownNames = self.ownNames.union(other.ownNames)
        result.pairOwnNames = self.pairOwnNames.union(other.pairOwnNames)
        result.sharedNames = self.sharedNames.union(other.sharedNames)
        result.pairTurns = (self.pairTurns + other.pairTurns).sorted { $0.start < $1.start }
        result.undecidedPairs = self.undecidedPairs + other.undecidedPairs
        result.showsUser = self.showsUser && other.showsUser
        result.coversOnlyCallAudio = self.coversOnlyCallAudio || other.coversOnlyCallAudio
        result.resumes = (self.resumes + other.resumes).sorted()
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

    func timeline(from start: TimeInterval, to end: TimeInterval, during dates: DateInterval) -> MeetingCallSpeakerTimeline? {
        self.lock.withLock {
            let matching = self.timelines.filter { $0.startedAt < end && $0.endedAt > start && $0.dates.intersects(dates) }
            guard let first = matching.first else { return nil }
            return matching.dropFirst().reduce(first) { $0.merging($1) }
        }
    }
}
#endif
