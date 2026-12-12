import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Privacy-gated microphone capture runs only on the measured recording clock. The tap's
/// sample-count path stays the parent's ungated path; a gate that reaches it without a clock
/// fails closed. These tests replace the checks of the removed acquisition-timing generation.
final class MeetingMicrophoneTapPrivacyClockTests: XCTestCase {
    func testProductionCaptureFreezesTheRecordingClockThatGatedMicrophoneCaptureNeeds() {
        // The coordinator stamps every new session with this policy, so the engine always builds
        // a recording clock context for the microphone track before it builds the privacy gate.
        XCTAssertEqual(MeetingCaptureEngine().recordingTimePolicy, .hostMonotonicV1)
    }

    func testUngatedTapWithoutRecordingClockPublishesSampleCountPCM() throws {
        let sink = TapSink(), failures = Counter(), stats = MeetingMicrophoneCaptureStats()
        let tap = MeetingMicrophoneTapState(statsBox: stats, canonicalFormat: try Self.monoFormat(),
            onClockFailure: failures.record, onSample: sink.receive, onSampleMetadata: sink.metadata)
        let raw = try Self.rawPCM(frames: 480)
        for index in 0..<20 {
            tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.hostTime(1_000 + Double(index) * 0.01),
                sampleTime: Int64(index) * 480, atRate: 48_000))
        }
        XCTAssertEqual(sink.frames, [4_800, 4_800], "The tap emits its 100 ms accumulation blocks")
        XCTAssertEqual(sink.metadataCount, 2)
        XCTAssertEqual(sink.synthesizedCount, 0)
        XCTAssertEqual(try XCTUnwrap(sink.firstPTS).seconds, 1_000, accuracy: 1.0 / 48_000)
        XCTAssertEqual(failures.count, 0)
        XCTAssertEqual(stats.snapshot().buffersEmitted, 2)
    }

    func testGatedTapWithoutRecordingClockFailsClosedAndReportsOnce() throws {
        let host = HostClock(1_000)
        let gate = MeetingMicrophonePrivacyGate(configuration: .init(admissionPolicy: .latchedTransitions),
            hostTime: host.now, automaticWatchdog: false)
        defer { gate.close() }
        gate.setAdmitted(true, observedAtHostTime: host.now())
        let sink = TapSink(), failures = Counter(), stats = MeetingMicrophoneCaptureStats()
        let tap = MeetingMicrophoneTapState(statsBox: stats, canonicalFormat: try Self.monoFormat(), privacyGate: gate,
            onClockFailure: failures.record, onSample: sink.receive, onSampleMetadata: sink.metadata)
        let raw = try Self.rawPCM(frames: 480)
        for index in 0..<30 {
            let seconds = 1_000 + Double(index) * 0.01
            host.set(seconds + 0.01)
            tap.handle(buffer: raw, time: AVAudioTime(hostTime: Self.hostTime(seconds),
                sampleTime: Int64(index) * 480, atRate: 48_000))
        }
        host.set(1_002); gate.checkFreshnessAndDrain()
        XCTAssertTrue(sink.frames.isEmpty, "Gated PCM without a recording clock must never be published")
        XCTAssertEqual(sink.metadataCount, 0)
        XCTAssertEqual(failures.count, 1, "The missing clock is reported once, not once per callback")
        XCTAssertEqual(stats.snapshot().conversionFailures, 1)
        XCTAssertEqual(stats.snapshot().buffersEmitted, 0)
        XCTAssertEqual(gate.statistics.retainedBuffers, 0)
        XCTAssertEqual(gate.statistics.deliveredBuffers, 0)
    }

    func testAcquisitionProofRejectsFreshPrivateMarkerCarryingOldCanonicalPTS() throws {
        let host = HostClock(1_000)
        let gate = MeetingMicrophonePrivacyGate(configuration: .init(admissionPolicy: .latchedTransitions),
            hostTime: host.now, automaticWatchdog: false)
        defer { gate.close() }
        gate.setAdmitted(true, observedAtHostTime: host.now())
        var ptsClock = MeetingMicrophonePTSClock()
        _ = ptsClock.stamp(hostTime: Self.hostTime(1_000), frameCount: 4_800)
        host.set(1_003)
        let actualAcquisition = host.now()
        // A valid host stamp after a gap keeps the continuous sample-count timeline.
        guard case let .emitted(oldPTS, synthesized, _, _) = ptsClock.stamp(hostTime: actualAcquisition, frameCount: 480) else {
            return XCTFail("Expected canonical output after the host gap")
        }
        XCTAssertFalse(synthesized)
        XCTAssertEqual(oldPTS.seconds, 1_000.1, accuracy: 1.0 / 48_000)
        let format = try Self.monoFormat()
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        pcm.frameLength = 480
        try XCTUnwrap(pcm.floatChannelData?[0]).initialize(repeating: -0.75, count: 480)
        let privateMarker = try XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(from: pcm, presentationTime: oldPTS))
        XCTAssertTrue(gate.permitsReleasedSample(privateMarker),
                      "Reproduce the old-PTS hazard: sink freshness alone cannot know acquisition time")
        let sinkQueue = DispatchQueue(label: "meeting.tap-privacy-clock.tests")
        XCTAssertFalse(gate.submit(privateMarker, acquisitionHostTime: actualAcquisition, deliveryQueue: sinkQueue) { _ in },
                       "Acquisition proof more than 20 ms from the canonical PTS is rejected before quarantine")
        XCTAssertEqual(gate.statistics.retainedBuffers, 0)
        XCTAssertEqual(gate.statistics.deliveredBuffers, 0)
        XCTAssertEqual(gate.statistics.rejectedBuffers, 1)
    }

    private static func hostTime(_ seconds: Double) -> UInt64 {
        CMClockConvertHostTimeToSystemUnits(CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
    }

    private static func monoFormat() throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
    }

    private static func rawPCM(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let raw = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: try self.monoFormat(), frameCapacity: frames))
        raw.frameLength = frames
        try XCTUnwrap(raw.floatChannelData?[0]).initialize(repeating: 0.25, count: Int(frames))
        return raw
    }

    private final nonisolated class HostClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64
        init(_ seconds: Double) { self.value = MeetingMicrophoneTapPrivacyClockTests.hostTime(seconds) }
        func now() -> UInt64 { self.lock.withLock { self.value } }
        func set(_ seconds: Double) { self.lock.withLock { self.value = MeetingMicrophoneTapPrivacyClockTests.hostTime(seconds) } }
    }

    private final nonisolated class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { self.lock.withLock { self.value } }
        func record() { self.lock.withLock { self.value += 1 } }
    }

    private final nonisolated class TapSink: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [Int] = []
        private var firstTimestamp: CMTime?
        private var metadataCalls = 0
        private var synthesizedCalls = 0
        var frames: [Int] { self.lock.withLock { self.received } }
        var firstPTS: CMTime? { self.lock.withLock { self.firstTimestamp } }
        var metadataCount: Int { self.lock.withLock { self.metadataCalls } }
        var synthesizedCount: Int { self.lock.withLock { self.synthesizedCalls } }
        func receive(_ sample: CMSampleBuffer) {
            self.lock.withLock {
                if self.firstTimestamp == nil { self.firstTimestamp = CMSampleBufferGetPresentationTimeStamp(sample) }
                self.received.append(CMSampleBufferGetNumSamples(sample))
            }
        }
        func metadata(_ sample: CMSampleBuffer, synthesized: Bool, resynced: Bool) {
            self.lock.withLock {
                self.metadataCalls += 1
                if synthesized { self.synthesizedCalls += 1 }
            }
        }
    }
}
