import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the dictation history page over the shared history store. One transcript stays selected while the
/// search narrows the list, and a click on another row moves the selection; the selected row sits on a
/// palette surface. Clicks wait out the double-click interval, because a double click copies the text.
@MainActor
final class PichiHistoryPageTests: XCTestCase {
    private final class ClickWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private final class ClickHostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    }

    private var eventNumber = 0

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

    private func click(_ point: NSPoint, in window: NSWindow, host: NSView) throws {
        let location = host.convert(point, to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        for (offset, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            self.eventNumber += 1
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: timestamp + Double(offset) * 0.05,
                windowNumber: window.windowNumber, context: nil, eventNumber: self.eventNumber, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )))
            for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
    }

    private func enter(_ text: String, into field: NSTextField, in window: NSWindow) throws {
        XCTAssertTrue(window.makeFirstResponder(field), "The field takes keyboard focus")
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field,
                                                           userInfo: ["NSFieldEditor": editor]))
    }

    func testARowSaysInWordsHowLongAgoItsNoteWasMade() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let store = TranscriptionHistoryStore.shared
        let tag = "pichi" + String(UUID().uuidString.prefix(8)).lowercased()
        let previousSelection = store.selectedEntryID
        let note = UUID()
        store.addEntry(id: note, timestamp: Date().addingTimeInterval(-18 * 60 - 5), rawText: tag, processedText: tag, appName: "Notes", windowTitle: "")
        defer {
            store.deleteEntry(id: note)
            store.selectedEntryID = previousSelection
        }
        for (language, expected) in [("ru", "18 минут назад"), ("en", "18 minutes ago")] {
            let page = TranscriptionHistoryView().environment(\.locale, Locale(identifier: language))
            let host = ClickHostingView(rootView: AnyView(page.frame(width: 900, height: 640).appTheme(.light)))
            host.frame = NSRect(x: 0, y: 0, width: 900, height: 640)
            let window = ClickWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 900, height: 640),
                                     styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer {
                window.contentView = nil
                window.close()
            }
            // A row may be one element or a few, depending on the system.
            func says(_ words: String) -> Bool { AccessibilityTree.texts(under: host).contains { $0.contains(words) } }
            try await self.settle(host, timeout: 4) { says(tag) && says(expected) }
            XCTAssertTrue(says(tag), "\(language): the note is not in the list")
            XCTAssertTrue(says(expected), "\(language): the row does not say \(expected)\n\(AccessibilityTree.texts(under: host).filter { $0.contains(tag) })")
        }
    }

    func testSearchKeepsTheFirstMatchSelectedAndAClickSelectsAnotherRow() async throws {
        let store = TranscriptionHistoryStore.shared
        let tag = "pichi" + String(UUID().uuidString.prefix(8)).lowercased()
        let previousSelection = store.selectedEntryID
        let older = UUID()
        let newer = UUID()
        store.addEntry(id: older, rawText: "\(tag) older note", processedText: "\(tag) older note", appName: "Notes", windowTitle: "")
        store.addEntry(id: newer, rawText: "\(tag) newer note", processedText: "\(tag) newer note", appName: "Notes", windowTitle: "")
        defer {
            store.deleteEntry(id: older)
            store.deleteEntry(id: newer)
            store.selectedEntryID = previousSelection
        }
        XCTAssertEqual(store.search(query: tag).map(\.id), [newer, older], "Both notes are stored, newest first")

        let size = NSSize(width: 900, height: 640)
        let host = ClickHostingView(rootView: AnyView(TranscriptionHistoryView().frame(width: size.width, height: size.height).appTheme(.dark)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ClickWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }
        try await self.settle(host, timeout: 0.5)

        // The search field is the topmost editable field of the list column.
        let search = try XCTUnwrap(self.all(NSTextField.self, in: host)
            .filter { $0.isEditable && $0.convert($0.bounds, to: host).minX < 200 }
            .min { $0.convert($0.bounds, to: host).minY < $1.convert($1.bounds, to: host).minY }, "The list has a search field")
        try self.enter(tag, into: search, in: window)
        try await self.settle(host) { store.selectedEntryID == newer }
        XCTAssertEqual(store.selectedEntryID, newer, "The newest matching note is selected")

        // Only the list column is clicked: its scroll view starts at the window's leading edge, while the detail
        // pane, whose buttons open the issue page and copy text, starts right of it. Inside a row the leading edge
        // is the row's select button, away from the copy and report buttons on its trailing side. The first row is
        // already selected, so only a click on the second one changes the selection.
        let list = try XCTUnwrap(self.all(NSScrollView.self, in: host)
            .filter { $0.convert($0.bounds, to: host).minX < 40 && !$0.isHiddenOrHasHiddenAncestor }
            .max { $0.bounds.height < $1.bounds.height }, "The notes are listed in a scroll view")
        let listFrame = list.convert(list.bounds, to: host)
        XCTAssertLessThanOrEqual(listFrame.maxX, 481, "The scroll view is the list column, not the detail pane")
        guard listFrame.maxX <= 481 else { return }
        let x = listFrame.minX + 40
        for offset in stride(from: 20.0, to: min(listFrame.height - 10, 400), by: 20) where store.selectedEntryID != older {
            let y = host.isFlipped ? listFrame.minY + offset : listFrame.maxY - offset
            try self.click(NSPoint(x: x, y: y), in: window, host: host)
            try await self.settle(host, timeout: NSEvent.doubleClickInterval + 0.15) { store.selectedEntryID == older }
        }
        XCTAssertEqual(store.selectedEntryID, older, "A click selects the second note; list at \(listFrame)")
        XCTAssertEqual(store.search(query: tag).map(\.id), [newer, older], "Selecting changes neither note nor their order")
    }

    /// The history keeps its own way of saving behind the editor it shares with meetings and file transcripts.
    func testAClickOnAWordCorrectsTheStoredNote() async throws {
        let store = TranscriptionHistoryStore.shared
        let previousSelection = store.selectedEntryID
        let spoken = "Pichitag start with queue books today.", note = UUID()
        store.addEntry(id: note, rawText: spoken, processedText: spoken, appName: "Notes", windowTitle: "")
        store.selectedEntryID = note
        defer {
            store.deleteEntry(id: note)
            store.selectedEntryID = previousSelection
        }
        let host = PichiMeetingUIHost(TranscriptionHistoryView(), size: NSSize(width: 1000, height: 760))
        defer { host.close() }
        func words(_ text: String) -> DictionarySelectableTextView? {
            host.descendants(DictionarySelectableTextView.self).last { $0.string == text && !$0.isSelectable && !$0.isHiddenOrHasHiddenAncestor }
        }
        await host.settle(timeout: 4) { words(spoken) != nil }
        let text = try XCTUnwrap(words(spoken), host.dump())

        _ = try await host.openCorrection(of: "today", in: text)
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }
        XCTAssertEqual(store.entries.first { $0.id == note }?.sourceTranscriptText, spoken, "Escape stores nothing")

        host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
        await host.settle(timeout: 2) { host.correctionField != nil }
        let field = try XCTUnwrap(host.correctionField, host.dump())
        XCTAssertEqual(field.stringValue, "queue books")
        try host.type("QuickBooks", into: field)
        host.pressReturn()
        let corrected = "Pichitag start with QuickBooks today."
        await host.settle(timeout: 3) { host.correctionField == nil && words(corrected) != nil }
        XCTAssertEqual(store.entries.first { $0.id == note }?.sourceTranscriptText, corrected)
        XCTAssertNotNil(words(corrected), "The page shows what is stored\n\(host.dump())")
    }
}
