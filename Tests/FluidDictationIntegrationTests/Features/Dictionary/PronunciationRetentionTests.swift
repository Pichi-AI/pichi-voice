@testable import FluidVoice_Debug
import Foundation
import XCTest

final class PronunciationRetentionTests: XCTestCase {
    private typealias Capture = PronunciationEnrollmentCapture

    private func manual() -> Capture {
        Capture(values: [1, 0], sourceFrameCount: 5, modelKey: "synthetic", inspectionID: UUID())
    }

    private func correction(_ spelling: String, recording: UUID = UUID(), position: Int = 0) -> Capture {
        let start = position * 6400
        return Capture(
            values: [1, 0],
            sourceFrameCount: 5,
            modelKey: "synthetic",
            originalAudioID: UUID(),
            observedText: spelling,
            sourceRecordingID: recording,
            sourceFocalRange: start..<(start + 3200),
            inspectionID: UUID()
        )
    }

    func testInspectionBackedCorrectionCannotDisplaceAnyOfThreeManualReferences() {
        let manual = [self.manual(), self.manual(), self.manual()]
        var seed = self.correction("seed")
        seed.originalAudioID = nil // The training wizard carries the selected utterance in an inspection.
        let mixed = manual + [seed]
        XCTAssertEqual(PronunciationDictionaryStore.matchingEnrollments(mixed), manual)
        XCTAssertEqual(PronunciationDictionaryStore.matchingEnrollments([seed] + manual.prefix(2)), Array(manual.prefix(2)) + [seed])
        let later = (0..<7).map { self.correction("variant\($0)") }
        let retained = PronunciationDictionaryStore.retainedEnrollments(mixed + later)
        XCTAssertEqual(retained, manual + later)
        XCTAssertEqual(Array(GigaAMEncoderDictionaryStorage.retainedCaptures(retained).prefix(3)), manual)
    }

    func testRepeatedOccurrencesCannotDisableAnAlreadyEligibleTerm() {
        let recording = UUID()
        let earlier = [self.correction("same"), self.correction("same")]
        let repeats = (0..<10).map { self.correction("same", recording: recording, position: $0) }
        var retained = earlier
        for sample in repeats {
            retained = PronunciationDictionaryStore.retainedEnrollments(retained + [sample], protectingPriorRecordings: true)
            XCTAssertEqual(GigaAMEncoderDictionaryStorage.retainedCaptures(retained), [sample] + earlier.reversed())
        }
        XCTAssertEqual(retained, earlier + repeats.suffix(8))
    }

    func testManualAndLegacyReferencesSurviveRepeatedCorrectionsFromOneRecording() {
        let manual = self.manual()
        var legacy = self.correction("same")
        legacy.sourceRecordingID = nil
        legacy.sourceFocalRange = nil
        let recording = UUID()
        let repeats = (0..<10).map { self.correction("same", recording: recording, position: $0) }
        let retained = PronunciationDictionaryStore.retainedEnrollments([manual, legacy] + repeats)
        XCTAssertEqual(GigaAMEncoderDictionaryStorage.retainedCaptures(retained), [manual, repeats[9], legacy])
    }

    func testDifferentSpellingsFromOneRecordingPreserveContextEvenAfterUndo() {
        for count in 0...3 {
            let manual = (0..<count).map { _ in self.manual() }
            let earlier = [self.correction("same"), self.correction("same")]
            let recording = UUID()
            var retained = manual + earlier
            for position in 0..<7 {
                let sample = self.correction("variant\(position)", recording: recording, position: position)
                retained = PronunciationDictionaryStore.retainedEnrollments(retained + [sample], protectingPriorRecordings: true)
                XCTAssertEqual(GigaAMEncoderDictionaryStorage.retainedCaptures(retained), manual + [sample] + earlier.reversed())
                let context = earlier + [sample]
                XCTAssertEqual(PronunciationDictionaryStore.matchingEnrollments(retained), manual + context.suffix(3 - count))
            }
            let priorVotes = GigaAMEncoderDictionaryStorage.retainedCaptures(retained)
            for spelling in ["same", "VARIANT6!", String(repeating: "a", count: 81)] {
                let added = self.correction(spelling)
                let saved = PronunciationDictionaryStore.retainedEnrollments(retained + [added], protectingPriorRecordings: true)
                XCTAssertEqual(saved.count, 10)
                XCTAssertEqual(saved.last?.originalAudioID, added.originalAudioID)
                let undone = saved.filter { $0.originalAudioID != added.originalAudioID }
                XCTAssertEqual(GigaAMEncoderDictionaryStorage.retainedCaptures(undone), priorVotes)
            }
        }
    }

    func testNewSpellingCannotChangeThePreviousVoteFromTheSameRecordingAfterUndo() {
        for count in 0...3 {
            let manual = (0..<count).map { _ in self.manual() }
            let earlier = [self.correction("one"), self.correction("two")]
            let id = UUID()
            let repeats = (0..<(8 - count)).map { self.correction("word\($0)", recording: id, position: $0) }
            let before = manual + earlier + repeats
            let previous = GigaAMEncoderDictionaryStorage.retainedCaptures(before)
            XCTAssertEqual(previous, manual + repeats.suffix(1) + earlier.reversed())
            for source in [id, UUID()] {
                let added = self.correction("WORD\(repeats.count - 1)!", recording: source, position: repeats.count)
                let saved = PronunciationDictionaryStore.retainedEnrollments(before + [added], protectingPriorRecordings: true)
                XCTAssertEqual(saved.count, 10)
                XCTAssertEqual(saved.last, added)
                let undone = Array(saved.dropLast())
                XCTAssertEqual(GigaAMEncoderDictionaryStorage.retainedCaptures(undone), previous)
                XCTAssertEqual(PronunciationDictionaryStore.matchingEnrollments(undone),
                               PronunciationDictionaryStore.matchingEnrollments(before))
            }
        }
    }

    func testLegacyClipsDoNotCrowdOutThreeKnownRecordings() {
        let manual = [self.manual(), self.manual(), self.manual()]
        let earlier = [self.correction("same"), self.correction("same"), self.correction("same")]
        let legacy = (0..<5).map { index in
            var clip = self.correction("legacy\(index)")
            clip.sourceRecordingID = nil
            clip.sourceFocalRange = nil
            return clip
        }
        let retained = PronunciationDictionaryStore.retainedEnrollments(manual + earlier + legacy)
        XCTAssertEqual(retained, manual + earlier + legacy.suffix(4))
    }

    func testBulkTrainingKeepsTheUniqueSpellingWhenItsRecordingAlsoHasARepeatedSpelling() {
        let manual = (0..<3).map { _ in self.manual() }
        let earlier = (0..<5).map { self.correction("variant\($0)") }
        let id = UUID()
        let unique = self.correction("original", recording: id)
        let repeated = self.correction("shared", recording: id, position: 1)
        let newest = self.correction("SHARED!")
        let retained = PronunciationDictionaryStore.retainedEnrollments(manual + earlier + [unique, repeated, newest])
        XCTAssertEqual(retained, manual + earlier + [unique, newest])
    }

    func testDistinctSpellingsSurviveWhenOtherRecordingsAlreadyCoverTheMinimum() {
        let variants = (0..<9).map { self.correction("variant\($0)") }
        let repeats = (0..<3).map { _ in self.correction("repeat") }
        let retained = PronunciationDictionaryStore.retainedEnrollments(variants + repeats)
        XCTAssertEqual(retained, variants + repeats.suffix(1))
    }
}
