import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The recognizer must not wait for a slow speaker model, and the model must still get every
/// sample once, in order, and learn about released activity only between its steps.
@MainActor
final class MeetingDiarizerBesideRecognitionTests: XCTestCase {
    func testAudioIsAcceptedWhileTheModelIsStillBusy() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        let first = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        XCTAssertEqual(first.acceptedThroughSample, 16_000)
        XCTAssertEqual(first.processedThroughSample, 0, "nothing is claimed before the model has heard it")
        XCTAssertTrue(first.activity.isEmpty)
        await model.waitForSteps(1)
        let second = try await beside.appendStreaming(self.audio(8_000), sourceStartSample: 16_000)
        let third = try await beside.appendStreaming(self.audio(8_000), sourceStartSample: 24_000)
        XCTAssertEqual([second, third].map(\.acceptedThroughSample), [24_000, 32_000])

        await model.finishStep()
        await model.waitForSteps(2)
        let fourth = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 32_000)
        XCTAssertEqual(fourth.processedThroughSample, 16_000)
        XCTAssertEqual(fourth.activity, [.init(slotIndex: 0, start: 0, end: 1)])
        await model.finishStep()
        await model.waitForSteps(3)
        await model.finishStep()
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "16000+16000", "32000+16000", "cleanup"], "waiting audio goes to the model in one step")
    }

    func testReleasedActivityReachesTheModelAfterItsStep() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        _ = try await beside.appendStreaming(self.audio(32_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        await model.finishStep()
        try await self.waitUntilProcessed(32_000, beside: beside, model: model)
        // The next step is running now.
        try await beside.discardActivity(beforeSample: 24_000)
        let during = await model.events
        XCTAssertFalse(during.contains("discard 24000"), "the model cannot be told while it works")
        let clipped = try await beside.appendStreaming(self.audio(160), sourceStartSample: 32_160)
        XCTAssertEqual(clipped.retainedFromSample, 24_000)
        XCTAssertEqual(clipped.activity, [.init(slotIndex: 0, start: 1.5, end: 2)], "released activity is not reported again")
        await model.finishStep()
        await model.waitForSteps(3)
        let after = await model.events
        XCTAssertEqual(after, ["0+32000", "32000+160", "discard 24000", "32160+160"])
        await model.finishStep()
        await beside.cleanupStreaming()
    }

    func testActivityThatWasNotScoredYetCannotBeReleased() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await self.expect(MeetingIncrementalDiarizationError.invalidWatermark) { try await beside.discardActivity(beforeSample: 1) }
        await model.finishStep()
        await beside.cleanupStreaming()
    }

    func testAModelThatFallsFarBehindHoldsTheWorker() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model, maximumLag: 16_000)
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        let samples = self.audio(8_000)
        let returned = Flag()
        let waiting = Task {
            let update = try await beside.appendStreaming(samples, sourceStartSample: 16_000)
            await returned.set()
            return update
        }
        try await Task.sleep(for: .milliseconds(100))
        let early = await returned.isSet
        XCTAssertFalse(early, "more than a second of audio may not wait for its speakers here")
        await model.finishStep()
        await model.waitForSteps(2)
        await model.finishStep()
        let update = try await waiting.value
        XCTAssertEqual(update.processedThroughSample, 24_000)
        await beside.cleanupStreaming()
    }

    func testAFailedStepIsReportedByTheNextCallAndEndsTheWork() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 16_000)
        await model.finishStep(failing: true)
        await self.expect(SlowSpeakerModel.Failure.step) { _ = try await beside.finishStreaming(totalSamples: 32_000) }
        await self.expect(SlowSpeakerModel.Failure.step) { _ = try await beside.appendStreaming(self.audio(160), sourceStartSample: 32_000) }
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "cleanup"], "a failed model gets no more audio")
    }

    func testTheEndWaitsForAllSpeakers() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        _ = try await beside.appendStreaming(self.audio(4_000), sourceStartSample: 16_000)
        let end = Task { try await beside.finishStreaming(totalSamples: 20_000) }
        await model.finishStep()
        await model.waitForSteps(2)
        await model.finishStep()
        let final = try await end.value
        XCTAssertTrue(final.isFinal)
        XCTAssertEqual(final.processedThroughSample, 20_000)
        XCTAssertEqual(final.activity, [.init(slotIndex: 0, start: 0, end: 1.25)])
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "16000+4000", "finish 20000"])
        await beside.cleanupStreaming()
    }

    func testTheLastWordsComeBeforeTheLastSpeakersAfterStop() async throws {
        for offersTail in [true, false] {
            let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
            _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
            await model.waitForSteps(1)
            if offersTail {
                let taken = await beside.offerFinalTail(self.audio(4_000), sourceStartSample: 16_000)
                XCTAssertTrue(taken)
                await model.finishStep()
            } else {
                try await beside.startFinishing(totalSamples: 16_000)
            }
            await model.finishStep()
            var during: TaskPriority?
            for _ in 0..<1_000 where during == nil {
                during = await model.finishPriority
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(during, .utility, "The last words are still being recognized, offers tail: \(offersTail)")
            await beside.cleanupStreaming()
        }
    }

    func testTheLastSpeakersHurryOnceTheWordsAreThere() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        let before = await model.stepPriority
        XCTAssertEqual(before, .utility)
        try await beside.startFinishing(totalSamples: 16_000)
        await model.expectHurry()
        let end = Task(priority: .userInitiated) { try await beside.finishStreaming(totalSamples: 16_000) }
        await model.finishStep()
        let final = try await end.value
        XCTAssertTrue(final.isFinal)
        let after = await model.finishPriority
        XCTAssertEqual(after, .userInitiated)
        await beside.cleanupStreaming()
    }

    func testWorkerCarriesTheRecordingContextThroughTheTerminalPass() async throws {
        let pipelineID = UUID().uuidString
        for alreadyRunning in [true, false] {
            let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
            try await DebugLogger.$pipelineID.withValue(pipelineID) {
                if alreadyRunning {
                    _ = try await beside.appendStreaming(self.audio(160), sourceStartSample: 0)
                    await model.waitForSteps(1)
                }
                let count = alreadyRunning ? 160 : 0
                try await beside.startFinishing(totalSamples: count)
                if alreadyRunning { await model.finishStep() }
                _ = try await beside.finishStreaming(totalSamples: count)
            }
            let observed = await model.finishPipelineID
            XCTAssertEqual(observed, pipelineID)
            await beside.cleanupStreaming()
        }
    }

    func testEarlyEndFlushesQueuedAudioAndClipsNewlyMatureVoicesAtTheLateAcknowledgement() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        await model.holdFinish(activity: [
            .init(slotIndex: 1, start: 0, end: 1),
            .init(slotIndex: 2, start: 0, end: 0.25),
            .init(slotIndex: 0, start: 0.4, end: 1.25)
        ])
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        _ = try await beside.appendStreaming(self.audio(4_000), sourceStartSample: 16_000)
        await self.expect(MeetingIncrementalDiarizationError.nonContiguousInput) {
            try await beside.startFinishing(totalSamples: 19_999)
        }
        try await beside.startFinishing(totalSamples: 20_000)
        await model.finishStep()
        await model.finishStep()
        await model.waitForSteps(3)
        let during = await model.events
        XCTAssertEqual(during, ["0+16000", "16000+4000", "finish 20000"])
        await self.expect(MeetingIncrementalDiarizationError.alreadyFinished) {
            _ = try await beside.appendStreaming(self.audio(160), sourceStartSample: 20_000)
        }
        await self.expect(MeetingIncrementalDiarizationError.nonContiguousInput) {
            _ = try await beside.finishStreaming(totalSamples: 20_001)
        }
        try await beside.discardActivity(beforeSample: 8_001)
        let held = await model.events
        XCTAssertEqual(held, during, "never send an acknowledgement while the native finish is busy")
        await model.finishStep()
        let result = try await beside.finishStreaming(totalSamples: 20_000)
        XCTAssertEqual(result.retainedFromSample, 8_001)
        XCTAssertEqual(result.activity, [
            .init(slotIndex: 0, start: 8_001.0 / 16_000, end: 1.25),
            .init(slotIndex: 1, start: 8_001.0 / 16_000, end: 1)
        ])
        await self.expect(MeetingIncrementalDiarizationError.alreadyFinished) {
            _ = try await beside.finishStreaming(totalSamples: 20_000)
        }
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, during + ["discard 8001", "cleanup"])
    }

    func testOfferedTailKeepsThePreviousActivityUntilExactReplayAndClipsLateDiscard() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        await model.holdFinish()
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        _ = try await beside.appendStreaming(self.audio(4_000), sourceStartSample: 16_000)
        let tail = [Float](repeating: -0.0, count: 16_000) + self.audio(1_600)
        let reserved = await beside.offerFinalTail(tail, sourceStartSample: 20_000)
        XCTAssertTrue(reserved)
        let duplicate = await beside.offerFinalTail(tail, sourceStartSample: 20_000)
        XCTAssertFalse(duplicate)
        for _ in 0..<3 { await model.finishStep() }
        await model.waitForSteps(4)
        let during = await model.events
        XCTAssertEqual(during, ["0+16000", "16000+4000", "20000+17600", "finish 37600"])
        await self.expect(MeetingIncrementalDiarizationError.invalidInput) {
            _ = try await beside.appendStreaming([0.0], sourceStartSample: 20_000)
        }
        let partial = try await beside.appendStreaming(Array(tail.prefix(16_000)), sourceStartSample: 20_000)
        XCTAssertEqual(partial.acceptedThroughSample, 36_000)
        XCTAssertEqual(partial.processedThroughSample, 20_000)
        XCTAssertEqual(partial.activity, [.init(slotIndex: 0, start: 0, end: 1.25)])
        XCTAssertFalse(partial.isFinal)
        await self.expect(MeetingIncrementalDiarizationError.nonContiguousInput) {
            _ = try await beside.finishStreaming(totalSamples: 36_000)
        }
        await self.expect(MeetingIncrementalDiarizationError.invalidWatermark) {
            try await beside.discardActivity(beforeSample: 20_001)
        }
        try await beside.discardActivity(beforeSample: 8_001)
        let replayed = try await beside.appendStreaming(Array(tail.suffix(1_600)), sourceStartSample: 36_000)
        XCTAssertEqual(replayed.acceptedThroughSample, 37_600)
        XCTAssertEqual(replayed.processedThroughSample, 20_000, "An ordinary nonblocking append cannot publish its own score")
        XCTAssertEqual(replayed.activity, [.init(slotIndex: 0, start: 8_001.0 / 16_000, end: 1.25)])
        XCTAssertFalse(replayed.isFinal)
        try await beside.startFinishing(totalSamples: 37_600)
        await model.finishStep()
        let final = try await beside.finishStreaming(totalSamples: 37_600)
        XCTAssertTrue(final.isFinal)
        XCTAssertEqual(final.activity, [.init(slotIndex: 0, start: 8_001.0 / 16_000, end: 2.35)])
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, during + ["discard 8001", "cleanup"])
    }

    func testOrdinaryReplayCanOvertakeScoringWithoutShiftingQueuedPCM() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model, maximumLag: 32_200)
        _ = try await beside.appendStreaming(self.audio(100), sourceStartSample: 0)
        await model.waitForSteps(1)
        _ = try await beside.appendStreaming(self.audio(100), sourceStartSample: 100)
        let tail = self.audio(32_000)
        let reserved = await beside.offerFinalTail(tail, sourceStartSample: 200)
        XCTAssertTrue(reserved)
        let replayed = try await beside.appendStreaming(tail, sourceStartSample: 200)
        XCTAssertEqual(replayed.processedThroughSample, 0)
        try await beside.startFinishing(totalSamples: 32_200)
        for _ in 0..<3 { await model.finishStep() }
        let final = try await beside.finishStreaming(totalSamples: 32_200)
        XCTAssertEqual(final.processedThroughSample, 32_200)
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+100", "100+100", "200+32000", "finish 32200", "cleanup"])
    }

    func testLateOrOverBudgetOfferLeavesNormalAppendAndFinishIntact() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model, maximumLag: 16_000)
        _ = try await beside.appendStreaming(self.audio(8_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        let tooFar = await beside.offerFinalTail(self.audio(8_001), sourceStartSample: 8_000)
        XCTAssertFalse(tooFar)
        _ = try await beside.appendStreaming(self.audio(4_000), sourceStartSample: 8_000)
        let late = await beside.offerFinalTail(self.audio(4_000), sourceStartSample: 8_000)
        XCTAssertFalse(late)
        try await beside.startFinishing(totalSamples: 12_000)
        await model.finishStep()
        await model.finishStep()
        _ = try await beside.finishStreaming(totalSamples: 12_000)
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+8000", "8000+4000", "finish 12000", "cleanup"])
    }

    func testOfferedTailFailureAndCancelledCleanupNeverRetryOrPublish() async throws {
        for cancelled in [false, true] {
            let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
            _ = try await beside.appendStreaming(self.audio(160), sourceStartSample: 0)
            await model.waitForSteps(1)
            if cancelled { await model.obeyCancellation() }
            let reserved = await beside.offerFinalTail(self.audio(160), sourceStartSample: 160)
            XCTAssertTrue(reserved)
            await model.finishStep()
            await model.waitForSteps(2)
            if !cancelled {
                _ = try await beside.appendStreaming(self.audio(160), sourceStartSample: 160)
                await model.finishStep(failing: true)
                await self.expect(SlowSpeakerModel.Failure.step) { _ = try await beside.finishStreaming(totalSamples: 320) }
            }
            await beside.cleanupStreaming()
            let events = await model.events
            XCTAssertEqual(events, ["0+160", "160+160", "cleanup"])
        }
    }

    func testStopAtTwentyOneSecondsKeepsBothWordsAndThePriorSpeakerClock() async throws {
        try await self.stopDuringFirstPass(windows: [320_000, 16_000], chunk: 320_000, expectPrefix: true)
        try await self.stopDuringFirstPass(windows: [320_000, 48_000], chunk: 320_000, expectPrefix: true)
    }

    func testLivePrefixFailureStillProtectsTheLastSecondBeforeAborting() async throws {
        try await self.stopDuringFirstPass(
            windows: [320_000, 16_000], chunk: 320_000, failAppend: true, expectPrefix: true
        )
        try await self.stopDuringFirstPass(
            windows: [320_000, 48_000], chunk: 320_000, failAppend: true, protect: true, expectPrefix: true
        )
    }

    func testSlowLivePrefixKeepsItsClockAndNeverReplaysTheLoan() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        let slice = self.audio(16_000)
        let early = await beside.offerLivePrefix(slice, sourceStartSample: 0)
        XCTAssertTrue(early)
        await model.waitForSteps(1)
        await self.expect(MeetingIncrementalDiarizationError.nonContiguousInput) {
            try await beside.startFinishing(totalSamples: 0)
        }
        await self.expect(MeetingIncrementalDiarizationError.invalidInput) {
            _ = try await beside.appendStreaming(self.audio(15_999), sourceStartSample: 0)
        }
        let acknowledged = try await beside.appendStreaming(slice, sourceStartSample: 0)
        XCTAssertEqual(acknowledged.acceptedThroughSample, 16_000)
        XCTAssertEqual(acknowledged.processedThroughSample, 0)
        _ = try await beside.appendStreaming(self.audio(320), sourceStartSample: 16_000)
        try await beside.startFinishing(totalSamples: 16_320)
        await model.finishStep()
        await model.finishStep()
        let final = try await beside.finishStreaming(totalSamples: 16_320)
        XCTAssertEqual(final.processedThroughSample, 16_320)
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "16000+320", "finish 16320", "cleanup"])
    }

    func testLatePrefixFailureDropsOnlyNativeBacklogUntilTheAffectedCheckpoint() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        let slice = self.audio(16_000)
        _ = try await beside.appendStreaming(slice, sourceStartSample: 0)
        await model.finishStep()
        try await self.waitForIdle(beside)
        let early = await beside.offerLivePrefix(slice, sourceStartSample: 16_000)
        XCTAssertTrue(early)
        await model.waitForSteps(2)
        let accepted = try await beside.appendStreaming(slice, sourceStartSample: 16_000)
        XCTAssertEqual(accepted.acceptedThroughSample, 32_000)
        XCTAssertEqual(accepted.processedThroughSample, 16_000)
        _ = try await beside.appendStreaming(slice, sourceStartSample: 32_000)
        await model.finishStep(failing: true)
        try await self.waitForIdle(beside)
        try await beside.checkPrefixFailure(afterWindowStartingAt: 0)
        let last = try await beside.appendStreaming(slice, sourceStartSample: 48_000)
        XCTAssertEqual(last.acceptedThroughSample, 64_000)
        XCTAssertEqual(last.processedThroughSample, 16_000)
        try await beside.startFinishing(totalSamples: 64_000)
        await self.expect(SlowSpeakerModel.Failure.step) {
            try await beside.checkPrefixFailure(afterWindowStartingAt: 16_000)
        }
        await self.expect(SlowSpeakerModel.Failure.step) {
            _ = try await beside.finishStreaming(totalSamples: 64_000)
        }
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "16000+16000", "cleanup"])
    }

    func testCancelPendingLivePrefixJoinsTheNativeStep() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        await model.obeyCancellation()
        let early = await beside.offerLivePrefix(self.audio(16_000), sourceStartSample: 0)
        XCTAssertTrue(early)
        await model.waitForSteps(1)
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "cleanup"])
    }

    func testStopFlushesOnePauseSuccessorWhileASRIsBlocked() async throws {
        try await self.stopDuringFirstPass(windows: [174_400, 17_600], chunk: 320_000, expectEarly: true)
        // Stop schedules a window still below the mobile delivery threshold itself.
        try await self.stopDuringFirstPass(windows: [174_400, 3_600], chunk: 320_000, expectEarly: true)
    }

    func testStopCanScoreTheActiveWindowBeforeItsFirstPreviewReturns() async throws {
        // One growing window, no pause. The tail is the last 1.1 seconds of this very window.
        try await self.stopDuringFirstPass(windows: [174_400, 17_600], chunk: 320_000, expectEarly: true, active: true)
        try await self.stopDuringFirstPass(windows: [174_400, 32_001], chunk: 320_000, active: true)
    }

    func testAnImmediateClockRejectsTheLongOfferAndStillScoresTheOrdinaryAppend() async throws {
        let beside = MeetingDiarizerBesideRecognition(MeetingSpeakerFreeDiarizerSession())
        let tail = self.audio(32_001)
        let offered = await beside.offerFinalTail(tail, sourceStartSample: 0)
        XCTAssertFalse(offered)
        _ = try await beside.appendStreaming(tail, sourceStartSample: 0)
        let update = try await beside.finishStreaming(totalSamples: tail.count)
        XCTAssertEqual(update.processedThroughSample, tail.count)
        XCTAssertTrue(update.activity.isEmpty)
        await beside.cleanupStreaming()
    }

    func testGuaranteedPrefixPrecedesTheFirstLiveChunk() {
        for config in [Nemotron3Config.fast128, .fast32, .fast24, .fast] {
            let count = Nemotron3StreamingFrontend.initialUnscoredSamples(for: config)
            var frontend = Nemotron3StreamingFrontend(config: config)
            frontend.append([Float](repeating: 0, count: count))
            XCTAssertNil(frontend.nextChunk(final: false))
            frontend.append([Float](repeating: 0, count: config.chunkRightContext * config.subsamplingFactor * 160 + 256))
            XCTAssertNotNil(frontend.nextChunk(final: false))
        }
        XCTAssertGreaterThanOrEqual(Nemotron3StreamingFrontend.initialUnscoredSamples(for: .fast128), 160_000)
        var invalid = Nemotron3Config.fast128
        invalid.chunkLen = .max
        XCTAssertEqual(Nemotron3StreamingFrontend.initialUnscoredSamples(for: invalid), 0)
    }

    func testShortRecordingFinishesItsSpeakersWhileTheFirstPreviewIsStillRunning() async throws {
        // The first preview has 3 s. Stop freezes 6.3 s more while that pass is blocked.
        try await self.stopDuringFirstPass(windows: [48_000, 100_800], chunk: 320_000, expectEarly: true, active: true, unscored: 163_680)
        try await self.stopDuringFirstPass(windows: [48_000, 112_000], chunk: 320_000, expectEarly: true, active: true, unscored: 160_000)
        try await self.stopDuringFirstPass(
            windows: [48_000, 100_800],
            chunk: 320_000,
            expectEarly: true,
            failFlush: true,
            active: true,
            unscored: 163_680
        )
    }

    func testLongPauseSuccessorKeepsTheSecondSpeakerOutOfOwnerClipsAndHoldsBothWords() async throws {
        // A second speaker overlaps the last 1.3 s. Neither word may be published
        // without the final activity, even if the worker has already computed it.
        try await self.stopDuringFirstPass(
            windows: [48_000, 100_800],
            chunk: 320_000,
            expectEarly: true,
            protect: true,
            unscored: 160_000,
            rivalStart: 128_000
        )
    }

    func testLongOfferRespectsTheWholeRecordingClockAndTheSessionGuarantee() async throws {
        for (frames, unscored) in [(160_001, Int.max), (148_800, 148_799), (148_800, 0)] {
            try await self.stopDuringFirstPass(windows: [48_000, frames - 48_000], chunk: 320_000, active: true, unscored: unscored)
        }
        try await self.stopDuringFirstPass(windows: [48_000, 100_800], chunk: 320_000, shared: true, active: true, unscored: 160_000)
    }

    func testFailedOfferedFlushPreservesBothASRCheckpointsAndFailsStop() async throws {
        try await self.stopDuringFirstPass(windows: [174_400, 17_600], chunk: 320_000, expectEarly: true, failFlush: true)
    }

    func testFailedEarlyAppendPreservesCheckpointsAndReportsTheFailureAtJoin() async throws {
        try await self.stopDuringFirstPass(windows: [174_400, 17_600], chunk: 320_000, expectEarly: true, failAppend: true)
    }

    func testEarlyAppendFailureHoldsLastWordsBehindTheProtectedWatermark() async throws {
        try await self.stopDuringFirstPass(
            windows: [160_000, 17_600], chunk: 320_000, expectEarly: true, failAppend: true, protect: true
        )
    }

    func testSharedInferenceMultipleJobsFullWindowAndLongTailKeepNormalOrder() async throws {
        try await self.stopDuringFirstPass(windows: [16_000, 17_600], chunk: 40_000, shared: true)
        try await self.stopDuringFirstPass(windows: [16_000, 20_000, 8_000], chunk: 20_000)
        try await self.stopDuringFirstPass(windows: [16_000, 12_000], chunk: 16_000)
        try await self.stopDuringFirstPass(windows: [16_000, 32_001], chunk: 40_000)
    }

    private func stopDuringFirstPass(
        windows: [Int], chunk: Int, shared: Bool = false, expectEarly: Bool = false, failFlush: Bool = false, failAppend: Bool = false,
        protect: Bool = false, active: Bool = false, expectPrefix: Bool = false, unscored: Int = 0,
        rivalStart: Int? = nil
    ) async throws {
        let expectsFailure = failAppend || failFlush
        let first = windows[0], total = windows.reduce(0, +)
        let speech: [Float] = (0..<total).map { 0.1 * sin(Float($0) * 0.031) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        func packets(_ range: Range<Int>) throws -> [CMSampleBuffer] {
            try stride(from: range.lowerBound, to: range.upperBound, by: 64_000).map { start in
                let count = min(64_000, range.upperBound - start)
                let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
                pcm.frameLength = AVAudioFrameCount(count)
                let data = try XCTUnwrap(pcm.floatChannelData?[0])
                for index in 0..<count { data[index] = speech[start + index] }
                return try MeetingCapturePCMConverter.sampleBuffer(buffer: pcm, presentationTime: CMTime(value: Int64(start), timescale: 16_000))
            }
        }
        let prefix = try packets(0..<first), tail = try packets(first..<total)
        let entered = expectation(description: "First sealed ASR pass")
        let stopped = expectation(description: "Capture closed")
        let flushed = expectation(description: "Native finish or successor prefix during first ASR pass")
        flushed.isInverted = !(expectEarly || expectPrefix)
        let (release, resume) = AsyncStream.makeStream(of: Void.self)
        let probe = PauseStopProbe(
            entered: entered,
            release: release,
            flushed: flushed,
            failFlush: failFlush,
            failAt: failAppend ? first : nil,
            active: active,
            livePrefixAt: expectPrefix ? first : nil,
            unscored: unscored,
            rivalStart: rivalStart
        )
        let profile = MeetingNemotronModelProfile.experimentalFast128FP16CPU
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let runtime = MeetingParakeetNemotronRuntime(
            asrServiceProvider: { fatalError("Synthetic ASR only") },
            modelLocator: MeetingNemotronModelLocator(environment: [:], profile: profile, appFolder: missing),
            voiceModelDirectory: missing,
            ownerVoiceProfileSnapshot: nil
        )
        let attemptID = UUID()
        let track = MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "synthetic",
            sourceDisplayName: "Synthetic",
            format: nil,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil),
            health: .waiting,
            chunks: []
        )
        let configuration = MeetingFinalProcessingConfiguration(
            asrModel: PichiMeetingProviderFactory.gigaamModelID, speakerProcessingMode: .streaming
        )
        let state = protect ? try MeetingStreamingTranscriptState(
            attemptID: attemptID, track: track, configuration: configuration, privacyContext: nil
        ) : nil
        let beside = MeetingDiarizerBesideRecognition(probe)
        let session = MeetingPreparedStreamingRuntime(
            runtime: runtime,
            asr: probe,
            diarizer: beside,
            trackID: track.id,
            attemptID: attemptID,
            configuration: configuration,
            speakerNameFormat: "Speaker %lld",
            collectOwnerEvidence: expectEarly || expectPrefix,
            useAdaptiveOwnerEvidence: true,
            inferenceGate: shared ? MeetingStreamingInferenceGate() : nil,
            onProgress: {
                await probe.progress($0)
                if let state { _ = try await state.observe($0) }
            }
        )
        let controller = MeetingStreamingPCMController.deferred { body in try await body(session) }
        let consumer = try MeetingProcessingPipeline.makeProgressiveMemoryAudioConsumer(
            chunkSeconds: Double(chunk) / 16_000,
            initialPreviewSeconds: active || expectPrefix ? Double(first) / 16_000 : 0.25,
            previewIntervalSeconds: 0.25,
            confidentlyNonSpeech: { start, end in !active && start > 0 && end == Double(first) / 16_000 },
            endActivityInput: { stopped.fulfill() },
            pauseEndpointSilenceSeconds: 0.768,
            recognize: { window, offset in
                let observation = try await controller.recognize(window: window, offset: offset)
                XCTAssertFalse(observation.isFinal)
                if expectPrefix, offset > 0, windows[1] == 16_000 || failAppend {
                    XCTAssertEqual(observation.processedThroughSample, first)
                    XCTAssertEqual(observation.asrStableThroughSample, total)
                }
                if let state { return try await state.observe(observation).safeBatch }
                return observation.batch
            },
            checkpoint: { batch in
                await probe.checkpoint(batch)
                try await controller.discardActivity(beforeSample: await state?.retainActivityFromSample ?? 0)
            },
            didProcessWindow: { feedback in
                XCTAssertEqual(feedback.chargedPendingFrames, total - feedback.sourceStartSample - feedback.sourceFrameCount)
                try await controller.recordWindowProcessing(feedback)
            },
            finalize: {
                let final = try await controller.finishStreaming()
                XCTAssertTrue(final.isFinal)
                XCTAssertEqual(final.processedThroughSample, total)
                XCTAssertEqual(final.asrStableThroughSample, total)
                if let state {
                    let pending = await state.metadataDiagnostics
                    XCTAssertEqual(pending?.pendingProtectedWords, windows.count)
                    XCTAssertEqual(pending?.diarizationProcessedThroughSample, 0)
                    let emission = try await state.finish(final)
                    XCTAssertEqual(emission.diagnostics.pendingProtectedWords, 0)
                    XCTAssertTrue(emission.diagnostics.isFinal)
                    await probe.checkpoint(emission.safeBatch)
                }
                return nil
            },
            failure: { error in
                XCTAssertTrue(expectsFailure && error is PauseStopProbe.FlushFailure, "Unexpected processing failure \(error)")
            }
        )
        for packet in prefix { XCTAssertTrue(consumer.enqueue(packet)) }
        await fulfillment(of: [entered], timeout: 5)
        if expectPrefix { try await self.waitForIdle(beside) }
        for packet in tail { XCTAssertTrue(consumer.enqueue(packet)) }
        if expectPrefix {
            await fulfillment(of: [flushed], timeout: 5)
            try await self.waitForIdle(beside)
        }
        let stop = Task { try await consumer.finish() }
        await fulfillment(of: [stopped], timeout: 5)
        if !expectPrefix { await fulfillment(of: [flushed], timeout: expectEarly ? 5 : 0.1) }
        await probe.checkBlocked(first: first, total: total, expectEarly: expectEarly)
        resume.finish()
        do {
            try await stop.value
            XCTAssertFalse(expectsFailure)
            try session.requireFinished()
            if expectEarly || expectPrefix {
                let evidence = try XCTUnwrap(session.ownerEvidence())
                XCTAssertEqual(evidence.samples.count, 1)
                let clips = try XCTUnwrap(evidence.samples.first?.clips)
                let end = (rivalStart ?? total) - 2_560
                let frames = min(80_000, (end - 2_560) / 2)
                XCTAssertEqual(clips.map(\.count), [frames, frames])
                XCTAssertTrue(clips.first?.elementsEqual(speech[2_560..<(2_560 + frames)]) == true)
                XCTAssertTrue(clips.last?.elementsEqual(speech[(end - frames)..<end]) == true)
            }
        } catch is PauseStopProbe.FlushFailure where expectsFailure {
            XCTAssertThrowsError(try session.requireFinished())
        } catch {
            await controller.cancelAndWait()
            await state?.cancel()
            await session.cleanup()
            throw error
        }
        await controller.cancelAndWait()
        if let state, expectsFailure {
            let diagnostics = await state.metadataDiagnostics
            let position = await state.retainActivityFromSample
            XCTAssertGreaterThan(position, 0)
            XCTAssertEqual(diagnostics?.asrStableThroughSample, total)
            XCTAssertEqual(diagnostics?.diarizationProcessedThroughSample, first)
            XCTAssertEqual(diagnostics?.pendingProtectedWords, 1)
            XCTAssertEqual(diagnostics?.isFinal, false)
        }
        await state?.cancel()
        await probe.checkCompleted(speech: speech, windows: windows, protected: protect && expectsFailure)
        await session.cleanup()
    }

    func testEarlyEndFailureOrBadClockCannotBeHiddenByLateDiscard() async throws {
        for failure in [true, false] {
            let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
            await model.holdFinish(invalidFloor: !failure)
            _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
            try await beside.startFinishing(totalSamples: 16_000)
            await model.finishStep()
            await model.waitForSteps(2)
            try await beside.discardActivity(beforeSample: 1)
            await model.finishStep(failing: failure)
            do {
                _ = try await beside.finishStreaming(totalSamples: 16_000)
                XCTFail("a failed or invalid early terminal result must not be published")
            } catch {
                if failure {
                    XCTAssertEqual(error as? SlowSpeakerModel.Failure, .step)
                } else {
                    XCTAssertEqual(error as? MeetingIncrementalDiarizationError, .invalidWatermark)
                }
            }
            await beside.cleanupStreaming()
            let events = await model.events
            XCTAssertEqual(events, ["0+16000", "finish 16000", "cleanup"])
        }
    }

    func testCancellationDuringEarlyFinishJoinsBeforeCleanupEvenIfASRAborts() async throws {
        for waitForFinish in [true, false] {
            let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
            await model.holdFinish(cancelOnly: true)
            _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
            try await beside.startFinishing(totalSamples: 16_000)
            await model.finishStep()
            await model.waitForSteps(2)
            if waitForFinish {
                let finishing = Task { try await beside.finishStreaming(totalSamples: 16_000) }
                finishing.cancel()
                do {
                    _ = try await finishing.value
                    XCTFail("expected cancellation")
                } catch { XCTAssertTrue(error is CancellationError) }
            }
            await beside.cleanupStreaming()
            let events = await model.events
            XCTAssertEqual(events, ["0+16000", "finish 16000", "cleanup"])
        }
    }

    func testCleanupJoinsTheRunningStep() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 16_000)
        let cleaned = Flag()
        let cleanup = Task {
            await beside.cleanupStreaming()
            await cleaned.set()
        }
        try await Task.sleep(for: .milliseconds(100))
        let early = await cleaned.isSet
        XCTAssertFalse(early, "the model may not be freed while it works")
        await model.finishStep()
        await cleanup.value
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "cleanup"], "audio that waits is dropped, not scored")
        await self.expect(MeetingIncrementalDiarizationError.closed) {
            _ = try await beside.appendStreaming(self.audio(160), sourceStartSample: 32_000)
        }
    }

    func testACancelledRecordingDoesNotWaitForAllAudioThatWaits() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model, maximumLag: 16_000)
        await model.obeyCancellation()
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        let samples = self.audio(64_000)
        let waiting = Task { try await beside.appendStreaming(samples, sourceStartSample: 16_000) }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        // Nobody finishes a step here: only the cancellation can end it.
        do { _ = try await waiting.value; XCTFail("cancelled") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "cleanup"])
    }

    func testCleanupStopsAStepThatNobodyWaitsFor() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        await model.obeyCancellation()
        _ = try await beside.appendStreaming(self.audio(16_000), sourceStartSample: 0)
        await model.waitForSteps(1)
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["0+16000", "cleanup"])
    }

    func testTheMacKeepsTheSpeakerModelBeforeTheRecognizer() async {
        let model = SlowSpeakerModel()
        for sharesInference in [false, true] {
            let session = MeetingDiarizerBesideRecognition.placed(model, sharesInference: sharesInference)
            XCTAssertTrue(session as AnyObject === model)
        }
    }

    func testAGapOrEmptyAudioIsRefusedLikeByTheModelItself() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        await self.expect(MeetingIncrementalDiarizationError.nonContiguousInput) {
            _ = try await beside.appendStreaming(self.audio(160), sourceStartSample: 160)
        }
        await self.expect(MeetingIncrementalDiarizationError.invalidInput) {
            _ = try await beside.appendStreaming([], sourceStartSample: 0)
        }
        await self.expect(MeetingIncrementalDiarizationError.invalidInput) {
            _ = try await beside.appendStreaming(self.audio(320_001), sourceStartSample: 0)
        }
        await beside.cleanupStreaming()
        let events = await model.events
        XCTAssertEqual(events, ["cleanup"])
    }

    func testAWholeRecordingIsScoredByTheModelItself() async throws {
        let model = SlowSpeakerModel(), beside = MeetingDiarizerBesideRecognition(model)
        let segments = try await beside.diarize(samples: self.audio(16_000))
        XCTAssertEqual(segments, [.init(slotIndex: 1, start: 0, end: 1)])
        await beside.cleanupStreaming()
    }

    private func waitForIdle(_ beside: MeetingDiarizerBesideRecognition) async throws {
        for _ in 0..<1_000 {
            if await beside.isIdle { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Speaker worker did not reach its idle boundary")
    }

    /// Feeds single frames of audio until an answer covers `samples`; leaves a step running.
    private func waitUntilProcessed(_ samples: Int, beside: MeetingDiarizerBesideRecognition, model: SlowSpeakerModel) async throws {
        for _ in 0..<200 {
            if await model.isIdle { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let update = try await beside.appendStreaming(self.audio(160), sourceStartSample: samples)
        XCTAssertEqual(update.processedThroughSample, samples)
        await model.waitForSteps(2)
    }

    private func audio(_ count: Int) -> [Float] { Array(repeating: 0.1, count: count) }

    private func expect<E: Error & Equatable>(_ expected: E, _ work: () async throws -> Void,
                                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("no error, expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? E, expected, file: file, line: line)
        }
    }
}

/// Only ASR is suspended. The independent speaker worker can finish, but cannot
/// acknowledge the next window, publish text or consume its pending budget.
private actor PauseStopProbe: MeetingParakeetASRSession, MeetingIncrementalNemotronDiarizerSession {
    struct FlushFailure: Error {}
    private let failFlush: Bool
    private let failAt: Int?
    private let active: Bool
    private let livePrefixAt: Int?
    nonisolated let initialUnscoredSamples: Int
    private let rivalStart: Int?
    private let entered: XCTestExpectation
    private let release: AsyncStream<Void>
    private let flushed: XCTestExpectation
    private var recognized: [[Float]] = []
    private var scored: [Float] = []
    private var terminals: [Int] = []
    private var accepted: [Int] = []
    private var saved: [String] = []
    private var blocked = true

    init(entered: XCTestExpectation, release: AsyncStream<Void>, flushed: XCTestExpectation, failFlush: Bool,
         failAt: Int?, active: Bool, livePrefixAt: Int?, unscored: Int, rivalStart: Int?) {
        self.initialUnscoredSamples = unscored
        self.rivalStart = rivalStart
        self.active = active
        self.livePrefixAt = livePrefixAt
        self.failAt = failAt
        self.entered = entered
        self.release = release
        self.flushed = flushed
        self.failFlush = failFlush
    }

    func allowsIntermediatePCMObservations() async -> Bool { self.active }

    func transcribeWithTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        self.recognized.append(samples)
        if self.recognized.count == 1 {
            self.entered.fulfill()
            for await _ in self.release {}
            self.blocked = false
        }
        let text = "word\(self.recognized.count)"
        // Leave room before this word for the production attribution lookback.
        // A first word at 50 ms would always acknowledge a zero discard.
        let start = self.failAt != nil && self.recognized.count == 1 ? 6.0 : 0.05
        return (.init(text: text), [.init(text: text, start: start, end: start + 0.075)])
    }

    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        XCTAssertEqual(sourceStartSample, self.scored.count)
        self.scored.append(contentsOf: samples)
        if self.blocked, self.failAt == sourceStartSample || self.livePrefixAt == sourceStartSample {
            self.flushed.fulfill()
        }
        if self.failAt == sourceStartSample { throw FlushFailure() }
        return self.update(final: false)
    }

    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        self.terminals.append(totalSamples)
        if self.blocked { self.flushed.fulfill() }
        if self.failFlush { throw FlushFailure() }
        return self.update(final: true)
    }

    private func update(final: Bool) -> MeetingIncrementalDiarizationUpdate {
        let scoredNow = final || self.scored.count > self.initialUnscoredSamples
        let end = Double(self.scored.count) / 16_000
        var activity: [MeetingNemotronSpeakerSegment] = scoredNow ? [.init(slotIndex: 0, start: 0, end: end)] : []
        if final, let rivalStart {
            activity.append(.init(slotIndex: 1, start: Double(rivalStart) / 16_000, end: end))
        }
        return .init(
            activity: activity,
            acceptedThroughSample: self.scored.count,
            processedThroughSample: scoredNow ? self.scored.count : 0,
            retainedFromSample: 0,
            isFinal: final
        )
    }

    func discardActivity(beforeSample: Int) async throws {}
    func cleanupStreaming() async {}
    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] { XCTFail("Unexpected replay"); return [] }

    func progress(_ value: MeetingStreamingPCMObservation) {
        if value.acceptedThroughSample <= self.initialUnscoredSamples {
            XCTAssertEqual(value.processedThroughSample, 0)
            XCTAssertTrue(value.activity.isEmpty)
        }
        XCTAssertFalse(value.isFinal)
        XCTAssertTrue(value.batch.segments.isEmpty)
        self.accepted.append(value.acceptedThroughSample)
    }

    func checkpoint(_ batch: MeetingPCMTranscriptBatch) { self.saved.append(contentsOf: batch.segments.map(\.text)) }

    func checkBlocked(first: Int, total: Int, expectEarly: Bool) {
        XCTAssertEqual(self.recognized.map(\.count), [first])
        XCTAssertEqual(self.accepted.last, first)
        XCTAssertTrue(self.accepted.allSatisfy { $0 <= first })
        XCTAssertTrue(self.saved.isEmpty)
        XCTAssertEqual(self.terminals, expectEarly && self.failAt == nil ? [total] : [])
        if expectEarly { XCTAssertEqual(self.scored.count, total) }
        if let livePrefixAt { XCTAssertEqual(self.scored.count, livePrefixAt + 16_000) }
    }

    func checkCompleted(speech: [Float], windows: [Int], protected: Bool) {
        XCTAssertEqual(self.terminals, self.failAt == nil ? [speech.count] : [])
        let scoredCount = self.failAt != nil && self.livePrefixAt != nil ? windows[0] + 16_000 : speech.count
        XCTAssertTrue(self.scored.elementsEqual(speech.prefix(scoredCount)))
        if self.active {
            XCTAssertEqual(self.recognized.map(\.count), [windows[0], speech.count])
            XCTAssertTrue(self.recognized.first?.elementsEqual(speech.prefix(windows[0])) == true)
            XCTAssertTrue(self.recognized.last?.elementsEqual(speech) == true)
            XCTAssertEqual(self.saved, ["word2"], "Only the final pass reaches the checkpoint")
            return
        }
        XCTAssertEqual(self.recognized.map(\.count), windows)
        XCTAssertTrue(self.recognized.joined().elementsEqual(speech))
        XCTAssertEqual(self.saved, protected ? ["word1"] : windows.indices.map { "word\($0 + 1)" })
    }
}

private actor Flag {
    private(set) var isSet = false
    func set() { self.isSet = true }
}

/// One voice speaks all the time. Every step lasts until the test ends it.
private actor SlowSpeakerModel: MeetingIncrementalNemotronDiarizerSession {
    enum Failure: Error { case step }

    private(set) var events: [String] = []
    private var steps = 0
    private var accepted = 0
    private var retained = 0
    private var permits: [Bool] = []
    private var waiter: CheckedContinuation<Bool, Never>?
    private var busy = false
    private var obeysCancellation = false
    private(set) var finishPipelineID: String?
    private(set) var stepPriority: TaskPriority?
    private(set) var finishPriority: TaskPriority?
    private var expectsHurry = false
    private var heldFinish = false
    private var terminalActivity: [MeetingNemotronSpeakerSegment] = []
    private var invalidFloor = false
    private var cancelOnly = false

    func holdFinish(activity: [MeetingNemotronSpeakerSegment] = [], invalidFloor: Bool = false, cancelOnly: Bool = false) {
        self.heldFinish = true
        self.terminalActivity = activity
        self.invalidFloor = invalidFloor
        self.cancelOnly = cancelOnly
    }

    var isIdle: Bool { !self.busy }

    func expectHurry() { self.expectsHurry = true }

    /// Like the real model, which looks for cancellation between its chunks.
    func obeyCancellation() { self.obeysCancellation = true }

    func finishStep(failing: Bool = false) {
        if let waiter = self.waiter {
            self.waiter = nil
            waiter.resume(returning: failing)
        } else {
            self.permits.append(failing)
        }
    }

    func waitForSteps(_ count: Int) async {
        for _ in 0..<1_000 where self.steps < count { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func appendStreaming(_ samples: [Float], sourceStartSample: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        guard !self.busy else { throw MeetingIncrementalDiarizationError.concurrentOperation }
        guard sourceStartSample == self.accepted else { throw MeetingIncrementalDiarizationError.nonContiguousInput }
        self.busy = true
        defer { self.busy = false }
        self.events.append("\(sourceStartSample)+\(samples.count)")
        self.stepPriority = Task.currentPriority
        self.steps += 1
        if self.obeysCancellation { try await Task.sleep(for: .seconds(60)) }
        let fails = self.permits.isEmpty ? await withCheckedContinuation { self.waiter = $0 } : self.permits.removeFirst()
        if fails { throw Failure.step }
        self.accepted += samples.count
        return self.update(isFinal: false)
    }

    func finishStreaming(totalSamples: Int) async throws -> MeetingIncrementalDiarizationUpdate {
        self.finishPipelineID = DebugLogger.pipelineID
        guard !self.busy else { throw MeetingIncrementalDiarizationError.concurrentOperation }
        self.events.append("finish \(totalSamples)")
        // The task that raises the priority may start a moment later.
        for _ in 0..<200 where self.expectsHurry && Task.currentPriority < .userInitiated {
            try? await Task.sleep(for: .milliseconds(5))
        }
        self.finishPriority = Task.currentPriority
        if self.heldFinish {
            self.busy = true
            defer { self.busy = false }
            self.steps += 1
            if self.cancelOnly { try await Task.sleep(for: .seconds(60)) }
            let fails = self.permits.isEmpty ? await withCheckedContinuation { self.waiter = $0 } : self.permits.removeFirst()
            if fails { throw Failure.step }
            if self.invalidFloor { self.retained += 1 }
        }
        if !self.terminalActivity.isEmpty {
            return .init(
                activity: self.terminalActivity,
                acceptedThroughSample: self.accepted,
                processedThroughSample: self.accepted,
                retainedFromSample: self.retained,
                isFinal: true
            )
        }
        return self.update(isFinal: true)
    }

    func discardActivity(beforeSample: Int) async throws {
        guard !self.busy else { throw MeetingIncrementalDiarizationError.concurrentOperation }
        self.events.append("discard \(beforeSample)")
        self.retained = beforeSample
    }

    func cleanupStreaming() async {
        XCTAssertFalse(self.busy, "the model may not be freed while it works")
        self.events.append("cleanup")
    }

    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] {
        [.init(slotIndex: 1, start: 0, end: Double(samples.count) / 16_000)]
    }

    private func update(isFinal: Bool) -> MeetingIncrementalDiarizationUpdate {
        .init(activity: self.accepted == self.retained ? [] : [
            .init(slotIndex: 0, start: Double(self.retained) / 16_000, end: Double(self.accepted) / 16_000)
        ],
              acceptedThroughSample: self.accepted, processedThroughSample: self.accepted,
              retainedFromSample: self.retained, isFinal: isFinal)
    }
}
