@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Every batch of a live transcript is applied on the main thread. Finding its words must not
/// build an index of the whole meeting, and it must find the same places such an index gives.
@MainActor
final class MeetingBatchPositionsTests: XCTestCase {
    private static func word(_ number: Int) -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(
            id: UUID(), start: .init(value: Int64(number), timescale: 2), end: .init(value: Int64(number + 1), timescale: 2),
            sourceTrackID: UUID(), speakerID: nil, text: "word", revision: 0, status: .final, overlap: .none, completeness: .complete)
    }

    func testPositionsMatchAFullIndexAndNameOnlyTheBatchsWords() {
        let stored = (0..<500).map(Self.word)
        let full = Dictionary(uniqueKeysWithValues: stored.enumerated().map { ($0.element.id, $0.offset) })
        let new = Self.word(500), unknown = UUID()
        var batch = MeetingPCMTranscriptBatch(segments: [new, stored[499]])
        batch.echoRevisions = [stored[0].id, stored[250].id, unknown].map { .init(segmentID: $0, isLikelyEcho: true) }
        let places = batch.storedPositions(in: stored)
        for id in [new.id, stored[499].id, stored[0].id, stored[250].id, unknown] { XCTAssertEqual(places[id], full[id]) }
        XCTAssertEqual(places.count, 3, "New and unknown words have no place yet, and no other word is indexed")
    }

    func testAnEmptyBatchAndAnEmptyMeetingHaveNoPositions() {
        XCTAssertTrue(MeetingPCMTranscriptBatch(segments: []).storedPositions(in: (0..<10).map(Self.word)).isEmpty)
        XCTAssertTrue(MeetingPCMTranscriptBatch(segments: [Self.word(0)]).storedPositions(in: []).isEmpty)
    }
}
