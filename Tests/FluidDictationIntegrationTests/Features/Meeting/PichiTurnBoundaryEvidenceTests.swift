@testable import FluidVoice_Debug
import XCTest

/// The parent moves a single word to the speaker beside it by letter case, punctuation and gaps. Pichi hears who
/// speaks and keeps that evidence with every word, so spelling decides only in rows without any.
final class PichiTurnBoundaryEvidenceTests: XCTestCase {
    private let asker = UUID()
    private let answerer = UUID()

    /// "Are you free? Sounds good." where the rule of the parent would give "you" and "free?" to the asker.
    private func question(track: UUID) -> [MeetingTranscriptSegment] {
        [
            self.row(track, 0.00, 0.30, self.asker, "Are"),
            self.row(track, 0.30, 0.55, self.answerer, "you"),
            self.row(track, 0.55, 0.90, self.asker, "really"),
            self.row(track, 0.91, 1.30, self.answerer, "free?"),
            self.row(track, 2.30, 2.60, self.answerer, "Sounds"),
            self.row(track, 2.62, 2.95, self.answerer, "good."),
        ]
    }

    private func row(_ track: UUID, _ start: Double, _ end: Double, _ speaker: UUID, _ text: String) -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: Int64((start * 1000).rounded()), timescale: 1000),
            end: MeetingMediaTime(value: Int64((end * 1000).rounded()), timescale: 1000),
            sourceTrackID: track, speakerID: speaker, text: text, revision: 0, status: .final,
            overlap: .none, completeness: .complete
        )
    }

    func testRowsWithoutEvidenceFollowTheSentence() {
        let turns = MeetingProcessingPipeline.mergeCanonicalSegments(self.question(track: UUID()))
        XCTAssertEqual(turns.map(\.text), ["Are you really free?", "Sounds good."])
        XCTAssertEqual(turns.map(\.speakerID), [self.asker, self.answerer])
    }

    func testWordsWithNativeEvidenceKeepTheSpeakerWhoWasHeard() {
        var input = self.question(track: UUID())
        for index in input.indices { input[index].nativePrecision = .word }
        XCTAssertEqual(MeetingProcessingPipeline.mergeCanonicalSegments(input), input)
    }

    func testOneRowWithEvidenceKeepsItsWholeTrackAndLeavesOtherTracksAlone() {
        let heard = UUID(), legacy = UUID()
        for mark in [
            { (row: inout MeetingTranscriptSegment) in row.isUserSpeakerAssigned = true },
            { $0.isUserTextEdited = true },
            { $0.originalText = "Is" },
            { $0.nativeUnitID = "unit" },
        ] {
            var marked = self.question(track: heard)
            mark(&marked[0])
            let turns = MeetingProcessingPipeline.mergeCanonicalSegments(marked + self.question(track: legacy))
            XCTAssertEqual(
                turns.filter { $0.sourceTrackID == heard }.map(\.speakerID),
                [self.asker, self.answerer, self.asker, self.answerer],
                "A speaker chosen by a person or by voice is not argued with"
            )
            XCTAssertEqual(turns.filter { $0.sourceTrackID == legacy }.map(\.text), ["Are you really free?", "Sounds good."])
        }
    }
}
