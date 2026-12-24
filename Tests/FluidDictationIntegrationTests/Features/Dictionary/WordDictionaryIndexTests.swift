@testable import FluidVoice_Debug
import XCTest

final class WordDictionaryIndexTests: XCTestCase {
    func testSoundsThatRecognitionConfusesAreClose() throws {
        func cost(_ first: String, _ second: String) throws -> Int {
            try XCTUnwrap(WordDictionaryIndex([second]).nearest(
                XCTUnwrap(WordSounds(first)), in: XCTUnwrap(WordSounds(second)).script, count: 1, within: 200, costs: WordSounds.loose
            ).first?.cost)
        }
        XCTAssertEqual(try cost("амлодипин", "амлодипин"), 0)
        XCTAssertLessThan(try cost("омлодепин", "амлодипин"), 10)
        XCTAssertLessThan(try cost("кларитромицын", "кларитромицин"), try cost("кларитромицун", "кларитромицин"))
        XCTAssertLessThan(try cost("апиксапан", "апиксабан"), try cost("апиксаман", "апиксабан"))
        XCTAssertEqual(try cost("нурофенн", "нурофен"), 2)
        XCTAssertLessThan(try cost("печи", "Pichi"), 10)
    }

    func testAPlainlyDifferentConsonantIsOutOfReachUnlessThePersonChooses() throws {
        let index = WordDictionaryIndex(["апиксабан"]), heard = try XCTUnwrap(WordSounds("апиксаман"))
        XCTAssertEqual(index.nearest(heard, count: 1, within: 40, costs: WordSounds.strict), [])
        XCTAssertEqual(index.nearest(heard, count: 1, within: 40, costs: WordSounds.loose).map(\.text), ["апиксабан"])
    }

    func testReadsBothAlphabetsAndNothingElse() {
        XCTAssertEqual(WordSounds("ШЁ-лк")?.codes, WordSounds("шелк")?.codes)
        XCTAssertEqual(WordSounds("sharox")?.codes, WordSounds("шарокс")?.codes)
        XCTAssertNil(WordSounds("B12"))
        XCTAssertNil(WordSounds("L-тироксин"))
        XCTAssertNil(WordSounds("-"))
        XCTAssertNil(WordSounds("東京"))
        XCTAssertNil(WordSounds("аспірин"))
    }

    func testReadsWhatRecognitionWritesForAnUnknownWord() {
        XCTAssertEqual(WordSounds(heard: "0паза"), WordSounds("нольпаза"))
        XCTAssertEqual(WordSounds(heard: "Asпениti"), WordSounds("аспенити"))
        XCTAssertEqual(WordSounds(heard: "Aspenity")?.script, .latin)
        XCTAssertEqual(WordSounds.spelledOut("би 12, 0 паза и 2026"), "би двенадцать, ноль паза и 2026")
        XCTAssertNil(WordSounds(heard: "2026"))
    }

    func testFindsEveryCaseFormOfAListedWord() {
        let index = WordDictionaryIndex(["Нольпаза", "лозартан", "боярышниковый", "Ренни", "кальций", "Одинцово", "соль", "Ксарелто"])
        for (form, position) in ["нольпазу": 0, "нольпазой": 0, "лозартана": 1, "лозартанами": 1, "боярышникового": 2, "ренни": 3, "кальцием": 4, "одинцове": 5, "солью": 6] {
            XCTAssertEqual(index.position(ofForm: form), position, form)
        }
        for other in ["нольпазик", "лозар", "реннию", "", "лозартанами-н"] { XCTAssertNil(index.position(ofForm: other), other) }
    }

    func testAnyWrittenFormOfASurnameCoversTheOthers() {
        for written in ["Ефремцев", "Ефремцева", "Ефремцеву", "Ефремцевым"] {
            let index = WordDictionaryIndex([written])
            for form in ["ефремцев", "ефремцева", "ефремцевой", "ефремцевым", "ефремцевых"] { XCTAssertEqual(index.position(ofForm: form), 0, "\(written) \(form)") }
        }
        for written in ["Залесский", "Залесская", "Залесскому", "Залесским", "Залесскую"] {
            let index = WordDictionaryIndex([written, "Залесского"])
            for form in ["залесский", "залесского", "залесском", "залесской", "залесских"] { XCTAssertEqual(index.position(ofForm: form), 0, "\(written) \(form)") }
        }
    }

    func testAListedWordWithAnyRussianEndingWasHeardRight() {
        let index = WordDictionaryIndex(["Метотрексат", "Ростов-на-Дону", "Нимесил", "Йод"])
        for form in ["метотрексатовый", "метотрексат-тева", "ростове-на-дону", "нимесилей", "йод"] { XCTAssertTrue(index.isHeardRight(form), form) }
        for other in ["метотрексад", "ростовчанин", "йодовый", ""] { XCTAssertFalse(index.isHeardRight(other), other) }
    }

    func testReturnsTheClosestWordsInOrderWithTheHeardEnding() throws {
        let index = WordDictionaryIndex(["эмпаглифлозин", "дапаглифлозин", "метформин"])
        let matches = try index.nearest(XCTUnwrap(WordSounds("депоглифлазином")), count: 2, within: 40, costs: WordSounds.loose)
        XCTAssertEqual(matches.map(\.text), ["дапаглифлозином", "эмпаглифлозином"])
        XCTAssertEqual(matches.map(\.word), [1, 0])
        XCTAssertLessThan(matches[0].cost, matches[1].cost)
        XCTAssertEqual(try index.nearest(XCTUnwrap(WordSounds("депоглифлазином")), count: 2, within: 5, costs: WordSounds.loose), [])
    }

    /// The shared beginnings are a shortcut, so the answer must be the one a plain comparison of every word gives.
    func testTheTreeAgreesWithComparingEveryWord() throws {
        let syllables = ["ма", "ло", "зи", "тан", "про", "ми", "кор", "де", "фен", "ри"]
        var words: [String] = []
        for first in syllables { for second in syllables { for third in ["тол", "зин", "дипина", "ль"] { words.append(first + second + third) } } }
        let index = WordDictionaryIndex(words)
        for heard in ["молозин", "локормитол", "зитондипино", "профенль", "дереприль", "мамам"] {
            let sounds = try XCTUnwrap(WordSounds(heard))
            let alone = words.compactMap { WordDictionaryIndex([$0]).nearest(sounds, count: 1, within: 25, costs: WordSounds.loose).first?.cost }.sorted()
            XCTAssertEqual(index.nearest(sounds, count: 3, within: 25, costs: WordSounds.loose).map(\.cost), Array(alone.prefix(3)), heard)
        }
    }

    func testAMishearingAndTheWordShareTheirEnding() {
        XCTAssertEqual(WordForms.shared("эфремову", "Ефремову").map { [$0.heard, $0.word] }, ["эфремов", "Ефремов"])
        XCTAssertEqual(WordForms.shared("амлодепин", "амлодипин").map { [$0.heard, $0.word] }, ["амлодепин", "амлодипин"])
        XCTAssertEqual(WordForms.shared("депоглифлазинами", "дапаглифлозинами").map { [$0.heard, $0.word] }, ["депоглифлазин", "дапаглифлозин"])
        XCTAssertEqual(WordForms.shared("ильдаров", "Эльдаров").map { [$0.heard, $0.word] }, ["ильдаров", "Эльдаров"])
        XCTAssertNil(WordForms.shared("нура", "Нурофен"))
        XCTAssertNil(WordForms.shared("рени", "Ренни"))
    }
}
