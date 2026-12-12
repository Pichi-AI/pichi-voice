import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: notes typed while Stop drains a recording whose live transcription was deferred reach the stored
/// meeting and the session shown after Stop, whichever result Stop reaches. The processing stub types new
/// notes each time Stop waits on it: when Stop joins the live owner, and when the saved-audio pass runs.
/// The last notes are typed after Stop took its session snapshot.
///
/// The deferred partial result (errorCode "liveTranscriptionDeferred") is not reachable from Stop today:
/// a streaming deferral with saved audio takes the saved-audio pass, and the other deferrals end before
/// it. A streaming deferral with saved audio and live text is the recording that would reach it again,
/// so `savedAudioPass` and `failedSavedAudioPass` keep covering its notes if the routing changes.
@MainActor
final class MeetingDeferredStopNotesTests: XCTestCase {
    func testNotesTypedWhileADeferredStopDrainsAreKept() async throws {
        enum Scenario: CaseIterable { case afterRecording, streamingWithoutSavedAudio, savedAudioPass, failedSavedAudioPass }
        for scenario in Scenario.allCases {
            let streaming = scenario != .afterRecording
            let suite = "DeferredStopNotes.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsStore(defaults: defaults)
            let directory = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = MeetingSessionStore(rootDirectory: directory)
            let capture = StubCaptureController(), processing = DrainingProcessingController()
            let track = self.makeMicrophoneTrack(chunks: [])
            capture.startResult = .init(tracks: [track], firstPresentationTime: nil)
            let coordinator: MeetingSessionCoordinator
            if streaming {
                settings.selectedSpeechModel = .parakeetTDTv2
                settings.meetingTranscriptionBackendID = .productionDefault
                coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
                    audioArbiter: StubArbiter(), settings: settings, registeredModelsExistOnDisk: { _ in true })
            } else {
                // A missing recognizer defers speech at start while the retained recording continues.
                settings.selectedSpeechModel = .whisperTiny
                coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
                    audioArbiter: StubArbiter(), settings: settings,
                    validateRecordingModels: { throw MeetingModelInstaller.InstallError.wrongPackage },
                    registeredModelsExistOnDisk: { _ in false })
            }
            self.addTeardownBlock { @MainActor in await coordinator.shutdownForTermination() }
            var configuration = self.makeConfiguration()
            configuration.audioStorageMode = .retainedFiles
            if streaming { configuration.speakerProcessingMode = .streaming }
            configuration.languageCode = "en"
            let session = try await coordinator.startRecording(configuration: configuration)
            let sessionID = session.id
            XCTAssertEqual(session.events.contains { $0.kind == .liveTranscriptionDeferred }, !streaming, "\(scenario)")
            if streaming {
                let segment = MeetingTranscriptSegment(id: UUID(), start: .init(value: 0, timescale: 1),
                    end: .init(value: 1, timescale: 1), sourceTrackID: track.id, speakerID: nil,
                    text: "Live text", revision: 0, status: .final, overlap: .none, completeness: .complete)
                try await processing.checkpoint(.init(segments: [segment]))
            }
            var finalized = track
            if scenario != .streamingWithoutSavedAudio {
                finalized.chunks = [self.makeFinalizedChunk()]
                var withAudio = session
                withAudio.audioTracks = [finalized]
                try await self.writeFinalizedChunkFiles(of: withAudio, in: store)
            }
            // A streaming recording learns of its deferral from the Stop receipt.
            capture.stopResult = .init(tracks: [finalized], stoppedAt: session.startedAt.addingTimeInterval(2),
                                       transcriptionDeferred: streaming)
            if scenario == .failedSavedAudioPass { processing.processError = MeetingCoordinatorError.noRecoverableAudio }
            processing.onDrain = { [weak coordinator] count in
                do { _ = try await coordinator?.updateNotes(sessionID: sessionID, to: "Typed while Stop drains \(count)") }
                catch { XCTFail("\(scenario): notes typed while Stop drains are accepted: \(error)") }
            }

            let result: MeetingSession?
            do {
                result = try await coordinator.stopAndTranscribe()
            } catch MeetingCoordinatorError.retainedTranscriptionDeferred where scenario == .afterRecording {
                result = nil
            } catch MeetingCoordinatorError.noRecoverableAudio where scenario == .streamingWithoutSavedAudio {
                result = nil
            }
            processing.onDrain = nil

            let expectedState: MeetingSessionState = switch scenario {
            case .afterRecording, .failedSavedAudioPass: .interrupted
            case .streamingWithoutSavedAudio: .failed
            case .savedAudioPass: .completed
            }
            XCTAssertGreaterThan(processing.drainCount, 0, "\(scenario): Stop waited on processing")
            let notes = "Typed while Stop drains \(processing.drainCount)"
            XCTAssertEqual(result == nil, scenario == .afterRecording || scenario == .streamingWithoutSavedAudio, "\(scenario)")
            if let result {
                XCTAssertEqual(result.state, expectedState, "\(scenario)")
                XCTAssertEqual(result.notes, notes, "\(scenario): Stop returns the latest notes")
            }
            let shown = expectedState == .completed ? coordinator.latestCompletedSession : coordinator.activeSession
            XCTAssertEqual(shown?.id, sessionID, "\(scenario)")
            XCTAssertEqual(shown?.state, expectedState, "\(scenario)")
            XCTAssertEqual(shown?.notes, notes, "\(scenario): the session shown after Stop keeps the latest notes")
            let stored = try await store.load(id: sessionID)
            XCTAssertEqual(stored?.state, expectedState, "\(scenario)")
            XCTAssertEqual(stored?.notes, notes, "\(scenario): the stored meeting keeps the latest notes")
        }
    }

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingDeferredStopNotesTests-\(UUID().uuidString)", isDirectory: true)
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

    private func makeFinalizedChunk() -> MeetingAudioChunk {
        MeetingAudioChunk(
            id: UUID(),
            sequence: 0,
            relativeFilePath: "tracks/microphone/chunk_0.caf",
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [],
            sha256: "abc123",
            byteCount: 128,
            finalizationState: .finalized
        )
    }

    /// A finalized chunk of a real recording has its file on disk, and the store checks chunk files.
    private func writeFinalizedChunkFiles(of session: MeetingSession, in store: MeetingSessionStore) async throws {
        let sessionDirectory = try await store.sessionDirectory(for: session.id)
        for track in session.audioTracks {
            for chunk in track.chunks where chunk.finalizationState == .finalized {
                let fileURL = chunk.fileURL(relativeTo: sessionDirectory)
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
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                              firstPresentationTime: nil),
            health: .waiting,
            chunks: chunks
        )
    }
}

/// The start and stop results and event handler of the StubCaptureController in MeetingRecoveryTests.swift.
private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?
    private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?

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
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}

/// A memory checkpoint processor that calls `onDrain` with a running count each time Stop waits on it.
@MainActor
private final class DrainingProcessingController: MeetingProcessingControlling {
    private var operation: (@MainActor (MeetingPCMTranscriptBatch) async throws -> Void)?
    var processError: Error?
    var onDrain: (@MainActor (Int) async -> Void)?
    private(set) var drainCount = 0

    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        guard let descriptor = MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID) else {
            throw MeetingBackendError.unknownBackend(backendID)
        }
        return descriptor
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL, checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws {
        self.operation = checkpoint
    }

    func checkpoint(_ batch: MeetingPCMTranscriptBatch) async throws { try await self.operation?(batch) }

    func cancelMemoryAudio(sessionID: MeetingSessionID) async {
        await self.drain()
        self.operation = nil
    }

    func process(session: MeetingSession, sessionDirectory: URL, progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        await self.drain()
        if let processError { throw processError }
        let attempt = MeetingProcessingAttempt(id: UUID(), startedAt: session.startedAt, completedAt: Date(), stage: .completed,
            pipelineVersion: 13, asrProvider: "synthetic", asrModel: "synthetic", languageCode: session.languageCode,
            diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil)
        return MeetingProcessingResult(speakers: session.speakers, segments: session.transcriptSegments, attempt: attempt)
    }

    private func drain() async {
        guard let onDrain else { return }
        self.drainCount += 1
        await onDrain(self.drainCount)
    }
}
