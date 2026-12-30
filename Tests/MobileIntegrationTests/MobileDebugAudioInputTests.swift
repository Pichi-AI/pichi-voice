@preconcurrency import AVFoundation
import CoreMedia
import Darwin
import Foundation
@testable import PichiVoiceMobile
import XCTest

private final nonisolated class DebugAudioPCMProbe: MeetingMemoryAudioConsuming, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var largest = 0
    private let collectSamples: Bool
    private var capturedSamples: [Float] = []
    init(collectSamples: Bool = false) { self.collectSamples = collectSamples }
    var samples: [Float] { self.lock.withLock { self.capturedSamples } }
    private var expectedPTS: Double?
    private var continuous = true
    var snapshot: (frames: Int, largest: Int, continuous: Bool) {
        self.lock.withLock { (self.count, self.largest, self.continuous) }
    }
    var rejectionReason: String? { nil }
    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool {
        self.lock.withLock {
            let frames = CMSampleBufferGetNumSamples(sampleBuffer)
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            if let expectedPTS, abs(expectedPTS - pts) > 0.0001 { self.continuous = false }
            self.expectedPTS = pts + Double(frames) / 16_000
            if self.collectSamples, let buffer = MeetingLiveSampleCopy.copy(sampleBuffer)?.buffer,
               let values = buffer.floatChannelData?[0] {
                self.capturedSamples.append(contentsOf: UnsafeBufferPointer(start: values, count: Int(buffer.frameLength)))
            }
            self.count += frames; self.largest = max(self.largest, frames)
        }
        return true
    }
    func finish() async throws { }
}

/// Accepts every second packet and sheds the others, as a streaming consumer that is behind
/// does. `enqueue` reports a shed packet as taken, exactly like the shared consumer.
private final nonisolated class DebugAudioSheddingProbe: MeetingMemoryAudioConsuming, @unchecked Sendable {
    private let lock = NSLock()
    private var packets = 0
    private var accepted = 0
    private var shed = 0
    var snapshot: (acceptedFrames: Int, shedFrames: Int) { self.lock.withLock { (self.accepted, self.shed) } }
    var rejectionReason: String? { nil }
    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool { self.admit(sampleBuffer) != .rejected }
    func admit(_ sampleBuffer: CMSampleBuffer) -> MeetingMemoryAudioAdmission {
        self.lock.withLock {
            let frames = CMSampleBufferGetNumSamples(sampleBuffer)
            defer { self.packets += 1 }
            guard self.packets.isMultiple(of: 2) else {
                self.shed += frames
                return .shed
            }
            self.accepted += frames
            return .accepted
        }
    }
    func finish() async throws { }
}

private final nonisolated class DebugAudioFrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var frames: Int { self.lock.withLock { self.count } }
    func add(_ frames: Int) { self.lock.withLock { self.count += frames } }
}

private nonisolated enum DebugAudioSyntheticFailure: Error { case liveRejected, livePreparation }

/// Takes the first packets, then rejects every later one for good, as the shared streaming
/// consumer does after a shed episode past its limit or a format error. Like that consumer,
/// its finish reports the rejection again.
private final nonisolated class DebugAudioRejectingProbe: MeetingMemoryAudioConsuming, @unchecked Sendable {
    static let reason = "Synthetic live rejection"
    private let lock = NSLock()
    private let acceptedPackets: Int
    private var offers = 0
    private var acceptedFrames = 0
    private var finishes = 0
    init(acceptedPackets: Int) { self.acceptedPackets = acceptedPackets }
    var snapshot: (acceptedFrames: Int, offers: Int, finishes: Int) {
        self.lock.withLock { (self.acceptedFrames, self.offers, self.finishes) }
    }
    var rejectionReason: String? { Self.reason }
    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool { self.admit(sampleBuffer) != .rejected }
    func admit(_ sampleBuffer: CMSampleBuffer) -> MeetingMemoryAudioAdmission {
        self.lock.withLock {
            self.offers += 1
            guard self.offers <= self.acceptedPackets else { return .rejected }
            self.acceptedFrames += CMSampleBufferGetNumSamples(sampleBuffer)
            return .accepted
        }
    }
    func finish() async throws {
        let rejected = self.lock.withLock { () -> Bool in
            self.finishes += 1
            return self.offers > self.acceptedPackets
        }
        if rejected { throw DebugAudioSyntheticFailure.liveRejected }
    }
}

/// Takes every packet and fails only when Stop finishes it, as the shared streaming consumer does
/// when a queued window or its final step fails after the audio runtime has already joined.
private final nonisolated class DebugAudioFinishFailingProbe: MeetingMemoryAudioConsuming, @unchecked Sendable {
    private let lock = NSLock()
    private var acceptedFrames = 0
    private var finishes = 0
    var snapshot: (acceptedFrames: Int, finishes: Int) { self.lock.withLock { (self.acceptedFrames, self.finishes) } }
    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool {
        self.lock.withLock { self.acceptedFrames += CMSampleBufferGetNumSamples(sampleBuffer) }
        return true
    }
    func finish() async throws {
        self.lock.withLock { self.finishes += 1 }
        throw DebugAudioSyntheticFailure.liveRejected
    }
}

private final nonisolated class DebugAudioEventProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [MeetingInterruptionKind] = []
    private var lastTime: Double?
    var interruptions: [MeetingInterruptionKind] { self.lock.withLock { self.kinds } }
    /// The last presentation time a health event reported, in seconds.
    var lastPresentationSeconds: Double? { self.lock.withLock { self.lastTime } }
    func record(_ event: MeetingCaptureEvent) {
        self.lock.withLock {
            switch event {
            case let .interrupted(kind, _, _): self.kinds.append(kind)
            case let .trackHealth(_, health):
                if let time = health.lastPresentationTime { self.lastTime = Double(time.value) / Double(time.timescale) }
            default: break
            }
        }
    }
}

@MainActor
final class MobileDebugAudioInputTests: XCTestCase {
    private func withInput(seconds: Double, rate: Double = 48_000, speed: Int = 32,
                           body: (IOSMeetingDebugFileInput) async throws -> Void) async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = support.appendingPathComponent("DebugAudioInput", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let url = root.appendingPathComponent("synthetic.caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: rate, channels: 2, interleaved: false))
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false],
                commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
            let total = Int(seconds * rate)
            var remaining = total
            while remaining > 0 {
                buffer.frameLength = AVAudioFrameCount(min(remaining, 4096))
                for channel in 0..<2 {
                    let data = try XCTUnwrap(buffer.floatChannelData?[channel])
                    for frame in 0..<Int(buffer.frameLength) {
                        let index = total - remaining + frame
                        let frequency: Float = index < total / 2 ? 0.1 : 0.16
                        data[frame] = sin(Float(index) * frequency) * 0.2
                    }
                }
                try file.write(from: buffer)
                remaining -= Int(buffer.frameLength)
            }
        }
        let input = try XCTUnwrap(IOSMeetingDebugFileInput.requested(environment: [
            "PICHI_DEBUG_AUDIO_INPUT": "1", "PICHI_DEBUG_AUDIO_FILE": "synthetic.caf",
            "PICHI_DEBUG_AUDIO_SPEED": String(speed)], applicationSupport: support))
        try await body(input)
    }

    func testDebugInputRequiresExplicitFlagAndConfinesFixturePath() throws {
        XCTAssertNil(try IOSMeetingDebugFileInput.requested(environment: [:]))
        for path in ["", "/tmp/audio.wav", "../audio.wav", "nested/../audio.wav", "./audio.wav", "nested//audio.wav"] {
            XCTAssertThrowsError(try IOSMeetingDebugFileInput.requested(environment: [
                "PICHI_DEBUG_AUDIO_INPUT": "1", "PICHI_DEBUG_AUDIO_FILE": path]))
        }
        for speed in ["0", "nan", "inf", "33", "-1"] {
            XCTAssertThrowsError(try IOSMeetingDebugFileInput.requested(environment: [
                "PICHI_DEBUG_AUDIO_INPUT": "1", "PICHI_DEBUG_AUDIO_FILE": "audio.wav",
                "PICHI_DEBUG_AUDIO_SPEED": speed]))
        }
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = support.appendingPathComponent("DebugAudioInput")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: support) }
        let outside = support.appendingPathComponent("outside.wav")
        try Data([0]).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape.wav"), withDestinationURL: outside)
        let input = try XCTUnwrap(IOSMeetingDebugFileInput.requested(environment: [
            "PICHI_DEBUG_AUDIO_INPUT": "1", "PICHI_DEBUG_AUDIO_FILE": "escape.wav"], applicationSupport: support))
        XCTAssertThrowsError(try input.validateFile())
    }

    func testDebugInputResamplesIncrementallyAndStopJoinsProducer() async throws {
        try await self.withInput(seconds: 0.2) { input in
            let probe = DebugAudioPCMProbe()
            let runtime = try IOSMeetingDebugFileRuntime(input: input, trackID: UUID(),
                originHostTime: mach_absolute_time(), writer: nil, memoryConsumer: probe,
                eventHandler: { _ in }, liveAudioHandler: nil)
            try await runtime.start()
            for _ in 0..<100 where probe.snapshot.frames < 3200 {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await runtime.stop()
            XCTAssertEqual(probe.snapshot.frames, 3200)
            XCTAssertLessThanOrEqual(probe.snapshot.largest, 4096)
            XCTAssertTrue(probe.snapshot.continuous)
            let stopped = probe.snapshot.frames
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(probe.snapshot.frames, stopped)
            XCTAssertEqual(runtime.healthSnapshot().status, .stopped)
        }
    }

    /// A consumer that is behind sheds packets without ending the capture. Those packets must
    /// stay out of the live tee: source activity would otherwise wait for text of audio that
    /// live recognition skipped.
    func testShedPacketsStayOutOfTheLiveTeeAndDoNotStopTheInput() async throws {
        try await self.withInput(seconds: 1) { input in
            let probe = DebugAudioSheddingProbe()
            let live = DebugAudioFrameCounter()
            let runtime = try IOSMeetingDebugFileRuntime(input: input, trackID: UUID(),
                originHostTime: mach_absolute_time(), writer: nil, memoryConsumer: probe,
                eventHandler: { _ in },
                liveAudioHandler: { _, sample in live.add(CMSampleBufferGetNumSamples(sample)) })
            try await runtime.start()
            for _ in 0..<300 where probe.snapshot.acceptedFrames + probe.snapshot.shedFrames < 16_000 {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await runtime.stop()
            let result = probe.snapshot
            XCTAssertEqual(result.acceptedFrames + result.shedFrames, 16_000, "The input keeps running through shed packets")
            XCTAssertGreaterThan(result.shedFrames, 0)
            XCTAssertGreaterThan(result.acceptedFrames, 0)
            XCTAssertEqual(live.frames, result.acceptedFrames, "Only packets that live recognition took reach the live tee")
            XCTAssertEqual(runtime.healthSnapshot().status, .stopped)
        }
    }

    func testVoiceMaskAppliesToBothTurnsBeforeStorageWhileRecognizerReceivesOriginalPCM() async throws {
        try await self.withInput(seconds: 0.4) { input in
            let original = try await self.capture(input, storage: .retainedFiles, masked: false)
            let masked = try await self.capture(input, storage: .retainedFiles, masked: true)
            let ephemeral = try await self.capture(input, storage: .memoryOnly, masked: true)
            XCTAssertEqual(original.live.count, 6400)
            XCTAssertEqual(original.saved.count, original.live.count)
            // Stored compressed: the same sound, not the same numbers.
            let change = zip(original.saved, original.live).map { abs($0 - $1) }.reduce(0, +) / Float(max(1, original.live.count))
            XCTAssertLessThan(change, 0.01)
            XCTAssertTrue(masked.live == original.live)
            XCTAssertTrue(ephemeral.live == original.live)
            XCTAssertTrue(ephemeral.saved.isEmpty)
            let saved = masked.saved
            XCTAssertEqual(saved.count, original.live.count)
            guard saved.count == 6400 && original.live.count == saved.count else { return }
            for range in [0..<3200, 3200..<6400] {
                let differences = zip(saved[range], original.live[range]).map { abs($0 - $1) }
                XCTAssertGreaterThan(differences.reduce(0, +) / Float(range.count), 0.015)
                XCTAssertTrue(saved[range].contains { abs($0) > 0.01 })
            }
        }
    }

    private func capture(_ input: IOSMeetingDebugFileInput, storage: MeetingAudioStorageMode, masked: Bool)
        async throws -> (live: [Float], saved: [Float]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let probe = DebugAudioPCMProbe(collectSamples: true)
        let capture = IOSMeetingCaptureEngine(debugFileInput: input, memoryConsumerFactory: { _, _, _, _ in probe })
        var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic turns",
            microphone: IOSMeetingDebugFileInput.identity, audioStorageMode: storage, speakerProcessingMode: .streaming)
        configuration.maskSavedVoices = masked
        let timebase = MeetingTimebaseMetadata(startedHostTime: mach_absolute_time(), machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil)
        let session = MeetingSession(configuration: configuration, timebase: timebase)
        _ = try await capture.start(session: session, configuration: configuration,
            sessionDirectory: dir, eventHandler: { _ in })
        for _ in 0..<250 where probe.snapshot.frames < 6400 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let stopped = try await capture.stop(sessionID: session.id)
        if storage == .memoryOnly {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
            return (probe.samples, [])
        }
        let track = try XCTUnwrap(stopped.tracks.first)
        XCTAssertEqual(track.chunks.count, 1)
        let chunk = try XCTUnwrap(track.chunks.first)
        XCTAssertEqual(chunk.finalizationState, .finalized)
        let file = try chunk.storedSound.open(at: chunk.fileURL(relativeTo: dir))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let values = try XCTUnwrap(buffer.floatChannelData?[0])
        return (probe.samples, Array(UnsafeBufferPointer(start: values, count: Int(buffer.frameLength))))
    }

    func testDebugInputEarlyStopDoesNotContinueReadingLongFixture() async throws {
        try await self.withInput(seconds: 10) { input in
            let probe = DebugAudioPCMProbe()
            let runtime = try IOSMeetingDebugFileRuntime(input: input, trackID: UUID(),
                originHostTime: mach_absolute_time(), writer: nil, memoryConsumer: probe,
                eventHandler: { _ in }, liveAudioHandler: nil)
            try await runtime.start()
            while probe.snapshot.frames < 1600 { try await Task.sleep(for: .milliseconds(1)) }
            try await runtime.stop()
            let stopped = probe.snapshot.frames
            XCTAssertLessThan(stopped, 160_000)
            XCTAssertTrue(probe.snapshot.continuous)
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(probe.snapshot.frames, stopped)
        }
    }

    // MARK: Live recognition that rejects PCM for good

    /// A file keeps the recording: the first final rejection defers live text once, later
    /// packets skip live recognition and the live tee, and nothing throws. Without a file the
    /// same rejection is terminal, and without a consumer every packet reaches the tee.
    func testLiveIntakeDefersOnceWhenAFileKeepsTheRecording() throws {
        let samples = try (0..<4).map { try Self.sample(second: $0) }
        let trackID = UUID()

        let events = DebugAudioEventProbe()
        let probe = DebugAudioRejectingProbe(acceptedPackets: 1)
        let intake = IOSMeetingLiveIntake(consumer: probe, recordsToFile: true, trackID: trackID,
                                          eventHandler: { events.record($0) })
        XCTAssertEqual(try samples.map { try intake.admit($0) }, [true, false, false, false])
        XCTAssertEqual(events.interruptions, [.liveTranscriptionDeferred], "The deferral is reported once")
        XCTAssertEqual(probe.snapshot.offers, 2, "After the deferral live recognition is not offered more PCM")

        let strictEvents = DebugAudioEventProbe()
        let strict = IOSMeetingLiveIntake(consumer: DebugAudioRejectingProbe(acceptedPackets: 1), recordsToFile: false,
                                          trackID: trackID, eventHandler: { strictEvents.record($0) })
        XCTAssertTrue(try strict.admit(samples[0]))
        XCTAssertThrowsError(try strict.admit(samples[1])) { error in
            XCTAssertEqual(error as? MeetingCapturePCMError, .transcriptionRejected(DebugAudioRejectingProbe.reason))
        }
        XCTAssertTrue(strictEvents.interruptions.isEmpty, "The runtime reports a terminal rejection itself")

        let plain = IOSMeetingLiveIntake(consumer: nil, recordsToFile: true, trackID: trackID, eventHandler: { _ in
            XCTFail("No consumer, no live event")
        })
        XCTAssertEqual(try samples.map { try plain.admit($0) }, [true, true, true, true])
    }

    #if DEBUG
    /// Two half-second packets enter the microphone runtime before start returns. Stop drains
    /// its PCM queue, so the tests need neither a running microphone nor a timing assumption.
    private nonisolated final class PacketInput: IOSMeetingAudioInput {
        static let originSeconds = 1_000.0
        let gap: Double
        init(gap: Double) { self.gap = gap }
        var configurationSource: AnyObject { self }
        var isMicrophoneRouted: Bool { true }
        var isMicrophoneAvailable: Bool { true }
        var isHealthy: Bool { true }
        func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
            for seconds in [Self.originSeconds, Self.originSeconds + 0.5 + gap] {
                onBuffer(try MobileDebugAudioInputTests.pcm(frames: 8_000),
                         AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: seconds)))
            }
        }
        func suspend() {}
        func rebuild() {}
        func shutdown() {}
    }

    private func stopWithLiveBudget(_ seconds: Double, storage: MeetingAudioStorageMode, gap: Double = 0)
        async throws -> (result: MeetingCaptureStopResult, recognized: Int, saved: Int) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recognized = DebugAudioFrameCounter()
        let capture = IOSMeetingCaptureEngine(
            audioInput: PacketInput(gap: gap),
            notifications: NotificationCenter(),
            memoryConsumerFactory: { _, _, track, eventHandler in
                // The first packet cannot start a preview yet. A 0.75 s budget therefore
                // sheds the second packet even on a fast recognizer.
                try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
                    chunkSeconds: 0.75,
                    maximumPendingSeconds: seconds,
                    initialPreviewSeconds: 0.75,
                    previewIntervalSeconds: 0.75,
                    sourceTimeline: try MeetingPCMSourceTimeline(),
                    recognize: { window, _ in
                        while let update = try await window.next() { recognized.add(update.samples.count) }
                        return MeetingPCMTranscriptBatch(segments: [], speakers: [])
                    },
                    checkpoint: { _ in },
                    liveCoverageLost: {
                        eventHandler(.liveAudioShed(trackID: track.id, detail: "Synthetic overload"))
                    },
                    failure: { _ in XCTFail("Live recognition failed") })
            })
        let configuration = MeetingCaptureConfiguration(
            mode: .inRoom,
            title: "Synthetic live coverage",
            microphone: IOSMeetingDebugFileInput.identity,
            audioStorageMode: storage,
            speakerProcessingMode: .streaming)
        let timebase = MeetingTimebaseMetadata(
            startedHostTime: UInt64(PacketInput.originSeconds * 1e9),
            machTimebaseNumerator: 1,
            machTimebaseDenominator: 1,
            firstPresentationTime: nil)
        let session = MeetingSession(configuration: configuration, timebase: timebase)
        // Ignore downstream events to exercise Stop independently of main-queue delivery.
        _ = try await capture.start(session: session, configuration: configuration, sessionDirectory: directory, eventHandler: { _ in })
        let result = try await capture.stop(sessionID: session.id)
        if storage == .memoryOnly { XCTAssertTrue(Self.audioFiles(in: directory).isEmpty) }
        return (result, recognized.frames, Self.savedFrames(in: directory))
    }

    func testStopReportsShedLiveAudioBeforeEventDelivery() async throws {
        for storage in [MeetingAudioStorageMode.retainedFiles, .memoryOnly] {
            let capture = try await self.stopWithLiveBudget(0.75, storage: storage)
            XCTAssertEqual(capture.recognized, 8_000)
            XCTAssertEqual(capture.saved, storage == .retainedFiles ? 16_000 : 0)
            XCTAssertFalse(capture.result.transcriptionDeferred)
            XCTAssertTrue(capture.result.liveCoverageIncomplete)
            XCTAssertTrue(capture.result.liveAudioShed)
        }
    }

    func testStopDistinguishesMissingInputFromHealthyLiveCoverage() async throws {
        let gap = try await self.stopWithLiveBudget(2, storage: .memoryOnly, gap: 1)
        XCTAssertEqual(gap.recognized, 16_000)
        XCTAssertFalse(gap.result.transcriptionDeferred)
        XCTAssertTrue(gap.result.liveCoverageIncomplete)
        XCTAssertFalse(gap.result.liveAudioShed)

        let healthy = try await self.stopWithLiveBudget(2, storage: .retainedFiles)
        XCTAssertEqual(healthy.recognized, 16_000)
        XCTAssertEqual(healthy.saved, 16_000)
        XCTAssertFalse(healthy.result.transcriptionDeferred)
        XCTAssertFalse(healthy.result.liveCoverageIncomplete)
        XCTAssertFalse(healthy.result.liveAudioShed)
    }

    /// The microphone runtime writes every admitted second to the file after live recognition
    /// rejected PCM, and Stop succeeds. Without a file the rejection still stops the recording.
    func testMicrophoneRuntimeKeepsWritingAfterLiveRejectionOnlyWithAFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LiveRejection.\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic-live-rejection",
            sourceDisplayName: "Synthetic PCM", format: nil,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
            health: .waiting, chunks: [], captureMethod: .audioEngine)
        let writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: directory, chunkDuration: 60, eventHandler: { _ in })
        let probe = DebugAudioRejectingProbe(acceptedPackets: 1)
        let events = DebugAudioEventProbe()
        let live = DebugAudioFrameCounter()
        let runtime = try IOSMeetingMicrophoneRuntime(trackID: track.id,
            microphone: .init(captureDeviceID: "synthetic-live-rejection", coreAudioUID: nil, displayName: "Synthetic PCM"),
            writer: writer, memoryConsumer: probe, eventHandler: { events.record($0) },
            liveAudioHandler: { _, sample in live.add(CMSampleBufferGetNumSamples(sample)) })
        // Half a second each: the intake holds two seconds, so a slow machine cannot overflow it before the rejection.
        for packet in 0..<3 {
            runtime.acceptForTesting(try Self.pcm(frames: 8_000),
                time: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 1 + Double(packet) / 2)))
        }
        try await runtime.stop()
        let stopped = await writer.stop()
        XCTAssertEqual(events.interruptions, [.liveTranscriptionDeferred], "Only live text ends; nothing stops the recording")
        XCTAssertEqual(live.frames, probe.snapshot.acceptedFrames, "Only PCM live recognition took reaches the live tee")
        XCTAssertLessThan(live.frames, 24_000)
        let chunk = try XCTUnwrap(stopped.chunks.first)
        XCTAssertEqual(chunk.finalizationState, .finalized)
        let audio = try chunk.storedSound.open(at: chunk.fileURL(relativeTo: directory))
        XCTAssertEqual(audio.length, 24_000, "Every packet after the rejection is in the file")

        let strictEvents = DebugAudioEventProbe()
        let strict = try IOSMeetingMicrophoneRuntime(trackID: UUID(),
            microphone: .init(captureDeviceID: "synthetic-live-rejection", coreAudioUID: nil, displayName: "Synthetic PCM"),
            writer: nil, memoryConsumer: DebugAudioRejectingProbe(acceptedPackets: 1),
            eventHandler: { strictEvents.record($0) }, liveAudioHandler: nil)
        for packet in 0..<3 {
            strict.acceptForTesting(try Self.pcm(frames: 8_000),
                time: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: 1 + Double(packet) / 2)))
        }
        do {
            try await strict.stop()
            XCTFail("Without a file the rejected PCM has no other copy, so the recording stops")
        } catch {
            XCTAssertEqual(error as? MeetingCapturePCMError, .transcriptionRejected(DebugAudioRejectingProbe.reason))
        }
        XCTAssertEqual(strictEvents.interruptions, [.writerBackpressure, .captureStoppedUnexpectedly])
    }
    #endif

    /// The capture owner with a file: the recording runs on past the rejection, Stop succeeds and
    /// carries the deferral receipt, and the consumer's own failure is not a Stop failure. A
    /// recording without a file stops, as before. Shutdown in the middle of a deferred recording
    /// still finalizes the saved audio.
    func testCaptureOwnerKeepsTheRecordingAndReportsTheDeferralAtStop() async throws {
        try await self.withInput(seconds: 1, speed: 4) { input in
            let retained = try await self.captureWithRejectingLive(input, storage: .retainedFiles)
            XCTAssertEqual(retained.events.interruptions, [.liveTranscriptionDeferred])
            let result = try retained.result.get()
            XCTAssertTrue(result.transcriptionDeferred, "Stop carries the deferral even before the coordinator sees the event")
            let chunk = try XCTUnwrap(result.tracks.first?.chunks.first)
            XCTAssertEqual(chunk.finalizationState, .finalized)
            // The rejected packet is written before live recognition sees it, so only audio well past
            // it proves the recording went on: capture reported at least 0.6 s, the rejection came
            // at 0.2 s, and live recognition was not offered any packet after it.
            XCTAssertGreaterThanOrEqual(retained.savedFrames, Self.framesPastRejection,
                                        "The recording keeps writing the audio after the rejection")
            XCTAssertEqual(retained.probe.snapshot.offers, 3, "Later packets reach the file without live recognition")
            XCTAssertEqual(retained.probe.snapshot.finishes, 1, "Stop still joins the live consumer")

            let strict = try await self.captureWithRejectingLive(input, storage: .memoryOnly)
            XCTAssertEqual(strict.events.interruptions, [.sourceLost, .captureStoppedUnexpectedly])
            XCTAssertThrowsError(try strict.result.get())
            XCTAssertEqual(strict.savedFrames, 0, "No file appears without one")

            let cancelled = try await self.captureWithRejectingLive(input, storage: .retainedFiles, shutdown: true)
            XCTAssertEqual(cancelled.events.interruptions, [.liveTranscriptionDeferred])
            XCTAssertGreaterThanOrEqual(cancelled.savedFrames, Self.framesPastRejection,
                                        "Shutdown finalizes the audio recorded after the rejection")
            XCTAssertEqual(cancelled.probe.snapshot.offers, 3)
        }
    }

    /// The recording screen's service flow with the real capture owner: live recognition rejects
    /// PCM during a recording that keeps a file. The meeting keeps recording, and the live text
    /// shows the deferral reason the screen renders; Stop joins the live attempt and takes one
    /// pass over the saved audio, so the stored transcript is complete and nothing was lost.
    /// Without a file the recording is interrupted, as before.
    func testRecordingContinuesWhenLiveTextEndsAndStopUsesTheSavedAudio() async throws {
        for storage in [MeetingAudioStorageMode.retainedFiles, .memoryOnly] {
            try await self.withInput(seconds: 1, speed: 4) { input in
                let suite = "LiveRejectionFlow.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let settings = SettingsStore(defaults: defaults)
                settings.selectedSpeechModel = .parakeetTDTv2
                settings.meetingTranscriptionBackendID = .productionDefault
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("LiveRejectionFlow-\(UUID())")
                defer { try? FileManager.default.removeItem(at: root) }
                let probe = DebugAudioRejectingProbe(acceptedPackets: 2)
                let processing = DebugAudioProcessing()
                let capture = IOSMeetingCaptureEngine(debugFileInput: input, memoryConsumerFactory: { _, _, _, _ in probe })
                let coordinator = MeetingSessionCoordinator(store: MeetingSessionStore(rootDirectory: root), capture: capture,
                    processing: processing, audioArbiter: DebugAudioArbiter(), settings: settings,
                    registeredModelsExistOnDisk: { _ in true })
                // A recording without a file always feeds the in-memory consumer; one with a file
                // only for live speaker processing.
                var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic live rejection",
                    microphone: IOSMeetingDebugFileInput.identity, audioStorageMode: storage,
                    speakerProcessingMode: storage == .retainedFiles ? .streaming : .afterRecording)
                configuration.languageCode = "en"
                let session = try await coordinator.startRecording(configuration: configuration)
                @MainActor func events(_ kind: MeetingInterruptionKind) -> Int {
                    coordinator.activeSession?.events.filter { $0.kind == kind }.count ?? 0
                }
                let ended: MeetingInterruptionKind = storage == .retainedFiles ? .liveTranscriptionDeferred : .captureStoppedUnexpectedly
                for _ in 0..<500 where events(ended) == 0 { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(events(ended), 1, "\(storage)")
                if storage == .memoryOnly {
                    XCTAssertEqual(coordinator.state, .interrupted(session.id), "Without a file the recording still stops")
                    XCTAssertEqual(events(.liveTranscriptionDeferred), 0)
                    await coordinator.shutdownForTermination()
                    return
                }
                XCTAssertEqual(coordinator.state, .recordingDegraded(session.id), "The recording continues, as on macOS")
                XCTAssertEqual(coordinator.liveTranscript.availability, .unavailable(reason:
                    AppLocalization.text("Audio recording continues. Live transcription will be retried later.")))
                XCTAssertEqual(coordinator.activeSession?.transcriptIsComplete, false, "Missed live text is never complete")
                XCTAssertEqual(events(.captureStoppedUnexpectedly), 0)
                let result = try await coordinator.stopAndTranscribe()
                XCTAssertEqual(processing.cancelCount, 1, "The live attempt is joined before the saved-audio pass")
                XCTAssertEqual(processing.processCount, 1, "Stop processes the saved audio exactly once")
                XCTAssertEqual(result.state, .completed)
                XCTAssertEqual(result.transcriptIsComplete, true, "The saved audio covers what live text missed")
                XCTAssertTrue(result.hasRetryableAudio)
                XCTAssertEqual(result.events.filter { $0.kind == .liveTranscriptionDeferred }.count, 1)
                XCTAssertEqual(result.audioTracks.first?.chunks.first?.finalizationState, .finalized)
                await coordinator.shutdownForTermination()
            }
        }
    }

    /// A live failure that first shows up when Stop finishes the consumer, with no packet left to
    /// reject, is a live-text deferral when a file holds the recording, as on macOS: Stop succeeds
    /// with the deferral receipt and the finalized file. Without a file it stays a Stop failure.
    func testCaptureOwnerTreatsALiveFailureAtStopAsADeferralOnlyWithAFile() async throws {
        try await self.withInput(seconds: 1, speed: 4) { input in
            let retainedProbe = DebugAudioFinishFailingProbe()
            let retained = try await self.captureWithLive(input, consumer: retainedProbe, storage: .retainedFiles) { _, played in
                played >= 0.6
            }
            XCTAssertEqual(retained.events.interruptions, [], "Live recognition took every packet during the recording")
            let result = try retained.result.get()
            XCTAssertTrue(result.transcriptionDeferred, "The failure at Stop defers live text to the saved audio")
            XCTAssertEqual(result.tracks.first?.chunks.first?.finalizationState, .finalized)
            XCTAssertGreaterThanOrEqual(retained.savedFrames, 9_600, "The file holds the recording")
            XCTAssertEqual(retainedProbe.snapshot.finishes, 1, "Stop joins the live consumer once")

            let strictProbe = DebugAudioFinishFailingProbe()
            let strict = try await self.captureWithLive(input, consumer: strictProbe, storage: .memoryOnly) { _, played in
                played >= 0.6
            }
            XCTAssertThrowsError(try strict.result.get(), "Without a file the live result is the only copy") { error in
                guard case let .captureStopFailed(_, partialResult)? = error as? MeetingCaptureError else {
                    return XCTFail("Unexpected Stop error \(error)")
                }
                XCTAssertFalse(partialResult.transcriptionDeferred)
            }
            XCTAssertEqual(strictProbe.snapshot.finishes, 1)
            XCTAssertEqual(strict.savedFrames, 0)
        }
    }

    /// The recording screen's service flow when live recognition fails only as Stop finishes it.
    /// With a file, Stop succeeds, records the deferral, joins the live attempt and takes one pass
    /// over the saved audio, as on macOS. Without a file Stop still fails.
    func testLiveFailureAtStopFallsBackToTheSavedAudioOnlyWithAFile() async throws {
        for storage in [MeetingAudioStorageMode.retainedFiles, .memoryOnly] {
            try await self.withInput(seconds: 1, speed: 4) { input in
                let suite = "LiveFailureAtStop.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let settings = SettingsStore(defaults: defaults)
                settings.selectedSpeechModel = .parakeetTDTv2
                settings.meetingTranscriptionBackendID = .productionDefault
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("LiveFailureAtStop-\(UUID())")
                defer { try? FileManager.default.removeItem(at: root) }
                let probe = DebugAudioFinishFailingProbe()
                let processing = DebugAudioProcessing()
                let capture = IOSMeetingCaptureEngine(debugFileInput: input, memoryConsumerFactory: { _, _, _, _ in probe })
                let coordinator = MeetingSessionCoordinator(store: MeetingSessionStore(rootDirectory: root), capture: capture,
                    processing: processing, audioArbiter: DebugAudioArbiter(), settings: settings,
                    registeredModelsExistOnDisk: { _ in true })
                var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic live failure at Stop",
                    microphone: IOSMeetingDebugFileInput.identity, audioStorageMode: storage,
                    speakerProcessingMode: storage == .retainedFiles ? .streaming : .afterRecording)
                configuration.languageCode = "en"
                let session = try await coordinator.startRecording(configuration: configuration)
                for _ in 0..<500 where probe.snapshot.acceptedFrames < 9_600 { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertGreaterThanOrEqual(probe.snapshot.acceptedFrames, 9_600, "\(storage)")
                XCTAssertEqual(coordinator.state, .recording(session.id), "Nothing failed during the recording")
                if storage == .memoryOnly {
                    do {
                        _ = try await coordinator.stopAndTranscribe()
                        XCTFail("Without a file the failed live result has no other copy, so Stop fails")
                    } catch {}
                    XCTAssertEqual(processing.processCount, 0)
                    XCTAssertEqual(coordinator.activeSession?.events.contains { $0.kind == .liveTranscriptionDeferred } ?? false, false)
                    await coordinator.shutdownForTermination()
                    return
                }
                let result = try await coordinator.stopAndTranscribe()
                XCTAssertEqual(probe.snapshot.finishes, 1, "Stop joins the live consumer once")
                XCTAssertEqual(processing.cancelCount, 1, "The live attempt is joined before the saved-audio pass")
                XCTAssertEqual(processing.processCount, 1, "Stop processes the saved audio exactly once")
                XCTAssertEqual(result.state, .completed)
                XCTAssertEqual(result.transcriptIsComplete, true, "The saved audio covers what live text missed")
                XCTAssertEqual(result.events.filter { $0.kind == .liveTranscriptionDeferred }.count, 1)
                XCTAssertEqual(result.events.filter { $0.kind == .captureStoppedUnexpectedly }.count, 0)
                XCTAssertEqual(result.audioTracks.first?.chunks.first?.finalizationState, .finalized)
                await coordinator.shutdownForTermination()
            }
        }
    }

    /// The capture owner when live recognition cannot be prepared at the start. With a file the
    /// recording starts anyway, as on macOS: the deferral is reported once, the writer keeps the
    /// audio and Stop carries the deferral receipt for one pass over the saved audio. Without a
    /// file the start fails with the preparation error and leaves nothing running. A start that is
    /// cancelled while live recognition prepares stays cancelled and reports no deferral.
    func testCaptureOwnerStartsWithoutLiveTextWhenPreparationFailsOnlyWithAFile() async throws {
        try await self.withInput(seconds: 1, speed: 4) { input in
            let retained = try await self.startWithFailingLivePreparation(input, storage: .retainedFiles)
            XCTAssertNil(retained.startError, "A file holds the recording, so the start goes on")
            XCTAssertEqual(retained.calls, 1)
            XCTAssertEqual(retained.events.interruptions, [.liveTranscriptionDeferred])
            let result = try XCTUnwrap(retained.result).get()
            XCTAssertTrue(result.transcriptionDeferred, "Stop carries the deferral even before the coordinator sees the event")
            XCTAssertEqual(result.tracks.first?.chunks.first?.finalizationState, .finalized)
            XCTAssertGreaterThanOrEqual(retained.savedFrames, Self.framesPastRejection, "The writer records without live text")

            let strict = try await self.startWithFailingLivePreparation(input, storage: .memoryOnly)
            XCTAssertEqual(strict.calls, 1)
            XCTAssertTrue(strict.startError is DebugAudioSyntheticFailure, "Without a file the preparation error ends the start")
            XCTAssertEqual(strict.events.interruptions, [])
            XCTAssertNil(strict.result)
            XCTAssertEqual(strict.savedFrames, 0, "No file appears without one")
            XCTAssertTrue(strict.nothingRunning, "No capture outlives the failed start")

            let cancelled = try await self.startWithFailingLivePreparation(input, storage: .retainedFiles, cancelStart: true)
            XCTAssertTrue(cancelled.startError is CancellationError, "\(String(describing: cancelled.startError))")
            XCTAssertEqual(cancelled.events.interruptions, [], "A cancelled start is not a deferral")
            XCTAssertNil(cancelled.result)
            XCTAssertTrue(cancelled.nothingRunning, "No capture outlives the cancelled start")
        }
    }

    /// The recording screen's service flow when live recognition cannot be prepared at the start:
    /// either the live attempt failed to prepare, so the pipeline has no attempt to bind a consumer
    /// to, or the consumer itself failed. With a file the meeting starts and keeps recording
    /// without live text: the screen shows the existing deferral reason, the transcript is marked
    /// incomplete until Stop, and Stop takes exactly one pass over the saved audio. Without a file
    /// the start fails with the preparation error and leaves nothing recording.
    func testRecordingStartsWithoutLiveTextWhenLivePreparationFailsAndStopUsesTheSavedAudio() async throws {
        let cases: [(storage: MeetingAudioStorageMode, preparationFails: Bool)] = [
            (.retainedFiles, true), (.retainedFiles, false), (.memoryOnly, false)]
        for (storage, preparationFails) in cases {
            try await self.withInput(seconds: 1, speed: 4) { input in
                let label = "\(storage) preparationFails=\(preparationFails)"
                let suite = "LivePreparationAtStart.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let settings = SettingsStore(defaults: defaults)
                settings.selectedSpeechModel = .parakeetTDTv2
                settings.meetingTranscriptionBackendID = .productionDefault
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("LivePreparationAtStart-\(UUID())")
                defer { try? FileManager.default.removeItem(at: root) }
                let calls = DebugAudioFrameCounter()
                let processing = DebugAudioProcessing()
                if preparationFails { processing.preparationFailure = DebugAudioSyntheticFailure.livePreparation }
                let capture = IOSMeetingCaptureEngine(debugFileInput: input, memoryConsumerFactory: { _, _, _, _ in
                    calls.add(1)
                    // The production pipeline refuses a consumer for a session whose live attempt
                    // was never prepared; a consumer can also fail on its own.
                    if preparationFails { throw MeetingMemoryAudioError.invalidBudget }
                    throw DebugAudioSyntheticFailure.livePreparation
                })
                let coordinator = MeetingSessionCoordinator(store: MeetingSessionStore(rootDirectory: root), capture: capture,
                    processing: processing, audioArbiter: DebugAudioArbiter(), settings: settings,
                    registeredModelsExistOnDisk: { _ in true })
                var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic live preparation failure",
                    microphone: IOSMeetingDebugFileInput.identity, audioStorageMode: storage,
                    speakerProcessingMode: storage == .retainedFiles ? .streaming : .afterRecording)
                configuration.languageCode = "en"
                if storage == .memoryOnly {
                    do {
                        _ = try await coordinator.startRecording(configuration: configuration)
                        XCTFail("Without a file the recording has no other copy, so it does not start")
                    } catch {
                        XCTAssertTrue(error is DebugAudioSyntheticFailure, "The preparation error reaches the screen: \(error)")
                    }
                    XCTAssertEqual(calls.frames, 1)
                    XCTAssertNil(coordinator.activeSession, "Nothing recoverable is left")
                    guard case .failed = coordinator.state else { return XCTFail("Unexpected state \(coordinator.state)") }
                    XCTAssertEqual(processing.processCount, 0)
                    do {
                        _ = try await capture.stop(sessionID: UUID())
                        XCTFail("No capture may outlive the failed start")
                    } catch MeetingCaptureError.noActiveCapture {} catch { XCTFail("Unexpected Stop error \(error)") }
                    XCTAssertEqual(Self.audioFiles(in: root), [], "No file appears without one")
                    await coordinator.shutdownForTermination()
                    return
                }
                let session = try await coordinator.startRecording(configuration: configuration)
                @MainActor func events(_ kind: MeetingInterruptionKind) -> Int {
                    coordinator.activeSession?.events.filter { $0.kind == kind }.count ?? 0
                }
                for _ in 0..<500 where events(.liveTranscriptionDeferred) == 0 { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(events(.liveTranscriptionDeferred), 1, label)
                XCTAssertEqual(calls.frames, 1, "The capture owner asked for live recognition once")
                XCTAssertEqual(coordinator.state, .recordingDegraded(session.id), "The recording runs, as on macOS")
                XCTAssertEqual(coordinator.liveTranscript.availability, .unavailable(reason:
                    AppLocalization.text("Audio recording continues. Live transcription will be retried later.")))
                XCTAssertEqual(coordinator.activeSession?.transcriptIsComplete, false, "Missed live text is never complete")
                XCTAssertEqual(events(.captureStoppedUnexpectedly), 0)
                // The file keeps receiving audio while live text is unavailable: wait for the track to
                // report recorded audio, so Stop has something to finalize.
                @MainActor func hasRecordedAudio() -> Bool {
                    coordinator.activeSession?.audioTracks.first?.health.lastPresentationTime != nil
                }
                for _ in 0..<500 where !hasRecordedAudio() { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(hasRecordedAudio(), "The recording receives audio without live text: \(label)")
                let result = try await coordinator.stopAndTranscribe()
                XCTAssertGreaterThanOrEqual(processing.cancelCount, 1, "The live attempt is joined before the saved-audio pass")
                XCTAssertEqual(processing.processCount, 1, "Stop processes the saved audio exactly once")
                XCTAssertEqual(result.state, .completed)
                XCTAssertEqual(result.transcriptIsComplete, true, "The saved audio covers what live text missed")
                XCTAssertTrue(result.hasRetryableAudio)
                XCTAssertEqual(result.events.filter { $0.kind == .liveTranscriptionDeferred }.count, 1)
                XCTAssertEqual(result.events.filter { $0.kind == .captureStoppedUnexpectedly }.count, 0)
                XCTAssertEqual(result.audioTracks.first?.chunks.first?.finalizationState, .finalized)
                XCTAssertFalse(Self.audioFiles(in: root).isEmpty, "The recording kept its file")
                await coordinator.shutdownForTermination()
            }
        }
    }

    /// 0.6 s at 16 kHz: the capture owner tests wait until capture reports audio this far in, three
    /// 0.1 s packets past the rejected one, so a runtime that stopped writing there cannot reach it.
    private nonisolated static let framesPastRejection = 9_600

    private struct RejectingLiveCapture {
        let probe: DebugAudioRejectingProbe
        let events: DebugAudioEventProbe
        let result: Result<MeetingCaptureStopResult, Error>
        let savedFrames: Int
    }

    private func captureWithRejectingLive(_ input: IOSMeetingDebugFileInput, storage: MeetingAudioStorageMode,
                                          shutdown: Bool = false) async throws -> RejectingLiveCapture {
        let probe = DebugAudioRejectingProbe(acceptedPackets: 2)
        // Wait for the rejection, then for capture to report audio well past it.
        let capture = try await self.captureWithLive(input, consumer: probe, storage: storage, shutdown: shutdown) { events, played in
            events.interruptions.contains(where: { $0 == .liveTranscriptionDeferred || $0 == .captureStoppedUnexpectedly })
                && (storage != .retainedFiles || played >= 0.6)
        }
        return RejectingLiveCapture(probe: probe, events: capture.events, result: capture.result, savedFrames: capture.savedFrames)
    }

    /// Runs the capture owner with DEBUG file input and `consumer` as live recognition until
    /// `ready` holds for the events and the seconds of audio capture reported, then stops it.
    private func captureWithLive(_ input: IOSMeetingDebugFileInput, consumer: any MeetingMemoryAudioConsuming,
                                 storage: MeetingAudioStorageMode, shutdown: Bool = false,
                                 ready: (DebugAudioEventProbe, Double) -> Bool)
        async throws -> (events: DebugAudioEventProbe, result: Result<MeetingCaptureStopResult, Error>, savedFrames: Int) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let events = DebugAudioEventProbe()
        let capture = IOSMeetingCaptureEngine(debugFileInput: input, memoryConsumerFactory: { _, _, _, _ in consumer })
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic live rejection",
            microphone: IOSMeetingDebugFileInput.identity, audioStorageMode: storage, speakerProcessingMode: .streaming)
        let timebase = MeetingTimebaseMetadata(startedHostTime: mach_absolute_time(), machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil)
        let session = MeetingSession(configuration: configuration, timebase: timebase)
        let origin = AVAudioTime.seconds(forHostTime: timebase.startedHostTime)
        _ = try await capture.start(session: session, configuration: configuration,
            sessionDirectory: dir, eventHandler: { events.record($0) })
        for _ in 0..<500 where !ready(events, (events.lastPresentationSeconds ?? origin) - origin) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let result: Result<MeetingCaptureStopResult, Error>
        if shutdown {
            await capture.shutdownForTermination()
            result = .failure(CancellationError())
        } else {
            do { result = .success(try await capture.stop(sessionID: session.id)) } catch { result = .failure(error) }
        }
        return (events, result, Self.savedFrames(in: dir))
    }

    private struct FailedLivePreparationCapture {
        let calls: Int
        let events: DebugAudioEventProbe
        let startError: Error?
        let result: Result<MeetingCaptureStopResult, Error>?
        let savedFrames: Int
        /// After a failed start: no capture is active, and the next start runs.
        let nothingRunning: Bool
    }

    /// Starts the capture owner with DEBUG file input while live recognition fails to prepare on
    /// the first request. A started capture runs until it reported 0.6 s of audio, then stops. A
    /// failed start is followed by a Stop that must find nothing and a start with a working
    /// consumer that must succeed. `cancelStart` cancels the start while live recognition prepares.
    private func startWithFailingLivePreparation(_ input: IOSMeetingDebugFileInput, storage: MeetingAudioStorageMode,
                                                 cancelStart: Bool = false) async throws -> FailedLivePreparationCapture {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let events = DebugAudioEventProbe()
        let calls = DebugAudioFrameCounter()
        let capture = IOSMeetingCaptureEngine(debugFileInput: input, memoryConsumerFactory: { _, _, _, _ in
            calls.add(1)
            guard calls.frames == 1 else { return DebugAudioPCMProbe() }
            if cancelStart { try await Task.sleep(for: .seconds(30)) }
            throw DebugAudioSyntheticFailure.livePreparation
        })
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic live preparation failure",
            microphone: IOSMeetingDebugFileInput.identity, audioStorageMode: storage, speakerProcessingMode: .streaming)
        let timebase = MeetingTimebaseMetadata(startedHostTime: mach_absolute_time(), machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil)
        let session = MeetingSession(configuration: configuration, timebase: timebase)
        let origin = AVAudioTime.seconds(forHostTime: timebase.startedHostTime)
        let start = Task {
            try await capture.start(session: session, configuration: configuration,
                sessionDirectory: dir, eventHandler: { events.record($0) })
        }
        if cancelStart {
            for _ in 0..<500 where calls.frames == 0 { try await Task.sleep(for: .milliseconds(10)) }
            start.cancel()
        }
        var startError: Error?
        do { _ = try await start.value } catch { startError = error }
        let callsAtStart = calls.frames
        var result: Result<MeetingCaptureStopResult, Error>?
        var nothingRunning = false
        if startError == nil {
            for _ in 0..<500 where (events.lastPresentationSeconds ?? origin) - origin < 0.6 {
                try await Task.sleep(for: .milliseconds(10))
            }
            do { result = .success(try await capture.stop(sessionID: session.id)) } catch { result = .failure(error) }
        } else {
            var idle = false
            do { _ = try await capture.stop(sessionID: session.id) } catch MeetingCaptureError.noActiveCapture { idle = true } catch {}
            let nextDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: nextDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: nextDirectory) }
            let next = MeetingSession(configuration: configuration, timebase: timebase)
            var nextStarted = false
            do {
                _ = try await capture.start(session: next, configuration: configuration,
                    sessionDirectory: nextDirectory, eventHandler: { _ in })
                nextStarted = true
                _ = try? await capture.stop(sessionID: next.id)
            } catch {}
            nothingRunning = idle && nextStarted
        }
        let savedFrames = Self.savedFrames(in: dir)
        return FailedLivePreparationCapture(calls: callsAtStart, events: events, startError: startError, result: result,
                                            savedFrames: savedFrames, nothingRunning: nothingRunning)
    }

    private nonisolated static func audioFiles(in directory: URL) -> [URL] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return files.filter { ["caf", "mp4"].contains($0.pathExtension) }
    }

    /// The sound on the disk that the recording's own list names and that can be read.
    private nonisolated static func savedFrames(in directory: URL) -> Int {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let list = try? Data(contentsOf: directory.appendingPathComponent("tracks/microphone/track.json")),
              let track = try? decoder.decode(MeetingAudioTrack.self, from: list) else { return 0 }
        return track.chunks.reduce(0) { $0 + Int((try? $1.storedSound.open(at: $1.fileURL(relativeTo: directory)).length) ?? 0) }
    }

    private nonisolated static func sample(second: Int) throws -> CMSampleBuffer {
        try MeetingCapturePCMConverter.sampleBuffer(buffer: self.pcm(),
            presentationTime: CMTime(value: Int64(second * 16_000), timescale: 16_000))
    }

    private nonisolated static func pcm(frames: AVAudioFrameCount = 16_000) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                                sampleRate: 16_000, channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        let output = try XCTUnwrap(pcm.floatChannelData?[0])
        for index in 0..<Int(frames) { output[index] = 0.05 * sin(Float(index) * 2 * .pi * 180 / 16_000) }
        return pcm
    }
}

@MainActor
private final class DebugAudioArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}

/// Synthetic processing: no model. The saved-audio pass returns the session's text as complete.
@MainActor
private final class DebugAudioProcessing: MeetingProcessingControlling {
    private(set) var cancelCount = 0
    private(set) var processCount = 0
    /// Thrown by live preparation, as a model that cannot load at the start would.
    var preparationFailure: Error?
    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        try XCTUnwrap(MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID))
    }
    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws {
        if let preparationFailure { throw preparationFailure }
    }
    func cancelMemoryAudio(sessionID: MeetingSessionID) async { self.cancelCount += 1 }
    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        self.processCount += 1
        let attempt = MeetingProcessingAttempt(id: UUID(), startedAt: session.startedAt, completedAt: Date(), stage: .completed,
            pipelineVersion: 13, asrProvider: "synthetic", asrModel: "synthetic", languageCode: session.languageCode,
            diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil)
        return MeetingProcessingResult(speakers: session.speakers, segments: session.transcriptSegments, attempt: attempt)
    }
}
