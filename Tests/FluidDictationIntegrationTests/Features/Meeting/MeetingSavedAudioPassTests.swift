import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Stop after a shed interval or a capture timing loss: one pass over the saved audio, and a stored
/// transcript that is complete only when that audio covers what live recognition missed. Moved from
/// MeetingRecoveryTests.swift, a parent file; the helpers below are local copies of its private ones.
@MainActor
final class MeetingSavedAudioPassTests: XCTestCase {
    /// Live recognition that shed an interval keeps running, so nothing is deferred while the
    /// meeting lasts. Stop then joins the live attempt and processes the saved audio once,
    /// as it does after a deferral: the stored transcript is complete, and a failed pass keeps
    /// the live text. Without saved audio the live result stays and is marked partial. A
    /// route coverage gap is not a shed interval and keeps its live attempt.
    func testShedIntervalTakesOneSavedAudioPassAtStop() async throws {
        enum Scenario: CaseIterable { case shedEvent, shedStopReceipt, failedPass, noSavedAudio, memoryOnlyStop, routeGap }
        for scenario in Scenario.allCases {
            let suite = "ShedSavedAudioPass.\(UUID().uuidString)"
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
            if scenario == .failedPass { processing.processError = MeetingCoordinatorError.noRecoverableAudio }
            let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
                audioArbiter: StubArbiter(), settings: settings, registeredModelsExistOnDisk: { _ in true })
            self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
            var configuration = self.makeConfiguration()
            configuration.audioStorageMode = scenario == .memoryOnlyStop ? .memoryOnly : .retainedFiles
            configuration.speakerProcessingMode = .streaming
            configuration.languageCode = "en"
            let session = try await coordinator.startRecording(configuration: configuration)
            let segment = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1),
                end: .init(value: 1, timescale: 1), sourceTrackID: track.id, speakerID: nil,
                text: "Live text", revision: 0, status: .final, overlap: .none, completeness: .complete)
            try await processing.checkpoint(.init(segments: [segment]))
            let detail = AppLocalization.text("Transcription can be retried from the saved audio.")
            func coverageReceipts(_ session: MeetingSession?) -> [MeetingSessionEvent] {
                session?.events.filter { $0.kind == .transcriptCoverageIncomplete } ?? []
            }
            let stopReportsShed = scenario == .shedStopReceipt || scenario == .memoryOnlyStop
            if !stopReportsShed {
                // Twice: one recording reports its coverage once, however many sources shed.
                for _ in 0..<2 {
                    capture.emit(scenario == .routeGap
                        ? .interrupted(kind: .transcriptCoverageIncomplete, trackID: track.id, detail: detail)
                        : .liveAudioShed(trackID: track.id, detail: detail))
                }
                await self.drainCaptureEvents()
                XCTAssertEqual(coordinator.state, .recording(session.id), "\(scenario): the recording is not degraded")
                XCTAssertEqual(coverageReceipts(coordinator.activeSession).map(\.detail), [detail], "\(scenario)")
                XCTAssertEqual(coverageReceipts(coordinator.activeSession).first?.trackID, track.id, "\(scenario)")
                XCTAssertEqual(coordinator.activeSession?.transcriptIsComplete, false, "\(scenario)")
                XCTAssertFalse(coordinator.activeSession?.events.contains { $0.kind == .liveTranscriptionDeferred } ?? true,
                               "\(scenario): live recognition keeps running")
                XCTAssertEqual(processing.cancelCount, 0, "\(scenario): the live attempt is untouched while recording")
            }
            var finalized = track
            if scenario != .noSavedAudio && scenario != .memoryOnlyStop {
                finalized.chunks = [self.makeFinalizedChunk()]
                var withAudio = session
                withAudio.audioTracks = [finalized]
                try await self.writeFinalizedChunkFiles(of: withAudio, in: store)
            }
            // The Stop receipt alone carries a shed interval the session owner has not seen yet.
            capture.stopResult = .init(
                tracks: [finalized],
                stoppedAt: session.startedAt.addingTimeInterval(2),
                liveCoverageIncomplete: stopReportsShed,
                liveAudioShed: stopReportsShed)
            let result = try await coordinator.stopAndTranscribe()
            let readBack = try await store.load(id: session.id)
            XCTAssertEqual(result.transcriptSegments, [segment], "\(scenario): the live text is never lost")
            XCTAssertEqual(readBack?.transcriptSegments, [segment], "\(scenario)")
            XCTAssertEqual(readBack?.state, result.state, "\(scenario)")
            XCTAssertFalse(result.events.contains { $0.kind == .liveTranscriptionDeferred }, "\(scenario)")
            XCTAssertEqual(processing.processCount, 1, "\(scenario): Stop processes the session exactly once")
            switch scenario {
            case .shedEvent, .shedStopReceipt:
                XCTAssertEqual(processing.cancelCount, 1, "\(scenario): the live attempt is joined before the saved-audio pass")
                XCTAssertEqual(result.state, .completed, "\(scenario)")
                XCTAssertEqual(result.transcriptIsComplete, true, "\(scenario): the saved audio covers the shed interval")
                XCTAssertTrue(coverageReceipts(result).isEmpty, "\(scenario): the receipt ends with the pass that covers it")
                XCTAssertEqual(readBack?.transcriptIsComplete, true, "\(scenario)")
            case .failedPass:
                XCTAssertEqual(processing.cancelCount, 1, "\(scenario)")
                XCTAssertEqual(result.state, .interrupted, "\(scenario): the live text stays and the pass can be retried")
                XCTAssertEqual(result.transcriptIsComplete, false, "\(scenario)")
                XCTAssertEqual(coverageReceipts(result).count, 1, "\(scenario)")
                XCTAssertTrue(result.hasRetryableAudio, "\(scenario)")
                processing.processError = nil
                let recovered = try await coordinator.retryProcessing(sessionID: session.id)
                XCTAssertEqual(recovered.state, .completed, "\(scenario)")
                XCTAssertEqual(recovered.transcriptIsComplete, true, "\(scenario)")
                XCTAssertTrue(coverageReceipts(recovered).isEmpty, "\(scenario)")
                XCTAssertEqual(processing.processCount, 2, "\(scenario)")
            case .noSavedAudio, .memoryOnlyStop, .routeGap:
                let message = scenario == .routeGap ? detail : AppLocalization.text("Some recorded audio was not transcribed.")
                XCTAssertEqual(coverageReceipts(result).map(\.detail), [message], "\(scenario)")
                XCTAssertEqual(coverageReceipts(readBack).map(\.detail), [message], "\(scenario)")
                XCTAssertEqual(processing.cancelCount, 0, "\(scenario): the live attempt is the only source of this transcript")
                XCTAssertEqual(result.state, .completed, "\(scenario)")
                XCTAssertEqual(result.transcriptIsComplete, false, "\(scenario)")
                XCTAssertEqual(coverageReceipts(result).count, 1, "\(scenario)")
            }
        }
    }

    /// A microphone packet the recording clock cannot place is dropped before the writer, so the saved
    /// audio lacks it as well. The writer counts that input as dropped. Whichever pass produces the
    /// stored transcript (the batch pass, the saved-audio pass after a shed or a deferral, the live
    /// attempt, or a later retry), the transcript stays incomplete with one receipt that does not
    /// promise recovery from the saved audio.
    ///
    /// The capture stub supplies the writer's dropped-input count, so the completeness checks here pin
    /// the coordinator rule and the receipt. That the runtimes raise the count is covered where they
    /// live: MeetingAudioChunkSkippedInputTests for the writer and the capture PCM probe for both runtimes.
    func testCaptureTimingLossKeepsEverySavedTranscriptIncomplete() async throws {
        enum Scenario: CaseIterable { case afterRecording, shedThenLoss, lossThenShed, streamingLiveAttempt, deferral }
        let lossDetail = AppLocalization.text("A moment of microphone audio was skipped. Recording continues.")
        let lostInputDetail = "Some captured audio was lost before it reached the saved recording."
        func coverageReceipts(_ session: MeetingSession?) -> [MeetingSessionEvent] {
            session?.events.filter { $0.kind == .transcriptCoverageIncomplete } ?? []
        }
        for scenario in Scenario.allCases {
            let suite = "CaptureTimingLoss.\(UUID().uuidString)"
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
            configuration.speakerProcessingMode = scenario == .afterRecording ? nil : .streaming
            configuration.languageCode = "en"
            let session = try await coordinator.startRecording(configuration: configuration)
            let segment = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1),
                end: .init(value: 1, timescale: 1), sourceTrackID: track.id, speakerID: nil,
                text: "Live text", revision: 0, status: .final, overlap: .none, completeness: .complete)
            if scenario != .afterRecording { try await processing.checkpoint(.init(segments: [segment])) }
            // What the capture runtime reports for one loss episode: the live receipt and the
            // writer's dropped-input count.
            var lost = track.health
            lost.status = .healthy
            lost.droppedSampleCount = 1
            let shed = MeetingCaptureEvent.liveAudioShed(trackID: track.id,
                detail: AppLocalization.text("Transcription can be retried from the saved audio."))
            if scenario == .shedThenLoss { capture.emit(shed) }
            capture.emit(.interrupted(kind: .transcriptCoverageIncomplete, trackID: track.id, detail: lossDetail))
            capture.emit(.trackHealth(trackID: track.id, health: lost))
            if scenario == .lossThenShed { capture.emit(shed) }
            await self.drainCaptureEvents()
            XCTAssertEqual(coordinator.state, .recording(session.id), "\(scenario): the recording continues")
            XCTAssertEqual(coordinator.activeSession?.transcriptIsComplete, false, "\(scenario)")
            var finalized = track
            finalized.health = lost
            finalized.chunks = [self.makeFinalizedChunk()]
            var withAudio = session
            withAudio.audioTracks = [finalized]
            try await self.writeFinalizedChunkFiles(of: withAudio, in: store)
            capture.stopResult = .init(tracks: [finalized], stoppedAt: session.startedAt.addingTimeInterval(2),
                transcriptionDeferred: scenario == .deferral, liveCoverageIncomplete: true,
                liveAudioShed: scenario == .shedThenLoss || scenario == .lossThenShed)
            let result = try await coordinator.stopAndTranscribe()
            let readBack = try await store.load(id: session.id)
            XCTAssertEqual(result.state, .completed, "\(scenario)")
            XCTAssertEqual(processing.processCount, 1, "\(scenario): Stop processes the session exactly once")
            XCTAssertEqual(processing.cancelCount, [.afterRecording, .streamingLiveAttempt].contains(scenario) ? 0 : 1,
                           "\(scenario): a shed or a deferral joins the live attempt and takes the saved-audio pass")
            XCTAssertEqual(result.transcriptIsComplete, false, "\(scenario): the saved audio cannot cover the lost packets")
            XCTAssertTrue(result.hasIncompleteTranscriptCoverage, "\(scenario)")
            XCTAssertEqual(coverageReceipts(result).map(\.detail), [lostInputDetail], "\(scenario)")
            XCTAssertEqual(readBack?.transcriptIsComplete, false, "\(scenario)")
            XCTAssertEqual(coverageReceipts(readBack).map(\.detail), [lostInputDetail], "\(scenario)")
            XCTAssertEqual(readBack?.audioTracks.first?.health.droppedSampleCount, 1, "\(scenario)")

            let retried = try await coordinator.retryProcessing(sessionID: session.id)
            let retriedReadBack = try await store.load(id: session.id)
            XCTAssertEqual(retried.state, .completed, "\(scenario)")
            XCTAssertEqual(retried.transcriptIsComplete, false, "\(scenario): a retry from saved audio cannot recover them")
            XCTAssertEqual(coverageReceipts(retried).map(\.detail), [lostInputDetail], "\(scenario)")
            XCTAssertEqual(retriedReadBack?.transcriptIsComplete, false, "\(scenario)")
            XCTAssertEqual(coverageReceipts(retriedReadBack).count, 1, "\(scenario)")
        }
    }

    private func drainCaptureEvents() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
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

    private func makeFinalizedChunk(
        sequence: Int = 0,
        path: String = "tracks/microphone/chunk_0.caf"
    ) -> MeetingAudioChunk {
        MeetingAudioChunk(
            id: UUID(),
            sequence: sequence,
            relativeFilePath: path,
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [],
            sha256: "abc123",
            byteCount: 128,
            finalizationState: .finalized
        )
    }

    /// A finalized chunk of a real recording has its file on disk, and the store checks chunk
    /// files when it restores a session. Fixtures that describe finalized audio write the files too.
    private func writeFinalizedChunkFiles(of session: MeetingSession, in store: MeetingSessionStore) async throws {
        try self.writeFinalizedChunkFiles(of: session, inSessionDirectory: try await store.sessionDirectory(for: session.id))
    }

    private func writeFinalizedChunkFiles(of session: MeetingSession, inSessionDirectory sessionDirectory: URL) throws {
        for track in session.audioTracks {
            for chunk in track.chunks where chunk.finalizationState == .finalized {
                let fileURL = chunk.fileURL(relativeTo: sessionDirectory)
                guard !FileManager.default.fileExists(atPath: fileURL.path) else { continue }
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 7, count: Int(max(chunk.byteCount, 1))).write(to: fileURL)
            }
        }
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
