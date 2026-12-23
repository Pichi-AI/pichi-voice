@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: what a correction typed over a text means for the text and for the dictionary. The history, meetings
/// and file transcripts ask the same type, so a word teaches the dictionary the same wherever it is corrected.
@MainActor
final class DictionaryInlineCorrectionTests: XCTestCase {
    private func edit(_ phrase: String, in text: String) throws -> DictionaryInlineTextEdit {
        try XCTUnwrap(DictionaryInlineTextEdit(sourceText: text, range: (text as NSString).range(of: phrase)), "\(phrase) in \(text)")
    }

    private func correct(_ phrase: String, _ replacement: String, in text: String, terms: [String] = []) throws -> DictionaryInlineCorrection? {
        DictionaryInlineCorrection(edit: try self.edit(phrase, in: text), replacement: replacement, canonicalTerms: terms)
    }

    func testAWordOrAPhraseTeachesWhatWasTypedOverIt() throws {
        let cases = [
            ("Petch", "Pichi", "I use Petch today.", "I use Pichi today."),
            ("queue books", "QuickBooks", "Start with queue books today.", "Start with QuickBooks today."),
            ("Пичи", "Пиши Войс", "Открой Пичи сейчас.", "Открой Пиши Войс сейчас."),
            ("Ёжик", "Ёжики", "😀 Ёжик пришёл.", "😀 Ёжики пришёл."),
        ]
        for (heard, corrected, text, expected) in cases {
            let correction = try XCTUnwrap(self.correct(heard, corrected, in: text), heard)
            XCTAssertEqual(correction.plan.text, expected)
            XCTAssertEqual(correction.candidate?.heardText, heard)
            XCTAssertEqual(correction.candidate?.correctedText, corrected)
            XCTAssertEqual(correction.candidate?.sourceUTF16Range, (text as NSString).range(of: heard), "The exact place for \(heard)")
        }
        let saved = try XCTUnwrap(self.correct("Petch", "Pichi", in: "I use Petch Voice.", terms: ["Pichi Voice"]))
        XCTAssertEqual(saved.candidate?.correctedText, "Pichi Voice", "A repair beside a saved name teaches the whole name")
        let repeated = try XCTUnwrap(self.correct("Petch", "Pichi", in: "I use Petch Petch.", terms: ["Pichi Petch"]))
        XCTAssertEqual(repeated.plan.text, "I use Pichi Pichi.")
        XCTAssertEqual(repeated.candidate?.correctedText, "Pichi", "The saved name is not in the corrected text")
    }

    func testAChangeWithoutATermTeachesNothing() throws {
        let text = "I use Petch today."
        for replacement in ["", "Petch", "😀", "Pichi, or not", "one two three four five"] {
            let correction = try XCTUnwrap(self.correct("Petch", replacement, in: text), replacement)
            XCTAssertNil(correction.candidate, replacement)
        }
        XCTAssertNil(try self.correct("Petch", "one\ntwo", in: text), "A field holds one line")
        let long = String(repeating: "a", count: 321)
        XCTAssertNil(try self.correct("Petch", long, in: text))
        XCTAssertNil(try self.edit("Petch", in: text).replacing(with: long), "The field of the history asks before it stores")
    }

    /// Words the dictionary wrote as one name are pointed at and corrected as one, even when a part of them is a name as well.
    func testANameOfTheDictionaryIsOneWordForTheReader() {
        let text = "start with queue books today" as NSString
        let names = ["books", "queue books"].map { text.range(of: $0) }
        XCTAssertEqual(DictionaryInlineTextEdit.editingRanges(in: text as String, fragments: names).map(text.substring), ["start", "with", "queue books", "today"])
    }

    func testTheHistoryRepeatsACorrectionOutsideProtectedWords() throws {
        let text = "Petch and Petch and Petch."
        let correction = try XCTUnwrap(DictionaryInlineCorrection(
            edit: self.edit("Petch", in: text), replacement: "Pichi", canonicalTerms: [], protectedRanges: [NSRange(location: 20, length: 5)]))
        XCTAssertEqual(correction.plan.text, "Pichi and Pichi and Petch.")
        XCTAssertEqual(correction.candidate?.heardText, "Petch")
    }

    /// The history stores it the same way, so the pronunciation of the words finds the text that it belongs to.
    func testAWordOfTheDictionaryIsCorrectedInItsPlaceAlone() throws {
        let text = "Desk and Desk and Desk.", first = NSRange(location: 0, length: 4)
        let named = try XCTUnwrap(DictionaryInlineCorrection(
            edit: self.edit("Desk", in: text), replacement: "Orbit Desk", canonicalTerms: [], protectedRanges: [first]))
        XCTAssertEqual(named.edit.range, first)
        XCTAssertEqual(named.plan.text, "Orbit Desk and Desk and Desk.")
        XCTAssertEqual(named.candidate?.correctedText, "Orbit Desk")
    }

    /// The dictionary compares texts of at most 100,000 characters. A meeting or a file can be longer.
    func testAWordInHoursOfSpeechTeachesTheSameAsInOneSentence() throws {
        let filler = String(repeating: "раз два три ", count: 10_000)
        let text = filler + "queue books" + filler
        let edit = try self.edit("queue books", in: text)
        XCTAssertNil(DictionaryInlineCorrection(edit: edit, replacement: "QuickBooks", canonicalTerms: []))
        let correction = try XCTUnwrap(DictionaryInlineCorrection(edit: edit.excerpt(), replacement: "QuickBooks", canonicalTerms: []))
        XCTAssertEqual(correction.candidate?.heardText, "queue books")
        XCTAssertEqual(correction.candidate?.correctedText, "QuickBooks")
    }

    func testAnExcerptKeepsTheWordsAndWholeCharacters() throws {
        let family = "👩‍👩‍👧‍👦", accent = "e\u{301}"
        for filler in ["ab ", family + " ", accent + " ", "🇷🇸 "] {
            let text = String(repeating: filler, count: 40) + "word" + String(repeating: " " + filler, count: 40)
            for radius in 0...30 {
                let excerpt = try self.edit("word", in: text).excerpt(radius: radius)
                XCTAssertEqual(excerpt.heardText, "word")
                XCTAssertTrue(text.contains(excerpt.sourceText), "\(filler) is not cut at \(radius)")
                XCTAssertLessThanOrEqual(excerpt.sourceText.utf16.count, 4 + 2 * (radius + family.utf16.count))
            }
        }
        let short = try self.edit("word", in: "One word.")
        XCTAssertEqual(short.excerpt(), short)
    }
}
