import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: two settings rows that Pichi restyled. Spoken Send reveals its phrase and wait controls, and
/// a typed phrase is saved; each dictation shortcut row carries its own cleanup style and Auto-send
/// switch. Switches are drawn by the app, so they are read and pressed the way an assistive app does;
/// no menu is opened.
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

    private func settingsPage(_ section: SettingsSection, dictationKeys: [HotkeyShortcut], theme: AppTheme, width: CGFloat = 900,
                              accessibilityEnabled: Bool = true, output: AudioDevice.Device? = nil,
                              language: String? = nil, refreshDevices: (() -> Void)? = nil) -> (NSWindow, NSView)
    {
        let settings = SettingsStore.shared
        let page = SettingsView(
            selectedSection: section,
            searchResults: [],
            searchScrollRequest: 0,
            meetingSettingsEditor: { AnyView(EmptyView()) },
            microphonePreferenceCoordinator: AppServices.shared.microphonePreferenceCoordinator,
            appear: .constant(true),
            visualizerNoiseThreshold: .constant(settings.visualizerNoiseThreshold),
            selectedInputUID: .constant(""),
            selectedOutputUID: .constant(output?.uid ?? ""),
            inputDevices: .constant([]),
            outputDevices: .constant(output.map { [$0] } ?? []),
            accessibilityEnabled: .constant(accessibilityEnabled),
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
            hotkeyMode: .constant(.toggle),
            enableStreamingPreview: .constant(false),
            copyToClipboard: .constant(false),
            hotkeyManager: nil,
            menuBarManager: MenuBarManager(),
            startRecording: {},
            refreshDevices: refreshDevices ?? {},
            openAccessibilitySettings: {},
            restartApp: {},
            revealAppInFinder: {},
            openApplicationsFolder: {}
        )
        .environmentObject(AppServices.shared)
        let size = NSSize(width: width, height: 1600)
        let locale = language.map { Locale(identifier: $0) } ?? AppLocalization.locale
        let host = NSHostingView(rootView: AnyView(page.frame(width: size.width, height: size.height)
                .environment(\.locale, locale).appTheme(theme)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ClickWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        if refreshDevices == nil { window.makeKeyAndOrderFront(nil) } else { window.orderBack(nil) }
        return (window, host)
    }

    func testAudioPageRequestsItsDevicesOnceAfterStartup() async throws {
        var requests = 0
        let (window, host) = self.settingsPage(.audio, dictationKeys: [], theme: .light, refreshDevices: { requests += 1 })
        defer { self.close(window) }
        try await self.settle(host, timeout: 6) { requests > 0 }
        XCTAssertEqual(requests, 1)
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

    private func switchStates(in host: NSView) -> [Bool] {
        AccessibilityTree.switches(under: host).map(AccessibilityTree.isOn)
    }

    /// The places of the switches that were off before and are on now.
    private func turnedOn(since before: [Bool], in host: NSView) -> [Int] {
        zip(before, self.switchStates(in: host)).enumerated().filter { !$0.element.0 && $0.element.1 }.map(\.offset)
    }

    /// In the Settings window a page has 664 points. The Russian words of a button have to fit there too, and every
    /// control ends at the right edge of its row.
    func testControlsShowTheirWordsWholeAndEndAtTheRight() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        try await PichiInterfaceLanguageOverride.run(.russian) {
            let button = AppLocalization.text("Open Accessibility Settings"), menu = AppLocalization.text("Output device")
            var wholeButton: CGFloat?, oneLine: CGFloat?
            // The first page has room to spare, so the words are whole there.
            for (width, name) in [(1200, "Speakers"), (664, "MacBook Pro Speakers (по умолчанию)")] as [(CGFloat, String)] {
                let (accessWindow, access) = self.settingsPage(.shortcuts, dictationKeys: [], theme: .light, width: width, accessibilityEnabled: false)
                defer { self.close(accessWindow) }
                try await self.settle(access) { !AccessibilityTree.elements(labelled: button, under: access).isEmpty }
                let buttonFrame = AccessibilityTree.frame(of: try XCTUnwrap(AccessibilityTree.elements(labelled: button, under: access).first))
                XCTAssertEqual(buttonFrame.width, wholeButton ?? buttonFrame.width, accuracy: 0.5, "The words of the button are cut at \(width)")
                wholeButton = wholeButton ?? buttonFrame.width

                let speakers = AudioDevice.Device(id: 0, uid: "test-speakers", name: name, hasInput: false, hasOutput: true)
                let (audioWindow, audio) = self.settingsPage(.audio, dictationKeys: [], theme: .light, width: width, output: speakers)
                defer { self.close(audioWindow) }
                try await self.settle(audio) { !AccessibilityTree.elements(labelled: menu, under: audio).isEmpty }
                let menuFrame = AccessibilityTree.frame(of: try XCTUnwrap(AccessibilityTree.elements(labelled: menu, under: audio).first))
                XCTAssertGreaterThan(menuFrame.width, 40)
                XCTAssertEqual(menuFrame.height, oneLine ?? menuFrame.height, accuracy: 0.5, "The name of the Mac's own speakers takes two lines")
                oneLine = oneLine ?? menuFrame.height
                XCTAssertEqual(menuFrame.maxX, buttonFrame.maxX, accuracy: 1, "The menu does not end at the right edge at \(width)")
            }
        }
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
        PichiHostedAccessibility.turnOn(for: self)
        let settings = SettingsStore.shared
        let (enabled, phrase) = (settings.spokenSendEnabled, settings.spokenSendPhrase)
        defer {
            settings.spokenSendEnabled = enabled
            settings.spokenSendPhrase = phrase
        }
        settings.spokenSendEnabled = false
        let (window, host) = self.settingsPage(.shortcuts, dictationKeys: settings.primaryDictationShortcuts, theme: .light)
        defer { self.close(window) }
        try await self.settle(host, timeout: 0.6)
        let statesOff = self.switchStates(in: host)
        let fieldsOff = self.editableFields(in: host)
        XCTAssertFalse(statesOff.isEmpty, "The options of the page are switches")

        // Turned on elsewhere, the option's switch follows and its phrase field appears.
        settings.spokenSendEnabled = true
        try await self.settle(host) { self.editableFields(in: host).count > fieldsOff.count }
        let fieldsOn = self.editableFields(in: host)
        XCTAssertEqual(fieldsOn.count, fieldsOff.count + 1, "Spoken Send adds one phrase field")
        let phraseField = try XCTUnwrap(fieldsOn.first { field in !fieldsOff.contains { $0 === field } })
        XCTAssertEqual(phraseField.stringValue, settings.spokenSendPhrase, "The field shows the saved phrase")
        let switchesOn = AccessibilityTree.switches(under: host)
        XCTAssertEqual(switchesOn.count, statesOff.count, "The phrase and wait controls bring no other switch")
        let turnedOn = self.turnedOn(since: statesOff, in: host)
        XCTAssertEqual(turnedOn.count, 1, "Only the Spoken Send switch turned on")

        let typed = "over to you \(UUID().uuidString.prefix(4).lowercased())"
        try self.enter(typed, into: phraseField, in: window)
        try await self.settle(host) { settings.spokenSendPhrase == typed }
        XCTAssertEqual(settings.spokenSendPhrase, typed, "A typed phrase is saved")

        let spokenSend = try XCTUnwrap(turnedOn.first.map { switchesOn[$0] })
        window.makeFirstResponder(nil)
        AccessibilityTree.press(spokenSend)
        try await self.settle(host) { !settings.spokenSendEnabled && self.editableFields(in: host).count == fieldsOff.count }
        XCTAssertFalse(settings.spokenSendEnabled, "Its switch turns Spoken Send off")
        XCTAssertEqual(self.editableFields(in: host).count, fieldsOff.count, "The phrase field goes away with it")
    }

    func testEachDictationShortcutRowHasItsOwnAutoSendSwitch() async throws {
        PichiHostedAccessibility.turnOn(for: self)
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
        let statesBefore = self.switchStates(in: one)
        XCTAssertFalse(statesBefore.isEmpty, "Shortcut rows have switches")
        XCTAssertEqual(self.switchStates(in: two).count, statesBefore.count + 1,
                       "A second dictation shortcut brings its own Auto-send switch")

        // Turned on in settings, the key's own switch follows; its click turns it off again.
        settings.setAutoSendEnabled(true, for: key)
        try await self.settle(one) { self.switchStates(in: one) != statesBefore }
        let flipped = self.turnedOn(since: statesBefore, in: one)
        XCTAssertEqual(flipped.count, 1, "Only that key's Auto-send switch follows")
        let keySwitch = try XCTUnwrap(flipped.first.map { AccessibilityTree.switches(under: one)[$0] })
        AccessibilityTree.press(keySwitch)
        try await self.settle(one) { !settings.autoSendEnabled(for: key) }
        XCTAssertFalse(settings.autoSendEnabled(for: key), "The row's switch turns Auto-send off for its key")
    }
}
