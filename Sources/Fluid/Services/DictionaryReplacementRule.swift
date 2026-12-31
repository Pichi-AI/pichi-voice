import Foundation

/// Immutable literal replacement rule shared by dictation and completed meeting turns.
nonisolated struct DictionaryReplacementRule {
    let entryID: UUID
    let trigger: String
    let regex: NSRegularExpression
    let template: String
    let canonical: NSRegularExpression?
    // Shared by all rules in this snapshot, including its formatting-only subset.
    // An entry with only acoustic examples can supply a finished spelling too.
    private let protectedOutputs: [NSRegularExpression]
    let changesOnlyFormatting: Bool
    let formattingOutputRegex: NSRegularExpression?

    static func compile(for entries: [SettingsStore.CustomDictionaryEntry]) -> [DictionaryReplacementRule] {
        var patterns: [DictionaryReplacementRule] = []
        let protectedOutputs = Set(entries.map(\.replacement)).compactMap { spelling -> NSRegularExpression? in
            // Only a compound spelling or a symbol can contain a shorter whole-word match.
            // Protect the literal output, leaving differently cased explicit triggers available.
            guard spelling.utf16.count > 1, !spelling.allSatisfy(\.isWhitespace),
                  spelling.unicodeScalars.contains(where: { !self.isWordCharacter($0) }) else { return nil }
            return try? NSRegularExpression(pattern: self.pattern(for: spelling))
        }

        for entry in entries {
            var canonical: NSRegularExpression?
            let replacementRange = NSRange(entry.replacement.startIndex..., in: entry.replacement)
            let replacementContent = self.lettersAndDigits(entry.replacement)
            for trigger in entry.triggers {
                guard !trigger.isEmpty else { continue }

                let consumesHorizontalSeparators = !entry.replacement.isEmpty &&
                    entry.replacement.allSatisfy(\.isWhitespace)
                let escapedTrigger = self.pattern(
                    for: trigger,
                    consumesHorizontalSeparators: consumesHorizontalSeparators
                )
                guard let regex = try? NSRegularExpression(
                    pattern: escapedTrigger,
                    options: entry.caseSensitive ? [] : .caseInsensitive
                ) else { continue }

                let needsProtection = regex.matches(in: entry.replacement, range: replacementRange).contains {
                    $0.range.length < replacementRange.length
                }
                if needsProtection, canonical == nil {
                    canonical = try? NSRegularExpression(pattern: self.pattern(for: entry.replacement), options: entry.caseSensitive ? [] : .caseInsensitive)
                }
                let triggerContent = self.lettersAndDigits(trigger)
                let changesOnlyFormatting = triggerContent == replacementContent && !triggerContent.isEmpty
                patterns.append(DictionaryReplacementRule(
                    entryID: entry.id,
                    trigger: trigger,
                    regex: regex,
                    template: NSRegularExpression.escapedTemplate(for: entry.replacement),
                    canonical: needsProtection ? canonical : nil,
                    protectedOutputs: protectedOutputs,
                    changesOnlyFormatting: changesOnlyFormatting,
                    formattingOutputRegex: entry.caseSensitive && changesOnlyFormatting
                        ? try? NSRegularExpression(pattern: self.pattern(for: entry.replacement), options: .caseInsensitive)
                        : nil
                ))
            }
        }

        // Boundaries, escape characters and optional separators are not part of a spelling.
        // Otherwise "C" runs before "C#", and a line break can consume part of a longer phrase.
        return patterns.sorted { $0.trigger.count > $1.trigger.count }
    }

    /// Let another rule consume a whole result (chaining), but never a piece of a longer
    /// spelling that was already resolved, explicitly left unchanged or rejected.
    @MainActor
    static func applyToDictation(
        _ text: String,
        rules: [Self],
        onReplacement: ((Self, NSRange, String, String) -> Void)? = nil,
        onInitialReplacement: (@MainActor (Self) -> Void)? = nil,
        isRejected: @escaping (UUID, String, String) -> Bool
    ) -> String {
        let notify: ((Self) -> Void)?
        if let onInitialReplacement { notify = { rule in onInitialReplacement(rule) } } else { notify = nil }
        return self.apply(
            text,
            rules: rules,
            onReplacement: onReplacement,
            onInitialReplacement: notify,
            isRejected: isRejected,
            checkCancellation: {}
        )
    }

    /// Only interior UTF-16 offsets are forbidden cuts. A rule for the whole name can still chain.
    static func protectedInterior(in text: String, rules: [Self], checkCancellation: () throws -> Void) rethrows -> IndexSet {
        var interior = IndexSet()
        let full = NSRange(text.startIndex..., in: text)
        for regex in rules.first?.protectedOutputs ?? [] {
            try checkCancellation()
            for match in regex.matches(in: text, range: full) where match.range.length > 1 {
                interior.insert(integersIn: (match.range.location + 1)..<NSMaxRange(match.range))
            }
        }
        return interior
    }

    /// Completed meeting turns use the same chain and boundaries on their own worker.
    static func apply(
        _ text: String,
        rules: [Self],
        onReplacement: ((Self, NSRange, String, String) -> Void)? = nil,
        onInitialReplacement: ((Self) -> Void)? = nil,
        isRejected: @escaping (UUID, String, String) -> Bool = { _, _, _ in false },
        protectedOffsets: IndexSet = [],
        checkCancellation: () throws -> Void
    ) rethrows -> String {
        var result = text
        var protected = protectedOffsets
        var interior = try self.protectedInterior(in: text, rules: rules, checkCancellation: checkCancellation)
        // Edits arrive right to left. Shift the boundaries along with each surviving spelling.
        func protect(_ range: NSRange, length: Int) {
            if length != range.length, !protected.isEmpty {
                protected.shift(startingAt: NSMaxRange(range), by: length - range.length)
            }
            if length != range.length, !interior.isEmpty {
                interior.remove(integersIn: range.location..<NSMaxRange(range))
                interior.shift(startingAt: NSMaxRange(range), by: length - range.length)
            }
            if length > 1 { interior.insert(integersIn: (range.location + 1)..<(range.location + length)) }
        }

        for rule in rules {
            try checkCancellation()
            let initial = onInitialReplacement != nil && rule.formattingOutputRegex != nil
                ? result.firstIndex(where: { $0.isLetter }).map { $0.utf16Offset(in: result) } : nil
            result = DictionaryReplacementProtection.replacingMatches(
                in: result, regex: rule.regex, template: rule.template, canonical: rule.canonical,
                onReplacement: { range, heard, replacement in
                    protect(range, length: replacement.utf16.count)
                    onReplacement?(rule, range, heard, replacement)
                },
                shouldReplace: { range, heard, replacement in
                    guard protected.isEmpty || !protected.intersects(integersIn: range.location..<NSMaxRange(range)) else { return false }
                    guard !interior.contains(range.location), !interior.contains(NSMaxRange(range)) else { return false }
                    let rejected = isRejected(rule.entryID, replacement, heard)
                    if rejected || heard == replacement { protect(range, length: range.length) }
                    guard !rejected else { return false }
                    if let initial, NSLocationInRange(initial, range) { onInitialReplacement?(rule) }
                    // Canonically equal strings can have different UTF-16 lengths. Do not
                    // move subsequent ranges without a corresponding replacement event.
                    return heard != replacement
                }
            )
        }
        return result
    }

    /// Restore only an initial occurrence known to have matched this rule before cleanup.
    /// An ordinary unmatched "Am I..." has no such provenance and must keep its capitalization.
    func restoringInitialOutput(in text: String) -> String {
        guard let outputRegex = self.formattingOutputRegex,
              let firstLetter = text.firstIndex(where: { $0.isLetter }),
              let match = outputRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              NSLocationInRange(NSRange(text.startIndex..<firstLetter, in: text).length, match.range)
        else { return text }
        // Cleanup can expand the first word into an entire saved phrase.
        let interior = Self.protectedInterior(in: text, rules: [self], checkCancellation: {})
        guard !interior.contains(match.range.location), !interior.contains(NSMaxRange(match.range)) else { return text }
        let replacement = outputRegex.replacementString(for: match, in: text, offset: 0, template: self.template)
        return (text as NSString).replacingCharacters(in: match.range, with: replacement)
    }

    /// Reapplying content-changing rules after cleanup can expand or chain replacements twice.
    private static func lettersAndDigits(_ text: String) -> String {
        String(text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
    }

    static func pattern(
        for trigger: String,
        consumesHorizontalSeparators: Bool = false
    ) -> String {
        let escapedTrigger = self.literalPattern(for: trigger)
        let prefix = self.startsWithWordCharacter(trigger) ? "\\b" : ""
        let suffix = self.endsWithWordCharacter(trigger) ? "\\b" : ""
        let separator = consumesHorizontalSeparators ? "[ \\t]*" : ""
        return separator + prefix + escapedTrigger + suffix + separator
    }

    /// ICU literals distinguish composed and decomposed letters. Match both spellings
    /// of the same letter without stripping accents or normalizing the source ranges.
    private static func literalPattern(for trigger: String) -> String {
        let escape = NSRegularExpression.escapedPattern(for:)
        guard !trigger.utf8.allSatisfy({ $0 < 128 }),
              !trigger.precomposedStringWithCanonicalMapping.utf8.elementsEqual(trigger.decomposedStringWithCanonicalMapping.utf8)
        else { return escape(trigger) }
        return trigger.map { letter in
            let literal = String(letter)
            let composed = literal.precomposedStringWithCanonicalMapping
            let decomposed = literal.decomposedStringWithCanonicalMapping
            guard !composed.utf8.elementsEqual(decomposed.utf8) else { return escape(literal) }
            var alternatives = [composed, decomposed]
            if !alternatives.contains(where: { $0.utf8.elementsEqual(literal.utf8) }) {
                alternatives.append(literal)
            }
            return "(?:" + alternatives.map(escape).joined(separator: "|") + ")"
        }.joined()
    }

    private static func startsWithWordCharacter(_ text: String) -> Bool {
        guard let scalar = text.unicodeScalars.first else { return false }
        return self.isWordCharacter(scalar)
    }

    private static func endsWithWordCharacter(_ text: String) -> Bool {
        guard let scalar = text.unicodeScalars.last else { return false }
        return self.isWordCharacter(scalar)
    }

    private static func isWordCharacter(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
    }
}
