import Foundation

/// Live matcher for issue #182. It runs inside the privacy context over raw text that the
/// context already holds for the same call, mirrors the canonical rule order (saved rules
/// over raw reading text before privacy) and keeps only matches that cover a hidden span.
/// Every uncertain case records nothing, so the placeholder stays as before.
nonisolated enum MeetingPrivacyRuleHitTracker {
    static let maximumPlaceholdersPerHit = 8

    /// One published segment in the matching window. The privacy context has checked that its
    /// protected text is exactly the projection of `spans` over `raw`.
    struct Fragment: Sendable {
        let segmentID: MeetingTranscriptSegmentID
        let raw: String
        /// Merged fragment-local spans in raw UTF-16, as produced by the redactor projection.
        let spans: [TranscriptRedactedSpan]
        let protectedUTF16: Int
        let protectedFingerprint: Int
        /// A hidden phrase may already be open where this fragment starts. The projection clips
        /// one redactor span to every segment it covers and gives every part that span's label,
        /// so a span reaching the end of a segment and a span with the same label at the start
        /// of the next one are one phrase. The values travel with the piece, so the phrase stays
        /// open after its earlier part leaves the window.
        var openAtStart = false
        /// The label of the phrase open at the start; nil when it is not known, which matches any.
        var openLabel: String?

        var piece: Piece {
            Piece(segmentID: segmentID, rawUTF16: raw.utf16.count, spans: spans,
                  protectedUTF16: protectedUTF16, protectedFingerprint: protectedFingerprint,
                  openAtStart: openAtStart, openLabel: openLabel)
        }
    }

    /// A fragment without its raw text, retained while that text is inside the bounded prefix.
    struct Piece: Sendable {
        let segmentID: MeetingTranscriptSegmentID
        let rawUTF16: Int
        let spans: [TranscriptRedactedSpan]
        let protectedUTF16: Int
        let protectedFingerprint: Int
        var openAtStart = false
        var openLabel: String?

        func fragment(raw: String) -> Fragment {
            Fragment(segmentID: segmentID, raw: raw, spans: spans, protectedUTF16: protectedUTF16,
                     protectedFingerprint: protectedFingerprint, openAtStart: openAtStart, openLabel: openLabel)
        }
    }

    /// One hidden phrase of the window: the spans joined across segment boundaries. An open
    /// phrase may continue outside the window, so no rule can be placed on it there.
    private struct Phrase {
        var members: [(fragment: Int, span: TranscriptRedactedSpan, global: NSRange)] = []
        var open: Bool
    }

    /// Recomputes `openAtStart` and `openLabel` of every fragment after the first from its
    /// predecessor. The first one keeps its stored values, decided while its predecessor was
    /// still known.
    static func linked(_ fragments: [Fragment]) -> [Fragment] {
        var result = fragments
        for index in result.indices.dropFirst() {
            let end = Self.openEnd(result[index - 1])
            result[index].openAtStart = end.open
            result[index].openLabel = end.label
        }
        return result
    }

    /// The last hidden span, with its label, is followed by nothing but whitespace, or the whole
    /// fragment is blank inside an open phrase.
    static func openEnd(_ fragment: Fragment) -> (open: Bool, label: String?) {
        let raw = fragment.raw as NSString
        guard !Self.isBlank(raw, from: 0, to: raw.length) else { return (fragment.openAtStart, fragment.openLabel) }
        guard let last = fragment.spans.max(by: { NSMaxRange($0.range) < NSMaxRange($1.range) }),
              Self.isBlank(raw, from: NSMaxRange(last.range), to: raw.length) else { return (false, nil) }
        return (true, last.replacement)
    }

    /// An invalid range counts as blank, which joins phrases and so records less.
    private static func isBlank(_ text: NSString, from start: Int, to end: Int) -> Bool {
        guard start >= 0, start <= end, end <= text.length else { return true }
        return text.substring(with: NSRange(location: start, length: end - start))
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func phrases(in fragments: [Fragment], starts: [Int], textFollows: Bool) -> [Phrase] {
        var phrases: [Phrase] = []
        var carried: Int?
        var openBefore = fragments.first?.openAtStart ?? false
        let openBeforeLabel = fragments.first?.openLabel
        for (index, fragment) in fragments.enumerated() {
            let raw = fragment.raw as NSString
            if Self.isBlank(raw, from: 0, to: raw.length) { continue }
            var last: Int?
            var reachesEnd = false
            for (position, span) in fragment.spans.sorted(by: { $0.range.location < $1.range.location }).enumerated() {
                let atStart = position == 0 && Self.isBlank(raw, from: 0, to: span.range.location)
                let target: Int
                // Another label at the seam belongs to another redactor span, so to another phrase.
                if atStart, let carried, phrases[carried].members.last?.span.replacement == span.replacement {
                    target = carried
                } else {
                    // A phrase entering the window's first segment began in text the window no longer has.
                    let continues = atStart && openBefore
                        && (openBeforeLabel == nil || openBeforeLabel == span.replacement)
                    phrases.append(Phrase(open: continues))
                    target = phrases.count - 1
                }
                let global = NSRange(location: starts[index] + span.range.location, length: span.range.length)
                phrases[target].members.append((index, span, global))
                last = target
                reachesEnd = Self.isBlank(raw, from: NSMaxRange(span.range), to: raw.length)
            }
            carried = reachesEnd ? last : nil
            openBefore = false
        }
        if textFollows, let carried { phrases[carried].open = true }
        return phrases
    }

    /// `textFollows`: the redactor saw, or may still see, text after the last fragment. A hidden
    /// phrase reaching that end may continue there, so this window does not decide it.
    static func hits(in fragments: [Fragment], rules: [DictionaryReplacementRule],
                     isRejected: @escaping MeetingDictionaryRuleSnapshot.RejectionCheck = MeetingDictionaryRuleSnapshot.allowAll,
                     textFollows: Bool) -> [MeetingPrivacyRuleHit] {
        guard !rules.isEmpty, fragments.contains(where: { !$0.spans.isEmpty }) else { return [] }
        // Join exactly as the reading paragraph joins canonical raw members.
        var joined = ""
        var starts: [Int] = []
        for (index, fragment) in fragments.enumerated() {
            joined += MeetingTranscriptExporter.DisplayParagraph.separator(
                after: index > 0 ? fragments[index - 1].raw : nil, before: fragment.raw)
            starts.append(joined.utf16.count)
            joined += fragment.raw
        }
        let phrases = Self.phrases(in: fragments, starts: starts, textFollows: textFollows)
        // Canonical normalization runs every rule in compiled order over the turn and a
        // replaced range is no longer the original trigger text. Claim ranges the same way.
        var interior = DictionaryReplacementRule.protectedInterior(in: joined, rules: rules, checkCancellation: {})
        var claimed: [NSRange] = []
        var matches: [(range: NSRange, entryID: UUID?)] = []
        for rule in rules {
            var accepted: [NSRange] = []
            _ = DictionaryReplacementProtection.replacingMatches(in: joined, regex: rule.regex,
                template: rule.template, canonical: rule.canonical,
                onReplacement: { range, _, _ in accepted.append(range) },
                shouldReplace: { range, heard, replacement in
                    guard !interior.contains(range.location), !interior.contains(NSMaxRange(range)),
                          !claimed.contains(where: { NSIntersectionRange($0, range).length > 0 }) else { return false }
                    // A hidden part makes the compound unrecognizable at Stop. Preserve only
                    // its protected extent so a shorter visible trigger cannot take its place.
                    guard !isRejected(rule.entryID, replacement, heard) else {
                        if range.length > 1 { interior.insert(integersIn: (range.location + 1)..<NSMaxRange(range)) }
                        matches.append((range, nil))
                        return false
                    }
                    return true
                })
            claimed += accepted
            matches += accepted.map { ($0, rule.entryID) }
        }
        var hits: [MeetingPrivacyRuleHit] = []
        for match in matches.sorted(by: { $0.range.location < $1.range.location }) {
            // An independent rule for the same complete spelling can still be accepted.
            if match.entryID == nil, claimed.contains(match.range) { continue }
            if let hit = self.hit(for: match.range, entryID: match.entryID, fragments: fragments,
                                  starts: starts, phrases: phrases) {
                hits.append(hit)
            }
        }
        return hits
    }

    private static func hit(for range: NSRange, entryID: UUID?, fragments: [Fragment],
                            starts: [Int], phrases: [Phrase]) -> MeetingPrivacyRuleHit? {
        let matchEnd = NSMaxRange(range)
        var touched: [(fragment: Int, span: TranscriptRedactedSpan)] = []
        for phrase in phrases where phrase.members.contains(where: { NSIntersectionRange($0.global, range).length > 0 }) {
            // A rule matching only part of a hidden phrase, also one split across segments or one
            // that may continue outside this window, cannot be placed on its placeholders.
            guard !phrase.open, phrase.members.allSatisfy({
                $0.global.location >= range.location && NSMaxRange($0.global) <= matchEnd
            }) else { return nil }
            touched += phrase.members.map { ($0.fragment, $0.span) }
        }
        // Text the user's own sensitive dictionary hid is never rewritten (owner decision).
        guard !touched.isEmpty, touched.count <= Self.maximumPlaceholdersPerHit,
              entryID == nil || !touched.contains(where: { $0.span.replacement == TranscriptSensitiveDictionarySnapshot.replacement }),
              let first = fragments.indices.first(where: {
                  starts[$0] <= range.location && range.location < starts[$0] + fragments[$0].raw.utf16.count
              }),
              let last = fragments.indices.last(where: {
                  starts[$0] < matchEnd && matchEnd <= starts[$0] + fragments[$0].raw.utf16.count
              }), first <= last,
              let start = self.protectedOffset(range.location - starts[first], spans: fragments[first].spans),
              let end = self.protectedOffset(matchEnd - starts[last], spans: fragments[last].spans) else { return nil }
        var placeholders: [MeetingPrivacyRuleHit.Placeholder] = []
        for (index, span) in touched {
            let fragment = fragments[index]
            guard let location = self.protectedOffset(span.range.location, spans: fragment.spans) else { return nil }
            let placeholder = NSRange(location: location, length: span.replacement.utf16.count)
            guard NSMaxRange(placeholder) <= fragment.protectedUTF16 else { return nil }
            placeholders.append(.init(segmentID: fragment.segmentID, range: placeholder, label: span.replacement))
        }
        let pieces = fragments[first...last].map {
            MeetingPrivacyRuleHit.Piece(segmentID: $0.segmentID, protectedUTF16: $0.protectedUTF16,
                                        protectedFingerprint: $0.protectedFingerprint)
        }
        guard start <= pieces[0].protectedUTF16, end <= pieces[pieces.count - 1].protectedUTF16 else { return nil }
        return MeetingPrivacyRuleHit(entryID: entryID, pieces: pieces, start: start, end: end, placeholders: placeholders)
    }

    /// Raw fragment offset to protected offset. An offset strictly inside a span has none.
    static func protectedOffset(_ offset: Int, spans: [TranscriptRedactedSpan]) -> Int? {
        var delta = 0
        for span in spans.sorted(by: { $0.range.location < $1.range.location }) {
            if NSMaxRange(span.range) <= offset {
                delta += span.replacement.utf16.count - span.range.length
            } else if span.range.location < offset {
                return nil
            } else { break }
        }
        return offset + delta
    }
}
