@testable import FluidVoice_Debug
import XCTest

/// Pichi: a correction typed into a dictated text of another program is repeated in the other places of that word.
/// The field belongs to the user, so the application must stop writing by itself and leave alone what was typed by hand.
@MainActor
final class DictionaryCorrectionRepeatsTests: XCTestCase {
    /// A text field of another program with one dictated text in it. It accepts every write at once, as native editors do,
    /// and goes through the steps of `AutomaticDictionaryCorrectionTracker`, which reads and writes a real field through Accessibility.
    @MainActor private struct Field {
        private(set) var text: String
        private(set) var writes = 0
        /// Where the caret stands when the application looks at the field: at the end unless a test puts it somewhere else.
        var caret: Int?
        private var map: DictionaryCorrectionTextMap
        private var repeats = DictionaryCorrectionRepeats()
        private let prefix: String

        init(_ dictated: String, after prefix: String = "") {
            self.prefix = prefix
            self.text = prefix + dictated
            self.map = DictionaryCorrectionTextMap(originalText: dictated)
        }

        private var scope: NSRange { NSRange(location: self.prefix.utf16.count, length: self.map.text.utf16.count) }

        /// Types `new` over the chosen occurrence of `word` and lets the application answer,
        /// unless the next edit begins before the application gets to its answer.
        @discardableResult
        mutating func type(_ new: String, over word: String, occurrence: Int = 0, isDictionaryWord: Bool = false,
                           isFollowedAtOnce: Bool = false) -> AutomaticDictionaryCorrectionCandidate? {
            let before = self.text, scope = self.scope, source = self.map
            let places = DictionaryCorrectionReplacementPlan.exactTermRanges(of: word, in: before, scope: scope)
            guard places.indices.contains(occurrence) else {
                XCTFail("\(word) is not written \(occurrence + 1) times in: \(before)")
                return nil
            }
            let range = places[occurrence]
            self.text = (before as NSString).replacingCharacters(in: range, with: new)
            guard let change = AutomaticDictionaryCorrectionDetector.textChange(before: before, after: self.text) else { return nil }
            XCTAssertTrue(self.map.replace(range: NSRange(location: change.oldRange.location - scope.location, length: change.oldRange.length),
                                           replacement: (self.text as NSString).substring(with: change.newRange), isTyped: true))
            defer { if !isFollowedAtOnce { self.repeatCorrections() } }
            guard let found = AutomaticDictionaryCorrectionDetector.candidate(before: before, after: self.text, insertedRange: scope, allowsInsertionAtEnd: true),
                  let sourceRange = found.sourceUTF16Range.flatMap({ source.originalRange(for: $0) }) else { return nil }
            self.repeats.accept(heard: found.heardText, corrected: found.correctedText, sourceRange: sourceRange, isRepeated: !isDictionaryWord)
            return found
        }

        mutating func accept(_ corrected: String, over heard: String, at sourceRange: NSRange) {
            self.repeats.accept(heard: heard, corrected: corrected, sourceRange: sourceRange, isRepeated: true)
            self.repeatCorrections()
        }

        private mutating func repeatCorrections() {
            while self.writes < 100, let next = self.repeats.next(
                in: self.text, scope: self.scope, selection: NSRange(location: self.caret ?? self.text.utf16.count, length: 0),
                protectedRanges: [], map: self.map) {
                for range in next.plan.ranges.reversed() {
                    XCTAssertTrue(self.map.replace(range: NSRange(location: range.location - self.prefix.utf16.count, length: range.length),
                                                   replacement: next.plan.replacement))
                }
                self.text = next.plan.text
                self.writes += 1
            }
        }
    }

    func testAWordWrittenBesideANameIsNotACorrection() {
        // The name was heard well: nothing is learned and nothing else in the field changes.
        var field = Field("Open the settings of Orbit, then connect Orbit to the assistant.")
        XCTAssertNil(field.type("Orbit Desk", over: "Orbit"))
        XCTAssertEqual(field.text, "Open the settings of Orbit Desk, then connect Orbit to the assistant.")
        XCTAssertNil(field.type("Orbit", over: "Orbit Desk"))
        XCTAssertEqual(field.text, "Open the settings of Orbit, then connect Orbit to the assistant.")
        XCTAssertEqual(field.writes, 0)

        for (heard, corrected) in [("Desk", "Orbit Desk"), ("Orbit Desk", "Desk"), ("Orbit Pro", "Orbit Desk Pro"), ("orbit", "Orbit Desk")] {
            XCTAssertFalse(DictionaryCorrectionEditPolicy.allows(heard: heard, corrected: corrected), "\(heard) -> \(corrected)")
        }
        // Misheard, split and joined words are corrections as before.
        for (heard, corrected) in [("Orbit Desc", "Orbit Desk"), ("Orbitdesk", "Orbit Desk"), ("Or bit", "Orbit"), ("Orbt Desk", "Orbit Desk")] {
            XCTAssertTrue(DictionaryCorrectionEditPolicy.allows(heard: heard, corrected: corrected), "\(heard) -> \(corrected)")
        }
    }

    func testFinishedTextIsNeverExtended() throws {
        var field = Field("Orbit, Orbit Desk and Orbit.", after: "Orbit stays. ")
        field.accept("Orbit Desk", over: "Orbit", at: NSRange(location: 0, length: 5))
        XCTAssertEqual(field.text, "Orbit stays. Orbit Desk, Orbit Desk and Orbit Desk.")
        XCTAssertEqual(field.writes, 1)

        // The history repeats a correction with the same plan.
        let text = "Orbit, Orbit Desk and Orbit."
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: text, range: NSRange(location: 0, length: 5), replacement: "Orbit Desk"))
        XCTAssertEqual(plan.text, "Orbit Desk, Orbit Desk and Orbit Desk.")
        XCTAssertEqual(plan.ranges.count, 2)
    }

    func testAPlacePutBackByHandStays() {
        var field = Field("Орбис, Орбис и Орбис.", after: "Привет! ")
        field.type("Орбита", over: "Орбис")
        XCTAssertEqual(field.text, "Привет! Орбита, Орбита и Орбита.")
        field.type("Орбис", over: "Орбита", occurrence: 1)
        XCTAssertEqual(field.text, "Привет! Орбита, Орбис и Орбита.", "The application does not argue about a word typed by hand")
        XCTAssertEqual(field.writes, 1)
        // A new spelling of the first place still reaches the place that follows it.
        field.type("Орбиталь", over: "Орбита")
        XCTAssertEqual(field.text, "Привет! Орбиталь, Орбис и Орбиталь.")
        XCTAssertEqual(field.writes, 2)
    }

    func testTwoNamesCanChangePlaces() {
        var field = Field("First Alfa, then Betta.")
        field.type("Betta", over: "Alfa")
        field.type("Alfa", over: "Betta", occurrence: 1)
        XCTAssertEqual(field.text, "First Betta, then Alfa.")
        XCTAssertEqual(field.writes, 0)
    }

    func testAQuickSecondEditIsNotOverwritten() {
        // The second edit is ready before the first one was repeated.
        var field = Field("First Alfa, then Betta.")
        field.type("Betta", over: "Alfa", isFollowedAtOnce: true)
        field.type("Alfa", over: "Betta", occurrence: 1)
        XCTAssertEqual(field.text, "First Betta, then Alfa.")

        field = Field("Orbis one, Orbit two, Orbis three.")
        field.type("Orbita", over: "Orbis", isFollowedAtOnce: true)
        field.type("Orbis", over: "Orbit")
        XCTAssertEqual(field.text, "Orbita one, Orbis two, Orbis three.")
        XCTAssertEqual(field.writes, 0)
    }

    func testAWordTypedRightAfterItsCorrectionStays() {
        // The space after "Orbit" finishes the correction of "Desk". The "Desk" typed next is meant, so "Desk" was heard well.
        for (dictated, typed, result) in [
            ("Open Desk now.", "Orbit Desk", "Open Orbit Desk now."),
            ("Ask Desk about it and call Desk again.", "Orbit Desk", "Ask Orbit Desk about it and call Desk again."),
            ("Call on Desk.", "Orbit, not Desk,", "Call on Orbit, not Desk,."),
        ] {
            var field = Field(dictated, after: "Desk stays. ")
            field.type("Orbit", over: "Desk", isFollowedAtOnce: true)
            field.type(typed, over: "Orbit")
            XCTAssertEqual(field.text, "Desk stays. " + result)
            XCTAssertEqual(field.writes, 0)
        }

        // The same word typed anywhere else in the dictated text counts as well, but a word typed beside it does not.
        var field = Field("Alfa, Orbis and Orbis.")
        field.type("Orbis too", over: "Alfa")
        field.type("Orbit", over: "Orbis", occurrence: 1)
        XCTAssertEqual(field.text, "Orbis too, Orbit and Orbis.")
        field = Field("Alfa, Orbis and Orbis.")
        field.type("Betta", over: "Alfa")
        field.type("Orbit", over: "Orbis")
        XCTAssertEqual(field.text, "Betta, Orbit and Orbit.")
    }

    func testTheTextMapFollowsWhatWasTyped() {
        var map = DictionaryCorrectionTextMap(originalText: "Ask Desk, call Desk.")
        func edit(_ old: String, _ new: String, isTyped: Bool) {
            let place = (map.text as NSString).range(of: old)
            XCTAssertTrue(map.replace(range: place, replacement: new, isTyped: isTyped))
        }
        XCTAssertFalse(map.hasTyped("Desk", outside: "Orbit"))
        edit("Desk", "Orbit Desk", isTyped: true)
        XCTAssertTrue(map.hasTyped("Desk", outside: "Orbit"))
        XCTAssertFalse(map.hasTyped("Desk", outside: "Orbit Desk"), "A finished replacement holds the word it replaces")
        XCTAssertFalse(map.hasTyped("call", outside: "tell"))
        // The mark moves with its word when the text in front of it grows or shrinks.
        edit("Ask", "Please ask", isTyped: false)
        XCTAssertTrue(map.hasTyped("Desk", outside: "Orbit"))
        edit("Please ask", "A", isTyped: false)
        XCTAssertEqual(map.text, "A Orbit Desk, call Desk.")
        XCTAssertTrue(map.hasTyped("Desk", outside: "Orbit"))
        XCTAssertFalse(map.hasTyped("A", outside: "The"))
        // What the application writes over it is not typed, and neither is the dictated place that is left.
        edit("Orbit Desk", "Desk", isTyped: false)
        XCTAssertFalse(map.hasTyped("Desk", outside: "Orbit"))

        // A name that only grew is repeated although it was typed anew with its old form inside.
        map = DictionaryCorrectionTextMap(originalText: "Orbit, Orbit.")
        edit("Orbit", "Orbit.js", isTyped: true)
        var repeats = DictionaryCorrectionRepeats()
        repeats.accept(heard: "Orbit", corrected: "Orbit.js", sourceRange: NSRange(location: 0, length: 5), isRepeated: true)
        let whole = NSRange(location: 0, length: map.text.utf16.count), end = NSRange(location: whole.length, length: 0)
        XCTAssertEqual(repeats.next(in: map.text, scope: whole, selection: end, protectedRanges: [], map: map)?.plan.text, "Orbit.js, Orbit.js.")
    }

    func testAnEditTakenBackBeforeItsRepetitionIsNotRepeated() {
        var field = Field("Open Orbis, close Orbis.")
        field.type("Orbit", over: "Orbis", isFollowedAtOnce: true)
        field.type("Orbis", over: "Orbit")
        XCTAssertEqual(field.text, "Open Orbis, close Orbis.")
        XCTAssertEqual(field.writes, 0)
    }

    func testACaretInsideAnotherPlaceOnlyDelaysTheRepetition() {
        var field = Field("Open Orbis, close Orbis, save Orbis in Alfa.")
        field.caret = 20
        field.type("Orbit", over: "Orbis")
        XCTAssertEqual(field.text, "Open Orbit, close Orbis, save Orbis in Alfa.")
        field.caret = nil
        field.type("Alfi", over: "Alfa")
        XCTAssertEqual(field.text, "Open Orbit, close Orbit, save Orbit in Alfi.")
        XCTAssertEqual(field.writes, 1)
    }

    func testAFieldThatAnswersEveryWriteCannotKeepTheApplicationWriting() {
        // A field that changes a word after each write looks like a person who corrects it again and again.
        var field = Field("Open Orbis, close Orbis.")
        for edit in 0..<100 {
            let names = edit.isMultiple(of: 2) ? ("Orbis", "Orbit") : ("Orbit", "Orbis")
            field.type(names.1, over: names.0)
        }
        XCTAssertEqual(field.writes, DictionaryCorrectionRepeats.maximumWrites)
    }

    func testAPlanIsNotWrittenOverAnotherSpellingOfItsLetters() throws {
        let composed = "Caf\u{e9}, Orbis", decomposed = "Cafe\u{301}, Orbis"
        let plan = try XCTUnwrap(DictionaryCorrectionReplacementPlan(sourceText: composed, range: NSRange(location: 6, length: 5), replacement: "Orbit"))
        XCTAssertEqual(composed, decomposed, "Swift finds the texts equal, but the word stands one unit further in the second one")
        XCTAssertTrue(plan.isCurrent(in: composed))
        XCTAssertFalse(plan.isCurrent(in: decomposed))
        XCTAssertFalse(plan.isCurrent(in: nil))

        // A word typed by hand is recognized in either spelling.
        var repeats = DictionaryCorrectionRepeats()
        repeats.accept(heard: "and", corrected: "Cafe\u{301}", sourceRange: NSRange(location: 0, length: 3), isRepeated: true)
        let map = DictionaryCorrectionTextMap(originalText: composed)
        XCTAssertFalse(repeats.canRepeat("Caf\u{e9}", as: "Orbit", correctedAt: NSRange(location: 10, length: 4), in: map))
        XCTAssertTrue(repeats.canRepeat("Orbis", as: "Orbit", correctedAt: NSRange(location: 10, length: 5), in: map))
    }

    func testARepetitionThatWasNotSentWaitsForTheNextEdit() {
        let text = "Open Orbit, close Orbis.", scope = NSRange(location: 0, length: text.utf16.count)
        let end = NSRange(location: text.utf16.count, length: 0), place = NSRange(location: 5, length: 5)
        let map = DictionaryCorrectionTextMap(originalText: text)
        var repeats = DictionaryCorrectionRepeats()
        repeats.accept(heard: "Orbis", corrected: "Orbit", sourceRange: place, isRepeated: true)
        // Even a field that never lets a write through is asked a limited number of times.
        for _ in 0..<DictionaryCorrectionRepeats.maximumWrites {
            XCTAssertEqual(repeats.next(in: text, scope: scope, selection: end, protectedRanges: [], map: map)?.plan.text, "Open Orbit, close Orbit.")
            repeats.keepWaiting()
        }
        XCTAssertNil(repeats.next(in: text, scope: scope, selection: end, protectedRanges: [], map: map))

        // Only the repetition offered last waits again, not a correction accepted after it.
        repeats = DictionaryCorrectionRepeats()
        repeats.accept(heard: "Orbis", corrected: "Orbit", sourceRange: place, isRepeated: true)
        XCTAssertNotNil(repeats.next(in: text, scope: scope, selection: end, protectedRanges: [], map: map))
        repeats.accept(heard: "Orbis", corrected: "Orbita", sourceRange: place, isRepeated: false)
        repeats.keepWaiting()
        XCTAssertNil(repeats.next(in: text, scope: scope, selection: end, protectedRanges: [], map: map))
    }

    func testAWordTakenAwayRejectsASubstitutionAndAWordAddedDoesNot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CorrectionRepeats-\(UUID().uuidString)")
        let suite = root.lastPathComponent, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let databases = PichiHistoryWordCorrectionTests.HistoryDatabases()
        self.addTeardownBlock { @MainActor in
            defer { defaults.removePersistentDomain(forName: suite) }
            try await databases.removeDirectory(root)
        }
        let writer = databases.makeWriter(defaults: defaults, url: root.appendingPathComponent("history.sqlite3"))
        let history = databases.makeStore(writer: writer, audioStore: DictationAudioHistoryStore(rootDirectory: root))
        try await history.waitUntilLoaded()

        // The dictionary wrote too much in the first text. In the others its name was right, and the user wrote on.
        for (written, corrected, isRejected) in [("Orbit Desk", "Orbit", true), ("Orbit", "Orbit Go", false), ("Orbit", "My orbit", false), ("Orbit", "Orbis", true)] {
            let before = "Open \(written), please.", id = UUID()
            let hit = DictionaryHistoryReplacement(id: UUID(), entryID: UUID(), label: written, heard: "orbeat", location: 5, length: written.utf16.count, kind: .textRule)
            history.addEntry(id: id, rawText: before, processedText: before, appName: "Fixture", windowTitle: "Fixture", dictionaryReplacements: [hit])
            let session = try XCTUnwrap(DictationHistoryCorrectionSession(history: history, entryID: id, deliveredText: before, profile: PrivateProfileStorage.current))
            let edited = try XCTUnwrap(AutomaticDictionaryCorrectionDetector.candidate(
                before: before, after: "Open \(corrected), please.", insertedRange: NSRange(location: 0, length: before.utf16.count),
                allowsInsertionAtEnd: true, allowsAddedWords: true))
            let range = try XCTUnwrap(edited.sourceUTF16Range)
            XCTAssertEqual(edited.correctedText, corrected)
            XCTAssertEqual(DictionaryReplacementTrace.rejection(in: [hit], originalRange: range, replacement: corrected) != nil, isRejected, corrected)
            XCTAssertEqual(session.dictionaryRejection(originalDeliveredRange: range, replacement: corrected) != nil, isRejected, corrected)
            // The history row follows the text in either case. Only a misheard word is learned and repeated.
            XCTAssertTrue(session.apply(originalDeliveredRange: range, replacement: corrected, replacesAllOccurrences: false))
            XCTAssertEqual(history.entries.first { $0.id == id }?.processedText, "Open \(corrected), please.")
            XCTAssertEqual(DictionaryCorrectionEditPolicy.allows(heard: edited.heardText, corrected: edited.correctedText), corrected == "Orbis", corrected)
        }
    }

    func testATypingSlipIsRepairedInEveryPlace() {
        var field = Field("Open Orbis, close Orbis.")
        field.type("Orbt", over: "Orbis")
        XCTAssertEqual(field.text, "Open Orbt, close Orbt.")
        field.type("Orbit", over: "Orbt")
        XCTAssertEqual(field.text, "Open Orbit, close Orbit.")
        field.type("Orbis", over: "Orbit")
        XCTAssertEqual(field.text, "Open Orbis, close Orbis.", "Going back in the same place takes the whole correction back")
        XCTAssertEqual(field.writes, 3)
    }

    func testAWordOfTheDictionaryIsPutBackOnlyWhereItWasTyped() {
        var field = Field("Open Orbis, close Orbis.")
        field.type("Orbita", over: "Orbis", isDictionaryWord: true)
        XCTAssertEqual(field.text, "Open Orbita, close Orbis.")
        XCTAssertEqual(field.writes, 0)
    }

    func testEveryCorrectionIsWrittenAtMostOnce() {
        // Results that hold their own word, circles of three and repeated answers: none of them may keep the application writing.
        var field = Field("a1 b1 c1 a1 b1 c1 a1")
        let corrections = [("a1", "a1 a1"), ("a1", "b1"), ("b1", "c1"), ("c1", "a1"), ("a1", "x a1 x"), ("b1", "b1 b1 b1")]
        for (place, correction) in corrections.enumerated() {
            field.accept(correction.1, over: correction.0, at: NSRange(location: place * 3, length: 2))
        }
        XCTAssertLessThanOrEqual(field.writes, corrections.count)

        // A field that shows its old text after a write does not get the same write again.
        let text = "Open Orbit, close Orbis.", end = NSRange(location: text.utf16.count, length: 0)
        var repeats = DictionaryCorrectionRepeats()
        repeats.accept(heard: "Orbis", corrected: "Orbit", sourceRange: NSRange(location: 5, length: 5), isRepeated: true)
        let scope = NSRange(location: 0, length: text.utf16.count), map = DictionaryCorrectionTextMap(originalText: text)
        XCTAssertNotNil(repeats.next(in: text, scope: scope, selection: end, protectedRanges: [], map: map))
        XCTAssertNil(repeats.next(in: text, scope: scope, selection: end, protectedRanges: [], map: map))
    }
}
