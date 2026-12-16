@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a spelling repair next to a saved multi-word name keeps the whole name together, binds only the
/// edited occurrence, stays inside the inserted dictation and never expands from inside another word.
final class PichiDictionaryCorrectionCompoundTermTests: XCTestCase {
    private func detected(_ before: String, _ after: String, terms: [String], insertion: NSRange? = nil) -> AutomaticDictionaryCorrectionCandidate? {
        AutomaticDictionaryCorrectionDetector.candidate(
            before: before, after: after,
            insertedRange: insertion ?? NSRange(location: 0, length: (before as NSString).length),
            allowsInsertionAtEnd: true, knownCanonicalTerms: terms
        )
    }

    func testRepairKeepsTheCompleteSavedNameWithItsExactRange() {
        let cases = [
            ("I use Petch Voice.", "I use Pichi Voice.", "Pichi Voice", "Petch Voice"),
            ("I use petch Voice.", "I use pichi Voice.", "Pichi Voice", "petch Voice"),
            ("I use \"Petch Voice\".", "I use \"Pichi Voice\".", "Pichi Voice", "Petch Voice"),
            ("I use (Petch Voice).", "I use (Pichi Voice).", "Pichi Voice", "Petch Voice"),
            ("Petch Voice is here.", "Pichi Voice is here.", "Pichi Voice", "Petch Voice"),
            ("😀 I use Ёжик Голос.", "😀 I use Ёжик Голоса.", "Ёжик Голоса", "Ёжик Голос"),
        ]
        for (before, after, canonical, heard) in cases {
            let result = self.detected(before, after, terms: [canonical])
            XCTAssertEqual(result?.heardText, heard, before)
            XCTAssertEqual(result?.correctedText.caseInsensitiveCompare(canonical), .orderedSame, before)
            XCTAssertEqual(result?.sourceUTF16Range, (before as NSString).range(of: heard), "Exact range for \(heard)")
        }
    }

    func testOnlyTheEditedOccurrenceIsBound() {
        let before = "Pichi Voice then Petch Voice."
        let result = self.detected(before, "Pichi Voice then Pichi Voice.", terms: ["Pichi Voice", "pichi voice", "Pichi Voice"])
        XCTAssertEqual(result?.heardText, "Petch Voice", "Repeated saved names do not make the repair ambiguous")
        XCTAssertEqual(result?.sourceUTF16Range, (before as NSString).range(of: "Petch Voice"))

        let prior = "😀 prior. ", inserted = "I use Petch Voice."
        let anchored = self.detected(prior + inserted + " tail", prior + "I use Pichi Voice." + " tail", terms: ["Pichi Voice"],
                                     insertion: NSRange(location: (prior as NSString).length, length: (inserted as NSString).length))
        XCTAssertEqual(anchored?.sourceUTF16Range, (inserted as NSString).range(of: "Petch Voice"),
                       "The range is relative to the dictation, past the UTF-16 prefix")
    }

    func testNamesDoNotExpandFromInsideAnotherWordOrAcrossNameCharacters() {
        XCTAssertEqual(self.detected("XPetch Voice", "XPichi Voice", terms: ["Pichi Voice"])?.correctedText, "XPichi")
        XCTAssertEqual(self.detected("Petch Voice-Pro", "Pichi Voice-Pro", terms: ["Pichi Voice"])?.correctedText, "Pichi")
        XCTAssertEqual(self.detected("Petch Voice's", "Pichi Voice's", terms: ["Pichi Voice"])?.correctedText, "Pichi")
        XCTAssertEqual(self.detected("Petch Voice", "Pichi Voice", terms: ["Pichi  Voice"])?.correctedText, "Pichi",
                       "Spaces are not matched loosely")
        XCTAssertEqual(self.detected("Jose Voice", "José Voice", terms: ["Jose Voice"])?.correctedText, "José",
                       "A diacritic never attaches a different saved name")
        XCTAssertEqual(self.detected("Petch Voice", "Pichi Voice", terms: [])?.correctedText, "Pichi",
                       "Without saved names the minimal correction stands")
    }

    func testCompetingNamesAndRepairsOutsideTheDictationAreRejected() {
        XCTAssertNil(self.detected("Petch Voice", "Pichi Voice", terms: ["Pichi Voice", "Pichi"]))
        XCTAssertNil(self.detected("Petch Voice Pro", "Pichi Voice Pro", terms: ["Pichi Voice", "Pichi Voice Pro"]))
        XCTAssertEqual(self.detected("Petch Voice", "Pichi Voice", terms: ["Pichi Voice"], insertion: NSRange(location: 0, length: 5))?.correctedText,
                       "Pichi", "Context outside the inserted audio is never included")
        XCTAssertNil(self.detected("Petch Voice", "Pichi Voice", terms: ["Pichi Voice"], insertion: NSRange(location: 6, length: 5)))
        XCTAssertNil(self.detected("cat voice", "cats voice", terms: ["cats voice"]), "A known name cannot bypass the inflection guard")
        XCTAssertNil(self.detected("foo voice", "bar baz voice", terms: ["bar baz voice"]), "A known name cannot bypass the rewrite guard")
    }
}
