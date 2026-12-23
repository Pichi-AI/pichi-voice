@testable import FluidVoice_Debug
import XCTest

/// A dictionary is a plain table, so files from a text editor, a spreadsheet and the Mac export open
/// without a question to the person.
final class WordDictionaryFileTests: XCTestCase {
    private typealias File = WordDictionaryFile

    private func words(_ text: String) throws -> [File.Word] { try File(data: Data(text.utf8)).words }

    private func assertFails(_ data: Data, _ failure: File.Failure, line: UInt = #line) {
        XCTAssertThrowsError(try File(data: data), line: line) { XCTAssertEqual($0 as? File.Failure, failure, line: line) }
    }

    func testPlainListIsOneWordPerLine() throws {
        let words = try self.words("# мои слова\n\nметформин\r\n  Нурофен  \nФосфалюгель гель\n")
        XCTAssertEqual(words, [.init(text: "метформин"), .init(text: "Нурофен"), .init(text: "Фосфалюгель гель")])
    }

    func testListWrittenInOneRow() throws {
        XCTAssertEqual(try self.words("метформин, Нурофен, аспирин").map(\.text), ["метформин", "Нурофен", "аспирин"])
    }

    func testHeadingNamesTheColumnsInAnyOrder() throws {
        let expected = [File.Word(text: "метформин", heardAs: ["медформин", "метфармин"]), .init(text: "Нурофен")]
        XCTAssertEqual(try self.words("word,heard_as\nметформин,медформин|метфармин\nНурофен,\n"), expected)
        XCTAssertEqual(try self.words("Слышится как;Цена;Слово\nмедформин|метфармин;10;метформин\n;20;Нурофен\n"), expected)
        XCTAssertEqual(try self.words("word\theard_as\nметформин\tмедформин | метфармин\nНурофен"), expected)
    }

    func testTheHeadingDecidesWhatSeparatesTheColumns() throws {
        let expected = [File.Word(text: "метформин", heardAs: ["мет; формин", "медформин"])]
        XCTAssertEqual(try self.words("# Лекарства; версия 2\nword,heard_as\nметформин,мет; формин|медформин\n"), expected)
        XCTAssertEqual(try self.words("word\theard_as\nметформин\tмет; формин|медформин\n"), expected)
        XCTAssertEqual(try self.words("слово;слышится\nметформин;\"мет; формин|медформин\"\n"), expected)
        self.assertFails(Data("Нурофен\nметформин;медформин\n".utf8), .unreadable)
    }

    /// Some apps export "wrong, right" and others "right, wrong": the wrong guess would spoil every recording.
    func testColumnsWithoutAHeadingAreRefused() throws {
        self.assertFails(Data("медформин,метформин\nНурофен\n".utf8), .unreadable)
        self.assertFails(Data("метформин;500;Тева\nНурофен;200;Рекитт\n".utf8), .unreadable)
        XCTAssertEqual(try self.words("метформин;;\nНурофен;;\n").map(\.text), ["метформин", "Нурофен"])
    }

    func testAWordKeepsAReasonableNumberOfVariants() throws {
        let variants = (0..<200).map { "вариант\($0)" }.joined(separator: "|")
        XCTAssertEqual(try self.words("word,heard_as\nметформин,\(variants)\n").map(\.heardAs.count), [File.maximumVariants])
    }

    func testQuotedCells() throws {
        let words = try self.words("word,heard_as\n\"Johnson, Johnson\",джонсон\n\"Кафе \"\"Мир\"\"\",\n\"две\nстроки\",\n")
        XCTAssertEqual(words, [.init(text: "Johnson, Johnson", heardAs: ["джонсон"]), .init(text: "Кафе \"Мир\""), .init(text: "две строки")])
    }

    func testACopiedListLosesItsDecoration() throws {
        let list = ["- метформин", "* омепразол", "• Нурофен ®", "\u{2013} Де-Нол®", "1. аспирин", "2) ибупрофен", "3.парацетамол", "4)aspirin", "«Эликвис»", "• “Ксарелто”"]
        XCTAssertEqual(
            try self.words(list.joined(separator: "\n")).map(\.text),
            ["метформин", "омепразол", "Нурофен", "Де-Нол", "аспирин", "ибупрофен", "парацетамол", "aspirin", "Эликвис", "Ксарелто"]
        )
        // These belong to the words.
        let words = ["Rock & Roll", "C#", "C++", ".NET", "Node.js", "Apple Inc.", "5-НОК", "1.5 мг", "1С", "ООО «Ромашка»", "«Ромашка» и «Лютик»", "т.д.", "66.ru"]
        XCTAssertEqual(try self.words(words.joined(separator: "\n")).map(\.text), words)
        XCTAssertEqual(File(words: [.init(text: "- Нурофен®", heardAs: ["нурафен"])]).words, [.init(text: "Нурофен", heardAs: ["нурафен"])])
    }

    func testRepeatedWordsMergeTheirVariants() throws {
        XCTAssertEqual(try self.words("word,heard_as\nПичи,печи\nпичи,пичы|печи|Пичи\n"), [.init(text: "Пичи", heardAs: ["печи", "пичы"])])
        // In other letters it says that the word is always a name.
        XCTAssertEqual(try self.words("word,heard_as\nГазпром,газпром|Газпром\n"), [.init(text: "Газпром", heardAs: ["газпром"])])
    }

    func testStressMarksAndInvisibleCharactersAreRemoved() throws {
        XCTAssertEqual(try self.words("метформи\u{301}н\nНуро\u{AD}фен\u{200B}\nи\u{306}од").map(\.text), ["метформин", "Нурофен", "йод"])
    }

    func testRowsThatAreNotWordsAreSkipped() throws {
        let words = try self.words("метформин\n---\n\(String(repeating: "очень длинно ", count: 10))\nНурофен\n")
        XCTAssertEqual(words.map(\.text), ["метформин", "Нурофен"])
    }

    func testEncodings() throws {
        let text = "Ёлка\r\nНурофен\r\n"
        let utf8 = Data([0xef, 0xbb, 0xbf]) + Data(text.utf8)
        let utf16 = try Data([0xff, 0xfe]) + XCTUnwrap(text.data(using: .utf16LittleEndian))
        let windows = try XCTUnwrap(text.data(using: .windowsCP1251))
        for data in [utf8, utf16, windows] { XCTAssertEqual(try File(data: data).words.map(\.text), ["Ёлка", "Нурофен"]) }
    }

    func testMacExportOpens() throws {
        let words = try self.words("""
        {"customWords": ["Pichi", {"text": "GigaAM", "weight": 10}],
         "replacements": [{"from": ["клод", "клауд"], "to": "Claude", "caseSensitive": true}]}
        """)
        XCTAssertEqual(words, [.init(text: "Claude", heardAs: ["клод", "клауд"]), .init(text: "Pichi"), .init(text: "GigaAM")])
    }

    func testRefusesWhatIsNotADictionary() {
        self.assertFails(Data([0x89, 0x50, 0x4e, 0x47, 0, 0, 0, 0x0d]), .unreadable)
        self.assertFails(Data("{\"a\": ".utf8), .unreadable)
        self.assertFails(Data("{}".utf8), .noWords)
        self.assertFails(Data(), .noWords)
        self.assertFails(Data("\n\n# ничего\n".utf8), .noWords)
        self.assertFails(Data(count: File.maximumBytes + 1), .tooLarge)
        self.assertFails(Data((0...File.maximumWords).map { "слово\($0)" }.joined(separator: "\n").utf8), .tooManyWords)
    }

    func testWritesATableItReadsBack() throws {
        let file = File(words: [
            .init(text: "#метформин", heardAs: ["медформин", "мет; формин"]), .init(text: "Johnson, Johnson"), .init(text: "Кафе \"Мир\""), .init(text: "#1"),
            .init(text: "\"Ромашка\" ООО"),
        ])
        let data = file.data()
        XCTAssertEqual(Array(data.prefix(3)), [0xef, 0xbb, 0xbf])
        XCTAssertEqual(try File(data: data), file)
    }
}
