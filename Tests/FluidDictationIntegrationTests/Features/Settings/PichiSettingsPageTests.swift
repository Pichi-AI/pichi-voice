import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: two settings rows that Pichi restyled. Spoken Send reveals its phrase and wait controls, and
/// a typed phrase is saved; each dictation shortcut row carries its own cleanup style and Auto-send
/// switch. Switches are native controls, so they are flipped directly; no menu is opened.
@MainActor
final class PichiSettingsPageTests: XCTestCase {
    private final class ClickWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private func settle(_ view: NSView, timeout: TimeInterval = 2, until condition: () -> Bool = { false }) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var found: [T] = []
        func walk(_ view: NSView) {
            if let match = view as? T { found.append(match) }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    /// Native views from top to bottom, so the same control keeps its index while rows open below it.
    private func ordered<T: NSView>(_ type: T.Type, in host: NSView) -> [T] {
        self.all(type, in: host)
            .filter { !$0.isHiddenOrHasHiddenAncestor }
            .sorted {
                let (a, b) = ($0.convert($0.bounds, to: host), $1.convert($1.bounds, to: host))
                return a.minY == b.minY ? a.minX < b.minX : a.minY < b.minY
            }
    }

    private func editableFields(in host: NSView) -> [NSTextField] {
        self.ordered(NSTextField.self, in: host).filter(\.isEditable)
    }

    private func settingsPage(_ section: SettingsSection, dictationKeys: [HotkeyShortcut], theme: AppTheme,
                              width: CGFloat = 900, language: String? = nil) -> (NSWindow, NSView)
    {
        let settings = SettingsStore.shared
        let page = SettingsView(
            selectedSection: section,
            searchResults: [],
            searchScrollRequest: 0,
            microphonePreferenceCoordinator: AppServices.shared.microphonePreferenceCoordinator,
            appear: .constant(true),
            visualizerNoiseThreshold: .constant(settings.visualizerNoiseThreshold),
            selectedInputUID: .constant(""),
            selectedOutputUID: .constant(""),
            inputDevices: .constant([]),
            outputDevices: .constant([]),
            accessibilityEnabled: .constant(true),
            primaryDictationShortcuts: .constant(dictationKeys),
            activeShortcutRecordingTarget: .constant(nil),
            shortcutRecordingMessage: .constant(nil),
            commandModeShortcut: .constant(nil),
            rewriteShortcut: .constant(settings.promptModeHotkeyShortcut),
            cancelRecordingShortcut: .constant(nil),
            pasteLastTranscriptionShortcut: .constant(nil),
            commandModeShortcutEnabled: .constant(false),
            rewriteShortcutEnabled: .constant(false),
            pasteLastTranscriptionShortcutEnabled: .constant(false),
            hotkeyManagerInitialized: .constant(true),
            hotkeyMode: .constant(.toggle),
            enableStreamingPreview: .constant(false),
            copyToClipboard: .constant(false),
            hotkeyManager: nil,
            menuBarManager: MenuBarManager(),
            startRecording: {},
            refreshDevices: {},
            openAccessibilitySettings: {},
            restartApp: {},
            revealAppInFinder: {},
            openApplicationsFolder: {}
        )
        .environmentObject(AppServices.shared)
        let size = NSSize(width: width, height: 1600)
        var root = AnyView(page.frame(width: size.width, height: size.height).appTheme(theme))
        if let language { root = AnyView(root.environment(\.locale, Locale(identifier: language))) }
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        let window = ClickWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        return (window, host)
    }

    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }

    private func enter(_ text: String, into field: NSTextField, in window: NSWindow) throws {
        XCTAssertTrue(window.makeFirstResponder(field), "The field takes keyboard focus")
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field,
                                                           userInfo: ["NSFieldEditor": editor]))
    }

    /// What a click on a switch does: flip its state and send its action to the SwiftUI binding.
    private func flip(_ control: NSSwitch) {
        control.state = control.state == .on ? .off : .on
        XCTAssertTrue(control.sendAction(control.action, to: control.target), "The switch reaches its binding")
    }

    /// A narrow page wraps the backup description, not the words on its two buttons.
    func testBackupButtonsKeepTheirWordsWholeOnANarrowPage() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", "ru", 1)
        let keys = SettingsStore.shared.primaryDictationShortcuts
        func heights(width: CGFloat) async throws -> [CGFloat] {
            let (window, host) = self.settingsPage(.dataAndDiagnostics, dictationKeys: keys, theme: .light,
                                                   width: width, language: "ru")
            defer { self.close(window) }
            try await self.settle(host) { self.element(labelled: AppLocalization.text("Import"), under: host) != nil }
            return try ["Export", "Import"].map { title in
                let button = try XCTUnwrap(self.element(labelled: AppLocalization.text(title), under: host),
                                           "\(title): \(AccessibilityTree.texts(under: host))")
                return try XCTUnwrap(button.value(forKey: "accessibilityFrame") as? NSValue).rectValue.height
            }
        }
        let wide = try await heights(width: 900)
        let narrow = try await heights(width: 480)
        XCTAssertEqual(narrow, wide)
    }

    private func element(labelled label: String, under root: NSObject) -> NSObject? {
        var pending: [NSObject] = [root]
        var visited = 0
        while let node = pending.popLast(), visited < 20_000 {
            visited += 1
            let selector = NSSelectorFromString("accessibilityLabel")
            if node.responds(to: selector), node.perform(selector)?.takeUnretainedValue() as? String == label { return node }
            let children = NSSelectorFromString("accessibilityChildren")
            if node.responds(to: children), let found = node.perform(children)?.takeUnretainedValue() as? [NSObject] {
                pending += found
            }
        }
        return nil
    }

    func testSpokenSendRevealsItsPhraseWhichTypingSavesAndItsSwitchHidesAgain() async throws {
        let settings = SettingsStore.shared
        let (enabled, phrase) = (settings.spokenSendEnabled, settings.spokenSendPhrase)
        defer {
            settings.spokenSendEnabled = enabled
            settings.spokenSendPhrase = phrase
        }
        settings.spokenSendEnabled = false
        let (window, host) = self.settingsPage(.dictation, dictationKeys: settings.primaryDictationShortcuts, theme: .light)
        defer { self.close(window) }
        try await self.settle(host, timeout: 0.6)
        // States, not views: SwiftUI keeps updating the same switch views.
        let statesOff = self.ordered(NSSwitch.self, in: host).map(\.state)
        let fieldsOff = self.editableFields(in: host)
        XCTAssertFalse(statesOff.isEmpty, "Dictation options are switches")

        // Turned on elsewhere, the option's switch follows and its phrase field appears.
        settings.spokenSendEnabled = true
        try await self.settle(host) { self.editableFields(in: host).count > fieldsOff.count }
        let fieldsOn = self.editableFields(in: host)
        XCTAssertEqual(fieldsOn.count, fieldsOff.count + 1, "Spoken Send adds one phrase field")
        let phraseField = try XCTUnwrap(fieldsOn.first { field in !fieldsOff.contains { $0 === field } })
        XCTAssertEqual(phraseField.stringValue, settings.spokenSendPhrase, "The field shows the saved phrase")
        let switchesOn = self.ordered(NSSwitch.self, in: host)
        XCTAssertEqual(switchesOn.count, statesOff.count, "The phrase and wait controls bring no other switch")
        let turnedOn = zip(statesOff, switchesOn.map(\.state)).enumerated()
            .filter { $0.element == (.off, .on) }
            .map(\.offset)
        XCTAssertEqual(turnedOn.count, 1, "Only the Spoken Send switch turned on")

        let typed = "over to you \(UUID().uuidString.prefix(4).lowercased())"
        try self.enter(typed, into: phraseField, in: window)
        try await self.settle(host) { settings.spokenSendPhrase == typed }
        XCTAssertEqual(settings.spokenSendPhrase, typed, "A typed phrase is saved")

        let spokenSend = try XCTUnwrap(turnedOn.first.map { switchesOn[$0] })
        window.makeFirstResponder(nil)
        self.flip(spokenSend)
        try await self.settle(host) { !settings.spokenSendEnabled && self.editableFields(in: host).count == fieldsOff.count }
        XCTAssertFalse(settings.spokenSendEnabled, "Its switch turns Spoken Send off")
        XCTAssertEqual(self.editableFields(in: host).count, fieldsOff.count, "The phrase field goes away with it")
    }

    func testEachDictationShortcutRowHasItsOwnAutoSendSwitch() async throws {
        let settings = SettingsStore.shared
        let key = try XCTUnwrap(settings.primaryDictationShortcuts.first, "A dictation shortcut is configured")
        let other = HotkeyShortcut(keyCode: 109, modifierFlags: []) // F10, never a default dictation key
        let style = settings.dictationPromptSelection(for: .primary)
        let autoSend = settings.autoSendEnabled(for: key)
        defer {
            settings.setAutoSendEnabled(autoSend, for: key)
            settings.setDictationPromptSelection(style, for: .primary)
        }
        // Basic, with no cleanup: the style menu of each row is titled from it.
        settings.setDictationPromptSelection(.off, for: .primary)
        settings.setAutoSendEnabled(false, for: key)

        let (oneWindow, one) = self.settingsPage(.shortcuts, dictationKeys: [key], theme: .dark)
        defer { self.close(oneWindow) }
        try await self.settle(one, timeout: 0.6)
        let (twoWindow, two) = self.settingsPage(.shortcuts, dictationKeys: [key, other], theme: .dark)
        defer { self.close(twoWindow) }
        try await self.settle(two, timeout: 0.6)
        let statesBefore = self.ordered(NSSwitch.self, in: one).map(\.state)
        XCTAssertEqual(self.ordered(NSSwitch.self, in: two).count, statesBefore.count + 1,
                       "A second dictation shortcut brings its own Auto-send switch")

        // Turned on in settings, the key's own switch follows; its click turns it off again.
        settings.setAutoSendEnabled(true, for: key)
        try await self.settle(one) { self.ordered(NSSwitch.self, in: one).map(\.state) != statesBefore }
        let switchesAfter = self.ordered(NSSwitch.self, in: one)
        let flipped = zip(statesBefore, switchesAfter.map(\.state)).enumerated()
            .filter { $0.element == (.off, .on) }
            .map(\.offset)
        XCTAssertEqual(flipped.count, 1, "Only that key's Auto-send switch follows")
        let keySwitch = try XCTUnwrap(flipped.first.map { switchesAfter[$0] })
        self.flip(keySwitch)
        try await self.settle(one) { !settings.autoSendEnabled(for: key) }
        XCTAssertFalse(settings.autoSendEnabled(for: key), "The row's switch turns Auto-send off for its key")
    }
}
