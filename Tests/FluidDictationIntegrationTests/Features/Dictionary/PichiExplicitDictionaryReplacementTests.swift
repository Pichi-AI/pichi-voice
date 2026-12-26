@testable import FluidVoice_Debug
import Foundation
import XCTest

@MainActor
final class PichiExplicitDictionaryReplacementTests: XCTestCase {
    private typealias Entry = SettingsStore.CustomDictionaryEntry

    private func apply(_ source: String, _ entries: [Entry]) -> String {
        DictionaryReplacementRule.applyToDictation(source, rules: DictionaryReplacementRule.compile(for: entries),
            isRejected: { _, _, _ in false })
    }

    func testLongerSpellingsWinRegardlessOfRegexEscapesAndEntryOrder() {
        let entries: [Entry] = [
            .init(triggers: ["NET"], replacement: "Network"),
            .init(triggers: [".NET"], replacement: "DotNet"),
            .init(triggers: ["ёж"], replacement: "Hedgehog"),
            .init(triggers: ["#ёж"], replacement: "Tag"),
            .init(triggers: ["строка"], replacement: "\n"),
            .init(triggers: ["строка плюс"], replacement: "LinePlus")
        ]
        for order in [entries, Array(entries.reversed())] {
            XCTAssertEqual(self.apply("🙂 .NET, NET! #ЁЖ, ёж. СТРОКА плюс строка конец", order),
                "🙂 DotNet, Network! Tag, Hedgehog. LinePlus\nконец")
        }
    }

    func testMixedScriptNameOnlyMatchesTheSavedSpellingAndWholeWords() {
        let broad = Entry(triggers: ["орбид desk"], replacement: "Orbit Desk")
        let exact = Entry(triggers: ["СЕТ НЕТ"], replacement: "SetNet", caseSensitive: true)
        let source = "ОРБИД desk, орбид DESK! СЕТ НЕТ, сет нет. xорбид desk, орбид desktop, орбид-деск."
        let expected = "Orbit Desk, Orbit Desk! SetNet, сет нет. xорбид desk, орбид desktop, орбид-деск."
        XCTAssertEqual(self.apply(source, [broad, exact]), expected)
        XCTAssertEqual(self.apply(expected, [broad, exact]), expected)
    }

    func testASecondRuleCanConsumeTheWholeOutputButNeverPartOfIt() {
        let entries: [Entry] = [
            .init(triggers: ["обрид деск"], replacement: "Orbit Desk"),
            .init(triggers: ["сократить"], replacement: "x"),
            .init(triggers: ["grow"], replacement: "Longer"),
            .init(triggers: ["Desk"], replacement: "Desktop"),
            .init(triggers: ["C#"], replacement: "C#"),
            .init(triggers: ["C"], replacement: "Other")
        ]
        XCTAssertEqual(self.apply("🙂 сократить обрид деск grow обрид деск Desk C# C", entries),
            "🙂 x Orbit Desk Longer Orbit Desk Desktop C# Other")
        let chain = entries + [Entry(triggers: ["Orbit Desk"], replacement: "OD")]
        XCTAssertEqual(self.apply("обрид деск, обрид деск, Desk", chain), "OD, OD, Desktop")
    }

    func testReadyNamesKeepTheirBoundariesAcrossPassesAndLengthChanges() {
        let rules: [Entry] = [
            .init(triggers: ["обрид деск"], replacement: "Orbit Desk"),
            .init(triggers: [], replacement: "Pure Desk"),
            .init(triggers: ["сишарп"], replacement: "C#"),
            .init(triggers: ["сократить"], replacement: "x"),
            .init(triggers: ["Desk"], replacement: "Desktop"),
            .init(triggers: ["C"], replacement: "Other")
        ]
        let expected = "🙂 x Orbit Desk, Orbit Desk, Pure Desk, Desktop, C#, C#, Other."
        let original = "🙂 сократить обрид деск, Orbit Desk, Pure Desk, Desk, сишарп, C#, C."
        XCTAssertEqual(self.apply(original, rules), expected)
        XCTAssertEqual(self.apply(expected, rules), expected)
        let chained = rules + [Entry(triggers: ["Orbit Desk"], replacement: "OD")]
        XCTAssertEqual(self.apply("Orbit Desk, обрид деск, Desk", chained), "OD, OD, Desktop")
        let exact = Entry(triggers: ["Orbit Desk Pro"], replacement: "Full Product")
        XCTAssertEqual(self.apply("Orbit Desk Pro, Other Desk", rules + [exact]), "Full Product, Other Desktop")
    }

    func testFinalCasePassProtectsACompleteNameFromTheOriginalSnapshot() {
        let settings = SettingsStore.shared
        let original = settings.customDictionaryEntries
        defer { settings.customDictionaryEntries = original }
        let lower = Entry(triggers: ["US"], replacement: "us", caseSensitive: true)
        settings.customDictionaryEntries = [Entry(triggers: ["orbit american"], replacement: "US Orbit"), lower]
        let frozen = ASRService.caseSensitiveDictionaryRules()
        var initial: DictionaryReplacementRule?
        let corrected = ASRService.applyCustomDictionary("orbit american, US Orbit, US", onInitialReplacement: { initial = $0 })
        XCTAssertNil(initial)
        XCTAssertEqual(corrected, "US Orbit, US Orbit, us")
        XCTAssertEqual(ASRService.applyCustomDictionary("US", onInitialReplacement: { initial = $0 }), "us")
        XCTAssertNotNil(initial)
        XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("US Orbit", rules: frozen, initialRule: initial), "US Orbit")
        XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("Us here", rules: frozen, initialRule: initial), "us here")
        settings.customDictionaryEntries = [lower]
        XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("US Orbit, US Orbit, US", rules: frozen), corrected)
        XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("US Orbit, US"), "us Orbit, us")
    }

    func testSavedMeetingKeepsCompleteNamesAndOnlyReplacesStandaloneWords() async throws {
        let entries: [Entry] = [
            .init(triggers: ["обрид деск"], replacement: "Orbit Desk"),
            .init(triggers: ["Desk"], replacement: "Desktop")
        ]
        let input = MeetingTranscriptSegment(
            id: UUID(),
            start: .init(value: 0, timescale: 1),
            end: .init(value: 1, timescale: 1),
            sourceTrackID: UUID(),
            speakerID: UUID(),
            text: "обрид деск, Orbit Desk, Desk",
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete
        )
        let saved = try await MeetingTranscriptNormalizer.normalize([input], languageCode: "de", dictionaryEntries: entries)
        XCTAssertEqual(saved.first?.text, "Orbit Desk, Orbit Desk, Desktop")
        XCTAssertEqual(saved.first?.text, self.apply(input.text, entries))
        let replay = try await MeetingTranscriptNormalizer.normalize(saved, languageCode: "de", dictionaryEntries: entries)
        XCTAssertEqual(replay, saved)
    }

    func testPrivacyHitCannotClaimOnlyTheLastWordOfACanonicalName() {
        let part = Entry(triggers: ["Desk"], replacement: "Desktop")
        let entries: [Entry] = [.init(triggers: ["обрид деск"], replacement: "Orbit Desk"), part]
        let rules = DictionaryReplacementRule.compile(for: entries)
        func hits(_ text: String) -> [MeetingPrivacyRuleHit] {
            let range = (text as NSString).range(of: "Desk")
            let fragment = MeetingPrivacyRuleHitTracker.Fragment(
                segmentID: UUID(),
                raw: text,
                spans: [.init(range: range, replacement: "[ИМЯ]")],
                protectedUTF16: text.utf16.count - range.length + "[ИМЯ]".utf16.count,
                protectedFingerprint: 1
            )
            return MeetingPrivacyRuleHitTracker.hits(in: [fragment], rules: rules, textFollows: false)
        }
        XCTAssertTrue(hits("Orbit Desk").isEmpty)
        XCTAssertEqual(hits("Other Desk").map(\.entryID), [part.id])
    }

    func testUnicodeEquivalentsKeepTheExactSourceOffsetsAndDistinctLetters() {
        let entry = Entry(triggers: ["Ёжик.cafe\u{301}"], replacement: "$1", caseSensitive: true)
        let decomposed = "Е\u{308}жик.café"
        let source = "🙂 \(decomposed), Ёжик.café! ёжик.café, Ежик.café, Ёжик-café, Ёжик.cafe"
        var heard: [String] = []
        let output = DictionaryReplacementRule.applyToDictation(source, rules: DictionaryReplacementRule.compile(for: [entry]),
            onReplacement: { _, range, input, _ in
                XCTAssertEqual(Array((source as NSString).substring(with: range).utf16), Array(input.utf16))
                heard.append(input)
            }, isRejected: { _, _, _ in false })
        XCTAssertEqual(output, "🙂 $1, $1! ёжик.café, Ежик.café, Ёжик-café, Ёжик.cafe")
        XCTAssertEqual(heard.map { Array($0.utf16) }, ["Ёжик.café", decomposed].map { Array($0.utf16) })
        XCTAssertEqual(self.apply("\u{212B}ng", [.init(triggers: ["\u{212B}ng"], replacement: "X", caseSensitive: true)]), "X")
    }

    func testEquivalentIdentityDoesNotSilentlyMoveTheNextMatch() {
        let source = "е\u{308}жик C"
        let entries: [Entry] = [.init(triggers: ["ёжик"], replacement: "ёжик"), .init(triggers: ["C"], replacement: "Result")]
        var events: [NSRange] = []
        let output = DictionaryReplacementRule.applyToDictation(source, rules: DictionaryReplacementRule.compile(for: entries),
            onReplacement: { _, range, _, _ in events.append(range) }, isRejected: { _, _, _ in false })
        XCTAssertEqual(events, [(source as NSString).range(of: "C")])
        XCTAssertEqual(Array(output.utf16), Array("е\u{308}жик Result".utf16))
    }

    #if DEBUG
    func testVetoLookupReadsOnlyAtFirstMatchAndRefreshesNextPass() throws {
        let store = DictionaryTextRejectionStore(defaults: try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil)))
        let id = UUID()
        let first = store.rejectionCheck()
        XCTAssertTrue(store.remember(entryID: id, label: "C++", heard: "C#"))
        XCTAssertTrue(first(id, "C++", "c#"))
        XCTAssertFalse(first(id, "C++", "C"))
        XCTAssertFalse(first(id, "C", "C#"))
        XCTAssertFalse(first(UUID(), "C++", "C#"))
        XCTAssertTrue(store.remember(entryID: id, label: "C++", heard: "C"))
        XCTAssertFalse(first(id, "C++", "C"))
        XCTAssertTrue(store.rejectionCheck()(id, "C++", "C"))
    }

    func testASRRebuildsAfterEditsAndHonorsVetoesInBothPasses() throws {
        let settings = SettingsStore.shared
        let original = settings.customDictionaryEntries
        let key = "DictionaryNegativeComparisonEnabled"
        let prefs = PrivateProfileDefaults.shared
        let previous = prefs.object(forKey: key)
        defer {
            settings.customDictionaryEntries = original
            prefs.set(previous, forKey: key)
        }
        prefs.set(true, forKey: key)
        let store = DictionaryTextRejectionStore(defaults: try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil)))
        let languages = Entry(triggers: ["C", "C#"], replacement: "C++")
        let times = Entry(triggers: ["a.m.", "AM"], replacement: "am", caseSensitive: true)
        settings.customDictionaryEntries = []
        XCTAssertEqual(ASRService.applyCustomDictionary("C#", rejections: store), "C#")
        settings.customDictionaryEntries = [languages, times]
        for _ in 0..<2 {
            var trace = DictionaryReplacementTrace(text: "🙂 C# C")
            let result = ASRService.applyCustomDictionary(trace.text, onReplacement: { id, range, _, label in
                trace.replace(range: range, entryID: id, label: label, kind: .textRule)
            }, rejections: store)
            XCTAssertEqual(result, "🙂 C++ C++")
            XCTAssertEqual(trace.text, result)
            XCTAssertEqual(trace.replacements.map(\.ruleInput), ["C#", "C"])
        }
        XCTAssertTrue(store.remember(entryID: languages.id, label: "C++", heard: "C#"))
        XCTAssertEqual(ASRService.applyCustomDictionary("C#, C", rejections: store), "C#, C++")
        XCTAssertTrue(store.remember(entryID: times.id, label: "am", heard: "a.m."))
        var initial: DictionaryReplacementRule?
        let corrected = ASRService.applyCustomDictionary("a.m. AM", onInitialReplacement: { initial = $0 }, rejections: store)
        XCTAssertNil(initial)
        XCTAssertEqual(corrected, "a.m. am")
        let rules = ASRService.caseSensitiveDictionaryRules()
        XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("a.m. AM", rules: rules, initialRule: initial, rejections: store), corrected)
        XCTAssertEqual(ASRService.applyCustomDictionary("AM", onInitialReplacement: { initial = $0 }, rejections: store), "am")
        XCTAssertEqual(initial?.trigger, "AM")
        XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("Am", rules: rules, initialRule: initial, rejections: store), "am")
        prefs.set(false, forKey: key)
        XCTAssertEqual(ASRService.applyCaseSensitiveDictionary("a.m. AM", rules: rules, rejections: store), "am am")
    }
    #endif

    func testSharedCompilerKeepsPunctuationPriorityInFinalMeetingTurns() async throws {
        let input = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1),
            end: .init(value: 1, timescale: 1), sourceTrackID: UUID(), speakerID: UUID(),
            text: "C#, C", revision: 1, status: .final, overlap: .none, completeness: .complete)
        let result = try await MeetingTranscriptNormalizer.normalize([input], languageCode: "en",
            dictionaryEntries: [.init(triggers: ["C", "C#"], replacement: "C++")])
        XCTAssertEqual(result.first?.text, "C++, C++")
    }
}
