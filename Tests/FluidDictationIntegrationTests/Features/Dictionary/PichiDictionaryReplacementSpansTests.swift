@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a word corrected from the sound is replaced in the finished text by its place, not by a search. Emoji, quotes,
/// dashes and Russian neighbours stay as they were, and a place that cannot be found changes nothing.
final class PichiDictionaryReplacementSpansTests: XCTestCase {
    func testAStandaloneDashDoesNotShiftTheReplacedWord() {
        let dash = "\u{2014}"
        let input = "🙂 Before \(dash) alfax, after."
        let words = ["Before", dash, "alfax,", "after."]
        XCTAssertEqual(
            DictionaryTranscriptReplacement.apply(to: input, wordTexts: words, replacements: [.init(wordRange: 2...2, label: "Alpha")]),
            "🙂 Before \(dash) Alpha, after."
        )
        XCTAssertEqual(
            DictionaryTranscriptReplacement.apply(
                to: "word \(dash) word.",
                wordTexts: ["word", dash, "word."],
                replacements: [.init(wordRange: 2...2, label: "Alpha")]
            ),
            "word \(dash) Alpha."
        )
        XCTAssertEqual(DictionaryTranscriptReplacement.apply(to: input, wordTexts: words, replacements: []), input)
        XCTAssertEqual(
            DictionaryTranscriptReplacement.apply(
                to: "Before alfax.",
                wordTexts: ["Before", dash, "alfax."],
                replacements: [.init(wordRange: 2...2, label: "Alpha")]
            ),
            "Before alfax.",
            "A word that the text does not have changes nothing"
        )
    }

    func testRepeatedRussianWordsAreReplacedByTheirPlace() {
        let transcript = "🙂 \"ник дом\", потом ник дом! Ёжик рядом."
        let words = ["ник", "дом", "потом", "ник", "дом", "Ёжик", "рядом"]
        XCTAssertEqual(
            DictionaryTranscriptReplacement.apply(
                to: transcript,
                wordTexts: words,
                replacements: [.init(wordRange: 0...1, label: "SyntheticName"), .init(wordRange: 3...4, label: "SyntheticName")]
            ),
            "🙂 \"SyntheticName\", потом SyntheticName! Ёжик рядом."
        )
        XCTAssertEqual(
            DictionaryTranscriptReplacement.apply(to: transcript, wordTexts: words, replacements: [.init(wordRange: 5...5, label: "Ёлка")]),
            "🙂 \"ник дом\", потом ник дом! Ёлка рядом."
        )
        XCTAssertEqual(
            DictionaryTranscriptReplacement.apply(to: transcript, wordTexts: words, replacements: [.init(wordRange: 99...100, label: "invalid")]),
            transcript,
            "Word numbers outside the text change nothing"
        )
        XCTAssertEqual(
            DictionaryTranscriptReplacement.apply(to: transcript, wordTexts: ["absent"], replacements: [.init(wordRange: 0...0, label: "invalid")]),
            transcript,
            "Source words that cannot be found change nothing"
        )
    }

    func testReportedReplacementsDescribeTheOriginalText() throws {
        let regex = try NSRegularExpression(pattern: "\\bbut\\b", options: .caseInsensitive)
        let input = "🙂 But wait, but don't change butter."
        var events: [(NSRange, String, String)] = []
        let output = DictionaryReplacementProtection.replacingMatches(
            in: input,
            regex: regex,
            template: "buddamthss",
            canonical: nil,
            onReplacement: { events.append(($0, $1, $2)) }
        )
        XCTAssertEqual(output, "🙂 buddamthss wait, buddamthss don't change butter.")
        XCTAssertEqual(Set(events.map(\.1)), ["But", "but"])
        XCTAssertEqual(events.count, 2)
        for event in events {
            XCTAssertEqual((input as NSString).substring(with: event.0), event.1)
            XCTAssertEqual(event.2, "buddamthss")
        }
        XCTAssertEqual(
            DictionaryReplacementProtection.replacingMatches(in: input, regex: regex, template: "buddamthss", canonical: nil),
            output,
            "Reporting must not change the text"
        )

        events.removeAll()
        let canonical = try NSRegularExpression(pattern: "\\bbut better\\b", options: .caseInsensitive)
        XCTAssertEqual(
            DictionaryReplacementProtection.replacingMatches(
                in: "but better but",
                regex: regex,
                template: "but better",
                canonical: canonical,
                onReplacement: { events.append(($0, $1, $2)) }
            ),
            "but better but better"
        )
        XCTAssertEqual(events.map(\.0.location), [11], "A word that is already right is not replaced again")

        events.removeAll()
        for text in ["but", "butter", "", "no match"] {
            XCTAssertEqual(
                DictionaryReplacementProtection.replacingMatches(
                    in: text,
                    regex: regex,
                    template: "but",
                    canonical: nil,
                    onReplacement: { events.append(($0, $1, $2)) }
                ),
                text
            )
        }
        XCTAssertTrue(events.isEmpty, "Unchanged text must not report a replacement")
    }

    func testQuotedLogTextStaysOnOneShortLine() {
        let quoted = DictionaryReplacementDiagnostics.quoted("a\n\t\"b")
        XCTAssertFalse(quoted.contains("\n") || quoted.contains("\t"))
        XCTAssertTrue(quoted.contains("\\n") && quoted.contains("\\\""))
        XCTAssertEqual(DictionaryReplacementDiagnostics.quoted(String(repeating: "x", count: 10_000)).count, 163)
    }
}
