import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// A ScreenCaptureKit microphone on a virtual host clock: its stamps count nominal samples while its device runs
/// `driftPPM` fast. Packets take the production path of the capture callback: first the source clock, then the gate,
/// and before they are recorded the gate once more, on their stamps alone.
final class MeetingSimulatedMicrophone {
    static let frames = 512
    static let origin = 1_000.0
    static let timebase = MeetingTimebaseMetadata(startedHostTime: UInt64(origin * 1_000_000_000), machTimebaseNumerator: 1,
        machTimebaseDenominator: 1, firstPresentationTime: nil, recordingTimePolicy: .hostMonotonicV1)
    /// The built-in microphone delivered its packets 0.85 to 1.7 ms after their last sample.
    static let measuredDeliveryDelay = 0.00085...0.0017
    private static let rate = 48_000.0

    let trackID = UUID()
    let context: MeetingRecordingClockContext
    let gate: MeetingMicrophonePrivacyGate
    /// Also receives what the recording receives, on the delivery queue.
    var delivery: (@Sendable (CMSampleBuffer) -> Void)?
    var deliveryDelay = MeetingSimulatedMicrophone.measuredDeliveryDelay
    /// Moves the stamps of the packets that follow.
    var stampError = 0.0
    private(set) var offered = 0
    private(set) var now = MeetingSimulatedMicrophone.origin
    var lossReports: Int { self.losses.value }
    private let packetSeconds: Double
    private let source: MeetingCaptureSourceClock
    private let host = HostClock(MeetingSimulatedMicrophone.origin)
    private let recorder = Recorder()
    private let losses = Counter()
    private let queue = DispatchQueue(label: "meeting.simulated-microphone")
    private var random = SeededGenerator(state: 0x9E37_79B9_7F4A_7C15)

    init(driftPPM: Double) throws {
        self.packetSeconds = Double(Self.frames) / (Self.rate * (1 + driftPPM / 1_000_000))
        self.context = try MeetingRecordingClock(timebase: Self.timebase).source(self.trackID)
        self.source = MeetingCaptureSourceClock(context: self.context)
        self.gate = MeetingMicrophonePrivacyGate(configuration: .init(admissionPolicy: .latchedTransitions),
            clockContext: self.context, hostTime: { [host] in host.now() }, automaticWatchdog: false)
        self.gate.onLostAudio { [losses] in losses.increment() }
        self.gate.setAdmitted(true, observedAtHostTime: self.host.now())
    }

    deinit { self.gate.close() }

    /// The true host time at which the first sample of a packet was captured.
    func capturedAt(_ index: Int) -> Double { Self.origin + 0.01 + Double(index) * self.packetSeconds }
    var stamp: Double { Self.origin + 0.01 + Double(self.offered * Self.frames) / Self.rate + self.stampError }
    var stampLead: Double { self.stamp - self.capturedAt(self.offered) }

    func setAdmitted(_ value: Bool) { self.gate.setAdmitted(value, observedAtHostTime: self.host.now()) }
    func record(seconds: Double) throws { try self.record(packets: Int(seconds / self.packetSeconds)) }

    /// A packet that is due before an earlier one has arrived comes right behind it.
    func record(packets: Int) throws {
        for _ in 0..<packets {
            self.advance(to: self.capturedAt(self.offered + 1) + .random(in: self.deliveryDelay, using: &self.random))
            let sample = try Self.sample(index: self.offered, frames: Self.frames,
                at: CMTime(seconds: self.stamp, preferredTimescale: 1_000_000_000))
            self.offered += 1
            // The engine reports a refused packet and goes on with the next one.
            self.submit((try? self.source.offer(sample, producerGeneration: 1, sourceClock: CMClockGetHostTimeClock())) ?? [])
        }
    }

    /// Hands over the last packet, lets the quarantine pass and returns the numbers of the recorded packets.
    @discardableResult
    func finish() throws -> [Int] {
        self.advance(to: self.now + 0.001)
        self.submit(try self.source.finish())
        self.advance(to: self.now + 2)
        self.gate.checkFreshnessAndDrain()
        self.queue.sync {}
        return self.recorder.packets
    }

    static func sample(index: Int, frames: Int, at time: CMTime) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: self.rate, channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        pcm.frameLength = AVAudioFrameCount(frames)
        // Every sample carries the number of its packet, which Float holds exactly up to 2^24.
        try XCTUnwrap(pcm.floatChannelData?[0]).initialize(repeating: Float(index), count: frames)
        return try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm, presentationTime: time, sampleRate: self.rate)
    }

    private func advance(to time: Double) {
        self.now = max(self.now, time)
        self.host.set(self.now)
    }

    private func submit(_ samples: [CMSampleBuffer]) {
        for sample in samples {
            self.gate.submit(sample, deliveryQueue: self.queue) { [gate, recorder, delivery] in
                guard gate.permitsReleasedSample($0) else { return }
                recorder.receive($0)
                delivery?($0)
            }
            self.queue.sync {} // Everything that is due now is delivered now.
        }
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            self.state = self.state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return self.state
        }
    }

    private final class HostClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64
        init(_ seconds: Double) { self.value = Self.ticks(seconds) }
        func now() -> UInt64 { self.lock.withLock { self.value } }
        func set(_ seconds: Double) { self.lock.withLock { self.value = Self.ticks(seconds) } }
        private static func ticks(_ seconds: Double) -> UInt64 {
            CMClockConvertHostTimeToSystemUnits(CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { self.lock.withLock { self.count } }
        func increment() { self.lock.withLock { self.count += 1 } }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var received: [Int] = []
        var packets: [Int] { self.lock.withLock { self.received } }
        func receive(_ sample: CMSampleBuffer) {
            var marker: Float = -1
            withUnsafeMutableBytes(of: &marker) { bytes in
                guard let block = CMSampleBufferGetDataBuffer(sample), let destination = bytes.baseAddress else { return }
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: destination)
            }
            self.lock.withLock { self.received.append(Int(marker)) }
        }
    }
}
