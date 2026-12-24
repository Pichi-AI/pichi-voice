@testable import FluidVoice_Debug
import XCTest

/// Pichi: History is written one main-queue turn after the text is ready, so that the paste never waits for it. The
/// recording may not close before that turn, or its row is refused and the words are lost.
@MainActor
final class StoppedDictationTests: XCTestCase {
    func testEscapeKeepsTheWordsInHistory() async throws {
        let dictation = try SyntheticDictation(words: "Отчёт пришлю завтра утром")
        try await self.withDictationContentView(asr: dictation.asr, hasActiveMode: true) { view in
            try dictation.record(in: view)
            try dictation.reserveOutput(in: view)

            XCTAssertEqual(view.pressCancelShortcutForTesting(), .cancelled)
            await dictation.wait(for: "the recording to close") { !view.ownsRecordingForTesting }

            XCTAssertEqual(dictation.history.entries.map(\.rawText), ["Отчёт пришлю завтра утром"])
            XCTAssertEqual(dictation.history.entries.first?.wasAIProcessed, false)
            XCTAssertFalse(dictation.asr.isRunningOrStarting)
            XCTAssertEqual(view.dictationModeSwitchStateForTesting.mode, "none")
            XCTAssertNil(PrivateProfileService.shared.captureStopHandlerID, "The next recording can register its own")
        }
        await dictation.end()
    }

    func testARecordingWithoutWordsLeavesNoRowAndReleasesTheOutput() async throws {
        let dictation = try SyntheticDictation(words: "")
        try await self.withDictationContentView(asr: dictation.asr, hasActiveMode: true) { view in
            try dictation.record(in: view)
            try dictation.reserveOutput(in: view)

            Task { await view.stopDictationForTesting(route: .normal) }
            await dictation.wait(for: "the recording to close") { !view.ownsRecordingForTesting }

            XCTAssertTrue(dictation.history.entries.isEmpty)
            XCTAssertFalse(dictation.asr.isRunningOrStarting)
            XCTAssertNil(PrivateProfileService.shared.captureStopHandlerID)
        }
        await dictation.end()
    }
}
