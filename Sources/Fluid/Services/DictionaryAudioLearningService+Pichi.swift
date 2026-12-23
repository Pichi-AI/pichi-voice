import Foundation
import PichiRussianMorphology

extension DictionaryAudioLearningService {
    @concurrent static func prepareSpellingLookup() async {
        _ = DictionaryEnglishWords.shared
    }

    struct CorrectionTarget {
        let previous: SettingsStore.CustomDictionaryEntry?
        let entry: SettingsStore.CustomDictionaryEntry
        let addedTrigger: String?
        let reason: String?
    }

    /// Plan against the latest entries, preserving the user's spelling, UUID and case mode.
    /// An explicit correction of one occurrence does not grant ownership of any existing rule.
    static func correctionTarget(heard: String, corrected: String, entries: [SettingsStore.CustomDictionaryEntry]) -> CorrectionTarget? {
        typealias Policy = DictionaryCorrectionEditPolicy
        let label = corrected.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let key = Policy.identity(label)
        let matches = entries.filter { Policy.identity($0.replacement) == key }
        guard matches.count <= 1, Policy.isTerm(label),
              var entry = matches.first ?? self.correctionTarget(label: label, entries: []) else { return nil }
        let previous = matches.first
        guard !entries.contains(where: { $0.id == entry.id && $0 != previous }) else { return nil }
        let spelling = heard.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let heardKey = Policy.identity(spelling)
        let reason: String?
        if entry.triggers.contains(where: { Policy.identity($0) == heardKey }) {
            reason = nil
        } else if entry.caseSensitive {
            reason = "exact_case_rule"
        } else if entry.triggers.count >= 50 {
            reason = "variant_limit"
        } else if Policy.identity(entry.replacement) == heardKey || !self.safeSpelling(spelling) {
            reason = "protected_spelling"
        } else if !DictionaryAudioSpan.textClaimed(words: spelling.split(separator: " ").map(String.init),
                    entries: entries.filter { $0.id != entry.id }).isEmpty {
            reason = "claimed_spelling"
        } else {
            entry.triggers.append(spelling)
            return CorrectionTarget(previous: previous, entry: entry, addedTrigger: spelling, reason: nil)
        }
        return CorrectionTarget(previous: previous, entry: entry, addedTrigger: nil, reason: reason)
    }

    /// Only unknown spellings may become unconditional rules. The Russian lexicon is
    /// local and immutable. No network spell checker or user dictionaries are used.
    static func safeSpelling(_ text: String) -> Bool {
        guard DictionaryCorrectionEditPolicy.isTerm(text), text.count >= 3,
              !text.contains(where: \.isNumber) else { return false }
        let words = text.lowercased().split(whereSeparator: \.isWhitespace)
        var unknown = false
        for part in words {
            if part.unicodeScalars.allSatisfy({ (0x0400...0x04FF).contains($0.value) }) {
                do {
                    if try SensitiveDictionaryMorphologySnapshot().forms(for: String(part)) == nil { unknown = true }
                } catch { return false }
            } else if part.utf8.allSatisfy({ (97...122).contains($0) }) {
                let words = DictionaryEnglishWords.shared
                guard !words.isEmpty else { return false }
                if part.count >= 4, !words.contains(String(part)) { unknown = true }
            } else { return false }
        }
        return unknown
    }
}

/// Standard macOS read-only word list. Load once on a worker, fail closed until ready.
private nonisolated enum DictionaryEnglishWords {
    static let shared: Set<String> = {
        guard let text = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8),
              !text.isEmpty else { return [] }
        return Set(text.lowercased().split(whereSeparator: \.isNewline).map(String.init))
    }()
}
