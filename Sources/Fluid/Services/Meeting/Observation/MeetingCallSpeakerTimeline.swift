#if os(macOS)
import Foundation

/// Who the call marked as speaking, and when. A page marks a person a moment after they start, so a marker
/// also supports the time since the reading before it. A failed or interrupted reading breaks continuity.
/// No participant list, image or document is kept.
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
        let time: TimeInterval
        var name: String?
        var pairRevision: UInt64?
        var evidence = Evidence.marker
        var isOwn = false
        /// Both tiles of a call of two that does not say which one is the user's.
        var undecided: Set<String> = []
    }

    static let maximumTurns = 20_000
    static let maximumSampleGap = 2.0
    private(set) var turns: [Turn] = []
    /// When the call marked the user's own tile. It carries no name.
    private(set) var ownTurns: [Turn] = []
    private(set) var excluded = Set<String>()
    /// When the recording was paused or continued. Speech on either side is never joined.
    private(set) var interruptions: [TimeInterval] = []
    private var undecidedTurns: [String: [Turn]] = [:]
    private var ownKey: String?
    private var others = Set<String>()
    private var largestCount = 0
    private var hadDuplicates = false
    private var previous: Reading?
    private var exhausted = false

    /// The user's tile was marked in one reading and missing from another, as in Zoom's speaker and gallery views.
    private var sawOwnTile = false
    private var missedOwnTile = false
    /// The call marks only people it hears. Its markers say nothing about a voice at this Mac.
    var marksOnlyCallAudio = false

    /// The call, or evidence from this recording, tells the user's tile from the others in every reading.
    var knowsOwnTile: Bool { self.ownKey != nil || (self.sawOwnTile && !self.missedOwnTile) }

    var isEmpty: Bool { self.turns.isEmpty && self.ownTurns.isEmpty && self.undecidedTurns.isEmpty }

    /// Every reading of the recording showed the same single other person.
    var hasOneOtherPerson: Bool {
        self.largestCount == 2 && !self.hadDuplicates && self.others.subtracting(self.excluded).count == 1
    }

    /// Everyone the call named except the user.
    var otherKeys: Set<String> { self.others.subtracting(self.excluded) }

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
        guard !self.exhausted, time.isFinite, !tiles.isEmpty, tiles.count <= 64 else { return }
        var tiles = tiles
        if let ownKey, !tiles.contains(where: \.isOwn) {
            let own = tiles.indices.filter { tiles[$0].name.map(Self.key) == ownKey }
            if own.count == 1 { tiles[own[0]].isOwn = true; tiles[own[0]].isOnlyOther = false }
        }
        let names = tiles.compactMap(\.name)
        let duplicates = Dictionary(grouping: names, by: Self.key).filter { $0.value.count > 1 }.keys
        self.excluded.formUnion(duplicates)
        self.hadDuplicates = self.hadDuplicates || !duplicates.isEmpty
        let own = tiles.filter { $0.isOwn && !$0.ambiguousSelf }
        if self.ownKey == nil, own.count == 1, let name = own[0].name, Self.validName(name), !self.excluded.contains(Self.key(name)) {
            self.makeOwn(Self.key(name))
        }
        self.sawOwnTile = self.sawOwnTile || !own.isEmpty
        self.missedOwnTile = self.missedOwnTile || (own.isEmpty && tiles.count >= 2)
        self.excluded.formUnion(tiles.filter(\.isOwn).compactMap(\.name).map(Self.key))
        self.others.formUnion(tiles.filter { !$0.isOwn }.compactMap(\.name).map(Self.key))
        self.largestCount = max(self.largestCount, tiles.count)
        guard self.excluded.count <= 256, self.others.count <= 1_024 else {
            self.exhaust()
            return
        }
        self.accept(self.reading(of: tiles, at: time, pairRevision: pairRevision, duplicates: !duplicates.isEmpty), after: last)
    }

    private func reading(of tiles: [MeetingCallSpeakerTile], at time: TimeInterval, pairRevision: UInt64?,
                         duplicates: Bool) -> Reading {
        var reading = Reading(time: time)
        let speaking = tiles.filter(\.isSpeaking)
        guard speaking.count <= 1 else { return reading }
        if let speaker = speaking.first {
            guard !speaker.ambiguousSelf else { return reading }
            if speaker.isOwn {
                guard tiles.lazy.filter(\.isOwn).count == 1 else { return reading }
                reading.name = ""
                reading.isOwn = true
            } else {
                reading.name = self.accepted(speaker.name)
            }
            return reading
        }
        guard tiles.count == 2, !duplicates, !tiles.contains(where: \.ambiguousSelf),
              tiles.compactMap(\.name).allSatisfy(Self.validName) else { return reading }
        let others = tiles.filter { !$0.isOwn }
        if others.count == 2 {
            let names = others.compactMap(\.name)
            if names.count == 2 { reading.undecided = Set(others.filter(\.isOnlyOther).compactMap(\.name)) }
            return reading
        }
        guard others.count == 1, pairRevision == nil || tiles.allSatisfy({ $0.name != nil }),
              pairRevision != nil || others[0].isOnlyOther else { return reading }
        reading.name = self.accepted(others[0].name)
        reading.pairRevision = pairRevision
        reading.evidence = pairRevision != nil ? .pair : .onlyOther
        return reading
    }

    private func accepted(_ name: String?) -> String? {
        name.flatMap { Self.validName($0) && !self.excluded.contains(Self.key($0)) ? $0 : nil }
    }

    /// A reading that took too long says who was there, never who spoke.
    mutating func addPresence(_ tiles: [MeetingCallSpeakerTile], at time: TimeInterval) {
        self.add(tiles.map(\.silent), at: time)
    }

    /// The recording was paused or continued.
    mutating func interrupt(at time: TimeInterval) {
        self.previous = nil
        guard self.interruptions.count < Self.maximumTurns else { self.exhaust(); return }
        self.interruptions.append(time)
    }

    func isInterrupted(from start: TimeInterval, to end: TimeInterval) -> Bool {
        self.interruptions.contains { start < $0 && $0 < end }
    }

    /// The tile called `name` turned out to be the user's own.
    mutating func recognizeOwn(_ name: String) {
        let key = Self.key(name)
        guard !self.exhausted, self.ownKey == nil, self.others.contains(key), !self.excluded.contains(key) else { return }
        self.makeOwn(key)
        self.previous = nil
    }

    /// What was collected under this name belongs to the user. It does not matter when the call told it.
    private mutating func makeOwn(_ key: String) {
        self.ownKey = key
        self.excluded.insert(key)
        self.ownTurns = (self.ownTurns + self.turns.filter { $0.evidence == .marker && Self.key($0.name) == key }
            .map { Turn(name: "", start: $0.start, end: $0.end) }).sorted { $0.start < $1.start }
        let others = self.undecidedTurns.filter { Self.key($0.key) != key }.flatMap(\.value)
        self.turns = (self.turns.filter { Self.key($0.name) != key } + others).sorted { $0.start < $1.start }
        self.undecidedTurns = [:]
    }

    private mutating func accept(_ reading: Reading, after last: Reading?) {
        self.previous = reading
        guard let last, reading.time > last.time, reading.time - last.time <= Self.maximumSampleGap else { return }
        for name in reading.undecided.intersection(last.undecided) {
            Self.extend(&self.undecidedTurns[name, default: []], with: .init(name: name, start: last.time, end: reading.time, evidence: .onlyOther))
        }
        guard let name = reading.name else { return }
        // A pair says nothing about speech, so only two agreeing readings in a row support it.
        guard reading.evidence == .marker || (last.name == name && last.evidence == reading.evidence
            && last.pairRevision == reading.pairRevision) else { return }
        let turn = Turn(name: name, start: last.time, end: reading.time, evidence: reading.evidence)
        let kept = reading.isOwn ? Self.extend(&self.ownTurns, with: turn) : Self.extend(&self.turns, with: turn)
        if !kept { self.exhaust() }
    }

    @discardableResult
    private static func extend(_ turns: inout [Turn], with turn: Turn) -> Bool {
        if let last = turns.indices.last {
            guard turn.start >= turns[last].end else { return true }
            if turns[last].name == turn.name, turns[last].evidence == turn.evidence, turns[last].end == turn.start {
                turns[last].end = turn.end
                return true
            }
        }
        guard turns.count < Self.maximumTurns else { return false }
        turns.append(turn)
        return true
    }

    private mutating func exhaust() {
        self.exhausted = true
        self.turns.removeAll()
        self.ownTurns.removeAll()
        self.undecidedTurns.removeAll()
    }
}

/// Finds the user's tile by a change of their own microphone: when it is switched in the call, exactly one
/// tile follows. Both states have to hold for two readings, so a coincidence of another person does not count.
nonisolated struct MeetingCallOwnTileDetector: Sendable {
    private struct Sample: Equatable {
        let own: Bool
        let tiles: [String: Bool]
    }

    private var previous: Sample?
    private var isSteady = false
    private var candidate: (name: String, sample: Sample)?

    mutating func observe(_ tiles: [MeetingCallSpeakerTile], ownMicrophoneOn: Bool?) -> String? {
        let states = tiles.reduce(into: [String: Bool]()) { if let name = $1.name { $0[name] = $1.microphoneOn } }
        guard let own = ownMicrophoneOn, tiles.count >= 2, states.count == tiles.count else {
            self = Self()
            return nil
        }
        let sample = Sample(own: own, tiles: states)
        defer {
            self.isSteady = self.previous == sample
            self.previous = sample
        }
        if let candidate = self.candidate {
            self.candidate = nil
            if candidate.sample == sample { return candidate.name }
        }
        guard self.isSteady, let previous = self.previous, previous.own != own,
              Set(previous.tiles.keys) == Set(states.keys) else { return nil }
        let changed = states.filter { previous.tiles[$0.key] != $0.value }
        guard changed.count == 1, let change = changed.first, change.value == own else { return nil }
        self.candidate = (change.key, sample)
        return nil
    }
}
#endif
