import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a failed metadata save while a recording starts neither fails the start nor stops capture
/// (docs/development/recording-reliability.md). The parent's
/// `testNotesTypedDuringAFailedStartSurviveOnTheRecoverableOffer` now reaches its failed start by
/// cancellation, so Pichi's earlier adaptation of that test lives on here, with checks of the delayed
/// metadata, the continuing recording and the saved audio. The same rule at the other end of a recording:
/// notes typed while the finished meeting is saved survive a refused write. The fixture helpers, `EventRecorder` and
/// `GatedThrowingSaveStore` are the parent's, shared without `private`. The doubles below are smaller
/// copies of the private ones in MeetingRecoveryTests.swift, a parent file: other Pichi files declare
/// private doubles with the same names, so the parent's stay private.
extension MeetingRecoveryTests {
    func testNotesAndAudioSurviveAFailedMetadataSaveWhileRecordingContinues() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GatedThrowingSaveStore(inner: MeetingSessionStore(rootDirectory: dir), recorder: EventRecorder())
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        capture.onStart = { @MainActor in
            guard let id = coordinator.activeSession?.id else { return XCTFail("Start must publish the session first") }
            do { _ = try await coordinator.updateNotes(sessionID: id, to: "typed while preparing") } catch { XCTFail("\(error)") }
            capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        }
        capture.onStop = { @MainActor in
            guard let id = coordinator.activeSession?.id else { return XCTFail("The failing start must still own the session") }
            do { _ = try await coordinator.updateNotes(sessionID: id, to: "typed while start failed") } catch { XCTFail("\(error)") }
        }
        // The first save is the recording-state save after capture.start.
        await store.throwOnNextSave()
        // Pichi: a failed metadata save does not stop capture (docs/development/recording-reliability.md),
        // so the start succeeds; the notes typed while starting and while stopping must still be saved.
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        XCTAssertEqual(coordinator.activeSession?.notes, "typed while preparing")
        // The failed save is reported as delayed metadata, and capture goes on in a degraded recording.
        XCTAssertTrue(started.events.contains { $0.kind == .metadataPersistenceDelayed })
        XCTAssertEqual(coordinator.state, .recordingDegraded(started.id))
        XCTAssertEqual(capture.stopCount, 0)
        // Capture has written its chunk; the store restores finalized audio only from that file.
        try self.writeFinalizedChunkFiles(of: started, inSessionDirectory: try await store.sessionDirectory(for: started.id))
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(completed.notes, "typed while start failed")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.notes, "typed while start failed")
        XCTAssertEqual(reloaded?.hasFinalizedAudio, true)
    }

    /// No later step writes notes again, so a refused write of them must fail the pipeline: only its
    /// failure save still carries them to the disk. The audio stays, and a retry finishes the meeting.
    func testNotesTypedDuringTheFinalSaveSurviveARefusedWrite() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RefusedNotesStore(inner: MeetingSessionStore(rootDirectory: dir))
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: StubProcessingController(), audioArbiter: StubArbiter())
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        try self.writeFinalizedChunkFiles(of: started, inSessionDirectory: try await store.sessionDirectory(for: started.id))
        await store.typeNotesDuringTheFinalSave { @MainActor in
            do { _ = try await coordinator.updateNotes(sessionID: started.id, to: "typed during the final save") } catch { XCTFail("\(error)") }
        }

        do {
            _ = try await coordinator.stopAndTranscribe()
            XCTFail("Notes that did not reach the disk must not end in a finished meeting")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteUnknown)
        }
        let refusedWrites = await store.refusedWrites
        XCTAssertEqual(refusedWrites, 1)
        let failed = try await store.load(id: started.id)
        XCTAssertEqual(failed?.notes, "typed during the final save")
        XCTAssertEqual(failed?.hasFinalizedAudio, true)

        let completed = try await coordinator.retryProcessing(sessionID: started.id)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.notes, "typed during the final save")
        let reloaded = try await store.load(id: started.id)
        XCTAssertEqual(reloaded?.state, .completed)
        XCTAssertEqual(reloaded?.notes, "typed during the final save")
    }
}

/// Runs a step inside the first save of a finished meeting, then refuses the next write.
private actor RefusedNotesStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private var typeNotes: (@Sendable () async -> Void)?
    private var refusesNextSave = false
    private(set) var refusedWrites = 0

    init(inner: MeetingSessionStore) { self.inner = inner }

    func typeNotesDuringTheFinalSave(_ step: @escaping @Sendable () async -> Void) { self.typeNotes = step }

    func create(_ session: MeetingSession) async throws { try await self.inner.create(session) }

    func save(_ session: MeetingSession) async throws {
        if self.refusesNextSave {
            self.refusesNextSave = false
            self.refusedWrites += 1
            throw CocoaError(.fileWriteUnknown)
        }
        try await self.inner.save(session)
        guard session.state == .completed, let typeNotes = self.typeNotes else { return }
        self.typeNotes = nil
        await typeNotes()
        self.refusesNextSave = true
    }

    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await self.inner.load(id: id) }
    func loadAll() async throws -> [MeetingSession] { try await self.inner.loadAll() }
    func loadRecoverable() async throws -> [MeetingSession] { try await self.inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await self.inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
        try await self.inner.existingSessionDirectory(for: id)
    }

    func delete(id: MeetingSessionID) async throws { try await self.inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await self.inner.deleteAudioFiles(for: id) }
}

private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?
    var onStart: (@Sendable () async -> Void)?
    var onStop: (@Sendable () async throws -> Void)?
    private(set) var stopCount = 0

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        await self.onStart?()
        return self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        self.stopCount += 1
        try await self.onStop?()
        return self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

@MainActor
private final class StubProcessingController: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        MeetingProcessingResult(
            speakers: [],
            segments: [],
            attempt: MeetingProcessingAttempt(
                id: UUID(),
                startedAt: Date(),
                completedAt: Date(),
                stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: nil,
                asrModel: nil,
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )
        )
    }
}

@MainActor
private final class StubArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}
