@testable import PichiRussianMorphology
import XCTest

final class RussianLexiconTests: XCTestCase {
    private let lexicon = RussianLexicon()

    func testListsWordsInAnyForm() throws {
        for word in ["договор", "договорами", "ДОГОВОРУ", "лечащего", "назначили", "Иван", "ёлка", "елка", "самолет", "кто-то"] {
            XCTAssertTrue(try self.lexicon.contains(word), word)
        }
    }

    func testDoesNotInventWords() throws {
        for word in [
            "депоглифлазин",
            "квантобублозавр",
            "метопролола1",
            "C0rp_42",
            "公司",
            "два слова",
            "слово🙂",
            "",
            "-",
            String(repeating: "я", count: 65),
        ] {
            XCTAssertFalse(try self.lexicon.contains(word), word)
        }
    }

    func testTellsNamesFromOrdinaryWords() throws {
        for word in ["яблоко", "Яблоко", "печи", "кузнецов", "СБЕРБАНК"] { XCTAssertEqual(try self.lexicon.kind(of: word), .word, word) }
        for word in ["ефремову", "Ефремов", "москвой", "Анна", "экг"] { XCTAssertEqual(try self.lexicon.kind(of: word), .name, word) }
        for word in ["квантобублозавр", "Pichi", ""] { XCTAssertNil(try self.lexicon.kind(of: word), word) }
    }

    func testKnowsWhetherAWordGoesOn() throws {
        for beginning in ["фрагмен", "ФРАГМЕН", "перетас", "договор", "москв", "ефремо", "я"] {
            XCTAssertTrue(try self.lexicon.hasLongerWord(beginningWith: beginning), beginning)
        }
        for beginning in [
            "бисапро", "квантобу", "фрагментами", "Pichi", "фраг*", "фраг?", "два слова", "", String(repeating: "я", count: 40),
            String(repeating: "я", count: 65),
        ] {
            XCTAssertFalse(try self.lexicon.hasLongerWord(beginningWith: beginning), beginning)
        }
    }

    func testDecomposedSpellingIsTheSameWord() throws {
        XCTAssertTrue(try self.lexicon.contains("Е\u{308}ЛКА"))
        XCTAssertTrue(try self.lexicon.contains("и\u{306}од"))
    }

    /// The lookup and the paradigm builder are two entrances to one dictionary.
    func testAgreesWithTheParadigmBuilder() throws {
        let morphology = SensitiveDictionaryMorphologySnapshot()
        for word in [
            "взятка",
            "взятками",
            "ребёнок",
            "детей",
            "подкупами",
            "человек",
            "откате",
            "врач",
            "таблеток",
            "форсига",
            "нурофен",
            "пичи",
            "кипиай",
            "дедлайн",
            "стейкхолдер",
            "бронхолитик",
        ] {
            XCTAssertEqual(try self.lexicon.contains(word), try morphology.forms(for: word) != nil, word)
        }
    }

    func testConcurrentLookups() async throws {
        let lexicon = lexicon
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<48 {
                group.addTask { try lexicon.contains(index.isMultiple(of: 2) ? "взятка" : "квантобублозавр") == index.isMultiple(of: 2) }
            }
            for try await isRight in group { XCTAssertTrue(isRight) }
        }
    }
}
