import XCTest
#if canImport(PichiGigaAM)
@testable import PichiGigaAM
#endif

final class GigaAMSequenceDistanceTests: XCTestCase {
    private typealias Matcher = GigaAMAcousticMatcher

    func testDenseEncoderDotsPreserveScalarRoundingAcrossColumnsAndPadding() throws {
        let width = GigaAMEncoderFeatures.dimension
        let padding = [Float](repeating: 0, count: width)
        let reference = try GigaAMEncoderFeatures(values: padding + denseFrames(width: width, offset: 0))
        let query = try GigaAMEncoderFeatures(values: denseFrames(width: width, offset: 1) + padding + padding)
        let expected = diagonalDistance(Array(reference.values.dropFirst(width)), query.values, width: width)
        let actual = try XCTUnwrap(Matcher.distanceEncoder(reference, query))
        XCTAssertEqual(actual.bitPattern, expected.bitPattern)
    }

    func testDenseCepstralDotsPreserveScalarRounding() throws {
        let width = GigaAMAcousticFeatures.dimension
        let reference = try GigaAMAcousticFeatures(values: denseFrames(width: width, offset: 0))
        let query = try GigaAMAcousticFeatures(values: denseFrames(width: width, offset: 1))
        let expected = diagonalDistance(reference.values, query.values, width: width)
        let actual = try XCTUnwrap(Matcher.distance(reference, query))
        XCTAssertEqual(actual.bitPattern, expected.bitPattern)
    }

    func testProgressBandIncludesExactBoundaryAndExcludesNextDoubleInBothDirections() throws {
        // Aligning all equal symbols forces the last A in each sequence to match.
        // 5/10 - 2/10 is exactly the bound. 4/10 - 1/10 rounds just above it.
        let three = try symbols(leading: 3), six = try symbols(leading: 6)
        let two = try symbols(leading: 2), five = try symbols(leading: 5)
        let sixWarps = (0..<6).reduce(Float(0)) { cost, _ in cost + 0.025 }
        for (reference, query) in [(three, six), (six, three)] {
            let value = try XCTUnwrap(Matcher.distance(reference, query))
            XCTAssertEqual(value.bitPattern, (sixWarps / 14).bitPattern)
        }
        for (reference, query) in [(two, five), (five, two)] {
            // At least one unit mismatch on a path of at most 21 cells.
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(Matcher.distance(reference, query)), 1 / Float(21))
        }
    }

    func testDurationLimitAndInteriorSilenceUseTheActiveSpan() throws {
        let five = try symbols(leading: 5, count: 5)
        let nine = try symbols(leading: 9, count: 9)
        let ten = try symbols(leading: 10, count: 10)
        let gap = try symbols(leading: 5, count: 5, silentFrame: 2)
        for (reference, query) in [(five, nine), (nine, five)] {
            XCTAssertEqual(try Matcher.distance(reference, query), Float(0.1) / 9)
        }
        XCTAssertNil(try Matcher.distance(five, ten))
        XCTAssertNil(try Matcher.distance(ten, five))
        XCTAssertEqual(try Matcher.distance(five, gap), Float(1) / 5)
    }

    private func symbols(leading: Int, count: Int = 11, silentFrame: Int? = nil) throws -> GigaAMAcousticFeatures {
        let width = GigaAMAcousticFeatures.dimension
        var values = [Float](repeating: 0, count: count * width)
        for frame in 0..<count where frame != silentFrame {
            values[frame * width + (frame < leading ? 0 : 1)] = 1
        }
        return try GigaAMAcousticFeatures(values: values)
    }

    private func denseFrames(width: Int, offset: Int) -> [Float] {
        var values: [Float] = []
        for frame in 0..<13 {
            var row = (0..<width).map { Float(($0 + 3 * frame + offset) % 13 - 6) * 0.0004 }
            row[frame] = 1
            let norm = sqrt(row.reduce(Float(0)) { $0 + $1 * $1 })
            values += row.map { $0 / norm }
        }
        return values
    }

    private func diagonalDistance(_ a: [Float], _ b: [Float], width: Int) -> Float {
        var total: Float = 0
        for start in stride(from: 0, to: a.count, by: width) {
            var dot: Float = 0
            for k in start..<(start + width) { dot += a[k] * b[k] }
            total += 1 - min(1, dot)
        }
        // Every non-diagonal path needs at least two warps (0.05 before normalization).
        XCTAssertGreaterThan(total, 0)
        XCTAssertLessThan(total, 0.05)
        return total / Float(a.count / width)
    }
}
