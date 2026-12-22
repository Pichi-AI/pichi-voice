import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// A refused stale unmute must be published as muted. Moved from MeetingMicrophoneCaptureTests.swift,
/// a parent file; the helpers below are local copies of its private ones.
final class MeetingMicrophoneRefusedUnmuteTests: XCTestCase {
    /// The call observer publishes only state changes, so an unmute the latched gate refuses as
    /// too old is never repeated. The recording control must then show the microphone as muted,
    /// not as recorded, and a later transition (conference or local) must still reopen it.
    @MainActor
    func testRefusedStaleUnmuteIsPublishedAsMutedUntilAFreshTransitionOpens() async throws {
        for recovery in ["conference", "local"] {
            let host = PrivacyHostClock(), sink = AcquisitionSink(), source = ConferenceChangeSource()
            let gate = MeetingMicrophonePrivacyGate(configuration: .init(admissionPolicy: .latchedTransitions),
                hostTime: host.now, automaticWatchdog: false)
            final class Published: @unchecked Sendable {
                private let lock = NSLock(); private var values: [MeetingMicrophoneMuteState] = []
                func append(_ state: MeetingMicrophoneMuteState) { self.lock.withLock { self.values.append(state) } }
                var last: MeetingMicrophoneMuteState? { self.lock.withLock { self.values.last } }
            }
            let published = Published()
            let control = MeetingMicrophoneRecordingControl(gate: gate, hostTime: host.now, publish: published.append)
            let service = MeetingCallObservationService(automaticScheduling: false, microphoneFactory: { _, _, handler in
                source.handler = handler
                return source
            }, keyListenerFactory: { _ in source })
            var configuration = MeetingCaptureConfiguration(mode: .systemAudio, title: "Fixture", microphone: .init(captureDeviceID: "fixture", displayName: "Fixture"))
            configuration.followCallMicrophone = true
            let monitor = MeetingCaptureEngine.makeMuteMonitor(configuration: configuration, control: control, service: service)
            try monitor?.start()
            func offer(at time: Double) throws -> Bool {
                let sample = try self.acquisitionSample(at: CMTime(seconds: time, preferredTimescale: 48_000))
                host.set(time + 0.02)
                return gate.submit(sample, deliveryQueue: sink.queue, delivery: sink.receive)
            }
            host.set(1_001)
            source.handler?(.init(state: .muted, observedAtHostTime: host.now(), generation: 1))
            XCTAssertEqual(published.last, .muted)
            // Observed one second before delivery: older than the 0.75 s lease.
            host.set(1_003)
            source.handler?(.init(state: .unmuted, observedAtHostTime: Self.privacyHostTime(1_002), generation: 1))
            XCTAssertEqual(published.last, .muted, "A refused unmute must not be shown as recording (\(recovery))")
            XCTAssertFalse(try offer(at: 1_003.1))
            if recovery == "conference" {
                host.set(1_004); source.handler?(.init(state: .muted, observedAtHostTime: host.now(), generation: 1))
                host.set(1_005); source.handler?(.init(state: .unmuted, observedAtHostTime: host.now(), generation: 1))
            } else {
                host.set(1_004); control.setManuallyMuted(true)
                XCTAssertEqual(published.last, .manuallyMuted)
                host.set(1_005); control.setManuallyMuted(false)
            }
            XCTAssertEqual(published.last, .unmuted, "A fresh transition reopens the microphone (\(recovery))")
            XCTAssertTrue(try offer(at: 1_005.1))
            await monitor?.stop()
            await service.shutdown()
            await gate.stop()
        }
    }

    private final nonisolated class ConferenceChangeSource: MeetingMicrophoneObservationPolling, MeetingCallKeyListening, @unchecked Sendable {
        var handler: MeetingMicrophoneMuteMonitor.Handler?
        func start(externallyDriven: Bool) {}
        func start() -> Bool { true }
        func requestPoll() {}
        func handleSharedPTT(_ event: MeetingMutePTTListener.Event) {}
        func stop() {}
        func stop() async {}
    }

    private func acquisitionSample(at pts: CMTime, frames: AVAudioFrameCount = 480) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        try XCTUnwrap(pcm.floatChannelData?[0]).initialize(repeating: 0.25, count: Int(frames))
        return try XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(from: pcm, presentationTime: pts))
    }

    private final nonisolated class AcquisitionSink: @unchecked Sendable {
        let queue = DispatchQueue(label: "meeting.acquisition-clock.tests")
        private var previousEnd: CMTime?
        private(set) var count = 0
        private(set) var frames = 0
        private(set) var contiguous = true
        private(set) var last: CMSampleBuffer?
        func receive(_ sample: CMSampleBuffer) {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            if let previousEnd, abs((pts - previousEnd).seconds) > 1.0 / 48_000 { self.contiguous = false }
            let frames = CMSampleBufferGetNumSamples(sample)
            self.previousEnd = pts + CMTime(value: Int64(frames), timescale: 48_000)
            self.count += 1; self.frames += frames; self.last = sample
        }
        func join() { self.queue.sync {} }
    }

    private final nonisolated class PrivacyHostClock: @unchecked Sendable {
        private let lock = NSLock()
        private var hostTime = CMClockConvertHostTimeToSystemUnits(CMTime(seconds: 1_000, preferredTimescale: 1_000_000_000))
        func now() -> UInt64 { self.lock.withLock { self.hostTime } }
        func set(_ seconds: Double) {
            self.lock.withLock {
                self.hostTime = CMClockConvertHostTimeToSystemUnits(CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
            }
        }
    }

    private static func privacyHostTime(_ seconds: Double) -> UInt64 {
        CMClockConvertHostTimeToSystemUnits(CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
    }
}
