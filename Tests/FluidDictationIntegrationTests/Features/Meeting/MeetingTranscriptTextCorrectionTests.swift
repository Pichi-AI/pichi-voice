@testable import FluidVoice_Debug
import XCTest

/// A correction typed over a paragraph spreads across the stored words that paragraph shows. Whatever it
/// touches keeps its identity, time and speaker, and whatever it does not touch keeps its text as well.
final class MeetingTranscriptTextCorrectionTests: XCTestCase {
    private typealias Correction = MeetingTranscriptTextCorrection
    private typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph

    private func paragraph(_ words: [String]) -> Paragraph {
        let speaker = UUID(), track = UUID()
        return Paragraph(segments: words.enumerated().map { index, text in
            .init(id: UUID(), start: .init(value: Int64(index * 500), timescale: 1000), end: .init(value: Int64(index * 500 + 400), timescale: 1000),
                  sourceTrackID: track, speakerID: speaker, text: text, revision: index, status: .final, overlap: .none,
                  completeness: .complete, attributionState: .assigned)
        })
    }

    private func edit(_ phrase: String, in text: String, file: StaticString = #filePath, line: UInt = #line) throws -> DictionaryInlineTextEdit {
        try XCTUnwrap(DictionaryInlineTextEdit(sourceText: text, range: (text as NSString).range(of: phrase)), "\(phrase) in \(text)", file: file, line: line)
    }

    /// The stored words after a phrase of their paragraph was replaced, with every check a reader relies on.
    private func corrected(_ words: [String], _ phrase: String, _ replacement: String,
                           file: StaticString = #filePath, line: UInt = #line) throws -> [String] {
        let paragraph = self.paragraph(words)
        let edits = try Correction.edits(in: paragraph, at: 0, for: self.edit(phrase, in: paragraph.text, file: file, line: line), replacement: replacement)
        var result = paragraph.segments
        for edit in edits {
            let index = try XCTUnwrap(result.firstIndex { $0.id == edit.segmentID }, file: file, line: line)
            XCTAssertEqual(edit.expectedRevision, result[index].revision, "The edit names the revision it read", file: file, line: line)
            XCTAssertNotEqual(edit.text, result[index].text, "Unchanged words are not saved again", file: file, line: line)
            result[index].text = edit.text
        }
        return result.map(\.text)
    }

    func testAWordAndAPhraseSpreadOverTheirStoredWords() throws {
        let question = ["Привет", ",", "как", "дела", "?"]
        let numbers = ["один", "два", "три", "четыре"]
        let cases: [(name: String, words: [String], phrase: String, typed: String, stored: [String], shown: String)] = [
            ("a word", question, "как", "где", ["Привет", ",", "где", "дела", "?"], "Привет, где дела?"),
            ("a word stored with its punctuation", ["обсудим", "план."], "план", "планы", ["обсудим", "планы."], "обсудим планы."),
            ("a phrase, word for word", numbers, "два три", "пять шесть", ["один", "пять", "шесть", "четыре"], "один пять шесть четыре"),
            ("a word added inside a phrase", question, "как дела", "как твои дела", ["Привет", ",", "как твои", "дела", "?"], "Привет, как твои дела?"),
            ("a word added in front", ["a", "b"], "a b", "x a b", ["x a", "b"], "x a b"),
            ("more words than before", numbers, "один два три четыре", "один два с половиной три четыре",
             ["один", "два с половиной", "три", "четыре"], "один два с половиной три четыре"),
            ("the last word typed twice", numbers, "один два", "один два два", ["один", "два два", "три", "четыре"], "один два два три четыре"),
            ("marks with a space of their own", ["ну", "пока", "друг,", "да"], "пока друг", "пока :)", ["ну", "пока :),", " ", "да"], "ну пока :), да"),
            ("fewer words than before", numbers, "два три", "раз", ["один", "раз", " ", "четыре"], "один раз четыре"),
            ("a word split by recognition", ["от", "крыть", "файл"], "от крыть", "открыть", ["открыть", " ", "файл"], "открыть файл"),
            ("a phrase across punctuation", question, "Привет, как", "Здравствуй, как", ["Здравствуй", ",", "как", "дела", "?"], "Здравствуй, как дела?"),
            ("marks stored apart on both sides", ["слово", "(", "скобка", ")", "и", "ещё"], "слово (скобка) и", "слово (вставка) и", ["слово", "(", "вставка", ")", "и", "ещё"], "слово (вставка) и ещё"),
            ("punctuation inside a phrase", ["Привет,", "как", "дела?"], "Привет, как дела", "Привет. Как дела", ["Привет.", "Как", "дела?"], "Привет. Как дела?"),
            ("emoji beside the phrase", ["Hi", "👩🏽‍💻", "team", "now"], "team", "Team 🎉", ["Hi", "👩🏽‍💻", "Team 🎉", "now"], "Hi 👩🏽‍💻 Team 🎉 now"),
            ("emoji inside the phrase", ["Hi", "👩🏽‍💻", "team", "now"], "Hi 👩🏽‍💻 team", "Hello 👩🏽‍💻 team", ["Hello", "👩🏽‍💻", "team", "now"], "Hello 👩🏽‍💻 team now"),
        ]
        for item in cases {
            let stored = try self.corrected(item.words, item.phrase, item.typed)
            XCTAssertEqual(stored, item.stored, item.name)
            XCTAssertEqual(self.paragraph(stored).text, item.shown, item.name)
        }
    }

    /// Meetings recorded before words were stored one by one keep whole lines.
    func testStoredLinesAreCorrectedInPlace() throws {
        let lines = ["Целая строка записи одним куском.", "Вторая строка."]
        XCTAssertEqual(try self.corrected(lines, "строка записи", "запись"), ["Целая запись одним куском.", "Вторая строка."])
        XCTAssertEqual(try self.corrected(lines, "куском. Вторая", "куском, а вторая"), ["Целая строка записи одним куском,", "а вторая строка."])
        XCTAssertEqual(try self.corrected(lines, "записи", ""), ["Целая строка одним куском.", "Вторая строка."], "A removed word takes one space with it")
        XCTAssertEqual(try self.corrected(lines, "Целая", ""), ["строка записи одним куском.", "Вторая строка."])
    }

    /// An emptied word stays stored with its time, so playback of the paragraph does not change.
    func testARemovedWordLeavesOneSpaceBetweenItsNeighbors() throws {
        let question = ["Привет", ",", "как", "дела", "?"]
        for (phrase, shown) in [("как", "Привет, дела?"), ("дела", "Привет, как?"), ("как дела", "Привет,?")] {
            let stored = try self.corrected(question, phrase, "")
            XCTAssertEqual(stored.count, question.count)
            XCTAssertEqual(self.paragraph(stored).text, shown, phrase)
        }
        XCTAssertEqual(self.paragraph(try self.corrected(["раз", "два", "три"], "раз", "")).text, "два три")
        XCTAssertEqual(self.paragraph(try self.corrected(["раз", "два", "три"], "три", "")).text, "раз два")
        XCTAssertEqual(self.paragraph(try self.corrected(["раз", "два", "", "три"], "два", "")).text, "раз три", "A word emptied before stays empty")
    }

    func testTheSameWordsTypedAgainChangeNothing() throws {
        let words = ["Привет", ",", "как", "дела", "?"]
        XCTAssertEqual(try self.corrected(words, "как дела", "как дела"), words)
        XCTAssertEqual(try self.corrected(words, "как дела", "как  дела"), words, "Spaces between words are the paragraph's own")
    }

    func testAnEditOfTextThatIsNoLongerShownIsRefused() throws {
        let paragraph = self.paragraph(["один", "два", "три"])
        let edit = try self.edit("два", in: paragraph.text)
        let changed = self.paragraph(["один", "две", "три"]), shorter = self.paragraph(["один", "два"])
        for (paragraph, start) in [(changed, 0), (shorter, 0), (paragraph, 1), (paragraph, -1), (paragraph, 1000)] {
            XCTAssertThrowsError(try Correction.edits(in: paragraph, at: start, for: edit, replacement: "пять")) {
                XCTAssertEqual($0 as? MeetingDomainError, .staleTranscriptEdit, "\(paragraph.text) at \(start)")
            }
        }
    }

    func testTheLastReadableWordCannotBeRemoved() throws {
        let paragraph = self.paragraph(["Да", "."])
        for replacement in ["", "...", "🎉"] {
            XCTAssertThrowsError(try Correction.edits(in: paragraph, at: 0, for: self.edit("Да", in: paragraph.text), replacement: replacement)) {
                XCTAssertEqual($0 as? MeetingDomainError, .emptyTranscriptText, replacement)
            }
            XCTAssertThrowsError(try Correction.text(for: self.edit("Да", in: "Да."), replacement: replacement)) {
                XCTAssertEqual($0 as? MeetingDomainError, .emptyTranscriptText, replacement)
            }
        }
    }

    /// A long turn continues on the next page, whose text begins in the middle of it.
    func testAContinuationPageCorrectsItsOwnWords() throws {
        let words = ["ехал", "грека", "🚤", "через", "реку", "видит", "грека", "в", "реке", "рак"]
        let paragraph = self.paragraph(words)
        let start = (paragraph.text as NSString).range(of: "реку").location
        let page = (paragraph.text as NSString).substring(from: start)
        let edits = try Correction.edits(in: paragraph, at: start, for: self.edit("грека", in: page), replacement: "Грека")
        XCTAssertEqual(edits, [.init(segmentID: paragraph.segments[6].id, text: "Грека", expectedRevision: 6)], "The second of two equal words")
    }

    /// A long paragraph is shown in parts. They still begin at the same words when some of its words were corrected.
    func testPartsOfAParagraphStillBeginAtTheirWords() {
        let line = "Начнём с кью букс сегодня"
        for (name, old, starts, new, parts) in [
            ("longer words before and after", ["один", "два", "три", "четыре"], ["два", "четыре"], ["первый", "два", "третий", "четыре"],
             ["первый ", "два третий ", "четыре"]),
            ("the first word of a part", ["один", "два", "три"], ["два", "три"], ["один", "второй и", "три"], ["один ", "второй и ", "три"]),
            ("an emptied word", ["один", "два", "три"], ["три"], ["один", " ", "три"], ["один ", "три"]),
            ("inside a stored line", [line], ["с ", "сегодня"], ["Начнём с QuickBooks сегодня"], ["Начнём ", "с QuickBooks ", "сегодня"]),
            ("a line corrected on both sides", [line], ["букс"], ["Начать с кью букс завтра"], ["Начать с кью букс завтра", ""]),
            ("an emoji", ["да", "👍🏽", "нет"], ["👍🏽", "нет"], ["да", "👍🏿", "нет"], ["да ", "👍🏿 ", "нет"]),
            ("half of an emoji unchanged", ["кью 🔖 букс"], ["🔖 букс"], ["QuickBooks 🤖 букс"], ["QuickBooks ", "🤖 букс"]),
            ("nothing", ["один", "два"], ["два"], ["один", "два"], ["один ", "два"]),
        ] as [(String, [String], [String], [String], [String])] {
            let before = self.paragraph(old), after = self.paragraph(new)
            let places = starts.map { (before.text as NSString).range(of: $0).location } + [before.text.utf16.count]
            var start = 0
            let shown = Correction.places(places, of: before, in: after).map { end in
                defer { start = end }
                return (after.text as NSString).substring(with: NSRange(location: start, length: end - start))
            }
            XCTAssertEqual(shown, parts, name)
        }
    }

    func testATextStoredAsOneLineFollowsTheSameRules() throws {
        let text = "Первое слово, второе слово 👍🏽 и конец."
        XCTAssertEqual(try Correction.text(for: self.edit("слово 👍🏽 и", in: text), replacement: "дело и"), "Первое слово, второе дело и конец.")
        XCTAssertEqual(try Correction.text(for: self.edit("второе", in: text), replacement: ""), "Первое слово, слово 👍🏽 и конец.")
    }

    /// Where a word stands is read from the paragraph, so its rule for spaces can change without moving a correction.
    func testAWordIsFoundWhereTheParagraphShowsIt() throws {
        let words = ["один", "", "два", "(", "три"], shown = "один два ( три" as NSString
        let correct = { (phrase: String, typed: String) in
            try Correction.texts(of: words, shownAs: shown as String, replacing: shown.range(of: phrase), with: typed)
        }
        XCTAssertEqual(try correct("три", "четыре"), ["один", "", "два", "(", "четыре"])
        XCTAssertEqual(try correct("два", "две"), ["один", "", "две", "(", "три"])
        for other in ["один дважды", "один и ещё два ( три"] {
            XCTAssertThrowsError(try Correction.texts(of: words, shownAs: other, replacing: NSRange(location: 5, length: 3), with: "две")) {
                XCTAssertEqual($0 as? MeetingDomainError, .staleTranscriptEdit, "\(other): this paragraph shows other words")
            }
        }
    }

    /// Any paragraph, any phrase, any replacement: words outside the phrase never change.
    func testWordsOutsideThePhraseNeverChange() throws {
        var generator = SeededGenerator(state: 20_261_222)
        let pool = ["слово", "два", "three", "e\u{301}", "👩🏽‍💻", ",", ".", "«", "»", "(", ")", "-", "кофе,", "Строка из слов.", " пробел", "хвост ", "", "it's", "10", "%"]
        let typed = ["", "новое", "два слова", "три новых слова", "слово, два", "кофе.", "(скобка)", "👍", "3 %", ",", "a  b"]
        for _ in 0..<1500 {
            let source = (0..<Int.random(in: 1...9, using: &generator)).map { _ in pool.randomElement(using: &generator) ?? "" }
            let text = self.paragraph(source).text
            let words = DictionaryInlineTextEdit.wordRanges(in: text)
            guard let first = words.randomElement(using: &generator), let last = words.randomElement(using: &generator) else { continue }
            let range = NSUnionRange(first, last), replacement = typed.randomElement(using: &generator) ?? ""
            let result = try Correction.texts(of: source, shownAs: text, replacing: range, with: replacement)
            XCTAssertEqual(result.count, source.count)
            var location = 0
            for index in source.indices {
                location += Paragraph.separator(after: index > 0 ? source[index - 1] : nil, before: source[index]).utf16.count
                let span = NSRange(location: location, length: source[index].utf16.count)
                location += span.length
                if NSIntersectionRange(span, range).length == 0 {
                    XCTAssertEqual(result[index], source[index], "\(source) [\((text as NSString).substring(with: range))] -> \(replacement)")
                }
            }
        }
    }

    /// The same paragraphs in every run, so a failure can be repeated.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            self.state &+= 0x9E37_79B9_7F4A_7C15
            var mixed = self.state
            mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
            mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
            return mixed ^ (mixed >> 31)
        }
    }
}
