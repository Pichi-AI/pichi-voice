@testable import FluidVoice_Debug
import XCTest

final class DictionaryStampMatcherTests: XCTestCase {
    private typealias Matcher = DictionaryStampMatcher

    private func frames(_ symbols: [Int]) -> DictionaryMatchFrames {
        DictionaryMatchFrames(hiddenSize: 2, values: symbols.flatMap { $0 == 0 ? [1, 0] : [0, 1] })
    }

    func testFiniteValidationRejectsOnlyInvalidReferencesAndNeverAnEntireWord() throws {
        // Include a vector tail and every possible position of the invalid value.
        let good = DictionaryMatchFrames(hiddenSize: 17, values: (1...17).map(Float.init))
        let query = try XCTUnwrap(Matcher.prepare(good))
        let expected = Matcher.hits(references: [good], in: query)
        XCTAssertEqual(expected.map(\.frames), [0..<1])
        for invalid: Float in [.infinity, -.infinity, .nan, -.nan, .signalingNaN, -.signalingNaN] {
            for index in good.values.indices {
                var values = good.values
                values[index] = invalid
                let bad = DictionaryMatchFrames(hiddenSize: good.hiddenSize, values: values)
                XCTAssertNil(Matcher.prepare(bad))
                XCTAssertEqual(Matcher.hits(words: [[bad], [bad, good], [good, bad]], in: query), [[], expected, expected])
            }
        }
        let extremes: [Float] = [0, -0.0, .leastNonzeroMagnitude, -.leastNormalMagnitude, .greatestFiniteMagnitude, -.greatestFiniteMagnitude]
        XCTAssertNotNil(Matcher.prepare(.init(hiddenSize: 2, values: extremes)))
    }

    func testImpossibleLengthPreservesWordAndReferenceOffsetsAndInclusiveDoubleSpeed() throws {
        let query = try XCTUnwrap(Matcher.prepare(self.frames([0, 1])))
        let exactDouble = self.frames([0, 0, 1, 1])
        let tooLong = self.frames([0, 0, 0, 1, 1])
        let expected = [Matcher.Hit(frames: 0..<2, distance: 0)]
        XCTAssertEqual(Matcher.hits(words: [[tooLong], [], [tooLong]], in: query), [[], [], []])
        let mixed = [[tooLong], [tooLong, exactDouble], [], [exactDouble, tooLong], [self.frames([1])]]
        XCTAssertEqual(Matcher.hits(words: mixed, in: query), [[], expected, [], expected, [.init(frames: 1..<2, distance: 0)]])
    }

    func testEveryExactDistanceBoundExcludesEqualityAndAcceptsTheNextLargerCutoff() throws {
        // With norm 16 and a one-frame path the distance is (1 - first / 16) / 2.
        let axis: [Float] = [1] + Array(repeating: 0, count: 256)
        let query = try XCTUnwrap(Matcher.prepare(.init(hiddenSize: 257, values: axis)))
        for first in 0...16 {
            let ones = 256 - first * first
            let values = [Float(first)] + Array(repeating: Float(1), count: ones) + Array(repeating: Float(0), count: 256 - ones)
            let reference = DictionaryMatchFrames(hiddenSize: 257, values: values)
            let distance = Float(16 - first) / 32
            XCTAssertTrue(Matcher.hits(references: [reference], in: query, maximumDistance: distance).isEmpty)
            XCTAssertEqual(Matcher.hits(references: [reference], in: query, maximumDistance: distance.nextUp),
                           [.init(frames: 0..<1, distance: distance)])
        }
    }

    func testNarrowSearchKeepsCloserReferenceAndWideEncoderSearchKeepsUnrelatedHit() throws {
        let query = try XCTUnwrap(Matcher.prepare(.init(hiddenSize: 6, values: [1, 0, 0, 0, 0, 0])))
        // Both norms are exactly eight. The first path costs 3/8 divided by two.
        let boundary = DictionaryMatchFrames(hiddenSize: 6, values: [5, 6, 1, 1, 1, 0])
        let closer = DictionaryMatchFrames(hiddenSize: 6, values: [6, 4, 3, 1, 1, 1])
        let unrelated = DictionaryMatchFrames(hiddenSize: 6, values: [0, 1, 0, 0, 0, 0])
        XCTAssertEqual(Matcher.hits(references: [boundary, closer], in: query),
                       [.init(frames: 0..<1, distance: 0.125)])
        XCTAssertEqual(Matcher.hits(references: [unrelated], in: query, limit: 6, maximumDistance: 1),
                       [.init(frames: 0..<1, distance: 0.5)])
    }

    func testNarrowSearchMatchesExhaustiveWideSearchAcrossSmallBinarySequences() throws {
        // Every binary string of length 1...5. A wide search runs DTW even on
        // dissimilar references and can return every non-overlapping occurrence.
        let sequences = (1...5).flatMap { length in
            (0..<(1 << length)).map { bits in
                self.frames((0..<length).map { (bits >> $0) & 1 })
            }
        }
        let words = sequences.map { [$0] }
        for sequence in sequences {
            let query = try XCTUnwrap(Matcher.prepare(sequence))
            let all = Matcher.hits(words: words, in: query, limit: 16, maximumDistance: 1)
            for cutoff: Float in [0.08, Matcher.greyZoneLimit, 0.1875] {
                let expected = all.map { Array($0.filter { $0.distance < cutoff }.prefix(3)) }
                XCTAssertEqual(Matcher.hits(words: words, in: query, maximumDistance: cutoff), expected)
            }
        }
    }
}
