@preconcurrency import AVFoundation
import CoreMedia
import Foundation

private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(Double, Int)] = []
    private var checkpoints = 0
    private var failures = 0
    private var concurrent = 0
    private var peak = 0
    func begin(_ samples: [Float], at start: Double) {
        self.lock.withLock { self.values.append((start, samples.count)); self.concurrent += 1; self.peak = max(self.peak, self.concurrent) }
    }
    func checkpoint() { self.lock.withLock { self.checkpoints += 1; self.concurrent -= 1 } }
    func failed() { self.lock.withLock { self.failures += 1 } }
    var snapshot: ([(Double, Int)], Int, Int, Int) { self.lock.withLock { (self.values, self.checkpoints, self.failures, self.peak) } }
}

private actor Latch {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false
    func wait() async {
        self.entered = true
        await withCheckedContinuation { continuation in
            if self.released { continuation.resume() } else { self.continuation = continuation }
        }
    }
    func release() { self.released = true; self.continuation?.resume(); self.continuation = nil }
}

private actor FinalizerProbe {
    private(set) var count = 0
    private(set) var checkpoints: [[String]] = []
    func started() { count += 1 }
    func saved(_ values: [String]) { checkpoints.append(values) }
}

private final class DiagnosticProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func record(_ line: String) { lock.withLock { lines.append(line) } }
    var snapshot: [String] { lock.withLock { lines } }
}

/// Scalar receipts of the coverage callback and of what each checkpoint claimed.
private final class CoverageProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var lost = 0
    private var completeness: [Bool] = []
    func coverageLost() { lock.withLock { lost += 1 } }
    func checkpointed(_ batch: MeetingPCMTranscriptBatch) { lock.withLock { completeness.append(batch.isComplete) } }
    var snapshot: (lost: Int, completeness: [Bool]) { lock.withLock { (lost, completeness) } }
}

private final class WindowFeedbackProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var feedback: [MeetingPCMWindowProcessingFeedback] = []
    func record(_ value: MeetingPCMWindowProcessingFeedback) { self.lock.withLock { self.feedback.append(value) } }
    var snapshot: [MeetingPCMWindowProcessingFeedback] { self.lock.withLock { self.feedback } }
}

/// Scalar-only observations: the stress harness must not retain the audio it checks.
private final class LongRunProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0
    private var windows = 0
    private var saved = 0
    private var rejected = false
    private var contiguous = true
    func recognized(_ count: Int, start: Double) {
        lock.withLock {
            contiguous = contiguous && abs(start - Double(frames) / 16_000) < 0.0001
            frames += count
            windows += 1
        }
    }
    func checkpointed() { lock.withLock { saved += 1 } }
    func failed() { lock.withLock { rejected = true } }
    var snapshot: (frames: Int, windows: Int, saved: Int, rejected: Bool, contiguous: Bool) {
        lock.withLock { (frames, windows, saved, rejected, contiguous) }
    }
}

private final class ProgressiveProbe: @unchecked Sendable {
    struct Update: Sendable, Equatable {
        let start: Double
        let delta: Int
        let total: Int
        let final: Bool
    }
    private let lock = NSLock()
    private var updates: [Update] = []
    private var starts: [Double] = []
    private var checkpoints = 0
    private var failures = 0
    private var returned = 0
    private var finishReturned = false
    private var boundaries: [Int?] = []
    func begin(_ start: Double) { lock.withLock { starts.append(start) } }
    func record(_ update: MeetingPCMWindowUpdate, start: Double) {
        lock.withLock {
            updates.append(Update(start: start, delta: update.samples.count, total: update.totalFrames, final: update.isFinal))
            boundaries.append(update.speechBoundarySample)
        }
    }
    func checkpoint() { lock.withLock { checkpoints += 1 } }
    func failed() { lock.withLock { failures += 1 } }
    func didReturn() { lock.withLock { returned += 1 } }
    func didFinish() { lock.withLock { finishReturned = true } }
    var snapshot: ([Update], [Double], Int, Int, Int, Bool) { lock.withLock { (updates, starts, checkpoints, failures, returned, finishReturned) } }
    var speechBoundaries: [Int] { lock.withLock { boundaries.compactMap { $0 } } }
}

private final class PauseQueryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var ranges: [(Double, Double)] = []
    func record(_ start: Double, _ end: Double) { lock.withLock { ranges.append((start, end)) } }
    var snapshot: [(Double, Double)] { lock.withLock { ranges } }
}

private struct StartupPrepared: MeetingPreparedStreamingPCMProcessing {
    let probe: LongRunProbe
    var onUpdate: (@Sendable (MeetingPCMProgressiveWindow, MeetingPCMWindowUpdate, TimeInterval) async throws -> Void)?

    func recognize(window: MeetingPCMProgressiveWindow, offset: TimeInterval,
                   preview: (@Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?) async throws -> MeetingStreamingPCMObservation {
        var frames = 0
        while let update = try await window.next() {
            frames += update.samples.count
            try await self.onUpdate?(window, update, offset)
        }
        self.probe.recognized(frames, start: offset)
        return .init(batch: .init(segments: [], speakers: []), activity: [],
                     acceptedThroughSample: frames, processedThroughSample: frames,
                     retainedFromSample: 0, isFinal: false)
    }
    func finishStreaming() async throws -> MeetingStreamingPCMObservation {
        .init(batch: .init(segments: [], speakers: []), activity: [],
              acceptedThroughSample: 0, processedThroughSample: 0, retainedFromSample: 0, isFinal: true)
    }
    func discardActivity(beforeSample: Int) async throws {}
}

@main
struct MeetingCapturePCMTransportTests {
    static func require(_ condition: Bool, _ detail: String) throws {
        if !condition { throw NSError(domain: "PCMTests", code: 1, userInfo: [NSLocalizedDescriptionKey: detail]) }
    }

    static func pcm(frames: Int, sampleRate: Double = 16_000, channels: AVAudioChannelCount = 1, interleaved: Bool = false) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: channels, interleaved: interleaved)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        let input = buffer.floatChannelData!
        for frame in 0..<frames {
            for channel in 0..<Int(channels) {
                if interleaved { input[0][frame * Int(channels) + channel] = channel == 0 ? 0.8 : -0.4 }
                else { input[channel][frame] = channel == 0 ? 0.8 : -0.4 }
            }
        }
        return buffer
    }

    static func sample(frames: Int, startFrame: Int64 = 0) throws -> CMSampleBuffer {
        try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm(frames: frames),
                                                   presentationTime: CMTime(value: 1_600_000 + startFrame, timescale: 16_000))
    }

    static func sequenceSample(frames: Int, startFrame: Int64 = 0) throws -> CMSampleBuffer {
        let buffer = pcm(frames: frames)
        for frame in 0..<frames { buffer.floatChannelData![0][frame] = Float(startFrame + Int64(frame)) / 32_000 }
        return try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer,
            presentationTime: CMTime(value: 1_600_000 + startFrame, timescale: 16_000))
    }

    /// Native-rate source buffers exercise the desktop callback without opening a microphone.
    static func nativeSample(frames: Int, startFrame: Int64, sampleRate: Int32 = 48_000) throws -> CMSampleBuffer {
        let buffer = pcm(frames: frames, sampleRate: Double(sampleRate))
        var description: CMAudioFormatDescription?
        let format = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            asbd: buffer.format.streamDescription, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description)
        try require(format == noErr && description != nil, "native source format is valid")
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: sampleRate),
            presentationTimeStamp: CMTime(value: Int64(100 * sampleRate) + startFrame, timescale: sampleRate),
            decodeTimeStamp: .invalid)
        let created = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil,
            dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: description!,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        try require(created == noErr && sample != nil, "native source buffer is valid")
        let copied = CMSampleBufferSetDataBufferFromAudioBufferList(sample!, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: buffer.audioBufferList)
        try require(copied == noErr && CMSampleBufferSetDataReady(sample!) == noErr, "native source PCM is owned")
        return sample!
    }

    static func testDesktopWriterRejection() async throws {
        // 91865f5b moved conversion and the streaming consumer into the shared clock-aware tee (covered by
        // testMultiTrackCaptureTee). The microphone callback keeps the writer and live-handler tee: a rejected buffer
        // is never offered to live interpretation, defers live transcription once, and never closes the recording.
        let writer = MeetingMacCaptureWriterProbe(rejectCall: 2)
        let events = MeetingMacCaptureEventProbe()
        let tee = MeetingMacCaptureTeeProbe(writer: writer,
            event: { events.record($0) }, live: { _, _ in events.presented() })
        tee.deliver(try nativeSample(frames: 2048, startFrame: 0))
        try require(events.snapshot.1 == 1 && events.snapshot.0.isEmpty && !tee.hasDeferredLiveTranscription,
            "the first native buffer reaches the writer and live interpretation")
        // 512/48k is 10.7 ms, smaller than the converter's 20 ms discontinuity guard.
        tee.deliver(try nativeSample(frames: 512, startFrame: 2048))
        tee.deliver(try nativeSample(frames: 512, startFrame: 2560))
        tee.deliver(try nativeSample(frames: 512, startFrame: 3072))
        try require(tee.hasDeferredLiveTranscription, "writer rejection must defer live transcription")
        try require(writer.calls == 4,
            "recording keeps offering later measured buffers to the writer after a rejected buffer")
        try require(events.snapshot.0 == [.liveTranscriptionDeferred] && events.snapshot.1 == 3,
            "writer rejection emits one deferral; only accepted buffers reach live progress, never the rejected one")

        let rejectingWriter = MeetingMacCaptureWriterProbe(rejectCall: 1)
        let rejectedEvents = MeetingMacCaptureEventProbe()
        let rejected = MeetingMacCaptureTeeProbe(writer: rejectingWriter,
            event: { rejectedEvents.record($0) }, live: { _, _ in rejectedEvents.presented() })
        rejected.deliver(try nativeSample(frames: 2048, startFrame: 0))
        rejected.deliver(try nativeSample(frames: 512, startFrame: 2048))
        try require(rejected.hasDeferredLiveTranscription && rejectingWriter.calls == 2
            && rejectedEvents.snapshot.0 == [.liveTranscriptionDeferred] && rejectedEvents.snapshot.1 == 1,
            "a first-buffer rejection shares the same once-only deferral semantics")

        let enteredWriter = DispatchSemaphore(value: 0)
        let resumeWriter = DispatchSemaphore(value: 0)
        let closingWriter = MeetingMacCaptureWriterProbe(rejectCall: 1, beforeEnqueue: {
            enteredWriter.signal()
            _ = resumeWriter.wait(timeout: .now() + 3)
        })
        let closingEvents = MeetingMacCaptureEventProbe()
        let closing = MeetingMacCaptureTeeProbe(writer: closingWriter,
            event: { closingEvents.record($0) }, live: { _, _ in closingEvents.presented() })
        let admitted = Task.detached {
            closing.deliver(try nativeSample(frames: 512, startFrame: 0))
        }
        defer { resumeWriter.signal() }
        let writerReached = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: enteredWriter.wait(timeout: .now() + 2) == .success)
            }
        }
        try require(writerReached, "the callback reaches its writer after intake admission")
        closing.closeForStop()
        resumeWriter.signal()
        try await admitted.value
        try require(closingEvents.snapshot.0.isEmpty && closingEvents.snapshot.1 == 0 && !closing.hasDeferredLiveTranscription,
            "normal Stop suppresses a duplicate interruption for an already admitted rejection and offers it no live PCM")
        closing.deliver(try nativeSample(frames: 512, startFrame: 512))
        try require(closingWriter.calls == 1 && closingEvents.snapshot.1 == 0, "closed intake accepts no later buffer")
        print("Desktop source callback: writer rejection defers live transcription once, Stop race and closed intake passed.")
    }

    static func testDesktopUntimedPacketsCostOnlyTheirOwnAudio() async throws {
        // One packet the measured clock cannot place used to defer live transcription for the rest of
        // the recording. Now it is dropped and reported once per episode; only more than two
        // seconds of loss without a published packet escalate.
        let clock = try MeetingRecordingClock(timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil))
        let writer = MeetingMacCaptureWriterProbe(rejectCall: 0)
        let events = MeetingMacCaptureEventProbe()
        let tee = MeetingMacCaptureTeeProbe(writer: writer, sourceClock: MeetingCaptureSourceClock(context: clock.source(UUID())),
            event: { events.record($0) }, live: { _, _ in events.presented() })
        // 4 800 frames at 48 kHz are 0.1 s; nineteen packets stay below the two-second bound.
        for index in 0..<19 { tee.deliver(try nativeSample(frames: 4_800, startFrame: Int64(index) * 4_800)) }
        try require(events.snapshot.0 == [.transcriptCoverageIncomplete] && !tee.hasDeferredLiveTranscription,
            "transient timing loss is reported once and keeps live transcription")
        try require(writer.calls == 0 && events.snapshot.1 == 0, "an unproven packet reaches neither the file nor live text")
        try require(writer.skipped == 1, "a loss episode is counted once as dropped input of the saved recording")
        tee.deliver(try nativeSample(frames: 4_800, startFrame: 19 * 4_800))
        try require(events.snapshot.0 == [.transcriptCoverageIncomplete], "exactly two seconds of loss stay a per-packet loss")
        tee.deliver(try nativeSample(frames: 4_800, startFrame: 20 * 4_800))
        tee.deliver(try nativeSample(frames: 4_800, startFrame: 21 * 4_800))
        try require(events.snapshot.0 == [.transcriptCoverageIncomplete, .liveTranscriptionDeferred],
            "more than two seconds without a published packet defer live transcription once, and never stop the recording")
        try require(writer.skipped == 1, "a continuing episode is not counted again, also after live transcription was deferred")
        tee.closeForStop()
        tee.deliver(try nativeSample(frames: 4_800, startFrame: 22 * 4_800))
        try require(writer.skipped == 1, "a packet after Stop began is not part of the recording")
        print("Desktop source callback: untimed packets are dropped, counted, reported once and escalate only when sustained passed.")
    }

    /// The call-mode runtime learns of a VPIO tap or AVCapture component loss once per episode. It
    /// counts the lost input on the microphone writer and publishes the live receipt.
    /// Headset rates in packets the converter does not return at once: finish() returns the rest.
    static func testHeadsetPacketsKeepTheirTail() throws {
        for (rate, frames, packets) in [(16_000.0, 8_000, 3), (16_000, 4_800, 20), (24_000, 4_800, 20), (44_100, 4_800, 7)] {
            for target in [16_000.0, 48_000] {
                let converter = try MeetingCapturePCMConverter(targetSampleRate: target)
                var total = 0
                for packet in 0..<packets {
                    let start = CMTime(value: Int64(packet * frames), timescale: CMTimeScale(rate))
                    total += try converter.convert(pcm(frames: frames, sampleRate: rate), presentationTime: start)
                        .map(CMSampleBufferGetNumSamples) ?? 0
                    // A mute and the end of a call lose what the converter still keeps.
                    let kept = Double((packet + 1) * frames) / rate - Double(total) / target
                    try require(frames != 4_800 || kept < 0.1,
                                "\(kept) s kept after packet \(packet) of \(frames) at \(rate) Hz into \(target) Hz")
                }
                total += try converter.finish().map(CMSampleBufferGetNumSamples) ?? 0
                let expected = (Double(packets * frames) * target / rate).rounded()
                try require(abs(Double(total) - expected) <= 3,
                            "\(packets) packets of \(frames) at \(rate) Hz into \(target) Hz: \(total) of \(expected) samples")
            }
        }
    }

    static func testCallTimingLossCountsLostInput() throws {
        let writer = MeetingMacCaptureWriterProbe(rejectCall: 0)
        let events = MeetingMacCaptureEventProbe()
        let runtime = MeetingCallTimingLossProbe(writer: writer, event: { events.record($0) })
        runtime.report()
        try require(writer.skipped == 1 && writer.calls == 0, "a reported loss episode is counted on the microphone writer")
        try require(events.snapshot.0 == [.transcriptCoverageIncomplete], "the live receipt is published with it")
        print("Call-mode timing loss: the episode counts as lost input and keeps its live receipt passed.")
    }

    /// Capture timing loss reuses the shed meter: one report per loss episode, so a loss that a
    /// starting runtime could not forward does not hide a later one, and escalation only after
    /// more than two seconds withheld without a published packet.
    static func testTimingLossEpisodes() throws {
        var loss = MeetingLiveAudioShedMeter.timingLoss()
        try require(loss.shedUntimed(frames: 4_800, sampleRate: 48_000) == .started, "the first lost packet opens an episode")
        for _ in 0..<5 { try require(loss.shedUntimed(frames: 4_800, sampleRate: 48_000) == .continued, "one report per episode") }
        try require(loss.resume()?.frames == 28_800, "a published packet closes the episode with its exact loss")
        try require(loss.shedUntimed(frames: 4_800, sampleRate: 48_000) == .started, "a later loss is reported again")
        _ = loss.resume()
        var sustained = MeetingLiveAudioShedMeter.timingLoss()
        for index in 0..<20 {
            try require(sustained.shedUntimed(frames: 4_800, sampleRate: 48_000) == (index == 0 ? .started : .continued),
                        "two seconds of loss are still a per-packet loss")
        }
        guard case .exhausted(let episode) = sustained.shedUntimed(frames: 4_800, sampleRate: 48_000) else {
            throw NSError(domain: "ExpectedTimingLossEscalation", code: 1)
        }
        try require(episode.frames == 100_800, "only more than two seconds without a published packet escalate")
        var unmeasured = MeetingLiveAudioShedMeter.timingLoss()
        try require(unmeasured.shedUntimed(frames: 4_800, sampleRate: .nan) == .started, "an unreadable packet still counts")
        for _ in 0..<199 { _ = unmeasured.shedUntimed(frames: 0, sampleRate: 48_000) }
        guard case .exhausted = unmeasured.shedUntimed(frames: 0, sampleRate: 0) else {
            throw NSError(domain: "ExpectedUnmeasuredEscalation", code: 1)
        }
        var retired = MeetingLiveAudioShedMeter.timingLoss()
        let packet = try nativeSample(frames: 4_800, startFrame: 0)
        try require(retired.shedUntimed(packet, retired: (4_800, 48_000)) == .started && retired.open?.frames == 9_600,
                    "a predecessor retired with the dropped packet is charged as lost audio too")
        for _ in 0..<9 { _ = retired.shedUntimed(packet, retired: (4_800, 48_000)) }
        guard case .exhausted = retired.shedUntimed(packet, retired: (4_800, 48_000)) else {
            throw NSError(domain: "ExpectedRetiredEscalation", code: 1)
        }
        print("Capture timing loss: per-episode report, sustained escalation, unmeasured and retired packets passed.")
    }

    static func testDesktopDeferralKeepsSessionStopVisible() async throws {
        // A deferral after a refused writer enqueue used to set the same once-only flag as a
        // real session stop, so a later AVCaptureSession error was swallowed.
        let writer = MeetingMacCaptureWriterProbe(rejectCall: 1)
        let events = MeetingMacCaptureEventProbe()
        let tee = MeetingMacCaptureTeeProbe(writer: writer,
            event: { events.record($0) }, live: { _, _ in events.presented() })
        tee.deliver(try nativeSample(frames: 512, startFrame: 0))
        tee.deliver(try nativeSample(frames: 512, startFrame: 512))
        try require(events.snapshot.0 == [.liveTranscriptionDeferred], "the refused enqueue defers live transcription once")
        tee.sessionEvent(AVCaptureSession.runtimeErrorNotification)
        tee.sessionEvent(AVCaptureSession.didStopRunningNotification)
        try require(events.snapshot.0 == [.liveTranscriptionDeferred, .captureStoppedUnexpectedly],
            "a real session stop after a deferral is still reported, once")

        let stoppedFirst = MeetingMacCaptureEventProbe()
        let stoppedTee = MeetingMacCaptureTeeProbe(writer: MeetingMacCaptureWriterProbe(rejectCall: 2),
            event: { stoppedFirst.record($0) }, live: { _, _ in stoppedFirst.presented() })
        stoppedTee.sessionEvent(AVCaptureSession.wasInterruptedNotification)
        stoppedTee.deliver(try nativeSample(frames: 512, startFrame: 0))
        stoppedTee.deliver(try nativeSample(frames: 512, startFrame: 512))
        try require(stoppedFirst.snapshot.0 == [.captureStoppedUnexpectedly, .liveTranscriptionDeferred],
            "each flag guards only its own event")
        let closed = MeetingMacCaptureEventProbe()
        let closedTee = MeetingMacCaptureTeeProbe(writer: MeetingMacCaptureWriterProbe(rejectCall: 1),
            event: { closed.record($0) }, live: { _, _ in closed.presented() })
        closedTee.closeForStop()
        closedTee.sessionEvent(AVCaptureSession.didStopRunningNotification)
        try require(closed.snapshot.0.isEmpty, "a normal Stop reports no unexpected stop")
        print("Desktop source callback: deferral and session stop are reported independently passed.")
    }

    /// A native mono tap needs no sample-rate conversion or priming delay.
    static func testMatchingMonoPacketsAreReadyBeforeStop() throws {
        for target in [16_000.0, 48_000] {
            let converter = try MeetingCapturePCMConverter(targetSampleRate: target)
            let scale = CMTimeScale(target)
            let origin = CMTime(value: 37, timescale: 1)
            var offset: Int64 = 0
            for frames in [8_000, 1, 1024, 4_800, 77] {
                let buffer = pcm(frames: frames, sampleRate: target)
                defer { withExtendedLifetime(buffer) {} }
                guard let values = buffer.floatChannelData?[0] else { throw MeetingCapturePCMError.invalidBuffer }
                for frame in 0..<frames { values[frame] = Float(frame - 4) / Float(frames + 4) }
                let expected = origin + CMTime(value: offset, timescale: scale)
                // Harmless callback jitter must not change the continuous output timeline.
                let jitter = CMTime(value: offset == 0 ? 0 : 1, timescale: scale)
                let sample = try converter.convert(buffer, presentationTime: expected + jitter)
                try require(sample.map(CMSampleBufferGetNumSamples) == frames,
                            "same-rate packet must reach live recognition in full before Stop")
                guard let sample else {
                    throw MeetingCapturePCMError.invalidBuffer
                }
                try require(CMSampleBufferGetPresentationTimeStamp(sample) == expected, "same-rate timestamps stay contiguous")
                values[0] = .nan
                guard let copy = MeetingLiveSampleCopy.copy(sample) else { throw MeetingCapturePCMError.invalidBuffer }
                defer { withExtendedLifetime(copy) {} }
                guard copy.buffer.frameLength == frames, let samples = copy.buffer.floatChannelData?[0] else {
                    throw MeetingCapturePCMError.invalidBuffer
                }
                try require((0..<frames).allSatisfy { samples[$0] == Float($0 - 4) / Float(frames + 4) },
                            "same-rate PCM is exact and independent of the tap")
                offset += Int64(frames)
            }
            try require(try converter.finish() == nil, "no same-rate tail to flush")
            do {
                _ = try converter.convert(pcm(frames: 4, sampleRate: target), presentationTime: origin)
                throw MeetingCapturePCMError.invalidBuffer
            } catch MeetingCapturePCMError.timelineDiscontinuity {}
        }
    }

    static func main() async throws {
        try testMatchingMonoPacketsAreReadyBeforeStop()
        try await testSourceTimeline()
        try await testMultiTrackCaptureTee()
        try await testStreamingConsumerShedsAndRecovers()
        try await testCaptureTeeShedsLiveAudio()
        if ProcessInfo.processInfo.environment["PICHI_SOURCE_TIMELINE_TESTS_ONLY"] == "1" { return }
        try await testCaptureStopBoundary()
        try await testDesktopWriterRejection()
        try await testDesktopDeferralKeepsSessionStopVisible()
        try await testDesktopUntimedPacketsCostOnlyTheirOwnAudio()
        try await testCaptureBeforePreparation()

        let gate = MeetingPCMIntakeGate(maximumBytes: 16_000 * 4, maximumSeconds: 1)
        let reservation = gate.reserve(frames: 12_000, channels: 1, sampleRate: 16_000)!
        try require(gate.retainedBytes == 48_000, "gate must include accepted PCM")
        try require(gate.reserve(frames: 4_001, channels: 1, sampleRate: 16_000) == nil, "duration overflow must close capture")
        gate.release(reservation)
        try require(gate.retainedBytes == 0, "all reservations release")
        try require(gate.reserve(frames: 1, channels: 1, sampleRate: 16_000) == nil, "overload must not silently recover/drop")
        let invalid = MeetingPCMIntakeGate()
        try require(invalid.reserve(frames: Int.max, channels: 1, sampleRate: .nan) == nil, "malformed admission must be bounded")
        // The streaming tee keeps its gate open: a full gate refuses one packet and admits
        // again once half of both limits is free.
        let shedding = MeetingPCMIntakeGate(maximumBytes: 16_000 * 4, maximumSeconds: 1, closeOnRejection: false)
        let held = shedding.reserve(frames: 12_000, channels: 1, sampleRate: 16_000)!
        try require(shedding.reserve(frames: 4_001, channels: 1, sampleRate: 16_000) == nil && !shedding.isAtLowWater,
                    "a full shedding gate refuses a packet and stays above its low-water mark")
        shedding.release(held)
        try require(shedding.isAtLowWater && shedding.reserve(frames: 8_000, channels: 1, sampleRate: 16_000) != nil,
                    "a drained shedding gate admits later audio")
        try require(shedding.isAtLowWater && shedding.reserve(frames: 1, channels: 1, sampleRate: 16_000) != nil && !shedding.isAtLowWater,
                    "the low-water mark is half of the budget")
        try require(MeetingPCMIntakeGate.admits(frames: 1, channels: 8, sampleRate: 192_000)
                    && !MeetingPCMIntakeGate.admits(frames: 0, channels: 1, sampleRate: 16_000)
                    && !MeetingPCMIntakeGate.admits(frames: 65_537, channels: 1, sampleRate: 16_000)
                    && !MeetingPCMIntakeGate.admits(frames: 1, channels: 9, sampleRate: 16_000)
                    && !MeetingPCMIntakeGate.admits(frames: 1, channels: 1, sampleRate: .nan),
                    "a malformed packet is a contract violation, never overload")

        var meter = MeetingLiveAudioShedMeter(maximumEpisodeSeconds: 1)
        try require(!meter.isShedding && meter.resume() == nil, "no episode is open before the first shed packet")
        try require(meter.shed(frames: 8_000, sampleRate: 16_000) == .started
                    && meter.shed(frames: 24_000, sampleRate: 48_000) == .continued && meter.isShedding,
                    "an episode counts packets of any rate until its owner resumes, and the bound itself is allowed")
        let firstEpisode = meter.resume()
        try require(firstEpisode?.frames == 32_000 && abs((firstEpisode?.seconds ?? 0) - 1) < 0.000_001
                    && firstEpisode?.logFields == "shedFrames=32000 shedMs=1000" && !meter.isShedding,
                    "a closed episode reports exact frames and audio duration once")
        try require(meter.shed(frames: 16_000, sampleRate: 16_000) == .started, "a later overflow starts a new episode")
        guard case .exhausted(let exhausted) = meter.shed(frames: 1, sampleRate: 16_000) else {
            throw NSError(domain: "ExpectedExhaustedShed", code: 1)
        }
        try require(exhausted.frames == 16_001 && meter.episodes == 2 && meter.total.frames == 48_001,
                    "an episode above its bound is exhausted, and totals span every episode")
        var noAllowance = MeetingLiveAudioShedMeter(maximumEpisodeSeconds: 0)
        guard case .exhausted = noAllowance.shed(frames: 1, sampleRate: 16_000) else {
            throw NSError(domain: "ExpectedImmediateExhaustion", code: 1)
        }
        try testTimingLossEpisodes()
        try testCallTimingLossCountsLostInput()

        for interleaved in [false, true] {
            let original = pcm(frames: 1024, sampleRate: 48_000, channels: 2, interleaved: interleaved)
            let mono = try MeetingCapturePCMConverter.ownedMonoCopy(of: original)
            try require(mono.format.channelCount == 1 && abs(mono.floatChannelData![0][10] - 0.2) < 0.001, "stereo downmix")
            original.floatChannelData![0][10] = 0
            try require(abs(mono.floatChannelData![0][10] - 0.2) < 0.001, "tap PCM must be owned before tap reuse")
        }
        let nan = pcm(frames: 100)
        nan.floatChannelData![0][0] = .nan
        do { _ = try MeetingCapturePCMConverter.ownedMonoCopy(of: nan); throw NSError(domain: "ExpectedFiniteError", code: 1) }
        catch MeetingCapturePCMError.nonFiniteSample { }

        let converter = try MeetingCapturePCMConverter()
        var outputs: [CMSampleBuffer] = []
        var position = 0
        while position < 48_000 {
            let frames = min(1024, 48_000 - position)
            let owned = try MeetingCapturePCMConverter.ownedMonoCopy(of: pcm(frames: frames, sampleRate: 48_000, channels: 2))
            if let output = try converter.convert(owned, presentationTime: CMTime(value: 4_800_000 + Int64(position), timescale: 48_000)) { outputs.append(output) }
            position += frames
        }
        if let tail = try converter.finish() { outputs.append(tail) }
        let totalFrames = outputs.reduce(0) { $0 + CMSampleBufferGetNumSamples($1) }
        try require(abs(totalFrames - 16_000) <= 1, "one second 48k audio must produce one second 16k PCM, including resampling tail")
        try testHeadsetPacketsKeepTheirTail()
        var nextPTS = CMTime(seconds: 100, preferredTimescale: 16_000)
        for output in outputs {
            let contract = try MeetingPCMFormatContract(formatDescription: CMSampleBufferGetFormatDescription(output)!)
            try require(contract.sampleRate == 16_000 && contract.channelCount == 1, "shared PCM contract")
            try require(CMSampleBufferDataIsReady(output), "sample ready")
            try require(abs(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(output) - nextPTS)) < 1.0 / 16_000, "contiguous capture PTS")
            nextPTS = nextPTS + CMTime(value: Int64(CMSampleBufferGetNumSamples(output)), timescale: 16_000)
            let copy = MeetingLiveSampleCopy.copy(output)!
            let mid = Int(copy.buffer.frameLength) / 2
            try require(abs(copy.buffer.floatChannelData![0][mid] - 0.2) < 0.01, "converter preserves downmixed signal at \(mid): \(copy.buffer.floatChannelData![0][mid]), frames \(copy.buffer.frameLength)")
        }
        // The desktop tee preserves the writer's native PCM and converts only the bounded
        // consumer copy. Exercise raw stereo input rather than the iOS-owned mono tap path.
        for rate in [44_100, 48_000] {
            for interleaved in [false, true] {
                let nativeConverter = try MeetingCapturePCMConverter()
                var count = 0
                var expected = CMTime(seconds: 200, preferredTimescale: 16_000)
                var offset = 0
                func accept(_ output: CMSampleBuffer) throws {
                    let contract = try MeetingPCMFormatContract(formatDescription: CMSampleBufferGetFormatDescription(output)!)
                    try require(contract.sampleRate == 16_000 && contract.channelCount == 1,
                        "native-rate stereo tee must satisfy the strict consumer contract")
                    try require(abs(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(output) - expected)) < 1.0 / 16_000,
                        "native-rate tee keeps one continuous physical clock")
                    let frames = CMSampleBufferGetNumSamples(output)
                    count += frames
                    expected = expected + CMTime(value: Int64(frames), timescale: 16_000)
                    let copied = MeetingLiveSampleCopy.copy(output)!
                    try require((0..<Int(copied.buffer.frameLength)).allSatisfy { copied.buffer.floatChannelData![0][$0].isFinite },
                        "native-rate tee output remains finite")
                }
                while offset < rate {
                    let frames = min(1024, rate - offset)
                    let native = pcm(frames: frames, sampleRate: Double(rate), channels: 2, interleaved: interleaved)
                    if let output = try nativeConverter.convert(native,
                        presentationTime: CMTime(value: Int64(200 * rate + offset), timescale: CMTimeScale(rate))) {
                        try accept(output)
                    }
                    offset += frames
                }
                if let tail = try nativeConverter.finish() { try accept(tail) }
                try require(abs(count - 16_000) <= 1, "native-rate tee joins the complete one-second converter tail")
            }
        }
        let discontinuous = try MeetingCapturePCMConverter()
        _ = try discontinuous.convert(pcm(frames: 100), presentationTime: CMTime(seconds: 1, preferredTimescale: 16_000))
        do {
            _ = try discontinuous.convert(pcm(frames: 100), presentationTime: CMTime(seconds: 5, preferredTimescale: 16_000))
            throw NSError(domain: "ExpectedTimelineError", code: 1)
        } catch MeetingCapturePCMError.timelineDiscontinuity { }

        let probe = Probe()
        let consumer = try MeetingProcessingPipeline.makeMemoryAudioConsumer(chunkSeconds: 0.25, maximumPendingSeconds: 1,
            recognize: { samples, start in probe.begin(samples, at: start); return MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { _ in probe.checkpoint() }, failure: { _ in probe.failed() })
        try require(consumer.enqueue(try sample(frames: 4_000)), "accept first block")
        try require(consumer.enqueue(try sample(frames: 4_000, startFrame: 4_000)), "accept second block")
        try require(consumer.enqueue(try sample(frames: 1_000, startFrame: 8_000)), "accept finite tail")
        async let firstFinish: Void = consumer.finish()
        async let secondFinish: Void = consumer.finish()
        try await firstFinish
        try await secondFinish
        let normal = probe.snapshot
        try require(normal.0.map(\.1) == [4000, 4000, 1000], "finish joins every accepted frame exactly once")
        try require(normal.0.map(\.0) == [0, 0.25, 0.5], "chunk start timestamps")
        try require(normal.1 == 3 && normal.2 == 0 && normal.3 == 1, "serial recognition and checkpoint ownership")
        try require(!consumer.enqueue(try sample(frames: 1, startFrame: 9_000)), "finish closes intake")

        let initialProbe = Probe()
        let initial = try MeetingProcessingPipeline.makeMemoryAudioConsumer(chunkSeconds: 0.5, maximumPendingSeconds: 1,
            initialChunkSeconds: 0.25,
            recognize: { samples, start in initialProbe.begin(samples, at: start); return MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { _ in initialProbe.checkpoint() }, failure: { _ in initialProbe.failed() })
        for start in stride(from: 0, to: 12_000, by: 4_000) {
            try require(initial.enqueue(try sample(frames: 4_000, startFrame: Int64(start))), "bounded startup PCM accepted")
        }
        try await initial.finish()
        try require(initialProbe.snapshot.0.map(\.1) == [4_000, 8_000], "only the initial window uses the shorter startup cadence")
        try require(initialProbe.snapshot.0.map(\.0) == [0, 0.25], "startup transition preserves complete contiguous media time")

        // A full budget sheds later audio instead of ending live transcription. The recognizer
        // drains to the low-water mark, then audio after the gap is transcribed again.
        let latch = Latch()
        let overloadedProbe = Probe()
        let diagnostics = DiagnosticProbe()
        let coverage = CoverageProbe()
        let overloaded = try MeetingProcessingPipeline.makeMemoryAudioConsumer(chunkSeconds: 0.25, maximumPendingSeconds: 0.5,
            recognize: { samples, start in overloadedProbe.begin(samples, at: start); await latch.wait(); return MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { batch in coverage.checkpointed(batch); overloadedProbe.checkpoint() },
            finalize: { MeetingPCMTranscriptBatch(segments: ["joined tail"], speakers: []) },
            diagnostic: { diagnostics.record($0) }, liveCoverageLost: { coverage.coverageLost() },
            failure: { _ in overloadedProbe.failed() })
        try require(overloaded.admit(try sample(frames: 4_000)) == .accepted, "first in-flight batch")
        for _ in 0..<1000 { if await latch.entered { break }; await Task.yield() }
        try require(await latch.entered, "worker started")
        try require(overloaded.admit(try sample(frames: 4_000, startFrame: 4_000)) == .accepted, "queued batch counted")
        try require(overloaded.admit(try sample(frames: 1, startFrame: 8_000)) == .shed,
                    "in-flight PCM counts in the budget, and one frame above it is shed without ending intake")
        try require(overloaded.enqueue(try sample(frames: 3_999, startFrame: 8_001)), "a shed packet is not a terminal rejection")
        try require(coverage.snapshot.lost == 1 && overloaded.rejectionReason == nil,
                    "the first shed packet reports incomplete live coverage once and keeps capture healthy")
        await latch.release()
        let drained = ProcessInfo.processInfo.systemUptime + 5
        while overloadedProbe.snapshot.1 < 2, ProcessInfo.processInfo.systemUptime < drained { try await Task.sleep(for: .milliseconds(1)) }
        try require(overloadedProbe.snapshot.1 == 2, "the worker drains every admitted window while later audio is shed")
        try require(overloaded.admit(try sample(frames: 4_000, startFrame: 12_000)) == .accepted,
                    "admission resumes at the low-water mark")
        try await overloaded.finish()
        try require(overloadedProbe.snapshot.0.map(\.1) == [4_000, 4_000, 4_000] && overloadedProbe.snapshot.0.map(\.0) == [0, 0.25, 0.75],
                    "audio after the shed interval is transcribed at its own admitted offset")
        try require(overloadedProbe.snapshot.2 == 0 && coverage.snapshot.lost == 1, "a recovered overload is not a failure")
        let overloadLines = diagnostics.snapshot.filter { $0.hasPrefix("overload ") }
        try require(overloadLines.count == 2 && overloadLines[0].contains("state=shedding") && overloadLines[0].contains("pendingFrames=8000")
                    && overloadLines[0].contains("budgetFrames=8000") && overloadLines[0].contains("resumeAtFrames=4000"),
                    "the start of an episode logs the saturated budget and its resume mark")
        try require(overloadLines[1].contains("state=recovered") && overloadLines[1].contains("shedFrames=4000 shedMs=250"),
                    "one episode is reported once with its exact frames and duration")
        try require(coverage.snapshot.completeness.last == false && coverage.snapshot.completeness.dropLast().allSatisfy { $0 },
                    "the joined tail of a transcript with shed audio is not labelled complete")

        // A worker that never recovers still ends live transcription: the shed bound is finite.
        let stalledLatch = Latch()
        let stalledProbe = Probe()
        let stalledDiagnostics = DiagnosticProbe()
        let stalled = try MeetingProcessingPipeline.makeMemoryAudioConsumer(chunkSeconds: 0.25, maximumPendingSeconds: 0.5,
            maximumShedSeconds: 0.5,
            recognize: { samples, start in stalledProbe.begin(samples, at: start); await stalledLatch.wait(); return MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { _ in stalledProbe.checkpoint() }, diagnostic: { stalledDiagnostics.record($0) }, failure: { _ in stalledProbe.failed() })
        try require(stalled.enqueue(try sample(frames: 4_000)), "stalled worker owns its first window")
        try await awaitEntered(stalledLatch, "stalled worker started")
        try require(stalled.enqueue(try sample(frames: 4_000, startFrame: 4_000)), "stalled budget fills")
        try require(stalled.admit(try sample(frames: 4_000, startFrame: 8_000)) == .shed
                    && stalled.admit(try sample(frames: 4_000, startFrame: 12_000)) == .shed,
                    "audio up to the shed bound is withheld while the worker may still recover")
        try require(stalled.admit(try sample(frames: 1, startFrame: 16_000)) == .rejected,
                    "one frame above the shed bound ends live transcription")
        let finishing = Task { try await stalled.finish() }
        for _ in 0..<50 { await Task.yield() }
        await stalledLatch.release()
        do { try await finishing.value; throw NSError(domain: "ExpectedOverload", code: 1) }
        catch MeetingMemoryAudioError.overload { }
        try require(stalledProbe.snapshot.1 == 0 && stalledProbe.snapshot.2 == 1, "cancelled inference cannot publish unsaved partial output, one failure")
        try require(stalledDiagnostics.snapshot.count == 2 && stalledDiagnostics.snapshot[0].contains("state=shedding"),
                    "one episode start and one terminal diagnostic for a worker that never recovered")
        try require(stalledDiagnostics.snapshot[1].contains("errorKind=overload")
                    && stalledDiagnostics.snapshot[1].contains("pendingFrames=8000")
                    && stalledDiagnostics.snapshot[1].contains("budgetFrames=8000")
                    && stalledDiagnostics.snapshot[1].contains("shedFrames=8001 shedMs=500"),
                    "log the saturated budget and the exhausted episode before discarding pending PCM")
        try require(stalled.rejectionReason == MeetingMemoryAudioError.overload.localizedDescription,
                    "capture must distinguish a saturated audio queue from unavailable RAM")
        for invalidBound in [Double.nan, -1, 3_601] {
            do {
                _ = try MeetingProcessingPipeline.makeMemoryAudioConsumer(maximumShedSeconds: invalidBound,
                    recognize: { _, _ in .init(segments: [], speakers: []) }, checkpoint: { _ in }, failure: { _ in })
                throw NSError(domain: "ExpectedShedBudgetError", code: 1)
            } catch MeetingMemoryAudioError.invalidBudget { }
        }

        let failureProbe = Probe()
        let failureDiagnostics = DiagnosticProbe()
        let checkpointFailure = try MeetingProcessingPipeline.makeMemoryAudioConsumer(chunkSeconds: 0.25, maximumPendingSeconds: 1,
            recognize: { _, _ in MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { _ in throw NSError(domain: "CheckpointFailure", code: 42,
                userInfo: [NSLocalizedDescriptionKey: "Synthetic sensitive transcript fragment"]) },
            diagnostic: { failureDiagnostics.record($0) }, failure: { _ in failureProbe.failed() })
        _ = checkpointFailure.enqueue(try sample(frames: 4_000))
        do { try await checkpointFailure.finish(); throw NSError(domain: "ExpectedCheckpointError", code: 1) }
        catch let error as NSError where error.domain == "CheckpointFailure" { }
        try require(!failureDiagnostics.snapshot.isEmpty, "failed checkpoints must have a bounded diagnostic")
        try require(failureDiagnostics.snapshot.allSatisfy { !$0.contains("sensitive transcript") && !$0.contains("CheckpointFailure") },
                    "provider and checkpoint error contents must never enter support logs")
        try require(failureProbe.snapshot.2 == 1, "checkpoint failure closes strict intake")
        try require(checkpointFailure.rejectionReason == nil, "untrusted checkpoint payloads never become capture errors")
        let cancelLatch = Latch()
        let cancelProbe = Probe()
        let joined = try MeetingProcessingPipeline.makeMemoryAudioConsumer(chunkSeconds: 0.25, maximumPendingSeconds: 1,
            recognize: { samples, start in cancelProbe.begin(samples, at: start); await cancelLatch.wait(); return MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { _ in cancelProbe.checkpoint() }, failure: { _ in cancelProbe.failed() })
        _ = joined.enqueue(try sample(frames: 4_000))
        for _ in 0..<1000 { if await cancelLatch.entered { break }; await Task.yield() }
        try require(await cancelLatch.entered, "inference owns its PCM")
        let cancelledFinish = Task { try await joined.finish() }
        cancelledFinish.cancel()
        for _ in 0..<50 { await Task.yield() }
        try require(cancelProbe.snapshot.1 == 0, "cancelled caller cannot publish or abandon in-flight PCM")
        await cancelLatch.release()
        try await cancelledFinish.value
        try require(cancelProbe.snapshot.1 == 1 && cancelProbe.snapshot.2 == 0, "cancelled finish caller still joins owned recognition/checkpoint")

        let finalizerProbe = FinalizerProbe()
        let finalizerLatch = Latch()
        let finalizing = try MeetingProcessingPipeline.makeMemoryAudioConsumer(
            recognize: { _, _ in MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { batch in await finalizerProbe.saved(batch.segments) },
            finalize: {
                await finalizerProbe.started()
                await finalizerLatch.wait()
                return MeetingPCMTranscriptBatch(segments: ["safe pending privacy tail"], speakers: [])
            }, failure: { _ in })
        let firstFinalizing = Task { try await finalizing.finish() }
        for _ in 0..<1000 { if await finalizerLatch.entered { break }; await Task.yield() }
        firstFinalizing.cancel()
        let secondFinalizing = Task { try await finalizing.finish() }
        try require(await finalizerProbe.count == 1, "concurrent finish callers share one privacy finalization")
        try require(await finalizerProbe.checkpoints.isEmpty, "cancelled caller does not abandon or prematurely persist privacy tail")
        await finalizerLatch.release()
        try await firstFinalizing.value
        try await secondFinalizing.value
        try require(await finalizerProbe.checkpoints == [["safe pending privacy tail"]], "pending redacted tail checkpoints exactly once")

        let wrongFormatProbe = Probe()
        let wrongFormat = try MeetingProcessingPipeline.makeMemoryAudioConsumer(chunkSeconds: 0.25, maximumPendingSeconds: 1,
            recognize: { _, _ in MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { _ in }, failure: { _ in wrongFormatProbe.failed() })
        let badPCM = try sample(frames: 100)
        var badDescription: CMAudioFormatDescription?
        let stereo = pcm(frames: 100, channels: 2)
        _ = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: stereo.format.streamDescription,
                                           layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                           extensions: nil, formatDescriptionOut: &badDescription)
        var malformed: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 16_000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        _ = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: CMSampleBufferGetDataBuffer(badPCM),
                                 dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: badDescription,
                                 sampleCount: 100, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                 sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &malformed)
        try require(malformed != nil, "wrong-format fixture constructed")
        try require(!wrongFormat.enqueue(malformed!), "strict consumer rejects stereo metadata without attempting ASR")
        do { try await wrongFormat.finish(); throw NSError(domain: "ExpectedInvalidPCM", code: 1) }
        catch MeetingMemoryAudioError.invalidPCM { }
        try require(wrongFormatProbe.snapshot.2 == 1, "malformed PCM emits one terminal event")
        try await progressiveTransport()
        try await successorWhileRecognizingFullWindow()
        try await stopDuringProgressiveRecognition()
        try await stopWithoutBorrowablePCM()
        try await pauseEndpointTransport()
        try await fractionalSourceClockTransport()
        try await postCheckpointWindowFeedback()
        try await checkpointReleasesPCM()
        try await longMeetingTransport()
        try await archivedRecordingSurvivesSlowLiveSpeech()
        print("Meeting PCM transport: admission, conversion, ownership, timeline, bounded inference, overload, joined finish and checkpoint failure passed.")
    }

    static func testCaptureBeforePreparation() async throws {
        let preparation = Latch(), probe = LongRunProbe(), finishProbe = ProgressiveProbe()
        let controller = MeetingStreamingPCMController.deferred { body in
            await preparation.wait()
            try await body(StartupPrepared(probe: probe))
        }
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 1, maximumPendingSeconds: 2, initialPreviewSeconds: 0.25, previewIntervalSeconds: 0.25,
            recognize: { window, offset in try await controller.recognize(window: window, offset: offset).batch },
            checkpoint: { _ in probe.checkpointed() },
            finalize: { try await controller.finishStreaming().batch },
            failure: { _ in probe.failed() })
        try require(consumer.enqueue(try sample(frames: 4_000)), "Microphone PCM is admitted before either native model is ready")
        try await awaitEntered(preparation, "First PCM window starts the deferred preparation owner")
        for start in stride(from: 4_000, to: 24_000, by: 4_000) {
            try require(consumer.enqueue(try sample(frames: 4_000, startFrame: Int64(start))),
                        "Initial and subsequent microphone samples stay inside the existing bounded queue")
        }
        let finishing = Task { try await consumer.finish(); finishProbe.didFinish() }
        for _ in 0..<50 { await Task.yield() }
        try require(probe.snapshot.frames == 0 && !finishProbe.snapshot.5,
                    "Early Stop retains all accepted PCM and joins pending native preparation")
        await preparation.release()
        try await finishing.value
        try require(probe.snapshot.frames == 24_000 && probe.snapshot.windows == 2
                    && probe.snapshot.contiguous && !probe.snapshot.rejected,
                    "Every sample accepted during preparation is transcribed exactly once after readiness")

        let slowPreparation = Latch(), boundedProbe = LongRunProbe(), boundedFinish = ProgressiveProbe()
        let boundedController = MeetingStreamingPCMController.deferred { body in
            await slowPreparation.wait()
            try await body(StartupPrepared(probe: boundedProbe))
        }
        let bounded = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 0.5, maximumPendingSeconds: 0.5, initialPreviewSeconds: 0.25, previewIntervalSeconds: 0.25,
            recognize: { window, offset in try await boundedController.recognize(window: window, offset: offset).batch },
            checkpoint: { _ in boundedProbe.checkpointed() }, failure: { _ in boundedProbe.failed() })
        try require(bounded.enqueue(try sample(frames: 4_000)), "Initial preparation sample is inside budget")
        try await awaitEntered(slowPreparation, "Slow native preparation is owned")
        try require(bounded.enqueue(try sample(frames: 4_000, startFrame: 4_000)), "Exact preparation PCM budget remains accepted")
        try require(bounded.admit(try sample(frames: 1, startFrame: 8_000)) == .shed,
                    "Preparation does not create an unbounded second queue: audio above the budget is shed")
        let closed = Task { try await bounded.finish(); boundedFinish.didFinish() }
        for _ in 0..<50 { await Task.yield() }
        try require(!boundedFinish.snapshot.5, "Stop during a shed episode still joins pending native preparation")
        await slowPreparation.release()
        try await closed.value
        try require(boundedProbe.snapshot.frames == 8_000 && boundedProbe.snapshot.windows == 1 && !boundedProbe.snapshot.rejected,
                    "Slow preparation keeps exactly its budget and transcribes every admitted sample once")
        await boundedController.cancelAndWait()
    }

    private static func awaitEntered(_ latch: Latch, _ detail: String) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await latch.entered { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        try require(false, detail)
    }

    private static func awaitCheckpoints(_ probe: ProgressiveProbe, count: Int, _ detail: String) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if probe.snapshot.2 == count { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        try require(false, detail)
    }

    static func checkpointReleasesPCM() async throws {
        let saving = Latch()
        let probe = Probe()
        let consumer = try MeetingProcessingPipeline.makeMemoryAudioConsumer(
            chunkSeconds: 0.25, maximumPendingSeconds: 0.5,
            recognize: { samples, start in
                probe.begin(samples, at: start)
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in await saving.wait(); probe.checkpoint() }, failure: { _ in probe.failed() })
        try require(consumer.enqueue(try sample(frames: 4_000)), "checkpoint fixture accepts initial audio")
        try await awaitEntered(saving, "checkpoint is holding text only")
        try require(consumer.enqueue(try sample(frames: 4_000, startFrame: 4_000)), "queue accepts audio during durable save")
        try require(consumer.enqueue(try sample(frames: 4_000, startFrame: 8_000)), "consumed PCM no longer consumes queue credit during IO")
        try require(probe.snapshot.0.count == 1, "save remains serialized with the next inference")
        await saving.release()
        try await consumer.finish()
        try require(probe.snapshot.1 == 3 && probe.snapshot.2 == 0, "save delay preserves every accepted frame without parallel inference")

        // A late native operation may briefly outlast its 12-second input. The reserve is
        // constant, and remains a hard stop if work never makes progress.
        let native = Latch()
        let burst = Probe()
        let buffered = try MeetingProcessingPipeline.makeMemoryAudioConsumer(
            recognize: { samples, start in
                burst.begin(samples, at: start); await native.wait()
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in burst.checkpoint() }, failure: { _ in burst.failed() })
        for start in stride(from: 0, to: 480_000, by: 48_000) {
            try require(buffered.enqueue(try sample(frames: 48_000, startFrame: Int64(start))), "a transient 30-second native stall fits the fixed burst reserve")
        }
        try await awaitEntered(native, "burst inference started")
        await native.release()
        try await buffered.finish()
        try require(burst.snapshot.0.reduce(0) { $0 + $1.1 } == 480_000 && burst.snapshot.2 == 0,
                    "burst catch-up must preserve all PCM")
    }

    static func archivedRecordingSurvivesSlowLiveSpeech() async throws {
        let native = Latch()
        let probe = Probe()
        let diagnostics = DiagnosticProbe()
        let live = try MeetingProcessingPipeline.makeMemoryAudioConsumer(maximumPendingSeconds: 24,
            recognize: { samples, start in
                probe.begin(samples, at: start); await native.wait()
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in probe.checkpoint() }, diagnostic: { diagnostics.record($0) }, failure: { _ in probe.failed() })
        let archive = MeetingMemoryAudioArchive()
        let recording = MeetingArchivedMemoryAudioConsumer(archive: archive, speech: live)
        for start in stride(from: 0, to: 192_000, by: 48_000) {
            try require(recording.enqueue(try sample(frames: 48_000, startFrame: Int64(start))), "RAM recording accepts startup audio")
        }
        try await awaitEntered(native, "synthetic slow live recognizer owns a window")
        try require(!recording.requiresSpeechReplay, "a recognizer inside its budget needs no replay")
        for start in stride(from: 192_000, to: 1_440_000, by: 48_000) {
            try require(recording.enqueue(try sample(frames: 48_000, startFrame: Int64(start))), "recording continues when live speech falls behind")
        }
        try require(recording.requiresSpeechReplay && recording.rejectionReason == nil,
                    "live overload requests post-stop speech replay without rejecting capture")
        try require(archive.totalSampleCount == 1_440_000, "all ninety seconds remain in the authoritative archive")
        await native.release()
        let drained = ProcessInfo.processInfo.systemUptime + 5
        while probe.snapshot.1 < 2, ProcessInfo.processInfo.systemUptime < drained { try await Task.sleep(for: .milliseconds(1)) }
        for start in stride(from: 1_440_000, to: 1_632_000, by: 48_000) {
            try require(recording.enqueue(try sample(frames: 48_000, startFrame: Int64(start))), "recording continues after the recognizer caught up")
        }
        try await recording.finish()
        try require(probe.snapshot.0.map(\.1) == [192_000, 192_000, 192_000] && probe.snapshot.0.map(\.0) == [0, 12, 90],
                    "the live recognizer skips the shed interval and transcribes later audio on the archive clock")
        try require(probe.snapshot.2 == 0 && recording.requiresSpeechReplay && archive.totalSampleCount == 1_632_000,
                    "finish joins a recovered recognizer and retains the complete replay requirement")
        let recovered = diagnostics.snapshot.filter { $0.contains("state=recovered") }
        try require(recovered.count == 1 && recovered[0].contains("shedFrames=1056000 shedMs=66000"),
                    "sixty-six shed seconds are one counted episode")
    }

    static func longMeetingTransport() async throws {
        let probe = LongRunProbe()
        let consumer = try MeetingProcessingPipeline.makeMemoryAudioConsumer(
            chunkSeconds: 20,
            recognize: { samples, start in
                probe.recognized(samples.count, start: start)
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in probe.checkpointed() }, failure: { _ in probe.failed() })
        let prototype = try sample(frames: 16_000)
        let totalFrames = 8 * 60 * 60 * 16_000
        var position = 0
        for window in 0..<1_440 {
            for _ in 0..<20 {
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 16_000),
                    presentationTimeStamp: CMTime(value: 1_600_000 + Int64(position), timescale: 16_000),
                    decodeTimeStamp: .invalid)
                var copy: CMSampleBuffer?
                let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                    sampleBuffer: prototype, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                    sampleBufferOut: &copy)
                try require(status == noErr && copy != nil, "stress PCM timing copy")
                try require(consumer.enqueue(copy!), "eight-hour transport accepts contiguous PCM")
                position += 16_000
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while probe.snapshot.saved <= window && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            try require(probe.snapshot.saved == window + 1, "each stress window checkpoints before continuing")
        }
        try await consumer.finish()
        let result = probe.snapshot
        try require(result.frames == totalFrames && result.windows == 1_440 && result.saved == 1_440,
                    "eight simulated hours are consumed and checkpointed exactly once")
        try require(!result.rejected && result.contiguous, "duration does not grow the audio queue or change its timeline")
        print("Eight-hour accelerated transport: 460800000 frames, 1440 twenty-second windows, no discarded audio or queue overflow. This is synthetic transport, not an eight-hour model/device run.")
    }

    static func progressiveTransport() async throws {
        // The initial preview and subsequent coalesced updates belong to ONE attribution window.
        let probe = ProgressiveProbe()
        let first = Latch()
        let second = Latch()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            recognize: { window, start in
                probe.begin(start)
                var prefix: [Float] = []
                while let update = try await window.next() {
                    // No samples survive this callback. The accumulator is changed only after the
                    // prior mock inference has joined, matching the native inference contract.
                    prefix.append(contentsOf: update.samples)
                    try require(prefix.count == update.totalFrames, "progressive delta frame accounting")
                    try require(prefix.allSatisfy { abs($0 - 0.8) < 0.001 }, "immutable prefix survives subsequent microphone callbacks")
                    probe.record(update, start: start)
                    if start == 0 && update.totalFrames == 48_000 { await first.wait() }
                    if start == 0 && update.totalFrames == 144_000 { await second.wait() }
                }
                probe.didReturn()
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in probe.checkpoint() }, failure: { _ in probe.failed() })
        try require(consumer.enqueue(try sample(frames: 48_000)), "first three-second preview accepted")
        try await awaitEntered(first, "progressive worker begins before twelve-second seal")
        try require(probe.snapshot.1 == [0] && probe.snapshot.2 == 0, "open attribution window has one worker and no early checkpoint")
        for start in [48_000, 96_000] {
            try require(consumer.enqueue(try sample(frames: 48_000, startFrame: Int64(start))), "pending deltas accepted while inference owns prefix")
        }
        await first.release()
        try await awaitEntered(second, "ready worker coalesces all six available seconds")
        try require(probe.snapshot.0.map(\.delta) == [48_000, 96_000], "coalescing uses deltas, not repeated whole-prefix copies")
        // One microphone callback crosses the attribution boundary, leaving a finite half-second
        // next-window tail. Finish starts that next window even below the preview threshold.
        try require(consumer.enqueue(try sample(frames: 56_000, startFrame: 144_000)), "cross-window PCM seals twelve seconds and preserves finite next-window tail")
        let finish = Task { try await consumer.finish(); probe.didFinish() }
        finish.cancel()
        for _ in 0..<50 { await Task.yield() }
        try require(!probe.snapshot.5, "cancelled finish caller still joins the progressive inference")
        await second.release()
        try await finish.value
        let snapshot = probe.snapshot
        try require(snapshot.1 == [0, 12] && snapshot.2 == 2 && snapshot.3 == 0 && snapshot.4 == 2,
                    "one final checkpoint per attribution window, serial ownership and exact media offsets")
        try require(snapshot.0.last == .init(start: 12, delta: 8_000, total: 8_000, final: true), "stop below three seconds seals every accepted frame")
        let firstWindow = snapshot.0.filter { $0.start == 0 }
        try require(firstWindow.map(\.delta).reduce(0, +) == 192_000 && firstWindow.last?.final == true,
                    "growing three-to-twelve window forwards all frames exactly once")
        try require(firstWindow.map(\.total).prefix(2) == [48_000, 144_000], "total frames describe attribution window, not inference delta")

        // Finishing a prefix already delivered to inference must provide an empty final marker.
        let emptyProbe = ProgressiveProbe()
        let emptyLatch = Latch()
        let emptyFinal = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            recognize: { window, start in
                emptyProbe.begin(start)
                let initial = try await window.next()!
                emptyProbe.record(initial, start: start)
                await emptyLatch.wait()
                let final = try await window.next()!
                emptyProbe.record(final, start: start)
                try require(final.samples.isEmpty && final.totalFrames == 48_000 && final.isFinal, "final empty update preserves previously decoded prefix")
                try require(try await window.next() == nil, "next after final is nil")
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in emptyProbe.checkpoint() }, failure: { _ in emptyProbe.failed() })
        _ = emptyFinal.enqueue(try sample(frames: 48_000))
        try await awaitEntered(emptyLatch, "empty final fixture owns initial prefix")
        let emptyFinish = Task { try await emptyFinal.finish() }
        // finish closes synchronously once its task enters. New PCM must be rejected before releasing inference.
        for _ in 0..<50 { await Task.yield() }
        await emptyLatch.release()
        try await emptyFinish.value
        try require(emptyProbe.snapshot.2 == 1 && emptyProbe.snapshot.3 == 0, "empty seal checkpoints exactly once")

        // Accepted PCM includes in-flight accumulator, pending deltas and the queued next window.
        let overload = ProgressiveProbe()
        let overloadLatch = Latch()
        let overloadDiagnostic = DiagnosticProbe()
        let bounded = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            maximumPendingSeconds: 24, maximumShedSeconds: 0,
            recognize: { window, start in
                overload.begin(start)
                if let update = try await window.next() { overload.record(update, start: start) }
                await overloadLatch.wait()
                _ = try await window.next()
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in overload.checkpoint() }, diagnostic: { overloadDiagnostic.record($0) }, failure: { _ in overload.failed() })
        _ = bounded.enqueue(try sample(frames: 48_000))
        try await awaitEntered(overloadLatch, "budget fixture owns initial accumulator")
        for start in stride(from: 48_000, to: 384_000, by: 48_000) {
            try require(bounded.enqueue(try sample(frames: 48_000, startFrame: Int64(start))), "exact twenty-four second budget remains accepted")
        }
        try require(!bounded.enqueue(try sample(frames: 1, startFrame: 384_000)), "without a shed allowance one frame above twenty-four seconds terminates intake")
        let overloadFinish = Task { try await bounded.finish(); overload.didFinish() }
        for _ in 0..<50 { await Task.yield() }
        try require(!overload.snapshot.5, "failure must join active inference before finish returns")
        await overloadLatch.release()
        do { try await overloadFinish.value; throw NSError(domain: "ExpectedProgressiveOverload", code: 1) }
        catch MeetingMemoryAudioError.overload { }
        try require(overload.snapshot.1.count == 1 && overload.snapshot.2 == 0 && overload.snapshot.3 == 1,
                    "overflow cancels queued windows and cannot publish cancelled prefix")
        try require(overloadDiagnostic.snapshot.count == 1
                    && overloadDiagnostic.snapshot[0].contains("pendingFrames=384000")
                    && overloadDiagnostic.snapshot[0].contains("budgetFrames=384000"), "progressive transport keeps original total PCM budget")

        // A terminal microphone error wakes next() once and finish joins the recognizer cleanup.
        let waiting = ProgressiveProbe()
        let aboutToWait = Latch()
        let cleanup = Latch()
        let waitingConsumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            recognize: { window, start in
                waiting.begin(start)
                _ = try await window.next()
                await aboutToWait.wait()
                do { _ = try await window.next(); throw NSError(domain: "ExpectedWaitFailure", code: 1) }
                catch {
                    waiting.didReturn()
                    await cleanup.wait()
                    throw error
                }
            }, checkpoint: { _ in waiting.checkpoint() }, failure: { _ in waiting.failed() })
        _ = waitingConsumer.enqueue(try sample(frames: 48_000))
        try await awaitEntered(aboutToWait, "first prefix before wait")
        await aboutToWait.release()
        for _ in 0..<50 { await Task.yield() }
        try require(!waitingConsumer.enqueue(try sample(frames: 1, startFrame: 48_002)), "timeline failure wakes a pending progressive next")
        try await awaitEntered(cleanup, "cancelled progressive waiter enters joined cleanup")
        let waitingFinish = Task { try await waitingConsumer.finish(); waiting.didFinish() }
        for _ in 0..<50 { await Task.yield() }
        try require(!waiting.snapshot.5 && waiting.snapshot.4 == 1 && waiting.snapshot.3 == 1,
                    "terminal failure wakes waiter exactly once without abandoning cleanup")
        await cleanup.release()
        do { try await waitingFinish.value; throw NSError(domain: "ExpectedProgressiveTimelineFailure", code: 1) }
        catch MeetingMemoryAudioError.timelineDiscontinuity { }
        try require(waiting.snapshot.2 == 0, "cancelled window cannot checkpoint")

        // Provider cancellation of next closes its window and propagates through the same failure path.
        let cancelled = ProgressiveProbe()
        let cancelWait = Latch()
        let cancelConsumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            recognize: { window, _ in
                _ = try await window.next()
                let pending = Task { await cancelWait.wait(); return try await window.next() }
                try await awaitEntered(cancelWait, "nested waiter owns window")
                await cancelWait.release()
                pending.cancel()
                _ = try await pending.value
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in cancelled.checkpoint() }, failure: { _ in cancelled.failed() })
        _ = cancelConsumer.enqueue(try sample(frames: 48_000))
        // Wait for cancellation to finish before finish could seal the window successfully.
        let cancellationDeadline = ProcessInfo.processInfo.systemUptime + 5
        while cancelled.snapshot.3 == 0 && ProcessInfo.processInfo.systemUptime < cancellationDeadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        try require(cancelled.snapshot.3 == 1, "next cancellation propagates one terminal failure")
        do { try await cancelConsumer.finish(); throw NSError(domain: "ExpectedProgressiveCancellation", code: 1) }
        catch is CancellationError { }
        try require(cancelled.snapshot.2 == 0, "next cancellation never persists unsealed prefix")

        let shortProbe = ProgressiveProbe()
        let shortFinalize = FinalizerProbe()
        let finalizeLatch = Latch()
        let short = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            recognize: { window, start in
                shortProbe.begin(start)
                while let update = try await window.next() { shortProbe.record(update, start: start) }
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { batch in shortProbe.checkpoint(); await shortFinalize.saved(batch.segments) },
            finalize: {
                await shortFinalize.started()
                await finalizeLatch.wait()
                return MeetingPCMTranscriptBatch(segments: ["safe final privacy tail"], speakers: [])
            }, failure: { _ in shortProbe.failed() })
        try require(short.enqueue(try sample(frames: 24_001)), "first short window is accepted before preview threshold")
        try require(shortProbe.snapshot.1.isEmpty, "no worker before initial preview threshold")
        let shortFinish = Task { try await short.finish() }
        try await awaitEntered(finalizeLatch, "short tail finishes before privacy finalizer")
        shortFinish.cancel()
        let repeatedShortFinish = Task { try await short.finish() }
        try require(shortProbe.snapshot.0 == [.init(start: 0, delta: 24_001, total: 24_001, final: true)], "stop before initial preview transfers exact finite frame count")
        try require(await shortFinalize.count == 1, "progressive finish shares one privacy finalizer")
        await finalizeLatch.release()
        try await shortFinish.value
        try await repeatedShortFinish.value
        try require(await shortFinalize.checkpoints == [[], ["safe final privacy tail"]], "progressive finalization joins and publishes protected tail once")

        let early = ProgressiveProbe()
        let earlyConsumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            recognize: { _, _ in MeetingPCMTranscriptBatch(segments: [], speakers: []) },
            checkpoint: { _ in early.checkpoint() }, failure: { _ in early.failed() })
        _ = earlyConsumer.enqueue(try sample(frames: 48_000))
        do { try await earlyConsumer.finish(); throw NSError(domain: "ExpectedUnconsumedWindow", code: 1) }
        catch MeetingMemoryAudioError.invalidPCM { }
        try require(early.snapshot.2 == 0 && early.snapshot.3 == 1, "provider cannot retire a window before consuming its final update")

        let failedCheckpoint = ProgressiveProbe()
        let checkpointConsumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            recognize: { window, _ in
                while let _ = try await window.next() { }
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in throw NSError(domain: "SyntheticProgressiveCheckpointFailure", code: 1) },
            failure: { _ in failedCheckpoint.failed() })
        _ = checkpointConsumer.enqueue(try sample(frames: 16_000))
        do { try await checkpointConsumer.finish(); throw NSError(domain: "ExpectedProgressiveCheckpointFailure", code: 1) }
        catch let error as NSError where error.domain == "SyntheticProgressiveCheckpointFailure" { }
        try require(failedCheckpoint.snapshot.3 == 1, "progressive checkpoint failure follows existing terminal ownership path")

        for invalidInterval in [Double.nan, 0.1, 13] {
            do {
                _ = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(previewIntervalSeconds: invalidInterval,
                    recognize: { _, _ in MeetingPCMTranscriptBatch(segments: [], speakers: []) }, checkpoint: { _ in }, failure: { _ in })
                throw NSError(domain: "ExpectedProgressiveBudgetError", code: 1)
            } catch MeetingMemoryAudioError.invalidBudget { }
        }
        print("Progressive PCM: growing windows, delta coalescing, empty seal, exact budget, waiter cancellation and joined cleanup passed.")
    }

    static func successorWhileRecognizingFullWindow() async throws {
        let full = 320_000, slice = 16_000, tail = 48_000
        let expected = (full..<(full + slice)).map { (Float($0) / 32_000).bitPattern }
        let blocked = Latch(), offered = Latch(), stopped = Latch()
        let offers = DiagnosticProbe(), feedback = WindowFeedbackProbe(), progress = ProgressiveProbe()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20,
            maximumPendingSeconds: 24,
            initialPreviewSeconds: 0.25,
            previewIntervalSeconds: 0.25,
            endActivityInput: { offers.record("stop") },
            pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, offset in
                defer { window.setSuccessorHandler(nil) }
                var received = 0
                window.setSuccessorHandler { prefix, start in
                    offers.record(start == full && prefix.map(\.bitPattern) == expected ? "exact" : "wrong")
                    await offered.wait()
                }
                while let update = try await window.next() {
                    let start = Int(offset * 16_000) + received
                    try require(update.samples.enumerated().allSatisfy {
                        $0.element.bitPattern == (Float(start + $0.offset) / 32_000).bitPattern
                    }, "ASR still receives each original sample in order")
                    received += update.samples.count
                    if update.isFinal {
                        if offset == 0 {
                            try require(!update.endsRecording && received == full, "full window cannot close the recording")
                            await blocked.wait()
                            await stopped.wait()
                        } else {
                            try require(update.endsRecording && received == tail, "only actual Stop closes the successor")
                        }
                    }
                }
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            },
            checkpoint: { _ in progress.checkpoint() },
            didProcessWindow: { feedback.record($0) },
            failure: { _ in progress.failed() }
        )
        for start in stride(from: 0, to: full, by: 64_000) {
            try require(consumer.enqueue(try sequenceSample(frames: 64_000, startFrame: Int64(start))), "full first window")
        }
        try await awaitEntered(blocked, "ASR is busy on the full window")
        try require(consumer.enqueue(try sequenceSample(frames: slice - 1, startFrame: Int64(full))), "short first part")
        try require(offers.snapshot.isEmpty, "never loan an incomplete slice")
        try require(consumer.enqueue(try sequenceSample(frames: 1_601, startFrame: Int64(full + slice - 1))), "cross threshold")
        try await awaitEntered(offered, "second speaker step can start before Stop and ASR completion")
        try require(offers.snapshot == ["exact"] && feedback.snapshot.isEmpty, "only the unacknowledged prefix is lent")
        try require(consumer.enqueue(try sequenceSample(frames: tail - 17_600, startFrame: Int64(full + 17_600))), "keep recording")
        await blocked.release()
        try await awaitEntered(stopped, "ready to release ASR")
        let stop = Task { try await consumer.finish() }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !offers.snapshot.contains("stop") && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        await stopped.release()
        try require(offers.snapshot == ["exact", "stop"] && progress.snapshot.2 == 0, "no early release of the pending budget")
        await offered.release()
        try await stop.value
        try require(progress.snapshot.2 == 2 && progress.snapshot.3 == 0 &&
                    feedback.snapshot.map(\.chargedPendingFrames) == [tail, 0] && offers.snapshot == ["exact", "stop"],
                    "both protected checkpoints keep the loaned frames charged until ordinary recognition")
        print("PASS 23 s capture, one successor slice before ASR completes, full pending budget and no duplicate PCM")
    }

    static func stopDuringProgressiveRecognition() async throws {
        enum Scenario { case active, cancelled, pauseSuccessor }
        for scenario in [Scenario.active, .cancelled, .pauseSuccessor] {
            // Finish a fractional window first. The active window's delivered count
            // is then different from the source sample where its pending PCM starts.
            let base = 16_017, prefix = 4_321, tail = 2_137
            let start = base + prefix, end = start + tail
            let expected = (start..<end).map { (Float($0) / 32_000).bitPattern }
            let first = Latch(), offered = Latch(), offers = DiagnosticProbe()
            let progress = ProgressiveProbe(), audio = LongRunProbe(), feedback = WindowFeedbackProbe()
            let (blocked, release) = AsyncStream.makeStream(of: Void.self)
            let prepared = StartupPrepared(probe: audio) { window, update, offset in
                progress.record(update, start: offset)
                if !update.isFinal {
                    try require(offset == Double(base) / 16_000 && update.totalFrames == prefix, "first pass owns only the prefix")
                    window.setFinalTailHandler { samples, sample in
                        offers.record(sample == start && samples.map(\.bitPattern) == expected ? "exact" : "wrong PCM")
                        await offered.wait()
                    }
                    if scenario == .pauseSuccessor {
                        try require(await window.sealAtSpeechBoundaryIfConfident(totalFrames: prefix, offset: offset),
                                    "a measured pause splits the successor from the active window")
                    }
                    await first.wait()
                    for await _ in blocked {}
                    try Task.checkCancellation()
                } else if !update.samples.isEmpty && offset > 0 {
                    try require(update.endsRecording && update.samples.map(\.bitPattern) == expected,
                                "the normal worker still receives the exact offered bytes and EOF")
                    try require(update.speechBoundarySample == nil, "Stop never invents a measured speech boundary")
                }
            }
            let controller = MeetingStreamingPCMController.deferred { body in try await body(prepared) }
            let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
                chunkSeconds: Double(base) / 16_000,
                maximumPendingSeconds: 2,
                initialPreviewSeconds: 0.25,
                previewIntervalSeconds: 0.25,
                confidentlyNonSpeech: { _, _ in scenario == .pauseSuccessor },
                pauseEndpointSilenceSeconds: 0.25,
                recognize: { window, offset in
                    defer { window.setFinalTailHandler(nil) }
                    return try await controller.recognize(window: window, offset: offset).batch
                },
                checkpoint: { _ in progress.checkpoint() },
                didProcessWindow: { feedback.record($0) },
                finalize: {
                    if scenario == .cancelled { return nil }
                    return try await controller.finishStreaming().batch
                },
                failure: { _ in progress.failed() })
            try require(consumer.enqueue(try sequenceSample(frames: start)), "full window and next prefix admitted together")
            try await awaitEntered(first, "the deferred recognizer has the first growing update")
            await first.release()
            try require(consumer.enqueue(try sequenceSample(frames: 901, startFrame: Int64(start))), "first partial packet")
            try require(consumer.enqueue(try sequenceSample(frames: tail - 901, startFrame: Int64(start + 901))), "second partial packet")
            try require(offers.snapshot.isEmpty, "no lending while capture is open")
            if scenario != .cancelled { await offered.release() }
            let stop = Task {
                try await consumer.finish()
                progress.didFinish()
            }
            stop.cancel() // The caller cannot abandon already accepted PCM.
            do {
                try await awaitEntered(offered, "Stop lends the sealed suffix before the first pass returns")
                try require(offers.snapshot == ["exact"], "only the contiguous undelivered PCM is lent at its absolute source offset")
                try require(progress.snapshot.0.count == 2 && progress.snapshot.2 == 1 && !progress.snapshot.5
                            && feedback.snapshot.count == 1, "no early final update, checkpoint, feedback or Stop result")
            } catch {
                release.finish()
                await offered.release()
                await controller.cancelAndWait()
                _ = try? await stop.value
                throw error
            }
            if scenario == .cancelled { await controller.cancelAndWait() }
            release.finish()
            await offered.release()
            if scenario == .cancelled {
                do {
                    try await stop.value
                    try require(false, "cancelled recognition must fail Stop")
                } catch is CancellationError {}
                try require(progress.snapshot.2 == 1 && progress.snapshot.3 == 1 && feedback.snapshot.count == 1,
                            "a cancelled controller cannot publish the lent tail")
                continue
            }
            try await stop.value
            try await consumer.finish()
            let split = scenario == .pauseSuccessor
            let receipts = feedback.snapshot
            try require(offers.snapshot == ["exact"] && audio.snapshot.frames == end && audio.snapshot.contiguous,
                        "repeated Stop cannot duplicate the offer or disturb the worker cursor")
            try require(progress.snapshot.0.map(\.delta) == (split ? [base, prefix, 0, tail] : [base, prefix, tail])
                        && progress.snapshot.0.last?.final == true && progress.snapshot.3 == 0 && progress.snapshot.5,
                        "the ordinary final update closes each window once")
            try require(receipts.map(\.sourceStartSample) == (split ? [0, base, start] : [0, base])
                        && receipts.map(\.sourceFrameCount) == (split ? [base, prefix, tail] : [base, prefix + tail])
                        && receipts.map(\.chargedPendingFrames) == (split ? [prefix, tail, 0] : [prefix, 0])
                        && receipts.allSatisfy { $0.maximumPendingFrames == 32_000 } && progress.snapshot.2 == receipts.count,
                        "only normal recognition releases headroom and checkpoints each source window")
        }
    }

    static func stopWithoutBorrowablePCM() async throws {
        enum Scenario { case empty, full, unread, recovered }
        for scenario in [Scenario.empty, .full, .unread, .recovered] {
            let first = Latch(), closed = DiagnosticProbe(), offers = DiagnosticProbe(), progress = ProgressiveProbe()
            let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
                chunkSeconds: 1,
                maximumPendingSeconds: 1,
                initialPreviewSeconds: 0.25,
                previewIntervalSeconds: 0.25,
                endActivityInput: { closed.record("closed") },
                recognize: { window, offset in
                    window.setFinalTailHandler { _, _ in offers.record("unexpected") }
                    defer { window.setFinalTailHandler(nil) }
                    if scenario == .unread { await first.wait() }
                    while let update = try await window.next() {
                        progress.record(update, start: offset)
                        if !update.isFinal { await first.wait() }
                    }
                    return .init(segments: [], speakers: [])
                },
                checkpoint: { _ in progress.checkpoint() },
                failure: { _ in progress.failed() })
            let base: Int64 = scenario == .recovered ? 16_001 : 0
            if base > 0 {
                try require(consumer.admit(try sample(frames: Int(base))) == .shed, "open a shed episode before recovering")
            }
            try require(consumer.enqueue(try sample(frames: 4_000, startFrame: base)), "admit prefix")
            try await awaitEntered(first, "hold the recognizer across Stop")
            let tail = scenario == .empty ? 0 : (scenario == .full ? 12_000 : 1_000)
            if tail > 0 {
                try require(consumer.enqueue(try sample(frames: tail, startFrame: base + 4_000)), "admit remaining PCM")
            }
            let stop = Task { try await consumer.finish() }
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while closed.snapshot.isEmpty && ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            await first.release()
            try await stop.value
            let updates = progress.snapshot.0
            try require(closed.snapshot == ["closed"] && offers.snapshot.isEmpty, "no speculative PCM for \(scenario)")
            try require(updates.map(\.delta) == (scenario == .unread ? [4_000 + tail] : [4_000, tail])
                        && updates.last?.final == true && progress.snapshot.2 == 1 && progress.snapshot.3 == 0,
                        "ordinary admission still drains \(scenario) exactly once")
        }
    }

    static func pauseEndpointTransport() async throws {
        // VAD can lag behind capture. Seal exactly the delivered prefix it examined while
        // moving a short, not-yet-delivered suffix into the next source-contiguous window.
        let probe = ProgressiveProbe(), evidence = PauseQueryProbe(), query = Latch()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            initialPreviewSeconds: 0.5, previewIntervalSeconds: 0.5,
            confidentlyNonSpeech: { start, end in
                evidence.record(start, end)
                if end == 1 { await query.wait() }
                return true
            }, pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, start in
                probe.begin(start)
                var frames = 0
                while let update = try await window.next() {
                    for (index, value) in update.samples.enumerated() {
                        try require(value == Float(Int((start * 16_000).rounded()) + frames + index) / 32_000,
                                    "detached suffix preserves exact captured sample content and order")
                    }
                    frames += update.samples.count
                    try require(frames == update.totalFrames, "pause split forwards every prefix frame once")
                    probe.record(update, start: start)
                    if !update.isFinal {
                        try require(!(await window.sealAtSpeechBoundaryIfConfident(totalFrames: update.totalFrames - 1, offset: start)),
                                    "endpoint rejects a prefix that was never delivered")
                        let sealed = await window.sealAtSpeechBoundaryIfConfident(totalFrames: update.totalFrames, offset: start)
                        try require(sealed, "full measured pause seals the current delivered prefix")
                        try require(!(await window.sealAtSpeechBoundaryIfConfident(totalFrames: update.totalFrames, offset: start)),
                                    "a speech boundary cannot seal twice")
                    } else if update.speechBoundarySample != nil {
                        try require(update.samples.isEmpty, "VAD final marker does not absorb unmeasured pending suffix")
                    }
                }
                return .init(segments: [], speakers: [])
            }, checkpoint: { _ in probe.checkpoint() }, failure: { _ in probe.failed() })
        try require(consumer.enqueue(try sequenceSample(frames: 16_000)), "one-second delivered prefix accepted")
        try await awaitEntered(query, "VAD owns complete trailing pause query")
        try require(consumer.enqueue(try sequenceSample(frames: 4_000, startFrame: 16_000)), "capture appends sub-preview suffix during awaited VAD")
        await query.release()
        try await awaitCheckpoints(probe, count: 1, "first VAD endpoint checkpoints")
        try require(probe.snapshot.2 == 1 && probe.speechBoundaries == [16_000], "pause checkpoints before fixed cap or Stop")
        try require(probe.snapshot.0.last == .init(start: 0, delta: 0, total: 16_000, final: true),
                    "first final marker seals exactly the VAD-covered delivered frame")
        try require(consumer.enqueue(try sequenceSample(frames: 12_000, startFrame: 20_000)), "detached quarter-second suffix grows normally")
        try await awaitCheckpoints(probe, count: 2, "silent successor checkpoints")
        try require(probe.snapshot.2 == 2, "whole silent successor closes naturally at one second below old three-second preview")
        try await consumer.finish()
        try require(probe.snapshot.1 == [0, 1] && probe.snapshot.3 == 0, "one worker preserves absolute source starts after VAD split")
        try require(probe.snapshot.0.map(\.delta).reduce(0, +) == 32_000 && probe.speechBoundaries == [16_000, 32_000],
                    "VAD suffix transfer neither drops nor duplicates accepted PCM")
        try require(evidence.snapshot.count == 2 && abs(evidence.snapshot[0].0 - 0.232) < 0.000001
                    && evidence.snapshot[0].1 == 1 && abs(evidence.snapshot[1].0 - 1.232) < 0.000001
                    && evidence.snapshot[1].1 == 2, "quiet evidence includes every sample through the delivered right edge")

        // Missing/uncertain VAD evidence and the default opt-out preserve the complete window.
        for mode in 0..<3 {
            let preserved = ProgressiveProbe(), reached = Latch(), queries = PauseQueryProbe()
            let measuredQuery: MeetingConfidentNonSpeechQuery = { start, end in
                queries.record(start, end)
                return mode == 2
            }
            let noBoundary = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
                initialPreviewSeconds: 0.5, previewIntervalSeconds: 0.5, confidentlyNonSpeech: mode == 0 ? nil : measuredQuery,
                pauseEndpointSilenceSeconds: mode == 2 ? nil : 0.768,
                recognize: { window, start in
                    preserved.begin(start)
                    while let update = try await window.next() {
                        preserved.record(update, start: start)
                        if !update.isFinal {
                            try require(!(await window.sealAtSpeechBoundaryIfConfident(totalFrames: update.totalFrames, offset: start)),
                                        "unmeasured, uncertain or disabled evidence cannot truncate speech")
                            await reached.wait()
                        }
                    }
                    return .init(segments: [], speakers: [])
                }, checkpoint: { _ in preserved.checkpoint() }, failure: { _ in preserved.failed() })
            try require(noBoundary.enqueue(try sample(frames: 16_000)), "unmeasured prefix accepted")
            try await awaitEntered(reached, "unmeasured evidence leaves recognizer running")
            try require(noBoundary.enqueue(try sample(frames: 4_000, startFrame: 16_000)), "unmeasured short tail remains owned")
            let finish = Task { try await noBoundary.finish() }
            for _ in 0..<50 { await Task.yield() }
            await reached.release()
            try await finish.value
            try require(preserved.snapshot.0.last == .init(start: 0, delta: 4_000, total: 20_000, final: true)
                        && preserved.speechBoundaries.isEmpty, "uncertain coverage retains every tail frame through Stop")
            try require(queries.snapshot.count == (mode == 1 ? 1 : 0), "disabled endpoint never consults VAD")
        }

        // Ongoing speech vetoes repeated timer cutoffs. Only a fully quiet trailing interval
        // allows the third update to close, without waiting for a twelve-second attribution cap.
        let speaking = ProgressiveProbe(), visited = [Latch(), Latch()], speechQueries = PauseQueryProbe()
        let speakingConsumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            initialPreviewSeconds: 0.5, previewIntervalSeconds: 0.5,
            confidentlyNonSpeech: { start, end in speechQueries.record(start, end); return start >= 2 },
            pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, start in
                speaking.begin(start)
                while let update = try await window.next() {
                    speaking.record(update, start: start)
                    if !update.isFinal {
                        if update.totalFrames > 16_000 {
                            try require(!(await window.sealAtSpeechBoundaryIfConfident(totalFrames: 16_000, offset: start)),
                                        "an older delivered prefix cannot seal after a newer prefix was delivered")
                        }
                        let sealed = await window.sealAtSpeechBoundaryIfConfident(totalFrames: update.totalFrames, offset: start)
                        try require(sealed == (update.totalFrames == 48_000), "speech cannot be cut by the endpoint timer")
                        if update.totalFrames <= 32_000 { await visited[update.totalFrames / 16_000 - 1].wait() }
                    }
                }
                return .init(segments: [], speakers: [])
            }, checkpoint: { _ in speaking.checkpoint() }, failure: { _ in speaking.failed() })
        _ = speakingConsumer.enqueue(try sample(frames: 16_000))
        try await awaitEntered(visited[0], "first speech update remains open")
        _ = speakingConsumer.enqueue(try sample(frames: 16_000, startFrame: 16_000))
        await visited[0].release()
        try await awaitEntered(visited[1], "second speech update remains open")
        _ = speakingConsumer.enqueue(try sample(frames: 16_000, startFrame: 32_000))
        await visited[1].release()
        try await awaitCheckpoints(speaking, count: 1, "speech endpoint checkpoints")
        try require(speaking.snapshot.2 == 1 && speaking.speechBoundaries == [48_000] && speechQueries.snapshot.count == 3,
                    "only complete trailing non-speech evidence finalizes ongoing speech")
        try await speakingConsumer.finish()

        // Stop and the fixed cap can win while VAD is awaiting coverage. Neither boundary
        // inherits stale pause evidence; canceled finish callers still join the query.
        for capWins in [false, true] {
            let racing = ProgressiveProbe(), vad = Latch()
            let racingConsumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
                chunkSeconds: 2, maximumPendingSeconds: 4, initialPreviewSeconds: 0.5, previewIntervalSeconds: 0.5,
                confidentlyNonSpeech: { _, _ in await vad.wait(); return true }, pauseEndpointSilenceSeconds: 0.768,
                recognize: { window, start in
                    racing.begin(start)
                    let first = try await window.next()!
                    racing.record(first, start: start)
                    try require(!(await window.sealAtSpeechBoundaryIfConfident(totalFrames: first.totalFrames, offset: start)),
                                "Stop or cap supersedes awaited endpoint evidence")
                    while let update = try await window.next() { racing.record(update, start: start) }
                    return .init(segments: [], speakers: [])
                }, checkpoint: { _ in racing.checkpoint() }, failure: { _ in racing.failed() })
            _ = racingConsumer.enqueue(try sample(frames: 16_000))
            try await awaitEntered(vad, "terminal race begins awaiting VAD")
            let suffix = capWins ? 16_000 : 4_000
            _ = racingConsumer.enqueue(try sample(frames: suffix, startFrame: 16_000))
            let finish = Task { try await racingConsumer.finish(); racing.didFinish() }
            finish.cancel()
            for _ in 0..<50 { await Task.yield() }
            try require(!racing.snapshot.5, "Stop retains ownership until in-flight VAD joins")
            await vad.release()
            try await finish.value
            try require(racing.snapshot.0.last == .init(start: 0, delta: suffix, total: 16_000 + suffix, final: true)
                        && racing.speechBoundaries.isEmpty && racing.snapshot.2 == 1,
                        "Stop/cap preserves full pending suffix and does not forge speech endpoint proof")
        }

        // Failure cancellation during a suspended query keeps its PCM charged and joins it
        // before finish returns; no endpoint or checkpoint can escape the canceled worker.
        let overloaded = ProgressiveProbe(), vad = Latch(), diagnostics = DiagnosticProbe()
        let bounded = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 2, maximumPendingSeconds: 2, maximumShedSeconds: 0,
            initialPreviewSeconds: 0.5, previewIntervalSeconds: 0.5,
            confidentlyNonSpeech: { _, _ in await vad.wait(); return true }, pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, start in
                let first = try await window.next()!
                try require(!(await window.sealAtSpeechBoundaryIfConfident(totalFrames: first.totalFrames, offset: start)),
                            "canceled VAD result cannot seal a window")
                _ = try await window.next()
                return .init(segments: [], speakers: [])
            }, checkpoint: { _ in overloaded.checkpoint() }, diagnostic: { diagnostics.record($0) },
            failure: { _ in overloaded.failed() })
        _ = bounded.enqueue(try sample(frames: 16_000))
        try await awaitEntered(vad, "overload race owns initial prefix")
        try require(bounded.enqueue(try sample(frames: 16_000, startFrame: 16_000)), "VAD does not release in-flight PCM budget")
        try require(!bounded.enqueue(try sample(frames: 1, startFrame: 32_000)), "without a shed allowance the same frame budget rejects one extra frame during VAD")
        let finish = Task {
            defer { overloaded.didFinish() }
            try await bounded.finish()
        }
        for _ in 0..<50 { await Task.yield() }
        try require(!overloaded.snapshot.5, "overload joins awaited VAD cancellation")
        await vad.release()
        do { try await finish.value; throw NSError(domain: "ExpectedPauseOverload", code: 1) }
        catch MeetingMemoryAudioError.overload { }
        try require(overloaded.snapshot.2 == 0 && overloaded.snapshot.3 == 1
                    && diagnostics.snapshot.first?.contains("pendingFrames=32000") == true,
                    "failed endpoint preserves bounded ownership and cannot checkpoint canceled PCM")

        for invalid in [Double.nan, 0.1, 13] {
            do {
                _ = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(pauseEndpointSilenceSeconds: invalid,
                    recognize: { _, _ in .init(segments: [], speakers: []) }, checkpoint: { _ in }, failure: { _ in })
                throw NSError(domain: "ExpectedPauseBudgetError", code: 1)
            } catch MeetingMemoryAudioError.invalidBudget { }
        }
        print("Pause endpoint PCM: full VAD coverage, short-tail suffix races, quiet successors, speech veto, Stop/cap, opt-out and joined overload cancellation passed.")
    }

    static func fractionalSourceClockTransport() async throws {
        // This measured sequence formerly accumulated 7.1 + 1.2 + ten 1s pauses into
        // 18.299999999999997. A local word beginning at zero then preceded the closed prefix.
        let sizes = [113_600, 19_200] + Array(repeating: 16_000, count: 10) + [67_200]
        let starts = sizes.dropLast().reduce(into: [0]) { $0.append($0.last! + $1) }
        let ends = zip(starts, sizes).map(+)
        let reads = sizes.map { _ in Latch() }, queries = sizes.map { _ in Latch() }
        let probe = ProgressiveProbe(), feedback = WindowFeedbackProbe()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20, maximumPendingSeconds: 60, initialPreviewSeconds: 0.5, previewIntervalSeconds: 0.5,
            confidentlyNonSpeech: { _, end in
                let endSample = Int((end * 16_000).rounded())
                guard let index = ends.firstIndex(of: endSample) else { return false }
                await queries[index].wait()
                return true
            }, pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, start in
                let ordinal = probe.snapshot.1.count
                try require(ordinal < sizes.count, "fractional pause sequence has no extra window")
                probe.begin(start)
                try require(start == Double(starts[ordinal]) / 16_000,
                            "every source offset equals the admitted integer PCM clock exactly")
                await reads[ordinal].wait()
                var frames = 0
                while let update = try await window.next() {
                    for (index, value) in update.samples.enumerated() {
                        try require(value == Float(starts[ordinal] + frames + index) / 32_000,
                                    "fractional rotations preserve every admitted sample in order")
                    }
                    frames += update.samples.count
                    probe.record(update, start: start)
                    if !update.isFinal {
                        try require(frames == sizes[ordinal] && update.totalFrames == frames,
                                    "the endpoint examines exactly the scheduled physical prefix")
                        try require(await window.sealAtSpeechBoundaryIfConfident(totalFrames: frames, offset: start),
                                    "fully measured fractional pause closes its exact delivered prefix")
                    } else {
                        try require(update.speechBoundarySample == ends[ordinal],
                                    "speech boundary receipt and successor share one integer source clock")
                    }
                }
                return .init(segments: [], speakers: [])
            }, checkpoint: { _ in probe.checkpoint() }, didProcessWindow: { feedback.record($0) },
            failure: { _ in probe.failed() })
        var admitted = 0
        for index in sizes.indices {
            while admitted < ends[index] {
                let frames = min(64_000, ends[index] - admitted)
                try require(consumer.enqueue(try sequenceSample(frames: frames, startFrame: Int64(admitted))),
                            "fractional source-clock fixture is accepted as normalized 16k PCM")
                admitted += frames
            }
            try await awaitEntered(reads[index], "fractional recognizer owns its source window")
            await reads[index].release()
            try await awaitEntered(queries[index], "fractional pause query owns the delivered prefix")
            if index < sizes.count - 1 {
                // Force every successor through the pending suffix transfer path.
                try require(consumer.enqueue(try sequenceSample(frames: 1_600, startFrame: Int64(admitted))),
                            "sub-preview suffix stays owned while VAD completes")
                admitted += 1_600
            }
            await queries[index].release()
            try await awaitCheckpoints(probe, count: index + 1, "fractional pause checkpoints before its successor")
        }
        try await consumer.finish()
        try require(probe.snapshot.1 == starts.map { Double($0) / 16_000 } && probe.snapshot.1.last == 18.3,
                    "a zero-local-time last word cannot precede the already closed source prefix")
        try require(probe.snapshot.0.map(\.delta).reduce(0, +) == sizes.reduce(0, +)
                    && probe.speechBoundaries == ends && probe.snapshot.3 == 0,
                    "pause rotations preserve complete PCM and exact boundary receipts without rejection")
        try require(feedback.snapshot.map(\.sourceStartSample) == starts
                    && feedback.snapshot.map(\.sourceFrameCount) == sizes
                    && feedback.snapshot.last?.chargedPendingFrames == 0,
                    "checkpoint feedback retains exact integer source ranges and releases every frame")

        // One packet crosses a 0.3s cap after an earlier 0.1s packet. Both transport modes
        // must derive the within-packet successor from sample 4800, rather than 0.1 + 0.2.
        for progressive in [false, true] {
            let offsets = ProgressiveProbe()
            let packetConsumer: any MeetingMemoryAudioConsuming
            if progressive {
                packetConsumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
                    chunkSeconds: 0.3, maximumPendingSeconds: 1, initialPreviewSeconds: 0.25, previewIntervalSeconds: 0.25,
                    recognize: { window, start in
                        offsets.begin(start)
                        while let update = try await window.next() { offsets.record(update, start: start) }
                        return .init(segments: [], speakers: [])
                    }, checkpoint: { _ in offsets.checkpoint() }, failure: { _ in offsets.failed() })
            } else {
                packetConsumer = try MeetingProcessingPipeline.makeMemoryAudioConsumer(chunkSeconds: 0.3, maximumPendingSeconds: 1,
                    recognize: { samples, start in
                        offsets.begin(start)
                        return .init(segments: [], speakers: [])
                    }, checkpoint: { _ in offsets.checkpoint() }, failure: { _ in offsets.failed() })
            }
            try require(packetConsumer.enqueue(try sequenceSample(frames: 1_600)), "fractional packet prefix accepted")
            try require(packetConsumer.enqueue(try sequenceSample(frames: 8_000, startFrame: 1_600)), "crossing fractional packet accepted")
            try await packetConsumer.finish()
            try require(offsets.snapshot.1 == [0, Double(4_800) / 16_000] && offsets.snapshot.2 == 2 && offsets.snapshot.3 == 0,
                        "new windows inside a packet use exact cumulative source frames in both transport modes")
        }
        print("PCM source clock: fractional pause rotations, pending suffixes, exact feedback and within-packet starts passed.")
    }

    static func postCheckpointWindowFeedback() async throws {
        let probe = ProgressiveProbe(), feedback = WindowFeedbackProbe()
        let store = Latch(), scheduling = Latch()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: 20, maximumPendingSeconds: 60, initialPreviewSeconds: 3, previewIntervalSeconds: 10,
            recognize: { window, start in
                probe.begin(start)
                while let update = try await window.next() { probe.record(update, start: start) }
                return .init(segments: [], speakers: [])
            }, checkpoint: { _ in
                if probe.snapshot.1.count == 1 { await store.wait() }
                probe.checkpoint()
            }, didProcessWindow: { value in
                try require(probe.snapshot.2 > feedback.snapshot.count,
                            "Scheduling feedback cannot run before protected persistence joins")
                feedback.record(value)
                if value.sourceStartSample == 0 { await scheduling.wait() }
            }, failure: { _ in probe.failed() })
        for frame in stride(from: 0, to: 320_000, by: 64_000) {
            try require(consumer.enqueue(try sample(frames: 64_000, startFrame: Int64(frame))), "First source window accepted")
        }
        try await awaitEntered(store, "The canonical store owns the first completed window")
        for frame in stride(from: 320_000, to: 896_000, by: 48_000) {
            try require(consumer.enqueue(try sample(frames: 48_000, startFrame: Int64(frame))),
                        "Thirty-six seconds of pressure stays below the real sixty-second admission budget")
        }
        try require(feedback.snapshot.isEmpty, "A blocked store cannot produce an early scheduling receipt")
        await store.release()
        try await awaitEntered(scheduling, "The joined store delivers its exact source and charged queue snapshot")
        let first = feedback.snapshot[0]
        try require(first.sourceStartSample == 0 && first.sourceFrameCount == 320_000
            && first.chargedPendingFrames == 576_000 && first.maximumPendingFrames == 960_000,
            "Feedback excludes released current PCM and reports actual remaining charged frames")
        try require(probe.snapshot.1 == [0], "The next recognizer must join scheduling feedback too")
        let finish = Task { try await consumer.finish() }
        await scheduling.release()
        try await finish.value
        try require(feedback.snapshot.map(\.sourceStartSample) == [0, 320_000, 640_000]
            && feedback.snapshot.map(\.sourceFrameCount) == [320_000, 320_000, 256_000]
            && feedback.snapshot.last?.chargedPendingFrames == 0,
            "Exactly one source-matched feedback follows every complete and finite-tail checkpoint")
        try require(probe.snapshot.2 == 3 && probe.snapshot.3 == 0, "Pressure feedback cannot drop a checkpoint or reject accepted PCM")
        print("PCM feedback: post-store ordering, exact source ranges, actual 36/60-second pressure and joined next-window admission passed.")
    }

}
