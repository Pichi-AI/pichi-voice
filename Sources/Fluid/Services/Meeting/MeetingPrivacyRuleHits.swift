import Foundation

/// Saved dictionary rules frozen once per memory attempt. Live privacy matching and the
/// Stop-time normalization use the same entries, so a rule edited during a recording
/// applies from the next recording on both paths.
nonisolated struct MeetingDictionaryRuleSnapshot: Sendable {
    typealias RejectionCheck = @Sendable (UUID, String, String) -> Bool
    static let allowAll: RejectionCheck = { _, _, _ in false }
    let entries: [SettingsStore.CustomDictionaryEntry]
    let rules: [DictionaryReplacementRule]
    let isRejected: RejectionCheck
    static let empty = MeetingDictionaryRuleSnapshot(entries: [])

    init(entries: [SettingsStore.CustomDictionaryEntry], isRejected: @escaping RejectionCheck = Self.allowAll) {
        self.entries = entries
        self.rules = DictionaryReplacementRule.compile(for: entries)
        self.isRejected = isRejected
    }
}

/// A saved rule whose trigger matched raw speech that the live privacy filter then hid
/// (issue #182). The record holds identities, UTF-16 offsets in the already protected
/// segment text and placeholder labels only: never transcript text or a digest of a hidden
/// word. It lives in RAM for one attempt and is never logged, checkpointed or persisted.
nonisolated struct MeetingPrivacyRuleHit: Sendable, Equatable {
    /// One touched segment in reading order, bound to its exact protected text.
    struct Piece: Sendable, Equatable {
        let segmentID: MeetingTranscriptSegmentID
        let protectedUTF16: Int
        /// Process-local `Hasher` value of the protected (already published) text.
        let protectedFingerprint: Int
    }

    struct Placeholder: Sendable, Equatable {
        let segmentID: MeetingTranscriptSegmentID
        /// UTF-16 range of the label inside that segment's protected text.
        let range: NSRange
        let label: String
    }

    /// Nil marks a protected extent only. It can never produce a replacement.
    let entryID: UUID?
    /// The match starts in the first piece and ends in the last one.
    let pieces: [Piece]
    /// UTF-16 offset in the first piece's protected text.
    let start: Int
    /// Exclusive UTF-16 offset in the last piece's protected text.
    let end: Int
    let placeholders: [Placeholder]

    static func fingerprint(_ protectedText: String) -> Int {
        var hasher = Hasher()
        hasher.combine(protectedText)
        return hasher.finalize()
    }
}

/// Bounded, lock-protected hit storage shared by the attempt's privacy contexts (one per
/// track, plus a post-Stop replay context) and read once by Stop. It reveals only that a
/// hidden word equals a rule trigger, so it is treated like the protected text it describes:
/// descriptions and mirrors print counts only, and every owner resets it when done.
nonisolated final class MeetingPrivacyRuleHitLedger: @unchecked Sendable, CustomStringConvertible,
    CustomDebugStringConvertible, CustomReflectable {
    static let maximumHits = 2_048
    let snapshot: MeetingDictionaryRuleSnapshot
    private let lock = NSLock()
    private var hits: [MeetingPrivacyRuleHit] = []
    private var didOverflow = false

    /// No compiled rule means no live matching work at all.
    init?(snapshot: MeetingDictionaryRuleSnapshot) {
        guard !snapshot.rules.isEmpty else { return nil }
        self.snapshot = snapshot
    }

    var count: Int { self.lock.withLock { self.hits.count } }
    var overflowed: Bool { self.lock.withLock { self.didOverflow } }

    /// Hits whose every piece lies inside the evaluated window were recomputed from the same
    /// raw text, so they replace older ones. A hit beyond the bound is dropped: its rule is not
    /// applied and the placeholder stays, which is the fail-closed behavior.
    func commit(_ newHits: [MeetingPrivacyRuleHit], replacingWithin window: Set<MeetingTranscriptSegmentID>) {
        self.lock.withLock {
            if !window.isEmpty {
                self.hits.removeAll { hit in hit.pieces.allSatisfy { window.contains($0.segmentID) } }
            }
            for hit in newHits {
                guard self.hits.count < Self.maximumHits else { self.didOverflow = true; break }
                self.hits.append(hit)
            }
        }
    }

    func recordedHits() -> [MeetingPrivacyRuleHit] { self.lock.withLock { self.hits } }

    func reset() {
        self.lock.withLock {
            self.hits.removeAll(keepingCapacity: false)
            self.didOverflow = false
        }
    }

    var description: String {
        let (count, overflowed) = self.lock.withLock { (self.hits.count, self.didOverflow) }
        return "MeetingPrivacyRuleHitLedger(hits: \(count), overflowed: \(overflowed))"
    }
    var debugDescription: String { self.description }
    var customMirror: Mirror {
        let (count, overflowed) = self.lock.withLock { (self.hits.count, self.didOverflow) }
        return Mirror(self, children: ["hits": count, "overflowed": overflowed], displayStyle: .class)
    }
}

/// Stop-time replay inside one reading turn. Replacements and vetoes require the exact
/// protected segments they were recorded against. Return UTF-16 offsets after splicing
/// so the normalizer cannot edit a visible part of a refused, partly hidden spelling.
nonisolated enum MeetingPrivacyRuleHitReplay {
    static func splicing(_ text: String, members: [MeetingTranscriptSegment],
                         hits: [MeetingPrivacyRuleHit],
                         entries: [SettingsStore.CustomDictionaryEntry]) -> (text: String, protected: IndexSet) {
        guard !hits.isEmpty, let first = members.first,
              // The normalizer leaves such a turn untouched, so canonical rules never run there.
              first.status == .final, !text.contains("\0"),
              text.utf8.count <= FluidTextNormalizer.maximumUTF8Length else { return (text, []) }
        var offsets: [Int] = []
        var position: [MeetingTranscriptSegmentID: Int] = [:]
        var cursor = 0
        for (index, member) in members.enumerated() {
            cursor += MeetingTranscriptExporter.DisplayParagraph.separator(
                after: index > 0 ? members[index - 1].text : nil, before: member.text).utf16.count
            offsets.append(cursor)
            position[member.id] = position[member.id] ?? index
            cursor += member.text.utf16.count
        }
        guard cursor == text.utf16.count else { return (text, []) }
        let replacements = Dictionary(entries.map { ($0.id, $0.replacement) }, uniquingKeysWith: { first, _ in first })
        var edits: [(range: NSRange, replacement: String)] = []
        var protected = IndexSet()
        for hit in hits {
            guard let firstPiece = hit.pieces.first,
                  let base = position[firstPiece.segmentID], base + hit.pieces.count <= members.count else { continue }
            let valid = hit.pieces.enumerated().allSatisfy { index, piece in
                let member = members[base + index]
                return member.id == piece.segmentID && member.text.utf16.count == piece.protectedUTF16
                    && MeetingPrivacyRuleHit.fingerprint(member.text) == piece.protectedFingerprint
            }
            guard valid, !hit.placeholders.isEmpty, hit.placeholders.allSatisfy({ placeholder in
                guard let index = hit.pieces.firstIndex(where: { $0.segmentID == placeholder.segmentID }) else { return false }
                let source = members[base + index].text as NSString
                return placeholder.range.location >= 0 && NSMaxRange(placeholder.range) <= source.length
                    && source.substring(with: placeholder.range) == placeholder.label
            }) else { continue }
            let last = base + hit.pieces.count - 1
            guard hit.start >= 0, hit.start <= members[base].text.utf16.count,
                  hit.end >= 0, hit.end <= members[last].text.utf16.count else { continue }
            let start = offsets[base] + hit.start
            let end = offsets[last] + hit.end
            guard start < end else { continue }
            if let id = hit.entryID {
                guard let replacement = replacements[id] else { continue }
                edits.append((NSRange(location: start, length: end - start), replacement))
            } else {
                protected.insert(integersIn: start..<end)
            }
        }
        edits.sort { $0.range.location < $1.range.location }
        // Overlapping hits have no single canonical order here. Keep both placeholders.
        var accepted: [(range: NSRange, replacement: String)] = []
        var index = 0
        while index < edits.count {
            var group = [edits[index]]
            var groupEnd = NSMaxRange(edits[index].range)
            index += 1
            while index < edits.count, edits[index].range.location < groupEnd {
                group.append(edits[index])
                groupEnd = max(groupEnd, NSMaxRange(edits[index].range))
                index += 1
            }
            // The same hit recorded twice is one edit; distinct overlapping edits are refused.
            if group.allSatisfy({ $0.range == group[0].range && $0.replacement == group[0].replacement }) {
                accepted.append(group[0])
            }
        }
        guard !accepted.isEmpty else { return (text, protected) }
        let output = NSMutableString(string: text)
        for edit in accepted.reversed() {
            guard !protected.intersects(integersIn: edit.range.location..<NSMaxRange(edit.range)) else { continue }
            protected.shift(startingAt: NSMaxRange(edit.range), by: edit.replacement.utf16.count - edit.range.length)
            output.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return (output as String, protected)
    }
}
