#if os(macOS)
import Foundation

/// Only consecutive, agreeing readings support a turn. Unknown or interrupted
/// readings break continuity. No participant list, image or document is kept.
nonisolated struct MeetingCallSpeakerTimeline: Sendable {
    struct Turn: Equatable, Sendable {
        let name: String
        let start: TimeInterval
        var end: TimeInterval
        /// The only other person in a confirmed two-person call. This is
        /// supporting context, never a statement that the person was speaking.
        var pairContext = false
    }

    static let maximumTurns = 20_000
    static let maximumSampleGap = 1.5
    private(set) var turns: [Turn] = []
    private(set) var excluded = Set<String>()
    private var previous: (name: String, time: TimeInterval, pairRevision: UInt64?)?
    private var exhausted = false

    static func key(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 200 && !name.contains("@") && !name.contains("://")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    mutating func add(_ tiles: [MeetingCallSpeakerTile], at time: TimeInterval, pairRevision: UInt64? = nil) {
        let last = self.previous
        self.previous = nil
        guard !self.exhausted, time.isFinite, tiles.count <= 64 else { return }
        let names = tiles.compactMap(\.name)
        let duplicates = Dictionary(grouping: names, by: Self.key).filter { $0.value.count > 1 }.keys
        self.excluded.formUnion(duplicates)
        self.excluded.formUnion(tiles.filter(\.isOwn).compactMap(\.name).map(Self.key))
        guard self.excluded.count <= 256 else {
            self.exhausted = true
            self.turns.removeAll()
            return
        }
        let speaking = tiles.filter(\.isSpeaking)
        let revision = speaking.isEmpty ? pairRevision : nil
        let pair = revision != nil
        let candidate: MeetingCallSpeakerTile
        if pair {
            guard tiles.count == 2, tiles[0].isOwn != tiles[1].isOwn,
                  !tiles.contains(where: \.ambiguousSelf), names.count == 2,
                  names.allSatisfy(Self.validName), duplicates.isEmpty else { return }
            candidate = tiles[0].isOwn ? tiles[1] : tiles[0]
        } else {
            guard speaking.count == 1, let speaker = speaking.first else { return }
            candidate = speaker
        }
        guard !candidate.ambiguousSelf, !candidate.isOwn, let name = candidate.name, Self.validName(name),
              !self.excluded.contains(Self.key(name)) else { return }
        self.previous = (name, time, revision)
        guard let last, last.name == name, last.pairRevision == revision,
              time > last.time, time - last.time <= Self.maximumSampleGap,
              last.time >= self.turns.last?.end ?? 0 else { return }
        if let index = self.turns.indices.last, self.turns[index].name == name,
           self.turns[index].pairContext == pair, self.turns[index].end == last.time {
            self.turns[index].end = time
        } else if self.turns.count < Self.maximumTurns {
            self.turns.append(Turn(name: name, start: last.time, end: time, pairContext: pair))
        } else {
            self.exhausted = true
            self.turns.removeAll()
        }
    }
}
#endif
