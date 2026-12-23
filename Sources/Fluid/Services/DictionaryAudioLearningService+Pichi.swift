import Foundation
import NaturalLanguage
import PichiRussianMorphology

extension DictionaryAudioLearningService {
    @concurrent static func prepareSpellingLookup() async {
        DictionaryKnownWords.prepare()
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
        } else if Policy.identity(entry.replacement) == heardKey || !self.safeSpelling(spelling, for: label) {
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

    /// An unconditional rule changes every later dictation. The heard spelling must be no known word, name or
    /// form of one, and must sound like the correction. Otherwise only the word is saved.
    /// The word lists are local and immutable. No network spell checker or user dictionaries are used.
    static func safeSpelling(_ text: String, for corrected: String) -> Bool {
        guard DictionaryCorrectionEditPolicy.isTerm(text), text.count >= 3, !text.contains(where: \.isNumber),
              DictionarySoundalike.matches(text, corrected) else { return false }
        let isTransliteration = DictionaryKnownWords.script(text) != DictionaryKnownWords.script(corrected)
        var unknown = false
        for part in text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init) {
            guard let known = DictionaryKnownWords.knows(part, names: !isTransliteration) else { return false }
            if !known, part.count >= 4 || DictionaryKnownWords.script(part) == .cyrillic { unknown = true }
        }
        return unknown
    }
}

/// Word lists of macOS and the Russian lexicon of the application. They load once on a worker.
nonisolated enum DictionaryKnownWords {
    enum Script { case cyrillic, latin, other }

    static func script(_ text: String) -> Script {
        let letters = text.lowercased().unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if letters.allSatisfy({ (0x0400...0x04FF).contains($0.value) }) { return letters.isEmpty ? .other : .cyrillic }
        return letters.allSatisfy { (97...122).contains($0.value) } ? .latin : .other
    }

    /// The case of the list tells names from ordinary words. Sorted hashes take 2 MB, the words themselves took 25.
    private static let english: [UInt64] = {
        guard let list = try? Data(contentsOf: URL(fileURLWithPath: "/usr/share/dict/words"), options: .mappedIfSafe) else { return [] }
        return list.withUnsafeBytes { bytes in
            var result: [UInt64] = [], hash = Self.emptyHash
            for byte in bytes {
                if byte == 10 {
                    result.append(hash)
                    hash = Self.emptyHash
                } else { hash = Self.hash(hash, byte) }
            }
            return result.sorted()
        }
    }()
    private static let emptyHash: UInt64 = 14_695_981_039_346_656_037
    private static func hash(_ hash: UInt64, _ byte: UInt8) -> UInt64 { (hash ^ UInt64(byte)) &* 1_099_511_628_211 }

    private static func isListed(_ word: String) -> Bool {
        let wanted = word.utf8.reduce(self.emptyHash, self.hash)
        var low = 0, high = self.english.count
        while low < high {
            let middle = (low + high) / 2
            if self.english[middle] < wanted { low = middle + 1 } else { high = middle }
        }
        return low < self.english.count && self.english[low] == wanted
    }

    private static let vocabulary = NLEmbedding.wordEmbedding(for: .english)
    private static let calendarNames: Set<String> = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        return Set((calendar.weekdaySymbols + calendar.monthSymbols).map { $0.lowercased() })
    }()

    static func prepare() {
        _ = self.knows("word", names: true)
        _ = self.calendarNames
    }

    /// A base form exists only for a word the system knows: "files" has "file", "Маше" has "Маша".
    private static func lemma(_ word: String, _ language: NLLanguage) -> String? {
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = word
        tagger.setLanguage(language, range: word.startIndex..<word.endIndex)
        return tagger.tag(at: word.startIndex, unit: .word, scheme: .lemma).0?.rawValue
    }

    /// One lowercase word. nil when there is no list to ask.
    static func knows(_ word: String, names: Bool) -> Bool? {
        switch self.script(word) {
        case .cyrillic:
            do { if try SensitiveDictionaryMorphologySnapshot().forms(for: word) != nil { return true } } catch { return nil }
            return names && self.lemma(word, .russian) != nil
        case .latin:
            guard !self.english.isEmpty else { return nil }
            if self.isListed(word) || self.calendarNames.contains(word) || self.vocabulary?.contains(word) == true { return true }
            guard let base = self.lemma(word, .english) else { return names && self.isListed(word.capitalized) }
            return names || base.first?.isLowercase == true
        case .other: return nil
        }
    }

    static func isOrdinary(_ text: String) -> Bool {
        text.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { self.knows(String($0), names: false) == true }
    }

    /// "home" to "Home" is the style of one sentence, not a spelling to learn.
    static func isOnlyCapitalized(_ heard: String, _ corrected: String) -> Bool {
        heard != corrected && heard.lowercased() == corrected.lowercased() && self.isOrdinary(heard)
    }

    /// "Monday" to "Tuesday": the person changed the meaning.
    static func changesMeaning(_ heard: String, _ corrected: String) -> Bool {
        !DictionarySoundalike.matches(heard, corrected) && self.isOrdinary(heard) && self.isOrdinary(corrected)
    }
}

/// Compares two spellings by letters after a rough transliteration.
nonisolated enum DictionarySoundalike {
    static func matches(_ heard: String, _ corrected: String) -> Bool {
        let spoken = self.variants(heard)
        return self.variants(corrected).contains { wanted in
            spoken.contains { self.distance($0, wanted) <= 0.5 && self.distance(self.consonants($0), self.consonants(wanted)) <= 0.5 }
        }
    }

    private static func distance(_ left: String, _ right: String) -> Double {
        let longest = max(left.count, right.count)
        return longest == 0 ? 0 : Double(DictionaryCorrectionEditPolicy.editDistance(left, right)) / Double(longest)
    }

    /// As written, with abbreviations read letter by letter, and without an ending such as ".js".
    private static func variants(_ text: String) -> Set<String> {
        let name = text.split(separator: ".").first.map(String.init) ?? text
        return Set([text, self.spelledOut(text), name].map(self.sound).filter { !$0.isEmpty })
    }

    private static let letterNames: [Character: String] = [
        "A": "ei", "B": "bi", "C": "si", "D": "di", "E": "i", "F": "ef", "G": "ji", "H": "eich", "I": "ai", "J": "jei", "K": "kei",
        "L": "el", "M": "em", "N": "en", "O": "o", "P": "pi", "Q": "kiu", "R": "ar", "S": "es", "T": "ti", "U": "iu", "V": "vi",
        "W": "dablu", "X": "eks", "Y": "uai", "Z": "zed", "+": "plus", "#": "sharp", "&": "end"
    ]

    private static func spelledOut(_ text: String) -> String {
        let letters = Array(text)
        return letters.indices.map { index in
            let around = [index - 1, index + 1].filter(letters.indices.contains).map { letters[$0] }
            let isLetterName = !letters[index].isLetter || around.isEmpty || around.contains { $0.isUppercase || "+#&".contains($0) }
            let startsWord = index + 1 < letters.count && letters[index + 1].isLowercase
            return isLetterName && !startsWord ? self.letterNames[letters[index]] ?? String(letters[index]) : String(letters[index])
        }.joined()
    }

    private static let cyrillic: [Character: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e", "ж": "j", "з": "z", "и": "i", "й": "i", "к": "k",
        "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f", "х": "h", "ц": "ts",
        "ч": "ch", "ш": "sh", "щ": "sh", "ъ": "", "ы": "i", "ь": "", "э": "e", "ю": "iu", "я": "ia"
    ]
    private static let sounds = [("tion", "shen"), ("tch", "C"), ("ch", "C"), ("sh", "S"), ("ph", "f"), ("ck", "k"), ("qu", "kv"), ("dj", "j"),
                                 ("x", "ks"), ("w", "v"), ("y", "i"), ("ce", "se"), ("ci", "si"), ("c", "k"), ("oo", "u"), ("ee", "i")]

    private static func sound(_ text: String) -> String {
        var result = text.lowercased().replacingOccurrences(of: "йо", with: "ё").filter { $0.isLetter }
            .map { self.cyrillic[$0] ?? String($0) }.joined()
        if result.count > 3, result.hasSuffix("e") { result.removeLast() }
        for (spelling, sound) in self.sounds { result = result.replacingOccurrences(of: spelling, with: sound) }
        return result.reduce(into: "") { if $0.last != $1 { $0.append($1) } }
    }

    private static func consonants(_ sound: String) -> String {
        let voiceless: [Character: Character] = ["b": "p", "d": "t", "g": "k", "z": "s", "v": "f", "j": "C"]
        return String(sound.filter { !"aeiou".contains($0) }.map { voiceless[$0] ?? $0 })
    }
}
