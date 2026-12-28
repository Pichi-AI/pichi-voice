import Foundation
import NaturalLanguage
import PichiRussianMorphology

extension DictionaryAudioLearningService {
    /// The first look at a word loads the language data of macOS, about 0.1 s. It is not for the main thread.
    @concurrent static func prepareSpellingLookup() async {
        async let latin: Void = DictionaryKnownWords.latinIsLoaded
        async let cyrillic: Void = DictionaryKnownWords.cyrillicIsLoaded
        _ = await (latin, cyrillic)
    }

    struct CorrectionTarget {
        let previous: SettingsStore.CustomDictionaryEntry?
        let entry: SettingsStore.CustomDictionaryEntry
        let addedTrigger: String?
        let reason: String?
    }

    struct HistoryEdit {
        let entryID: UUID
        let original: NSRange
        let approvalID: UUID
        let requestID: UUID?
        weak var history: TranscriptionHistoryStore?

        func sameOccurrence(as other: HistoryEdit) -> Bool {
            self.entryID == other.entryID && self.original == other.original
        }

        func isConfirmed(as label: String) -> Bool {
            guard let row = self.history?.entries.first(where: { $0.id == self.entryID }) else { return false }
            return row.sourceFragments.contains {
                $0.correctionID == self.approvalID && $0.originalRange == self.original &&
                    $0.text == label && $0.isValid(in: row.sourceTranscriptText)
            }
        }
    }

    /// Only explicit edits enter this short-lived record. Replaying an audio sample, retaining
    /// a voice match or propagating a correction cannot create another observation.
    struct SpellingObservation {
        let dictation: UUID
        let history: HistoryEdit?
        let spelling: String
        let label: String
        let targetID: UUID
        let savedAt: Date

        init?(_ candidate: AutomaticDictionaryCorrectionCandidate, targetID: UUID, history: HistoryEdit?, savedAt: Date) {
            let heard = candidate.heardText, corrected = candidate.correctedText
            guard heard.utf16.count <= 80, corrected.utf16.count <= 80,
                  heard.count >= 5, corrected.count >= 5, corrected.first?.isUppercase == true,
                  heard.allSatisfy(\.isLetter), corrected.allSatisfy(\.isLetter),
                  let source = history?.entryID ?? candidate.observationID?.split(separator: ":").first.flatMap({ UUID(uuidString: String($0)) }) else { return nil }
            self.dictation = source
            self.history = history
            self.spelling = DictionaryCorrectionEditPolicy.feedbackIdentity(heard)
            self.label = corrected
            self.targetID = targetID
            self.savedAt = savedAt
        }

        func confirmed(by observations: [UUID: Self], excluding eventID: UUID) -> Bool {
            // A field and its history mirror have different identifiers. Never count them twice.
            var confirmed = false
            for (id, prior) in observations where id != eventID && self.spelling == prior.spelling {
                guard prior.history?.isConfirmed(as: prior.label) != false else { continue }
                guard self.targetID == prior.targetID, self.label == prior.label else { return false }
                if (self.history == nil) == (prior.history == nil), self.dictation != prior.dictation { confirmed = true }
            }
            return confirmed
        }
    }

    /// Plan against the latest entries, preserving the user's spelling, UUID and case mode.
    /// An explicit correction of one occurrence does not grant ownership of any existing rule.
    static func correctionTarget(heard: String, corrected: String, entries: [SettingsStore.CustomDictionaryEntry],
                                 repeated: (UUID) -> Bool = { _ in false }, rejections: DictionaryTextRejectionStore? = nil) -> CorrectionTarget? {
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
        if !spelling.isEmpty, (rejections ?? .shared).rejects(entryID: entry.id, label: entry.replacement, heard: spelling) {
            reason = "rejected_spelling"
        } else if entry.triggers.contains(where: { Policy.identity($0) == heardKey }) {
            reason = nil
        } else if entry.caseSensitive {
            reason = "exact_case_rule"
        } else if entry.triggers.count >= 50 {
            reason = "variant_limit"
        } else if key == heardKey || !(self.safeSpelling(spelling, for: label) ||
            (previous?.replacement == label && repeated(entry.id) && self.safeRepeatedSpelling(spelling, for: label))) {
            reason = "protected_spelling"
        } else if self.conflicts(spelling, entry: entry, entries: entries) {
            reason = "claimed_spelling"
        } else {
            entry.triggers.append(spelling)
            return CorrectionTarget(previous: previous, entry: entry, addedTrigger: spelling, reason: nil)
        }
        return CorrectionTarget(previous: previous, entry: entry, addedTrigger: nil, reason: reason)
    }

    /// A second explicit edit can confirm an unusual pronunciation of an existing name.
    /// Refuse ordinary words, names in the lexicon, missing language data and partial phrases.
    private static func safeRepeatedSpelling(_ spelling: String, for label: String) -> Bool {
        guard label.first?.isUppercase == true, DictionaryCorrectionEditPolicy.allows(heard: spelling, corrected: label) else { return false }
        return [spelling, label].allSatisfy {
            $0.count >= 5 && $0.allSatisfy(\.isLetter) && DictionaryKnownWords.knows($0.lowercased(), names: true) == false
        }
    }

    /// A short trigger inside another rule can still fire when that rule's exact case differs.
    /// Also avoid chaining the new output through an existing trigger.
    private static func conflicts(_ spelling: String, entry: SettingsStore.CustomDictionaryEntry,
                                  entries: [SettingsStore.CustomDictionaryEntry]) -> Bool {
        let others = entries.filter { $0.id != entry.id } + BuiltInDictionary.entries
        guard DictionaryAudioSpan.textClaimed(words: spelling.split(separator: " ").map(String.init), entries: others).isEmpty else { return true }
        let heard = DictionaryCorrectionEditPolicy.identity(spelling)
        let label = DictionaryCorrectionEditPolicy.identity(entry.replacement)
        guard let pattern = try? NSRegularExpression(pattern: DictionaryReplacementRule.pattern(for: heard), options: .caseInsensitive) else { return true }
        let folded = spelling.contains("ё") || spelling.contains("Ё")
        for other in others {
            for term in other.triggers + [other.replacement] {
                guard folded || term.contains(where: { !$0.isLetter || $0 == "ё" || $0 == "Ё" }) else { continue }
                let key = DictionaryCorrectionEditPolicy.identity(term)
                if pattern.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil { return true }
            }
            if other.triggers.contains(where: { $0.caseInsensitiveCompare(entry.replacement) == .orderedSame }),
               DictionaryCorrectionEditPolicy.identity(other.replacement) != label { return true }
        }
        return false
    }

    /// For an immediate rule the heard spelling must be no known word, name or
    /// form of one, and must sound like the correction. Otherwise only the word is saved.
    /// The word lists are local and immutable. No network spell checker or user dictionaries are used.
    static func safeSpelling(_ text: String, for corrected: String) -> Bool {
        guard DictionaryCorrectionEditPolicy.isTerm(text), text.count >= 3, !text.contains(where: \.isNumber),
              DictionarySoundalike.matches(text, corrected) else { return false }
        let isTransliteration = DictionaryKnownWords.script(text) != DictionaryKnownWords.script(corrected)
        // "дизайн" written as "design" is the wish of one sentence. "Design" is a name.
        if isTransliteration, corrected == corrected.lowercased(), DictionaryKnownWords.isOrdinary(corrected) { return false }
        var unknown = false
        for part in text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init) {
            guard let known = DictionaryKnownWords.knows(part, names: !isTransliteration) else { return false }
            if !known, part.count >= 4 || DictionaryKnownWords.script(part) == .cyrillic { unknown = true }
        }
        return unknown
    }
}

/// Word lists of macOS and the Russian lexicon of the application. What has to be loaded is loaded once, on a worker.
nonisolated enum DictionaryKnownWords {
    enum Script { case cyrillic, latin, other }

    static func script(_ text: String) -> Script {
        let letters = text.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if letters.allSatisfy({ (0x0400...0x04FF).contains($0.value) }) { return letters.isEmpty ? .other : .cyrillic }
        return letters.allSatisfy { (97...122).contains($0.value) } ? .latin : .other
    }

    /// The words of macOS, one per line. Their case tells names from ordinary words. The file is searched where it
    /// lies, about 2 ms a word: in memory the words would take 25 MB for good.
    private static let english = try? Data(contentsOf: URL(fileURLWithPath: "/usr/share/dict/words"), options: .alwaysMapped)

    private static func isListed(_ word: String) -> Bool {
        self.english?.range(of: Data("\n\(word)\n".utf8)) != nil
    }

    private static let vocabulary = NLEmbedding.wordEmbedding(for: .english)
    private static let calendarNames: Set<String> = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return Set((calendar.weekdaySymbols + calendar.monthSymbols).map { $0.lowercased() })
    }()

    /// Only an unknown word asks every list.
    static let latinIsLoaded: Void = { _ = DictionaryKnownWords.knows("zzqxj", names: true) }()
    static let cyrillicIsLoaded: Void = { _ = DictionaryKnownWords.knows("ъъщ", names: true) }()

    /// A base form exists only for a word the system knows: "files" has "file", "Маше" has "Маша".
    private static func lemma(_ word: String, _ language: NLLanguage) -> String? {
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = word
        tagger.setLanguage(language, range: word.startIndex..<word.endIndex)
        return tagger.tag(at: word.startIndex, unit: .word, scheme: .lemma).0?.rawValue
    }

    /// A Mac can lack the Russian language data. A first name then looks like any unknown word.
    static let tellsRussianNames = DictionaryKnownWords.lemma("маше", .russian) != nil

    /// One lowercase word. nil when there is no list to ask.
    static func knows(_ word: String, names: Bool) -> Bool? {
        switch self.script(word) {
        case .cyrillic:
            do { if try SensitiveDictionaryMorphologySnapshot().forms(for: word) != nil { return true } } catch { return nil }
            guard names else { return false }
            return self.tellsRussianNames ? self.lemma(word, .russian) != nil : nil
        case .latin:
            guard self.english != nil else { return nil }
            if self.calendarNames.contains(word) || self.vocabulary?.contains(word) == true || self.isListed(word) { return true }
            guard let base = self.lemma(word, .english) else { return names && self.isListed(word.capitalized) }
            return names || base.first?.isLowercase == true
        case .other: return nil
        }
    }

    static func isOrdinary(_ text: String, names: Bool = false) -> Bool {
        text.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { self.knows(String($0), names: names) == true }
    }

    /// "home" to "Home" is the style of one sentence, not a spelling to learn.
    static func isOnlyCapitalized(_ heard: String, _ corrected: String) -> Bool {
        heard != corrected && heard.lowercased() == corrected.lowercased() && self.isOrdinary(heard)
    }

    /// "Monday" to "Tuesday", "Маше" to "Пете": the person changed the meaning. "soon" to "Zoom" is a name, unless a sentence begins there.
    static func changesMeaning(_ heard: String, _ corrected: String, startsSentence: Bool) -> Bool {
        let isName = !startsSentence && heard.first?.isLowercase == true && corrected.first?.isUppercase == true
        return !isName && !DictionarySoundalike.matches(heard, corrected) && self.isOrdinary(heard, names: true) && self.isOrdinary(corrected, names: true)
    }
}
