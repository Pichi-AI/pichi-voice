import Foundation
import XCTest
#if canImport(PichiGigaAM)
@testable import PichiGigaAM
#endif

final class GigaAMEncoderDictionaryTests: XCTestCase {
    func testLearnedStatesNormalizeIndependentlyOfGainAndKeepPaddingPositions() throws {
        var row = [Float](repeating: 0, count: 768); row[0] = 3; row[1] = 4
        let normalized = try GigaAMEncoderFeatures(values: [Float](repeating: 0, count: 768) + row)
        XCTAssertEqual(normalized.frameCount, 2)
        XCTAssertEqual(Array(normalized.values.prefix(768)), [Float](repeating: 0, count: 768))
        XCTAssertEqual(normalized.values[768], 0.6, accuracy: 1e-6)
        XCTAssertEqual(normalized.values[769], 0.8, accuracy: 1e-6)
        XCTAssertEqual(normalized.meanL2?[0] ?? -1, 0.6, accuracy: 1e-6)
        XCTAssertEqual(GigaAMEncoderFeatures.frameDuration, 0.04)
    }

    func testReferenceOnlyCalibrationRemainsUsefulWithoutAnUnseenNegativeDistribution() throws {
        let references = try [22, 24, 26].map { try self.word(frames: $0) }
        let calibration = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references))
        XCTAssertNil(calibration.nearestContrastDistance)
        XCTAssertLessThanOrEqual(calibration.acceptanceDistance, 0.30)
        let query = try word(frames: 25, variation: 0.05)
        XCTAssertTrue(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: query, references: references, calibration: calibration)).accepted)
        let unrelated = try word(label: 1, frames: 25)
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: unrelated, references: references, calibration: calibration)).accepted)
    }

    func testCalibrationUsesReferenceVariationAndTrainingContrastSeparation() throws {
        let references = try [-Float(0.5), 0, 0.5].map { try self.word(variation: $0) }
        let contrast = try word(label: 1)
        let calibration = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references, contrastReferences: [contrast]))
        XCTAssertGreaterThan(calibration.acceptanceDistance, 0.04)
        XCTAssertGreaterThan(calibration.nearestContrastDistance ?? -1, calibration.maximumLeaveOneOutDistance)
        let query = try word(variation: 0.25)
        XCTAssertTrue(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: query, references: references, calibration: calibration)).accepted)
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: contrast, references: references, calibration: calibration)).accepted)
        XCTAssertNil(try GigaAMAcousticMatcher.calibrateEncoder(references: references, contrastReferences: [references[0]]))
    }

    func testUnrelatedEnrollmentsOrInsufficientEvidenceCannotWidenCalibration() throws {
        let first = try word(), other = try word(label: 1)
        XCTAssertNil(try GigaAMAcousticMatcher.calibrateEncoder(references: [first, first]))
        XCTAssertNil(try GigaAMAcousticMatcher.calibrateEncoder(references: [first, first, other]))
        XCTAssertNil(try GigaAMAcousticMatcher.calibrateEncoder(references: Array(repeating: first, count: 11)))
        XCTAssertNil(try GigaAMAcousticMatcher.calibrateEncoder(references: [first, first, first], contrastReferences: Array(repeating: other, count: 129)))
        let short = try word(frames: 3)
        XCTAssertNil(try GigaAMAcousticMatcher.calibrateEncoder(references: [short, short, short]))
    }

    func testNegativeExamplesOnlyVetoAndCalibrationCannotMoveToOtherReferences() throws {
        let first = try word(), other = try word(label: 1), references = [first, first, first]
        let calibration = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references))
        XCTAssertNil(try GigaAMAcousticMatcher.matchEncoder(query: first, references: [other, first, first], calibration: calibration))
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: first, references: references, calibration: calibration, negativeReferences: [first])).accepted)
        XCTAssertTrue(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: first, references: references, calibration: calibration, negativeReferences: [other])).accepted)
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: other, references: references, calibration: calibration, negativeReferences: [first])).accepted)
        XCTAssertNil(try GigaAMAcousticMatcher.matchEncoder(query: first, references: references, calibration: calibration, negativeReferences: Array(repeating: other, count: 33)))
    }

    func testCorroboratedOperatingPointUsesTrainingContrastWithoutChangingOrdinaryMatching() throws {
        let reference = try word(), references = [reference, reference, reference]
        let contrast = try word(variation: 1.5), query = try word(variation: 1)
        let calibration = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references, contrastReferences: [contrast]))
        let ordinary = try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: query, references: references, calibration: calibration))
        XCTAssertFalse(ordinary.accepted)
        XCTAssertGreaterThan(ordinary.distance, calibration.acceptanceDistance)
        XCTAssertLessThan(ordinary.distance, try XCTUnwrap(calibration.nearestContrastDistance))
        let corroborated = try XCTUnwrap(GigaAMAcousticMatcher.matchEncoderCorroborated(query: query, references: references, calibration: calibration))
        XCTAssertTrue(corroborated.accepted)
        XCTAssertEqual(corroborated.distance, ordinary.distance)
        XCTAssertLessThan(corroborated.distance, try XCTUnwrap(calibration.corroboratedAcceptanceDistance))
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: query, references: references, calibration: calibration)).accepted)
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoderCorroborated(query: contrast, references: references, calibration: calibration)).accepted)
        let beyondContrast = try word(variation: 2)
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoderCorroborated(query: beyondContrast, references: references, calibration: calibration)).accepted)
    }

    func testCorroboratedOperatingPointStillHasAnAbsoluteCeiling() throws {
        let reference = try word(), references = [reference, reference, reference]
        let contrast = try word(label: 1), query = try word(variation: 2)
        let calibration = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references, contrastReferences: [contrast]))
        XCTAssertGreaterThan(try XCTUnwrap(calibration.nearestContrastDistance), 0.45)
        let result = try XCTUnwrap(GigaAMAcousticMatcher.matchEncoderCorroborated(query: query, references: references, calibration: calibration))
        XCTAssertGreaterThan(result.distance, 0.45)
        XCTAssertLessThan(result.distance, try XCTUnwrap(calibration.nearestContrastDistance))
        XCTAssertFalse(result.accepted)
    }

    func testCorroboratedOperatingPointRequiresAUsableTrainingContrast() throws {
        let reference = try word(), references = [reference, reference, reference]
        let noContrast = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references))
        XCTAssertNil(noContrast.corroboratedAcceptanceDistance)
        XCTAssertNil(try GigaAMAcousticMatcher.matchEncoderCorroborated(query: reference, references: references, calibration: noContrast))
        let tooLong = try GigaAMEncoderFeatures(values: reference.values + reference.values + reference.values)
        let unusableContrast = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references, contrastReferences: [tooLong]))
        XCTAssertNil(unusableContrast.nearestContrastDistance)
        XCTAssertNil(try GigaAMAcousticMatcher.matchEncoderCorroborated(query: reference, references: references, calibration: unusableContrast))
    }

    func testCorroboratedOperatingPointRetainsReferenceBindingAndChecksEveryNegative() throws {
        let reference = try word(), references = [reference, reference, reference]
        let contrast = try word(variation: 1.5), query = try word(variation: 1), unrelated = try word(label: 1)
        let calibration = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references, contrastReferences: [contrast]))
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoder(query: query, references: references, calibration: calibration)).accepted)
        XCTAssertNil(try GigaAMAcousticMatcher.matchEncoderCorroborated(query: query, references: [unrelated, reference, reference], calibration: calibration))
        XCTAssertTrue(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoderCorroborated(query: query, references: references, calibration: calibration, negativeReferences: [unrelated])).accepted)
        XCTAssertFalse(try XCTUnwrap(GigaAMAcousticMatcher.matchEncoderCorroborated(query: query, references: references, calibration: calibration, negativeReferences: [unrelated, query])).accepted)
        XCTAssertNil(try GigaAMAcousticMatcher.matchEncoderCorroborated(query: query, references: references, calibration: calibration, negativeReferences: Array(repeating: unrelated, count: 33)))
        let tooLong = try GigaAMEncoderFeatures(values: query.values + query.values + query.values)
        XCTAssertNil(try GigaAMAcousticMatcher.matchEncoderCorroborated(query: tooLong, references: references, calibration: calibration))
    }

    func testCancellationStopsCorroboratedMatching() async throws {
        let reference = try word(), contrast = try word(variation: 1.5), references = [reference, reference, reference]
        let calibration = try XCTUnwrap(GigaAMAcousticMatcher.calibrateEncoder(references: references, contrastReferences: [contrast]))
        let comparison = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try GigaAMAcousticMatcher.matchEncoderCorroborated(query: reference, references: references, calibration: calibration)
        }
        do { _ = try await comparison.value; XCTFail("Cancelled corroborated matching returned a result") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testDurationGuardDoesNotRecognizeAWholeRepeatedPhraseAsOneTerm() throws {
        let first = try word()
        let repeated = try GigaAMEncoderFeatures(values: first.values + first.values + first.values)
        XCTAssertNil(try GigaAMAcousticMatcher.distanceEncoder(first, repeated))
    }

    func testMalformedLearnedMatricesRejectBeforeComparison() throws {
        for values: [Float] in [[], [0], Array(repeating: 0, count: 768), Array(repeating: .nan, count: 768), Array(repeating: .infinity, count: 768), Array(repeating: 1, count: 768 * 376)] {
            XCTAssertThrowsError(try GigaAMEncoderFeatures(values: values))
        }
    }

    func testCancellationStopsNormalizationAndDynamicTimeWarping() async throws {
        let first = try word()
        let normalization = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try GigaAMEncoderFeatures(values: first.values)
        }
        do { _ = try await normalization.value; XCTFail("Cancelled normalization returned states") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        let comparison = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try GigaAMAcousticMatcher.distanceEncoder(first, first)
        }
        do { _ = try await comparison.value; XCTFail("Cancelled DTW returned a score") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
    }

    func testEncoderScoresMatchSortedDistancesIncludingTiesAndMissingValues() throws {
        typealias Matcher = GigaAMAcousticMatcher
        let short = try self.word(frames: 5)
        let long = try self.word(frames: 17)
        let far = try self.word(label: 1, frames: 9)
        let near = try self.word(frames: 9, variation: 0.15)
        let repeated = try self.word(frames: 9)
        let samples = try [self.word(frames: 10, variation: 0.25), self.word(frames: 8), repeated,
                           near, near, repeated, near, repeated, repeated, repeated]
        for count in 3...10 {
            let refs = Array(samples.prefix(count))
            let calibration = try XCTUnwrap(Matcher.calibrateEncoder(references: refs, contrastReferences: [far]))
            for query in [short, long, near, repeated, far] {
                let expected = try self.sortedScore(refs, query)
                let match = try Matcher.matchEncoder(query: query, references: refs, calibration: calibration)
                XCTAssertEqual(match?.distance.bitPattern, expected?.bitPattern)
                XCTAssertEqual(match?.accepted, expected.map { $0 <= calibration.acceptanceDistance })
            }
        }
    }

    func testContrastSeparationMatchesExhaustiveMinimumInEitherOrder() throws {
        typealias Matcher = GigaAMAcousticMatcher
        let refs = try [8, 9, 10].map { try self.word(frames: $0, variation: Float($0 - 8) / 10) }
        let missing = try self.word(frames: 17)
        let far = try self.word(label: 1, frames: 9)
        let closer = try self.word(frames: 9, variation: 0.9)
        let errors = try refs.indices.map { index -> Float in
            var others = refs
            let heldOut = others.remove(at: index)
            return try XCTUnwrap(self.sortedScore(others, heldOut))
        }
        let error = try XCTUnwrap(errors.max())
        for contrasts in [[missing], [missing, far, closer, closer], [refs[0], missing, closer, far]] {
            let minimum = try contrasts.compactMap { try self.sortedScore(refs, $0) }.min()
            let separated = minimum.map { $0 - error >= max(0.01, error * 0.1) } ?? true
            for ordered in [contrasts, Array(contrasts.reversed())] {
                let result = try Matcher.calibrateEncoder(references: refs, contrastReferences: ordered)
                XCTAssertEqual(result != nil, separated)
                if separated {
                    let threshold = minimum.map { min(0.45, (error + $0) / 2) } ?? min(0.30, max(0.025, error * 1.2 + 0.01))
                    XCTAssertEqual(result?.acceptanceDistance.bitPattern, threshold.bitPattern)
                    XCTAssertEqual(result?.nearestContrastDistance?.bitPattern, minimum?.bitPattern)
                    XCTAssertEqual(result?.maximumLeaveOneOutDistance.bitPattern, error.bitPattern)
                }
            }
        }
    }

    private func sortedScore(_ refs: [GigaAMEncoderFeatures], _ query: GigaAMEncoderFeatures) throws -> Float? {
        let values = try refs.compactMap { try GigaAMAcousticMatcher.distanceEncoder($0, query) }.sorted()
        guard values.count >= 2 else { return nil }
        return (values[0] + values[1]) / 2
    }

    func testSharedCohortDistancesPreserveEveryOrderedCalibrationAndDecision() throws {
        typealias Matcher = GigaAMAcousticMatcher
        let unrelated = try self.word(label: 1, frames: 8)
        let short = try self.word(frames: 3)
        let query = try self.word(frames: 8, variation: 0.12)
        let references = try (0..<10).map { try self.word(frames: 8 + $0 % 3, variation: Float($0) / 30) }
        var mixed = references
        mixed[1] = short
        mixed[2] = references[3]
        mixed[4] = unrelated
        for refs in [Array(references.prefix(3)), references, mixed] {
            let contrasts = [unrelated, short]
            let batches = try Matcher.calibrateEncoderCohorts(references: refs, contrastReferences: contrasts)
            var expected: [Matcher.EncoderCalibration] = []
            for i in 0..<(refs.count - 2) {
                for j in (i + 1)..<(refs.count - 1) {
                    for k in (j + 1)..<refs.count {
                        let triple = [refs[i], refs[j], refs[k]]
                        if let calibration = try Matcher.calibrateEncoder(references: triple, contrastReferences: contrasts) {
                            expected.append(calibration)
                        }
                    }
                }
            }
            XCTAssertFalse(expected.isEmpty)
            if refs == references { XCTAssertEqual(expected.count, 120) }
            XCTAssertEqual(batches.map(\.calibration), expected)
            for negatives in [[short, unrelated], [unrelated, query]] {
                var comparison = try XCTUnwrap(Matcher.EncoderQuery(query: query, references: refs, negativeReferences: negatives))
                for cohort in batches {
                    let plain = try Matcher.matchEncoder(
                        query: query,
                        references: cohort.references,
                        calibration: cohort.calibration,
                        negativeReferences: negatives
                    )
                    let supported = try Matcher.matchEncoderCorroborated(
                        query: query,
                        references: cohort.references,
                        calibration: cohort.calibration,
                        negativeReferences: negatives
                    )
                    XCTAssertEqual(try comparison.match(cohort), plain)
                    XCTAssertEqual(try comparison.matchCorroborated(cohort), supported)
                }
            }
        }
    }

    func testCohortInputIdentityDurationBoundsAndContradictions() throws {
        typealias Matcher = GigaAMAcousticMatcher
        let refs = try [8, 9, 10, 11].map { try self.word(frames: $0) }
        let tooLong = try self.word(frames: 40)
        let another = try self.word(label: 1)
        let prepared = try Matcher.calibrateEncoderCohorts(references: refs)
        let last = try XCTUnwrap(prepared.last)
        var stale = try XCTUnwrap(Matcher.EncoderQuery(query: refs[1], references: [refs[0], refs[1], refs[2], another]))
        XCTAssertNil(try stale.match(last))
        var truncated = try XCTUnwrap(Matcher.EncoderQuery(query: refs[1], references: Array(refs.prefix(3))))
        XCTAssertNil(try truncated.match(last))
        var mismatch = try XCTUnwrap(Matcher.EncoderQuery(query: tooLong, references: refs))
        for cohort in prepared { XCTAssertNil(try mismatch.match(cohort)) }
        var same = try XCTUnwrap(Matcher.EncoderQuery(query: refs[0], references: refs))
        XCTAssertNil(try same.matchCorroborated(last))
        let contradictory = [GigaAMEncoderFeatures](repeating: refs[0], count: 4)
        XCTAssertTrue(try Matcher.calibrateEncoderCohorts(references: contradictory, contrastReferences: [refs[0]]).isEmpty)
        XCTAssertTrue(try Matcher.calibrateEncoderCohorts(references: Array(refs.prefix(2))).isEmpty)
        XCTAssertTrue(try Matcher.calibrateEncoderCohorts(references: Array(repeating: refs[0], count: 11)).isEmpty)
        XCTAssertTrue(try Matcher.calibrateEncoderCohorts(references: refs, contrastReferences: Array(repeating: another, count: 129)).isEmpty)
        XCTAssertNil(Matcher.EncoderQuery(query: refs[0], references: refs, negativeReferences: Array(repeating: another, count: 33)))
    }

    func testCancellationStillStopsReusedDistances() async throws {
        typealias Matcher = GigaAMAcousticMatcher
        let refs = try [8, 9, 10, 11].map { try self.word(frames: $0) }
        let groups = try Matcher.calibrateEncoderCohorts(references: refs)
        let first = try XCTUnwrap(groups.first)
        var comparison = try XCTUnwrap(Matcher.EncoderQuery(query: refs[0], references: refs))
        XCTAssertNotNil(try comparison.match(first))
        let cancellation = Task { [comparison] in
            var warmed = comparison
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try Matcher.calibrateEncoderCohorts(references: refs)
                XCTFail("Cancelled calibration ran")
            } catch is CancellationError {}
            do {
                _ = try warmed.match(first)
                XCTFail("Cancelled query returned a cached result")
            } catch is CancellationError {}
            do {
                _ = try warmed.matchCorroborated(first)
                XCTFail("Cancelled corroboration returned a result")
            } catch is CancellationError {}
        }
        try await cancellation.value
    }

    private func word(label: Int = 0, frames: Int = 24, variation: Float = 0) throws -> GigaAMEncoderFeatures {
        var values = [Float](repeating: 0, count: frames * 768)
        for frame in 0..<frames {
            let phase = min(2, frame * 3 / frames), base = frame * 768
            values[base + label * 64 + phase] = 1
            values[base + label * 64 + 3 + phase] = 0.4
            values[base + 512 + phase] = variation
        }
        return try GigaAMEncoderFeatures(values: values)
    }
}
