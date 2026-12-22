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

    private func positions(_ batch: MeetingPCMTranscriptBatch, in stored: [MeetingTranscriptSegment]) -> (places: [UUID: Int], reads: Int) {
        var reads = 0
        let places = batch.storedPositions(count: stored.count) { index in
            reads += 1
            return stored[index].id
        }
        return (places, reads)
    }

    func testARevisedRecentWordReadsOnlyTheEndOfALongMeeting() {
        let stored = (0..<20_000).map(Self.word)
        let found = self.positions(MeetingPCMTranscriptBatch(segments: [stored[19_998]]), in: stored)
        XCTAssertEqual(found.places, [stored[19_998].id: 19_998])
        XCTAssertEqual(found.reads, 2, "Older words are not read once the batch's word is found")
    }

    func testABatchThatNamesNoWordsReadsNothing() {
        let found = self.positions(MeetingPCMTranscriptBatch(segments: []), in: (0..<100).map(Self.word))
        XCTAssertTrue(found.places.isEmpty)
        XCTAssertEqual(found.reads, 0)
    }

    func testPositionsMatchAFullIndexAndNameOnlyTheBatchsWords() {
        let stored = (0..<500).map(Self.word)
        let full = Dictionary(uniqueKeysWithValues: stored.enumerated().map { ($0.element.id, $0.offset) })
        let new = Self.word(500), unknown = UUID()
        var batch = MeetingPCMTranscriptBatch(segments: [new, stored[499]])
        batch.echoRevisions = [stored[0].id, stored[250].id, unknown].map { .init(segmentID: $0, isLikelyEcho: true) }
        let places = self.positions(batch, in: stored).places
        for id in [new.id, stored[499].id, stored[0].id, stored[250].id, unknown] { XCTAssertEqual(places[id], full[id]) }
        XCTAssertEqual(places.count, 3, "New and unknown words have no place yet, and no other word is indexed")
    }
}
