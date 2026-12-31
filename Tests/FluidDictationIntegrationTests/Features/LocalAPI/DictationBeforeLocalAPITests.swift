@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: a program that transcribes files through the Local API must not keep a person from dictating.
@MainActor
final class DictationBeforeLocalAPITests: XCTestCase {
    private let samples = [Float](repeating: 0.1, count: 16_000)

    func testDictationInterruptsTheRequestWhichStartsAgainAfterwards() async throws {
        let (asr, provider) = self.service()
        let request = Task { @MainActor in try await asr.transcribeSamplesForAPI(self.samples).text }
        try await self.wait { provider.calls == 1 }
        XCTAssertTrue(asr.yieldsToDictation)

        let dictation = try await asr.acquireForegroundActivity(.dictation)
        XCTAssertEqual(provider.cancelled, 1, "The microphone opens only after the engine has let the model go")
        XCTAssertEqual(asr.activeExclusiveActivity, .dictation)
        provider.answers = true
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(provider.calls, 1, "The request must not run beside the dictation")

        asr.releaseExclusiveActivity(dictation)
        let text = try await request.value
        XCTAssertEqual(text, "answer")
        XCTAssertEqual(provider.calls, 2)
        XCTAssertNil(asr.activeExclusiveActivity)
        XCTAssertFalse(asr.apiRequests.isRunning)
    }

    func testTheDictationKeyIsNotRefusedDuringARequest() async throws {
        let (asr, provider) = self.service()
        let request = Task { @MainActor in try await asr.transcribeSamplesForAPI(self.samples).text }
        try await self.wait { provider.calls == 1 }

        // Without microphone access the start ends before any hardware is touched.
        try await self.withDictationContentView(asr: asr) { view in
            let start = view.beginDictationModeSwitchForTesting()
            XCTAssertNotNil(start, "The key must begin a dictation")
            await start?.value
        }
        XCTAssertNotEqual(asr.errorMessage, ASRActivityError.activityInProgress(.localAPI).localizedDescription)
        asr.showError = false
        request.cancel()
        _ = await request.result
    }

    func testASecondRequestIsStillRefusedAndDoesNotHideTheFirst() async throws {
        let (asr, provider) = self.service()
        let first = Task { @MainActor in try await asr.transcribeSamplesForAPI(self.samples).text }
        try await self.wait { provider.calls == 1 }
        do {
            _ = try await asr.transcribeSamplesForAPI(self.samples)
            XCTFail("Two requests cannot share the speech model")
        } catch ASRActivityError.activityInProgress(.localAPI) {}

        let dictation = try await asr.acquireForegroundActivity(.dictation)
        provider.answers = true
        asr.releaseExclusiveActivity(dictation)
        let text = try await first.value
        XCTAssertEqual(text, "answer")
    }

    func testAnInterruptedRequestWaitsForAnotherOneThatCameFirst() async throws {
        let (asr, provider) = self.service()
        var attempts = 0
        let request = Task { @MainActor in
            try await asr.yieldingToDictation { () async throws -> Int in
                attempts += 1
                if attempts == 1 { try await Task.sleep(for: .seconds(30)) }
                if attempts == 2 { throw ASRActivityError.activityInProgress(.localAPI) }
                return attempts
            }
        }
        try await self.wait { attempts == 1 }
        await asr.apiRequests.yield { true }
        let attempt = try await request.value
        XCTAssertEqual(attempt, 3)
        XCTAssertEqual(provider.calls, 0)
    }

    func testAClientThatLeavesWhileItWaitsDoesNotStartAgain() async throws {
        let (asr, provider) = self.service()
        let request = Task { @MainActor in try await asr.transcribeSamplesForAPI(self.samples).text }
        try await self.wait { provider.calls == 1 }
        let dictation = try await asr.acquireForegroundActivity(.dictation)
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("A cancelled request has no answer")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        asr.releaseExclusiveActivity(dictation)
        XCTAssertEqual(provider.calls, 1)
    }

    func testAModelThatIsStillLoadingIsNotInterrupted() async throws {
        let (asr, provider) = self.service()
        let request = Task { @MainActor in try await asr.transcribeSamplesForAPI(self.samples).text }
        try await self.wait { provider.calls == 1 }
        asr.isAsrReady = false
        XCTAssertFalse(asr.yieldsToDictation)
        do {
            _ = try await asr.acquireForegroundActivity(.dictation)
            XCTFail("Loading cannot be interrupted")
        } catch ASRActivityError.activityInProgress(.localAPI) {}
        XCTAssertEqual(provider.cancelled, 0)
        request.cancel()
        _ = await request.result
    }

    func testAnEngineThatTakesAWholeFileAtOnceIsNotInterrupted() async throws {
        XCTAssertFalse(CohereV2Provider(model: .cohereV2).stopsPromptlyWhenCancelled)
        let (asr, provider) = self.service()
        provider.stopsPromptlyWhenCancelled = false
        let request = Task { @MainActor in try await asr.transcribeSamplesForAPI(self.samples).text }
        try await self.wait { provider.calls == 1 }
        do {
            _ = try await asr.acquireForegroundActivity(.dictation)
            XCTFail("The key would wait for the whole file")
        } catch ASRActivityError.activityInProgress(.localAPI) {}
        XCTAssertEqual(provider.cancelled, 0)
        request.cancel()
        _ = await request.result
    }

    func testDictationInterruptsARequestThatBeganWhileAnotherWasEnding() async throws {
        let (asr, _) = self.service()
        var started = 0
        let requests = (0..<2).map { _ in
            Task { @MainActor in
                try await asr.yieldingToDictation { () async throws -> Bool in
                    started += 1
                    if started <= 2 { try await Task.sleep(for: .seconds(30)) }
                    return true
                }
            }
        }
        try await self.wait { started == 2 }
        await asr.apiRequests.yield { true }
        for request in requests {
            let done = try await request.value
            XCTAssertTrue(done)
        }
        XCTAssertEqual(started, 4)
    }

    private func service() -> (ASRService, InterruptibleProvider) {
        let settings = SettingsStore.shared
        let model = settings.selectedSpeechModel
        settings.selectedSpeechModel = .gigaam
        let provider = InterruptibleProvider()
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        asr.modelProvidersForTesting[.gigaam] = provider
        asr.isAsrReady = true
        self.addTeardownBlock { @MainActor in
            await asr.shutdownForTermination()
            settings.selectedSpeechModel = model
        }
        return (asr, provider)
    }

    private struct TimedOut: Error {}

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Works until it is cancelled, like an engine between two pieces of sound, or answers at once.
private final class InterruptibleProvider: TranscriptionProvider {
    let name = "Synthetic interruptible API provider"
    let isAvailable = true
    let isReady = true
    var stopsPromptlyWhenCancelled = true
    var answers = false
    var calls = 0
    var cancelled = 0

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        self.calls += 1
        guard !self.answers else { return ASRTranscriptionResult(text: "answer") }
        do { try await Task.sleep(for: .seconds(30)) } catch {
            self.cancelled += 1
            throw error
        }
        return ASRTranscriptionResult(text: "too late")
    }
}
