import Foundation

/// A speech model writes a dictated number as words, as digits, or as both. This gives the same text with
/// every number in digits, so that one set of rules reads them all, and the way back to the source.
struct PIISpokenNumbers {
    /// The text with number words as digits. Digit groups stay as they were said: "сорок пять ноль восемь" is "45 0 8".
    let text: String
    private let pieces: [(written: NSRange, source: NSRange)]

    /// Nil when the text says no number in words: then there is nothing more to read than the rules already have.
    init?(_ source: String) {
        let tokens = Self.tokens(in: source)
        guard tokens.contains(where: { $0.value != nil && $0.word != "and" && $0.word != "oh" }) else { return nil }
        let original = source as NSString
        var output = "", length = 0, position = 0
        var pieces: [(written: NSRange, source: NSRange)] = []
        func add(_ part: String, for range: NSRange) {
            if part as NSString != original.substring(with: range) as NSString {
                pieces.append((.init(location: length, length: part.utf16.count), range))
            }
            output += part
            length += part.utf16.count
            position = NSMaxRange(range)
        }
        for run in Self.runs(of: tokens, in: original) {
            var written: [(String, NSRange)] = []
            for group in Self.groups(of: run) { written.append(group) }
            guard !written.isEmpty else { continue }
            for (index, group) in written.enumerated() {
                let between = NSRange(location: position, length: group.1.location - position)
                // Inside a number a comma is only a breath.
                add(index == 0 ? original.substring(with: between) : " ", for: between)
                add(group.0, for: group.1)
            }
        }
        add(original.substring(from: position), for: .init(location: position, length: original.length - position))
        self.text = output
        self.pieces = pieces
    }

    /// The source words of a range of the written text, never a part of a number word.
    func source(of range: NSRange) -> NSRange {
        let start = self.place(range.location, atEnd: false), end = self.place(NSMaxRange(range), atEnd: true)
        return .init(location: start, length: max(0, end - start))
    }

    /// Whether the range has a number that was said in words.
    func isSpoken(_ range: NSRange) -> Bool {
        self.pieces.contains { NSIntersectionRange($0.written, range).length > 0 }
    }

    private func place(_ offset: Int, atEnd: Bool) -> Int {
        var shift = 0
        for piece in self.pieces {
            if offset < piece.written.location || (!atEnd && offset == piece.written.location) { break }
            if atEnd ? offset <= NSMaxRange(piece.written) : offset < NSMaxRange(piece.written) {
                return atEnd ? NSMaxRange(piece.source) : piece.source.location
            }
            shift = NSMaxRange(piece.source) - NSMaxRange(piece.written)
        }
        return offset + shift
    }

    // MARK: Reading

    private struct Token {
        let range: NSRange
        let word: String
        /// A number word. Nil for digits that are digits already.
        var value: Int?
        /// "double five"
        var repeats: Int?
        var isOrdinal = false
        var isDigits = false
        /// A comma ends a number: "пятьсот, три тысячи" is not 503.
        var followsComma = false
    }

    private static let word = try? NSRegularExpression(pattern: #"[\p{L}\p{N}]+(?:-[\p{L}]+)*"#)

    private static func tokens(in source: String) -> [Token] {
        let text = source as NSString
        return (self.word?.matches(in: source, range: NSRange(location: 0, length: text.length)) ?? []).compactMap { match in
            let word = text.substring(with: match.range).lowercased().replacingOccurrences(of: "ё", with: "е")
            if word.allSatisfy(\.isNumber) { return Token(range: match.range, word: word, isDigits: true) }
            if let value = self.cardinals[word] { return Token(range: match.range, word: word, value: value) }
            if let value = self.ordinal(word) { return Token(range: match.range, word: word, value: value, isOrdinal: true) }
            if let times = ["double": 2, "triple": 3][word] { return Token(range: match.range, word: word, repeats: times) }
            // twenty-five
            let parts = word.split(separator: "-").map(String.init)
            if parts.count == 2, let tens = self.cardinals[parts[0]], (20...90).contains(tens), tens % 10 == 0 {
                if let unit = self.cardinals[parts[1]], (1...9).contains(unit) { return Token(range: match.range, word: word, value: tens + unit) }
                if let unit = self.ordinal(parts[1]), (1...9).contains(unit) {
                    return Token(range: match.range, word: word, value: tens + unit, isOrdinal: true)
                }
            }
            return nil
        }
    }

    /// Neighbouring numbers with nothing but a space, a comma or a hyphen between them, and a word among them.
    private static func runs(of tokens: [Token], in source: NSString) -> [[Token]] {
        var runs: [[Token]] = []
        for token in tokens {
            if let last = runs.last?.last {
                let end = NSMaxRange(last.range)
                let gap = source.substring(with: NSRange(location: end, length: token.range.location - end))
                if gap.utf16.count <= 3, gap.allSatisfy({ $0 == " " || $0 == "," || $0 == "-" || $0 == "\u{a0}" }),
                   token.word != "and" || last.value.map({ $0 % 100 == 0 }) == true {
                    var token = token
                    token.followsComma = gap.contains(",")
                    runs[runs.count - 1].append(token)
                    continue
                }
            }
            if token.word != "and" { runs.append([token]) }
        }
        return runs.filter { run in run.contains { $0.value != nil && $0.word != "and" && $0.word != "oh" } }
    }

    /// What was said as one number becomes one group of digits.
    private static func groups(of run: [Token]) -> [(String, NSRange)] {
        var result: [(String, NSRange)] = []
        var total = 0, part: Int?, range: NSRange?, isZero = false
        func close() {
            if let range, let part { result.append((String(total + part), range)) } else if let range, total > 0 { result.append((String(total), range)) }
            total = 0; part = nil; range = nil; isZero = false
        }
        func open(_ value: Int, _ token: Token) { close(); part = value; range = token.range; isZero = value == 0 }
        var times = 1, repeated: NSRange?
        for token in run {
            if token.followsComma { close() }
            if let repeats = token.repeats { close(); times = repeats; repeated = token.range; continue }
            if token.isDigits {
                close()
                let whole = repeated.map { NSUnionRange($0, token.range) } ?? token.range
                result.append((times > 1 && token.word.count == 1 ? String(repeating: token.word, count: times) : token.word, whole))
                (times, repeated) = (1, nil)
                continue
            }
            guard let value = token.value, token.word != "and" else { continue }
            if let start = repeated {
                close()
                result.append((String(repeating: String(value), count: value < 10 ? times : 1), NSUnionRange(start, token.range)))
                (times, repeated) = (1, nil)
                continue
            }
            if value == 1_000 {
                // две тысячи пятого, nineteen hundred is not said this way
                if let current = part, total == 0, (1...99).contains(current), let begun = range {
                    total = current * 1_000; part = nil; range = NSUnionRange(begun, token.range)
                } else { close(); total = 1_000; range = token.range }
            } else if value == 100, token.word == "hundred" {
                if let current = part, (1...99).contains(current), let begun = range { part = current * 100; range = NSUnionRange(begun, token.range) }
                else { open(100, token) }
            } else if let begun = range, part == nil || (!isZero && self.fits(value, after: part ?? 0)) {
                part = (part ?? 0) + value
                range = NSUnionRange(begun, token.range)
            } else { open(value, token) }
            // пятнадцатого | марта: nothing follows an ordinal inside one number
            if token.isOrdinal { close() }
        }
        close()
        return result
    }

    /// сто + двадцать + три, but not двадцать + двадцать or три + пять.
    private static func fits(_ value: Int, after part: Int) -> Bool {
        if value >= 100 || value == 0 { return false }
        if part >= 100, part % 100 == 0 { return true }
        return part % 100 >= 20 && part % 10 == 0 && value < 10
    }

    // MARK: Words

    private static let cardinals: [String: Int] = {
        var words: [String: Int] = [
            "ноль": 0, "нуль": 0, "нолик": 0, "один": 1, "одна": 1, "одно": 1, "два": 2, "две": 2, "три": 3, "четыре": 4, "пять": 5,
            "шесть": 6, "семь": 7, "восемь": 8, "девять": 9, "десять": 10, "сорок": 40, "девяносто": 90, "сто": 100, "двести": 200,
            "триста": 300, "четыреста": 400, "тысяча": 1_000, "тысячи": 1_000, "тысяч": 1_000,
            "zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
            "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
            "eighteen": 18, "nineteen": 19, "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
            "eighty": 80, "ninety": 90, "hundred": 100, "thousand": 1_000, "and": 0,
        ]
        for (index, stem) in ["один", "две", "три", "четыр", "пят", "шест", "сем", "восем", "девят"].enumerated() { words[stem + "надцать"] = 11 + index }
        for (stem, value) in [("два", 20), ("три", 30)] { words[stem + "дцать"] = value }
        for (stem, value) in [("пять", 5), ("шесть", 6), ("семь", 7), ("восемь", 8), ("девять", 9)] {
            words[stem + "сот"] = value * 100
            if value < 9 { words[stem + "десят"] = value * 10 }
        }
        return words
    }()

    /// пятнадцатое, пятнадцатого, восемьдесят пятом; fifteenth. The day and the year of a date are said this way.
    private static func ordinal(_ word: String) -> Int? {
        if let value = self.englishOrdinals[word] { return value }
        for ending in ["ого", "его", "ое", "ье", "ом", "ем", "ый", "ой", "ий", "ьего", "ьем"] where word.hasSuffix(ending) {
            if let value = self.russianStems[String(word.dropLast(ending.count))] { return value }
        }
        return nil
    }

    private static let russianStems: [String: Int] = {
        var stems: [String: Int] = ["перв": 1, "втор": 2, "трет": 3, "четверт": 4, "пят": 5, "шест": 6, "седьм": 7, "восьм": 8, "девят": 9,
                                    "десят": 10, "двадцат": 20, "тридцат": 30, "сороков": 40, "пятидесят": 50, "шестидесят": 60,
                                    "семидесят": 70, "восьмидесят": 80, "девяност": 90, "двухтысячн": 2_000]
        for (index, stem) in ["один", "две", "три", "четыр", "пят", "шест", "сем", "восем", "девят"].enumerated() { stems[stem + "надцат"] = 11 + index }
        return stems
    }()

    private static let englishOrdinals: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10,
        "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14, "fifteenth": 15, "sixteenth": 16, "seventeenth": 17,
        "eighteenth": 18, "nineteenth": 19, "twentieth": 20, "thirtieth": 30,
    ]
}
