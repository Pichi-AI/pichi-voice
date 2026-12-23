@testable import FluidVoice_Debug
import XCTest

final class WordDictionaryRowEditsTests: XCTestCase {
    func testChangesOnlyTheRowThatHoldsTheWord() {
        XCTAssertEqual(self.edit(["Назначили", "амлодепин,", "утром."], ["амлодепин": "амлодипин"]), ["Назначили", "амлодипин,", "утром."])
    }

    func testAPhraseRowKeepsItsOtherWords() {
        XCTAssertEqual(
            self.edit(["Назначили амлодепин и метфармин.", "До свидания."], ["амлодепин": "амлодипин", "метфармин": "метформин"]),
            ["Назначили амлодипин и метформин.", "До свидания."]
        )
    }

    func testAWordSaidInTwoRowsMovesToTheFirstOne() {
        // The second row stays, empty: its time and identity are still needed.
        XCTAssertEqual(self.edit(["Пьёт", "при", "габалин", "утром"], ["при габалин": "прегабалин"]), ["Пьёт", "прегабалин", "", "утром"])
        XCTAssertEqual(self.edit(["Пьёт", "при", "габалин,", "утром"], ["при габалин": "прегабалин"]), ["Пьёт", "прегабалин,", "", "утром"])
        XCTAssertEqual(self.edit(["Пьёт", "при", "габалин"], ["при габалин": "прегабалин"]), ["Пьёт", "прегабалин", ""])
    }

    func testTwoCorrectionsCanShareARow() {
        XCTAssertEqual(
            self.edit(["при", "габалин и нура", "фен вечером"], ["при габалин": "прегабалин", "нура фен": "нурофен"]),
            ["прегабалин и нурофен вечером", "", ""]
        )
    }

    /// The reader joins a full stop to the word before it, and a name that begins with a dot must not look like one.
    func testANameThatBeginsWithADotKeepsItsSpace() {
        XCTAssertEqual(self.edit(["Пишем", "на", "дот", "нет", "сегодня"], ["дот нет": ".NET"]), ["Пишем", "на", " .NET", "", "сегодня"])
        XCTAssertEqual(self.edit(["Пишем", "на", " .NET", "", "сегодня"], [".NET": "дот нет"]), ["Пишем", "на", "дот нет", "", "сегодня"])
        XCTAssertEqual(self.edit(["дотнет", "и"], ["дотнет": ".NET"]), [".NET", "и"])
        XCTAssertEqual(self.edit(["на", " дотнет", " и"], ["дотнет": ".NET"]), ["на", " .NET", " и"])
        XCTAssertEqual(self.edit(["на", " пичи", " и"], ["пичи": "Pichi"]), ["на", " Pichi", " и"], "Every other row keeps its spaces")
        XCTAssertEqual(self.edit(["на «", "дотнет", "»"], ["дотнет": ".NET"]), ["на «", ".NET", "»"])
        XCTAssertEqual(self.edit(["Весит", "полкило", "сахар"], ["полкило": ".5 кг"]), ["Весит", " .5 кг", "сахар"])
    }

    /// It may even have a row of its own, which the word then takes.
    func testASignThatStandsBesideThePlaceIsNotRepeated() throws {
        for (rows, heard, right, result) in [
            (["на", " .net", "и"], "net", ".NET", ["на", " .NET", "и"]), (["Открой", "yahoo", "!", "Потом"], "yahoo", "Yahoo!", ["Открой", "Yahoo!", "", "Потом"]),
            (["ООО «", "ромашка", "» ждёт"], "ромашка", "ООО «Ромашка»", ["ООО «Ромашка» ждёт", "", ""]),
        ] {
            let text = Self.read(rows), place = try XCTUnwrap(text.range(of: heard))
            XCTAssertEqual(WordRowEdits.rows(rows, readAs: text, applying: [.init(range: place, text: right, in: text[...])]), result)
        }
    }

    func testRowsThatAreAlreadyEmptyStayInPlace() {
        XCTAssertEqual(self.edit(["25 ", "", "амлодепин"], ["амлодепин": "амлодипин"]), ["25 ", "", "амлодипин"])
    }

    func testRefusesRowsThatMakeAnotherText() {
        XCTAssertNil(WordRowEdits.rows(["один", "два"], readAs: "один три", applying: []))
        XCTAssertNil(WordRowEdits.rows(["один"], readAs: "один два", applying: []))
    }

    /// Applies the replacements to the text the reader shows and checks that the new rows read as intended.
    private func edit(_ rows: [String], _ replacements: [String: String], line: UInt = #line) -> [String]? {
        let text = Self.read(rows)
        let corrections = replacements.compactMap { heard, right in text.range(of: heard).map { WordDictionaryCorrector.Correction(range: $0, text: right) } }
            .sorted { $0.range.lowerBound < $1.range.lowerBound }
        XCTAssertEqual(corrections.count, replacements.count, line: line)
        let result = WordRowEdits.rows(rows, readAs: text, applying: corrections)
        let expected = replacements.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
        XCTAssertEqual(result.map { Self.read($0, before: rows) }, expected, line: line)
        return result
    }

    /// The joining rule of the transcript screen, where a row emptied by a correction leaves no trace.
    private static func read(_ rows: [String], before: [String]? = nil) -> String {
        var text = "", previous: String?
        for (index, row) in rows.enumerated() {
            let isEmptied = row.isEmpty && before.map { !$0[index].isEmpty } ?? false
            if !isEmptied { text += MeetingTranscriptExporter.DisplayParagraph.separator(after: previous, before: row) + row }
            previous = isEmptied ? text : row
        }
        return text
    }
}
