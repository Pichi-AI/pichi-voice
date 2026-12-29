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
        XCTAssertFalse(MobileSpeakerPreparation.supports(device: "iPad7,1", system: .init(majorVersion: 17, minorVersion: 6, patchVersion: 0)))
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

    func testRealSecondWindowBoundaryKeepsCacheAndFIFOInOrder() throws {
        for (cache, mel) in [(88, 720), (89, 17), (89, 24)] {
            let rows = try XCTUnwrap(MobileSpeakerShortPrediction.indices(config: .fast128, cache: cache, fifo: 40, mel: mel))
            let count = (mel + 7) / 8
            XCTAssertEqual(Array(rows.prefix(cache)), Array(0..<Int32(cache)))
            XCTAssertEqual(Array(rows.dropFirst(cache).prefix(40)), Array(264..<304))
            XCTAssertEqual(Array(rows.dropFirst(cache + 40).prefix(count)), Array(304..<(304 + Int32(count))))
            XCTAssertTrue(rows.dropFirst(cache + 40 + count).allSatisfy { $0 == 436 })
        }
        XCTAssertNil(MobileSpeakerShortPrediction.indices(config: .fast128, cache: 88, fifo: 40, mel: 721))
    }

    private typealias Preparation = MobileSpeakerPreparation
    private let sample = MeetingNemotronModelArtifact(
        packageURL: URL(fileURLWithPath: "/unavailable.synthetic"), totalByteCount: 1, fileCount: 1,
        manifestSHA256: "", entryMetadataSHA256: "", profile: .experimentalFast128FP16CPU
    )

    private nonisolated final class Synthetic: MLModel, @unchecked Sendable {}
    private func makeGraph() throws -> Preparation.Graph {
        let source = try Preparation.Compiled(artifact: sample, parent: FileManager.default.temporaryDirectory)
        return Preparation.Graph(source: source, model: Synthetic())
    }

    func testGraphIsChosenAtFirstUseAndNeverSwapsDuringRecording() async throws {
        let graph = try self.makeGraph()
        let owner = Preparation { _, _ in graph }
        let first = Preparation.Slot()
        owner.prepare(sample, for: first)
        await owner.preparation?.value
        XCTAssertTrue(first.take() === graph)
        first.publish(graph)
        XCTAssertNil(first.take())
        await owner.release(first)

        let second = Preparation.Slot()
        owner.prepare(sample, for: second)
        await owner.release(first)
        await owner.preparation?.value
        XCTAssertTrue(second.take() === graph)
        await owner.release(second)

        let early = Preparation.Slot()
        XCTAssertNil(early.take())
        early.publish(graph)
        XCTAssertNil(early.take())
        await owner.retire(terminating: true)
        owner.prepare(sample, for: Preparation.Slot())
        XCTAssertNil(owner.preparation)
    }

    private actor LoaderGate {
        private var work: CheckedContinuation<Void, Never>?
        private var observer: CheckedContinuation<Void, Never>?
        private var cancelled = false

        func pause() async {
            await withCheckedContinuation { continuation in
                self.work = continuation
                self.observer?.resume()
                self.observer = nil
            }
        }

        func wait() async {
            if self.work == nil { await withCheckedContinuation { self.observer = $0 } }
        }

        func finish() {
            self.cancelled = true
            self.work?.resume()
            self.work = nil
        }

        var wasCancelled: Bool { self.cancelled }
    }

    func testCancellingIdleGrantJoinsLateLoadAndDoesNotPublishIt() async throws {
        let gate = LoaderGate()
        let graph = try self.makeGraph()
        let slot = Preparation.Slot()
        let owner = Preparation { _, _ in
            await withTaskCancellationHandler {
                await gate.pause()
            } onCancel: {
                Task { await gate.finish() }
            }
            return graph
        }
        owner.prepare(sample, for: slot)
        let task = try XCTUnwrap(owner.preparation)
        await gate.wait()
        await owner.release(slot)
        let cancelled = await gate.wasCancelled
        XCTAssertTrue(cancelled)
        XCTAssertTrue(task.isCancelled)
        XCTAssertNil(owner.preparation)
        XCTAssertNil(slot.take())
        await owner.retire(terminating: true)
    }

    func testFailedOrMismatchedLoadCanRetryOnlyOnTheNextGrant() async throws {
        let graph = try self.makeGraph()
        actor Attempts {
            var count = 0
            func attempt() -> Int { count += 1; return count }
        }
        let attempts = Attempts()
        let owner = Preparation { _, _ in
            guard await attempts.attempt() != 1 else { throw MobileSpeakerShortLayout.Failure.insufficientResources }
            return graph
        }
        let first = Preparation.Slot()
        owner.prepare(sample, for: first)
        await owner.preparation?.value
        let second = Preparation.Slot()
        owner.prepare(sample, for: second)
        XCTAssertNil(first.take())
        await owner.release(first)
        owner.prepare(sample, for: second)
        await owner.preparation?.value
        XCTAssertTrue(second.take() === graph)
        await owner.retire(keepFile: true)
        let stale = Preparation.Slot()
        let other = MeetingNemotronModelArtifact(
            packageURL: sample.packageURL, totalByteCount: 1, fileCount: 1,
            manifestSHA256: "different", entryMetadataSHA256: "", profile: sample.profile
        )
        owner.prepare(other, for: stale)
        await owner.preparation?.value
        XCTAssertNil(stale.take())
        await owner.retire(terminating: true)
        let count = await attempts.count
        XCTAssertEqual(count, 3)
    }

    func testScratchIsRemovedOnlyAtLastReleaseAndInterruptedWorkIsRecognized() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let other = folder.appendingPathComponent("initial-speaker-work-original")
        try Data([1]).write(to: other)
        var path: URL
        do {
            let source = try Preparation.Compiled(artifact: sample, parent: folder)
            path = source.url.deletingLastPathComponent()
            try Data([2]).write(to: source.url)
            XCTAssertEqual(Preparation.abandonedWork(in: folder).map(\.lastPathComponent), [path.lastPathComponent])
            withExtendedLifetime(source) {}
        }
        XCTAssertFalse(files.fileExists(atPath: path.path))
        XCTAssertTrue(files.fileExists(atPath: other.path))
    }
}
#endif
