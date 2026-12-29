import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// A muted microphone delivers nothing at all, not silence. The words said just before the mute
/// must be finished by the passing of time, without a later packet, a pause or the end of the recording.
@MainActor
final class MeetingIdleSourceBoundaryTests: XCTestCase {
    private struct Window: Equatable {
        let startFrame: Int
        let frames: Int
        let endsRecording: Bool
    }

    private final nonisolated class Windows: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Window] = []
        private var notes: [String] = []
        func append(_ window: Window) { self.lock.withLock { self.values.append(window) } }
        func note(_ line: String) { self.lock.withLock { self.notes.append(line) } }
        var finished: [Window] { self.lock.withLock { self.values } }
        var idleNotes: Int { self.lock.withLock { self.notes.filter { $0.hasPrefix("source_idle") }.count } }
    }

    func testLastWordsAreFinishedWithoutAnotherPacketAndLateAudioIsKept() async throws {
        let windows = Windows()
        let consumer = try self.makeConsumer(windows, idleSeconds: 0.2)
        XCTAssertTrue(consumer.enqueue(try self.packet(frames: 16_000, start: 0)))
        try await self.settle("The words before the mute are finished") { windows.finished.count == 1 }
        XCTAssertEqual(windows.finished, [.init(startFrame: 0, frames: 16_000, endsRecording: false)],
                       "The recording goes on, so this is not its end")
        // The packets were only late: they continue the same clock in the next window.
        XCTAssertTrue(consumer.enqueue(try self.packet(frames: 8_000, start: 16_000)))
        try await self.settle("The next words are finished too") { windows.finished.count == 2 }
        try await consumer.finish()
        XCTAssertEqual(windows.finished.last, .init(startFrame: 16_000, frames: 8_000, endsRecording: false))
        XCTAssertEqual(windows.finished.count, 2, "Stop has nothing left to finish")
        XCTAssertEqual(windows.idleNotes, 2)
    }

    func testAWordShorterThanTheFirstDeliveryIsFinishedToo() async throws {
        let windows = Windows()
        let consumer = try self.makeConsumer(windows, idleSeconds: 0.2)
        XCTAssertTrue(consumer.enqueue(try self.packet(frames: 1_600, start: 0)))
        try await self.settle("The short word is finished") { windows.finished.count == 1 }
        XCTAssertEqual(windows.finished, [.init(startFrame: 0, frames: 1_600, endsRecording: false)])
        try await consumer.finish()
    }

    func testAFlowingSourceKeepsItsWindowOpenUntilStop() async throws {
        let windows = Windows()
        let consumer = try self.makeConsumer(windows, idleSeconds: 1)
        // Longer than the idle time in total, never idle between two packets.
        for index in 0..<30 {
            XCTAssertTrue(consumer.enqueue(try self.packet(frames: 800, start: index * 800)))
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(windows.finished, [])
        try await consumer.finish()
        XCTAssertEqual(windows.finished, [.init(startFrame: 0, frames: 24_000, endsRecording: true)])
        XCTAssertEqual(windows.idleNotes, 0)
    }

    func testOnlyAConsumerWithAnIdleTimeClosesItsWindow() async throws {
        let windows = Windows()
        let consumer = try self.makeConsumer(windows, idleSeconds: nil)
        XCTAssertTrue(consumer.enqueue(try self.packet(frames: 16_000, start: 0)))
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(windows.finished, [])
        try await consumer.finish()
        XCTAssertEqual(windows.finished, [.init(startFrame: 0, frames: 16_000, endsRecording: true)])
        for invalid in [0, -1, 31, Double.nan, .infinity] {
            XCTAssertThrowsError(try self.makeConsumer(windows, idleSeconds: invalid)) {
                XCTAssertEqual($0 as? MeetingMemoryAudioError, .invalidBudget)
            }
        }
    }

    private func makeConsumer(_ windows: Windows, idleSeconds: Double?) throws -> any MeetingMemoryAudioConsuming {
        try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20, initialPreviewSeconds: 0.5, previewIntervalSeconds: 0.5,
            idleBoundarySeconds: idleSeconds,
            recognize: { window, offset in
                var last: MeetingPCMWindowUpdate?
                while let update = try await window.next() { last = update }
                let final = try XCTUnwrap(last)
                XCTAssertTrue(final.isFinal)
                XCTAssertNil(final.speechBoundarySample, "Missing packets are not measured silence")
                windows.append(.init(startFrame: Int((offset * 16_000).rounded()), frames: final.totalFrames,
                                     endsRecording: final.endsRecording))
                return .init(segments: [])
            }, checkpoint: { _ in },
            diagnostic: { windows.note($0) },
            failure: { XCTFail("Unexpected PCM failure: \($0)") })
    }

    private func packet(frames: Int, start: Int) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        try XCTUnwrap(buffer.floatChannelData?[0]).update(repeating: 0.1, count: frames)
        return try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer,
            presentationTime: CMTime(value: Int64(start), timescale: 16_000))
    }

    private func settle(_ detail: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "IdleSourceSettle", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
