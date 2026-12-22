import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Input lost inside the real chunk writer must keep the stored transcript incomplete. Moved from
/// MeetingRecoveryTests.swift, a parent file; the helpers below are local copies of its private ones.
@MainActor
final class MeetingWriterTimingLossTests: XCTestCase {
    /// MeetingSavedAudioPassTests/testCaptureTimingLossKeepsEverySavedTranscriptIncomplete injects the writer's
    /// dropped-input count. Here a real MeetingAudioChunkWriter records the skipped packet, and its own
    /// health events and stopped track are all the coordinator learns of the loss: no capture event,
    /// live receipt or stop flag announces it.
    func testTimingLossRecordedByTheRealWriterKeepsTheStoredTranscriptIncomplete() async throws {
        let lostInputDetail = "Some captured audio was lost before it reached the saved recording."
        func coverageReceipts(_ session: MeetingSession?) -> [MeetingSessionEvent] {
            session?.events.filter { $0.kind == .transcriptCoverageIncomplete } ?? []
        }
        let suite = "WriterTimingLoss.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MeetingSessionStore(rootDirectory: directory)
        let capture = StubCaptureController(), processing = MemoryCheckpointProcessingController()
        let track = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
            audioArbiter: StubArbiter(), settings: settings, registeredModelsExistOnDisk: { _ in true })
        self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .retainedFiles
        // Streaming keeps the English live caption engines, and so the real model provider, out of this test.
        configuration.speakerProcessingMode = .streaming
        configuration.languageCode = "en"
        let session = try await coordinator.startRecording(configuration: configuration)
        try await processing.checkpoint(.init(segments: [MeetingTranscriptSegment(id: UUID(),
            start: .init(value: 0, timescale: 1), end: .init(value: 1, timescale: 1), sourceTrackID: track.id,
            speakerID: nil, text: "Live text", revision: 0, status: .final, overlap: .none, completeness: .complete)]))

        let writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: try await store.sessionDirectory(for: session.id),
            chunkDuration: 60, eventHandler: { [capture] in capture.emit($0) })
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        for second in 0..<2 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            buffer.frameLength = 16_000
            try XCTUnwrap(buffer.floatChannelData?[0]).update(repeating: 0.02, count: 16_000)
            XCTAssertTrue(try writer.enqueue(XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(
                from: buffer, presentationTime: CMTime(seconds: Double(second), preferredTimescale: 1_000_000_000)))))
            // The packet between the two saved seconds is one the recording clock could not place.
            if second == 0 { writer.recordSkippedInput() }
        }
        _ = await writer.snapshot()
        await self.drainCaptureEvents()
        XCTAssertEqual(coordinator.state, .recording(session.id), "A skipped packet does not degrade the recording")
        XCTAssertEqual(coordinator.activeSession?.audioTracks.first?.health.droppedSampleCount, 1,
                       "The writer's health event carries the count into the session")

        let stopped = await writer.stop()
        await self.drainCaptureEvents()
        XCTAssertFalse(stopped.chunks.filter { $0.finalizationState == .finalized }.isEmpty)
        capture.stopResult = .init(tracks: [stopped], stoppedAt: session.startedAt.addingTimeInterval(2),
            transcriptionDeferred: false, liveCoverageIncomplete: false, liveAudioShed: false)
        let result = try await coordinator.stopAndTranscribe()
        let readBack = try await store.load(id: session.id)
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.transcriptIsComplete, false, "The saved audio lacks the skipped packet")
        XCTAssertTrue(result.hasIncompleteTranscriptCoverage)
        XCTAssertEqual(coverageReceipts(result).map(\.detail), [lostInputDetail])
        XCTAssertEqual(readBack?.transcriptIsComplete, false)
        XCTAssertEqual(coverageReceipts(readBack).map(\.detail), [lostInputDetail])
        XCTAssertEqual(readBack?.audioTracks.first?.health.droppedSampleCount, 1)
    }

    /// A new producer starts after a measured hole or right where the last one ended.
    func testTheBoundaryOfANewProducerCarriesTheMeasuredHole() async throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        for (start, hole) in [(1.6, 0.6), (1, nil), (0.2, nil)] as [(Double, Double?)] {
            let directory = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let writer = try MeetingAudioChunkWriter(track: self.makeMicrophoneTrack(chunks: []), sessionDirectory: directory,
                                                     chunkDuration: 60, eventHandler: { _ in })
            for (epoch, seconds) in [0, start].enumerated() {
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
                buffer.frameLength = 16_000
                try XCTUnwrap(buffer.floatChannelData?[0]).update(repeating: 0.02, count: 16_000)
                XCTAssertTrue(try writer.enqueue(XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(
                    from: buffer, presentationTime: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000))),
                    producerEpoch: UInt64(epoch)))
            }
            let boundaries = await writer.stop().chunks.flatMap(\.discontinuities)
            XCTAssertEqual(boundaries.map(\.kind), [.clockDiscontinuity], "\(start)")
            if let hole {
                XCTAssertEqual(try XCTUnwrap(boundaries.first?.gapSeconds), hole, accuracy: 0.001)
            } else {
                XCTAssertNil(boundaries.first?.gapSeconds, "\(start)")
            }
        }
    }

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeConfiguration(title: String = "Test") -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(
            mode: .inRoom,
            title: title,
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    private func makeTimebase() -> MeetingTimebaseMetadata {
        MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
    }

    private func makeMicrophoneTrack(chunks: [MeetingAudioChunk]) -> MeetingAudioTrack {
        MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "mic-1",
            sourceDisplayName: "Mic",
            format: nil,
            timebase: self.makeTimebase(),
            health: .waiting,
            chunks: chunks
        )
    }

    private func drainCaptureEvents() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// A smaller copy of the StubCaptureController in MeetingRecoveryTests.swift: these tests use only its
/// start and stop results and its event handler.
private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?
    private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?

    func emit(_ event: MeetingCaptureEvent) { self.eventHandler?(event) }

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.eventHandler = eventHandler
        return self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

@MainActor
private final class StubArbiter: MeetingAudioActivityArbitrating {
    private(set) var acquireCount = 0
    private(set) var releaseCount = 0
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        self.acquireCount += 1
        return MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async { self.releaseCount += 1 }
}

@MainActor
private final class MemoryCheckpointProcessingController: MeetingProcessingControlling {
    private(set) var validatedBackendIDs: [MeetingBackendID] = []
    private(set) var preparedSession: MeetingSession?
    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        // This explicit synthetic processor implements the memory checkpoint path under test.
        self.validatedBackendIDs.append(backendID)
        guard let descriptor = MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID) else {
            throw MeetingBackendError.unknownBackend(backendID)
        }
        return descriptor
    }
    private var operation: (@MainActor (MeetingPCMTranscriptBatch) async throws -> Void)?
    private(set) var cancelCount = 0
    var processError: Error?
    private(set) var processCount = 0
    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL, checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws { preparedSession = session; operation = checkpoint }
    func checkpoint(_ batch: MeetingPCMTranscriptBatch) async throws { try await operation?(batch) }
    var onCancel: (@MainActor () async -> Void)?
    func cancelMemoryAudio(sessionID: MeetingSessionID) async {
        cancelCount += 1
        await onCancel?()
        operation = nil
    }
    func process(session: MeetingSession, sessionDirectory: URL, progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        processCount += 1
        if let processError { throw processError }
        let attempt = MeetingProcessingAttempt(id: UUID(), startedAt: session.startedAt, completedAt: Date(), stage: .completed,
            pipelineVersion: 13, asrProvider: "synthetic", asrModel: "synthetic", languageCode: session.languageCode,
            diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil)
        return MeetingProcessingResult(speakers: session.speakers, segments: session.transcriptSegments, attempt: attempt)
    }
}
