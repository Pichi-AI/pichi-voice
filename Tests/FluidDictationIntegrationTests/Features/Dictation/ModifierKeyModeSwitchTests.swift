import AppKit
@testable import FluidVoice_Debug
import XCTest

/// Pichi: the main dictation key takes over a running Edit or Command recording whether it is a
/// combination or a modifier held alone, which is what the app installs with.
@MainActor
final class ModifierKeyModeSwitchTests: XCTestCase {
    func testEveryMainKeySwitchesARecordingOfAnotherMode() async throws {
        let combination = HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])
        let modifier = HotkeyShortcut(keyCode: 61, modifierFlags: [])
        for style in [HotkeyActivationMode.automatic, .hold] {
            for shortcut in [combination, modifier] {
                for recordsDictation in [false, true] {
                    let asr = ASRService()
                    asr.isRunning = true
                    defer { asr.isRunning = false }
                    var isDictation = recordsDictation
                    var switches = 0
                    let manager = self.manager(asr: asr, shortcut: shortcut, onSwitch: { switches += 1; isDictation = true },
                                               isDictation: { isDictation })
                    manager.setHotkeyMode(style)
                    let label = "\(style) key \(shortcut.keyCode) dictation \(recordsDictation)"

                    try self.press(shortcut, on: manager)
                    for _ in 0..<20 { await Task.yield() }
                    XCTAssertEqual(switches, recordsDictation ? 0 : 1, label)
                    XCTAssertTrue(asr.isRunning, "\(label): the same recording goes on")
                }
            }
        }
    }

    private func manager(asr: ASRService, shortcut: HotkeyShortcut, onSwitch: @escaping () -> Void,
                         isDictation: @escaping () -> Bool) -> GlobalHotkeyManager {
        GlobalHotkeyManager(
            asrService: asr,
            primaryShortcuts: [shortcut],
            promptModeShortcut: HotkeyShortcut(keyCode: 60, modifierFlags: []),
            commandModeShortcut: nil,
            rewriteModeShortcut: HotkeyShortcut(keyCode: 15, modifierFlags: [.option]),
            promptModeShortcutEnabled: false,
            commandModeShortcutEnabled: false,
            rewriteModeShortcutEnabled: false,
            startRecordingCallback: { XCTFail("A running recording is not started again") },
            dictationModeCallback: { onSwitch() },
            stopAndProcessCallback: { _ in },
            isDictateRecordingProvider: isDictation,
            isSessionLockedProvider: { false }
        )
    }

    private func press(_ shortcut: HotkeyShortcut, on manager: GlobalHotkeyManager) throws {
        let isModifierOnly = shortcut.modifierFlags.isEmpty
        let type: CGEventType = isModifierOnly ? .flagsChanged : .keyDown
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: shortcut.keyCode, keyDown: true))
        event.type = type
        event.flags = isModifierOnly ? .maskAlternate : [.maskControl, .maskCommand]
        _ = manager.handleKeyEvent(type: type, event: event)
    }
}
