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
        private var map: DictionaryCorrectionTextMap
        private var repeats = DictionaryCorrectionRepeats()
        private let prefix: String

        init(_ dictated: String, after prefix: String = "") {
            self.prefix = prefix
            self.text = prefix + dictated
            self.map = DictionaryCorrectionTextMap(originalText: dictated)
        }

        private var scope: NSRange { NSRange(location: self.prefix.utf16.count, length: self.map.text.utf16.count) }

        /// Types `new` over the chosen occurrence of `word` and lets the application answer.
        @discardableResult
        mutating func type(_ new: String, over word: String, occurrence: Int = 0, isDictionaryWord: Bool = false) -> AutomaticDictionaryCorrectionCandidate? {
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
            self.repeatCorrections()
            return found
        }

        mutating func accept(_ corrected: String, over heard: String, at sourceRange: NSRange) {
            self.repeats.accept(heard: heard, corrected: corrected, sourceRange: sourceRange, isRepeated: true)
            self.repeatCorrections()
        }

        private mutating func repeatCorrections() {
            let end = NSRange(location: self.text.utf16.count, length: 0)
            while self.writes < 100, let next = self.repeats.next(in: self.text, scope: self.scope, selection: end, protectedRanges: []) {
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
    }
}
