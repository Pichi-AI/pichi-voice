@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import PichiVoiceMobile

/// Runs the production kiosk and coordinator with invented audio and an injected recognizer.
/// No microphone, model, user Keychain, shared defaults or production meeting store is used.
@MainActor
final class MobileKioskRecordingTests: XCTestCase {
    func testKioskRendersConfiguredRecordingAndPreservesAudioThroughRepeatedSessions() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("The synthetic kiosk window belongs on a task-owned simulator")
        #else
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let host = try KioskWindow(coordinator: fixture.coordinator, required: fixture.required,
            privacy: fixture.privacy, access: fixture.access, audioArbiter: fixture.arbiter)
        defer { host.close() }
        try await settle()
        try capture(host, step: "01-ready")

        for ordinal in 1...2 {
            if ordinal > 1 { try fixture.coordinator.resetForNewMeeting() }
            try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
                required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
            let recording = try XCTUnwrap(fixture.coordinator.activeSession)
            XCTAssertTrue(fixture.coordinator.isRecording)
            XCTAssertEqual(recording.audioStorageMode, .retainedFiles)
            XCTAssertEqual(recording.languageCode, "ru")
            XCTAssertEqual(recording.selectedMicrophone.captureDeviceID, "synthetic-kiosk-input")
            XCTAssertEqual(recording.speakerLabelsEnabled, false)
            XCTAssertEqual(fixture.settings.selectedSpeechModel, .whisperSmall)
            XCTAssertEqual(fixture.settings.meetingAudioRetentionPolicy, .never)
            XCTAssertTrue(fixture.settings.meetingSaveAudio)
            let measuredPeak = await fixture.capture.measuredPeak
            XCTAssertGreaterThan(measuredPeak, 0.02, "The invented PCM must exceed the ordinary waveform noise threshold")
            try await waitForMicrophoneLevel(fixture.coordinator, expectedPeak: measuredPeak)
            try await Task.sleep(for: .milliseconds(1100))
            XCTAssertGreaterThanOrEqual(fixture.coordinator.elapsedTime, 1)
            try await settle()
            try capture(host, step: "0\(ordinal * 3 - 1)-recording-\(ordinal)")

            // A later administrator preference cannot rewrite an admitted capture's storage.
            fixture.settings.meetingSaveAudio = false
            fixture.processing.hold = true
            let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
            defer { fixture.processing.finish() }
            try await waitForProcessing(fixture)
            XCTAssertTrue(fixture.coordinator.isProcessing)
            try await settle()
            try capture(host, step: "0\(ordinal * 3)-processing-\(ordinal)")
            fixture.processing.finish()
            let finished = try await stop.value
            fixture.settings.meetingSaveAudio = true
            XCTAssertEqual(finished.state, .completed)
            XCTAssertTrue(finished.hasFinalizedAudio)
            XCTAssertEqual(finished.transcriptSegments.map(\.text), [Fixture.secret])
            XCTAssertEqual(finished.audioStorageMode, .retainedFiles)
            XCTAssertTrue(fixture.coordinator.isQuiescent)
            XCTAssertFalse(fixture.arbiter.hasLease)
            try await settle()
            try capture(host, step: "0\(ordinal * 3 + 1)-saved-\(ordinal)")

            let reloadedStore = MeetingSessionStore(rootDirectory: fixture.root.appendingPathComponent("meetings"))
            let loaded = try await reloadedStore.load(id: finished.id)
            let reloaded = try XCTUnwrap(loaded)
            XCTAssertEqual(reloaded.transcriptSegments.map(\.text), [Fixture.secret])
            let directory = try await reloadedStore.sessionDirectory(for: reloaded.id)
            let url = try XCTUnwrap(MeetingAudioPresentation.firstPlaybackURL(in: reloaded, directory: directory))
            let audio = try AVAudioFile(forReading: url)
            XCTAssertEqual(audio.processingFormat.sampleRate, 16_000)
            XCTAssertEqual(audio.length, 24_000, accuracy: 1_024, "Any player gets the whole recording, in packets of 1024 frames")
            let all = try await reloadedStore.loadAll()
            XCTAssertEqual(all.count, ordinal)
        }
        XCTAssertEqual(fixture.arbiter.acquireCount, 2)
        XCTAssertEqual(fixture.arbiter.releaseCount, 2)
        #endif
    }

    /// A start link does not wait for the setup job to check the models again: it is answered
    /// once the microphone runs.
    func testAStartLinkRecordsWithoutWaitingForTheModelSetupWhenTheModelsAreThere() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        var setupStarted = false
        let required = MobileRequiredResources(prepareSpeech: {
            setupStarted = true
            try await Task.sleep(for: .seconds(600))
        }, speakerStore: { _ in nil })
        var installed = true
        let recorder = MobileLocalAPICoordinatorRecording(coordinator: fixture.coordinator, required: required,
            privacyActivation: fixture.privacy, settings: fixture.settings, publications: MobilePrivatePublicationTasks(capture: {
                .init(profile: PrivateProfileStorage.current, projectionRevision: PrivateProfileService.shared.projectionRevision)
            }, validate: { _ in true }),
            store: fixture.store, wordDictionary: { .shared }, modelsInstalled: { installed })
        var told: [UUID] = []
        var returned = false
        let id = try await recorder.start(.init(title: "Synthetic visit")) { id in
            XCTAssertFalse(returned, "told before the start returns")
            XCTAssertTrue(fixture.coordinator.isRecording)
            told.append(id)
        }
        returned = true
        XCTAssertEqual(told, [id])
        XCTAssertTrue(fixture.coordinator.isRecording)
        XCTAssertFalse(setupStarted)
        _ = try await fixture.coordinator.stopAndTranscribe()

        // With a model missing the start waits for the setup job, as the Record button does.
        installed = false
        let waiting = Task { try await recorder.start(.init()) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while !setupStarted, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(setupStarted)
        XCTAssertFalse(fixture.coordinator.isRecording)
        waiting.cancel()
        _ = await waiting.result
    }

    /// The owner starts the next meeting while the previous one is still transcribed: the transcription
    /// makes room, continues after the second Stop, and keeps the title typed meanwhile.
    func testNextRecordingStartsWhileThePreviousIsTranscribed() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
            required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
        let first = try XCTUnwrap(fixture.coordinator.activeSession)
        fixture.processing.hold = true
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        defer { fixture.processing.finish() }
        try await waitForProcessing(fixture)
        XCTAssertFalse(fixture.coordinator.isQuiescent)
        XCTAssertTrue(fixture.coordinator.canRenameSession(first.id))
        XCTAssertTrue(fixture.coordinator.canStartNewRecording)
        // Words wait for the final text, and in a protected recording for the cleanup that nothing may run beside.
        let dictionary = MobileWordDictionary(folder: fixture.root.appendingPathComponent("dictionaries"), settings: fixture.settings)
        func canCorrectWords(of session: MeetingSession) -> Bool {
            MobileTranscriptWords([], of: session, coordinator: fixture.coordinator, dictionary: dictionary) { _ in }.isReady()
        }
        var earlier = first
        earlier.id = UUID()
        XCTAssertFalse(canCorrectWords(of: first))
        XCTAssertTrue(canCorrectWords(of: earlier))
        earlier.piiRedactionEnabled = true
        XCTAssertFalse(canCorrectWords(of: earlier))
        _ = try await fixture.coordinator.renameSession(sessionID: first.id, to: "Первая встреча")

        try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
            required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
        let second = try XCTUnwrap(fixture.coordinator.activeSession)
        XCTAssertTrue(fixture.coordinator.isRecording)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertTrue(fixture.coordinator.waitingProcessing.contains(first.id))
        _ = try await stop.value
        let stored = try await fixture.store.load(id: first.id)
        let waiting = try XCTUnwrap(stored)
        XCTAssertEqual(waiting.state, .interrupted)
        XCTAssertEqual(MobileMeetingStatus.listed(waiting, isWaiting: true), "Waiting")
        XCTAssertEqual(MobileMeetingStatus.recoveryTitle(waiting, isWaiting: true), "Waiting")
        XCTAssertEqual(MobileMeetingStatus.listed(waiting, isWaiting: false), "Interrupted")
        XCTAssertEqual(MobileMeetingStatus.recoveryTitle(waiting, isWaiting: false), "Transcription was interrupted")
        var selfStopped = waiting
        selfStopped.processingAttempts = []
        selfStopped.events.append(MeetingSessionEvent(id: UUID(), occurredAt: Date(), kind: .captureStoppedUnexpectedly))
        XCTAssertEqual(MobileMeetingStatus.recoveryTitle(selfStopped, isWaiting: false), "Recording stopped")
        XCTAssertEqual(MobileMeetingStatus.recoveryTitle(selfStopped, isWaiting: true), "Waiting")
        XCTAssertFalse(fixture.coordinator.canCorrectTranscript(first.id), "Its transcript will be replaced")
        XCTAssertTrue(fixture.coordinator.canRenameSession(first.id))

        fixture.processing.finish()
        let finished = try await fixture.coordinator.stopAndTranscribe()
        XCTAssertEqual(finished.id, second.id)
        XCTAssertEqual(finished.state, .completed)
        var saved: MeetingSession?
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while saved?.state != .completed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            saved = try await fixture.store.load(id: first.id)
        }
        XCTAssertEqual(saved?.state, .completed, "The first transcription continues by itself")
        XCTAssertEqual(saved?.title, "Первая встреча")
        XCTAssertEqual(saved?.transcriptSegments.map(\.text), [Fixture.secret])
    }

    /// A put-aside transcription that fails behind another meeting is seen by nobody: the next Start must
    /// not dismiss it, or retention deletes the only copy of what was said.
    func testNextRecordingKeepsTheAudioOfAContinuedTranscriptionThatFailed() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        fixture.settings.meetingAudioRetentionPolicy = .afterTranscription
        func start() async throws {
            try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
                required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
        }
        try await start()
        let first = try XCTUnwrap(fixture.coordinator.activeSession)
        fixture.processing.hold = true
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        try await waitForProcessing(fixture)
        try await start()
        _ = try await stop.value
        XCTAssertTrue(fixture.coordinator.waitingProcessing.contains(first.id))

        let secondStop = Task { try await fixture.coordinator.stopAndTranscribe() }
        try await waitForProcessing(fixture)
        fixture.processing.release()
        _ = try await secondStop.value
        fixture.processing.failsAfterHold = true
        try await waitForProcessing(fixture)
        fixture.processing.finish()
        var saved: MeetingSession?
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while saved?.state != .failed || !fixture.coordinator.isQuiescent || fixture.coordinator.activeSession != nil,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            saved = try await fixture.store.load(id: first.id)
        }
        XCTAssertEqual(saved?.state, .failed)
        XCTAssertNil(fixture.coordinator.activeSession)
        XCTAssertEqual(MobileKioskRoot.recordingStatus(of: fixture.coordinator, isBusy: false),
                       "Recording could not be completed. Contact your administrator.", "Not ready as if nothing happened")

        try await start()
        XCTAssertEqual(MobileKioskRoot.recordingStatus(of: fixture.coordinator, isBusy: false), "Recording")
        await fixture.coordinator.sweepExpiredAudio()
        let kept = try await fixture.store.load(id: first.id)
        XCTAssertNil(kept?.recoveryResolvedAt, "Nobody dismissed the failure")
        XCTAssertNil(kept?.retention.audioDeletedAt)
        XCTAssertEqual(kept?.hasRetryableAudio, true)
    }

    /// The meeting stopped last fails while an earlier one waits. No page here has to be left first, and in a
    /// kiosk there is none: the earlier meeting goes on, and the failed one keeps its audio and Retry.
    func testAFailureOfTheStoppedMeetingLetsTheWaitingOneGoOn() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        fixture.settings.meetingAudioRetentionPolicy = .afterTranscription
        func start() async throws -> MeetingSessionID {
            try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
                required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
            return try XCTUnwrap(fixture.coordinator.activeSession).id
        }
        let first = try await start()
        fixture.processing.hold = true
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        try await waitForProcessing(fixture)
        let second = try await start()
        _ = try await stop.value

        let secondStop = Task { try await fixture.coordinator.stopAndTranscribe() }
        try await waitForProcessing(fixture)
        fixture.processing.failsAfterHold = true
        fixture.processing.release()
        let outcome = await secondStop.result
        XCTAssertThrowsError(try outcome.get(), "Stop reports the failure of its own meeting")
        fixture.processing.failsAfterHold = false
        try await waitForProcessing(fixture)
        fixture.processing.finish()

        var saved: MeetingSession?
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while saved?.state != .completed || !fixture.coordinator.isQuiescent, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            saved = try await fixture.store.load(id: first)
        }
        XCTAssertEqual(saved?.state, .completed, "The waiting meeting must not wait for an answer to the failure")
        XCTAssertTrue(fixture.coordinator.waitingProcessing.isEmpty)
        await fixture.coordinator.sweepExpiredAudio()
        let failed = try await fixture.store.load(id: second)
        XCTAssertEqual(failed?.state, .failed)
        XCTAssertNil(failed?.recoveryResolvedAt)
        XCTAssertEqual(failed?.hasRetryableAudio, true)
    }

    /// The kiosk user is sent to the administrator only when something is wrong, not when the next
    /// recording puts the previous transcription aside.
    func testStatusOfAPutAsideTranscriptionIsNotAnError() {
        let id = UUID()
        func status(_ state: MeetingCoordinatorState, isBusy: Bool, waiting: Bool) -> String {
            MobileKioskRoot.status(state: state, isBusy: isBusy, isWaiting: { waiting && $0 == id })
        }
        XCTAssertEqual(status(.interrupted(id), isBusy: true, waiting: true), "Preparing recording…")
        XCTAssertEqual(status(.interrupted(id), isBusy: false, waiting: true), "Finishing recording…")
        XCTAssertEqual(status(.interrupted(id), isBusy: false, waiting: false),
                       "Recording was interrupted. Contact your administrator.")
        XCTAssertEqual(status(.processing(id, .transcribing), isBusy: false, waiting: false), "Finishing recording…")
        XCTAssertEqual(status(.idle, isBusy: false, waiting: false), "Ready to record")
    }

    func testPreparationFailureDoesNotAcquireCaptureOrChangeAdministratorPreferences() async throws {
        let fixture = try Fixture(failPreparation: true)
        addTeardownBlock { await fixture.cleanup() }
        do {
            try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
                required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
            XCTFail("A failed preparation must not admit a capture")
        } catch {
            XCTAssertEqual(fixture.arbiter.acquireCount, 0)
            XCTAssertFalse(fixture.coordinator.hasPendingStart)
            XCTAssertTrue(fixture.coordinator.isQuiescent)
            XCTAssertTrue(fixture.settings.meetingSaveAudio)
            XCTAssertEqual(fixture.settings.meetingAudioRetentionPolicy, .never)
            XCTAssertEqual(fixture.settings.selectedSpeechModel, .whisperSmall)
            let all = try await fixture.store.loadAll()
            XCTAssertTrue(all.isEmpty)
        }
    }

    func testUnavailableAdmissionDoesNotPrepareOrAcquireCapture() async throws {
        // If preparation is entered this fixture throws a different error.
        let fixture = try Fixture(failPreparation: true)
        addTeardownBlock { await fixture.cleanup() }
        do {
            try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
                required: fixture.required, privacyActivation: fixture.privacy,
                settings: fixture.settings, canStart: { false })
            XCTFail("A concealed or retired profile must not start a recording")
        } catch is CancellationError {
            XCTAssertEqual(fixture.arbiter.acquireCount, 0)
            XCTAssertTrue(fixture.coordinator.isQuiescent)
        }
    }

    func testProfileRetirementDuringPreparationDoesNotOpenMicrophone() async throws {
        var admitted = true
        let fixture = try Fixture(afterSpeechPreparation: { admitted = false })
        addTeardownBlock { await fixture.cleanup() }
        do {
            try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
                required: fixture.required, privacyActivation: fixture.privacy,
                settings: fixture.settings, canStart: { admitted })
            XCTFail("Preparation cannot transfer an old action into a new profile")
        } catch is CancellationError {
            XCTAssertEqual(fixture.arbiter.acquireCount, 0)
            XCTAssertFalse(fixture.coordinator.hasPendingStart)
            XCTAssertTrue(fixture.coordinator.isQuiescent)
            let sessions = try await fixture.store.loadAll()
            XCTAssertTrue(sessions.isEmpty)
            XCTAssertTrue(fixture.settings.meetingSaveAudio)
        }
    }

    /// The Local API uses this same start and stop: what the caller said about the recording is
    /// stored with it, and the next start follows a completed one without a visit to Pichi's own screen.
    func testLocalAPIRecordsThroughTheSameStartAndStop() async throws {
        let fixture = try Fixture(usesRequestedTitle: true)
        addTeardownBlock { await fixture.cleanup() }
        let dictionary = MobileWordDictionary(folder: fixture.root.appendingPathComponent("dictionaries"), settings: fixture.settings)
        try dictionary.add("Ефремцев")
        let visible = MobilePrivatePublicationContext(profile: PrivateProfileSnapshot(id: "synthetic", context: nil,
            generation: UUID(), rootDirectory: fixture.root, legacyRootDirectory: fixture.root, isReadable: true),
            projectionRevision: UUID())
        let recording = MobileLocalAPICoordinatorRecording(coordinator: fixture.coordinator, required: fixture.required,
            privacyActivation: fixture.privacy, settings: fixture.settings,
            publications: MobilePrivatePublicationTasks(capture: { visible }, validate: { $0 == visible }),
            store: fixture.store, wordDictionary: { dictionary })
        XCTAssertNil(recording.liveCorrection(), "nothing is being recorded")
        let named = MobileLocalAPI.RecordingDetails(title: "Встреча 1", location: "Офис, этаж 3", externalID: "42/7")
        var ids: [UUID] = []
        for (details, silence) in [(named, nil), (.init(), 300)] {
            let id = try await recording.start(details)
            ids.append(id)
            XCTAssertEqual(recording.state, .recording(id))
            XCTAssertEqual(recording.activeSessionID, id)
            let correct = await (try XCTUnwrap(recording.liveCorrection())).value
            XCTAssertEqual(correct("Позвони Эфремцеву", [], false), "Позвони Ефремцеву")
            try await recording.stop(expiredKeepAliveSeconds: silence)
            XCTAssertEqual(recording.state, .completed(id))
        }
        let saved = try await fixture.store.loadAll()
        XCTAssertEqual(Set(saved.map(\.id)), Set(ids), "the previous recording stays in the list")
        let first = try XCTUnwrap(saved.first { $0.id == ids[0] }), second = try XCTUnwrap(saved.first { $0.id == ids[1] })
        XCTAssertEqual(first.title, "Встреча 1")
        XCTAssertEqual(first.locationName, "Офис, этаж 3")
        XCTAssertEqual(first.savedLocationLabel(language: .russian), "Офис, этаж 3")
        XCTAssertEqual(first.externalID, "42/7")
        XCTAssertNil(first.defaultTitleBase, "a title from the caller is the recording's own name")
        XCTAssertNil(second.locationName)
        XCTAssertNil(second.externalID)
        XCTAssertNotNil(second.defaultTitleBase, "without a title Pichi uses its own")
        XCTAssertNil(first.expiredKeepAliveNotice, "it was stopped")
        XCTAssertEqual(second.expiredKeepAliveSeconds, 300, "it ended because its app went silent")
        let notice = try XCTUnwrap(second.expiredKeepAliveNotice)
        XCTAssertFalse(notice.contains("localAPI"), "both languages have the text")
        XCTAssertTrue(notice.contains("5"), notice)
    }

    /// The next visit begins while the last one is still transcribed: the Local API makes room as the Record button does.
    func testLocalAPIStartsWhileThePreviousIsTranscribed() async throws {
        let fixture = try Fixture()
        addTeardownBlock { await fixture.cleanup() }
        let visible = MobilePrivatePublicationContext(profile: PrivateProfileSnapshot(id: "synthetic", context: nil,
            generation: UUID(), rootDirectory: fixture.root, legacyRootDirectory: fixture.root, isReadable: true),
            projectionRevision: UUID())
        let dictionary = MobileWordDictionary(folder: fixture.root.appendingPathComponent("dictionaries"), settings: fixture.settings)
        let recording = MobileLocalAPICoordinatorRecording(coordinator: fixture.coordinator, required: fixture.required,
            privacyActivation: fixture.privacy, settings: fixture.settings,
            publications: MobilePrivatePublicationTasks(capture: { visible }, validate: { $0 == visible }),
            store: fixture.store, wordDictionary: { dictionary })
        XCTAssertTrue(recording.canStartNewRecording)
        let first = try await recording.start(.init(externalID: "visit-1"))
        XCTAssertFalse(recording.canStartNewRecording, "one recording at a time")
        fixture.processing.hold = true
        let stop = Task { try await recording.stop(expiredKeepAliveSeconds: nil) }
        defer { fixture.processing.finish() }
        try await waitForProcessing(fixture)
        XCTAssertTrue(recording.canStartNewRecording)

        let second = try await recording.start(.init(externalID: "visit-2"))
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(recording.state, .recording(second))
        XCTAssertEqual(recording.activeSessionExternalID, "visit-2")
        try await stop.value
        fixture.processing.finish()
        try await recording.stop(expiredKeepAliveSeconds: nil)
        var saved: MeetingSession?
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while saved?.state != .completed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            saved = try await fixture.store.load(id: first)
        }
        XCTAssertEqual(saved?.state, .completed, "The first transcription continues by itself")
        XCTAssertEqual(saved?.externalID, "visit-1")
    }

    /// A dictionary must not write back a name that the cleanup of private data has taken out of the live text.
    func testLiveTextOfARecordingWithCleanupIsNotWrittenByTheDictionaries() async throws {
        let fixture = try Fixture(cleansPrivateData: true)
        addTeardownBlock { await fixture.cleanup() }
        let dictionary = MobileWordDictionary(folder: fixture.root.appendingPathComponent("dictionaries"), settings: fixture.settings)
        try dictionary.add("Ефремцев")
        let recording = MobileLocalAPICoordinatorRecording(coordinator: fixture.coordinator, required: fixture.required,
            privacyActivation: fixture.privacy, settings: fixture.settings,
            publications: MobilePrivatePublicationTasks(capture: { nil }, validate: { _ in false }),
            store: fixture.store, wordDictionary: { dictionary })
        _ = try await fixture.coordinator.startRecording(configuration: fixture.configuration)
        XCTAssertEqual(fixture.coordinator.activeSession?.piiRedactionEnabled, true)
        XCTAssertNil(recording.liveCorrection())
    }

    // Generous deadlines: the shared CI runner is several times slower than a Mac. The loops end as soon as
    // the condition holds, and the assertions after them are unchanged.
    /// A start that waits for the last recording to let go of the microphone reads the same store as the
    /// cleanup of old audio, so a long history is read only once the new recording runs.
    func testTheHistoryIsNotReadAheadOfAStartThatWaitsForTheLastRecording() async throws {
        let reads = MaintenanceReads()
        let fixture = try Fixture(coordinatorStore: { ReadCountingStore(inner: $0, reads: reads) })
        addTeardownBlock { await fixture.cleanup() }
        try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
            required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
        await fixture.capture.onStart { reads.captureStarted() }
        fixture.arbiter.holdsRelease = true
        defer { fixture.arbiter.finishRelease() }
        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while !fixture.arbiter.isReleasing, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(fixture.arbiter.isReleasing)
        let readsBeforeNextStart = reads.count

        let next = Task {
            try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
                required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
        }
        try await Task.sleep(for: .milliseconds(200))
        fixture.arbiter.finishRelease()
        try await next.value
        _ = try await stop.value

        XCTAssertEqual(reads.countAtCaptureStart, readsBeforeNextStart)
    }

    func testTheAudioCleanupWaitsUntilTheRecordingIsOver() async throws {
        let reads = MaintenanceReads()
        let fixture = try Fixture(coordinatorStore: { ReadCountingStore(inner: $0, reads: reads) })
        addTeardownBlock { await fixture.cleanup() }
        try await MobileMeetingRecordingActions.start(coordinator: fixture.coordinator,
            required: fixture.required, privacyActivation: fixture.privacy, settings: fixture.settings)
        let readsWhileRecording = reads.count

        await fixture.coordinator.sweepExpiredAudio()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reads.count, readsWhileRecording, "nothing is read while the microphone records")

        _ = try await fixture.coordinator.stopAndTranscribe()
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while reads.count == readsWhileRecording, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(reads.count, readsWhileRecording, "the cleanup that was put off runs afterwards")
    }

    private func waitForProcessing(_ fixture: Fixture) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while !fixture.processing.isWaiting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard !fixture.processing.isWaiting else { return }
        // Rarely seen on the CI runner only: these two values tell a slow step from a refused Stop.
        let stopped = await fixture.capture.hasStopped
        XCTFail("Stop must reach the injected processing boundary: state \(fixture.coordinator.state), audio files closed: \(stopped)")
        throw SyntheticFailure.preparation
    }

    private func waitForMicrophoneLevel(_ coordinator: MeetingSessionCoordinator, expectedPeak: Float) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while coordinator.trackHealth[.microphone]?.status != .healthy, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let health = try XCTUnwrap(coordinator.trackHealth[.microphone],
            "The capture event must reach the same microphone meter used by ordinary recording")
        XCTAssertEqual(health.status, .healthy)
        // Capture and the real retained-PCM writer both publish meter events. The
        // writer normalizes the peak asynchronously, so either healthy update is valid.
        XCTAssertGreaterThan(expectedPeak, 0.02, "The invented input must excite the shared waveform")
        XCTAssertTrue(health.level.isFinite)
        XCTAssertGreaterThan(health.level, 0.02)
        XCTAssertLessThanOrEqual(health.level, 1)
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    private func capture(_ host: KioskWindow, step: String) throws {
        let image = host.image()
        let revision = ProcessInfo.processInfo.environment["PICHI_TEST_REVISION"] ?? "unspecified-revision"
        let name = "kiosk-recording-\(step)-\(revision)"
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let output = ProcessInfo.processInfo.environment["PICHI_KIOSK_EVIDENCE_DIR"] {
            let directory = URL(fileURLWithPath: output, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent(name + ".png"))
        }
    }

    private nonisolated enum SyntheticFailure: Error { case preparation }

    final class Fixture {
        static let secret = "Synthetic hidden transcript Ёё 4829"
        let suite = "MobileKioskRecordingTests.\(UUID().uuidString)"
        let root: URL
        let defaults: UserDefaults
        let settings: SettingsStore
        let store: MeetingSessionStore
        let capture = SyntheticCapture()
        let processing = SyntheticProcessing()
        let arbiter = SyntheticArbiter()
        let coordinator: MeetingSessionCoordinator
        let required: MobileRequiredResources
        let privacy: MobilePrivacyActivation
        let access = MobileKioskAccess(storage: MemoryCredentialStore())
        let configuration: MeetingCaptureConfiguration

        /// `streams`: the text is written while the recording runs. `folder`: what an earlier launch has left.
        init(failPreparation: Bool = false, usesRequestedTitle: Bool = false, cleansPrivateData: Bool = false,
             streams: Bool = false, savesAudio: Bool = true, folder: URL? = nil,
             afterSpeechPreparation: @escaping @MainActor () -> Void = {},
             coordinatorStore: (MeetingSessionStore) -> any MeetingSessionStoring = { $0 },
             locationResolver: ((SettingsStore) -> any MeetingLocationResolving)? = nil) throws {
            root = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            settings = SettingsStore(defaults: defaults)
            settings.fluidMeetEnabled = true
            settings.selectedSpeechModel = streams ? .parakeetTDTv2 : .whisperSmall
            if streams { settings.meetingTranscriptionBackendID = .productionDefault }
            settings.meetingSaveAudio = true
            settings.meetingAudioRetentionPolicy = .never
            settings.meetingSpeakerLabelsEnabled = false
            settings.meetingPIIRedactionRequested = false
            settings.meetingPIIRedactionEnabled = false
            store = MeetingSessionStore(rootDirectory: root.appendingPathComponent("meetings"))
            var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: Self.secret,
                languageCode: streams ? "en" : "ru", microphone: .init(captureDeviceID: "synthetic-kiosk-input",
                    displayName: "Synthetic input"), audioStorageMode: savesAudio ? .retainedFiles : .memoryOnly,
                speakerLabelsEnabled: false, piiRedactionEnabled: cleansPrivateData,
                transcriptionBackendID: streams ? nil : MeetingBackendID.legacyCompatibility.rawValue)
            if streams { configuration.speakerProcessingMode = .streaming }
            let recorded = configuration
            self.configuration = recorded
            coordinator = MeetingSessionCoordinator(store: coordinatorStore(store), capture: capture, processing: processing,
                audioArbiter: arbiter, settings: settings,
                locationResolver: locationResolver?(settings),
                defaultConfigurationResolver: { _, title in
                    guard usesRequestedTitle else { return recorded }
                    // As the app's own resolver: the requested title, with a time added to a default one.
                    var requested = recorded
                    requested.title = title
                    requested.timestampDefaultTitle = true
                    return requested
                }, registeredModelsExistOnDisk: { streams ? true : PichiMeetingProviderFactory.registeredModelsExistOnDisk(for: $0) },
                processingLogger: { _ in })
            let artifact = MeetingNemotronModelArtifact(packageURL: root.appendingPathComponent("invented-artifact"),
                totalByteCount: 1, fileCount: 1, manifestSHA256: "synthetic", entryMetadataSHA256: "synthetic")
            let speakerStore = MeetingDiarizationModelStore(supportsOwnerVoiceVerification: false,
                validate: { artifact }, install: { _ in throw SyntheticFailure.preparation })
            required = MobileRequiredResources(prepareSpeech: {
                if failPreparation { throw SyntheticFailure.preparation }
                afterSpeechPreparation()
            }, speakerStore: { _ in speakerStore })
            privacy = MobilePrivacyActivation(settings: settings, prepare: { _ in
                XCTFail("Privacy was disabled by the administrator")
                throw SyntheticFailure.preparation
            })
        }

        func cleanup() async {
            processing.finish()
            await coordinator.shutdownForTermination()
            await capture.shutdownForTermination()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    nonisolated final class MemoryCredentialStore: MobileKioskCredentialStoring, @unchecked Sendable {
        func read() throws -> Data? { nil }
        func write(_ data: Data) throws { throw SyntheticFailure.preparation }
    }

    actor SyntheticCapture: MeetingCaptureControlling {
        private var writer: MeetingAudioChunkWriter?
        private var startedAt = Date()
        private(set) var measuredPeak: Float = 0
        private(set) var hasStopped = false
        private var started: (@Sendable () -> Void)?
        private var stopped: (@Sendable (MeetingSessionID) async -> Void)?
        private var report: (@Sendable (MeetingCaptureEvent) -> Void)?

        func onStart(_ action: @escaping @Sendable () -> Void) { started = action }
        /// The microphone is off and its file is closed; the last words are still being recognized.
        func onStop(_ action: @escaping @Sendable (MeetingSessionID) async -> Void) { stopped = action }
        func send(_ event: MeetingCaptureEvent) { report?(event) }
        func preflightPermissions() async throws {}

        func start(session: MeetingSession, configuration: MeetingCaptureConfiguration,
                   sessionDirectory: URL, eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
                   liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
            started?()
            report = eventHandler
            startedAt = session.startedAt
            hasStopped = false
            let track = MeetingAudioTrack(id: UUID(), kind: .microphone,
                sourceIdentifier: configuration.microphone.captureDeviceID,
                sourceDisplayName: configuration.microphone.displayName,
                format: nil, timebase: session.timebase, health: .waiting, chunks: [])
            let output = try MeetingAudioChunkWriter(track: track, sessionDirectory: sessionDirectory,
                chunkDuration: 60, eventHandler: eventHandler)
            writer = output
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000, channels: 1, interleaved: false))
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
            pcm.frameLength = 24_000
            let samples = try XCTUnwrap(pcm.floatChannelData?[0])
            measuredPeak = 0
            for frame in 0..<24_000 {
                let value = 0.1 * sin(Float(frame) * 0.1)
                samples[frame] = value
                measuredPeak = max(measuredPeak, abs(value))
            }
            let sample = try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm, presentationTime: .zero)
            guard output.enqueue(sample) else { throw SyntheticFailure.preparation }
            // The production iOS capture reports the accepted PCM's peak through this event.
            // Keep the returned track waiting so the test verifies that event-to-meter path.
            eventHandler(.trackHealth(trackID: track.id, health: .init(status: .healthy,
                lastPresentationTime: .init(value: 0, timescale: 16_000), lastSampleAt: Date(),
                level: min(1, measuredPeak), droppedSampleCount: 0, detail: nil, silentForSeconds: 0)))
            return .init(tracks: [track], firstPresentationTime: .init(value: 0, timescale: 16_000))
        }

        func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
            guard let writer else { throw SyntheticFailure.preparation }
            self.writer = nil
            let track = await writer.stop()
            hasStopped = true
            await stopped?(sessionID)
            return .init(tracks: [track], stoppedAt: startedAt.addingTimeInterval(1.5))
        }

        func shutdownForTermination() async {
            if let writer { self.writer = nil; _ = await writer.stop() }
        }
    }

    final class SyntheticProcessing: MeetingProcessingControlling {
        var hold = false
        var failsAfterHold = false
        private(set) var isWaiting = false
        private var continuation: CheckedContinuation<Void, Never>?
        /// The text of the pass after the recording; by default one secret phrase.
        var finalSegments: ((MeetingSession) throws -> [MeetingTranscriptSegment])?
        private var checkpoint: (@MainActor (MeetingPCMTranscriptBatch) async throws -> Void)?
        private var preview: (@MainActor @Sendable (MeetingLivePartial?) async throws -> Void)?

        func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration,
                                      backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
            try XCTUnwrap(MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID))
        }

        func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                                checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
                                preview: @escaping @MainActor @Sendable (MeetingLivePartial?) async throws -> Void) async throws {
            self.checkpoint = checkpoint
            self.preview = preview
        }

        /// Finished words, as the recognizer hands them over while the recording runs or is being stopped.
        func write(_ segments: [MeetingTranscriptSegment]) async throws {
            try await XCTUnwrap(checkpoint)(.init(segments: segments))
        }

        /// The words of the phrase that is not finished yet.
        func draft(_ text: String?, start: Double = 0, endsRecording: Bool = false) async throws {
            try await XCTUnwrap(preview)(text.map {
                var partial = MeetingLivePartial(id: UUID(), text: $0, start: start)
                partial.endsRecording = endsRecording
                return partial
            })
        }

        func cancelMemoryAudio(sessionID: MeetingSessionID) async { checkpoint = nil; preview = nil }

        func process(session: MeetingSession, sessionDirectory: URL,
                     progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
            progress(.transcribing)
            if hold {
                isWaiting = true
                await withTaskCancellationHandler {
                    await withCheckedContinuation { gate in
                        if Task.isCancelled { gate.resume() } else { continuation = gate }
                    }
                } onCancel: {
                    Task { @MainActor in
                        self.continuation?.resume()
                        self.continuation = nil
                    }
                }
                isWaiting = false
                try Task.checkCancellation()
                if failsAfterHold { throw SyntheticFailure.preparation }
            }
            let track = try XCTUnwrap(session.audioTracks.first)
            let segments = try finalSegments?(session) ?? [.init(id: UUID(), start: .init(value: 0, timescale: 16_000),
                end: .init(value: 24_000, timescale: 16_000), sourceTrackID: track.id, speakerID: nil,
                text: Fixture.secret, revision: 0, status: .final, overlap: .none, completeness: .complete)]
            return .init(speakers: [], segments: segments,
                attempt: .init(id: UUID(), startedAt: Date(), completedAt: Date(), stage: .completed,
                    pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: "synthetic",
                    asrModel: "synthetic", diarizationModel: nil, lastCompletedTrackID: track.id, errorCode: nil))
        }

        func finish() {
            hold = false
            release()
        }

        /// Lets the held transcription go on; the next one is held again.
        func release() {
            let pending = continuation
            continuation = nil
            pending?.resume()
        }
    }

    final class SyntheticArbiter: MeetingAudioActivityArbitrating {
        private(set) var acquireCount = 0
        private(set) var releaseCount = 0
        private(set) var hasLease = false
        var holdsRelease = false
        private var held: CheckedContinuation<Void, Never>?
        var isReleasing: Bool { held != nil }
        func finishRelease() {
            holdsRelease = false
            held?.resume()
            held = nil
        }
        func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
            XCTAssertFalse(hasLease)
            hasLease = true
            acquireCount += 1
            return .init(id: UUID())
        }
        func release(_ lease: MeetingAudioActivityLease) async {
            if holdsRelease { await withCheckedContinuation { held = $0 } }
            XCTAssertTrue(hasLease)
            hasLease = false
            releaseCount += 1
        }
    }

    private nonisolated final class MaintenanceReads: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        private var atStart: Int?
        var count: Int { lock.withLock { reads } }
        var countAtCaptureStart: Int? { lock.withLock { atStart } }
        func read() { lock.withLock { reads += 1 } }
        func captureStarted() { lock.withLock { atStart = reads } }
    }

    private actor ReadCountingStore: MeetingSessionStoring {
        private let inner: MeetingSessionStore
        private let reads: MaintenanceReads

        init(inner: MeetingSessionStore, reads: MaintenanceReads) { self.inner = inner; self.reads = reads }

        func loadHistoryForMaintenance() async throws -> [MeetingSession] {
            reads.read()
            return try await inner.loadHistoryForMaintenance()
        }
        func prepareCapturePersistencePolicy() async throws -> MeetingCapturePersistencePolicy {
            try await inner.prepareCapturePersistencePolicy()
        }
        func captureOwnership(for id: MeetingSessionID, configuration: MeetingCaptureConfiguration) async throws
            -> MeetingProfileOwnership? {
            try await inner.captureOwnership(for: id, configuration: configuration)
        }
        func cancelCaptureAdmission(for id: MeetingSessionID) async { await inner.cancelCaptureAdmission(for: id) }
        func create(_ session: MeetingSession) async throws { try await inner.create(session) }
        func save(_ session: MeetingSession) async throws { try await inner.save(session) }
        func load(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.load(id: id) }
        func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws
            -> (session: MeetingSession, directory: URL)? {
            try await inner.loadExistingSource(id: id, expectedOwnership: expectedOwnership)
        }
        func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.loadTranscript(id: id) }
        func loadAll() async throws -> [MeetingSession] { try await inner.loadAll() }
        func loadRecoverable() async throws -> [MeetingSession] { try await inner.loadRecoverable() }
        func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await inner.sessionDirectory(for: id) }
        func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
            try await inner.existingSessionDirectory(for: id)
        }
        func delete(id: MeetingSessionID) async throws { try await inner.delete(id: id) }
        func delete(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership,
                    validating: @Sendable (MeetingSession) throws -> Void) async throws {
            try await inner.delete(id: id, expectedOwnership: expectedOwnership, validating: validating)
        }
        func deleteAudioFiles(for id: MeetingSessionID) async throws { try await inner.deleteAudioFiles(for: id) }
        func deleteAudioFiles(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws {
            try await inner.deleteAudioFiles(for: id, expectedOwnership: expectedOwnership)
        }
    }

    private final class KioskWindow {
        let window: UIWindow
        weak var previous: UIWindow?

        init(coordinator: MeetingSessionCoordinator, required: MobileRequiredResources,
             privacy: MobilePrivacyActivation, access: MobileKioskAccess,
             audioArbiter: any MeetingAudioActivityArbitrating) throws {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive })
            previous = scene.windows.first { $0.isKeyWindow }
            window = UIWindow(windowScene: scene)
            window.windowLevel = .init(rawValue: UIWindow.Level.normal.rawValue + 1)
            window.rootViewController = UIHostingController(rootView: AdaptiveAppTheme(accent: .blue) {
                MobileKioskRoot(coordinator: coordinator, required: required,
                    privacyActivation: privacy, access: access, audioArbiter: audioArbiter)
            })
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
        }

        func close() {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }

        // Hosted SwiftUI does not expose an XCUI accessibility snapshot in this process.
        // These native frames are visually reviewed; MobileKioskUITests owns AX assertions.
        func image() -> UIImage {
            window.layoutIfNeeded()
            return UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
        }
    }
}
