import Foundation

/// Reads what Parakeet writes for a sign that its vocabulary does not have. That vocabulary knows every Russian
/// letter except "ё", but also no quotation marks and no dash, so the mark stands for any of them: "ещ<unk>" is
/// "ещё", while "меня<unk>," is a word with a closing quotation mark. A sign nobody can tell is left out.
nonisolated enum UnknownLetters {
    static let mark = "<unk>"

    /// - Parameter isPart: the text stands inside a sentence that the caller does not know.
    static func read(_ text: String, isPart: Bool = false) -> String {
        // Every word of a saved meeting comes through here, so the usual one is told apart by a single byte.
        guard text.utf8.contains(UInt8(ascii: "<")), text.contains(self.mark) else { return text }
        var pieces: [String] = []
        for part in text.components(separatedBy: self.mark) { pieces += pieces.isEmpty ? [part] : [self.mark, part] }
        return self.read(pieces, isPart: isPart).joined()
    }

    /// The same text in the pieces the model wrote it in, as many as came. What a piece loses leaves it shorter or empty.
    static func read(_ pieces: [String], isPart: Bool = false) -> [String] {
        guard pieces.contains(self.mark) else { return pieces }
        var pieces = pieces, before = "", isQuoted = false
        for index in pieces.indices {
            if pieces[index] == self.mark {
                // The rest of the sentence is enough.
                let after = pieces[(index + 1)...].prefix(200).joined()
                pieces[index] = self.letter(between: before, and: after, isQuoted: isQuoted, isPart: isPart) ?? ""
                if pieces[index].isEmpty {
                    isQuoted = after.first?.isLetter == true && before.last?.isLetter != true
                    self.close(gapAt: index, in: &pieces, before: &before)
                }
            }
            before += pieces[index]
        }
        return pieces
    }

    // MARK: - The letter

    private static func letter(between before: String, and after: String, isQuoted: Bool, isPart: Bool) -> String? {
        // "10–15" must not become another number.
        if before.last?.isNumber == true, after.first?.isNumber == true { return "-" }
        let left = String(before.reversed().prefix(while: \.isLetter).reversed()), right = String(after.prefix(while: \.isLetter))
        if let sign = self.sign(between: left, and: right) { return sign }
        guard (left + right).unicodeScalars.allSatisfy({ (0x0400...0x04FF).contains($0.value) }) else { return nil }
        if self.isOfAnotherLanguage(before, after) { return nil }
        guard let last = left.last else { return self.begins(right, after: after) ? (self.beginsSentence(before, isPart: isPart) ? "Ё" : "ё") : nil }
        guard let first = right.first else {
            let word = left.lowercased()
            // "Не" and "пить" are words too, so after an opening quotation mark this is the closing one.
            return self.wordsBeforeTheirLastLetter.contains(word) || (!isQuoted && self.wordsWithAndWithoutIt.contains(word))
                ? (left.count > 1 && left == left.uppercased() ? "Ё" : "ё") : nil
        }
        // Two words that only the mark kept apart.
        if last.isLowercase, first.isUppercase { return " " }
        return last.isUppercase && first.isUppercase ? "Ё" : "ё"
    }

    /// "l’ami" and "don’t", in Ukrainian "п’ять" and in a name "О’Нил": the vocabulary knows only the straight apostrophe.
    /// Between two long words of another alphabet it was a dash.
    private static func sign(between left: String, and right: String) -> String? {
        guard let last = left.last, let first = right.first else { return nil }
        if (left + right).unicodeScalars.allSatisfy({ $0.value < 0x0250 }) {
            return left.count < 3 || right.count < 3 || left.lowercased().hasSuffix("ll") ? "’" : "-"
        }
        if left.count == 1, last.isUppercase, first.isUppercase, right.dropFirst().first?.isLowercase == true { return "’" }
        return "бвгґджзклмнпрстфхцчшщ".contains(last.lowercased()) && "яюєї".contains(first.lowercased()) ? "’" : nil
    }

    /// The vocabulary lacks other letters of these languages too, such as "ў", and Ukrainian has no "ё".
    private static func isOfAnotherLanguage(_ before: String, _ after: String) -> Bool {
        let ends: Set<Character> = [".", "!", "?", "…", "\n"], letters = Set("іїєґўІЇЄҐЎ")
        return before.reversed().prefix(200).prefix { !ends.contains($0) }.contains(where: letters.contains)
            || after.prefix(200).prefix { !ends.contains($0) }.contains(where: letters.contains)
    }

    /// Few words end in "ё", and after any other one the mark is a quotation mark or a dash.
    private static let wordsBeforeTheirLastLetter: Set<String> = [
        "вс", "ещ", "е", "мо", "тво", "сво", "ч", "нич", "чь", "ничь",
        "бель", "жиль", "сырь", "старь", "врань", "ворь", "ружь", "копь", "тряпь", "дубь", "воронь", "хламь", "шмоть", "цевь", "бабь", "мужичь", "рвань",
        "остри", "быти", "небыти", "забыти", "жити", "пити",
    ]
    private static let wordsWithAndWithoutIt: Set<String> = [
        "не", "пить", "лить", "жить", "мыть", "шить", "брить", "бить", "ныть", "вить", "зверь",
    ]

    /// Hardly any word begins with "ё", and before any other one the mark is a quotation mark.
    private static func begins(_ rest: String, after: String) -> Bool {
        if rest.isEmpty { return after.lowercased().hasPrefix("-мо") }
        return self.wordsAfterTheirFirstLetter.contains(rest) || self.beginningsAfterTheFirstLetter.contains(where: rest.hasPrefix)
    }

    private static let wordsAfterTheirFirstLetter: Set<String> = ["ж", "жа", "жу", "жом", "же", "жи", "жей", "жась", "жусь", "жится", "жатся", "кать", "кает", "кнуть", "кнет", "кнул", "кнула", "кнуло"]
    private static let beginningsAfterTheFirstLetter = ["жик", "лк", "лоч", "мк", "рз", "рш", "рни"]

    private static func beginsSentence(_ before: String, isPart: Bool) -> Bool {
        before.last { !$0.isWhitespace }.map { ".!?…".contains($0) } ?? !isPart
    }

    // MARK: - Nothing

    /// Where the mark stood alone, only one of the spaces around it stays, and none before a comma.
    private static func close(gapAt index: Int, in pieces: inout [String], before: inout String) {
        guard before.last?.isWhitespace ?? true else { return }
        guard let next = pieces[(index + 1)...].firstIndex(where: { !$0.isEmpty }), let sign = pieces[next].first else { return }
        if sign.isWhitespace {
            pieces[next] = String(pieces[next].drop(while: \.isWhitespace))
        } else if ".,!?:".contains(sign), let last = pieces[..<index].lastIndex(where: { !$0.isEmpty }) {
            while pieces[last].last?.isWhitespace == true { pieces[last].removeLast() }
            while before.last?.isWhitespace == true { before.removeLast() }
        }
    }
}

/// A text that was saved with the mark of `UnknownLetters`. It reads without the mark and is saved as it was, so nothing
/// that recognition wrote is lost and nothing made from the saved text, such as a summary, becomes outdated.
@propertyWrapper
nonisolated struct ReadableText: Codable, Equatable, Hashable, Sendable {
    private var text: String
    /// What the file says, when that is not `text`.
    private var original: String?

    init(wrappedValue: String) { self.text = wrappedValue }

    init(saved: String) {
        // Meetings are often saved word by word, and such a word rarely begins the sentence.
        self.text = UnknownLetters.read(saved, isPart: !saved.contains(where: \.isWhitespace))
        self.original = self.text == saved ? nil : saved
    }

    var wrappedValue: String {
        get { self.text }
        set { if newValue != self.text { self = .init(wrappedValue: newValue) } }
    }

    /// The text with what the file says, to be put back whole.
    var projectedValue: ReadableText {
        get { self }
        set { self = newValue }
    }

    var saved: String { self.original ?? self.text }

    static func read(_ saved: String) -> String { Self(saved: saved).text }

    /// What reads the same is the same text.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text }
    func hash(into hasher: inout Hasher) { hasher.combine(self.text) }

    init(from decoder: any Decoder) throws {
        self.init(saved: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.saved)
    }
}
