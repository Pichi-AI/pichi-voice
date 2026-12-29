#if arch(arm64)
@preconcurrency import CoreML
import CryptoKit
import Foundation
@testable import PichiVoiceMobile
import XCTest

@MainActor
final class MobileSpeakerShortLayoutTests: XCTestCase {
    func testOnlyTheMeasuredCPUAndOSUseTheOptionalLayout() {
        let system = OperatingSystemVersion(majorVersion: 17, minorVersion: 7, patchVersion: 11)
        XCTAssertTrue(MobileSpeakerPreparation.supports(device: "iPad7,1", system: system))
        XCTAssertFalse(MobileSpeakerPreparation.supports(device: "iPad7,2", system: system))
        XCTAssertFalse(MobileSpeakerPreparation.supports(device: "iPad7,1", system: .init(majorVersion: 18, minorVersion: 0, patchVersion: 0)))
        #if targetEnvironment(simulator)
        XCTAssertNil(MobileSpeakerPreparation.makeIfSupported())
        #endif
    }

    func testIndicesKeepEveryFrameAndPadOnlyTheMaskedSuffix() throws {
        for count in 1...218 {
            let actual = min(count, 132)
            let fifo = min(40, count - actual)
            let cache = count - actual - fifo
            for remainder in [0, 1, 7] {
                let rows = try XCTUnwrap(MobileSpeakerShortPrediction.indices(
                    config: .fast128, cache: cache, fifo: fifo, mel: actual * 8 - remainder
                ))
                XCTAssertEqual(rows.count, 228)
                XCTAssertEqual(Array(rows.prefix(cache)), Array(0..<Int32(cache)))
                XCTAssertEqual(Array(rows.dropFirst(cache).prefix(fifo)), Array(264..<(264 + Int32(fifo))))
                XCTAssertEqual(Array(rows.dropFirst(cache + fifo).prefix(actual)), Array(304..<(304 + Int32(actual))))
                XCTAssertTrue(rows.dropFirst(count).allSatisfy { $0 == 436 })
            }
        }
    }

    func testUnsupportedShapeAndTheFirstLongerWindowFallBack() {
        for (cache, fifo, mel) in [(0, 0, 0), (0, 0, -1), (0, 0, 1057), (-1, 0, 1), (0, -1, 1),
                                  (265, 0, 1), (0, 41, 1), (47, 40, 1056), (264, 40, 1056)] {
            XCTAssertNil(MobileSpeakerShortPrediction.indices(config: .fast128, cache: cache, fifo: fifo, mel: mel))
        }
        var changed = Nemotron3Config.fast128
        changed.chunkRightContext = 3
        XCTAssertNil(MobileSpeakerShortPrediction.indices(config: changed, cache: 0, fifo: 0, mel: 800))
        XCTAssertNil(MobileSpeakerShortPrediction.indices(config: .fast32, cache: 0, fifo: 0, mel: 10))
    }

    func testRecipeIsOnlyTheExpectedLayoutAndTruncationIsRejected() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "nemotron-fast128-228", withExtension: "recipe"))
        let compressed = try Data(contentsOf: url)
        let layout = try MobileSpeakerShortLayout.layout(compressed)
        XCTAssertEqual(layout.count, 341_871)
        XCTAssertEqual(SHA256.hash(data: layout).map { String(format: "%02x", $0) }.joined(),
                       "5db6b5c019d74f63445f24472dc39cd9decbdc6d89dbd2dfe62cecb5d44e180b")
        for bad in [Data(), Data(compressed.prefix(200)), Data(count: 65_537)] {
            XCTAssertThrowsError(try MobileSpeakerShortLayout.layout(bad))
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        XCTAssertThrowsError(try MobileSpeakerShortLayout.specification(recipe: compressed, weights: file, program: file))
    }

    func testRejectsMissingTransposedAndInvalidProbabilities() throws {
        let key = "speaker_preds"
        let array = try MLMultiArray(shape: [1, 2, 8], dataType: .float32)
        let result = try MLDictionaryFeatureProvider(dictionary: [key: MLFeatureValue(multiArray: array)])
        for i in 0..<16 { array[i] = NSNumber(value: Float(i) / 15) }
        func read(_ name: String, frames: Int = 2, channels: Int = 8) throws -> [Float] {
            try MobileSpeakerShortPrediction.read(result, name: name, frames: frames, channels: channels, padTo: 436)
        }
        let values = try read(key)
        XCTAssertEqual(Array(values.prefix(16)), (0..<16).map { Float($0) / 15 })
        XCTAssertEqual(values.count, 436 * 8)
        XCTAssertTrue(values.dropFirst(16).allSatisfy { $0 == 0 })
        XCTAssertThrowsError(try read("missing"))
        XCTAssertThrowsError(try read(key, frames: 8, channels: 2))
        for invalid in [Float.infinity, -.infinity, .nan, -0.1, 1.1] {
            array[12] = NSNumber(value: invalid)
            XCTAssertThrowsError(try read(key))
        }
    }

    func testUnavailableGraphNeverDelaysAClaimOrReopensAfterShutdown() async {
        let owner = MobileSpeakerPreparation()
        let sample = MeetingNemotronModelArtifact(
            packageURL: URL(fileURLWithPath: "/unavailable.synthetic"),
            totalByteCount: 1,
            fileCount: 1,
            manifestSHA256: "",
            entryMetadataSHA256: "",
            profile: .experimentalFast32FP16CPU
        )
        owner.prepare(sample)
        XCTAssertNil(owner.claim(sample))
        await owner.retire(terminating: true)
        owner.prepare(sample)
        XCTAssertNil(owner.claim(sample))
    }
}
#endif
