@preconcurrency import AVFoundation
import CoreMedia
import os
import XCTest
@testable import PichiVoiceMobile

/// The shipping microphone runtime, PCM writer and coordinator across phone calls and device
/// changes. Only the hardware, its notification centre and the recognizer are invented.
@MainActor
final class MobileCaptureInterruptionTests: XCTestCase {
#if DEBUG
    func testInterruptionKeepsTheRecordingAndRecordsTheGap() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        await rig.interrupt()
        XCTAssertEqual(rig.input.suspends, 1)
        // A late tap of the silenced engine is not admitted.
        rig.input.deliver(at: 1_003)
        await rig.endInterruption(shouldResume: true)
        XCTAssertEqual(rig.input.starts, 2)
        rig.input.deliver(at: 1_010)
        try await rig.runtime.stop()
        let track = await rig.writer.stop()

        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceRecovered])
        XCTAssertEqual(track.chunks.count, 2)
        let first = try XCTUnwrap(track.chunks.first), second = try XCTUnwrap(track.chunks.last)
        XCTAssertEqual(first.presentationStart.seconds, 1_000, accuracy: 0.001)
        XCTAssertEqual(second.presentationStart.seconds, 1_010, accuracy: 0.001,
            "Audio after the pause keeps its own time, so the gap stays in the timeline")
        XCTAssertEqual(second.discontinuities.map(\.kind), [.clockDiscontinuity])
        for chunk in track.chunks {
            XCTAssertEqual(chunk.finalizationState, .finalized)
            let audio = try chunk.storedSound.open(at: chunk.fileURL(relativeTo: rig.directory))
            XCTAssertEqual(audio.length, 16_000)
        }
        XCTAssertEqual(rig.input.shutdowns, 1)
    }

    /// The microphone clock ran ahead of the host clock, so the restarted input reports a time the
    /// recording has already passed. The live source timeline refuses time that goes backwards.
    func testRestartNeverStartsBeforeTheAudioAlreadyRecorded() async throws {
        let consumer = try TimelineConsumer()
        let rig = try RuntimeRig(consumer: consumer)
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        await rig.interrupt()
        await rig.endInterruption(shouldResume: true)
        rig.input.deliver(at: 1_000.5)
        rig.input.deliver(at: 1_001.5)
        try await rig.runtime.stop()
        let track = await rig.writer.stop()

        XCTAssertEqual(consumer.rejected, 0)
        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceRecovered])
        XCTAssertEqual(track.chunks.count, 2)
        XCTAssertEqual(try XCTUnwrap(track.chunks.last).presentationStart.seconds, 1_001, accuracy: 0.001)
    }

    func testNothingFromAFailedRestartEntersTheRecording() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        await rig.interrupt()
        rig.input.failStarts(1, delivering: 1_005)
        await rig.endInterruption(shouldResume: true)
        try await self.wait { rig.events.interruptions.contains(.sourceRecovered) }
        rig.input.deliver(at: 1_010)
        try await rig.runtime.stop()
        let track = await rig.writer.stop()

        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceRecovered])
        XCTAssertEqual(track.chunks.map { $0.presentationStart.seconds.rounded() }, [1_000, 1_010])
    }

    /// The system can skip a moment of input without any notification.
    func testAHoleInTheMicrophoneTimelineKeepsTheRecordingAndItsTime() async throws {
        let consumer = try TimelineConsumer()
        let rig = try RuntimeRig(consumer: consumer)
        defer { rig.remove() }
        try await rig.runtime.start()
        await rig.deliver(at: 1_000)
        await rig.deliver(at: 1_001.1)
        await rig.deliver(at: 1_002.1)
        try await rig.runtime.stop()
        let track = await rig.writer.stop()

        XCTAssertEqual(rig.events.interruptions, [], "A tenth of a second neither ends nor marks the recording")
        XCTAssertEqual(track.health.droppedSampleCount, 0)
        XCTAssertEqual(consumer.rejected, 0)
        XCTAssertEqual(track.chunks.count, 2)
        XCTAssertEqual(try XCTUnwrap(track.chunks.first).presentationStart.seconds, 1_000, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(track.chunks.last).presentationStart.seconds, 1_001.1, accuracy: 0.001)
        XCTAssertEqual(try rig.recordedFrames(track), 48_000)
    }

    /// Lost sound is never presented as a complete recording, even when no packet was refused.
    func testAHoleFromHalfASecondIsReportedOnceWithItsSize() async throws {
        for (hole, isReported) in [(0.4, false), (0.6, true), (5, true)] {
            let consumer = try TimelineConsumer()
            let rig = try RuntimeRig(consumer: consumer)
            defer { rig.remove() }
            try await rig.runtime.start()
            await rig.deliver(at: 1_000)
            await rig.deliver(at: 1_001 + hole)
            await rig.deliver(at: 1_002 + hole)
            try await rig.runtime.stop()
            let track = await rig.writer.stop()

            XCTAssertEqual(rig.events.interruptions, isReported ? [.transcriptCoverageIncomplete] : [], "\(hole)")
            XCTAssertEqual(track.health.droppedSampleCount, isReported ? 1 : 0, "\(hole)")
            let boundary = try XCTUnwrap(track.chunks.flatMap(\.discontinuities).first)
            XCTAssertEqual(try XCTUnwrap(boundary.gapSeconds), hole, accuracy: 0.001)
            XCTAssertEqual(consumer.rejected, 0)
            XCTAssertEqual(try rig.recordedFrames(track), 48_000)
        }
    }

    func testAClockThatMovesBackIsNotAHole() async throws {
        let consumer = try TimelineConsumer()
        let rig = try RuntimeRig(consumer: consumer)
        defer { rig.remove() }
        try await rig.runtime.start()
        await rig.deliver(at: 1_000)
        await rig.deliver(at: 990)
        await rig.deliver(at: 991)
        try await rig.runtime.stop()
        let track = await rig.writer.stop()

        XCTAssertEqual(rig.events.interruptions, [])
        XCTAssertEqual(track.health.droppedSampleCount, 0)
        XCTAssertEqual(track.chunks.flatMap(\.discontinuities).compactMap(\.gapSeconds), [])
        XCTAssertEqual(consumer.rejected, 0)
        XCTAssertEqual(try rig.recordedFrames(track), 48_000)
    }

    func testAnUnusablePacketIsSkippedAndCountedAndLaterAudioIsKept() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        rig.input.deliver(at: 1_001, corrupt: true)
        rig.input.deliver(at: 1_002)
        try await rig.runtime.stop()
        let track = await rig.writer.stop()

        XCTAssertEqual(rig.events.interruptions, [.transcriptCoverageIncomplete])
        XCTAssertEqual(track.health.droppedSampleCount, 1)
        XCTAssertEqual(track.chunks.map { $0.presentationStart.seconds.rounded() }, [1_000, 1_002])
        XCTAssertEqual(try rig.recordedFrames(track), 32_000)
    }

    func testMoreThanTwoSecondsOfUnusablePacketsEndCaptureAndKeepWhatWasRecorded() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        for second in 1...3 { rig.input.deliver(at: 1_000 + Double(second), corrupt: true) }
        do {
            try await rig.runtime.stop()
            XCTFail("A microphone without usable audio cannot look like a normal Stop")
        } catch { XCTAssertEqual(error as? MeetingCapturePCMError, .nonFiniteSample) }
        let track = await rig.writer.stop()

        XCTAssertEqual(rig.events.interruptions, [.transcriptCoverageIncomplete, .clockDiscontinuity, .captureStoppedUnexpectedly])
        XCTAssertEqual(try rig.recordedFrames(track), 16_000)
    }

    /// The two seconds count a run without usable audio, not every loss of a long recording.
    func testSeparateUnusablePacketsNeverAddUpToTheEndOfTheRecording() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        for second in 0..<9 { await rig.deliver(at: 1_000 + Double(second), corrupt: second % 2 == 1) }
        try await rig.runtime.stop()
        let track = await rig.writer.stop()

        XCTAssertEqual(rig.events.interruptions, Array(repeating: .transcriptCoverageIncomplete, count: 4))
        XCTAssertEqual(track.health.droppedSampleCount, 4)
        XCTAssertEqual(try rig.recordedFrames(track), 5 * 16_000)
    }

    /// While the microphone is closed, nothing it still sends is recorded, counted or ends the recording.
    func testNothingFromAClosedMicrophoneEntersTheFile() async throws {
        let consumer = try TimelineConsumer()
        let rig = try RuntimeRig(consumer: consumer)
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        await rig.interrupt()
        for second in 2...8 { rig.input.deliver(at: 1_000 + Double(second), corrupt: second % 4 != 0) }
        await rig.endInterruption(shouldResume: true)
        rig.input.deliver(at: 1_010)
        try await rig.runtime.stop()
        let track = await rig.writer.stop()

        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceRecovered])
        XCTAssertEqual(consumer.rejected, 0)
        XCTAssertEqual(track.health.droppedSampleCount, 0)
        XCTAssertEqual(track.chunks.map { $0.presentationStart.seconds.rounded() }, [1_000, 1_010])
        XCTAssertEqual(try rig.recordedFrames(track), 32_000)
    }

    func testVoiceEnrollmentStillEndsOnAHoleInTheTimeline() async throws {
        let rig = try RuntimeRig(resumes: false)
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        rig.input.deliver(at: 1_001.1)
        do {
            try await rig.runtime.stop()
            XCTFail("One uninterrupted sample is required")
        } catch { XCTAssertEqual(error as? MeetingCapturePCMError, .timelineDiscontinuity) }
        XCTAssertEqual(rig.events.interruptions, [.clockDiscontinuity, .captureStoppedUnexpectedly])
        _ = await rig.writer.stop()
    }

    func testEndWithoutShouldResumeInTheBackgroundResumesWhenTheAppIsOpened() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        await rig.post(UIApplication.didEnterBackgroundNotification)
        await rig.interrupt()
        await rig.endInterruption(shouldResume: false)
        XCTAssertEqual(rig.input.starts, 1)
        XCTAssertEqual(rig.events.interruptions, [.sourceLost])
        await rig.post(UIApplication.didBecomeActiveNotification)
        XCTAssertEqual(rig.input.starts, 2)
        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceRecovered])
        try await rig.runtime.stop()
    }

    func testConfigurationChangeRestartsAStoppedEngineOnly() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        await rig.post(.AVAudioEngineConfigurationChange, object: rig.input.configurationSource)
        XCTAssertEqual(rig.input.starts, 1, "A running engine on the same microphone needs no restart")
        rig.input.stopEngine()
        await rig.post(.AVAudioEngineConfigurationChange, object: NSObject())
        XCTAssertEqual(rig.input.starts, 1, "Another engine's change is not ours")
        await rig.post(.AVAudioEngineConfigurationChange, object: rig.input.configurationSource)
        XCTAssertEqual(rig.input.starts, 2)
        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceRecovered])
        try await rig.runtime.stop()
    }

    func testMediaServicesResetRecreatesTheInput() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        await rig.post(AVAudioSession.mediaServicesWereLostNotification)
        await rig.post(AVAudioSession.mediaServicesWereResetNotification)
        XCTAssertEqual(rig.input.rebuilds, 1)
        XCTAssertEqual(rig.input.starts, 2)
        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceRecovered])
        try await rig.runtime.stop()
    }

    func testFailedRestartsEndCaptureAndKeepWhatWasRecorded() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        rig.input.failStarts(100)
        rig.input.stopEngine()
        await rig.post(.AVAudioEngineConfigurationChange, object: rig.input.configurationSource)
        try await self.wait { rig.events.interruptions.contains(.captureStoppedUnexpectedly) }
        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceLost, .captureStoppedUnexpectedly])
        XCTAssertEqual(rig.input.starts, 1 + IOSMeetingCaptureRecovery.restartDelays.count)
        do {
            try await rig.runtime.stop()
            XCTFail("A microphone that never came back must be reported")
        } catch {
            XCTAssertTrue(error is IOSMeetingCaptureStoppedError, "\(error)")
        }
        let track = await rig.writer.stop()
        let chunk = try XCTUnwrap(track.chunks.first)
        let audio = try chunk.storedSound.open(at: chunk.fileURL(relativeTo: rig.directory))
        XCTAssertEqual(audio.length, 16_000)
    }

    func testStopDuringAPauseSucceedsEvenWhenTheSessionCannotBeRestored() async throws {
        let rig = try RuntimeRig()
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        await rig.interrupt()
        rig.input.failShutdown()
        try await rig.runtime.stop()
        await rig.endInterruption(shouldResume: true)
        XCTAssertEqual(rig.input.starts, 1, "A stopped runtime never opens the microphone again")
        let track = await rig.writer.stop()
        XCTAssertEqual(track.chunks.count, 1)
        XCTAssertEqual(track.chunks.first?.finalizationState, .finalized)
    }

    func testVoiceEnrollmentStillEndsOnAnInterruption() async throws {
        let rig = try RuntimeRig(resumes: false)
        defer { rig.remove() }
        try await rig.runtime.start()
        await rig.interrupt()
        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .captureStoppedUnexpectedly])
        do {
            try await rig.runtime.stop()
            XCTFail("One uninterrupted sample is required")
        } catch {}
        _ = await rig.writer.stop()
    }

    func testCoordinatorShowsThePauseAndTheSameRecordingContinues() async throws {
        let rig = try CoordinatorRig()
        addTeardownBlock { await rig.cleanup() }
        let session = try await rig.coordinator.startRecording(configuration: rig.configuration)
        rig.input.deliver(at: 1_000)
        rig.postInterruption(.began)
        try await self.wait { rig.coordinator.activeSession?.isCapturePaused == true }
        XCTAssertEqual(rig.coordinator.state, .recordingDegraded(session.id))
        XCTAssertTrue(rig.coordinator.isRecording)
        XCTAssertTrue(rig.coordinator.isCapturePaused)
        XCTAssertEqual(MobileKioskRoot.recordingStatus(of: rig.coordinator, isBusy: false), "Recording paused",
            "The kiosk must not promise a recording while a call holds the microphone")

        rig.postInterruption(.ended, shouldResume: true)
        try await self.wait { rig.coordinator.state == .recording(session.id) }
        XCTAssertEqual(rig.coordinator.activeSession?.isCapturePaused, false)
        XCTAssertFalse(rig.coordinator.isCapturePaused)
        XCTAssertEqual(MobileKioskRoot.recordingStatus(of: rig.coordinator, isBusy: false), "Recording")
        rig.input.deliver(at: 1_010)
        let finished = try await rig.coordinator.stopAndTranscribe()

        XCTAssertEqual(finished.id, session.id)
        XCTAssertEqual(finished.state, .completed)
        XCTAssertEqual(finished.audioTracks.first?.chunks.count, 2)
        XCTAssertFalse(finished.stoppedRecordingByItself)
    }

    func testAFinishedRecordingWithASkippedMomentSaysSoOnItsPage() async throws {
        let rig = try CoordinatorRig()
        addTeardownBlock { await rig.cleanup() }
        _ = try await rig.coordinator.startRecording(configuration: rig.configuration)
        rig.input.deliver(at: 1_000)
        rig.input.deliver(at: 1_001, corrupt: true)
        rig.input.deliver(at: 1_002)
        let finished = try await rig.coordinator.stopAndTranscribe()

        XCTAssertEqual(finished.state, .completed)
        XCTAssertEqual(finished.transcriptIsComplete, false)
        XCTAssertTrue(finished.showsIncompleteTranscriptNotice)
    }

    func testAFinishedRecordingWithoutSpeechExplainsItsEmptyPage() async throws {
        let rig = try CoordinatorRig()
        rig.processing.findsSpeech = false
        addTeardownBlock { await rig.cleanup() }
        _ = try await rig.coordinator.startRecording(configuration: rig.configuration)
        rig.input.deliver(at: 1_000)
        let finished = try await rig.coordinator.stopAndTranscribe()

        XCTAssertEqual(finished.state, .completed)
        XCTAssertFalse(finished.hasTranscriptText, "Copy and export have nothing to offer")
        XCTAssertEqual(finished.missingTranscriptReason, "Your captured audio is preserved")
    }

    /// The page asks before it transcribes again, because the new text takes the person's edits with it.
    func testTranscribingAgainReplacesEditsWithoutAnUndo() async throws {
        let rig = try CoordinatorRig()
        addTeardownBlock { await rig.cleanup() }
        _ = try await rig.coordinator.startRecording(configuration: rig.configuration)
        rig.input.deliver(at: 1_000)
        let finished = try await rig.coordinator.stopAndTranscribe()
        let spoken = try XCTUnwrap(finished.transcriptSegments.first)
        let edited = try await rig.coordinator.editTranscriptText(sessionID: finished.id, segmentID: spoken.id, text: "Corrected words.",
                                                                  expectedRevision: spoken.revision)
        XCTAssertEqual(edited.transcriptSegments.map(\.text), ["Corrected words."])
        XCTAssertTrue(rig.coordinator.canUndoCorrection(sessionID: finished.id))

        let repeated = try await rig.coordinator.retryProcessing(sessionID: finished.id)
        XCTAssertEqual(repeated.transcriptSegments.map(\.text), ["Invented words."])
        XCTAssertFalse(rig.coordinator.canUndoCorrection(sessionID: finished.id), "Nothing brings the edit back")
    }

    /// An interrupted recording keeps the text heard so far, which can be edited like any other. Both buttons of its
    /// page ask first, as the menu does; without text there is nothing to lose and they start at once.
    func testRecoveryAsksBeforeItReplacesTheTextOfAnInterruptedRecording() async throws {
        let rig = try CoordinatorRig()
        addTeardownBlock { await rig.cleanup() }
        _ = try await rig.coordinator.startRecording(configuration: rig.configuration)
        rig.input.deliver(at: 1_000)
        var interrupted = try await rig.coordinator.stopAndTranscribe()
        interrupted.state = .interrupted
        for restarts in [false, true] {
            XCTAssertNotNil(MobileRecordingConfirmation.beforeTranscribing(interrupted.listed, restarts: restarts))
            guard case let .transcript(session, kept)? = MobileRecordingConfirmation.beforeTranscribing(interrupted, restarts: restarts) else {
                XCTFail("The page asks before it replaces text"); continue
            }
            XCTAssertEqual(session.id, interrupted.id)
            XCTAssertEqual(kept, restarts, "Yes does what the button said")
        }
        interrupted.transcriptSegments = []
        XCTAssertNil(MobileRecordingConfirmation.beforeTranscribing(interrupted, restarts: false))
        XCTAssertNil(MobileRecordingConfirmation.beforeTranscribing(interrupted, restarts: true))
    }

    func testLostMicrophoneEndsTheRecordingAndTranscribesWhatWasCaptured() async throws {
        let rig = try CoordinatorRig()
        rig.coordinator.transcribesAfterUnexpectedStop = true
        addTeardownBlock { await rig.cleanup() }
        let session = try await rig.coordinator.startRecording(configuration: rig.configuration)
        rig.loseMicrophone()
        try await self.wait { rig.coordinator.state == .completed(session.id) }
        XCTAssertEqual(rig.processing.runs, 1)
        let events = try XCTUnwrap(rig.coordinator.latestCompletedSession?.events.map(\.kind))
        XCTAssertTrue(events.contains(.captureStoppedUnexpectedly))
    }

    /// A recording ended by itself, with nothing to transcribe or with a transcription that failed, while an earlier
    /// meeting waits. The queue goes on, but a kiosk has no history: it must not say that the lost one was saved.
    func testTheKioskReportsALostRecordingWhileEarlierOnesAreFinished() async throws {
        for hasAudio in [true, false] {
            let rig = try CoordinatorRig()
            rig.coordinator.transcribesAfterUnexpectedStop = true
            addTeardownBlock { await rig.cleanup() }
            let coordinator = rig.coordinator
            func status() -> String { MobileKioskRoot.recordingStatus(of: coordinator, isBusy: false) }
            let first = try await coordinator.startRecording(configuration: rig.configuration)
            rig.input.deliver(at: 1_000)
            rig.processing.isHeld = true
            let stop = Task { try await coordinator.stopAndTranscribe() }
            try await self.wait { rig.processing.runs == 1 }
            let second = try await coordinator.startRecording(configuration: rig.configuration)
            _ = try await stop.value
            XCTAssertTrue(coordinator.waitingProcessing.contains(first.id))

            rig.processing.isHeld = false
            rig.processing.failing = [second.id]
            rig.loseMicrophone(afterSpeaking: hasAudio)
            try await self.wait { coordinator.state == .completed(first.id) }
            XCTAssertEqual(status(), "Recording could not be completed. Contact your administrator.", "audio \(hasAudio)")

            rig.input.failStarts(0)
            // The finished meeting is shown a moment before its task ends; the kiosk offers Start by this property.
            try await self.wait { coordinator.canStartNewRecording }
            _ = try await coordinator.startRecording(configuration: rig.configuration)
            XCTAssertEqual(status(), "Recording", "The next recording answers for itself")
        }
    }

    func testWithoutAutomaticTranscriptionTheStoppedRecordingIsNamedAsSuch() async throws {
        let rig = try CoordinatorRig()
        addTeardownBlock { await rig.cleanup() }
        let session = try await rig.coordinator.startRecording(configuration: rig.configuration)
        rig.loseMicrophone()
        try await self.wait {
            rig.coordinator.state == .interrupted(session.id) && rig.coordinator.activeSession?.endedAt != nil
        }
        let stopped = try XCTUnwrap(rig.coordinator.activeSession)
        XCTAssertTrue(stopped.stoppedRecordingByItself)
        XCTAssertTrue(stopped.hasRetryableAudio)
        XCTAssertEqual(rig.processing.runs, 0)
    }

    /// Recognition after Stop can take minutes. The window's other actions work meanwhile.
    func testOtherRecordingsStayUsableWhileAStoppedRecordingIsTranscribed() async throws {
        let rig = try CoordinatorRig()
        addTeardownBlock { await rig.cleanup() }
        let coordinator = rig.coordinator
        _ = try await coordinator.startRecording(configuration: rig.configuration)
        rig.input.deliver(at: 1_000)
        let first = try await coordinator.stopAndTranscribe()
        let second = try await coordinator.startRecording(configuration: rig.configuration)
        rig.input.deliver(at: 1_100)
        rig.processing.isHeld = true
        let operations = MobileMeetingOperations()
        let stop = try XCTUnwrap(operations.start(.recognition) { _ = try? await coordinator.stopAndTranscribe() })
        try await self.wait { rig.processing.runs == 2 }
        XCTAssertFalse(operations.isBusy)

        var renamed: MeetingSession?
        let rename = operations.start { renamed = try? await coordinator.renameSession(sessionID: first.id, to: "Synthetic new name") }
        XCTAssertTrue(operations.isBusy)
        XCTAssertNil(operations.start {}, "Short actions still run one at a time")
        await rename?.value
        XCTAssertEqual(renamed?.displayTitle, "Synthetic new name")
        XCTAssertFalse(operations.isBusy)
        XCTAssertTrue(coordinator.isProcessing)

        rig.processing.isHeld = false
        await stop.value
        XCTAssertEqual(coordinator.state, .completed(second.id))
    }

    /// No files: the production recognizer's intake is the only owner of the audio.
    func testPauseWithoutFilesContinuesInTheStreamingRecognizer() async throws {
        let timeline = try MeetingPCMSourceTimeline()
        let recognized = RecognizedPCM()
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            sourceTimeline: timeline,
            recognize: { window, _ in
                while let update = try await window.next() { recognized.add(update.samples.count) }
                return MeetingPCMTranscriptBatch(segments: [], speakers: [])
            }, checkpoint: { _ in }, failure: { _ in recognized.fail() })
        let rig = try RuntimeRig(consumer: consumer, keepsFiles: false)
        defer { rig.remove() }
        try await rig.runtime.start()
        rig.input.deliver(at: 1_000)
        await rig.interrupt()
        await rig.endInterruption(shouldResume: true)
        rig.input.deliver(at: 1_010)
        try await rig.runtime.stop()
        try await consumer.finish()

        XCTAssertEqual(rig.events.interruptions, [.sourceLost, .sourceRecovered])
        XCTAssertNil(consumer.rejectionReason)
        XCTAssertEqual(recognized.failures, 0)
        XCTAssertEqual(recognized.samples, 32_000)
        // The second second of audio keeps its own place, ten seconds after the first began.
        XCTAssertEqual(try XCTUnwrap(timeline.mapTime(1.5)), 10.5, accuracy: 0.001)
    }

    func testWithoutFilesOrStreamingRecognitionAnInterruptionEndsTheRecording() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = FakeAudioInput(), center = NotificationCenter(), events = EventLog()
        let consumer = try TimelineConsumer()
        let capture = IOSMeetingCaptureEngine(audioInput: input, notifications: center,
                                              memoryConsumerFactory: { _, _, _, _ in consumer })
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic memory meeting",
            microphone: .init(captureDeviceID: "synthetic-input", displayName: "Synthetic input"),
            audioStorageMode: .memoryOnly, speakerLabelsEnabled: false)
        let session = MeetingSession(configuration: configuration, timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        _ = try await capture.start(session: session, configuration: configuration,
            sessionDirectory: directory, eventHandler: { events.record($0) })
        input.deliver(at: 1_000)
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
        ])
        try await self.wait { events.interruptions.contains(.captureStoppedUnexpectedly) }
        _ = try? await capture.stop(sessionID: session.id)

        XCTAssertEqual(events.interruptions, [.sourceLost, .captureStoppedUnexpectedly])
        XCTAssertEqual(input.starts, 1, "Nothing may claim to resume a recording that cannot take the gap")
        XCTAssertEqual(consumer.rejected, 0)
    }

    /// An app that asked for the stop gets the person back once the sound is on disk, not once
    /// the rest of the text is recognized. Without a file there is no sound to announce.
    func testTheSavedSoundIsAnnouncedWhileTheTextIsStillFinished() async throws {
        for storage in [MeetingAudioStorageMode.retainedFiles, .memoryOnly] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let input = FakeAudioInput(), consumer = HeldConsumer(), announced = AnnouncedRecordings()
            let observer = NotificationCenter.default.addObserver(forName: .pichiMeetingAudioSaved, object: nil,
                queue: nil) { announced.add($0.object as? UUID) }
            defer { NotificationCenter.default.removeObserver(observer) }
            let capture = IOSMeetingCaptureEngine(audioInput: input, notifications: NotificationCenter(),
                                                  memoryConsumerFactory: { _, _, _, _ in consumer })
            let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic visit",
                microphone: .init(captureDeviceID: "synthetic-input", displayName: "Synthetic input"),
                audioStorageMode: storage, speakerLabelsEnabled: true, speakerProcessingMode: .streaming)
            let session = MeetingSession(configuration: configuration, timebase: .init(startedHostTime: 0,
                machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
            _ = try await capture.start(session: session, configuration: configuration,
                sessionDirectory: directory, eventHandler: { _ in })
            input.deliver(at: 1_000)
            let stop = Task { try await capture.stop(sessionID: session.id) }
            try await self.wait { consumer.isFinishing }
            XCTAssertEqual(announced.ids, storage == .retainedFiles ? [session.id] : [])
            consumer.release()
            let result = try await stop.value
            XCTAssertEqual(result.tracks.first?.chunks.count, storage == .retainedFiles ? 1 : 0)
        }
    }

    func testAMicrophonePreparedAheadIsTheOneThatRecords() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = FakeAudioInput()
        let capture = IOSMeetingCaptureEngine(audioInput: input, notifications: NotificationCenter())
        let (session, configuration) = Self.visit()

        await capture.prepareInput(sessionID: session.id, configuration: configuration)
        _ = try await capture.start(session: session, configuration: configuration,
            sessionDirectory: directory, eventHandler: { _ in })
        input.deliver(at: 1_000)

        XCTAssertEqual(input.calls, ["prepare", "start"])
        // Nothing to give back once the recording owns it.
        await capture.discardPreparedInput(sessionID: session.id)
        XCTAssertEqual(input.shutdowns, 0)
        let result = try await capture.stop(sessionID: session.id)
        XCTAssertEqual(result.tracks.first?.chunks.count, 1)
        XCTAssertEqual(input.calls, ["prepare", "start", "suspend", "shutdown"])
    }

    /// A phone with 21 GB free once refused a recording, because the system's answer about the space it
    /// could make free was too low at that moment.
    func testARecordingStartsWhenEitherAnswerAboutFreeSpaceIsEnough() async throws {
        let required = MeetingPCMStoragePolicy.requiredFreeBytesForMobileCapture()
        let cases: [(MeetingPCMStoragePolicy.FreeSpace, Bool)] = [
            (.init(reclaimable: required, unused: 0), true), (.init(reclaimable: 0, unused: required), true),
            (.init(reclaimable: nil, unused: required), true), (.init(reclaimable: required - 1, unused: required - 1), false),
            (.init(reclaimable: nil, unused: nil), false),
        ]
        for (answer, starts) in cases {
            for isPrepared in [false, true] {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                let input = FakeAudioInput()
                let capture = IOSMeetingCaptureEngine(audioInput: input, notifications: NotificationCenter(), freeSpace: { _ in answer })
                let (session, configuration) = Self.visit()
                if isPrepared { await capture.prepareInput(sessionID: session.id, configuration: configuration) }
                do {
                    _ = try await capture.start(session: session, configuration: configuration,
                        sessionDirectory: directory, eventHandler: { _ in })
                    XCTAssertTrue(starts, "\(answer)")
                    input.deliver(at: 1_000)
                    let result = try await capture.stop(sessionID: session.id)
                    XCTAssertEqual(result.tracks.first?.chunks.count, 1, "\(answer)")
                } catch MeetingCaptureError.insufficientDiskSpace {
                    XCTAssertFalse(starts, "\(answer)")
                    await capture.discardPreparedInput(sessionID: session.id)
                }
            }
        }
        let real = try MeetingPCMStoragePolicy.FreeSpace(at: FileManager.default.temporaryDirectory)
        XCTAssertGreaterThan(try XCTUnwrap(real.unused), 0)
    }

    func testOnlyAPreparedYesAboutFreeSpaceIsNotAskedAgain() async throws {
        let required = MeetingPCMStoragePolicy.requiredFreeBytesForMobileCapture()
        for (first, questions) in [(Int64(0), 2), (required, 1)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let asked = OSAllocatedUnfairLock(initialState: 0)
            let capture = IOSMeetingCaptureEngine(audioInput: FakeAudioInput(), notifications: NotificationCenter(), freeSpace: { _ in
                let count = asked.withLock { $0 += 1; return $0 }
                return .init(reclaimable: count == 1 ? first : required, unused: 0)
            })
            let (session, configuration) = Self.visit()
            await capture.prepareInput(sessionID: session.id, configuration: configuration)
            _ = try await capture.start(session: session, configuration: configuration,
                sessionDirectory: directory, eventHandler: { _ in })
            XCTAssertEqual(asked.withLock { $0 }, questions)
            _ = try await capture.stop(sessionID: session.id)
        }
    }

    func testAPreparedMicrophoneThatIsNotUsedIsGivenBack() async throws {
        let (session, configuration) = Self.visit()
        for ending in ["discard", "quit", "failed start"] {
            let input = FakeAudioInput()
            let capture = IOSMeetingCaptureEngine(audioInput: input, notifications: NotificationCenter())
            await capture.prepareInput(sessionID: session.id, configuration: configuration)
            // Another meeting's start giving up leaves this one's microphone alone.
            await capture.discardPreparedInput(sessionID: UUID())
            switch ending {
            case "discard": await capture.discardPreparedInput(sessionID: session.id)
            case "quit": await capture.shutdownForTermination()
            default:
                // Its folder is gone, so the start fails before it reaches the microphone.
                do {
                    _ = try await capture.start(session: session, configuration: configuration,
                        sessionDirectory: URL(fileURLWithPath: "/nonexistent-\(UUID())"), eventHandler: { _ in })
                    XCTFail("A recording without a folder started")
                } catch {}
            }
            XCTAssertEqual(input.calls, ["prepare", "shutdown"], ending)
        }
    }

    func testTheCoordinatorPreparesTheMicrophoneAndGivesItBackWhenTheStartFails() async throws {
        let rig = try CoordinatorRig()
        try await rig.coordinator.startRecording(configuration: rig.configuration)
        XCTAssertEqual(rig.input.calls, ["prepare", "start"])
        await rig.cleanup()

        let broken = try CoordinatorRig()
        // The meetings folder is a file, so the meeting cannot be written.
        try FileManager.default.createDirectory(at: broken.root, withIntermediateDirectories: true)
        try Data().write(to: broken.root.appendingPathComponent("meetings"))
        do {
            try await broken.coordinator.startRecording(configuration: broken.configuration)
            XCTFail("A meeting that cannot be written started")
        } catch {}
        XCTAssertEqual(broken.input.calls, ["prepare", "shutdown"])
        await broken.cleanup()
    }

    /// Nothing listens to a prepared input, and a restart of the media services keeps its route.
    func testAMediaServicesRestartBeforeTheStartGivesThePreparedMicrophoneANewEngine() async throws {
        for name in [AVAudioSession.mediaServicesWereResetNotification,
                     AVAudioSession.mediaServicesWereLostNotification, nil] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let (session, configuration) = Self.visit()
            let input = FakeAudioInput()
            let notifications = NotificationCenter()
            let capture = IOSMeetingCaptureEngine(audioInput: input, notifications: notifications)

            await capture.prepareInput(sessionID: session.id, configuration: configuration)
            if let name { notifications.post(name: name, object: nil) }
            _ = try await capture.start(session: session, configuration: configuration,
                sessionDirectory: directory, eventHandler: { _ in })

            XCTAssertEqual(input.calls, name == nil ? ["prepare", "start"] : ["prepare", "rebuild", "start"],
                           name?.rawValue ?? "no restart")
            _ = try await capture.stop(sessionID: session.id)
        }
    }

    func testAStartThatFailsOrIsCancelledAfterTakingThePreparedMicrophoneGivesItBack() async throws {
        for cancelled in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let (session, configuration) = Self.visit()
            let input = FakeAudioInput()
            let capture = IOSMeetingCaptureEngine(audioInput: input, notifications: NotificationCenter())
            let starting = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
            if cancelled {
                input.whileStarting { starting.signal(); proceed.wait() }
            } else {
                input.failStarts(1)
            }
            await capture.prepareInput(sessionID: session.id, configuration: configuration)

            let start = Task {
                try await capture.start(session: session, configuration: configuration,
                    sessionDirectory: directory, eventHandler: { _ in })
            }
            if cancelled {
                while starting.wait(timeout: .now()) != .success { try await Task.sleep(for: .milliseconds(10)) }
                start.cancel()
                proceed.signal()
            }
            do { _ = try await start.value; XCTFail("A recording started") } catch {}

            XCTAssertEqual(input.calls, ["prepare", "start", "suspend", "shutdown"], cancelled ? "cancelled" : "refused")
        }
    }

    private static func visit() -> (MeetingSession, MeetingCaptureConfiguration) {
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic visit",
            microphone: .init(captureDeviceID: "synthetic-input", displayName: "Synthetic input"),
            audioStorageMode: .retainedFiles, speakerLabelsEnabled: false)
        return (MeetingSession(configuration: configuration, timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)), configuration)
    }

    /// The coordinator shuts capture down after a failed Stop too, and the app keeps running.
    func testTheNextRecordingStartsAfterCaptureWasShutDown() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = FakeAudioInput()
        let capture = IOSMeetingCaptureEngine(audioInput: input, notifications: NotificationCenter())
        await capture.shutdownForTermination()

        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic next meeting",
            microphone: .init(captureDeviceID: "synthetic-input", displayName: "Synthetic input"),
            audioStorageMode: .retainedFiles, speakerLabelsEnabled: false)
        let session = MeetingSession(configuration: configuration, timebase: .init(startedHostTime: 0,
            machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        _ = try await capture.start(session: session, configuration: configuration,
            sessionDirectory: directory, eventHandler: { _ in })
        input.deliver(at: 1_000)
        let result = try await capture.stop(sessionID: session.id)

        XCTAssertEqual(input.starts, 1)
        XCTAssertEqual(result.tracks.first?.chunks.count, 1)
    }

    /// The limit only ends a hang: the loop returns as soon as the condition holds, and the shared CI runner
    /// can stand still for a minute.
    private func wait(seconds: Double = 90, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition was not reached in time") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private final class RuntimeRig {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CaptureInterruption-\(UUID())")
        let input = FakeAudioInput()
        let center = NotificationCenter()
        let events = EventLog()
        let writer: MeetingAudioChunkWriter
        let runtime: IOSMeetingMicrophoneRuntime

        init(resumes: Bool = true, consumer: (any MeetingMemoryAudioConsuming)? = nil,
             keepsFiles: Bool = true) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "synthetic-input",
                sourceDisplayName: "Synthetic input", format: nil,
                timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                firstPresentationTime: nil),
                health: .waiting, chunks: [], captureMethod: .audioEngine)
            let events = self.events
            writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: directory, chunkDuration: 60,
                eventHandler: { _ in })
            runtime = try IOSMeetingMicrophoneRuntime(trackID: track.id,
                microphone: .init(captureDeviceID: "synthetic-input", displayName: "Synthetic input"),
                writer: keepsFiles ? writer : nil, memoryConsumer: consumer,
                eventHandler: { events.record($0) }, liveAudioHandler: nil,
                resumesAfterInterruption: resumes, input: input, notifications: center,
                sleep: { _ in })
        }

        func post(_ name: Notification.Name, object: AnyObject? = nil, info: [AnyHashable: Any] = [:]) async {
            center.post(name: name, object: object, userInfo: info)
            await runtime.settleRecoveryForTesting()
        }

        /// Waits for the conversion: the bounded queue holds two seconds of not yet converted audio.
        func deliver(at seconds: Double, corrupt: Bool = false) async {
            input.deliver(at: seconds, corrupt: corrupt)
            await runtime.settlePCMForTesting()
        }

        func interrupt() async {
            await post(AVAudioSession.interruptionNotification,
                info: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        }

        func endInterruption(shouldResume: Bool) async {
            await post(AVAudioSession.interruptionNotification, info: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: shouldResume
                    ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0,
            ])
        }

        func recordedFrames(_ track: MeetingAudioTrack) throws -> AVAudioFramePosition {
            try track.chunks.reduce(0) {
                $0 + (try $1.storedSound.open(at: $1.fileURL(relativeTo: directory)).length)
            }
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private final class CoordinatorRig {
        private enum FixtureError: Error { case unexpectedCaptionEngine }
        let suite = "MobileCaptureInterruptionTests.\(UUID().uuidString)"
        let root: URL
        let input = FakeAudioInput()
        let center = NotificationCenter()
        let processing = Processing()
        let coordinator: MeetingSessionCoordinator
        // The compatibility backend starts a separate English recognizer. The processing
        // fixture already supplies all the words, so keep the recording tests offline.
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic interrupted meeting",
            languageCode: "ru", microphone: .init(captureDeviceID: "synthetic-input", displayName: "Synthetic input"),
            audioStorageMode: .retainedFiles, speakerLabelsEnabled: false,
            transcriptionBackendID: MeetingBackendID.legacyCompatibility.rawValue)

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let settings = SettingsStore(defaults: defaults)
            settings.fluidMeetEnabled = true
            settings.selectedSpeechModel = .whisperSmall
            guard case .unavailable = MeetingLiveTranscriptionCoordinator.captionRoute(
                languageCode: configuration.languageCode, modelID: settings.selectedSpeechModel.rawValue
            ) else { throw FixtureError.unexpectedCaptionEngine }
            settings.meetingSaveAudio = true
            settings.meetingAudioRetentionPolicy = .never
            settings.meetingSpeakerLabelsEnabled = false
            settings.meetingPIIRedactionRequested = false
            settings.meetingPIIRedactionEnabled = false
            coordinator = MeetingSessionCoordinator(
                store: MeetingSessionStore(rootDirectory: root.appendingPathComponent("meetings")),
                capture: IOSMeetingCaptureEngine(audioInput: input, notifications: center),
                processing: processing, audioArbiter: Arbiter(), settings: settings, processingLogger: { _ in })
        }

        func postInterruption(_ type: AVAudioSession.InterruptionType, shouldResume: Bool = false) {
            center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                AVAudioSessionInterruptionTypeKey: type.rawValue,
                AVAudioSessionInterruptionOptionKey: shouldResume
                    ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0,
            ])
        }

        /// The engine stops and no later start succeeds.
        func loseMicrophone(afterSpeaking: Bool = true) {
            if afterSpeaking { input.deliver(at: 1_000) }
            input.failStarts(100)
            input.stopEngine()
            center.post(name: .AVAudioEngineConfigurationChange, object: input.configurationSource)
        }

        func cleanup() async {
            await coordinator.shutdownForTermination()
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private final class Processing: MeetingProcessingControlling {
        private(set) var runs = 0
        var isHeld = false
        var findsSpeech = true
        var failing: Set<MeetingSessionID> = []

        func process(session: MeetingSession, sessionDirectory: URL,
                     progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
            runs += 1
            progress(.transcribing)
            while isHeld { try await Task.sleep(for: .milliseconds(10)) }
            if failing.contains(session.id) { throw CocoaError(.fileReadCorruptFile) }
            let track = try XCTUnwrap(session.audioTracks.first)
            let speech = MeetingTranscriptSegment(id: UUID(), start: .init(value: 16_000_000, timescale: 16_000),
                end: .init(value: 16_016_000, timescale: 16_000), sourceTrackID: track.id, speakerID: nil,
                text: "Invented words.", revision: 0, status: .final, overlap: .none, completeness: .complete)
            return .init(speakers: [], segments: findsSpeech ? [speech] : [],
                attempt: .init(id: UUID(), startedAt: Date(), completedAt: Date(), stage: .completed,
                    pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: "synthetic",
                    asrModel: "synthetic", diarizationModel: nil, lastCompletedTrackID: track.id, errorCode: nil))
        }
    }

    private final class Arbiter: MeetingAudioActivityArbitrating {
        func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { .init(id: UUID()) }
        func release(_ lease: MeetingAudioActivityLease) async {}
    }
#endif
}

#if DEBUG
private nonisolated final class FakeAudioInput: IOSMeetingAudioInput, @unchecked Sendable {
    private struct State {
        var onBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?
        var running = false
        var starts = 0, suspends = 0, rebuilds = 0, shutdowns = 0
        var calls: [String] = []
        var failingStarts = 0
        var failingStartDelivery: Double?
        var failsShutdown = false
        var whileStarting: (@Sendable () -> Void)?
    }
    private struct Failure: Error {}

    let configurationSource: AnyObject = NSObject()
    private let lock = NSLock()
    private var state = State()

    var calls: [String] { lock.withLock { state.calls } }
    var starts: Int { lock.withLock { state.starts } }
    var suspends: Int { lock.withLock { state.suspends } }
    var rebuilds: Int { lock.withLock { state.rebuilds } }
    var shutdowns: Int { lock.withLock { state.shutdowns } }
    var isMicrophoneRouted: Bool { true }
    var isMicrophoneAvailable: Bool { true }
    var isHealthy: Bool { lock.withLock { state.running } }

    /// `delivering` imitates an engine that runs, and hands over audio, before the start is refused.
    func failStarts(_ count: Int, delivering seconds: Double? = nil) {
        lock.withLock { state.failingStarts = count; state.failingStartDelivery = seconds }
    }
    func failShutdown() { lock.withLock { state.failsShutdown = true } }
    func whileStarting(_ body: @escaping @Sendable () -> Void) { lock.withLock { state.whileStarting = body } }
    func stopEngine() { lock.withLock { state.running = false } }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        let (fails, delivery): (Bool, Double?) = lock.withLock {
            state.starts += 1
            state.calls.append("start")
            state.onBuffer = onBuffer
            guard state.failingStarts > 0 else { state.running = true; return (false, nil) }
            state.failingStarts -= 1
            return (true, state.failingStartDelivery)
        }
        lock.withLock { state.whileStarting }?()
        guard fails else { return }
        if let delivery { deliver(at: delivery) }
        throw Failure()
    }

    func prepare() throws { lock.withLock { state.calls.append("prepare") } }
    func suspend() { lock.withLock { state.running = false; state.suspends += 1; state.calls.append("suspend") } }
    func rebuild() { lock.withLock { state.rebuilds += 1; state.calls.append("rebuild") } }

    func shutdown() throws {
        try lock.withLock {
            state.running = false
            state.shutdowns += 1
            state.calls.append("shutdown")
            if state.failsShutdown { throw Failure() }
        }
    }

    /// One second of invented speech-band tone stamped with the given host time.
    func deliver(at seconds: Double, corrupt: Bool = false) {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                                         interleaved: false),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000),
              let samples = pcm.floatChannelData?[0] else { return XCTFail("No synthetic PCM") }
        pcm.frameLength = 16_000
        for index in 0..<16_000 { samples[index] = 0.05 * sin(Float(index) * 2 * .pi * 180 / 16_000) }
        if corrupt { samples[100] = .nan }
        let onBuffer = lock.withLock { state.onBuffer }
        onBuffer?(pcm, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: seconds)))
    }
}

private nonisolated final class RecognizedPCM: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (samples: 0, failures: 0)
    var samples: Int { lock.withLock { counts.samples } }
    var failures: Int { lock.withLock { counts.failures } }
    func add(_ samples: Int) { lock.withLock { counts.samples += samples } }
    func fail() { lock.withLock { counts.failures += 1 } }
}

/// Live recognition's source clock: the same timeline the shipping consumer admits packets into.
private nonisolated final class TimelineConsumer: MeetingMemoryAudioConsuming, @unchecked Sendable {
    private let lock = NSLock()
    private let timeline: MeetingPCMSourceTimeline
    private var samples = 0
    private var refusals = 0

    init() throws { timeline = try MeetingPCMSourceTimeline() }

    var rejected: Int { lock.withLock { refusals } }

    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool {
        lock.withLock {
            let frames = CMSampleBufferGetNumSamples(sampleBuffer)
            do {
                try timeline.record(sourceStartSample: samples, frameCount: frames,
                    presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds)
                samples += frames
                return true
            } catch { refusals += 1; return false }
        }
    }

    func finish() async throws {}
}

private nonisolated final class HeldConsumer: MeetingMemoryAudioConsuming, @unchecked Sendable {
    private let lock = NSLock()
    private var finishing = false
    private var released = false

    var isFinishing: Bool { lock.withLock { finishing } }
    func release() { lock.withLock { released = true } }
    func enqueue(_ sampleBuffer: CMSampleBuffer) -> Bool { true }

    func finish() async throws {
        lock.withLock { finishing = true }
        while !lock.withLock({ released }) { try await Task.sleep(for: .milliseconds(10)) }
    }
}

private nonisolated final class AnnouncedRecordings: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID] = []

    var ids: [UUID] { lock.withLock { values } }
    func add(_ id: UUID?) { lock.withLock { if let id { values.append(id) } } }
}

private nonisolated final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [MeetingInterruptionKind] = []

    var interruptions: [MeetingInterruptionKind] { lock.withLock { kinds } }

    func record(_ event: MeetingCaptureEvent) {
        if case let .interrupted(kind, _, _) = event { lock.withLock { kinds.append(kind) } }
    }
}
#endif
