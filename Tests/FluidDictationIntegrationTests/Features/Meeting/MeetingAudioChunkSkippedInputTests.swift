import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

private final class MeetingWriterEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [MeetingCaptureEvent] = []

    func record(_ event: MeetingCaptureEvent) {
        self.lock.withLock { self.events.append(event) }
    }

    func snapshot() -> [MeetingCaptureEvent] {
        self.lock.withLock { self.events }
    }
}

/// Input the recording clock could not place, seen through the real chunk writer. Moved from
/// MeetingAudioChunkSinkTests.swift, a parent file; the helpers below are local copies of its private ones.
final class MeetingAudioChunkSkippedInputTests: XCTestCase {
    /// A packet the recording clock could not place never reaches the writer. The track still counts
    /// it as dropped input, without backpressure, failure or degradation, and Stop closes the count.
    func testSkippedInputCountsAsDroppedWithoutDegradingTheTrack() async throws {
        let root = try self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let events = MeetingWriterEventRecorder()
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic",
            sourceDisplayName: "Synthetic", format: nil,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
            health: .waiting, chunks: [])
        let writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: root, chunkDuration: 60,
            eventHandler: events.record)
        XCTAssertTrue(try writer.enqueue(self.makeRawSampleBuffer(channelCount: 1, layoutTag: nil, frameCount: 480, pts: 0)))
        writer.recordSkippedInput()
        XCTAssertTrue(try writer.enqueue(self.makeRawSampleBuffer(channelCount: 1, layoutTag: nil, frameCount: 480, pts: 1)))
        writer.recordSkippedInput()
        let recording = await writer.snapshot()
        XCTAssertEqual(recording.health.droppedSampleCount, 2)
        XCTAssertEqual(recording.health.status, .healthy, "The recording continues; a skipped packet is not a degraded track")
        let stopped = await writer.stop()
        writer.recordSkippedInput()
        let afterStop = await writer.snapshot()
        XCTAssertEqual(stopped.health.droppedSampleCount, 2)
        XCTAssertEqual(afterStop.health.droppedSampleCount, 2, "Input after Stop began is not part of this recording")
        XCTAssertEqual(stopped.chunks.compactMap { $0.captureAnalysisAsset?.frameCount }.reduce(0, +), 960)
        let recorded = events.snapshot()
        XCTAssertFalse(recorded.contains { if case .interrupted = $0 { return true }; return false },
                       "Neither backpressure nor a writer failure is reported")
        let counts = recorded.compactMap { event -> Int? in
            guard case let .trackHealth(_, health) = event, health.status != .degraded else { return nil }
            return health.droppedSampleCount
        }
        XCTAssertTrue(counts.contains(1) && counts.contains(2), "Each skip reaches the session owner at once: \(counts)")
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FluidVoice-P1a-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: NSNumber(value: Int16(0o700))])
        return url
    }

    private func makeRawSampleBuffer(channelCount: Int, layoutTag: UInt32?, frameCount: Int, pts: Double,
                                     interleaved: Bool = true, exactPTS: CMTime? = nil) throws -> CMSampleBuffer {
        let bytesPerFrame = (interleaved ? channelCount : 1) * MemoryLayout<Float>.size
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | (interleaved ? 0 : kAudioFormatFlagIsNonInterleaved),
            mBytesPerPacket: UInt32(bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var description: CMAudioFormatDescription?
        let layout = layoutTag.flatMap { AVAudioChannelLayout(layoutTag: $0) }
        let layoutStatus: OSStatus
        if let layout, let layoutData = MeetingPCMFormatContract.layoutData(layout) {
            layoutStatus = layoutData.withUnsafeBytes { bytes in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: layoutData.count,
                    // Fixed test fixture: missing required audio storage or evidence is a setup failure.
                    // swiftlint:disable:next force_unwrapping
                    layout: bytes.baseAddress!.assumingMemoryBound(to: AudioChannelLayout.self),
                    magicCookieSize: 0,
                    magicCookie: nil,
                    extensions: nil,
                    formatDescriptionOut: &description
                )
            }
        } else {
            layoutStatus = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &description
            )
        }
        XCTAssertEqual(layoutStatus, noErr)
        let values = Array(repeating: Float(0.25), count: frameCount * channelCount)
        let bytes = values.withUnsafeBytes { Data($0) }
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: bytes.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ), noErr)
        let blockBuffer = try XCTUnwrap(block)
        XCTAssertEqual(
            // Fixed test fixture: missing required audio storage or evidence is a setup failure.
            // swiftlint:disable:next force_unwrapping
            bytes.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: bytes.count) },
            noErr
        )
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48_000),
            presentationTimeStamp: exactPTS ?? CMTime(seconds: pts, preferredTimescale: 48_000),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        XCTAssertEqual(
            try CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: XCTUnwrap(description),
                sampleCount: frameCount,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sample
            ),
            noErr
        )
        return try XCTUnwrap(sample)
    }
}
