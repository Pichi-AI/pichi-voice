@testable import FluidVoice_Debug
import XCTest

/// Pichi: these tests delete Whisper Tiny while another model is in use, as on a new Mac. The settings of the test
/// host outlive a run, though, and one that was stopped halfway can leave Whisper Tiny selected.
extension VoiceModelDeletionTests {
    override func setUpWithError() throws {
        try super.setUpWithError()
        let settings = SettingsStore.shared
        let selected = settings.selectedSpeechModel
        guard selected == .whisperTiny else { return }
        settings.selectedSpeechModel = .whisperBase
        addTeardownBlock { @MainActor in settings.selectedSpeechModel = selected }
    }
}
