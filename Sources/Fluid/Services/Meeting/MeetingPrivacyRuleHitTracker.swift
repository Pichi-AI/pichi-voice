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

        var piece: Piece {
            Piece(segmentID: segmentID, rawUTF16: raw.utf16.count, spans: spans,
                  protectedUTF16: protectedUTF16, protectedFingerprint: protectedFingerprint)
        }
    }

    /// A fragment without its raw text, retained while that text is inside the bounded prefix.
    struct Piece: Sendable {
        let segmentID: MeetingTranscriptSegmentID
        let rawUTF16: Int
        let spans: [TranscriptRedactedSpan]
        let protectedUTF16: Int
        let protectedFingerprint: Int

        func fragment(raw: String) -> Fragment {
            Fragment(segmentID: segmentID, raw: raw, spans: spans,
                     protectedUTF16: protectedUTF16, protectedFingerprint: protectedFingerprint)
        }
    }

    static func hits(in fragments: [Fragment], rules: [DictionaryReplacementRule]) -> [MeetingPrivacyRuleHit] {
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
        // Canonical normalization runs every rule in compiled order over the turn and a
        // replaced range is no longer the original trigger text. Claim ranges the same way.
        var claimed: [NSRange] = []
        var matches: [(range: NSRange, entryID: UUID)] = []
        for rule in rules {
            var accepted: [NSRange] = []
            _ = DictionaryReplacementProtection.replacingMatches(in: joined, regex: rule.regex,
                template: rule.template, canonical: rule.canonical,
                onReplacement: { range, _, _ in accepted.append(range) },
                shouldReplace: { range, _, _ in !claimed.contains { NSIntersectionRange($0, range).length > 0 } })
            claimed += accepted
            matches += accepted.map { ($0, rule.entryID) }
        }
        var hits: [MeetingPrivacyRuleHit] = []
        for match in matches.sorted(by: { $0.range.location < $1.range.location }) {
            if let hit = self.hit(for: match.range, entryID: match.entryID, fragments: fragments, starts: starts) {
                hits.append(hit)
            }
        }
        return hits
    }

    private static func hit(for range: NSRange, entryID: UUID, fragments: [Fragment],
                            starts: [Int]) -> MeetingPrivacyRuleHit? {
        let matchEnd = NSMaxRange(range)
        var touched: [(fragment: Int, span: TranscriptRedactedSpan)] = []
        for (index, fragment) in fragments.enumerated() {
            for span in fragment.spans {
                let global = NSRange(location: starts[index] + span.range.location, length: span.range.length)
                guard NSIntersectionRange(global, range).length > 0 else { continue }
                // A rule matching only part of a hidden phrase cannot be placed on its placeholder.
                guard global.location >= range.location, NSMaxRange(global) <= matchEnd else { return nil }
                touched.append((index, span))
            }
        }
        // Text the user's own sensitive dictionary hid is never rewritten (owner decision).
        guard !touched.isEmpty, touched.count <= Self.maximumPlaceholdersPerHit,
              !touched.contains(where: { $0.span.replacement == TranscriptSensitiveDictionarySnapshot.replacement }),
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
