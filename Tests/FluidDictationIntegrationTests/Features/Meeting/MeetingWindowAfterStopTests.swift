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
        // The control run proves this fixture is named automatically when nobody renames it. Return in the untouched
        // title field submits the default name as it is shown, which must change nothing either.
        enum Edit: CaseIterable { case none, untouched, typed }
        for edit in Edit.allCases {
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

            switch edit {
            case .none:
                break
            case .untouched:
                let shown = try XCTUnwrap(coordinator.activeSession).displayTitle
                let unchanged = try await coordinator.renameSession(sessionID: session.id, to: shown)
                XCTAssertEqual(unchanged.defaultTitleBase, "Meeting", "The shown default name is not a typed one")
                XCTAssertEqual(coordinator.activeSession?.defaultTitleBase, "Meeting")
            case .typed:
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
            if edit == .typed {
                XCTAssertEqual(completed.title, "Бюджет на квартал")
                XCTAssertNil(completed.automaticTitle, "Automatic naming must keep a title the user chose")
                XCTAssertEqual(saved?.title, "Бюджет на квартал")
                XCTAssertNil(saved?.defaultTitleBase)
            } else {
                XCTAssertNotNil(completed.automaticTitle, "\(edit): without a typed name the meeting is named automatically")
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
        try await self.waitUntil("The title is on disk before the retry releases the session") {
            (try? await store.load(id: session.id))?.title == "Renamed during handback"
        }
        let beforeRelease = try await store.load(id: session.id)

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
        // The page shows processing as soon as the microphone is closed, before the pipeline has the audio.
        try await self.waitUntil("The transcription must start") { processing.didStart }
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
    /// exists only in memory: termination saves it after joining the pipeline. The retry's caller
    /// would save it as well, so the test holds that caller, which may not resume before the app exits.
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
        let callerExecutor = HoldableTaskExecutor()
        let retry = Task(executorPreference: callerExecutor) { @MainActor in
            try await coordinator.retryProcessing(sessionID: session.id)
        }
        try await self.waitUntil("The completed retry must be waiting for handback") { arbiter.isReleasing }
        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(coordinator.latestCompletedSession?.id, session.id)

        _ = try await coordinator.renameSession(sessionID: session.id, to: "Renamed before quitting")
        XCTAssertEqual(coordinator.latestCompletedSession?.title, "Renamed before quitting")
        let shutdown = Task { await coordinator.shutdownForTermination() }
        try await self.waitUntil("Quitting must take the meeting over") { !coordinator.canRenameSession(session.id) }
        // Read now, assert after the release: a test that stops here would deallocate a suspended queue.
        callerExecutor.hold()
        arbiter.open()
        await shutdown.value
        let callerIsHeld = coordinator.isPipelineSession(session.id)
        let atExit = try? await store.load(id: session.id)
        callerExecutor.release()
        _ = try? await retry.value

        XCTAssertTrue(callerIsHeld, "Only termination may have saved the title")
        XCTAssertEqual(atExit?.state, .completed)
        XCTAssertEqual(atExit?.title, "Renamed before quitting")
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
            setupDraft: .constant(MeetingTranscriptionSetupDraft(settings: self.settings)),
            state: .processing(session: active, stage: .transcribing),
            applications: [], microphones: [], readiness: .checking, errorMessage: nil,
            notes: self.makeUnsavedNotesModel(),
            onStart: {}, onStop: {}, onRetrySession: { _ in }, onRevealAudio: { _ in }, onRecordAgain: { _ in },
            onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _, _ in },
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
            setupDraft: .constant(MeetingTranscriptionSetupDraft(settings: self.settings)),
            state: .processing(session: active, stage: .transcribing),
            applications: [], microphones: [], readiness: .checking, errorMessage: nil,
            notes: self.makeUnsavedNotesModel(),
            onStart: {}, onStop: {}, onRetrySession: { _ in }, onRevealAudio: { _ in }, onRecordAgain: { _ in },
            onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _, _ in },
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
                onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
                onNameUnknownSegment: { _, _ in }, onUndo: { false }, onRenameSession: { _ in },
                onAssignSpeakers: { _ in nil }, onClose: nil)
        }
        XCTAssertTrue(canvas(isQuiescent: false, canRename: true).isRenameEnabled,
                      "Model handback or another meeting's work must not lock this title")
        XCTAssertFalse(canvas(isQuiescent: true, canRename: false).isRenameEnabled)
        XCTAssertFalse(canvas(isQuiescent: false, canRename: nil).isRenameEnabled)
        XCTAssertTrue(canvas(isQuiescent: true, canRename: nil).isRenameEnabled)
    }

    /// The page of a waiting meeting offers the same split as the coordinator.
    func testResultCanvasOfAWaitingMeetingLocksOnlyCorrections() {
        let session = self.makeCorrectionSession(state: .completed).session
        for isWaiting in [false, true] {
            let canvas = MeetingResultCanvas(session: session, isQuiescent: false, canUndo: true,
                notes: self.makeUnsavedNotesModel(), canRename: true, canEdit: true, isWaiting: isWaiting,
                onCopyTranscript: { _, _ in true }, onExportTranscript: { _, _, _ in }, onReassignSegments: { _, _ in },
                onNameUnknownSegment: { _, _ in }, onUndo: { false }, onRenameSession: { _ in },
                onAssignSpeakers: { _ in nil }, onClose: nil)
            XCTAssertEqual(canvas.isEditEnabled, !isWaiting)
            XCTAssertTrue(canvas.isRenameEnabled)
        }
    }

    /// Nothing failed on a meeting that waits its turn, so its page offers no retry.
    func testFailurePageOfAWaitingMeetingSaysItWaits() {
        var session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        session.audioStorageMode = .retainedFiles
        var restarts = 0
        func canvas(isWaiting: Bool) -> MeetingFailureCanvas {
            MeetingFailureCanvas(session: session, message: "Synthetic", isRetrying: false, isWaiting: isWaiting,
                onRetrySession: { _ in }, onRestartSession: { _ in restarts += 1 }, onRevealAudio: { _ in },
                onRecordAgain: { _ in }, onClose: nil, notes: self.makeUnsavedNotesModel())
        }
        XCTAssertEqual(canvas(isWaiting: true).title, MeetingProcessingCanvas.title(for: .pending))
        XCTAssertFalse(canvas(isWaiting: true).canRetryProcessing)
        XCTAssertFalse(canvas(isWaiting: true).canRestartProcessing)
        canvas(isWaiting: true).restartProcessing()
        XCTAssertEqual(restarts, 0)
        XCTAssertNotEqual(canvas(isWaiting: false).title, canvas(isWaiting: true).title)
        XCTAssertTrue(canvas(isWaiting: false).canRetryProcessing)
        canvas(isWaiting: false).restartProcessing()
        XCTAssertEqual(restarts, 1)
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

    /// The privacy model never loads beside capture or transcription, so a redacted meeting waits for
    /// another meeting's work up to its audio handback, while an ordinary meeting stays editable.
    func testRedactedMeetingWaitsForWorkOnAnotherMeeting() async throws {
        enum Work: CaseIterable { case recordingAndStop, retry }
        for work in Work.allCases {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let (redacted, redactedSegmentID) = self.makeCorrectionSession(state: .completed, isRedacted: true)
            let (plain, plainSegmentID) = self.makeCorrectionSession(state: .completed)
            let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
            let interrupted = self.makeSession(state: .interrupted, endedAt: Date(), audioTracks: [microphone])
            for session in [redacted, plain] + (work == .retry ? [interrupted] : []) {
                try await store.create(session)
                try await self.writeFinalizedChunkFiles(of: session, in: store)
            }
            let untouched = try await store.load(id: redacted.id)
            let capture = StubCaptureController()
            capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
            let processing = GatedProcessingController()
            processing.stageBeforeGate = .transcribing
            let arbiter = GatedReleaseArbiter()
            var redactorRequests = 0
            let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing, arbiter: arbiter,
                redactorProvider: { redactorRequests += 1; return MaskingRedactor() })

            @MainActor func expectRefusal(during phase: String) async throws {
                let changes: [() async throws -> MeetingSession] = [
                    { try await coordinator.deleteAudio(sessionID: redacted.id) },
                    { try await coordinator.editTranscriptText(sessionID: redacted.id, segmentID: redactedSegmentID,
                        text: "Call synthetic-secret", expectedRevision: 1) },
                ]
                for (change, name) in zip(changes, ["delete audio", "edit text"]) {
                    let message = "\(work), \(phase), \(name)"
                    // Only the privacy rule can refuse a meeting that is otherwise free to change.
                    try await self.waitUntil("\(message): the meeting must be free") { coordinator.canMutateSession(redacted.id) }
                    XCTAssertFalse(coordinator.canDeleteAudio(of: redacted), message)
                    do {
                        _ = try await change()
                        XCTFail("\(message): must be refused")
                    } catch { XCTAssertEqual(error as? MeetingCoordinatorError, .activityInProgress, message) }
                }
                XCTAssertEqual(redactorRequests, 0, "\(work), \(phase): the privacy model must not be requested")
                let kept = try await store.load(id: redacted.id)
                XCTAssertEqual(kept, untouched, "\(work), \(phase)")
            }
            @MainActor func editThenDeleteAudio(of session: MeetingSession, _ segmentID: MeetingTranscriptSegmentID,
                                                text: String) async throws -> MeetingSession? {
                try await self.waitUntil("\(work): '\(text)' must be allowed") { coordinator.canDeleteAudio(of: session) }
                _ = try await coordinator.editTranscriptText(sessionID: session.id, segmentID: segmentID, text: text, expectedRevision: 1)
                try await self.waitUntil("\(work): deleting audio must be allowed") { coordinator.canDeleteAudio(of: session) }
                _ = try await coordinator.deleteAudio(sessionID: session.id)
                return try await store.load(id: session.id)
            }

            let finishing: Task<MeetingSession, Error>
            switch work {
            case .recordingAndStop:
                _ = try await coordinator.startRecording(configuration: self.makeRecordingConfiguration())
                XCTAssertTrue(coordinator.isRecording)
                try await expectRefusal(during: "recording")
                capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
                finishing = Task { try await coordinator.stopAndTranscribe() }
            case .retry:
                finishing = Task { try await coordinator.retryProcessing(sessionID: interrupted.id) }
            }
            try await self.waitForProcessing(coordinator)
            try await expectRefusal(during: "processing")
            let changedPlain = try await editThenDeleteAudio(of: plain, plainSegmentID, text: "Corrected while busy")
            XCTAssertEqual(changedPlain?.transcriptSegments.map(\.text), ["Corrected while busy"])
            XCTAssertNotNil(changedPlain?.retention.audioDeletedAt)
            XCTAssertTrue(coordinator.isProcessing, "\(work): the other meeting must still be in processing")

            arbiter.isOpen = false
            processing.openGate()
            try await self.waitUntil("\(work): the finished meeting must wait for audio handback") { arbiter.isReleasing }
            XCTAssertFalse(coordinator.isProcessing)
            try await expectRefusal(during: "handback")

            arbiter.open()
            let finished = try await finishing.value
            XCTAssertEqual(finished.state, .completed)
            let changed = try await editThenDeleteAudio(of: redacted, redactedSegmentID, text: "Call synthetic-secret")
            XCTAssertEqual(changed?.transcriptSegments.map(\.text), ["Call [PRIVATE]"])
            XCTAssertNotNil(changed?.retention.audioDeletedAt)
        }
    }

    /// The transcript is already on disk when the title typed meanwhile cannot be added to it: the
    /// meeting stays completed, and the title is written again once the pipeline releases it.
    func testFailedTitleWriteKeepsTheFinishedMeetingAndIsRepeatedAfterRelease() async throws {
        try await self.checkRefusedTitleWrites(1, savedTitle: "Typed title", reportedAs: ["title_during_processing"])
    }

    /// No later step writes the title again, so a second failure must be reported too, while the page
    /// keeps showing what was typed.
    func testTitleThatCannotBeWrittenAfterReleaseIsReportedAndStaysInMemory() async throws {
        try await self.checkRefusedTitleWrites(2, savedTitle: "Test",
                                               reportedAs: ["title_during_processing", "title_after_processing"])
    }

    /// Types a title inside the save of the finished copy, then refuses the next `refusals` writes of that title.
    private func checkRefusedTitleWrites(_ refusals: Int, savedTitle: String, reportedAs contexts: [String]) async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inner = MeetingSessionStore(rootDirectory: dir)
        let store = GatedSaveStore(inner: inner)
        let session = self.makeCorrectionSession(state: .interrupted).session
        try await inner.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: inner)
        let processing = GatedProcessingController()
        var finalSegment = session.transcriptSegments[0]
        finalSegment.text = "Final transcript after processing"
        processing.completedSegments = [finalSegment]
        processing.completedSpeakers = session.speakers
        processing.openGate()
        let arbiter = GatedReleaseArbiter()
        arbiter.isOpen = false
        var lines: [String] = []
        var reports: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(store: store, processing: processing, arbiter: arbiter,
            logger: { lines.append($0) }, reporter: { operation, _ in reports.append(operation) })

        await store.holdCompletedSaves()
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
        try await self.waitUntil("The pipeline must be inside the save of its finished copy") { await store.isHolding }
        _ = try await coordinator.renameSession(sessionID: session.id, to: "Typed title")
        await store.refuse(title: "Typed title", times: refusals)
        await store.openGate()
        try await self.waitUntil("The finished meeting must wait for audio handback") { arbiter.isReleasing }
        let beforeRelease = try await store.load(id: session.id)
        XCTAssertEqual(beforeRelease?.state, .completed)
        XCTAssertEqual(beforeRelease?.title, "Test", "The refused write must not reach the disk")
        arbiter.open()

        let returned = try await retry.value
        XCTAssertEqual(coordinator.state, .completed(session.id))
        XCTAssertEqual(returned.title, "Typed title")
        XCTAssertEqual(coordinator.latestCompletedSession?.title, "Typed title")
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .completed)
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), ["Final transcript after processing"])
        XCTAssertEqual(saved?.title, savedTitle)
        XCTAssertEqual(lines.filter { $0.contains("outcome=failed") }, contexts.map {
            "Meeting save outcome=failed context=\($0) session=\(session.id) errorCode=NSCocoaErrorDomain.512"
        })
        XCTAssertEqual(reports, Array(repeating: MeetingFailureOperation.save, count: refusals))
        XCTAssertFalse(lines.contains { $0.contains("Typed title") }, "Logs must not carry the title")

        self.settings.meetingAudioRetentionPolicy = .afterTranscription
        await coordinator.sweepExpiredAudio()
        let afterExpiry = try await store.load(id: session.id)
        XCTAssertNotNil(afterExpiry?.retention.audioDeletedAt)
        XCTAssertEqual(coordinator.latestCompletedSession?.title, "Typed title")
        XCTAssertEqual(afterExpiry?.title, "Typed title")
        XCTAssertEqual(afterExpiry?.transcriptSegments.map(\.text), ["Final transcript after processing"])
        await coordinator.shutdownForTermination()
    }

    // MARK: - Background processing

    /// A meeting with saved audio in the store, ready to be transcribed again.
    private func storeRetryable(in store: any MeetingSessionStoring, title: String) async throws -> MeetingSession {
        var session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        session.title = title
        session.recoveryResolvedAt = Date()
        try await store.create(session)
        try await self.writeFinalizedChunkFiles(of: session, in: store)
        return session
    }

    /// One paragraph that names the processed meeting, so each result can be told from the others.
    private func transcript(of session: MeetingSession) -> [MeetingTranscriptSegment] {
        guard let track = session.audioTracks.first else { return [] }
        return [MeetingTranscriptSegment(
            id: UUID(), start: MeetingMediaTime(value: 0, timescale: 1000), end: MeetingMediaTime(value: 1000, timescale: 1000),
            sourceTrackID: track.id, speakerID: nil, text: "Transcript of \(session.id)", revision: 1,
            status: .final, overlap: .none, completeness: .complete)]
    }

    /// A crash in a long stage must not lose what was typed: a second store reads the disk while the
    /// transcription still runs, as the next launch would.
    func testEditsDuringProcessingAreOnDiskBeforeItEnds() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = try await self.storeRetryable(in: store, title: "Call")
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
        try await self.waitForProcessing(coordinator)
        _ = try await coordinator.renameSession(sessionID: session.id, to: "Typed title")
        _ = try await coordinator.updateNotes(sessionID: session.id, to: "Typed notes")

        let nextLaunch = MeetingSessionStore(rootDirectory: dir)
        try await self.waitUntil("Both edits must reach the disk during transcription") {
            let saved = try? await nextLaunch.load(id: session.id)
            return saved?.title == "Typed title" && saved?.notes == "Typed notes"
        }
        XCTAssertTrue(coordinator.isProcessing)

        processing.openGate()
        _ = try await retry.value
        let finished = try await nextLaunch.load(id: session.id)
        XCTAssertEqual(finished?.state, .completed)
        XCTAssertEqual(finished?.title, "Typed title")
        XCTAssertEqual(finished?.notes, "Typed notes")
        XCTAssertEqual(finished?.transcriptSegments.map(\.text), ["Transcript of \(session.id)"],
                       "An edit's older copy never replaces the transcript")
    }

    /// The microphone cannot wait and a transcription can: Start puts it aside, and it continues by itself
    /// after the recording, with the title typed meanwhile and without an error for whoever asked for it.
    func testNewRecordingPutsTranscriptionAsideAndItContinuesAfterwards() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let first = try await self.storeRetryable(in: store, title: "First")
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        let hook = RecordingMeetingHook()
        var reported: [MeetingFailureOperation] = []
        let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing,
                                               reporter: { operation, _ in reported.append(operation) }, hooks: [hook])
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitForProcessing(coordinator)
        XCTAssertFalse(coordinator.isQuiescent)
        XCTAssertTrue(coordinator.canStartNewRecording)
        _ = try await coordinator.renameSession(sessionID: first.id, to: "First, renamed")

        let second = try await coordinator.startRecording(configuration: self.makeRecordingConfiguration())
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(coordinator.activeSession?.id, second.id)
        XCTAssertFalse(coordinator.canStartNewRecording, "Live capture never makes room")
        XCTAssertTrue(coordinator.waitingProcessing.contains(first.id))
        let putAside = try await retry.value
        XCTAssertEqual(putAside.id, first.id, "Making room is not an error for the page that asked")
        let saved = try await store.load(id: first.id)
        XCTAssertEqual(saved?.title, "First, renamed")
        XCTAssertEqual(saved?.hasRetryableAudio, true)

        processing.openGate()
        let secondResult = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(secondResult.id, second.id)
        XCTAssertEqual(secondResult.state, .completed)
        try await self.waitUntil("Both first completions reach export") { hook.finished.count == 2 }
        XCTAssertEqual(hook.finished, [second.id, first.id])
        try await self.waitUntil("The first transcription must continue without anybody asking") {
            (try? await store.load(id: first.id))?.state == .completed
        }
        try await self.waitUntil("Nothing may be left waiting") { coordinator.isQuiescent && coordinator.waitingProcessing.isEmpty }
        XCTAssertEqual(coordinator.resumedProcessing, .init(sessionID: first.id, finishedSessionID: second.id))
        let finished = try await store.load(id: first.id)
        XCTAssertEqual(finished?.title, "First, renamed")
        XCTAssertEqual(finished?.transcriptSegments.map(\.text), ["Transcript of \(first.id)"])
        XCTAssertEqual(processing.processedIDs, [first.id, second.id, first.id])
        XCTAssertTrue(reported.isEmpty, "Making room is not a failure: \(reported)")
    }

    /// A finished result waits only for the return of the microphone and dictation, and Start waits with it
    /// instead of being refused.
    func testStartDuringAudioHandbackRecordsAsSoonAsItEnds() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let first = try await self.storeRetryable(in: store, title: "First")
        let processing = GatedProcessingController()
        processing.openGate()
        let arbiter = GatedReleaseArbiter()
        arbiter.isOpen = false
        let coordinator = self.makeCoordinator(store: store, processing: processing, arbiter: arbiter)
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitUntil("The result must be waiting for handback") { arbiter.isReleasing }
        XCTAssertFalse(coordinator.isQuiescent)
        XCTAssertTrue(coordinator.canStartNewRecording)
        let start = Task { try await coordinator.startRecording(configuration: self.makeRecordingConfiguration()) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(coordinator.isRecording, "Capture never opens beside an unfinished handback")
        arbiter.open()
        let second = try await start.value
        XCTAssertEqual(coordinator.activeSession?.id, second.id)
        XCTAssertTrue(coordinator.isRecording)
        let finished = try await retry.value
        XCTAssertEqual(finished.state, .completed, "A finished meeting is not put aside")
        XCTAssertTrue(coordinator.waitingProcessing.isEmpty)
    }

    /// Retry of another meeting is accepted during a transcription and takes its turn.
    func testRetryAskedForDuringAnotherTranscriptionTakesItsTurn() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let first = try await self.storeRetryable(in: store, title: "First")
        let second = try await self.storeRetryable(in: store, title: "Second")
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        XCTAssertFalse(coordinator.queueProcessing(sessionID: second.id), "An idle coordinator starts at once instead")
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitForProcessing(coordinator)
        XCTAssertFalse(coordinator.queueProcessing(sessionID: first.id), "The running meeting is not queued behind itself")
        XCTAssertTrue(coordinator.queueProcessing(sessionID: second.id))
        XCTAssertTrue(coordinator.queueProcessing(sessionID: second.id), "Asking twice keeps one turn")
        XCTAssertEqual(coordinator.waitingProcessing.entries.map(\.sessionID), [second.id])
        XCTAssertTrue(coordinator.canRenameSession(second.id), "A waiting meeting can be renamed")
        let joined = Task { () -> MeetingSessionState? in
            await coordinator.joinWaitingProcessing(second.id)
            return try await store.load(id: second.id)?.state
        }

        processing.openGate()
        _ = try await retry.value
        let state = try await joined.value
        XCTAssertEqual(state, .completed, "Whoever waits for its turn is let go once it is finished")
        try await self.waitUntil("The queued meeting must be transcribed") {
            (try? await store.load(id: second.id))?.state == .completed
        }
        XCTAssertEqual(processing.processedIDs, [first.id, second.id])
    }

    /// A queued transcription replaces the text and speakers: a correction is refused instead of being lost
    /// without a word, while the title and notes stay open and survive.
    func testAWaitingMeetingTakesTitleAndNotesButNoCorrections() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let first = try await self.storeRetryable(in: store, title: "First")
        let (second, segmentID) = self.makeCorrectionSession(state: .completed)
        try await store.create(second)
        try await self.writeFinalizedChunkFiles(of: second, in: store)
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitForProcessing(coordinator)
        _ = try await coordinator.renameSpeaker(sessionID: second.id, speakerID: second.speakers[0].id, to: "Ada")
        XCTAssertTrue(coordinator.canCorrectTranscript(second.id))
        XCTAssertTrue(coordinator.queueProcessing(sessionID: second.id))

        XCTAssertFalse(coordinator.canCorrectTranscript(second.id))
        XCTAssertTrue(coordinator.canRenameSession(second.id))
        await XCTAssertThrowsErrorAsync(try await coordinator.editTranscriptText(
            sessionID: second.id, segmentID: segmentID, text: "Lost", expectedRevision: 1))
        await XCTAssertThrowsErrorAsync(try await coordinator.renameSpeaker(
            sessionID: second.id, speakerID: second.speakers[1].id, to: "Grace"))
        await XCTAssertThrowsErrorAsync(try await coordinator.undoTranscriptCorrection(sessionID: second.id))
        _ = try await coordinator.renameSession(sessionID: second.id, to: "Typed title")
        _ = try await coordinator.updateNotes(sessionID: second.id, to: "Typed notes")
        let waiting = try await store.load(id: second.id)
        XCTAssertEqual(waiting?.transcriptSegments.map(\.text), ["Hello"])
        XCTAssertEqual(waiting?.speakers.map(\.displayName), ["Ada", "Speaker B"])

        processing.openGate()
        _ = try await retry.value
        try await self.waitUntil("The queued meeting must be transcribed") {
            (try? await store.load(id: second.id))?.transcriptSegments.map(\.text) == ["Transcript of \(second.id)"]
        }
        try await self.waitUntil("The meeting must be free again") { coordinator.canCorrectTranscript(second.id) }
        let finished = try await store.load(id: second.id)
        XCTAssertEqual(finished?.title, "Typed title")
        XCTAssertEqual(finished?.notes, "Typed notes")
    }

    /// A failure that keeps the active slot holds the queue; deleting that meeting, or setting it aside
    /// because its page was left, lets the queue go on. Setting aside never counts as a dismissal.
    func testQueueContinuesOnceAFailedMeetingLeavesTheSlot() async throws {
        for deletes in [true, false] {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = MeetingSessionStore(rootDirectory: dir)
            let first = try await self.storeRetryable(in: store, title: "First")
            let second = try await self.storeRetryable(in: store, title: "Second")
            var unresolved = first
            unresolved.recoveryResolvedAt = nil
            try await store.save(unresolved)
            let processing = GatedProcessingController()
            processing.stageBeforeGate = .transcribing
            processing.segments = self.transcript(of:)
            processing.failure = CocoaError(.fileReadCorruptFile)
            let coordinator = self.makeCoordinator(store: store, processing: processing)
            let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
            try await self.waitForProcessing(coordinator)
            XCTAssertTrue(coordinator.queueProcessing(sessionID: second.id))
            processing.openGate()
            _ = try? await retry.value
            try await self.waitUntil("The failure must be settled") { coordinator.isQuiescent }
            XCTAssertEqual(coordinator.activeSession?.id, first.id)
            XCTAssertTrue(coordinator.waitingProcessing.contains(second.id))

            processing.failure = nil
            if deletes { try await coordinator.deleteSession(id: first.id) } else { coordinator.setAsideUnseenFailure(first.id) }
            try await self.waitUntil("The queued meeting must be transcribed") {
                (try? await store.load(id: second.id))?.state == .completed
            }
            let left = try await store.load(id: first.id)
            if deletes { XCTAssertNil(left) } else {
                XCTAssertEqual(left?.state, .failed)
                XCTAssertNil(left?.recoveryResolvedAt)
            }
        }
    }

    /// Record Again on a meeting that is being transcribed puts it aside, not away: with audio kept only
    /// until transcription, marking it as replaced would delete the audio it is waiting with.
    func testRecordAgainKeepsTheAudioOfAMeetingThatWaitsForItsTranscription() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        self.settings.meetingAudioRetentionPolicy = .afterTranscription
        let store = MeetingSessionStore(rootDirectory: dir)
        var first = try await self.storeRetryable(in: store, title: "First")
        first.recoveryResolvedAt = nil
        try await store.save(first)
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing)
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitForProcessing(coordinator)

        let second = try await coordinator.recordAgain(from: first.id, configuration: self.makeRecordingConfiguration())
        _ = try await retry.value
        XCTAssertEqual(coordinator.activeSession?.id, second.id)
        XCTAssertTrue(coordinator.waitingProcessing.contains(first.id))
        await coordinator.sweepExpiredAudio()
        let waiting = try await store.load(id: first.id)
        XCTAssertNil(waiting?.recoveryResolvedAt, "A meeting that waits for its transcription is not dismissed")
        XCTAssertNil(waiting?.retention.audioDeletedAt)
        XCTAssertEqual(waiting?.hasRetryableAudio, true)

        processing.openGate()
        _ = try await coordinator.stopAndTranscribe()
        try await self.waitUntil("The first meeting must be transcribed from its audio") {
            (try? await store.load(id: first.id))?.state == .completed
        }
        let finished = try await store.load(id: first.id)
        XCTAssertEqual(finished?.transcriptSegments.map(\.text), ["Transcript of \(first.id)"])
    }

    /// A meeting dismissed earlier and asked for again is due for retention, but its queued transcription
    /// needs the audio first.
    func testRetentionSparesTheAudioOfAQueuedMeeting() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        self.settings.meetingAudioRetentionPolicy = .never
        let store = MeetingSessionStore(rootDirectory: dir)
        let first = try await self.storeRetryable(in: store, title: "First")
        let second = try await self.storeRetryable(in: store, title: "Second")
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitForProcessing(coordinator)
        XCTAssertTrue(coordinator.queueProcessing(sessionID: second.id))
        self.settings.meetingAudioRetentionPolicy = .afterTranscription
        await coordinator.sweepExpiredAudio()
        let queued = try await store.load(id: second.id)
        XCTAssertNotNil(queued?.recoveryResolvedAt, "The fixture is due for retention")
        XCTAssertNil(queued?.retention.audioDeletedAt)
        XCTAssertEqual(queued?.hasRetryableAudio, true)

        processing.openGate()
        _ = try await retry.value
        try await self.waitUntil("The queued meeting must be transcribed") {
            (try? await store.load(id: second.id))?.state == .completed
        }
        XCTAssertEqual(processing.processedIDs, [first.id, second.id])
    }

    func testRetryingARetainedResultDoesNotDismissAnUnseenMeetingWhenAnotherStarts() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        self.settings.meetingAudioRetentionPolicy = .never
        let disk = MeetingSessionStore(rootDirectory: dir)
        let store = GatedSaveStore(inner: disk)
        var retained = try await self.storeRetryable(in: disk, title: "Retained")
        retained.recoveryResolvedAt = nil
        retained.state = .processing
        retained.transcriptSegments = self.transcript(of: retained)
        retained.processingAttempts = [MeetingProcessingAttempt(
            id: UUID(), startedAt: retained.startedAt, completedAt: retained.endedAt, stage: .completed,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: nil, asrModel: nil,
            languageCode: "en", diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil
        )]
        try await disk.save(retained)
        var unseen = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        unseen.title = "Unseen"
        try await disk.create(unseen)
        try await self.writeFinalizedChunkFiles(of: unseen, in: disk)
        let directory = try await disk.sessionDirectory(for: unseen.id)
        let chunk = try XCTUnwrap(unseen.audioTracks.first?.chunks.first).fileURL(relativeTo: directory)
        let before = try Data(contentsOf: chunk)
        let next = try await self.storeRetryable(in: disk, title: "Next")
        let processing = GatedProcessingController()
        processing.segments = self.transcript(of:)
        processing.openGate()
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        await store.refuse(title: retained.title, times: 1)
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, unseen.id)
        let pending = try await disk.loadTranscript(id: retained.id)
        XCTAssertEqual(pending?.state, .processing)
        await coordinator.ensureRestored()
        XCTAssertEqual(coordinator.activeSession?.id, unseen.id)
        coordinator.setAsideUnseenFailure(unseen.id)
        XCTAssertNil(coordinator.activeSession)

        _ = try await coordinator.retryProcessing(sessionID: next.id)
        XCTAssertEqual(processing.processedIDs, [next.id])
        self.settings.meetingAudioRetentionPolicy = .afterTranscription
        await coordinator.shutdownForTermination()

        // A fresh maintenance pass cannot be coalesced with the pipeline's own sweep.
        let reopened = MeetingSessionStore(rootDirectory: dir)
        let maintenance = self.makeCoordinator(store: reopened, processing: GatedProcessingController())
        await maintenance.sweepExpiredAudio()
        await maintenance.shutdownForTermination()
        let saved = try await reopened.loadTranscript(id: retained.id)
        XCTAssertEqual(saved?.state, .completed)
        let stillWaiting = try await reopened.load(id: unseen.id)
        XCTAssertEqual(stillWaiting?.state, .interrupted)
        XCTAssertNil(stillWaiting?.recoveryResolvedAt)
        XCTAssertNil(stillWaiting?.retention.audioDeletedAt)
        XCTAssertEqual(stillWaiting?.hasRetryableAudio, true)
        XCTAssertEqual(try Data(contentsOf: chunk), before)
    }

    /// iPhone and iPad have no page that shows a continued transcription's failure, so it leaves the slot at
    /// once: the queue goes on, and the next recording neither dismisses the meeting nor costs its audio.
    func testContinuedFailureNobodySawKeepsItsAudioAndTheQueue() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        self.settings.meetingAudioRetentionPolicy = .never
        let store = MeetingSessionStore(rootDirectory: dir)
        let first = try await self.storeRetryable(in: store, title: "First")
        let failing = try await self.storeRetryable(in: store, title: "Failing")
        XCTAssertNotNil(failing.recoveryResolvedAt, "Dismissed once, then asked for again")
        let last = try await self.storeRetryable(in: store, title: "Last")
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        processing.failure = CocoaError(.fileReadCorruptFile)
        processing.failingIDs = [failing.id]
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        coordinator.setsAsideFailures = true
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitForProcessing(coordinator)
        XCTAssertTrue(coordinator.queueProcessing(sessionID: failing.id))
        XCTAssertTrue(coordinator.queueProcessing(sessionID: last.id))
        self.settings.meetingAudioRetentionPolicy = .afterTranscription
        processing.openGate()
        _ = try await retry.value
        try await self.waitUntil("The queue must go on after the failure") {
            (try? await store.load(id: last.id))?.state == .completed
        }
        try await self.waitUntil("Nothing may be left waiting") { coordinator.isQuiescent && coordinator.waitingProcessing.isEmpty }
        XCTAssertNil(coordinator.activeSession, "The failure is not an offer that the next Start answers")
        await coordinator.sweepExpiredAudio()
        let failed = try await store.load(id: failing.id)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertNil(failed?.recoveryResolvedAt, "Nobody dismissed it since it was asked for again")
        XCTAssertNil(failed?.retention.audioDeletedAt)
        XCTAssertEqual(failed?.hasRetryableAudio, true)
    }

    /// The meeting stopped last fails while an earlier one waits. On iPhone and iPad no page has to be left
    /// first: the earlier one goes on, and the failed one keeps its audio and Retry.
    func testAFailureOfTheStoppedMeetingLetsTheQueueGoOn() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        self.settings.meetingAudioRetentionPolicy = .afterTranscription
        let store = MeetingSessionStore(rootDirectory: dir)
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        processing.failure = CocoaError(.fileReadCorruptFile)
        let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing)
        coordinator.setsAsideFailures = true
        let first = try await self.storeRetryable(in: store, title: "First")
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitForProcessing(coordinator)
        let second = try await coordinator.startRecording(configuration: self.makeRecordingConfiguration())
        _ = try await retry.value
        XCTAssertTrue(coordinator.waitingProcessing.contains(first.id))
        try await self.writeFinalizedChunkFiles(of: second, in: store)
        processing.failingIDs = [second.id]
        processing.openGate()
        do {
            _ = try await coordinator.stopAndTranscribe()
            XCTFail("Stop reports the failure of its own meeting")
        } catch {}
        try await self.waitUntil("The waiting meeting must not wait for an answer to the failure") {
            (try? await store.load(id: first.id))?.state == .completed
        }
        try await self.waitUntil("Nothing may be left waiting") { coordinator.isQuiescent && coordinator.waitingProcessing.isEmpty }
        await coordinator.sweepExpiredAudio()
        let failed = try await store.load(id: second.id)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertNil(failed?.recoveryResolvedAt)
        XCTAssertEqual(failed?.hasRetryableAudio, true)
    }

    /// A crash while the microphone is being given back or the stopped meeting's audio is still being prepared:
    /// the recording itself had ended with Stop, so only the transcription was interrupted.
    func testARestartBeforeTheFirstStageInterruptsTheTranscriptionNotTheRecording() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        for (state, isRecordingInterrupted) in [(MeetingSessionState.processing, false), (.stopping, false), (.recording, true)] {
            var session = self.makeSession(state: state, endedAt: Date(),
                                           audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
            session.processingAttempts = [MeetingProcessingAttempt(
                id: UUID(), startedAt: Date(), completedAt: nil, stage: .pending,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: nil, asrModel: nil,
                diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil
            )]
            try await store.create(session)
            try await self.writeFinalizedChunkFiles(of: session, in: store)
            let coordinator = self.makeCoordinator(store: store, processing: GatedProcessingController())
            await coordinator.ensureRestored()
            let restored = try XCTUnwrap(coordinator.activeSession)
            XCTAssertEqual(restored.id, session.id)
            XCTAssertEqual(restored.state, .interrupted)
            XCTAssertTrue(restored.hasRetryableAudio)
            XCTAssertEqual(restored.stoppedRecordingByItself, isRecordingInterrupted, "\(state)")
            try await coordinator.deleteSession(id: session.id)
        }
    }

    /// A recording that starts while the finished result is being saved puts the meeting aside with its old
    /// transcript. A completed attempt left in it would show the meeting as done after a restart.
    func testMeetingPutAsideDuringTheSaveOfItsResultIsNotRecordedAsTranscribed() async throws {
        try await self.checkCancellationDuringSave(replacementID: nil)
    }

    func testRefusedNotesAfterFirstLiveResultWriteRollbackThatResultOnDisk() async throws {
        try await self.checkRefusedNotes(terminating: false)
    }

    func testTerminationDuringRefusedNotesKeepsWrittenAttemptAndLastNote() async throws {
        try await self.checkRefusedNotes(terminating: true)
    }

    private func checkRefusedNotes(terminating: Bool) async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inner = MeetingSessionStore(rootDirectory: dir)
        let store = GatedSaveStore(inner: inner)
        let source = self.makeCorrectionSession(state: .interrupted).session
        try await inner.create(source)
        try await self.writeFinalizedChunkFiles(of: source, in: inner)
        let processing = GatedProcessingController()
        let replacement = UUID()
        processing.replacementID = replacement
        processing.openGate()
        let coordinator = self.makeCoordinator(store: store, processing: processing)
        await store.holdCompletedSaves()
        let retry = Task { try await coordinator.retryProcessing(sessionID: source.id) }
        try await self.waitUntil("The first completed copy must be inside its save") { await store.isHolding }
        _ = try await coordinator.updateNotes(sessionID: source.id, to: "New note")
        await store.refuseNextCompletedNotes(onCancellation: terminating)
        await store.openGate()
        if terminating {
            try await self.waitUntil("The second save must wait for shutdown to cancel Retry") { await store.isHolding }
            await coordinator.shutdownForTermination()
        }
        do {
            _ = try await retry.value
            XCTFail("The failure to save live notes must be reported")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteUnknown)
        }
        let restored = try await MeetingSessionStore(rootDirectory: dir).loadTranscript(id: source.id)
        XCTAssertEqual(restored?.state, terminating ? .interrupted : .failed)
        XCTAssertEqual(restored?.processingAttempts.last?.id, replacement)
        if terminating {
            XCTAssertEqual(restored?.events.last?.kind, .appTermination)
            XCTAssertNil(restored?.processingAttempts.last?.completedAt)
        } else {
            XCTAssertNotNil(restored?.processingAttempts.last?.errorCode)
        }
        XCTAssertEqual(restored?.transcriptSegments, source.transcriptSegments)
        XCTAssertEqual(restored?.notes, "New note")
        await coordinator.shutdownForTermination()
    }

    func testPuttingAsideACommittedLiveResultKeepsItsIdentityAndDropsItsTranscript() async throws {
        try await self.checkCancellationDuringSave(replacementID: UUID())
    }

    func testFirstResultErrorUsesOnlyTheMatchingWrittenAttemptWithoutReloadingAudio() async throws {
        enum Outcome: CaseIterable { case refused, written, otherAttempt, otherOwner }
        for outcome in Outcome.allCases {
            let dir = self.makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            let inner = MeetingSessionStore(rootDirectory: dir)
            let store = GatedSaveStore(inner: inner)
            let source = try await self.storeRetryable(in: inner, title: "First")
            let processing = GatedProcessingController()
            let replacement = UUID()
            processing.replacementID = replacement
            processing.segments = self.transcript(of:)
            processing.openGate()
            let coordinator = self.makeCoordinator(store: store, processing: processing)
            await store.holdCompletedSaves(afterWriting: outcome != .refused)
            let retry = Task { try await coordinator.retryProcessing(sessionID: source.id) }
            try await self.waitUntil("The first result save must be in flight") { await store.isHolding }
            let pending = try XCTUnwrap(coordinator.activeSession?.processingAttempts.last?.id)
            let fullReads = await store.fullReads
            _ = try await coordinator.updateNotes(sessionID: source.id, to: "Latest")
            let disk = try await MeetingSessionStore(rootDirectory: dir).loadTranscript(id: source.id)
            var written = try XCTUnwrap(disk)
            XCTAssertEqual(written.processingAttempts.last?.id, outcome == .refused ? pending : replacement)
            switch outcome {
            case .refused, .written:
                await store.failHeldSave()
            case .otherAttempt:
                let index = try XCTUnwrap(written.processingAttempts.indices.last)
                written.processingAttempts[index].asrModel = "unrelated"
                await store.failHeldSave(readingBack: written)
            case .otherOwner:
                written.profileOwnership = MeetingProfileOwnership(
                    profileID: "other", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil
                )
                await store.failHeldSave(readingBack: written)
            }
            do {
                _ = try await retry.value
                XCTFail("The write error must reach the caller")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteUnknown)
            }
            let readsAfterError = await store.fullReads
            XCTAssertEqual(readsAfterError, fullReads, "Reconciliation must not load the audio")
            let restored = try await MeetingSessionStore(rootDirectory: dir).loadTranscript(id: source.id)
            XCTAssertEqual(coordinator.activeSession?.processingAttempts.last?.id, outcome == .written ? replacement : pending)
            if outcome == .otherAttempt || outcome == .otherOwner {
                XCTAssertEqual(restored?.state, .completed, "The stale rollback must not overwrite the unmatched result")
                XCTAssertEqual(restored?.processingAttempts.last?.id, replacement)
            } else {
                XCTAssertEqual(restored?.state, .failed)
                XCTAssertEqual(restored?.processingAttempts.last?.id, outcome == .written ? replacement : pending)
                XCTAssertNotNil(restored?.processingAttempts.last?.errorCode)
                XCTAssertEqual(restored?.transcriptSegments, source.transcriptSegments)
                XCTAssertEqual(restored?.notes, "Latest")
            }
            await coordinator.shutdownForTermination()
        }
    }

    func testCancelledRetryInReopenedProfilePersistsNoteAndRollbackBeforeNextRecording() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let previous = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(previous) }
        let profile = try PrivateProfileStorage.proposed(
            context: .init(
                identity: .init(issuer: "https://identity.invalid/retry", subject: "test", internalUserID: "test"),
                organizationID: "organization",
                workspaceID: "workspace",
                generation: UUID()
            ),
            generation: UUID(),
            legacyRootDirectory: dir
        )
        let owner = MeetingProfileOwnership(profile: profile)
        PrivateProfileStorage.select(profile)
        // A fresh facade has no capture admission for this recording.
        let source = try await self.storeRetryable(in: PrivateProfileMeetingStore(), title: "First")
        let store = GatedSaveStore(inner: PrivateProfileMeetingStore())
        let capture = StubCaptureController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let processing = GatedProcessingController()
        let replacement = UUID()
        processing.replacementID = replacement
        processing.segments = self.transcript(of:)
        processing.openGate()
        let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing)
        await store.holdCompletedSaves(afterWriting: true)
        let retry = Task { try await coordinator.retryProcessing(sessionID: source.id) }
        try await self.waitUntil("The completed result must be on disk") { await store.isHolding }
        _ = try await coordinator.updateNotes(sessionID: source.id, to: "Late note", expectedOwnership: owner)
        let start = Task { try await coordinator.startRecording(configuration: self.makeRecordingConfiguration()) }
        try await self.waitUntil("Start must cancel the profile's retry") { coordinator.waitingProcessing.contains(source.id) }
        await store.openGate()
        _ = try await start.value
        _ = try await retry.value
        let saved = try await PrivateProfileMeetingStore().loadTranscript(id: source.id)
        XCTAssertEqual(saved?.profileOwnership, owner)
        XCTAssertEqual(saved?.state, .interrupted)
        XCTAssertEqual(saved?.processingAttempts.last?.id, replacement)
        XCTAssertEqual(saved?.processingAttempts.last?.errorCode, "cancelled")
        XCTAssertEqual(saved?.transcriptSegments, source.transcriptSegments)
        XCTAssertEqual(saved?.notes, "Late note")
        XCTAssertEqual(saved?.audioTracks.first?.chunks.first?.id, source.audioTracks.first?.chunks.first?.id)
        await coordinator.shutdownForTermination()
    }

    private func checkCancellationDuringSave(replacementID: UUID?) async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let inner = MeetingSessionStore(rootDirectory: dir)
        let store = GatedSaveStore(inner: inner)
        let first = try await self.storeRetryable(in: inner, title: "First")
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let processing = GatedProcessingController()
        processing.replacementID = replacementID
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing)
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitForProcessing(coordinator)
        await store.holdCompletedSaves()
        processing.openGate()
        try await self.waitUntil("The result must be inside its save") { await store.isHolding }
        let start = Task { try await coordinator.startRecording(configuration: self.makeRecordingConfiguration()) }
        try await self.waitUntil("Start must put the meeting aside") { coordinator.waitingProcessing.contains(first.id) }
        await store.openGate()
        _ = try await start.value
        _ = try await retry.value

        let putAside = try await inner.load(id: first.id)
        XCTAssertEqual(putAside?.state, .interrupted)
        if let replacementID {
            XCTAssertEqual(putAside?.processingAttempts.last?.id, replacementID)
            processing.replacementID = nil
        }
        XCTAssertEqual(putAside?.processingAttempts.isEmpty, false)
        XCTAssertEqual(putAside?.processingAttempts.contains { $0.completedAt != nil && $0.errorCode == nil }, false,
                       "No attempt may claim a transcript that was not kept")
        _ = try await coordinator.stopAndTranscribe()
        try await self.waitUntil("The meeting must be transcribed after the recording") {
            (try? await inner.load(id: first.id))?.state == .completed
        }
    }

    /// Once the microphone is closed the next recording can start, even while the saved audio is still being
    /// prepared and no transcription stage was reported.
    func testNextRecordingStartsBeforeTheFirstTranscriptionStage() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let processing = GatedProcessingController()
        let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing)
        let first = try await coordinator.startRecording(configuration: self.makeRecordingConfiguration())
        try await self.writeFinalizedChunkFiles(of: first, in: store)
        let stop = Task { try await coordinator.stopAndTranscribe() }
        try await self.waitUntil("Processing must be preparing") { processing.didStart }
        XCTAssertEqual(coordinator.state, .processing(first.id, .saving))
        XCTAssertTrue(coordinator.canStartNewRecording)

        let second = try await coordinator.startRecording(configuration: self.makeRecordingConfiguration())
        _ = try await stop.value
        XCTAssertTrue(coordinator.isRecording)
        XCTAssertEqual(coordinator.activeSession?.id, second.id)
        XCTAssertTrue(coordinator.waitingProcessing.contains(first.id))
        processing.openGate()
        _ = try await coordinator.stopAndTranscribe()
        try await self.waitUntil("The first meeting must be transcribed afterwards") {
            (try? await store.load(id: first.id))?.state == .completed
        }
    }

    /// Start pressed while a refused saved step hands the microphone back: the same task then transcribes from
    /// the start, and the recording must interrupt that second pass instead of waiting for its end.
    func testStartInterruptsTheSecondPassAfterAStaleSavedStep() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let first = try await self.storeRetryable(in: store, title: "First")
        let directory = try await store.sessionDirectory(for: first.id)
        try Data("stale step".utf8).write(to: directory.appendingPathComponent(MeetingRetainedProcessingCheckpoint.fileName))
        let microphone = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        let capture = StubCaptureController()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        processing.failuresBeforeGate = [MeetingRetainedProcessingCheckpoint.Failure.changedInput]
        let arbiter = GatedReleaseArbiter()
        arbiter.isOpen = false
        let coordinator = self.makeCoordinator(store: store, capture: capture, processing: processing, arbiter: arbiter)
        let retry = Task { try await coordinator.retryProcessing(sessionID: first.id) }
        try await self.waitUntil("The refused step must be handing the microphone back") { arbiter.isReleasing }
        XCTAssertTrue(coordinator.canStartNewRecording)
        let start = Task { try await coordinator.startRecording(configuration: self.makeRecordingConfiguration()) }
        try await self.waitUntil("Start must be waiting for the microphone") { !coordinator.canStartNewRecording }
        arbiter.open()
        // The gate of the second pass is never opened here: only its cancellation lets the recording start.
        try await self.waitUntil("The recording must not wait for the second pass") { coordinator.isRecording }
        let second = try await start.value
        XCTAssertEqual(coordinator.activeSession?.id, second.id)
        XCTAssertTrue(coordinator.waitingProcessing.contains(first.id))
        _ = try await retry.value

        processing.openGate()
        _ = try await coordinator.stopAndTranscribe()
        try await self.waitUntil("The first meeting must be transcribed afterwards") {
            (try? await store.load(id: first.id))?.state == .completed
        }
    }

    /// The result is saved and only the microphone is being returned: transcribing the same meeting again
    /// takes its turn instead of being refused.
    func testTheFinishedMeetingCanBeAskedForAgainDuringHandback() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let session = try await self.storeRetryable(in: store, title: "Again")
        let processing = GatedProcessingController()
        processing.stageBeforeGate = .transcribing
        processing.segments = self.transcript(of:)
        let arbiter = GatedReleaseArbiter()
        let destination = ObsidianMeetingExportDestination(readPreferences: { [settings] in
            settings?.meetingExportPreferences["obsidian"] ?? .init()
        })
        self.settings.meetingExportPreferences["obsidian"] = .init(enabledItems: [.notes], target: dir.path)
        let exporter = MeetingExporter(store: store, destinations: [destination])
        let coordinator = self.makeCoordinator(store: store, processing: processing, arbiter: arbiter, hooks: [exporter])
        let retry = Task { try await coordinator.retryProcessing(sessionID: session.id) }
        try await self.waitForProcessing(coordinator)
        XCTAssertFalse(coordinator.queueProcessing(sessionID: session.id), "It is being transcribed right now")
        arbiter.isOpen = false
        processing.openGate()
        try await self.waitUntil("The finished meeting must wait for audio handback") { arbiter.isReleasing }
        try await self.waitUntil("The result must be shown") { coordinator.state == .completed(session.id) }

        self.settings.meetingExportPreferences["obsidian"]?.enabledItems.insert(.transcript)
        XCTAssertTrue(coordinator.queueProcessing(sessionID: session.id))
        arbiter.open()
        _ = try await retry.value
        await exporter.finishPending()
        let directory = try await store.sessionDirectory(for: session.id)
        let data = try Data(contentsOf: directory.appendingPathComponent("obsidian-export.json"))
        let record = try JSONDecoder().decode(MeetingExportRun.Record.self, from: data)
        XCTAssertEqual(record.authorizedItems, [.notes])
        try await self.waitUntil("The meeting must be transcribed again") { processing.processedIDs == [session.id, session.id] }
        try await self.waitUntil("The meeting must be free again") {
            coordinator.isQuiescent && !coordinator.waitingProcessing.contains(session.id)
        }
        let saved = try await store.load(id: session.id)
        XCTAssertEqual(saved?.state, .completed)
    }

    /// Without saved audio a transcription cannot be repeated, so nothing may interrupt it.
    func testMeetingWithoutSavedAudioIsNeverPutAside() async throws {
        let dir = self.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = MeetingSessionStore(rootDirectory: dir)
        let capture = PichiMeetingUIStubCapture()
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        // Capture returned a track whose audio never reached the disk.
        var empty = microphone
        empty.chunks = []
        capture.stopResult = MeetingCaptureStopResult(tracks: [empty], stoppedAt: Date())
        let processing = PichiMeetingUIStubProcessing()
        processing.isHeld = true
        let coordinator = try PichiMeetingUICoordinators.make(store: store, capture: capture, processing: processing)
        let started = try await coordinator.startRecording(configuration: self.makeConfiguration())
        let stop = Task { try await coordinator.stopAndTranscribe() }
        try await self.waitForProcessing(coordinator)
        XCTAssertFalse(coordinator.canStartNewRecording)
        await XCTAssertThrowsErrorAsync(try await coordinator.startRecording(configuration: self.makeConfiguration()))
        XCTAssertTrue(coordinator.isProcessing, "The refused start leaves the transcription alone")
        XCTAssertTrue(coordinator.waitingProcessing.isEmpty)
        processing.finish()
        let finished = try await stop.value
        XCTAssertEqual(finished.id, started.id)
        XCTAssertEqual(finished.state, .completed)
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
        arbiter: GatedReleaseArbiter? = nil,
        redactorProvider: @escaping @MainActor () throws -> (any TranscriptTextRedacting)? = { nil },
        logger: @escaping @MainActor (String) -> Void = { _ in },
        reporter: @escaping @MainActor (MeetingFailureOperation, Error) -> Void = { _, _ in },
        hooks: [any MeetingLifecycleHook] = []
    ) -> MeetingSessionCoordinator {
        MeetingSessionCoordinator(
            store: store,
            capture: capture ?? StubCaptureController(),
            processing: processing,
            audioArbiter: arbiter ?? GatedReleaseArbiter(),
            settings: self.settings,
            redactorProvider: redactorProvider,
            validateRecordingModels: { throw NSError(domain: "MeetingProbe", code: 9) },
            registeredModelsExistOnDisk: { _ in false },
            processingLogger: logger,
            failureReporter: reporter,
            hooks: hooks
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
    private func writeFinalizedChunkFiles(of session: MeetingSession, in store: any MeetingSessionStoring) async throws {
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
    private func makeCorrectionSession(
        state: MeetingSessionState,
        isRedacted: Bool = false
    ) -> (session: MeetingSession, segmentID: MeetingTranscriptSegmentID) {
        let track = self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])
        var session = self.makeSession(state: state, endedAt: Date(), audioTracks: [track])
        if isRedacted { session.piiRedactionEnabled = true }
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

    /// Capture stops when asked: a time the test took before Start would end the recording before it began.
    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        var result = self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
        result.stoppedAt = Date()
        return result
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
    var replacementID: UUID?
    /// Builds each meeting's own result instead of the fixed `completedSegments`.
    var segments: ((MeetingSession) -> [MeetingTranscriptSegment])?
    private(set) var processedIDs: [MeetingSessionID] = []
    /// Thrown one per run, before the gate.
    var failuresBeforeGate: [Error] = []
    /// Thrown behind the gate instead of returning the result.
    var failure: Error?
    /// Limits `failure` to these meetings; nil fails every meeting.
    var failingIDs: Set<MeetingSessionID>?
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
        self.processedIDs.append(session.id)
        if let stageBeforeGate { progress(stageBeforeGate) }
        if !self.failuresBeforeGate.isEmpty { throw self.failuresBeforeGate.removeFirst() }
        // Mirrors the real pipeline's convention of reusing the still-open attempt's id.
        let attemptID = self.replacementID ?? session.processingAttempts.last(where: { $0.completedAt == nil })?.id ?? UUID()
        if !self.isOpen {
            await withTaskCancellationHandler {
                await withCheckedContinuation { gate in
                    if Task.isCancelled { gate.resume() } else { self.continuation = gate }
                }
            } onCancel: {
                Task { @MainActor in
                    self.continuation?.resume()
                    self.continuation = nil
                }
            }
            try Task.checkCancellation()
        }
        if let failure, self.failingIDs?.contains(session.id) != false { throw failure }
        return MeetingProcessingResult(
            speakers: self.completedSpeakers,
            segments: self.segments?(session) ?? self.completedSegments,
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

/// Runs a task's steps outside the main actor on its own queue. While the queue is held, the task cannot
/// resume from another task's value.
private final class HoldableTaskExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "MeetingWindowAfterStopTests.HoldableTaskExecutor")

    func hold() { self.queue.suspend() }
    func release() { self.queue.resume() }

    func enqueue(_ job: consuming ExecutorJob) {
        let unownedJob = UnownedJob(job)
        self.queue.async { unownedJob.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// Masks one synthetic secret, as the privacy model would.
private struct MaskingRedactor: TranscriptTextRedacting {
    func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
        let range = (text as NSString).range(of: "synthetic-secret")
        guard range.location != NSNotFound else { return .init(text: text, spans: []) }
        return .init(text: (text as NSString).replacingCharacters(in: range, with: "[PRIVATE]"),
                     spans: [.init(range: range, replacement: "[PRIVATE]")])
    }
}

/// A real store whose write of a finished meeting can be held, so a test can act inside that save,
/// and which can refuse the writes that carry one title.
private actor GatedSaveStore: MeetingSessionStoring {
    private let inner: any MeetingSessionStoring
    private var holdsCompletedSaves = false
    private var holdsAfterWriting = false
    private var heldSave: CheckedContinuation<Void, Error>?
    private var otherReadback: MeetingSession?
    private(set) var fullReads = 0
    private var refusesNotes = false
    private var waitsForCancellation = false
    private var refusedTitle: String?
    private var refusalsLeft = 0
    private(set) var saveCount = 0
    var isHolding: Bool { self.heldSave != nil }

    init(inner: any MeetingSessionStoring) { self.inner = inner }

    func holdCompletedSaves(afterWriting: Bool = false) {
        self.holdsCompletedSaves = true
        self.holdsAfterWriting = afterWriting
    }

    func failHeldSave(readingBack other: MeetingSession? = nil) {
        self.otherReadback = other
        self.holdsCompletedSaves = false
        self.heldSave?.resume(throwing: CocoaError(.fileWriteUnknown))
        self.heldSave = nil
    }

    func refuseNextCompletedNotes(onCancellation: Bool) {
        self.refusesNotes = true
        self.waitsForCancellation = onCancellation
    }

    func openGate() {
        self.holdsCompletedSaves = false
        self.heldSave?.resume()
        self.heldSave = nil
    }

    func refuse(title: String, times: Int) {
        self.refusedTitle = title
        self.refusalsLeft = times
    }

    func save(_ session: MeetingSession) async throws {
        self.saveCount += 1
        if self.refusesNotes, session.state == .completed, session.notes != nil {
            self.refusesNotes = false
            if self.waitsForCancellation {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { self.heldSave = $0 }
                } onCancel: {
                    Task { await self.openGate() }
                }
            }
            throw CocoaError(.fileWriteUnknown)
        }
        if self.refusalsLeft > 0, session.title == self.refusedTitle {
            self.refusalsLeft -= 1
            throw CocoaError(.fileWriteUnknown)
        }
        if self.holdsCompletedSaves, session.state == .completed {
            if self.holdsAfterWriting { try await self.inner.save(session) }
            try await withCheckedThrowingContinuation { self.heldSave = $0 }
            if self.holdsAfterWriting { return }
        }
        try await self.inner.save(session)
    }

    func captureOwnership(for id: MeetingSessionID, configuration: MeetingCaptureConfiguration) async throws -> MeetingProfileOwnership? {
        try await self.inner.captureOwnership(for: id, configuration: configuration)
    }

    func create(_ session: MeetingSession) async throws { try await self.inner.create(session) }
    func load(id: MeetingSessionID) async throws -> MeetingSession? {
        self.fullReads += 1
        return try await self.inner.load(id: id)
    }

    func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession? {
        if let otherReadback { return otherReadback }
        return try await self.inner.loadTranscript(id: id)
    }
    func loadAll() async throws -> [MeetingSession] { try await self.inner.loadAll() }
    func loadRecoverable() async throws -> [MeetingSession] { try await self.inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await self.inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
        try await self.inner.existingSessionDirectory(for: id)
    }

    func delete(id: MeetingSessionID) async throws { try await self.inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await self.inner.deleteAudioFiles(for: id) }
}
