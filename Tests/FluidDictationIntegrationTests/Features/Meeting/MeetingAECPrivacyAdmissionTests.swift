import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The echo canceller in front of the microphone mute gate, on synthetic sound: the production pipeline,
/// gate, committer and writer run together, and only the canceller itself and the host clock are replaced.
final class MeetingAECPrivacyAdmissionTests: XCTestCase {
    private static let speech: Float = 0.1
    private static let secret: Float = 0.5

    func testMuteKeepsTheCancellerRunningAndNothingMutedIsRecorded() async throws {
        let bench = try Bench()
        defer { bench.removeDirectory() }
        try await bench.run(frames: 320, value: Self.speech)
        bench.setAdmitted(false)
        try await bench.run(frames: 150, value: Self.secret)
        bench.setAdmitted(true)
        try await bench.run(frames: 320, value: Self.speech)
        let track = try await bench.finish()

        XCTAssertEqual(bench.canceller.processedFrames, 790, "The canceller hears the muted microphone too")
        XCTAssertEqual(bench.canceller.resets, 0, "A mute must not make the canceller learn the echo again")
        XCTAssertTrue(bench.fallbacks.values.isEmpty)
        XCTAssertTrue(bench.failures.values.isEmpty)
        XCTAssertEqual(track.captureEras?.last?.echoProtection, .softwareEchoCancelled)
        let saved = try bench.savedSamples(track)
        XCTAssertEqual(saved.max() ?? 1, Self.speech, accuracy: 0.05, "Muted sound reached the recording")
        XCTAssertEqual(bench.live.peak, Self.speech, accuracy: 0.001, "Muted sound reached the transcript")
        XCTAssertEqual(bench.observedInput.peak, Self.speech, accuracy: 0.001, "Muted sound reached the diagnostics")
        // The gate leaves out 50 ms before the mute, the canceller's history after it, and packets are whole.
        XCTAssertGreaterThanOrEqual(bench.savedFrames(track), (640 - 10) * 480)
        XCTAssertEqual(bench.lossReports.values, 0)
    }

    func testStampsAheadOfTheDeliveryDoNotLetMutedSoundThrough() async throws {
        // A fast microphone is stamped ahead of the host clock: sound stamped after the unmute was spoken before it.
        let bench = try Bench(stampLead: 0.045)
        defer { bench.removeDirectory() }
        try await bench.run(frames: 320, value: Self.speech)
        bench.setAdmitted(false)
        try await bench.run(frames: 100, value: Self.secret)
        bench.setAdmitted(true)
        try await bench.run(frames: 100, value: Self.speech)
        let track = try await bench.finish()

        let saved = try bench.savedSamples(track)
        XCTAssertEqual(saved.max() ?? 1, Self.speech, accuracy: 0.05)
        // On top of that the lead counts on both sides of the mute.
        XCTAssertGreaterThanOrEqual(bench.savedFrames(track), (420 - 20) * 480)
        XCTAssertEqual(bench.lossReports.values, 0)
    }

    func testLeadIsCountedWhileTheCancellerWaitsForTheSpeakerSound() async throws {
        // The canceller returns a packet when its speaker sound arrives, and by then the stamp looks honest.
        let bench = try Bench(stampLead: 0.045, renderDelay: 5)
        defer { bench.removeDirectory() }
        try await bench.run(frames: 320, value: Self.speech)
        bench.setAdmitted(false)
        try await bench.run(frames: 100, value: Self.secret)
        bench.setAdmitted(true)
        try await bench.run(frames: 100, value: Self.speech)
        let track = try await bench.finish()
        XCTAssertTrue(bench.fallbacks.values.isEmpty)
        XCTAssertEqual(try bench.savedSamples(track).max() ?? 1, Self.speech, accuracy: 0.05)
    }

    /// The canceller waits up to 100 ms for the speaker sound. The microphone sound it holds at a mute or at
    /// Stop was admitted when it was spoken, so only the gate's own 50 ms before the boundary may be missing.
    func testSoundHeldForTheSpeakerSoundSurvivesAMuteAndStop() async throws {
        let bench = try Bench(renderDelay: 9)
        defer { bench.removeDirectory() }
        try await bench.run(frames: 320, value: Self.speech)
        bench.setAdmitted(false)
        try await bench.run(frames: 100, value: Self.secret)
        bench.setAdmitted(true)
        try await bench.run(frames: 320, value: Self.speech)
        // As the capture engine does it: the gate stops first, and packets still arrive while it joins the held sound.
        bench.closeIntake()
        try await bench.run(frames: 120, value: Self.secret)
        let track = try await bench.finish()

        XCTAssertTrue(bench.fallbacks.values.isEmpty)
        XCTAssertEqual(try bench.savedSamples(track).max() ?? 1, Self.speech, accuracy: 0.05, "Muted sound was let through")
        XCTAssertEqual(bench.live.peak, Self.speech, accuracy: 0.001)
        XCTAssertEqual(bench.observedInput.peak, Self.speech, accuracy: 0.001)
        // At most 6 packets before each boundary and 3 after the unmute; without the late admission 5 more each time.
        XCTAssertGreaterThanOrEqual(bench.savedFrames(track), (640 - 15) * 480)
        XCTAssertLessThanOrEqual(bench.savedFrames(track), 640 * 480)
        XCTAssertEqual(bench.lossReports.values, 0)
    }

    func testStopWithoutAnotherSpeakerPacketRetainsOnlyTheConfirmedTail() async throws {
        let bench = try Bench(renderDelay: 9)
        defer { bench.removeDirectory() }
        try await bench.run(frames: 315, value: Self.speech)
        try await bench.run(frames: 5, value: Self.secret)
        XCTAssertEqual(bench.canceller.processedFrames, 311, "Nine microphone packets await their speaker sound")
        bench.closeIntake()
        let track = try await bench.finish()

        // Four of the nine packets precede the safety margin. The five inside it must stay private.
        XCTAssertEqual(bench.savedFrames(track), 315 * 480)
        XCTAssertEqual(bench.observedInput.frames, 315 * 480)
        XCTAssertEqual(bench.observedInput.peak, Self.speech, accuracy: 0.001)
        XCTAssertEqual(try bench.savedSamples(track).max() ?? 1, Self.speech, accuracy: 0.05)
        XCTAssertEqual(track.captureEras?.last?.echoProtection, .unfiltered)
        XCTAssertEqual(bench.live.frames, 311 * 480, "The retained raw tail must not reach live transcription")
        XCTAssertTrue(bench.failures.values.isEmpty)
        XCTAssertEqual(bench.lossReports.values, 0)
    }

    func testMicrophoneThatStartsBeforeTheSpeakerSoundStillGetsFiltered() async throws {
        let bench = try Bench(captureHeadStart: 3)
        defer { bench.removeDirectory() }
        try await bench.run(frames: 260, value: Self.speech)
        let track = try await bench.finish()
        XCTAssertTrue(bench.fallbacks.values.isEmpty, "An early microphone packet ended the filtering for the whole route")
        XCTAssertEqual(track.captureEras?.last?.echoProtection, .softwareEchoCancelled)
        XCTAssertEqual(bench.savedFrames(track), 260 * 480, "The early packets belong to the recording too")
    }

    func testSoundOfTheOldRouteIsStoredAsUnfiltered() async throws {
        for replacedStream in [false, true] {
            let bench = try Bench()
            defer { bench.removeDirectory() }
            try await bench.run(frames: 320, value: Self.speech)
            let live = bench.live.frames
            bench.changeRoute(replacedStream: replacedStream)
            let held = 320 * 480 - live
            XCTAssertGreaterThan(held, 90 * 480, "The gate holds a second of sound at this moment")
            let track = try await bench.finish()
            XCTAssertEqual(track.captureEras?.map(\.echoProtection).last, .unfiltered)
            XCTAssertEqual(bench.savedFrames(track), 320 * 480)
            XCTAssertEqual(bench.live.frames, replacedStream ? live : 320 * 480)
        }
    }

    /// New headphones end the filtering at once and replace the stream a second later. The microphone packets of
    /// that second went to the gate without the canceller, and they leave it when their stream is gone.
    func testUnfilteredSoundOfAReplacedStreamIsStoredWithoutReachingTheTranscript() async throws {
        let bench = try Bench()
        defer { bench.removeDirectory() }
        try await bench.run(frames: 320, value: Self.speech)
        bench.changeRoute(replacedStream: true)
        let live = bench.live.frames
        try await bench.run(frames: 95, value: Self.speech, raw: true)
        bench.setAdmitted(false)
        try await bench.run(frames: 20, value: Self.secret, raw: true)
        let track = try await bench.finish()
        XCTAssertEqual(try bench.savedSamples(track).max() ?? 1, Self.speech, accuracy: 0.05)
        XCTAssertGreaterThanOrEqual(bench.savedFrames(track), (415 - 7) * 480, "The second before the replacement was lost")
        XCTAssertLessThanOrEqual(bench.savedFrames(track), 415 * 480)
        XCTAssertEqual(bench.live.frames, live)
        XCTAssertEqual(track.captureEras?.last?.echoProtection, .unfiltered)
        XCTAssertTrue(bench.failures.values.isEmpty)
    }

    func testRouteChangeKeepsTheSoundThatTheGateStillHolds() async throws {
        let bench = try Bench()
        defer { bench.removeDirectory() }
        try await bench.run(frames: 320, value: Self.speech)
        let before = bench.live.frames
        bench.retired.set(true)
        try await bench.run(frames: 100, value: Self.speech)
        XCTAssertEqual(bench.live.frames, before, "The replaced canceller no longer labels sound as filtered")
        XCTAssertGreaterThan(bench.retiredSound.frames, 90 * 480)
        XCTAssertEqual(bench.retiredSound.peak, Self.speech, accuracy: 0.001)
        _ = try await bench.finish()
        XCTAssertEqual(before + bench.retiredSound.frames, 420 * 480, "Every packet is kept exactly once")
    }

    func testFailedCancellerContinuesUnfilteredThroughTheSameGate() async throws {
        let bench = try Bench()
        defer { bench.removeDirectory() }
        try await bench.run(frames: 250, value: Self.speech)
        bench.canceller.failNext = true
        try await bench.run(frames: 100, value: Self.speech)
        bench.setAdmitted(false)
        try await bench.run(frames: 50, value: Self.secret)
        let track = try await bench.finish()

        XCTAssertEqual(bench.fallbacks.values, [.bridgeProcessing])
        XCTAssertEqual(track.captureEras?.last?.echoProtection, .unfiltered)
        let saved = try bench.savedSamples(track)
        XCTAssertEqual(saved.max() ?? 1, Self.speech, accuracy: 0.05, "The unfiltered sound skipped the mute gate")
        XCTAssertGreaterThanOrEqual(bench.savedFrames(track), (350 - 7) * 480)
    }

    /// The bundled canceller itself: what it still holds of a sound must end within the time the gate allows for.
    func testBundledCancellerEndsEarlierSoundWithinTheAllowedHistory() throws {
        let processor = try MeetingAECProcessor()
        let silence = [Float](repeating: 0, count: 480)
        var seed: UInt32 = 0x1234_5678
        for _ in 0..<300 {
            let voice = (0..<480).map { _ -> Float in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return Float(Int32(bitPattern: seed)) / 2_147_483_648 * 0.3
            }
            _ = try processor.process(render: silence, capture: voice)
        }
        let tail = try (0..<20).flatMap { _ in try processor.process(render: silence, capture: silence).samples }
        let last = try XCTUnwrap(tail.lastIndex { abs($0) > 0.0001 }, "The canceller is expected to run behind")
        XCTAssertLessThan(Double(last) / 48_000, MeetingMicrophonePrivacyGate.echoCancellerHistorySeconds)
    }
}

// MARK: - The test bench

/// Runs like the bundled canceller: 12 ms behind the sound it gets.
private final nonisolated class DelayingCanceller: MeetingAECProcessing, @unchecked Sendable {
    let upstreamRevision = MeetingAECConstants.provenance.upstreamRevision
    let configurationID = MeetingAECConstants.provenance.bridgeConfigurationID
    var failNext = false
    private(set) var processedFrames = 0
    private(set) var resets = 0
    private var held = [Float](repeating: 0, count: 576)

    func process(render: [Float], capture: [Float]) throws -> (samples: [Float], statistics: MeetingAECBridgeStatistics) {
        if self.failNext {
            self.failNext = false
            throw MeetingAECFailure.bridgeProcessing
        }
        self.processedFrames += 1
        self.held += capture
        let output = Array(self.held.prefix(capture.count))
        self.held.removeFirst(capture.count)
        return (output, MeetingAECBridgeStatistics(renderFrames: UInt64(self.processedFrames),
            captureFrames: UInt64(self.processedFrames), resets: UInt64(self.resets),
            estimatedDelayMilliseconds: nil, residualEchoLikelihood: nil))
    }

    func reset() throws { self.resets += 1 }
}

private final nonisolated class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { self.stored = value }
    var values: Value { self.lock.withLock { self.stored } }
    func set(_ value: Value) { self.lock.withLock { self.stored = value } }
    func change(_ body: (inout Value) -> Void) { self.lock.withLock { body(&self.stored) } }
}

private final nonisolated class SoundRecorder: @unchecked Sendable {
    private let state = Locked((frames: 0, peak: Float(0)))
    var frames: Int { self.state.values.frames }
    var peak: Float { self.state.values.peak }
    func receive(_ sample: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var values = [Float](repeating: 0, count: CMSampleBufferGetNumSamples(sample))
        let status = values.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        guard status == noErr else { return }
        self.state.change { $0.frames += values.count; $0.peak = max($0.peak, values.map(abs).max() ?? 0) }
    }
}

private final class Bench {
    private static let origin = 1_000.0
    private static let frameSeconds = 0.01
    let canceller = DelayingCanceller()
    let fallbacks = Locked<[MeetingAECFailure]>([])
    let failures = Locked<[MeetingAECFailure]>([])
    let lossReports = Locked(0)
    let retired = Locked(false)
    let live = SoundRecorder()
    let observedInput = SoundRecorder()
    let retiredSound = SoundRecorder()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aec-privacy-\(UUID())")
    private let now: Locked<UInt64>
    private let token = MeetingAECStreamToken(generation: 1, identity: 1)
    private let queue = DispatchQueue(label: "meeting.aec-privacy.tests")
    private let captureContext: MeetingRecordingClockContext
    private let renderContext: MeetingRecordingClockContext
    private let gate: MeetingMicrophonePrivacyGate
    private let writer: MeetingAudioChunkWriter
    private let committer: MeetingAECOutputCommitter
    private let pipeline: MeetingAECPipeline
    private let stampLead: Double
    private let renderDelay: Int
    private let captureHeadStart: Int
    private var waitingRender: [CMSampleBuffer] = []
    private var index = 0
    private let transcriptGate = MeetingMicrophoneTranscriptGate(.unprotected)
    private let successor = Locked<MeetingAECOutputCommitter?>(nil)
    private let keepsRetiredSound = Locked(false)

    /// `renderDelay` and `captureHeadStart` are packets: how late the speaker sound is delivered, and how many
    /// microphone packets come before its very first one.
    init(stampLead: Double = 0, renderDelay: Int = 0, captureHeadStart: Int = 0) throws {
        self.stampLead = stampLead
        self.renderDelay = renderDelay
        self.captureHeadStart = captureHeadStart
        let now = Locked(Self.ticks(Self.origin))
        self.now = now
        let trackID = UUID()
        let timebase = MeetingTimebaseMetadata(startedHostTime: Self.ticks(Self.origin), machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil, recordingTimePolicy: .hostMonotonicV1)
        let clock = try MeetingRecordingClock(timebase: timebase)
        self.captureContext = clock.source(trackID)
        self.renderContext = clock.source(UUID())
        let gate = MeetingMicrophonePrivacyGate(configuration: .init(admissionPolicy: .latchedTransitions),
            clockContext: self.captureContext, hostTime: { now.values }, automaticWatchdog: false)
        self.gate = gate
        gate.onLostAudio { [lossReports] in lossReports.change { $0 += 1 } }
        let track = MeetingAudioTrack(id: trackID, kind: .microphone, sourceIdentifier: "mic", sourceDisplayName: "Mic",
            format: nil, timebase: timebase, health: .waiting, chunks: [], captureMethod: .screenCaptureKit,
            captureEras: [MeetingCaptureEra(method: .screenCaptureKit, deviceUID: "mic", deviceName: "Mic",
                roleAtElection: .personal, echoProtection: .unprotected, startSeconds: 0)])
        self.writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: self.directory, chunkDuration: 60,
            eventHandler: { _ in }, sampleAdmission: { gate.permitsReleasedSample($0) }, clockContext: self.captureContext)
        self.committer = MeetingAECOutputCommitter(writer: self.writer,
            transcriptGate: self.transcriptGate,
            liveAudioHandler: { [live] _, sample in live.receive(sample) },
            terminalFailure: { [failures] failure in failures.change { $0.append(failure) } })
        let admission = MeetingAECPrivacyAdmission(gate: gate, deliveryQueue: self.queue,
            isCurrent: { [retired] in !retired.values },
            deliverRetired: { [retiredSound, committer, successor, keepsRetiredSound] in
                retiredSound.receive($0)
                guard keepsRetiredSound.values else { return }
                MeetingAECPrivacyAdmission.keepAfterRouteChange($0, current: successor.values, retired: committer)
            },
            inputObserver: { [observedInput] in observedInput.receive($0) })
        self.pipeline = MeetingAECPipeline(processor: self.canceller, committer: self.committer, privacyAdmission: admission,
            fallbackObserver: { [fallbacks] failure in fallbacks.change { $0.append(failure) } })
        self.now.set(Self.ticks(Self.origin + 0.001))
        self.setAdmitted(true)
    }

    func removeDirectory() {
        self.gate.close()
        try? FileManager.default.removeItem(at: self.directory)
    }

    /// As the capture runtime does it: the old committer retires, and only the same stream gets a new one.
    func changeRoute(replacedStream: Bool) {
        self.queue.sync {
            _ = self.transcriptGate.invalidate()
            self.committer.retire()
            self.retired.set(true)
            self.keepsRetiredSound.set(true)
            self.pipeline.retireForEchoChange(retainOnly: true)
            guard !replacedStream else { return }
            self.successor.set(MeetingAECOutputCommitter(writer: self.writer, producerEpoch: 1,
                expectedGateEpoch: self.transcriptGate.invalidationEpoch, transcriptGate: self.transcriptGate,
                liveAudioHandler: { [live] _, sample in live.receive(sample) },
                terminalFailure: { [failures] failure in failures.change { $0.append(failure) } }))
        }
    }

    func closeIntake() { self.gate.finishInput() }

    func setAdmitted(_ value: Bool) { self.gate.setAdmitted(value, observedAtHostTime: self.now.values) }

    /// Speaker sound and microphone packets of 10 ms, each delivered 1 ms after its last sample was captured.
    /// `raw` packets skip the canceller, and their stream is gone when the gate releases them.
    func run(frames: Int, value: Float, raw: Bool = false) async throws {
        let replaced = MeetingAECOutputCommitter(writer: self.writer, transcriptGate: self.transcriptGate,
            liveAudioHandler: { [live] _, sample in live.receive(sample) },
            terminalFailure: { [failures] failure in failures.change { $0.append(failure) } })
        replaced.retire()
        for _ in 0..<frames {
            let captured = Self.origin + 0.2 + Double(self.index) * Self.frameSeconds
            self.now.set(Self.ticks(captured + Self.frameSeconds + 0.001))
            let render = try self.packet(self.renderContext, at: captured + self.stampLead, value: 0.2)
            let capture = try self.packet(self.captureContext, at: captured + self.stampLead, value: value)
            if self.index >= self.captureHeadStart { self.waitingRender.append(render) }
            let due = self.waitingRender.count > self.renderDelay ? self.waitingRender.removeFirst() : nil
            self.queue.sync {
                guard !raw else {
                    self.gate.submit(capture, deliveryQueue: self.queue) {
                        MeetingAECPrivacyAdmission.keepAfterRouteChange($0, current: nil, retired: replaced)
                    }
                    return
                }
                if let due { self.pipeline.consumeRender(due, stream: self.token) }
                self.pipeline.consumeCapture(capture, stream: self.token)
            }
            self.index += 1
            await self.drain()
        }
    }

    func finish() async throws -> MeetingAudioTrack {
        self.now.change { $0 += Self.ticks(2) }
        await self.drain()
        await self.gate.stop { [queue, pipeline] in
            queue.sync { pipeline.retireForEchoChange(retainOnly: true) }
        }
        await self.committer.waitForPendingCommits()
        return await self.writer.stop()
    }

    /// The stored file is compressed in blocks, so its decoded length is not exact. This count is.
    func savedFrames(_ track: MeetingAudioTrack) -> Int64 {
        track.chunks.compactMap { $0.captureAnalysisAsset?.frameCount }.reduce(0, +)
    }

    func savedSamples(_ track: MeetingAudioTrack) throws -> [Float] {
        try track.chunks.flatMap { chunk -> [Float] in
            let file = try chunk.storedSound.open(at: chunk.fileURL(relativeTo: self.directory))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
    }

    private func drain() async {
        self.gate.checkFreshnessAndDrain()
        self.queue.sync {}
        await self.committer.waitForPendingCommits()
        await self.successor.values?.waitForPendingCommits()
    }

    private func packet(_ context: MeetingRecordingClockContext, at start: Double, value: Float) throws -> CMSampleBuffer {
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 1_000_000_000) }
        let mapping = try context.mapping(frameCount: 480, start: time(start), end: time(start + Self.frameSeconds),
            discontinuityBefore: self.index == 0)
        return try XCTUnwrap(MeetingAECPCMAdapter.synthesize(samples: [Float](repeating: value, count: 480),
            presentationTime: time(start), clockPacket: .init(mapping: mapping, clockID: context.clockID,
                sourceID: context.sourceID, producerEpoch: 1)))
    }

    private static func ticks(_ seconds: Double) -> UInt64 {
        CMClockConvertHostTimeToSystemUnits(CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))
    }
}
