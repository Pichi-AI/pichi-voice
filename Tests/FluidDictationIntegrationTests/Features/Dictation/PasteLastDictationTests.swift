import Combine
@testable import FluidVoice_Debug
import XCTest

/// Pichi: Paste Last during a recording. The text goes to the test and never to the app in front.
@MainActor
final class PasteLastDictationTests: XCTestCase {
    private var pasted: [String] = []

    override func setUp() async throws {
        self.pasted = []
        ContentView.pasteLastDeliveryForTesting = { [weak self] in self?.pasted.append($0) }
    }

    override func tearDown() async throws {
        ContentView.pasteLastDeliveryForTesting = nil
    }

    func testTheOverlayMenuDiscardsTheRecordingAndPastesOnce() async throws {
        try await self.withRecording { dictation, view in
            try dictation.reserveOutput(in: view)
            // A quick second tap must not queue another paste.
            view.pasteLastForTesting(trigger: .overlayMenu)
            view.pasteLastForTesting(trigger: .overlayMenu)
            await dictation.wait(for: "the paste") { !self.pasted.isEmpty && !ContentView.isPasteLastPendingForTesting }

            XCTAssertEqual(self.pasted, ["Встречаемся в семь у входа."])
            XCTAssertFalse(dictation.asr.isRunningOrStarting)
            XCTAssertFalse(view.ownsRecordingForTesting, "The discarded recording gives its History entry back")
            XCTAssertNil(PrivateProfileService.shared.captureStopHandlerID)
            XCTAssertEqual(dictation.history.entries.count, 1, "The discarded words are not kept")
            XCTAssertEqual(view.dictationModeSwitchStateForTesting.mode, "none")
        }
    }

    func testEscapeWhileTheRecordingIsDiscardedPastesNothing() async throws {
        try await self.withRecording { dictation, view in
            try dictation.reserveOutput(in: view)
            var pressed: [GlobalHotkeyManager.CancelHandlingResult] = []
            let teardown = dictation.asr.audioCaptureStateDidSettle.sink { pressed.append(view.pressCancelShortcutForTesting()) }
            defer { teardown.cancel() }

            view.pasteLastForTesting(trigger: .overlayMenu)
            await dictation.wait(for: "the recording to close") { !view.ownsRecordingForTesting && !ContentView.isPasteLastPendingForTesting }

            XCTAssertEqual(pressed, [.cancelled], "Escape has the paste to cancel while the microphone closes")
            XCTAssertEqual(self.pasted, [])
            XCTAssertFalse(dictation.asr.isRunningOrStarting)
        }
    }

    func testTheShortcutLeavesARecordingAlone() async throws {
        try await self.withRecording { dictation, view in
            try dictation.reserveOutput(in: view)
            await self.pasteAndFinish(view, trigger: .hotkey, in: dictation)

            XCTAssertEqual(self.pasted, [])
            XCTAssertTrue(dictation.asr.isRunning)
            XCTAssertTrue(view.ownsRecordingForTesting)
        }
    }

    func testTheOverlayMenuLeavesTheRecordingOfAnotherFeatureAlone() async throws {
        try await self.withRecording { dictation, view in
            let command = UUID()
            XCTAssertTrue(PrivateProfileService.shared.installCaptureStopHandler(id: command) {})
            defer { PrivateProfileService.shared.clearCaptureStopHandler(id: command) }
            await self.pasteAndFinish(view, trigger: .overlayMenu, in: dictation)

            XCTAssertEqual(self.pasted, [])
            XCTAssertTrue(dictation.asr.isRunning, "A spoken command is not Paste Last's to discard")
        }
    }

    private func withRecording(_ body: (SyntheticDictation, ContentView) async throws -> Void) async throws {
        let dictation = try SyntheticDictation(words: "Эти слова отброшены")
        dictation.history.addEntry(rawText: "встречаемся в семь у входа", processedText: "Встречаемся в семь у входа.", appName: "Notes", windowTitle: "")
        try await self.withDictationContentView(asr: dictation.asr, hasActiveMode: true) { view in
            try dictation.record(in: view)
            try await body(dictation, view)
        }
        await dictation.end()
    }

    /// A refused paste ends in the main actor's next turns and leaves nothing to wait for.
    private func pasteAndFinish(_ view: ContentView, trigger: PasteLastRecordingPolicy.Trigger, in dictation: SyntheticDictation) async {
        view.pasteLastForTesting(trigger: trigger)
        for _ in 0..<20 { await Task.yield() }
        await dictation.wait(for: "the refused paste to end") { !ContentView.isPasteLastPendingForTesting }
    }
}
