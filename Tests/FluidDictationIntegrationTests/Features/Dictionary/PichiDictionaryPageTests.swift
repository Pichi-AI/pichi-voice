import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the parent's dictionary landing page. The empty state adds the first word, the More menu runs
/// its action once its popover closes, and the page gives each row the Pichi voice commands while the
/// private profile is readable. Menus are read and performed, never opened by a test user's hand.
@MainActor
final class PichiDictionaryPageTests: XCTestCase {
    private final class Recorder {
        var added = 0
        var imported = 0
        var exported = 0
        var customWords = 0
        var recorded: [UUID] = []
        var opened: [UUID] = []
        var edited: [UUID] = []
    }

    private final class ClickWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private final class ClickHostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    }

    private static let learned = SettingsStore.CustomDictionaryEntry(triggers: ["пичи вой"], replacement: "Pichi Voice")
    private static let plain = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Ёжик")
    private var eventNumber = 0

    private func actions(_ recorder: Recorder, pichi: PichiDictionaryRowActions?) -> DictionaryHomeActions {
        DictionaryHomeActions(
            addWord: { recorder.added += 1 }, edit: { recorder.edited.append($0.id) }, delete: { _ in },
            importDictionary: { recorder.imported += 1 }, exportDictionary: { recorder.exported += 1 },
            openCustomWords: { recorder.customWords += 1 }, pichi: pichi
        )
    }

    private func pichi(_ recorder: Recorder, canRecord: Bool) -> PichiDictionaryRowActions {
        let learnedID = Self.learned.id
        return PichiDictionaryRowActions(
            audioSummary: { $0.id == learnedID ? DictionarySavedAudioSummary(count: 2, heardVariants: []) : nil },
            canRecordPronunciation: canRecord,
            recordPronunciation: { recorder.recorded.append($0.id) }, openRecordings: { recorder.opened.append($0.id) }
        )
    }

    /// An ordered-in, off-screen window: synthesized clicks reach SwiftUI buttons only there.
    private func host(_ view: some View, size: NSSize = NSSize(width: 760, height: 700), theme: AppTheme = .light) -> (NSWindow, NSView) {
        let host = ClickHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height).appTheme(theme)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ClickWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        return (window, host)
    }

    private func list(_ entries: [SettingsStore.CustomDictionaryEntry], _ actions: DictionaryHomeActions) -> some View {
        DictionaryHomeList(entries: entries, notice: nil, actions: actions, isCustomWordsPresented: .constant(false)) { EmptyView() }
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

    private func click(_ point: NSPoint, in window: NSWindow, view: NSView) throws {
        let location = view.convert(point, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        for (offset, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            self.eventNumber += 1
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: timestamp + Double(offset) * 0.05,
                windowNumber: window.windowNumber, context: nil, eventNumber: self.eventNumber, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )))
            // Let SwiftUI's gesture recognizer observe the press before the release.
            for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
    }

    /// The menu AppKit asks the hosting view for on a right click, built from the row's `.contextMenu`.
    private func contextMenu(at point: NSPoint, in window: NSWindow, host: NSView) throws -> NSMenu? {
        self.eventNumber += 1
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: host.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: self.eventNumber, clickCount: 1, pressure: 1
        ))
        return host.menu(for: event)
    }

    /// The context menu of the first word row from the top.
    private func firstRowMenu(in window: NSWindow, host: NSView) throws -> NSMenu? {
        for y in stride(from: 90.0, through: host.bounds.height - 10, by: 8) {
            if let menu = try self.contextMenu(at: NSPoint(x: 200, y: y), in: window, host: host), menu.items.count >= 3 {
                return menu
            }
        }
        return nil
    }

    private func popoverWindow(besides window: NSWindow) -> NSWindow? {
        NSApp.windows.first { $0 !== window && $0.isVisible && String(describing: type(of: $0)).contains("Popover") }
    }

    func testEmptyDictionaryHidesSearchAndItsButtonAddsTheFirstWord() async throws {
        let recorder = Recorder()
        let actions = self.actions(recorder, pichi: nil)
        let parentDefault = DictionaryHomeActions(addWord: {}, edit: { _ in }, delete: { _ in }, importDictionary: {},
                                                  exportDictionary: {}, openCustomWords: {})
        XCTAssertNil(parentDefault.pichi, "The parent's call site passes no Pichi actions and keeps its rows")
        let (window, host) = self.host(self.list([], actions), theme: .dark)
        defer { window.contentView = nil; window.close() }
        try await self.settle(host, timeout: 0.3)
        XCTAssertTrue(self.all(NSTextField.self, in: host).filter(\.isEditable).isEmpty, "An empty dictionary has nothing to search")

        // The empty state sits below the header, so this never reaches the header's Add word button.
        for y in stride(from: 260.0, through: host.bounds.height - 40, by: 6) where recorder.added == 0 {
            try self.click(NSPoint(x: host.bounds.midX, y: y), in: window, view: host)
        }
        XCTAssertEqual(recorder.added, 1, "The empty state's button adds the first word")
        XCTAssertEqual(recorder.imported + recorder.exported + recorder.customWords, 0)
    }

    /// The More button opens and closes its menu without running any of the menu's actions. The menu's
    /// items are not pressed: the test host is never the active app, and a popover window takes no first click.
    func testMoreButtonOpensAndClosesItsMenuWithoutRunningAnAction() async throws {
        let recorder = Recorder()
        let (window, host) = self.host(self.list([Self.plain], self.actions(recorder, pichi: nil)))
        defer {
            self.popoverWindow(besides: window)?.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        try await self.settle(host, timeout: 0.3)
        // The More button is the last control of the title row.
        var popover: NSWindow?
        var button = NSPoint.zero
        for x in stride(from: host.bounds.width - 24, through: host.bounds.width - 60, by: -4) where popover == nil {
            for y in [36.0, 30, 42] where popover == nil {
                button = NSPoint(x: x, y: y)
                try self.click(button, in: window, view: host)
                try await self.settle(host, timeout: 0.3) { self.popoverWindow(besides: window) != nil }
                popover = self.popoverWindow(besides: window)
            }
        }
        let menu = try XCTUnwrap(popover, "More opens its menu")
        XCTAssertGreaterThanOrEqual(menu.frame.width, 240, "The menu keeps its minimum width")
        XCTAssertNotNil(menu.contentView.flatMap { self.all(NSView.self, in: $0) }?
            .first { String(describing: type(of: $0)).contains("HostingView") }, "The menu is SwiftUI content")

        try await self.settle(host, timeout: 0.4)
        try self.click(button, in: window, view: host)
        try await self.settle(host) { !menu.isVisible }
        XCTAssertFalse(menu.isVisible, "A second press closes the menu")
        try await self.settle(host, timeout: 0.4)
        XCTAssertEqual(recorder.added + recorder.imported + recorder.exported + recorder.customWords, 0,
                       "Opening and closing the menu runs none of its actions")
    }

    func testSearchSuggestsOnlyAfterAMissAndOpensTheOriginalWordOnDemand() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let recorder = Recorder()
        let word = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Calendarium")
        let other = SettingsStore.CustomDictionaryEntry(triggers: ["first", "second", "calendariuX"], replacement: "Aquila")
        let page = self.list([word, other], self.actions(recorder, pichi: nil)).environment(\.locale, AppLocalization.locale)
        let env = ProcessInfo.processInfo.environment
        let dark = env["PICHI_DICTIONARY_SEARCH_DARK"] == "1"
        let (window, host) = self.host(page, theme: dark ? .dark : .light)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        func snapshot(_ step: String) throws {
            guard let directory = env["PICHI_DICTIONARY_SEARCH_SCREENSHOTS"] else { return }
            host.layoutSubtreeIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(step).png"), options: .atomic)
        }
        defer { window.contentView = nil; window.close() }
        let heading = AppLocalization.text("Similar words")
        let name = AppLocalization.format("%@, learned from your voice", word.replacement)
        func row() -> NSObject? { AccessibilityTree.element(labeled: name, under: host) }
        func hasHeading() -> Bool { AccessibilityTree.texts(under: host).contains(heading) }
        try await self.settle(host) { row() != nil }
        XCTAssertNotNil(row())
        XCTAssertFalse(hasHeading())
        let field = try XCTUnwrap(self.all(NSTextField.self, in: host).first(where: \.isEditable))
        func typeQuery(_ text: String) throws {
            if field.currentEditor() == nil { XCTAssertTrue(window.makeFirstResponder(field)) }
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            // A real edit already posts textDidChange. Focus the live editor
            // once and avoid sending a second synthetic notification.
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            XCTAssertEqual(editor.string, text)
        }

        try typeQuery("calendariux")
        try await self.settle(host) { row() == nil && !AccessibilityTree.controls(naming: "Aquila", under: host).isEmpty }
        try snapshot("01-trigger")
        XCTAssertFalse(AccessibilityTree.controls(naming: "Aquila", under: host).isEmpty)
        XCTAssertNil(row(), "A matching trigger suppresses the similar word")
        XCTAssertFalse(hasHeading())

        try typeQuery("calendariom")
        try await self.settle(host) { hasHeading() && row() != nil }
        try snapshot("02-similar")
        XCTAssertEqual(field.stringValue, "calendariom")
        XCTAssertTrue(hasHeading(), "The rendered page contains: \(AccessibilityTree.texts(under: host).sorted())")
        XCTAssertTrue(AccessibilityTree.controls(naming: "Aquila", under: host).isEmpty)
        XCTAssertTrue(recorder.edited.isEmpty)
        AccessibilityTree.press(try XCTUnwrap(row()))
        try await self.settle(host) { !recorder.edited.isEmpty }
        XCTAssertEqual(recorder.edited, [word.id])

        try typeQuery("zzzzzzzzzzzzzzz")
        try await self.settle(host) { self.all(NSScrollView.self, in: host).isEmpty }
        try snapshot("03-miss")
        XCTAssertNil(row())
        XCTAssertFalse(hasHeading())
        try typeQuery("DARIU")
        try await self.settle(host) { row() != nil }
        try snapshot("04-substring")
        XCTAssertNotNil(row())
        XCTAssertFalse(hasHeading())
        XCTAssertEqual(recorder.edited, [word.id])
    }

    func testDeleteConfirmationCannotRemoveARevisedWordOrOverwriteANewerList() {
        let confirmed = Self.learned, added = Self.plain
        let remove = CustomDictionaryView.removingConfirmed
        XCTAssertEqual(remove(confirmed, [added, confirmed]), [added])
        XCTAssertNil(remove(confirmed, [added]))
        XCTAssertNil(remove(confirmed, [confirmed, confirmed]))
        var edited = confirmed
        edited.replacement = "New name"
        XCTAssertNil(remove(confirmed, [added, edited]))
        edited = confirmed
        edited.triggers.append("another spelling")
        XCTAssertNil(remove(confirmed, [edited]))
        edited = confirmed
        edited.caseSensitive.toggle()
        XCTAssertNil(remove(confirmed, [edited]))
    }

    func testPichiCommandsJoinTheRowContextMenuAndRunForThatWord() async throws {
        let recorder = Recorder()
        let (window, host) = self.host(self.list([Self.learned], self.actions(recorder, pichi: self.pichi(recorder, canRecord: true))))
        defer { window.contentView = nil; window.close() }
        try await self.settle(host, timeout: 0.3)
        let menu = try XCTUnwrap(try self.firstRowMenu(in: window, host: host), "Rows offer a context menu")
        // Edit, Record pronunciation, Saved recordings, a divider, Remove: the word has saved recordings.
        XCTAssertEqual(menu.items.count, 5, "\(menu.items.map(\.title))")
        XCTAssertEqual(menu.items.map(\.isSeparatorItem), [false, false, false, true, false])
        menu.performActionForItem(at: 1)
        menu.performActionForItem(at: 2)
        try await self.settle(host, timeout: 0.5) { !recorder.opened.isEmpty }
        XCTAssertEqual(recorder.recorded, [Self.learned.id], "Record pronunciation records the row's own word")
        XCTAssertEqual(recorder.opened, [Self.learned.id], "Saved recordings opens the row's own recordings")
        XCTAssertEqual(recorder.edited, [], "Pichi commands never open the word editor")
        menu.performActionForItem(at: 0)
        try await self.settle(host, timeout: 0.5) { !recorder.edited.isEmpty }
        XCTAssertEqual(recorder.edited, [Self.learned.id], "Edit opens the word, where it is also tested")

        let blocked = Recorder()
        let (other, otherHost) = self.host(self.list([Self.plain], self.actions(blocked, pichi: self.pichi(blocked, canRecord: false))),
                                           theme: .dark)
        defer { other.contentView = nil; other.close() }
        try await self.settle(otherHost, timeout: 0.3)
        let plainMenu = try XCTUnwrap(try self.firstRowMenu(in: other, host: otherHost))
        XCTAssertEqual(plainMenu.items.count, 4, "A word without recordings offers only Record pronunciation")
        XCTAssertFalse(plainMenu.items[1].isEnabled, "Recording waits while pronunciation matching is off or the microphone is busy")
        XCTAssertTrue(plainMenu.items[0].isEnabled)
    }

    func testDictionaryPageGivesItsRowsThePichiCommands() async throws {
        let previous = SettingsStore.shared.customDictionaryEntries
        defer { SettingsStore.shared.customDictionaryEntries = previous; ASRService.invalidateDictionaryCache() }
        SettingsStore.shared.customDictionaryEntries = [Self.plain]
        let page = CustomDictionaryView(revealTarget: .constant(nil)).environmentObject(AppServices.shared)
        let (window, host) = self.host(page, size: NSSize(width: 900, height: 700))
        defer { window.contentView = nil; window.close() }
        var menu: NSMenu?
        try await self.settle(host) {
            menu = try? self.firstRowMenu(in: window, host: host)
            return menu != nil
        }
        // Edit, Record pronunciation, a divider, Remove: the readable profile adds Record to the parent's menu.
        let rowMenu = try XCTUnwrap(menu, "The page lists the saved word")
        XCTAssertEqual(rowMenu.items.count, 4, "\(rowMenu.items.map(\.title))")
        XCTAssertEqual(rowMenu.items.map(\.isSeparatorItem), [false, false, true, false])
    }

    func testOpenPageTakesAWordLearnedInAnotherAppWhenThePersonReturns() async throws {
        let previous = SettingsStore.shared.customDictionaryEntries
        defer { SettingsStore.shared.customDictionaryEntries = previous; ASRService.invalidateDictionaryCache() }
        SettingsStore.shared.customDictionaryEntries = []
        let page = CustomDictionaryView(revealTarget: .constant(nil)).environmentObject(AppServices.shared)
        let (window, host) = self.host(page, size: NSSize(width: 900, height: 700))
        defer { window.contentView = nil; window.close() }
        try await self.settle(host, timeout: 0.3)
        XCTAssertNil(try self.firstRowMenu(in: window, host: host), "The page starts without words")

        // Learning from a correction saves without a vocabulary notice, while the page stays open behind.
        SettingsStore.shared.customDictionaryEntries = [Self.learned]
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        var menu: NSMenu?
        try await self.settle(host) {
            menu = try? self.firstRowMenu(in: window, host: host)
            return menu != nil
        }
        XCTAssertNotNil(menu, "The next edit would save the page's old list over the learned word")
    }
}
