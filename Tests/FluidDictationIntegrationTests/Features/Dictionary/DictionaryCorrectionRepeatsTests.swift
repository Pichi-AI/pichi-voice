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
                                           replacement: (self.text as NSString).substring(with: change.newRange)))
            guard let found = AutomaticDictionaryCorrectionDetector.candidate(before: before, after: self.text, insertedRange: scope, allowsInsertionAtEnd: true),
                  let sourceRange = found.sourceUTF16Range.flatMap({ source.originalRange(for: $0) }) else { return nil }
            self.repeats.accept(heard: found.heardText, corrected: found.correctedText, sourceRange: sourceRange, isRepeated: !isDictionaryWord)
            if !isFollowedAtOnce { self.repeatCorrections() }
            return found
        }

        mutating func accept(_ corrected: String, over heard: String, at sourceRange: NSRange) {
            self.repeats.accept(heard: heard, corrected: corrected, sourceRange: sourceRange, isRepeated: true)
            self.repeatCorrections()
        }

        private mutating func repeatCorrections() {
            while self.writes < 100, let next = self.repeats.next(
                in: self.text,
                scope: self.scope,
                selection: NSRange(location: self.caret ?? self.text.utf16.count, length: 0),
                protectedRanges: [],
                writes: self.writes) {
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
        XCTAssertFalse(repeats.canRepeat("Caf\u{e9}", correctedAt: NSRange(location: 10, length: 4)))
        XCTAssertTrue(repeats.canRepeat("Orbis", correctedAt: NSRange(location: 10, length: 5)))
    }

    func testAWordAddedOrRemovedStillRejectsAWrongSubstitution() throws {
        for (written, corrected) in [("Orbit Desk", "Orbit"), ("Orbit", "Orbit Go")] {
            let before = "Open \(written), please.", scope = NSRange(location: 0, length: before.utf16.count)
            let hit = DictionaryHistoryReplacement(id: UUID(), entryID: UUID(), label: written, heard: "orbeat", location: 5, length: written.utf16.count, kind: .textRule)
            let edited = try XCTUnwrap(AutomaticDictionaryCorrectionDetector.candidate(
                before: before, after: "Open \(corrected), please.", insertedRange: scope, allowsInsertionAtEnd: true, allowsAddedWords: true))
            XCTAssertEqual(edited.correctedText, corrected)
            XCTAssertNotNil(DictionaryReplacementTrace.rejection(
                in: [hit], originalRange: try XCTUnwrap(edited.sourceUTF16Range), replacement: edited.correctedText))
            XCTAssertFalse(DictionaryCorrectionEditPolicy.allows(heard: edited.heardText, corrected: edited.correctedText), "It is neither learned nor repeated")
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
        let scope = NSRange(location: 0, length: text.utf16.count)
        XCTAssertNotNil(repeats.next(in: text, scope: scope, selection: end, protectedRanges: [], writes: 0))
        XCTAssertNil(repeats.next(in: text, scope: scope, selection: end, protectedRanges: [], writes: 1))
    }
}
