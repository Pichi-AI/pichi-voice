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
            retained = PronunciationDictionaryStore.retainedEnrollments(retained + [sample])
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

    func testDistinctSpellingsSurviveWhenOtherRecordingsAlreadyCoverTheMinimum() {
        let variants = (0..<9).map { self.correction("variant\($0)") }
        let repeats = (0..<3).map { _ in self.correction("repeat") }
        let retained = PronunciationDictionaryStore.retainedEnrollments(variants + repeats)
        XCTAssertEqual(retained, variants + repeats.suffix(1))
    }
}
