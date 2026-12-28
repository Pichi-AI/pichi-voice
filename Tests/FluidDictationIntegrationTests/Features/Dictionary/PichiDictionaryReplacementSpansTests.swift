@testable import FluidVoice_Debug
import Foundation
import os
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

    func testQuotedLogTextNeverIncludesDictionaryValues() {
        for value in ["", "Zarbina", "Ёжик\n\t\"$1", "🙂 Е\u{308}лка", String(repeating: "x", count: 10_000)] {
            XCTAssertEqual(DictionaryReplacementDiagnostics.quoted(value), "\"<redacted>\"")
        }
    }
}

#if DEBUG
extension PichiDictionaryCorrectionFlowTests {
    func testConfirmedSpellingLogsOnlyReasonAndReplacementMetadata() async throws {
        await DictionaryAudioLearningService.prepareSpellingLookup()
        let trigger = "Zarbina", heard = trigger.uppercased(), label = "Pichhii"
        let pipeline = UUID().uuidString
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        DebugLogger.setTestLogObserver { message, level, source, pipelineID in
            guard pipelineID == pipeline else { return }
            lines.withLock { $0.append("[\(level.rawValue)] [\(source)] \(message)") }
        }
        defer { DebugLogger.setTestLogObserver(nil) }

        func confirm() throws -> DictionaryAudioLearningService.SavedCorrection {
            var candidate = AutomaticDictionaryCorrectionCandidate(heardText: trigger, correctedText: label)
            candidate.observationID = "\(UUID()):0:\(trigger.utf16.count)"
            return try XCTUnwrap(self.learning.saveCorrectionWithoutAudio(
                candidate: candidate, evidenceID: candidate.id, learnSpelling: true, isValid: { true }
            ))
        }

        var expectedRanges = Set<String>()
        let entryID = try DebugLogger.$pipelineID.withValue(pipeline) {
            let first = try confirm()
            XCTAssertNil(first.addedTrigger)
            let saved = try confirm()
            XCTAssertEqual(saved.addedTrigger, trigger)
            let input = "🙂 " + Array(repeating: heard, count: 17).joined(separator: " ")
            let output = ASRService.applyCustomDictionary(input, onReplacement: { id, range, original, corrected in
                expectedRanges.insert("utf16Location=\(range.location) utf16Length=\(range.length)")
                XCTAssertEqual(id, saved.entry.id)
                XCTAssertEqual((input as NSString).substring(with: range), heard)
                XCTAssertEqual(original, heard)
                XCTAssertEqual(corrected, label)
            })
            XCTAssertEqual(output, input.replacingOccurrences(of: heard, with: label))
            XCTAssertEqual(expectedRanges.count, 17, "The log limit must not truncate the replacement trace")
            return saved.entry.id
        }

        let events = lines.withLock { $0 }
        for word in [trigger, heard, label] {
            XCTAssertFalse(events.contains { $0.range(of: word, options: .caseInsensitive) != nil })
        }
        XCTAssertTrue(events.contains("[INFO] [DictionaryLearning] DICTIONARY_CORRECTION trigger_skipped reason=protected_spelling"))
        let details = events.filter { $0.hasPrefix("[DEBUG] [CustomDictionary] DICTIONARY_REPLACEMENT stage=exact_rule entryID=\(entryID) ") }
        XCTAssertEqual(details.count, 16)
        XCTAssertEqual(expectedRanges.filter { range in details.contains { $0.hasSuffix(range) } }.count, 16)
        XCTAssertTrue(events.contains("[INFO] [CustomDictionary] DICTIONARY_REPLACEMENT_SUMMARY total=17 omitted=1"))
    }
}
#endif
