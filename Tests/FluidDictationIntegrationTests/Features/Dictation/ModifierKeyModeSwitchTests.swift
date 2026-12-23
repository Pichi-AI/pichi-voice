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
                    // However slow the machine is, this press stays a tap.
                    manager.automaticTapThresholdSeconds = 60
                    let label = "\(style) key \(shortcut.keyCode) dictation \(recordsDictation)"

                    try self.send(shortcut, isDown: true, to: manager)
                    await self.settle()
                    if style == .automatic, shortcut == modifier {
                        XCTAssertEqual(switches, 0, "\(label): Option may be the first half of a combination")
                        try self.send(shortcut, isDown: false, to: manager)
                        await self.settle()
                    }
                    XCTAssertEqual(switches, recordsDictation ? 0 : 1, label)
                    XCTAssertTrue(asr.isRunning, "\(label): the same recording goes on")
                }
            }
        }
    }

    /// The app installs with Right Option for dictation and Option+R for an edit. Option goes down first and must not
    /// take the running edit with it: Option+R finishes the edit, and another combination leaves it alone.
    func testACombinationWithTheMainModifierLeavesTheEditToItself() async throws {
        let modifier = HotkeyShortcut(keyCode: 61, modifierFlags: [])
        let edit = HotkeyShortcut(keyCode: 15, modifierFlags: [.option])
        let foreign = HotkeyShortcut(keyCode: 123, modifierFlags: [.option])
        for (combination, expectedStops) in [(edit, 1), (foreign, 0)] {
            let asr = ASRService()
            asr.isRunning = true
            defer { asr.isRunning = false }
            var switches = 0
            var stops = 0
            let manager = self.manager(asr: asr, shortcut: modifier, onSwitch: { switches += 1 }, isDictation: { false },
                                       edit: edit, onStop: { stops += 1 })
            manager.setHotkeyMode(.automatic)
            manager.automaticTapThresholdSeconds = 0.05

            try self.send(modifier, isDown: true, to: manager)
            try self.send(combination, isDown: true, to: manager)
            try await Task.sleep(for: .milliseconds(150))
            try self.send(combination, isDown: false, to: manager)
            try self.send(modifier, isDown: false, to: manager)
            await self.settle()
            XCTAssertEqual(switches, 0, "key \(combination.keyCode): the recording stays an edit")
            XCTAssertEqual(stops, expectedStops, "key \(combination.keyCode)")
        }
    }

    /// Held longer than a tap, Option is no first half of a combination any more: what is said under it is a dictation
    /// and must not end up in the instruction of the edit. The release ends it, as it ends any held dictation.
    func testHoldingTheMainModifierAloneTakesTheEditOver() async throws {
        let modifier = HotkeyShortcut(keyCode: 61, modifierFlags: [])
        let asr = ASRService()
        asr.isRunning = true
        defer { asr.isRunning = false }
        var switches = 0
        var stops = 0
        let manager = self.manager(asr: asr, shortcut: modifier, onSwitch: { switches += 1 }, isDictation: { switches > 0 },
                                   onStop: { stops += 1 })
        manager.setHotkeyMode(.automatic)
        manager.automaticTapThresholdSeconds = 0.05

        try self.send(modifier, isDown: true, to: manager)
        await self.wait { switches > 0 }
        XCTAssertEqual(switches, 1, "The hold takes the recording over while the key is down")
        XCTAssertEqual(stops, 0)
        try self.send(modifier, isDown: false, to: manager)
        await self.wait { stops > 0 }
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(switches, 1, "The release does not switch again")
    }

    private func settle() async { for _ in 0..<50 { await Task.yield() } }

    private func wait(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func manager(asr: ASRService, shortcut: HotkeyShortcut, onSwitch: @escaping () -> Void,
                         isDictation: @escaping () -> Bool, edit: HotkeyShortcut? = nil,
                         onStop: @escaping () -> Void = {}) -> GlobalHotkeyManager {
        GlobalHotkeyManager(
            asrService: asr,
            primaryShortcuts: [shortcut],
            promptModeShortcut: HotkeyShortcut(keyCode: 60, modifierFlags: []),
            commandModeShortcut: nil,
            rewriteModeShortcut: edit ?? HotkeyShortcut(keyCode: 15, modifierFlags: [.option]),
            promptModeShortcutEnabled: false,
            commandModeShortcutEnabled: false,
            rewriteModeShortcutEnabled: edit != nil,
            startRecordingCallback: { XCTFail("A running recording is not started again") },
            dictationModeCallback: { onSwitch() },
            stopAndProcessCallback: { _ in onStop() },
            rewriteModeCallback: { XCTFail("The edit that already records is not started again") },
            isDictateRecordingProvider: isDictation,
            isRewriteRecordingProvider: { edit != nil },
            isSessionLockedProvider: { false }
        )
    }

    private func send(_ shortcut: HotkeyShortcut, isDown: Bool, to manager: GlobalHotkeyManager) throws {
        let isModifierOnly = shortcut.modifierFlags.isEmpty
        let type: CGEventType = isModifierOnly ? .flagsChanged : (isDown ? .keyDown : .keyUp)
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: shortcut.keyCode, keyDown: isDown))
        event.type = type
        if isModifierOnly {
            event.flags = isDown ? .maskAlternate : []
        } else {
            event.flags = shortcut.modifierFlags.contains(.option) ? .maskAlternate : [.maskControl, .maskCommand]
        }
        _ = manager.handleKeyEvent(type: type, event: event)
    }
}
