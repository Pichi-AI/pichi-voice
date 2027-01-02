@testable import FluidVoice_Debug
import XCTest

final class FeatureFrameRetentionTests: XCTestCase {
    func testEveryNonFiniteValueDropsOnlyTheOptionalFeatures() throws {
        let samples = [Float](repeating: 0.1, count: 16_000)
        let words = [ASRWordTiming(text: "one", start: 0, end: 0.4)]
        let finite: [Float] = [.greatestFiniteMagnitude, -.greatestFiniteMagnitude, .leastNonzeroMagnitude, -0, 1]
        func recording(_ values: [Float], retain: Bool = true) throws -> DictionaryLearningRecording {
            var alignment = DictionaryLearningAlignment(modelKey: "test", words: words)
            alignment.featureFrames = [0.0, 0.4].map { offset in
                .init(extractorVersion: "test", frames: .init(offset: offset, frameDuration: 0.04, hiddenSize: 1, values: offset == 0 ? finite : values))
            }
            return try XCTUnwrap(DictionaryLearningRecording(alignment: alignment, samples: samples, retainAudio: retain))
        }
        XCTAssertEqual(try recording(finite).alignment.featureFrames.map { $0.frames.values }, [finite, finite])
        for index in finite.indices {
            for invalid in [Float.nan, -.nan, .signalingNaN, .infinity, -.infinity] {
                var values = finite
                values[index] = invalid
                let result = try recording(values)
                XCTAssertTrue(result.alignment.featureFrames.isEmpty)
                XCTAssertEqual(result.samples, samples)
            }
        }
        let privateResult = try recording(finite, retain: false)
        XCTAssertTrue(privateResult.samples.isEmpty)
        XCTAssertTrue(privateResult.alignment.featureFrames.isEmpty)
    }
}
