@testable import FluidVoice_Debug
import XCTest

/// Pichi: the on-device text model is woken while the person still speaks, so the cleaned text comes sooner. All of
/// that is a guess about what comes next, so it may never take the graphics processor from the speech model.
@MainActor
final class DictationWarmUpTests: XCTestCase {
    private var ready: ReadyTextModel!
    private var service: PrivateAIIntegrationService!

    override func setUp() async throws {
        self.ready = ReadyTextModel()
        self.service = PrivateAIIntegrationService(testingProvider: self.ready.provider)
        // Work that an earlier test left behind ends on its own.
        let deadline = Date().addingTimeInterval(5)
        while await DictationGPUCoordinator.shared.currentOwner() != nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    override func tearDown() async throws {
        self.service = nil
        self.ready.restore()
    }

    func testTheModelIsWokenStepByStepDuringADictation() async {
        await self.service.prewarmDictation(localOnly: true)
        await self.service.prewarmDictationPartial("раз два")
        await self.service.prepareDictationForStop()
        await self.service.holdDictationResidency()
        XCTAssertEqual(self.ready.provider.calls, ["prewarm", "partial: раз два", "wake", "hold"])
    }

    func testTheSpeechModelGoesFirstWhenADictationEnds() async {
        let ending = await DictationGPUCoordinator.shared.beginStopFinalization()
        await self.service.prewarmDictation()
        await self.service.prewarmDictationPartial("раз два")
        await self.service.prepareDictationForStop()
        XCTAssertEqual(self.ready.provider.calls, [], "The last words are recognized first")
        await self.service.holdDictationResidency()
        XCTAssertEqual(self.ready.provider.calls, ["hold"], "Keeping the model in memory computes nothing")

        await DictationGPUCoordinator.shared.endStopFinalization(ending)
        await self.service.prepareDictationForStop()
        XCTAssertEqual(self.ready.provider.calls, ["hold", "wake"])
    }

    func testACancelledDictationWakesNothing() async {
        let service = self.service!
        let dictation = Task { @MainActor in
            while !Task.isCancelled { await Task.yield() }
            await service.prewarmDictation()
            await service.prewarmDictationPartial("раз два")
            await service.prepareDictationForStop()
            await service.holdDictationResidency()
        }
        dictation.cancel()
        await dictation.value
        XCTAssertEqual(self.ready.provider.calls, [])
    }
}
