import CTranscribe
import Foundation
import XCTest
@testable import TranscribeCpp

private let supportedVersion: NativeCTCScoresAPI.CVersion = { 1 }
private let otherVersion: NativeCTCScoresAPI.CVersion = { 2 }
private let emptyScores: NativeCTCScoresAPI.CGetter = { _, _, _, _, _ in 0 }
private let noPiece: NativeCTCScoresAPI.CPiece = { _, _ in nil }

final class CTCScoresTests: XCTestCase {
    private let session = OpaquePointer(bitPattern: 1)!

    /// A getter like the native one, over `values` of `classes` columns.
    private func api(_ values: [Float], classes: UInt32 = 3, status: transcribe_status = TRANSCRIBE_OK)
        -> NativeCTCScoresAPI {
        NativeCTCScoresAPI(get: { _, frameCount, classCount, destination, capacity in
            frameCount?.pointee = 0
            classCount?.pointee = 0
            guard status == TRANSCRIBE_OK else { return Int32(bitPattern: status.rawValue) }
            frameCount?.pointee = UInt32(values.count) / classes
            classCount?.pointee = classes
            if let destination {
                guard capacity >= values.count else { return Int32(bitPattern: TRANSCRIBE_ERR_INPUT_TOO_LONG.rawValue) }
                for (index, value) in values.enumerated() { destination[index] = value }
            }
            return 0
        }, piece: { _, _ in nil })
    }

    func testLookupNeedsEveryFunctionAndTheSupportedVersion() {
        let symbols = [
            "transcribe_ctc_scores_api_version": unsafeBitCast(supportedVersion, to: UnsafeMutableRawPointer.self),
            "transcribe_get_ctc_log_probs": unsafeBitCast(emptyScores, to: UnsafeMutableRawPointer.self),
            "transcribe_model_token_piece": unsafeBitCast(noPiece, to: UnsafeMutableRawPointer.self),
        ]
        XCTAssertNotNil(NativeCTCScoresAPI.resolve { symbols[$0] })
        for missing in symbols.keys {
            XCTAssertNil(NativeCTCScoresAPI.resolve { $0 == missing ? nil : symbols[$0] }, missing)
        }
        var newer = symbols
        newer["transcribe_ctc_scores_api_version"] = unsafeBitCast(otherVersion, to: UnsafeMutableRawPointer.self)
        XCTAssertNil(NativeCTCScoresAPI.resolve { newer[$0] })
    }

    /// The Apple silicon slice is Pichi's build; the Intel one is official.
    func testTheShippedEngineHandsOutScoresOnAppleSilicon() {
        #if arch(arm64)
        XCTAssertNotNil(NativeCTCScoresAPI.resolved)
        #else
        XCTAssertNil(NativeCTCScoresAPI.resolved)
        #endif
    }

    func testCopiesTheScoresWithinTheByteLimit() throws {
        let values: [Float] = [0, 1, 2, 3, 4, 5]
        let scores = try XCTUnwrap(self.api(values).copy(session: self.session, maximumBytes: 24))
        XCTAssertEqual(scores, CTCScores(logProbabilities: values, frameCount: 2, classCount: 3))
        XCTAssertThrowsError(try self.api(values).copy(session: self.session, maximumBytes: 23)) { error in
            guard case TranscribeError.inputTooLong = error else { return XCTFail("\(error)") }
        }
    }

    func testReportsAModelWithoutScoresAsNilAndOtherFailuresAsErrors() throws {
        XCTAssertNil(try self.api([], status: TRANSCRIBE_ERR_NOT_IMPLEMENTED)
            .copy(session: self.session, maximumBytes: 1_024))
        XCTAssertThrowsError(try self.api([], status: TRANSCRIBE_ERR_INVALID_ARG)
            .copy(session: self.session, maximumBytes: 1_024))
        XCTAssertThrowsError(try self.api([]).copy(session: self.session, maximumBytes: 1_024))
    }

    func testRejectsScoresThatChangeWhileCopied() {
        var calls: UInt32 = 0
        let api = NativeCTCScoresAPI(get: { _, frames, classes, _, _ in
            calls += 1
            frames?.pointee = calls
            classes?.pointee = 3
            return 0
        }, piece: { _, _ in nil })
        XCTAssertThrowsError(try api.copy(session: self.session, maximumBytes: 1_024))
    }

    func testReadsPiecesUpToTheFirstMissingOne() {
        func api(_ count: Int32) -> NativeCTCScoresAPI {
            NativeCTCScoresAPI(get: { _, _, _, _, _ in 0 },
                               piece: { _, id in (0..<count).contains(id) ? "p\(id)" : nil })
        }
        XCTAssertEqual(api(3).pieces(model: self.session), ["p0", "p1", "p2"])
        XCTAssertNil(api(0).pieces(model: self.session))
        XCTAssertNil(api(3).pieces(model: self.session, maximumCount: 2))
        XCTAssertEqual(api(2).pieces(model: self.session, maximumCount: 2), ["p0", "p1"])
    }
}
