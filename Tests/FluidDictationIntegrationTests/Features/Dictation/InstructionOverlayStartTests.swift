import AVFoundation
import Combine
@testable import FluidVoice_Debug
import XCTest

/// Pichi: Command answers its key with the overlay before the first audio arrives, as dictation does.
@MainActor
final class InstructionOverlayStartTests: XCTestCase {
    func testCommandShowsTheOverlayAtOnceAndACancelledStartHidesIt() async throws {
        let settings = SettingsStore.shared
        let state = NotchContentState.shared
        let previous = (settings.overlayPosition, settings.overlayClosingAnimationEnabled, state.mode)
        let asr = ASRService()
        let overlay = MenuBarManager()
        settings.overlayPosition = .bottom
        settings.overlayClosingAnimationEnabled = false
        overlay.configure(asrService: asr)
        defer {
            overlay.hideRecordingOverlayImmediately(reason: "test_cleanup")
            settings.overlayPosition = previous.0
            settings.overlayClosingAnimationEnabled = previous.1
            state.mode = previous.2
        }
        var shown: [Bool] = []
        let observation = state.$isBottomOverlayPresented.dropFirst().removeDuplicates().sink { shown.append($0) }
        defer { observation.cancel() }

        try await self.withDictationContentView(asr: asr, overlay: overlay) { view in
            // A start cancelled before the microphone opens: no audio, and no hardware in the test.
            for (status, expected) in [(AVAuthorizationStatus.authorized, [true, false]), (.denied, [])] {
                asr.micStatus = status
                shown = []
                let start = Task { await view.beginCommandModeSwitchForTesting() }
                start.cancel()
                await start.value
                // The panel leaves the screen at once. Its state follows when that frame is committed.
                let deadline = Date().addingTimeInterval(2)
                while shown != expected, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(shown, expected, "Microphone access: \(status.rawValue)")
                XCTAssertEqual(view.dictationModeSwitchStateForTesting.mode, "none")
                XCTAssertFalse(asr.isRunningOrStarting)
                // The cancelled start gives its History entry back in a task of its own.
                try await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}
