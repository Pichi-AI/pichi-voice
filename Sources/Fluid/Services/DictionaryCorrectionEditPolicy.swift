import Foundation
#if canImport(PichiRussianMorphology)
import PichiRussianMorphology
#endif

/// Eligibility for automatic learning only. Manual dictionary entries remain unrestricted.
/// Keep this separate from observing edits and from acoustic matching so it can be replaced.
nonisolated enum DictionaryCorrectionEditPolicy {
    /// Feedback preserves meaningful symbols: C, C++ and C# are different terms.
    static func feedbackIdentity(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }
    static func identity(_ text: String) -> String {
        self.feedbackIdentity(text).replacingOccurrences(of: "ё", with: "е")
    }

    static func allows(heard: String, corrected: String, inSavedCompound: Bool = false, addedWords: Bool = false) -> Bool {
        guard self.isTerm(heard), self.isTerm(corrected) else { return false }
        let before = heard.lowercased()
        let after = corrected.lowercased()
        // Preserve deliberate brand capitalization. Negative learning separately rejects it.
        guard before != after else { return heard != corrected }
        let oldWords = before.split(whereSeparator: \.isWhitespace)
        let newWords = after.split(whereSeparator: \.isWhitespace)
        if before.filter(\.isNumber) != after.filter(\.isNumber) { return false }
        if !inSavedCompound, oldWords.count == newWords.count,
           zip(oldWords, newWords).allSatisfy({ $0 == $1 || self.isAnotherForm(String($0), String($1)) }) { return false }
        if oldWords.count > 1 || newWords.count > 1 {
            if self.containsWords(oldWords, in: newWords) || self.containsWords(newWords, in: oldWords) { return addedWords }
            let differentScripts = self.crossesAlphabets(before, after)
            if differentScripts {
                // A short spoken name, a sequence of letter names or a phrase that sounds the same, never two unrelated sentences.
                guard min(oldWords.count, newWords.count) == 1 || inSavedCompound || DictionarySoundalike.matches(heard, corrected) else { return false }
            } else {
                let left = before.filter { !$0.isWhitespace }
                // Signs are spoken as words: "C plus plus", "C sharp", "R and D".
                let right = [("+", "plus"), ("#", "sharp"), ("&", "and")].reduce(after.filter { !$0.isWhitespace }) {
                    $0.replacingOccurrences(of: $1.0, with: $1.1)
                }
                let longest = max(left.count, right.count)
                guard self.editDistance(left, right) <= max(2, Int((Double(longest) * 0.4).rounded(.up))) else { return false }
            }
        } else if !inSavedCompound {
            #if canImport(PichiRussianMorphology)
            if corrected.first?.isLowercase == true, (try? SensitiveDictionaryMorphologySnapshot().forms(for: before)) != nil,
               (try? SensitiveDictionaryMorphologySnapshot().forms(for: after)) != nil { return false }
            #endif
            if after.contains("."), !before.contains("."), !self.crossesAlphabets(before, after),
               !after.hasPrefix(before), !before.contains(after.split(separator: ".").first.map(String.init) ?? after),
               self.editDistance(before, after) > max(2, after.count / 2) { return false }
        }
        return !self.isInflection(base: before, changed: after) &&
            !self.isInflection(base: after, changed: before)
    }

    private static func crossesAlphabets(_ lhs: String, _ rhs: String) -> Bool {
        func script(_ value: String) -> Int {
            let letters = value.unicodeScalars.filter { CharacterSet.letters.contains($0) }
            if letters.isEmpty { return 0 }
            if letters.allSatisfy({ (0x0400...0x04ff).contains($0.value) }) { return 1 }
            return letters.allSatisfy { (97...122).contains($0.value) } ? 2 : 0
        }
        return script(lhs) + script(rhs) == 3
    }

    /// Bounded names only. Dots and ampersands join components, plus/hash end a language name.
    static func isTerm(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 80, text.rangeOfCharacter(from: .newlines) == nil else { return false }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard (1...4).contains(words.count) else { return false }
        return words.allSatisfy { word in
            guard word.count <= 40, let first = word.first, first.isLetter || first.isNumber else { return false }
            var body = word
            if body.hasSuffix("++") { body = body.dropLast(2) } else if body.hasSuffix("#") || body.hasSuffix("+") { body = body.dropLast() }
            var needsLetter = true
            for symbol in body {
                if symbol.isLetter || symbol.isNumber { needsLetter = false } else if !needsLetter, "'-’.&".contains(symbol) { needsLetter = true } else { return false }
            }
            return !needsLetter
        }
    }

    /// Native ASR may attach terminal punctuation or spell a compound with &.
    /// Only explicitly selected acoustic evidence uses this comparison spelling;
    /// it grants no permission to create a permanent text replacement.
    static func acousticSpelling(_ text: String) -> String? {
        guard !text.isEmpty, text.count <= 80,
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let value = text.replacingOccurrences(of: "&", with: " ")
            .trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
        return self.isTerm(value) ? value : nil
    }

    /// False when the user only wrote more words beside a label of the dictionary: the label itself was right.
    static func rejects(_ label: String, replacedWith text: String) -> Bool {
        !self.containsWords(self.feedbackIdentity(label).split(separator: " "), in: self.feedbackIdentity(text).split(separator: " "))
    }

    private static func containsWords(_ words: [Substring], in text: [Substring]) -> Bool {
        var rest = words[...]
        for word in text where word == rest.first { rest.removeFirst() }
        return rest.isEmpty
    }

    static func editDistance(_ first: String, _ second: String) -> Int {
        self.editDistance(first, second, limit: .max)
    }

    /// Unit-cost Levenshtein distance in Swift Characters. Return limit + 1 above
    /// the cutoff. Treat a negative cutoff as zero.
    static func editDistance(_ first: String, _ second: String, limit: Int) -> Int {
        if first == second { return 0 }
        guard limit > 0 else { return 1 }
        var left = Array(first), right = Array(second)
        if left.count < right.count { swap(&left, &right) }
        guard left.count - right.count <= limit else { return limit + 1 }

        // Equal ends cost nothing. Trim whole graphemes, including composite ones.
        var start = 0
        while start < right.count, left[start] == right[start] { start += 1 }
        var rows = left.count - start, columns = right.count - start
        while columns > 0, left[start + rows - 1] == right[start + columns - 1] {
            rows -= 1
            columns -= 1
        }
        guard columns > 0 else { return rows }

        // No distance exceeds the longer remainder. Clamp before arithmetic
        // so the exact call can use Int.max without overflowing.
        let width = min(limit, rows)
        let outside = width + 1
        var costs = Array(0...columns)
        for i in 1...rows {
            let low = max(1, i - width), high = min(columns, i + width)
            var diagonal = costs[low - 1]
            costs[low - 1] = low == 1 ? i : outside
            var best = outside
            let character = left[start + i - 1]
            for j in low...high {
                let above = costs[j]
                let cost = character == right[start + j - 1] ? diagonal : min(diagonal, above, costs[j - 1]) + 1
                costs[j] = cost
                diagonal = above
                best = min(best, cost)
            }
            // Any path within the cutoff must cross this row inside the band.
            guard best <= width else { return outside }
            if high < columns { costs[high + 1] = outside }
        }
        return min(costs[columns], outside)
    }

    /// The same word with another ending: "Маша" and "Маше", but also names and loanwords the lexicon does not know, such as
    /// "джира" and "джиру", "задеплоить" and "задеплоил".
    private static func isAnotherForm(_ word: String, _ other: String) -> Bool {
        #if canImport(PichiRussianMorphology)
        if (try? SensitiveDictionaryMorphologySnapshot().forms(for: word))?.contains(other) == true { return true }
        #endif
        if self.isInflection(base: word, changed: other) || self.isInflection(base: other, changed: word) { return true }
        let stem = word.commonPrefix(with: other)
        guard stem.count >= 3, (word + other).unicodeScalars.allSatisfy({ (0x0400...0x04ff).contains($0.value) }) else { return false }
        let endings = [word, other].map { String($0.dropFirst(stem.count)) }
        return self.russianEndings.contains { $0.isSuperset(of: endings) }
    }

    /// Of names and things, and of verbs. Any other difference is a spelling: "Квантела" and "Квантелла".
    private static let russianEndings: [Set<String>] = [
        ["", "а", "я", "у", "ю", "ы", "и", "е", "о", "й", "ь", "ой", "ей", "ом", "ем", "ов", "ев", "ам", "ям", "ами", "ями", "ах", "ях"],
        ["ть", "л", "ла", "ло", "ли"]
    ]

    private static func isInflection(base: String, changed: String) -> Bool {
        // These are narrow English spelling patterns, not arbitrary suffix/substring matching.
        // Do not apply English suffix rules to other scripts or short names such as Jo → Jos.
        guard base.count >= 3, base.utf8.allSatisfy({ (97...122).contains($0) }) else { return false }
        if changed == base + "'s" || changed == base + "’s" { return true }
        if !base.hasSuffix("s"), changed == base + "s" { return true }
        if ["s", "x", "z", "ch", "sh"].contains(where: base.hasSuffix), changed == base + "es" { return true }
        if base.hasSuffix("y"), let preceding = base.dropLast().last,
           !"aeiou".contains(preceding), changed == String(base.dropLast()) + "ies" { return true }
        // Require a longer stem for tense changes to preserve short spelling repairs.
        guard base.count >= 4 else { return false }
        if changed == base + "ed" || changed == base + "ing" { return true }
        if base.hasSuffix("e") {
            return changed == base + "d" || changed == String(base.dropLast()) + "ing"
        }
        return false
    }
}

/// Compares two spellings by letters after a rough transliteration.
nonisolated enum DictionarySoundalike {
    static func matches(_ heard: String, _ corrected: String) -> Bool { self.distance(heard, corrected) <= 0.5 }

    /// The part of a phrase that corrects the heard text. Who corrects the last word of a dictation and writes on has typed more
    /// than a name: it is the beginning that sounds most like the heard text. Only capitalized words alone can belong to it as well.
    /// A small word added in front, "the" or "с", does not belong to it either.
    static func name(in typed: String, heard: String, isTypedOn: Bool = true) -> String {
        let words = typed.split(whereSeparator: \.isWhitespace), spoken = heard.split(whereSeparator: \.isWhitespace)
        guard words.count > (isTypedOn ? 1 : spoken.count) else { return typed }
        // Nothing was added to it: "pichi ai" for "pichi.ai".
        if words.last?.contains(where: \.isLetter) == true, self.sound(typed) == self.sound(heard) { return typed }
        let starts = words.indices.prefix(3).prefix { $0 == 0 || words[$0 - 1].first?.isLowercase == true }
        let ends = starts.map { start in
            words.indices.dropFirst(start).prefix(8).map { (self.distance(heard, String(typed[words[start].startIndex..<words[$0].endIndex])), start, $0) }
                .min { ($0.0, $0.2) < ($1.0, $1.2) } ?? (1, 0, 0)
        }
        var (distance, first, last) = ends[0]
        for end in ends.dropFirst() where end.0 < distance && end.0 <= 0.5 { (distance, first, last) = end }
        if distance > 0.5 {
            guard isTypedOn else { return typed }
            last = 0
        }
        let isName = words[(last + 1)...].allSatisfy { $0.first?.isUppercase == true || spoken.contains($0) }
        return String(typed[words[first].startIndex..<(isName ? typed.endIndex : words[last].endIndex)])
    }

    private static func distance(_ heard: String, _ corrected: String) -> Double {
        let spoken = self.variants(heard)
        return self.variants(corrected).flatMap { wanted in
            spoken.map { max(self.difference($0, wanted), self.difference(self.consonants($0), self.consonants(wanted))) }
        }.min() ?? 1
    }

    private static func difference(_ left: String, _ right: String) -> Double {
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

/// Correcting one spoken occurrence does not authorize replacing that spelling
/// everywhere. Acoustic correction handoffs require an explicit text-rule choice.
nonisolated enum DictionaryTrainingSpellingPolicy {
    /// A list prefilled from the dictionary is not itself a training attempt.
    static func confirmed(accepted: [String], attempts: [String], manual: Set<String>) -> [String] {
        let chosen = Set((attempts + Array(manual)).map(DictionaryCorrectionEditPolicy.feedbackIdentity))
        return accepted.filter { chosen.contains(DictionaryCorrectionEditPolicy.feedbackIdentity($0)) }
    }

    static func exactTriggers(accepted: [String], manuallyConfirmed: Set<String>, acousticCorrection: Bool) -> [String] {
        guard acousticCorrection else { return accepted }
        return accepted.filter { manuallyConfirmed.contains($0) }
    }
}

/// One user correction propagates only to identical complete terms in this text.
/// This does not create a permanent dictionary replacement rule.
nonisolated struct DictionaryCorrectionReplacementPlan: Equatable {
    let sourceText: String
    let ranges: [NSRange]
    let text: String
    let replacement: String
    let replacements: [String]

    init?(sourceText: String, range: NSRange, replacement: String, scope: NSRange? = nil, protectedRanges: [NSRange] = [], matchingCaseVariants: Bool = false) {
        let source = sourceText as NSString
        let scope = scope ?? NSRange(location: 0, length: source.length)
        guard source.length <= 100_000, replacement.utf16.count <= 320,
              Self.isValid(scope, in: sourceText), range.length > 0,
              Self.isValid(range, in: sourceText),
              range.location >= scope.location, NSMaxRange(range) <= NSMaxRange(scope) else { return nil }
        let heard = source.substring(with: range)
        var matches = [range]
        if DictionaryCorrectionEditPolicy.isTerm(heard), DictionaryCorrectionEditPolicy.isTerm(replacement) {
            matches += Self.unfinishedRanges(of: heard, replacement: replacement, in: sourceText, scope: scope, protectedRanges: protectedRanges, ignoringCase: matchingCaseVariants)
                .filter { $0 != range && NSIntersectionRange($0, range).length == 0 }
        }
        self.ranges = matches.sorted { $0.location < $1.location }
        self.sourceText = sourceText
        self.replacement = replacement
        let ordered = self.ranges
        self.replacements = ordered.map { match in
            // "iPhone" keeps its letters at the start of a sentence too.
            guard matchingCaseVariants, replacement.first?.isLowercase == true, !replacement.contains(where: \.isUppercase),
                  source.substring(with: match).first?.isUppercase == true,
                  Self.beginsSentence(match, in: sourceText) else { return replacement }
            return replacement.prefix(1).uppercased() + replacement.dropFirst()
        }
        let size = zip(ordered, self.replacements).reduce(source.length) { $0 + $1.1.utf16.count - $1.0.length }
        guard size <= 100_000 else { return nil }
        let result = NSMutableString(string: sourceText)
        for (match, word) in zip(ordered, self.replacements).reversed() {
            result.replaceCharacters(in: match, with: word)
        }
        self.text = result as String
    }

    static func beginsSentence(_ range: NSRange, in text: String) -> Bool {
        guard let span = Range(range, in: text) else { return false }
        let preceding = text[..<span.lowerBound].reversed().first { !" \t«“\"(’".contains($0) }
        return preceding.map { ".!?…\n\r".contains($0) } ?? true
    }

    init(source: String, ranges: [NSRange], replacements: [String], text: String) {
        self.sourceText = source
        self.ranges = ranges
        self.replacement = ""
        self.replacements = replacements
        self.text = text
    }

    /// Swift may consider two spellings equal even though their UTF-16 offsets differ.
    func isCurrent(in text: String?) -> Bool {
        text?.utf16.elementsEqual(self.sourceText.utf16) == true
    }

    func mappedRange(_ range: NSRange) -> NSRange? {
        var result = range
        for (edit, word) in zip(self.ranges, self.replacements).reversed() {
            guard let mapped = Self.project(result, replacing: edit, withLength: word.utf16.count) else { return nil }
            result = mapped
        }
        return result
    }

    /// The places where the term still waits for its replacement. "Orbit" in a finished "Orbit Desk" does not:
    /// replacing it again would write one more "Desk" every time.
    static func unfinishedRanges(of term: String, replacement: String, in text: String, scope: NSRange,
                                 protectedRanges: [NSRange] = [], ignoringCase: Bool = false) -> [NSRange] {
        let finished = Self.exactTermRanges(of: replacement, in: text, scope: scope, ignoringCase: ignoringCase)
        return Self.exactTermRanges(of: term, in: text, scope: scope, ignoringCase: ignoringCase).filter { range in
            protectedRanges.allSatisfy { NSIntersectionRange($0, range).length == 0 } &&
                !finished.contains { $0.length >= range.length && NSUnionRange($0, range) == $0 }
        }
    }

    static func exactTermRanges(of term: String, in text: String, scope: NSRange, ignoringCase: Bool = false) -> [NSRange] {
        guard !term.isEmpty, Self.isValid(scope, in: text) else { return [] }
        let source = text as NSString
        var search = scope
        var ranges: [NSRange] = []
        while search.length > 0 {
            let found = source.range(of: term, options: ignoringCase ? [.literal, .caseInsensitive] : .literal, range: search)
            guard found.location != NSNotFound else { break }
            if Self.hasTermBoundaries(found, in: text) { ranges.append(found) }
            let next = NSMaxRange(found)
            search = NSRange(location: next, length: NSMaxRange(scope) - next)
        }
        return ranges
    }

    static func isValid(_ range: NSRange, in text: String) -> Bool {
        guard let span = Range(range, in: text) else { return false }
        return String.Index(span.lowerBound, within: text) != nil && String.Index(span.upperBound, within: text) != nil
    }

    /// A partial overlap cannot identify the same occurrence after replacement.
    static func project(_ range: NSRange, replacing edit: NSRange, withLength length: Int) -> NSRange? {
        guard range.location >= 0, range.location != NSNotFound, range.length >= 0,
              range.length <= Int.max - range.location else { return nil }
        let delta = length - edit.length
        if range.location >= NSMaxRange(edit) {
            return NSRange(location: range.location + delta, length: range.length)
        }
        if NSMaxRange(range) <= edit.location { return range }
        if range.location <= edit.location, NSMaxRange(range) >= NSMaxRange(edit) {
            return NSRange(location: range.location, length: range.length + delta)
        }
        return nil
    }

    private static func hasTermBoundaries(_ range: NSRange, in text: String) -> Bool {
        guard let span = Range(range, in: text),
              String.Index(span.lowerBound, within: text) != nil,
              String.Index(span.upperBound, within: text) != nil else { return false }
        func isTerm(_ character: Character) -> Bool {
            character.unicodeScalars.contains {
                CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0) ||
                    CharacterSet(charactersIn: "'-’_+#&").contains($0)
            }
        }
        if span.upperBound < text.endIndex, text[span.upperBound] == "." {
            let next = text.index(after: span.upperBound)
            if next < text.endIndex, isTerm(text[next]) { return false }
        }
        if span.lowerBound > text.startIndex {
            let prior = text.index(before: span.lowerBound)
            if text[prior] == ".", prior > text.startIndex, isTerm(text[text.index(before: prior)]) { return false }
        }
        return (span.lowerBound == text.startIndex || !isTerm(text[text.index(before: span.lowerBound)])) &&
            (span.upperBound == text.endIndex || !isTerm(text[span.upperBound]))
    }
}

/// Corrections typed into one dictated text. Each is repeated at most once in the other places of its word,
/// so the application can never go on rewriting a field that belongs to the user.
nonisolated struct DictionaryCorrectionRepeats {
    /// Even an editor which changes every response cannot authorize unbounded writes.
    static let maximumWrites = 20

    private var writes = 0
    private var offered: Int?
    private struct Correction {
        let heard: String
        let corrected: String
        let sourceRange: NSRange
        var isWaiting: Bool
        let id: UUID
    }
    private var corrections: [Correction] = []

    private(set) var dispatchedID: UUID?
    var hasWaiting: Bool { self.writes < Self.maximumWrites && self.corrections.contains(where: \.isWaiting) }

    /// False when the user has written this very word by hand as well: the places are meant to differ.
    func canRepeat(_ heard: String, as corrected: String, correctedAt sourceRange: NSRange, in map: DictionaryCorrectionTextMap) -> Bool {
        guard !map.hasTyped(heard, outside: corrected) else { return false }
        let heard = heard.precomposedStringWithCanonicalMapping
        return !self.corrections.contains { correction in
            let written = correction.corrected.precomposedStringWithCanonicalMapping
            return NSIntersectionRange(correction.sourceRange, sourceRange).length == 0 && !DictionaryCorrectionReplacementPlan.exactTermRanges(
                of: heard, in: written, scope: NSRange(location: 0, length: written.utf16.count), ignoringCase: true).isEmpty
        }
    }

    /// The same spoken span has one current correction. In particular,
    /// restoring the original spelling must not reapply an earlier typo.
    mutating func accept(heard: String, corrected: String, sourceRange: NSRange, isRepeated: Bool, id: UUID = UUID()) {
        let isWaiting = isRepeated && heard != corrected
        self.corrections.removeAll { NSIntersectionRange($0.sourceRange, sourceRange).length > 0 }
        self.corrections.append(Correction(heard: heard, corrected: corrected, sourceRange: sourceRange, isWaiting: isWaiting, id: id))
        self.offered = nil
        if self.corrections.count > 64 { self.corrections.removeFirst() }
    }

    /// The field did not take a write. Do not try others in this text.
    mutating func stop() { self.writes = Self.maximumWrites }
    var isStopped: Bool { self.writes >= Self.maximumWrites }

    mutating func cancel(_ id: UUID) {
        guard let index = self.corrections.firstIndex(where: { $0.id == id }) else { return }
        self.corrections[index].isWaiting = false
        if self.offered == index { self.offered = nil }
    }

    /// The next repetition to write with the selection after it, or nil when nothing is left.
    mutating func next(in text: String, scope: NSRange, selection: NSRange,
                       protectedRanges: [NSRange], map: DictionaryCorrectionTextMap, hasExactCaret: Bool = true) -> (plan: DictionaryCorrectionReplacementPlan, selection: NSRange)? {
        self.dispatchedID = nil
        guard self.writes < Self.maximumWrites else { return nil }
        for index in self.corrections.indices where self.corrections[index].isWaiting {
            let correction = self.corrections[index]
            let heard = correction.heard, corrected = correction.corrected
            // Another edit may have made the two places deliberately different.
            if self.canRepeat(heard, as: corrected, correctedAt: correction.sourceRange, in: map),
               let first = DictionaryCorrectionReplacementPlan.unfinishedRanges(
                of: heard, replacement: corrected, in: text, scope: scope, protectedRanges: protectedRanges, ignoringCase: true).first,
                let plan = DictionaryCorrectionReplacementPlan(sourceText: text,
                    range: first,
                    replacement: corrected,
                    scope: scope,
                    protectedRanges: protectedRanges,
                    matchingCaseVariants: true),
                !plan.text.utf16.elementsEqual(text.utf16) {
                // A caret inside another occurrence only delays the batch. An inexact one is compared where the word is typed.
                guard let restored = plan.mappedRange(selection) ?? (hasExactCaret ? nil : selection) else { continue }
                self.corrections[index].isWaiting = false
                self.offered = index
                self.writes += 1
                self.dispatchedID = correction.id
                return (plan, restored)
            }
            self.corrections[index].isWaiting = false
        }
        return nil
    }

    /// The corrections whose other places still hold the heard text.
    func waiting(in map: DictionaryCorrectionTextMap) -> [UUID] {
        self.corrections.filter {
            $0.isWaiting && self.canRepeat($0.heard, as: $0.corrected, correctedAt: $0.sourceRange, in: map) &&
                !DictionaryCorrectionReplacementPlan.unfinishedRanges(of: $0.heard, replacement: $0.corrected, in: map.text,
                    scope: NSRange(location: 0, length: map.text.utf16.count), ignoringCase: true).isEmpty
        }.map(\.id)
    }

    /// Nothing of the last offered repetition was sent to the field: it waits for the next edit.
    mutating func keepWaiting() {
        if let offered = self.offered { self.corrections[offered].isWaiting = true }
        self.offered = nil
    }
}

/// Keeps edits tied to the immutable delivered text while the observer is alive.
/// Ranges are projected backwards through actual edits, never estimated from time.
nonisolated struct DictionaryCorrectionTextMap {
    let originalText: String
    private(set) var text: String
    private var edits: [(range: NSRange, length: Int, deletedLetters: Bool)] = []
    /// What the user has typed since the text was delivered, as UTF-16 offsets into `text`.
    private var typed = IndexSet()

    init(originalText: String) { self.originalText = originalText; self.text = originalText }

    /// Applies exact character edits from a formatting stage while preserving
    /// immutable origin coordinates. Large unrelated rewrites have no mapping.
    mutating func remap(to text: String) -> [(range: NSRange, replacement: String)]? {
        if text == self.text { return [] }
        let before = Array(self.text), after = Array(text)
        guard before.count + after.count <= 16_384 else { return nil }
        var removed = Set<Int>(), added = Set<Int>()
        for change in after.difference(from: before) {
            switch change {
            case let .remove(offset, _, _): removed.insert(offset)
            case let .insert(offset, _, _): added.insert(offset)
            }
        }
        var offsets = [0]
        for character in before { offsets.append(offsets[offsets.count - 1] + String(character).utf16.count) }
        var pairs: [(Int, Int)] = [], source = 0, target = 0
        while source < before.count, target < after.count {
            if removed.contains(source) { source += 1 }
            else if added.contains(target) { target += 1 }
            else { pairs.append((source, target)); source += 1; target += 1 }
        }
        pairs.append((before.count, after.count))
        var edits: [(range: NSRange, replacement: String)] = []
        var sourceStart = 0, targetStart = 0
        for (sourceEnd, targetEnd) in pairs {
            if sourceStart != sourceEnd || targetStart != targetEnd {
                edits.append((NSRange(location: offsets[sourceStart], length: offsets[sourceEnd] - offsets[sourceStart]),
                    String(after[targetStart..<targetEnd])))
            }
            sourceStart = sourceEnd + 1; targetStart = targetEnd + 1
        }
        guard edits.count <= 256 else { return nil }
        var updated = self
        for edit in edits.reversed() {
            guard updated.replace(range: edit.range, replacement: edit.replacement) else { return nil }
        }
        guard updated.text == text else { return nil }
        self = updated
        return edits
    }

    /// Maps an immutable delivered span through confirmed edits. Partial overlap
    /// is ambiguous and cannot authorize a later write to another word.
    func currentRange(forOriginal range: NSRange) -> NSRange? {
        guard DictionaryCorrectionReplacementPlan.isValid(range, in: self.originalText) else { return nil }
        var result = range
        for edit in self.edits {
            guard let next = DictionaryCorrectionReplacementPlan.project(result, replacing: edit.range, withLength: edit.length) else { return nil }
            result = next
        }
        return DictionaryCorrectionReplacementPlan.isValid(result, in: self.text) ? result : nil
    }

    /// True when the user has typed this word, or a part of it, by hand. Inside its own finished replacement it does not count.
    func hasTyped(_ word: String, outside replacement: String) -> Bool {
        !self.typed.isEmpty && DictionaryCorrectionReplacementPlan.unfinishedRanges(
            of: word, replacement: replacement, in: self.text, scope: NSRange(location: 0, length: self.text.utf16.count), ignoringCase: true)
            .contains { self.typed.intersects(integersIn: $0.location..<NSMaxRange($0)) }
    }

    mutating func protectSelection(_ range: NSRange) {
        guard DictionaryCorrectionReplacementPlan.isValid(range, in: self.text) else { return }
        self.typed.insert(integersIn: range.location..<NSMaxRange(range))
    }

    mutating func replace(range: NSRange, replacement: String, isTyped: Bool = false) -> Bool {
        guard self.edits.count < 4096, DictionaryCorrectionReplacementPlan.isValid(range, in: self.text),
              let span = Range(range, in: self.text) else { return false }
        let updated = self.text.replacingCharacters(in: span, with: replacement)
        guard updated.utf16.count <= 100_000 else { return false }
        let removed = self.text[span]
        let deletedLetters = !removed.isEmpty && removed.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
        }
        let length = replacement.utf16.count
        self.edits.append((range, length, deletedLetters))
        let split = isTyped && range.length == 0 && range.location > 0 && range.location < self.text.utf16.count &&
            !self.typed.contains(range.location - 1) && !self.typed.contains(range.location) &&
            replacement.allSatisfy(\.isWhitespace) && !replacement.isEmpty
        let erasedDictation = isTyped && length == 0 && range.length > 0 &&
            !self.typed.contains(integersIn: range.location..<NSMaxRange(range))
        self.typed.remove(integersIn: range.location..<NSMaxRange(range))
        self.typed.shift(startingAt: NSMaxRange(range), by: length - range.length)
        if isTyped { self.typed.insert(integersIn: range.location..<range.location + length) }
        // Deletion has no inserted units to mark. Protect a surviving letter
        // on either cut edge, without claiming the next untouched word.
        if erasedDictation || split {
            let left = self.text[..<span.lowerBound].last
            let right = self.text[span.upperBound...].first
            func letter(_ character: Character?) -> Bool {
                character.map { $0.isLetter || $0.isNumber } == true
            }
            let joined = letter(left) && letter(right)
            // Backspacing the final separator of a partially deleted phrase
            // also changes the word at the other edge of that cut.
            if removed.allSatisfy(\.isWhitespace), let prior = self.edits.dropLast().last,
               prior.deletedLetters, prior.length == 0, prior.range.location == NSMaxRange(range), letter(left) {
                self.typed.insert(range.location - 1)
            }
            if joined || (letter(left) && (letter(removed.first) || removed.first == "'")) { self.typed.insert(range.location - 1) }
            if joined || (letter(right) && letter(removed.last)) { self.typed.insert(range.location + length) }
        }
        self.text = updated
        return true
    }

    func originalRange(for range: NSRange) -> NSRange? {
        guard DictionaryCorrectionReplacementPlan.isValid(range, in: self.text) else { return nil }
        var result = range
        for edit in self.edits.reversed() {
            let replaced = NSRange(location: edit.range.location, length: edit.length)
            if edit.length == 0, edit.deletedLetters,
               result.location == edit.range.location || NSMaxRange(result) == edit.range.location {
                // A removed trailing/leading letter still belongs to this spoken
                // token. Whitespace at an edge does not authorize joining words.
                result.length += edit.range.length
                continue
            }
            guard let previous = DictionaryCorrectionReplacementPlan.project(result, replacing: replaced, withLength: edit.range.length) else { return nil }
            result = previous
        }
        return result.length > 0 && Range(result, in: self.originalText) != nil ? result : nil
    }
}
