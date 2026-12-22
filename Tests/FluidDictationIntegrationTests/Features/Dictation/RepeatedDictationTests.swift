@testable import FluidVoice_Debug
import XCTest

/// Pichi: "Try again" and "Process Again" own the output like a dictation that was just stopped.
@MainActor
final class RepeatedDictationTests: XCTestCase {
    func testEscapeEndsARepeatedDictationAndANewRecordingWaitsForIt() async throws {
        let asr = ASRService()
        try await self.withDictationContentView(asr: asr) { view in
            let started = self.expectation(description: "The repeat runs")
            var wasCancelled = false
            let work = Task { @MainActor in
                await view.reprocessForTesting {
                    started.fulfill()
                    try? await Task.sleep(for: .seconds(20))
                    wasCancelled = Task.isCancelled
                }
            }
            await self.fulfillment(of: [started], timeout: 5)

            XCTAssertNil(view.beginDictationModeSwitchForTesting(), "A recording started now would be hidden by the repeat")
            XCTAssertEqual(view.pressCancelShortcutForTesting(), .cancelled)
            await work.value

            XCTAssertTrue(wasCancelled, "Without the cancellation the text is still typed after Escape")
            XCTAssertEqual(view.dictationModeSwitchStateForTesting.mode, "none")
        }
    }

    func testARepeatWaitsForADictationThatIsStillProcessed() async throws {
        let asr = ASRService()
        try await self.withDictationContentView(asr: asr) { view in
            var runs = 0
            view.blockDictationModeSwitchForTesting(processing: true)
            await view.reprocessForTesting { runs += 1 }
            XCTAssertEqual(runs, 0, "Both would type into the same field")

            view.blockDictationModeSwitchForTesting()
            await view.reprocessForTesting { runs += 1 }
            await view.reprocessForTesting { runs += 1 }
            XCTAssertEqual(runs, 2, "A finished repeat releases the output")
        }
    }
}
