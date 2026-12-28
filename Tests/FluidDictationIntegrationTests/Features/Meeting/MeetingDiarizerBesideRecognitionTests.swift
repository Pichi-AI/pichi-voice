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
