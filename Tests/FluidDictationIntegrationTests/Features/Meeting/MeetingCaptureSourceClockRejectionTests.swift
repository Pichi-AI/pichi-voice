import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Rejected, implausible and drifting packets on a capture source clock. Moved from
/// MeetingTimelineDriftProbeTests.swift, a parent file; the helpers below are local copies of its private ones.
final class MeetingCaptureSourceClockRejectionTests: XCTestCase {
    func testThreePercentIntervalDeviationStartsADiscontinuityInsteadOfFailing() throws {
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let source = MeetingCaptureSourceClock(context: clock.source(UUID()))
        _ = try source.offer(sample(at: 0), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 100, preferredTimescale: 1_000_000_000), sourceFrameStart: 0)
        let first = try XCTUnwrap(source.offer(sample(at: 0.01), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 100.0103, preferredTimescale: 1_000_000_000), sourceFrameStart: 160).first)
        let firstSpan = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: first)?.mapping.spans.last)
        XCTAssertEqual(firstSpan.hostEnd.seconds, 100.01, accuracy: 1e-9, "The prior packet keeps its nominal end")
        let second = try XCTUnwrap(source.finish().first)
        let secondMetadata = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: second))
        XCTAssertEqual(secondMetadata.mapping.spans.first?.hostStart.seconds ?? 0, 100.0103, accuracy: 1e-9)
        XCTAssertEqual(secondMetadata.mapping.spans.first?.discontinuityBefore, true)
        XCTAssertEqual(secondMetadata.producerEpoch, try XCTUnwrap(MeetingCaptureClockMetadata.read(from: first)).producerEpoch,
            "A measured gap is a discontinuity inside the same producer epoch")
    }

    func testRejectedPacketRetiresItsUnprovenPredecessorAndTheNextPacketStartsANewEpoch() throws {
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let source = MeetingCaptureSourceClock(context: clock.source(UUID()))
        let proven = try source.offer(sample(at: 0), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 100, preferredTimescale: 1_000_000_000), sourceFrameStart: 0)
        XCTAssertTrue(proven.isEmpty)
        let closed = try XCTUnwrap(source.offer(sample(at: 0.01), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 100.01, preferredTimescale: 1_000_000_000), sourceFrameStart: 160).first)
        XCTAssertThrowsError(try source.offer(sample(at: 0.02), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 100.005, preferredTimescale: 1_000_000_000), sourceFrameStart: 320),
            "Backwards acquisition time is still rejected")
        let retired = try XCTUnwrap(source.takeRetired(), "Its unproven predecessor is reported as lost audio")
        XCTAssertEqual(retired.frames, 160)
        XCTAssertEqual(retired.sampleRate, 16_000)
        let afterRejection = try source.offer(sample(at: 0.03), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: 100.03, preferredTimescale: 1_000_000_000), sourceFrameStart: 480)
        XCTAssertTrue(afterRejection.isEmpty, "The packet before the rejected one has no measured end and is retired")
        XCTAssertNil(source.takeRetired(), "The retired packet is handed to its producer once")
        let resumed = try XCTUnwrap(source.finish().first)
        let resumedMetadata = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: resumed))
        XCTAssertEqual(resumedMetadata.mapping.spans.first?.hostStart.seconds ?? 0, 100.03, accuracy: 1e-9)
        XCTAssertEqual(resumedMetadata.mapping.spans.first?.discontinuityBefore, true)
        XCTAssertNotEqual(resumedMetadata.producerEpoch, try XCTUnwrap(MeetingCaptureClockMetadata.read(from: closed)).producerEpoch)
    }

    func testPacketRejectedForItsOwnStampKeepsThePendingPredecessorOnASourceClock() throws {
        // ScreenCaptureKit and AVCapture offer native stamps through their synchronization clock.
        // One packet with an unusable stamp costs only itself: its predecessor keeps its own end.
        // The recording started at host 50 s, so a stamp at 10 s cannot belong to it.
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: 50_000_000_000,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let source = MeetingCaptureSourceClock(context: clock.source(UUID()))
        let host = CMClockGetHostTimeClock()
        XCTAssertTrue(try source.offer(sample(at: 100), producerGeneration: 1, sourceClock: host).isEmpty)
        let early = try sample(at: 10)
        XCTAssertThrowsError(try source.offer(early, producerGeneration: 1, sourceClock: host),
            "A stamp before the recording origin is still rejected")
        XCTAssertNil(source.takeRetired(), "A packet rejected for its own stamp retires nothing else")
        let kept = try XCTUnwrap(source.offer(sample(at: 100.02), producerGeneration: 1, sourceClock: host).first)
        let keptMetadata = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: kept))
        XCTAssertEqual(keptMetadata.mapping.spans.first?.hostStart.seconds ?? 0, 100, accuracy: 1e-9)
        XCTAssertEqual(keptMetadata.mapping.spans.last?.hostEnd.seconds ?? 0, 100.01, accuracy: 1e-9,
            "The predecessor keeps its projected end")
        let resumed = try XCTUnwrap(MeetingCaptureClockMetadata.read(from: try XCTUnwrap(source.finish().first)))
        XCTAssertEqual(resumed.mapping.spans.first?.discontinuityBefore, true)
        XCTAssertNotEqual(resumed.producerEpoch, keptMetadata.producerEpoch, "The rejection starts a new epoch")
    }

    func testImplausibleIntervalsAreCountedAndTheirRunResetsOnAPlausibleOne() throws {
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let source = MeetingCaptureSourceClock(context: clock.source(UUID()))
        var host = 100.0
        for index in 0..<4 {
            _ = try source.offer(sample(at: Double(index) * 0.01), producerGeneration: 1,
                acquisitionStart: CMTime(seconds: host, preferredTimescale: 1_000_000_000), sourceFrameStart: Int64(index) * 160)
            host += 0.0103
        }
        XCTAssertEqual(source.implausibleTiming.intervals, 3)
        XCTAssertEqual(source.implausibleTiming.runSeconds, 0.03, accuracy: 1e-9)
        // The fourth packet started at host - 0.0103; the fifth follows it after exactly 10 ms.
        _ = try source.offer(sample(at: 0.04), producerGeneration: 1,
            acquisitionStart: CMTime(seconds: host - 0.0003, preferredTimescale: 1_000_000_000), sourceFrameStart: 640)
        XCTAssertEqual(source.implausibleTiming.intervals, 3, "The total keeps every implausible interval")
        XCTAssertEqual(source.implausibleTiming.runSeconds, 0, "A plausible interval ends the run")
    }

    private func pcm(rate: Double, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        try XCTUnwrap(pcm.floatChannelData?[0]).initialize(repeating: 0.25, count: Int(frames))
        return pcm
    }
    private func sample(rate: Double = 16_000, frames: AVAudioFrameCount = 160,
                        at seconds: Double = 1_000) throws -> CMSampleBuffer {
        try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm(rate: rate, frames: frames),
            presentationTime: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000), sampleRate: rate)
    }
}
