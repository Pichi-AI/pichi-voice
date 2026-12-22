import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import SwiftUI
import XCTest

/// The meetings window after Stop: the meeting being processed keeps its title editor, and work on one
/// meeting does not lock the others. The first eight tests moved from MeetingRecoveryTests.swift, a parent
/// file; the helpers below are trimmed copies of its private ones.
@MainActor
final class MeetingWindowAfterStopTests: XCTestCase {
    private var settings: SettingsStore!

    override func setUp() async throws {
        try await super.setUp()
        let suite = "MeetingWindowAfterStopTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(SettingsStore.SpeechModel.parakeetTDTv2.rawValue, forKey: SettingsStore.Keys.selectedSpeechModel)
        defaults.set(MeetingBackendID.productionDefault.rawValue, forKey: SettingsStore.Keys.meetingTranscriptionBackendID)
        self.settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        self.addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    }

    /// The window after Stop no longer locks the title: the edit survives the pipeline's own
    /// writes and wins over automatic naming, which only replaces default titles.
    func testRenameDuringProcessingSurvivesCompletionAndAutomaticNaming() async throws {
        // The control run proves this fixture is named automatically when nobody renames it.
        for renames in [false, true] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            var session = self.makeCorrectionSession(state: .interrupted).session
            session.defaultTitleBase = "Meeting"
            session.endedAt = session.startedAt.addingTimeInterval(1_800)
            try await store.create(session)
            try await self.writeFinalizedChunkFiles(of: session, in: store)
            let processing = GatedProcessingController()
            var namedSegment = session.transcriptSegments[0]
            namedSegment.text = String(repeating: "Я думаю о вопросе, почему возникает этот вопрос. ", count: 60)
            processing.completedSegments = [namedSegment]
            processing.completedSpeakers = session.speakers
            let coordinator = self.makeCoordinator(store: store, processing: processing)
            let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
            try await self.waitForProcessing(coordinator)
            XCTAssertFalse(coordinator.isQuiescent)
            XCTAssertTrue(coordinator.canRenameSession(session.id), "Processing must not lock the title")

            if renames {
                let renamed = try await coordinator.renameSession(sessionID: session.id, to: "  Бюджет на квартал  ")
                XCTAssertEqual(renamed.title, "Бюджет на квартал")
                XCTAssertNil(renamed.defaultTitleBase)
                XCTAssertEqual(coordinator.activeSession?.title, "Бюджет на квартал")
                XCTAssertTrue(coordinator.isProcessing, "Renaming must not interrupt processing")
            }

            processing.openGate()
            let completed = try await retry.value
            XCTAssertEqual(completed.state, .completed)
            XCTAssertEqual(completed.transcriptSegments.map(\.text), [namedSegment.text])
            let saved = try await store.load(id: session.id)
            XCTAssertEqual(saved?.state, .completed)
            XCTAssertEqual(saved?.transcriptSegments.map(\.text), [namedSegment.text])
            if renames {
                XCTAssertEqual(completed.title, "Бюджет на квартал")
                XCTAssertNil(completed.automaticTitle, "Automatic naming must keep a title the user chose")
                XCTAssertEqual(saved?.title, "Бюджет на квартал")
                XCTAssertNil(saved?.defaultTitleBase)
            } else {
                XCTAssertNotNil(completed.automaticTitle, "Without a rename the fixture must be named automatically")
                XCTAssertNotEqual(saved?.title, session.title)
            }
        }
    }

    /// A title set while the pipeline's own save is pending is written after it, and that
    /// newer copy keeps the final transcript and terminal state.
    func testRenameWhilePipelineSaveIsPendingKeepsTranscriptAndTitle() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inner = MeetingSessionStore(rootDirectory: dir)
        let store = GatedSaveStore(inner: inner)
        var session = self.makeCorrectionSession(state: .interrupted).session
        session.endedAt = session.startedAt.addingTimeInterval(600)
        try await inner.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: inner)
        let processing = GatedProcessingController()
        var finalSegment = session.transcriptSegments[0]
        finalSegment.text = "Final transcript after processing"
        processing.completedSegments = [finalSegment]
        processing.completedSpeakers = session.speakers
        let arbiter = GatedReleaseArbiter()
        let coordinator = self.makeCoordinator(store: store, processing: processing, arbiter: arbiter)
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
        try await self.waitForProcessing(coordinator)

        await store.holdCompletedSaves()
        arbiter.isOpen = false
        processing.openGate()
        try await self.waitUntil("The pipeline must be inside the save of its finished copy") { await store.isHolding }
        let blockedSaves = await store.saveCount
        _ = try await coordinator.renameSession(sessionID: session.id, to: "Renamed during save")
        await store.openGate()

        // Before handback ends, the pipeline's own writes must already hold the title: a save
        // that started before the rename is followed by one carrying it.
        try await self.waitUntil("Handback must follow the pipeline's writes") { arbiter.isReleasing }
        let beforeRelease = try await store.load(id: session.id)
        XCTAssertEqual(beforeRelease?.title, "Renamed during save")
        XCTAssertEqual(beforeRelease?.state, .completed)
        let savesAfterRename = await store.saveCount
        XCTAssertGreaterThan(savesAfterRename, blockedSaves, "The edit needs a write after the blocked one")
        arbiter.open()

        let completed = try await retry.value
        XCTAssertEqual(completed.title, "Renamed during save")
        XCTAssertEqual(completed.state, .completed)
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .completed, "The title must never be written from an older snapshot")
        XCTAssertEqual(saved?.title, "Renamed during save")
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), ["Final transcript after processing"])
    }

    /// After the failure write the session waits for audio handback; a title set then is
    /// saved once the retry releases the session instead of being dropped.
    func testRenameDuringFailureHandbackIsSavedWhenRetryReleasesSession() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let processing = GatedProcessingController()
        processing.failure = NSError(domain: "MeetingProbe", code: 10)
        processing.openGate()
        let arbiter = GatedReleaseArbiter()
        let coordinator = self.makeCoordinator(store: store, processing: processing, arbiter: arbiter)
        arbiter.isOpen = false
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
        try await self.waitUntil("Retry must be waiting for audio handback") { arbiter.isReleasing }
        XCTAssertTrue(coordinator.canRenameSession(session.id))

        _ = try await coordinator.renameSession(sessionID: session.id, to: "Renamed during handback")
        XCTAssertEqual(coordinator.activeSession?.title, "Renamed during handback")
        let beforeRelease = try await store.load(id: session.id)
        XCTAssertNotEqual(beforeRelease?.title, "Renamed during handback", "No disk write while the retry owns the session")

        arbiter.open()
        do {
            _ = try await retry.value
            XCTFail("The fixture's processing fails")
        } catch {}
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.title, "Renamed during handback")
        XCTAssertNil(saved?.defaultTitleBase)
        XCTAssertEqual(saved?.state, beforeRelease?.state, "The late title write keeps the failure outcome")
        XCTAssertEqual(coordinator.activeSession?.title, "Renamed during handback")
    }

    /// The Stop path keeps the same guarantees as a retry: rename while stopping and processing,
    /// and other meetings stay editable during capture and Stop.
    func testStopPathKeepsRenameAndOtherMeetingsAvailable() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let (other, segmentID) = self.makeCorrectionSession(state: .completed)
        try await store.create(other)
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        let processing = GatedProcessingController()
        // Stop shows processing at the pipeline's first progress report, as the real one sends.
        processing.stageBeforeGate = .transcribing
        let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing)
        let started = try await coordinator.startRecording(configuration: self.makeRecordingConfiguration())
        XCTAssertEqual(coordinator.state, .recordingDegraded(started.id), "The recording must run without preparing a model")
        // Startup retention maintenance may hold every meeting for a moment.
        try await self.waitUntil("Recording one meeting must not lock another") { coordinator.canMutateSession(other.id) }
        XCTAssertFalse(coordinator.canMutateSession(started.id))
        _ = try await coordinator.editTranscriptText(sessionID: other.id, segmentID: segmentID,
            text: "Edited while recording", expectedRevision: 1)

        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let stop = Task { try await coordinator.stopAndTranscribe() }
        try await self.waitForProcessing(coordinator)
        XCTAssertTrue(processing.didStart)
        XCTAssertTrue(coordinator.isPipelineSession(started.id))
        XCTAssertTrue(coordinator.canRenameSession(started.id))
        XCTAssertFalse(coordinator.canMutateSession(started.id), "Stop still owns its transcript")
        XCTAssertTrue(coordinator.canMutateSession(other.id))
        _ = try await coordinator.renameSession(sessionID: started.id, to: "Renamed after Stop")
        _ = try await coordinator.renameSession(sessionID: other.id, to: "Other renamed during Stop")
        await XCTAssertThrowsErrorAsync(try await coordinator.deleteSession(id: started.id))

        processing.openGate()
        let completed = try await stop.value
        XCTAssertEqual(completed.title, "Renamed after Stop")
        XCTAssertFalse(coordinator.isPipelineSession(started.id))
        let saved = try await store.load(id: started.id)
        XCTAssertEqual(saved?.state, .completed)
        XCTAssertEqual(saved?.title, "Renamed after Stop")
        let savedOther = try await store.load(id: other.id)
        XCTAssertEqual(savedOther?.title, "Other renamed during Stop")
        XCTAssertEqual(savedOther?.transcriptSegments.first { $0.id == segmentID }?.text, "Edited while recording")
    }

    /// Quitting while the completed meeting waits for handback must not drop a title that
    /// exists only in memory: termination saves it after joining the pipeline.
    func testTerminationDuringHandbackSavesPendingTitle() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let processing = GatedProcessingController()
        processing.openGate()
        let arbiter = GatedReleaseArbiter()
        let coordinator = self.makeCoordinator(store: store, processing: processing, arbiter: arbiter)
        arbiter.isOpen = false
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
        try await self.waitUntil("The completed retry must be waiting for handback") { arbiter.isReleasing }
        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(coordinator.latestCompletedSession?.id, session.id)

        _ = try await coordinator.renameSession(sessionID: session.id, to: "Renamed before quitting")
        XCTAssertEqual(coordinator.latestCompletedSession?.title, "Renamed before quitting")
        let shutdown = Task { await coordinator.shutdownForTermination() }
        try await Task.sleep(nanoseconds: 20_000_000)
        arbiter.open()
        await shutdown.value
        _ = try? await retry.value

        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .completed)
        XCTAssertEqual(saved?.title, "Renamed before quitting")
    }

    /// The page asks the coordinator per meeting, so the processing canvas offers a title
    /// editor whose edit reaches the running pipeline's session.
    func testProcessingCanvasRenameReachesCoordinatorWhileBusy() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        let processing = GatedProcessingController()
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
        try await self.waitForProcessing(coordinator)
        let active = try XCTUnwrap(coordinator.activeSession)
        var renames: [Task<Void, Error>] = []
        let canvas = MeetingTranscriptionCanvas(
            setupDraft: .constant(MeetingTranscriptionSetupDraft()),
            state: .processing(session: active, stage: .transcribing),
            applications: [], microphones: [], readiness: .checking, errorMessage: nil,
            notes: self.makeUnsavedNotesModel(),
            onStart: {}, onStop: {}, onRetrySession: { _ in }, onRevealAudio: { _ in }, onRecordAgain: { _ in },
            onCopyTranscript: { _, _ in }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _, _ in },
            onNameUnknownSegment: { _, _, _ in }, onUndoCorrection: { _ in false },
            onRenameSession: { session, title in
                renames.append(Task { _ = try await coordinator.renameSession(sessionID: session.id, to: title) })
            },
            onAssignSpeakers: { _, _ in nil }, canUndoCorrection: { _ in false },
            isQuiescent: coordinator.isQuiescent,
            canRenameSession: { coordinator.canRenameSession($0) },
            onRepairSetup: {}, isRetrying: true, onCloseSelection: nil
        )
        XCTAssertFalse(canvas.isQuiescent, "The fixture must exercise the busy page")
        let rename = try XCTUnwrap(canvas.renameAction(for: active), "Processing must offer the title editor")
        rename("Planning while processing")
        for task in renames { try await task.value }
        XCTAssertEqual(coordinator.activeSession?.title, "Planning while processing")

        let legacy = MeetingTranscriptionCanvas(
            setupDraft: .constant(MeetingTranscriptionSetupDraft()),
            state: .processing(session: active, stage: .transcribing),
            applications: [], microphones: [], readiness: .checking, errorMessage: nil,
            notes: self.makeUnsavedNotesModel(),
            onStart: {}, onStop: {}, onRetrySession: { _ in }, onRevealAudio: { _ in }, onRecordAgain: { _ in },
            onCopyTranscript: { _, _ in }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _, _ in },
            onNameUnknownSegment: { _, _, _ in }, onUndoCorrection: { _ in false }, onRenameSession: { _, _ in },
            onAssignSpeakers: { _, _ in nil }, canUndoCorrection: { _ in false }, isQuiescent: false,
            onRepairSetup: {}, isRetrying: true, onCloseSelection: nil
        )
        XCTAssertNil(legacy.renameAction(for: active), "Without an availability source the editor stays off")

        processing.openGate()
        let completed = try await retry.value
        XCTAssertEqual(completed.title, "Planning while processing")
    }

    func testResultCanvasRenameFollowsSessionAvailabilityNotPageQuiescence() {
        let session = self.makeCorrectionSession(state: .completed).session
        func canvas(isQuiescent: Bool, canRename: Bool?) -> MeetingResultCanvas {
            MeetingResultCanvas(session: session, isQuiescent: isQuiescent, canUndo: false,
                notes: self.makeUnsavedNotesModel(), canRename: canRename,
                onCopyTranscript: { _, _ in }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
                onNameUnknownSegment: { _, _ in }, onUndo: { false }, onRenameSession: { _ in },
                onAssignSpeakers: { _ in nil }, onClose: nil)
        }
        XCTAssertTrue(canvas(isQuiescent: false, canRename: true).isRenameEnabled,
                      "Model handback or another meeting's work must not lock this title")
        XCTAssertFalse(canvas(isQuiescent: true, canRename: false).isRenameEnabled)
        XCTAssertFalse(canvas(isQuiescent: false, canRename: nil).isRenameEnabled)
        XCTAssertTrue(canvas(isQuiescent: true, canRename: nil).isRenameEnabled)
    }

    /// Processing one meeting holds only that meeting: another saved meeting can be renamed,
    /// corrected, undone and deleted meanwhile, while the processed one stays refused.
    func testProcessingOneMeetingLeavesOtherMeetingsEditable() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let processed = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        try await store.create(processed)
        try await self.writeFinalizedChunkFiles(of: processed, in: store)
        let (other, segmentID) = self.makeCorrectionSession(state: .completed)
        try await store.create(other)
        let removable = self.makeCorrectionSession(state: .completed).session
        try await store.create(removable)
        let processing = GatedProcessingController()
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        let retry = Task { try await coordinator.retryProcessing(sessionID: processed.id) }
        try await self.waitForProcessing(coordinator)
        XCTAssertFalse(coordinator.isQuiescent, "Processing still holds the page-wide actions")

        XCTAssertTrue(coordinator.canMutateSession(other.id))
        XCTAssertTrue(coordinator.canRenameSession(other.id))
        XCTAssertFalse(coordinator.canMutateSession(processed.id))
        let renamed = try await coordinator.renameSession(sessionID: other.id, to: "Renamed during another transcription")
        XCTAssertEqual(renamed.title, "Renamed during another transcription")
        let edited = try await coordinator.editTranscriptText(sessionID: other.id, segmentID: segmentID,
            text: "Corrected while busy", expectedRevision: 1)
        XCTAssertEqual(edited.transcriptSegments.first { $0.id == segmentID }?.text, "Corrected while busy")
        XCTAssertTrue(coordinator.canUndoCorrection(sessionID: other.id))
        let undone = try await coordinator.undoTranscriptCorrection(sessionID: other.id)
        XCTAssertNotEqual(undone.transcriptSegments.first { $0.id == segmentID }?.text, "Corrected while busy")
        try await coordinator.deleteSession(id: removable.id)
        let deleted = try await store.load(id: removable.id)
        XCTAssertNil(deleted)

        await XCTAssertThrowsErrorAsync(try await coordinator.deleteSession(id: processed.id))
        await XCTAssertThrowsErrorAsync(try await coordinator.deleteAudio(sessionID: processed.id))
        XCTAssertTrue(coordinator.isProcessing, "Work on other meetings must not disturb processing")

        processing.openGate()
        let completed = try await retry.value
        XCTAssertEqual(completed.state, .completed)
        let saved = try await store.load(id: other.id)
        XCTAssertEqual(saved?.title, "Renamed during another transcription")
    }

    private func waitUntil(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @MainActor () async -> Bool
    ) async throws {
        for _ in 0..<10_000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail(message, file: file, line: line)
        throw NSError(domain: "MeetingWindowAfterStopTestsTimeout", code: 1)
    }

    private func makeUnsavedNotesModel() -> MeetingNotesModel {
        MeetingNotesModel { _, _ in
            XCTFail("Rendering must not save notes")
            throw CancellationError()
        }
    }

    private func waitForProcessing(_ coordinator: MeetingSessionCoordinator) async throws {
        try await self.waitUntil("Processing did not start") {
            if case .processing = coordinator.state { return true }
            return false
        }
    }

    /// Speech is deferred at start, as on a Mac without the model, so no test starts a download.
    private func makeCoordinator(
        store: any MeetingSessionStoring,
        capture: StubCaptureController? = nil,
        processing: GatedProcessingController,
        arbiter: GatedReleaseArbiter? = nil
    ) -> MeetingSessionCoordinator {
        MeetingSessionCoordinator(
            store: store,
            capture: capture ?? StubCaptureController(),
            processing: processing,
            audioArbiter: arbiter ?? GatedReleaseArbiter(),
            settings: self.settings,
            validateRecordingModels: { throw NSError(domain: "MeetingProbe", code: 9) },
            registeredModelsExistOnDisk: { _ in false }
        )
    }

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingWindowAfterStopTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeConfiguration() -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(
            mode: .inRoom,
            title: "Test",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    /// After a deferred start only streaming mode transcribes the saved audio at Stop.
    private func makeRecordingConfiguration() -> MeetingCaptureConfiguration {
        var configuration = self.makeConfiguration()
        configuration.speakerProcessingMode = .streaming
        return configuration
    }

    private func makeTimebase() -> MeetingTimebaseMetadata {
        MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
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

    /// The store checks chunk files when it restores a session, so finalized audio has them on disk.
    private func writeFinalizedChunkFiles(of session: MeetingSession, in store: MeetingSessionStore) async throws {
        let directory = try await store.sessionDirectory(for: session.id)
        for chunk in session.audioTracks.flatMap(\.chunks) {
            let fileURL = chunk.fileURL(relativeTo: directory)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: Int(chunk.byteCount)).write(to: fileURL)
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

    private func makeSession(state: MeetingSessionState, endedAt: Date, audioTracks: [MeetingAudioTrack]) -> MeetingSession {
        let startedAt = Date(timeIntervalSinceNow: -3600)
        var session = MeetingSession(configuration: self.makeConfiguration(), startedAt: startedAt, timebase: self.makeTimebase())
        session.state = state
        session.endedAt = endedAt
        session.audioTracks = audioTracks
        session.updatedAt = startedAt
        return session
    }

    private func makeSpeaker(name: String) -> MeetingSessionSpeaker {
        MeetingSessionSpeaker(
            id: UUID(),
            displayName: name,
            diarizationClusterID: nil,
            trackKind: .microphone,
            isLocalUser: false,
            identityCandidates: []
        )
    }

    /// A session with two speakers and one segment, "Hello" at revision 1, on the first of them.
    private func makeCorrectionSession(state: MeetingSessionState) -> (session: MeetingSession, segmentID: MeetingTranscriptSegmentID) {
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        var session = self.makeSession(state: state, endedAt: Date(), audioTracks: [track])
        session.speakers = [self.makeSpeaker(name: "Speaker A"), self.makeSpeaker(name: "Speaker B")]
        let segment = MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: 0, timescale: 1000),
            end: MeetingMediaTime(value: 1000, timescale: 1000),
            sourceTrackID: track.id,
            speakerID: session.speakers[0].id,
            text: "Hello",
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete
        )
        session.transcriptSegments = [segment]
        return (session, segment.id)
    }
}

/// XCTAssertThrowsError has no async overload; this bridges an async throwing expression.
private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error to be thrown", file: file, line: line)
    } catch {}
}

private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

/// Blocks `process(...)` until `openGate()` is called, so tests can inspect mid-flight state.
@MainActor
private final class GatedProcessingController: MeetingProcessingControlling {
    private(set) var didStart = false
    var completedSegments: [MeetingTranscriptSegment] = []
    var completedSpeakers: [MeetingSessionSpeaker] = []
    var stageBeforeGate: MeetingProcessingStage?
    /// Thrown behind the gate instead of returning the result.
    var failure: Error?
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    func openGate() {
        self.isOpen = true
        self.continuation?.resume()
        self.continuation = nil
    }

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        self.didStart = true
        if let stageBeforeGate { progress(stageBeforeGate) }
        // Mirrors the real pipeline's convention of reusing the still-open attempt's id.
        let attemptID = session.processingAttempts.last(where: { $0.completedAt == nil })?.id ?? UUID()
        if !self.isOpen {
            await withCheckedContinuation { self.continuation = $0 }
        }
        if let failure { throw failure }
        return MeetingProcessingResult(
            speakers: self.completedSpeakers,
            segments: self.completedSegments,
            attempt: MeetingProcessingAttempt(
                id: attemptID,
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

/// Parks lease release, the point where the shipping app restores the dictation model.
@MainActor
private final class GatedReleaseArbiter: MeetingAudioActivityArbitrating {
    var isOpen = true
    private(set) var isReleasing = false
    private var continuation: CheckedContinuation<Void, Never>?

    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {
        guard !self.isOpen else { return }
        self.isReleasing = true
        await withCheckedContinuation { self.continuation = $0 }
        self.isReleasing = false
    }

    func open() {
        self.isOpen = true
        self.continuation?.resume()
        self.continuation = nil
    }
}

/// A real store whose write of a finished meeting can be held, so a test can act inside that save.
private actor GatedSaveStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private var holdsCompletedSaves = false
    private var heldSave: CheckedContinuation<Void, Never>?
    private(set) var saveCount = 0
    var isHolding: Bool { self.heldSave != nil }

    init(inner: MeetingSessionStore) { self.inner = inner }

    func holdCompletedSaves() { self.holdsCompletedSaves = true }
    func openGate() {
        self.holdsCompletedSaves = false
        self.heldSave?.resume()
        self.heldSave = nil
    }

    func save(_ session: MeetingSession) async throws {
        self.saveCount += 1
        if self.holdsCompletedSaves, session.state == .completed {
            await withCheckedContinuation { self.heldSave = $0 }
        }
        try await self.inner.save(session)
    }

    func create(_ session: MeetingSession) async throws { try await self.inner.create(session) }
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
