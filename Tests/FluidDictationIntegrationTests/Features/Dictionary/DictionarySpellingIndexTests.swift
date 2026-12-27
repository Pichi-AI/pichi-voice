@testable import FluidVoice_Debug
import XCTest

final class DictionarySpellingIndexTests: XCTestCase {
    func testAllLiteralMatchesKeepTheirOrderAndExactCharacters() {
        let words = ["Е\u{308}жик", "Ёжевика", "компания Ёж", "O’Neil", "O'Neil", "С++", "C++", "C#", "Café", "Cafe"]
        let index = DictionarySpellingIndex(words)
        XCTAssertEqual(index.containing(" \n"), Array(words.indices))
        XCTAssertEqual(index.containing(" ЕЖ "), [0, 1, 2])
        XCTAssertEqual(index.containing("Е\u{308}ж"), [0, 1, 2])
        XCTAssertEqual(index.containing("o'n"), [3, 4])
        XCTAssertEqual(index.containing("’"), [3, 4])
        XCTAssertEqual(index.containing("C++"), [6])
        XCTAssertEqual(index.containing("С++"), [5])
        XCTAssertEqual(index.containing("#"), [7])
        XCTAssertEqual(index.containing("CAFE\u{301}"), [8])
        XCTAssertEqual(index.containing("cafe"), [9])
    }

    func testNearestTierPreservesOriginalIndicesAcrossLengthsAndLimits() {
        let words = ["Calendar", "Caledars", "Calenda", "calendars", "Calender", "Calenbar", "Calendor", "Calenaar"]
        let index = DictionarySpellingIndex(words)
        XCTAssertEqual(index.suggestions(for: "calendxr", limit: 5), [0, 4, 6])
        XCTAssertEqual(index.suggestions(for: "calendxr", limit: 1), [0])
        XCTAssertEqual(index.suggestions(for: "calendar", limit: 5), [0])
        XCTAssertEqual(index.suggestions(for: "calendxr", limit: 0), [])
        XCTAssertEqual(index.suggestions(for: "calendxr", limit: -1), [])
        let tied = DictionarySpellingIndex(["Sapphire", "Sapphie", "Sapphixe", "Sapphixex"])
        XCTAssertEqual(tied.suggestions(for: "Sapphize", limit: 2), [0, 1])
    }

    func testSuggestionsRequireWordsAndNeverInventSymbolsOrNumbers() {
        for (word, query) in [("AI", "IT"), ("API", "APX"), ("Вход", "Вх0д"), ("Код", "Кит"),
                              ("QuasarKit3", "QuasarKit4"), ("Модуль C++", "Модуль C#"),
                              ("ЗКЛМФ", "ЗКЛМН"), ("APIKey", "АPIKey"), ("молоко", "молокạ"), ("молоко", "молокο"), ("MossCenter", "Moss\u{0}Center"),
                              ("alpha@example", "alphi@example"), ("Astra Core", "Astra\nCore"),
                              ("пример", "помощь"), ("словарь", " ")] {
            XCTAssertEqual(DictionarySpellingIndex([word]).suggestions(for: query, limit: 5), [], query)
        }
        let long = String(repeating: "a", count: 81)
        XCTAssertTrue(DictionarySpellingIndex([long]).suggestions(for: long, limit: 5).isEmpty)
        XCTAssertTrue(DictionarySpellingIndex([]).suggestions(for: "Nova", limit: 5).isEmpty)
    }

    func testNearbySpellingSearchCoversCanonicalUnicodeAndTwoEditsForLongTerms() {
        for (word, query) in [("Гелиотрон", " гелиотронн "), ("Светолёт", "светалет"),
                              ("O’Fernvale", "O'Fernvile"), ("Caféline", "Cafe\u{301}lene"),
                              ("Кристаллика", "Кристаллкиа"), ("Elm Valley", "Elm Valey")] {
            XCTAssertEqual(DictionarySpellingIndex([word]).suggestions(for: query, limit: 5), [0], query)
        }
    }

    func testChangingCaseCannotPruneAnEquivalentCompositeLetter() {
        let words = ["ǰules", "J\u{30C}ulxs"]
        for (word, query) in [(words[0], words[1]), (words[1], words[0])] {
            XCTAssertEqual(DictionaryCorrectionEditPolicy.editDistance(word.lowercased(), query.lowercased()), 1)
            XCTAssertEqual(DictionarySpellingIndex([word]).suggestions(for: query, limit: 5), [0])
        }
    }

    func testIndexPruningAgreesWithExhaustiveSearch() throws {
        let stems = ["render", "rendered", "rendering", "renamed", "required", "ending", "bending", "pending"]
        let words = stems.flatMap { stem in ["", "s", "er", "ers"].map { stem + $0 } }
        let index = DictionarySpellingIndex(words)
        for query in ["renderr", "renderind", "bnding", "pendingg", "rendired", "renderers", "red"] {
            let distances = words.map { DictionaryCorrectionEditPolicy.editDistance($0, query) }
            let best = try XCTUnwrap(distances.min())
            let expected = best <= (query.count < 8 ? 1 : 2) ? words.indices.filter { distances[$0] == best } : []
            for limit in [1, 3, 5] {
                XCTAssertEqual(index.suggestions(for: query, limit: limit), Array(expected.prefix(limit)), query)
            }
        }
    }

    func testCancellationDoesNotPublishAPartialList() async {
        let result = await Task {
            let index = DictionarySpellingIndex(["Golden"])
            withUnsafeCurrentTask { $0?.cancel() }
            let cancelled = DictionarySpellingIndex(["Garden"])
            return index.containing("gold") + index.suggestions(for: "goldin", limit: 1) + cancelled.containing("Garden")
        }.value
        XCTAssertTrue(result.isEmpty)
    }
}
