@testable import FluidVoice_Debug
import XCTest

final class PichiDictionaryHomeSearchTests: XCTestCase {
    private typealias Entry = SettingsStore.CustomDictionaryEntry
    private typealias Request = DictionaryHomeSearch.Request

    func testSearchKeepsTheParentsLocalizedOrderingSectionKeysAndEverySpelling() async throws {
        let first = Entry(triggers: ["one", "two", "три Ёжика"], replacement: "ALPHA", caseSensitive: true)
        let second = Entry(triggers: [], replacement: "alpha")
        let symbol = Entry(triggers: [], replacement: "  #Project")
        let beta = Entry(triggers: ["alpha"], replacement: "Beta")
        let accent = Entry(triggers: [], replacement: "Café")
        let entries = [beta, symbol, first, accent, second]
        let search = DictionaryHomeSearch()

        let all = try await search.results(for: Request(entries: entries, query: " \t\n"))
        XCTAssertEqual(all.groups.first { $0.key == "#" }?.entries, [symbol])
        XCTAssertEqual(all.groups.first { $0.key == "A" }?.entries, [first, second])
        XCTAssertEqual(all.groups.flatMap(\.entries).count, entries.count)
        let shared = try await search.results(for: Request(entries: entries, query: "  LPha\n"))
        XCTAssertEqual(shared.groups.map(\.key), ["A", "B"])
        XCTAssertEqual(shared.groups.flatMap(\.entries), [first, second, beta])
        let hidden = try await search.results(for: Request(entries: entries, query: "ЁЖИК"))
        XCTAssertEqual(hidden.groups.flatMap(\.entries), [first], "Search includes spellings beyond the two visible chips")
        XCTAssertEqual(hidden.groups.map(\.key), ["A"])
        let canonical = try await search.results(for: Request(entries: entries, query: "fe\u{301}"))
        XCTAssertEqual(canonical.groups.flatMap(\.entries), [accent])
        XCTAssertEqual(canonical.groups.map(\.key), ["C"])
    }

    func testOnlyMissesSuggestSavedWordsInIndexOrderUsingOriginalPositions() async throws {
        let entries = ["Zulu", "Calendarium", "Calenderium", "Calendorium", "Calendurium", "Calendirium", "Calendxrium", "Calendvrium", "Alpha"]
            .map { Entry(triggers: [], replacement: $0) }
        let query = "calendzrium"
        let expected = DictionarySpellingIndex(entries.map(\.replacement)).suggestions(for: query, limit: 5)
        XCTAssertEqual(expected.count, 5)
        let search = DictionaryHomeSearch()
        let miss = try await search.results(for: Request(entries: entries, query: " \(query)\t"))
        XCTAssertEqual(miss.groups.count, 1)
        XCTAssertNil(miss.groups.first?.key)
        XCTAssertEqual(miss.groups.first?.entries, expected.map { entries[$0] })

        var edited = entries
        edited[0].triggers = ["heard \(query) once"]
        let direct = try await search.results(for: Request(entries: edited, query: query))
        XCTAssertEqual(direct.groups.map(\.key), ["Z"])
        XCTAssertEqual(direct.groups.flatMap(\.entries), [edited[0]])
        let absent = try await search.results(for: Request(entries: edited, query: "zzzzzzzzzzzzzzz"))
        XCTAssertTrue(absent.groups.isEmpty)
    }

    func testChangingAnEntryWithTheSameIDOrChangingTheQueryHidesOldResults() async throws {
        let word = Entry(triggers: ["old alias"], replacement: "Calendarium")
        let other = Entry(triggers: [], replacement: "Aquila")
        let search = DictionaryHomeSearch()
        let initial = Request(entries: [word, other], query: "calendariom")
        let result = try await search.results(for: initial)
        XCTAssertEqual(result.matching(initial)?.groups.first?.entries, [word])
        XCTAssertNil(result.matching(Request(entries: initial.entries, query: "Aquila")))

        let renamed = Entry(id: word.id, triggers: ["new alias"], replacement: "Nebulosity", caseSensitive: true)
        let update = Request(entries: [renamed, other], query: initial.query)
        XCTAssertNil(result.matching(update))
        let refreshed = try await search.results(for: update)
        XCTAssertTrue(refreshed.groups.isEmpty)
        let newMiss = try await search.results(for: Request(entries: update.entries, query: "Nebulositx"))
        XCTAssertEqual(newMiss.groups.first?.entries, [renamed])
        let empty = try await search.results(for: Request(entries: [], query: "Nebulositx"))
        XCTAssertTrue(empty.groups.isEmpty)
    }

    func testCancelledBuildIsDiscardedAndCompletedIndexSurvivesTriggerChanges() async throws {
        let search = DictionaryHomeSearch()
        let word = Entry(triggers: [], replacement: "Calendarium")
        let request = Request(entries: [word], query: "calendariom")
        let interrupted = Task {
            try await search.results(for: request) { words in
                withUnsafeCurrentTask { $0?.cancel() }
                return DictionarySpellingIndex(words)
            }
        }
        do {
            _ = try await interrupted.value
            XCTFail("A partial build must not produce results")
        } catch is CancellationError {}
        let retry = try await search.results(for: request)
        XCTAssertEqual(retry.groups.first?.entries, [word])

        var edited = word
        edited.triggers = ["new spelling"]
        let next = try await search.results(for: Request(entries: [edited], query: "calendariem")) { words in
            XCTFail("Typing and trigger edits leave the indexed spellings unchanged")
            return DictionarySpellingIndex(words)
        }
        XCTAssertEqual(next.groups.first?.entries, [edited])
    }

    func testCancelledRequestDoesNotBlockTheNextLookup() async throws {
        let search = DictionaryHomeSearch()
        let request = Request(entries: [Entry(triggers: [], replacement: "Aquila")], query: "Aq")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await search.results(for: request)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled search returned rows")
        } catch is CancellationError {}
        let current = try await search.results(for: request)
        XCTAssertEqual(current.groups.flatMap(\.entries), request.entries)
    }
}
