import AppKit
@testable import FluidVoice_Debug
import XCTest

/// Pichi: one shortcut listener serves every window (FluidVoice 1.6.14) and lives on when the private profile
/// changes, so the profile that opens must bring its own shortcuts and its own window.
@MainActor
final class HotkeyProfileSwitchTests: XCTestCase {
    private let previous = HotkeyShortcut(keyCode: 2, modifierFlags: [.control, .command])
    private let next = HotkeyShortcut(keyCode: 3, modifierFlags: [.control, .command])
    private let previousEdit = HotkeyShortcut(keyCode: 14, modifierFlags: [.control, .command])
    private let nextEdit = HotkeyShortcut(keyCode: 15, modifierFlags: [.control, .command])
    private let suite = "HotkeyProfileSwitch-\(UUID().uuidString)"

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: self.suite)
    }

    func testHostedManagersNeverInstallSessionWideKeyboardListeners() async throws {
        let manager = GlobalHotkeyManager(
            asrService: ASRService(),
            primaryShortcuts: [self.previous],
            promptModeShortcut: HotkeyShortcut(keyCode: 60, modifierFlags: []),
            commandModeShortcut: nil,
            rewriteModeShortcut: self.previousEdit,
            promptModeShortcutEnabled: false,
            commandModeShortcutEnabled: false,
            rewriteModeShortcutEnabled: false
        )
        XCTAssertEqual(manager.listenerStatus, .unavailable)
        XCTAssertEqual(AppServices.shared.hotkeyManager.listenerStatus, .unavailable)
        XCTAssertFalse(AppServices.shared.hotkeyManager.isEventTapEnabled())
        XCTAssertFalse(NotchOverlayManager.shared.observesGlobalEscapeForTesting)
        manager.reinitialize()
        await self.settle()
        XCTAssertEqual(manager.listenerStatus, .unavailable)
        XCTAssertFalse(manager.isEventTapEnabled())
        manager.updatePrimaryShortcuts([HotkeyShortcut(mouseButton: 2, modifierFlags: [])])
        let synthetic = try XCTUnwrap(CGEvent(source: nil))
        for reason in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            XCTAssertNotNil(manager.handleMouseShortcutEvent(type: reason, event: synthetic))
            await self.settle()
            XCTAssertFalse(manager.hasMouseListenerForTesting)
        }
        let listener = MeetingMutePTTListener { _ in XCTFail("The test host received a global key") }
        defer { listener.stop() }
        XCTAssertFalse(listener.start())
    }

    func testTheListenerWorksWithTheShortcutsOfTheProfileThatOpened() async throws {
        let asr = ASRService()
        defer { asr.isRunning = false }
        var events: [String] = []
        let manager = GlobalHotkeyManager(
            asrService: asr, primaryShortcuts: [self.previous],
            promptModeShortcut: HotkeyShortcut(keyCode: 60, modifierFlags: []), commandModeShortcut: nil,
            rewriteModeShortcut: self.previousEdit, promptModeShortcutEnabled: false,
            commandModeShortcutEnabled: false, rewriteModeShortcutEnabled: true,
            startRecordingCallback: { events.append("start"); asr.isRunning = true },
            dictationModeCallback: { events.append("start"); asr.isRunning = true },
            stopAndProcessCallback: { _ in events.append("stop"); asr.isRunning = false },
            rewriteModeCallback: { events.append("edit") },
            isDictateRecordingProvider: { true }, isSessionLockedProvider: { false }
        )
        manager.setHotkeyMode(.toggle)

        manager.adoptProfile(try self.settings())

        XCTAssertFalse(try self.press(self.previous, on: manager), "The previous profile's key goes on to the app in front")
        XCTAssertFalse(try self.press(self.previousEdit, on: manager))
        await self.settle()
        XCTAssertEqual(events, [])

        XCTAssertTrue(try self.send(.keyDown, self.next, to: manager))
        await self.settle()
        XCTAssertEqual(events, ["start"])
        XCTAssertTrue(try self.send(.keyUp, self.next, to: manager))
        await self.wait { events.count > 1 }
        XCTAssertEqual(events, ["start", "stop"], "This profile holds the key while it speaks")

        XCTAssertTrue(try self.press(self.nextEdit, on: manager))
        await self.wait { events.count > 2 }
        XCTAssertEqual(events.last, "edit")
    }

    /// The window of the new profile is not the active one while another app is in front. It takes the shortcuts only
    /// when nobody owns them, and until then a press would reach the window that has just been closed.
    func testTheClosedProfilesWindowNoLongerOwnsTheShortcuts() throws {
        let asr = ASRService()
        defer { asr.isRunning = false }
        let manager = GlobalHotkeyManager(
            asrService: asr, primaryShortcuts: [self.previous],
            promptModeShortcut: HotkeyShortcut(keyCode: 60, modifierFlags: []), commandModeShortcut: nil,
            rewriteModeShortcut: self.previousEdit, promptModeShortcutEnabled: false,
            commandModeShortcutEnabled: false, rewriteModeShortcutEnabled: false
        )
        let closed = UUID(), waiting = UUID(), rebuilt = UUID()
        var installed: [UUID] = []
        manager.preferWindowActions(for: closed) { installed.append(closed) }
        XCTAssertEqual(manager.windowOwner, closed)
        asr.isRunning = true
        manager.preferWindowActions(for: waiting) { installed.append(waiting) }
        asr.isRunning = false

        manager.adoptProfile(try self.settings())

        XCTAssertNil(manager.windowOwner)
        _ = try self.press(HotkeyShortcut(keyCode: 29, modifierFlags: []), on: manager)
        XCTAssertEqual(installed, [closed], "A window of the closed profile that waited for its turn never gets it")
        manager.preferWindowActions(for: rebuilt) { installed.append(rebuilt) }
        XCTAssertEqual(manager.windowOwner, rebuilt)
        XCTAssertEqual(installed, [closed, rebuilt])
    }

    func testSpokenSendFollowsTheShortcutOwnerUntilTheProfileChanges() throws {
        let asr = ASRService()
        let manager = GlobalHotkeyManager(
            asrService: asr, primaryShortcuts: [self.previous],
            promptModeShortcut: HotkeyShortcut(keyCode: 60, modifierFlags: []), commandModeShortcut: nil,
            rewriteModeShortcut: self.previousEdit, promptModeShortcutEnabled: false,
            commandModeShortcutEnabled: false, rewriteModeShortcutEnabled: false
        )
        let first = UUID()
        var received: [String] = []
        asr.partialTranscription = "old send it"
        manager.preferWindowActions(for: first) {
            manager.bindSpokenSendPartials { received.append("first: " + $0) }
        }
        XCTAssertTrue(received.isEmpty)
        manager.windowDidDisappear(first)
        asr.partialTranscription = "still listening"
        manager.preferWindowActions(for: UUID()) {
            manager.bindSpokenSendPartials { received.append("second: " + $0) }
        }
        asr.partialTranscription = "new send it"
        manager.adoptProfile(try self.settings())
        asr.partialTranscription = "another profile"
        XCTAssertEqual(received, ["first: still listening", "second: new send it"])
    }

    /// The settings of the profile that opens, apart from the ones this test host runs with.
    private func settings() throws -> SettingsStore {
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: self.suite)), initializeDesktop: false)
        settings.primaryDictationShortcuts = [self.next]
        settings.rewriteModeHotkeyShortcut = self.nextEdit
        settings.rewriteModeShortcutEnabled = true
        settings.hotkeyMode = .hold
        return settings
    }

    private func press(_ shortcut: HotkeyShortcut, on manager: GlobalHotkeyManager) throws -> Bool {
        let taken = try self.send(.keyDown, shortcut, to: manager)
        return try self.send(.keyUp, shortcut, to: manager) || taken
    }

    /// Whether the listener kept the event for itself.
    private func send(_ type: CGEventType, _ shortcut: HotkeyShortcut, to manager: GlobalHotkeyManager) throws -> Bool {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: shortcut.keyCode, keyDown: type == .keyDown))
        event.type = type
        event.flags = shortcut.modifierFlags.contains(.control) ? [.maskControl, .maskCommand] : []
        return manager.handleKeyEvent(type: type, event: event) == nil
    }

    private func settle() async { for _ in 0..<50 { await Task.yield() } }

    private func wait(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }
}
