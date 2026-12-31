#if os(macOS)
import Foundation

/// Only consecutive, agreeing readings support a turn. Unknown or interrupted
/// readings break continuity. No participant list, image or document is kept.
nonisolated struct MeetingCallSpeakerTimeline: Sendable {
    enum Evidence: Sendable {
        /// The call marked the person as speaking.
        case marker
        /// The only other person in a confirmed two-person browser call. This is
        /// supporting context, never a statement that the person was speaking.
        case pair
        /// The only other tile of a verified native call, with an open microphone.
        case onlyOther
    }

    struct Turn: Equatable, Sendable {
        let name: String
        let start: TimeInterval
        var end: TimeInterval
        var evidence = Evidence.marker
        var pairContext: Bool { self.evidence == .pair }
    }

    private struct Reading {
        let name: String
        let time: TimeInterval
        let pairRevision: UInt64?
        let evidence: Evidence
        let isOwn: Bool
    }

    static let maximumTurns = 20_000
    static let maximumSampleGap = 1.5
    private(set) var turns: [Turn] = []
    /// When the call marked the user's own tile. It carries no name.
    private(set) var ownTurns: [Turn] = []
    private(set) var excluded = Set<String>()
    private var others = Set<String>()
    private var largestCount = 0
    private var hadDuplicates = false
    private var previous: Reading?
    private var exhausted = false

    var isEmpty: Bool { self.turns.isEmpty && self.ownTurns.isEmpty }

    /// Every reading of the recording showed the same single other person.
    var hasOneOtherPerson: Bool {
        self.largestCount == 2 && !self.hadDuplicates && self.others.subtracting(self.excluded).count == 1
    }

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
        self.hadDuplicates = self.hadDuplicates || !duplicates.isEmpty
        self.excluded.formUnion(tiles.filter(\.isOwn).compactMap(\.name).map(Self.key))
        self.others.formUnion(tiles.filter { !$0.isOwn }.compactMap(\.name).map(Self.key))
        self.largestCount = max(self.largestCount, tiles.count)
        guard self.excluded.count <= 256, self.others.count <= 1_024 else {
            self.exhaust()
            return
        }
        let speaking = tiles.filter(\.isSpeaking)
        if speaking.count == 1, speaking[0].isOwn {
            guard !speaking[0].ambiguousSelf, tiles.lazy.filter(\.isOwn).count == 1 else { return }
            self.accept(Reading(name: "", time: time, pairRevision: nil, evidence: .marker, isOwn: true), after: last)
            return
        }
        let revision = speaking.isEmpty ? pairRevision : nil
        let onlyOther = tiles.filter(\.isOnlyOther)
        let evidence: Evidence
        let candidate: MeetingCallSpeakerTile
        if revision != nil || (speaking.isEmpty && onlyOther.count == 1) {
            guard tiles.count == 2, tiles[0].isOwn != tiles[1].isOwn,
                  !tiles.contains(where: \.ambiguousSelf), duplicates.isEmpty,
                  names.allSatisfy(Self.validName), revision == nil || names.count == 2 else { return }
            candidate = tiles[0].isOwn ? tiles[1] : tiles[0]
            evidence = revision != nil ? .pair : .onlyOther
        } else {
            guard speaking.count == 1, let speaker = speaking.first else { return }
            candidate = speaker
            evidence = .marker
        }
        guard !candidate.ambiguousSelf, !candidate.isOwn, let name = candidate.name, Self.validName(name),
              !self.excluded.contains(Self.key(name)) else { return }
        self.accept(Reading(name: name, time: time, pairRevision: revision, evidence: evidence, isOwn: false), after: last)
    }

    /// A reading that took too long says who was there, never who spoke.
    mutating func addPresence(_ tiles: [MeetingCallSpeakerTile], at time: TimeInterval) {
        self.add(tiles.map(\.silent), at: time)
    }

    /// Two agreeing readings in a row support the time between them.
    private mutating func accept(_ reading: Reading, after last: Reading?) {
        self.previous = reading
        var turns = reading.isOwn ? self.ownTurns : self.turns
        guard let last, last.name == reading.name, last.isOwn == reading.isOwn, last.evidence == reading.evidence,
              last.pairRevision == reading.pairRevision, reading.time > last.time,
              reading.time - last.time <= Self.maximumSampleGap, last.time >= turns.last?.end ?? 0 else { return }
        if let index = turns.indices.last, turns[index].name == reading.name,
           turns[index].evidence == reading.evidence, turns[index].end == last.time {
            turns[index].end = reading.time
        } else if turns.count < Self.maximumTurns {
            turns.append(Turn(name: reading.name, start: last.time, end: reading.time, evidence: reading.evidence))
        } else {
            self.exhaust()
            return
        }
        if reading.isOwn { self.ownTurns = turns } else { self.turns = turns }
    }

    private mutating func exhaust() {
        self.exhausted = true
        self.turns.removeAll()
        self.ownTurns.removeAll()
    }
}
#endif
