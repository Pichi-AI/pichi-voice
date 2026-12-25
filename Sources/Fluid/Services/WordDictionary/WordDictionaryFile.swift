import Foundation

/// A word list anyone can make in a text editor or a spreadsheet: one correct spelling per line and,
/// in a second column named `heard_as`, how that word is heard. It carries no model data, so it serves
/// every speech model.
nonisolated struct WordDictionaryFile: Equatable, Sendable {
    struct Word: Equatable, Sendable {
        var text: String
        var heardAs: [String] = []
    }

    enum Failure: Error, Equatable { case unreadable, tooLarge, tooManyWords, noWords }

    static let maximumBytes = 5_000_000
    static let maximumWords = 20_000
    static let maximumLength = 80
    static let maximumVariants = 50

    private(set) var words: [Word] = []

    init(words: [Word]) {
        for word in words where self.words.count < Self.maximumWords { self.add(Self.undecorated(word.text), heardAs: word.heardAs) }
    }

    init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw Failure.tooLarge }
        guard let text = Self.text(data) else { throw Failure.unreadable }
        if text.first(where: { !$0.isWhitespace }) == "{" {
            try self.readTransfer(Data(text.utf8))
        } else {
            try self.readTable(text)
        }
        guard !self.words.isEmpty else { throw Failure.noWords }
    }

    /// The table this type reads back. A byte order mark keeps Cyrillic readable in Excel.
    func data() -> Data {
        let rows = self.words.map { word in
            [word.text, word.heardAs.joined(separator: "|")].map(Self.quoted).joined(separator: ",")
        }
        return Data(("\u{FEFF}" + (["word,heard_as"] + rows).joined(separator: "\r\n") + "\r\n").utf8)
    }

    // MARK: - Reading

    private static func text(_ data: Data) -> String? {
        if data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) {
            return String(data: data, encoding: .utf16)
        }
        // Pictures, archives and office documents contain zero bytes, a word list never does.
        guard !data.contains(0) else { return nil }
        if let text = String(data: data, encoding: .utf8) {
            return text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        }
        return String(data: data, encoding: .windowsCP1251)
    }

    private static let wordHeadings: Set<String> = [
        "word", "words", "text", "term", "phrase", "to", "replacement", "correction",
        "слово", "слова", "термин", "название", "замена", "правильно",
    ]
    private static let heardHeadings: Set<String> = [
        "heard_as", "heard as", "heard", "aliases", "sounds_like", "sounds like", "from", "original", "misspelling", "wrong",
        "слышится", "слышится как", "как слышится", "ошибка", "неправильно",
    ]

    private mutating func readTable(_ text: String) throws {
        let rows = Self.rows(text).map { $0.map(Self.undecorated) }
        let heading = rows.first?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? []
        if let column = heading.firstIndex(where: Self.wordHeadings.contains) {
            let heardColumn = heading.firstIndex(where: Self.heardHeadings.contains)
            for row in rows.dropFirst() {
                let heard = heardColumn.flatMap { row.indices.contains($0) ? row[$0] : nil } ?? ""
                try self.addRow(row.indices.contains(column) ? row[column] : "", heardAs: Self.variants(heard))
            }
        } else if rows.count == 1 {
            // One line of several cells is a list written in a row.
            for cell in rows[0] { try self.addRow(cell) }
        } else {
            // Without headings nobody can tell the right spelling from the wrong one, and a guess the wrong
            // way round would spoil every recording.
            guard rows.allSatisfy({ $0.dropFirst().allSatisfy { $0.allSatisfy(\.isWhitespace) } }) else { throw Failure.unreadable }
            for row in rows { try self.addRow(row[0]) }
        }
    }

    private mutating func addRow(_ cell: String, heardAs: [String] = []) throws {
        self.add(cell, heardAs: heardAs)
        guard self.words.count <= Self.maximumWords else { throw Failure.tooManyWords }
    }

    /// The dictionary the Mac app exports, see `DictionaryTransferService`.
    private mutating func readTransfer(_ data: Data) throws {
        struct Document: Decodable {
            struct Rule: Decodable { var from: [String], to: String }
            struct Term: Decodable {
                var text: String
                private enum CodingKeys: CodingKey { case text }
                init(from decoder: Decoder) throws {
                    if let text = try? decoder.singleValueContainer().decode(String.self) { self.text = text; return }
                    self.text = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .text)
                }
            }

            var replacements: [Rule]?, customWords: [Term]?
        }
        guard let document = try? JSONDecoder().decode(Document.self, from: data) else { throw Failure.unreadable }
        for rule in document.replacements ?? [] { try self.addRow(rule.to, heardAs: rule.from) }
        for term in document.customWords ?? [] { try self.addRow(term.text) }
    }

    private static func variants(_ cell: String) -> [String] { cell.split(separator: "|").map(String.init) }

    private var positions: [String: Int] = [:]

    private mutating func add(_ cell: String, heardAs: [String] = []) {
        guard let text = Self.cleaned(cell) else { return }
        let key = text.lowercased()
        let index = self.positions[key] ?? self.words.count
        if index == self.words.count {
            self.positions[key] = index
            self.words.append(Word(text: text))
        }
        for variant in heardAs.lazy.compactMap(Self.cleaned)
            where variant != self.words[index].text && !self.words[index].heardAs.contains(variant)
        {
            guard self.words[index].heardAs.count < Self.maximumVariants else { break }
            self.words[index].heardAs.append(variant)
        }
    }

    private static let bullets = CharacterSet(charactersIn: "•·●■▪‣◦*-\u{2013}\u{2014}").union(.whitespacesAndNewlines)

    /// A word copied from a list brings a bullet, a number, quotes or a trademark sign along.
    private static func undecorated(_ cell: String) -> String {
        var text = cell.filter { !"®™©".contains($0) }.trimmingCharacters(in: self.bullets)[...]
        let number = text.prefix(while: \.isNumber).count
        let mark = text.dropFirst(number).first, next = text.dropFirst(number + 1).first
        // "66.ru" is a name.
        if number > 0, mark == "." || mark == ")", let next, next.isWhitespace || next.isLetter && (mark == ")" || !("a"..."z").contains(next)) {
            text = text.dropFirst(number + 1)
        }
        let inside = text.dropFirst().dropLast()
        if let first = text.first, let last = text.last, ["«»", "“”", "„“", "\"\""].contains("\(first)\(last)"),
           !inside.contains(first), !inside.contains(last) { text = inside }
        return String(text)
    }

    private static let invisible = CharacterSet(charactersIn: "\u{00AD}\u{0301}\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}")

    /// Trims a cell to one word or phrase. Stress marks and invisible characters go, a sentence is refused.
    private static func cleaned(_ cell: String) -> String? {
        let words = cell.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let text = String(String.UnicodeScalarView(words.unicodeScalars.filter { !Self.invisible.contains($0) }))
        guard !text.isEmpty, text.count <= Self.maximumLength,
              text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return text
    }

    /// The first line with a separator decides, so that a heading does. Later cells may hold the other ones.
    private static func separator(of text: String) -> Character {
        for line in text.prefix(4096).split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let unquoted = line.split(separator: "\"", omittingEmptySubsequences: false).enumerated().filter { $0.offset.isMultiple(of: 2) }
            if let separator = "\t;,".first(where: { separator in unquoted.contains { $0.element.contains(separator) } }) { return separator }
        }
        return ","
    }

    /// Cells of a comma, semicolon or tab separated table. Quoted cells may hold separators and line breaks.
    private static func rows(_ text: String) -> [[String]] {
        let separator = self.separator(of: text)
        var rows: [[String]] = [], row: [String] = [], cell = ""
        var isQuoted = false, isComment = false, previous: Character?
        func finishRow() {
            row.append(cell)
            if !isComment, !row.allSatisfy({ $0.allSatisfy(\.isWhitespace) }) { rows.append(row) }
            row = []; cell = ""; isComment = false
        }
        for character in text {
            if isQuoted {
                if character == "\"" { isQuoted = false } else { cell.append(character) }
            } else if character == "\"", cell.isEmpty || previous == "\"" {
                // A doubled quote inside a quoted cell is one quote.
                if previous == "\"" { cell.append(character) }
                isQuoted = true
            } else if character == separator {
                row.append(cell); cell = ""
            } else if character.isNewline {
                finishRow()
            } else {
                if character == "#", row.isEmpty, cell.isEmpty { isComment = true }
                cell.append(character)
            }
            previous = character
        }
        finishRow()
        return rows
    }

    private static func quoted(_ cell: String) -> String {
        guard cell.hasPrefix("#") || cell.contains(where: { "\",;\t".contains($0) || $0.isNewline }) else { return cell }
        return "\"" + cell.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
