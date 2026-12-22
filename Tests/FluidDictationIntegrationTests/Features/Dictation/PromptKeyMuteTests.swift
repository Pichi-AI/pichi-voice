import AppKit
@testable import FluidVoice_Debug
import XCTest

/// Pichi: "Hold Space to Mute" says it works during dictation, so it works for the key with its own prompt too.
@MainActor
final class PromptKeyMuteTests: XCTestCase {
    private enum Recording: CaseIterable { case dictation, prompt, command, edit }

    func testSpaceMutesEveryDictationKeyAndLeavesEditAndCommandAlone() throws {
        let previous = SettingsStore.shared.holdSpaceToMute
        defer { SettingsStore.shared.holdSpaceToMute = previous }
        SettingsStore.shared.holdSpaceToMute = true

        for recording in Recording.allCases {
            let asr = ASRService()
            asr.isRunning = true
            defer { asr.isRunning = false }
            let manager = self.manager(asr: asr, recording: recording)
            var typed = 0
            manager.holdToMuteSpaceTap.postEvent = { _, _ in typed += 1 }
            let isDictation = recording == .dictation || recording == .prompt

            let down = try self.send(manager, .keyDown, at: 1_000_000_000)
            XCTAssertEqual(down == nil, isDictation, "\(recording): the space reaches the app unless it mutes")
            XCTAssertEqual(asr.isDictationMuted, isDictation, "\(recording)")
            _ = try self.send(manager, .keyUp, at: 1_100_000_000)
            XCTAssertFalse(asr.isDictationMuted, "\(recording)")
            XCTAssertEqual(typed, isDictation ? 2 : 0, "\(recording): a quick tap still types one space")
        }
    }

    private func manager(asr: ASRService, recording: Recording) -> GlobalHotkeyManager {
        let manager = GlobalHotkeyManager(
            asrService: asr,
            primaryShortcuts: [HotkeyShortcut(keyCode: 61, modifierFlags: [])],
            promptModeShortcut: HotkeyShortcut(keyCode: 60, modifierFlags: []),
            commandModeShortcut: nil,
            rewriteModeShortcut: HotkeyShortcut(keyCode: 15, modifierFlags: [.option]),
            promptModeShortcutEnabled: true,
            commandModeShortcutEnabled: false,
            rewriteModeShortcutEnabled: false,
            startRecordingCallback: {},
            stopAndProcessCallback: { _ in },
            isDictateRecordingProvider: { recording == .dictation },
            isPromptModeRecordingProvider: { recording == .prompt },
            isCommandRecordingProvider: { recording == .command },
            isRewriteRecordingProvider: { recording == .edit }
        )
        manager.setHotkeyMode(.toggle)
        manager.holdToMuteChecksPhysicalKeyState = false
        manager.holdToMuteSpaceTap.contextProvider = {
            HoldToMuteSpaceTap.Context(pid: 100, leftClicks: 0, rightClicks: 0, otherClicks: 0)
        }
        return manager
    }

    private func send(_ manager: GlobalHotkeyManager, _ type: CGEventType, at timestamp: UInt64) throws -> CGEvent? {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: type == .keyDown))
        event.timestamp = timestamp
        event.keyboardSetUnicodeString(stringLength: 1, unicodeString: Array(" ".utf16))
        event.flags = []
        return withExtendedLifetime(event) {
            manager.handleKeyEvent(type: type, event: event)?.takeUnretainedValue()
        }
    }
}
