import AppKit
import AVFoundation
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
        // is the row's select button, away from the copy and report buttons on its trailing side: also the room before
        // its words, which the fill of the selected row covers. The first row is already selected, so only a click on
        // the second one changes the selection.
        let list = try XCTUnwrap(self.all(NSScrollView.self, in: host)
            .filter { $0.convert($0.bounds, to: host).minX < 40 && !$0.isHiddenOrHasHiddenAncestor }
            .max { $0.bounds.height < $1.bounds.height }, "The notes are listed in a scroll view")
        let listFrame = list.convert(list.bounds, to: host)
        XCTAssertLessThanOrEqual(listFrame.maxX, 481, "The scroll view is the list column, not the detail pane")
        guard listFrame.maxX <= 481 else { return }
        let x = listFrame.minX + 14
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

    /// The dictionary wrote the first name, and the user completes it. The same word that was recognized by itself stays as it
    /// is, and the completed name can still be recorded.
    func testANameOfTheDictionaryIsCompletedInItsPlaceAlone() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let store = TranscriptionHistoryStore.shared
        let previousSelection = store.selectedEntryID
        let spoken = "Pichitag ask Desk about another Desk.", note = UUID(), name = (spoken as NSString).range(of: "Desk")
        store.addEntry(id: note, rawText: spoken, processedText: spoken, appName: "Notes", windowTitle: "", dictionaryReplacements: [
            DictionaryHistoryReplacement(id: UUID(), entryID: UUID(), label: "Desk", heard: "dask", location: name.location, length: name.length, kind: .textRule)
        ])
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
        try host.type("Orbit Desk", into: try await host.openCorrection(of: "Desk", in: try XCTUnwrap(words(spoken), host.dump())))
        host.pressReturn()
        let corrected = "Pichitag ask Orbit Desk about another Desk."
        await host.settle(timeout: 3) { host.correctionField == nil && words(corrected) != nil }
        XCTAssertEqual(store.entries.first { $0.id == note }?.sourceTranscriptText, corrected)

        let training = self.expectation(forNotification: .openDictionaryWordTraining, object: nil)
        let record = AppLocalization.text("Record pronunciation")
        await host.settle(timeout: 3) { AccessibilityTree.element(labeled: record, under: host.view) != nil }
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(labeled: record, under: host.view), host.dump()))
        await self.fulfillment(of: [training], timeout: 5)
    }

    /// One click plays the recording from its word, and a double click corrects the word, before and after the correction.
    func testAClickOnAWordPlaysItsRecordingFromThere() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let store = TranscriptionHistoryStore.shared
        let previousSelection = store.selectedEntryID
        let spoken = "Pichitag start with queue books today please"
        let timed = UUID(), older = UUID(), silent = UUID()
        // The first recording knows when each of its words was said, a word a second. The second is from an older version.
        for (id, wordTimes) in [(timed, "0 100 100 100 100 100 100"), (older, nil)] {
            let sound = DictationAudioSnapshot(samples: PichiMeetingUIFixtures.quietSound(seconds: 8), sampleRate: 16_000, channels: 1, wordTimes: wordTimes)
            let audio = try DictationAudioHistoryStore.shared.save(snapshot: sound, entryID: id, timestamp: Date(), model: nil)
            store.addEntry(id: id, rawText: spoken, processedText: spoken, appName: "Notes", windowTitle: "", audio: audio)
        }
        store.addEntry(id: silent, rawText: spoken, processedText: spoken, appName: "Notes", windowTitle: "")
        store.selectedEntryID = timed
        defer {
            for id in [timed, older, silent] { store.deleteEntry(id: id) }
            store.selectedEntryID = previousSelection
        }
        let host = PichiMeetingUIHost(TranscriptionHistoryView(), size: NSSize(width: 1000, height: 760))
        defer { host.close() }
        func words(_ text: String) -> DictionarySelectableTextView? {
            host.descendants(DictionarySelectableTextView.self).last { $0.string == text && !$0.isSelectable && !$0.isHiddenOrHasHiddenAncestor }
        }
        await host.settle(timeout: 5) { words(spoken)?.sound != nil }
        let text = try XCTUnwrap(words(spoken), host.dump()), place = host.frameInWindow(text)
        XCTAssertNotNil(text.sound, "The recording is found")
        XCTAssertNil(host.player)

        host.click(try host.point(of: "books", in: text), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays("Pause recording") }
        XCTAssertTrue(host.playerSays("Pause recording"), "The recording plays\n\(host.dump())")
        XCTAssertTrue((3...7).contains(try XCTUnwrap(host.playerSecond)), "\(String(describing: host.playerSecond))")
        XCTAssertFalse(host.playerSays("Approximate place"))
        XCTAssertEqual(host.frameInWindow(text), place, "The player moves no word")
        XCTAssertNil(host.correctionField)
        host.click(try host.point(of: "start", in: text), throughApplication: true)
        await host.settle(timeout: 2) { (host.playerSecond ?? 9) < 3 }
        XCTAssertLessThan(try XCTUnwrap(host.playerSecond), 3)

        // Whoever corrects does not listen. The words after the corrected ones are where they were.
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.1)
        host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
        await host.settle(timeout: 2) { host.correctionField != nil }
        XCTAssertTrue(host.playerSays("Play recording"), host.dump())
        try host.type("QuickBooks", into: try XCTUnwrap(host.correctionField, host.dump()))
        host.pressReturn()
        let corrected = "Pichitag start with QuickBooks today please"
        await host.settle(timeout: 3) { host.correctionField == nil && words(corrected) != nil }
        let after = try XCTUnwrap(words(corrected), host.dump())
        host.click(try host.point(of: "please", in: after), throughApplication: true)
        await host.settle(timeout: 5) { (host.playerSecond ?? 0) >= 5 }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond, host.dump()), 5)
        XCTAssertFalse(host.playerSays("Approximate place"))
        try await host.closePlayer()

        // The final text is only read. The space bar plays it from its caret.
        let final = try XCTUnwrap(host.descendants(DictionarySelectableTextView.self).first { $0.isSelectable && !$0.isHiddenOrHasHiddenAncestor }, host.dump())
        XCTAssertTrue(host.window.makeFirstResponder(final))
        final.setSelectedRange((final.string as NSString).range(of: "today"))
        host.press(49, " ")
        await host.settle(timeout: 10) { host.playerSays("Pause recording") }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond, host.dump()), 4)
        try await host.closePlayer()

        // The button opens the player from the beginning and closes it, and says which of the two it does.
        for (label, isOpen) in [("Audio", true), ("Close audio", false)] {
            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(labeled: AppLocalization.text(label), under: host.view), host.dump()))
            await host.settle(timeout: 5) { (host.player != nil) == isOpen }
            XCTAssertEqual(host.player != nil, isOpen, "\(label)\n\(host.dump())")
        }

        // The player that a double click opens on its way goes away with it.
        _ = try await host.openCorrection(of: "today", in: after)
        XCTAssertNil(host.player)
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }

        // Another recording closes the player of this one. Without times its place is an estimate.
        host.click(try host.point(of: "today", in: after), throughApplication: true)
        await host.settle(timeout: 5) { host.player != nil }
        store.selectedEntryID = older
        await host.settle(timeout: 5) { host.player == nil && words(spoken)?.sound != nil }
        XCTAssertNil(host.player, host.dump())
        host.click(try host.point(of: "please", in: try XCTUnwrap(words(spoken), host.dump())), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays("Pause recording") }
        XCTAssertTrue(host.playerSays("Approximate place"), host.dump())
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond), 4)

        // Nothing was saved with this one: a click only chooses its word, and a double click corrects it.
        store.selectedEntryID = silent
        await host.settle(timeout: 5) { host.player == nil && words(spoken) != nil && words(spoken)?.sound == nil }
        let quiet = try XCTUnwrap(words(spoken), host.dump())
        XCTAssertNil(quiet.sound)
        host.click(try host.point(of: "today", in: quiet), throughApplication: true)
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.2)
        XCTAssertNil(host.player)
        XCTAssertNil(host.correctionField)
        let field = try await host.openCorrection(of: "today", in: quiet)
        XCTAssertEqual(field.stringValue, "today")
    }

    /// The next dictation begins while the reader listens to an old one, which it would hear.
    func testADictationPausesTheRecordingAndWordsStartNoneMeanwhile() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let store = TranscriptionHistoryStore.shared, previousSelection = store.selectedEntryID
        let spoken = "Pichitag start with queue books today please", id = UUID()
        let sound = DictationAudioSnapshot(samples: PichiMeetingUIFixtures.quietSound(seconds: 8), sampleRate: 16_000, channels: 1,
                                           wordTimes: "0 100 100 100 100 100 100")
        let audio = try DictationAudioHistoryStore.shared.save(snapshot: sound, entryID: id, timestamp: Date(), model: nil)
        store.addEntry(id: id, rawText: spoken, processedText: spoken, appName: "Notes", windowTitle: "", audio: audio)
        store.selectedEntryID = id
        defer {
            store.deleteEntry(id: id)
            store.selectedEntryID = previousSelection
        }
        let host = PichiMeetingUIHost(TranscriptionHistoryView(), size: NSSize(width: 1000, height: 760))
        defer { host.close() }
        func words() -> DictionarySelectableTextView? {
            host.descendants(DictionarySelectableTextView.self).last { $0.string == spoken && !$0.isSelectable && !$0.isHiddenOrHasHiddenAncestor }
        }
        await host.settle(timeout: 5) { words()?.sound != nil }
        let text = try XCTUnwrap(words(), host.dump()), asr = AppServices.shared.asr
        host.click(try host.point(of: "books", in: text), throughApplication: true)
        await host.settle(timeout: 10) { host.playerSays("Pause recording") }
        XCTAssertTrue(host.playerSays("Pause recording"), host.dump())

        asr.configureDictationModeSwitchForTesting(ownedLease: nil, starting: true)
        defer { asr.configureDictationModeSwitchForTesting(ownedLease: nil) }
        await host.settle(timeout: 2) { host.playerSays("Play recording") }
        XCTAssertTrue(host.playerSays("Play recording"), "The recording is paused\n\(host.dump())")
        host.click(try host.point(of: "start", in: text), throughApplication: true)
        host.press(49, " ")
        await host.settle(timeout: NSEvent.doubleClickInterval + 0.2)
        XCTAssertTrue(host.playerSays("Play recording"), host.dump())
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond), 3, "The click led nowhere")
        try await host.closePlayer()
        host.click(try host.point(of: "today", in: text), throughApplication: true)
        await host.settle(timeout: 0.5)
        XCTAssertNil(host.player, "A click opens no player either")

        // The button is pressed on purpose.
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(labeled: AppLocalization.text("Audio"), under: host.view), host.dump()))
        await host.settle(timeout: 10) { host.playerSays("Pause recording") }
        XCTAssertTrue(host.playerSays("Pause recording"), host.dump())

        asr.configureDictationModeSwitchForTesting(ownedLease: nil)
        host.click(try host.point(of: "please", in: text), throughApplication: true)
        await host.settle(timeout: 5) { (host.playerSecond ?? 0) >= 5 }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond, host.dump()), 5)
    }

    private final class PageSize: ObservableObject {
        @Published var width: CGFloat = 700
        @Published var height: CGFloat = 1000
    }

    private struct SizedPage: View {
        @ObservedObject var size: PageSize

        var body: some View {
            TranscriptionHistoryView().frame(width: self.size.width, height: self.size.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    /// The buttons above the text go under each other where a narrow window has no room for them. The player that a click
    /// opens must not be the reason, or the clicked word leaves the pointer. Nor must a scroll bar that shows only then.
    /// The player has to fit there itself, and this recording is from before words had times, so it also has to say that the
    /// place is an estimate.
    func testThePlayerFitsAndMovesNoWordAtAnyWidth() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let store = TranscriptionHistoryStore.shared
        let previousSelection = store.selectedEntryID
        let spoken = "Pichitag start with queue books today please", note = UUID()
        let sound = DictationAudioSnapshot(samples: PichiMeetingUIFixtures.quietSound(seconds: 8), sampleRate: 16_000, channels: 1)
        let audio = try DictationAudioHistoryStore.shared.save(snapshot: sound, entryID: note, timestamp: Date(), model: nil)
        store.addEntry(id: note, rawText: spoken, processedText: spoken, appName: "Notes", windowTitle: "", audio: audio)
        store.selectedEntryID = note
        defer {
            store.deleteEntry(id: note)
            store.selectedEntryID = previousSelection
        }
        let page = PageSize(), host = PichiMeetingUIHost(SizedPage(size: page), size: NSSize(width: 1120, height: 1000))
        defer { host.close() }
        func words() -> DictionarySelectableTextView? {
            host.descendants(DictionarySelectableTextView.self).last { $0.string == spoken && !$0.isSelectable && !$0.isHiddenOrHasHiddenAncestor }
        }
        func frame(_ label: String) throws -> NSRect {
            let element = AccessibilityTree.element(labeled: AppLocalization.text(label), under: try XCTUnwrap(host.player, host.dump()))
            return host.window.convertFromScreen(AccessibilityTree.frame(of: try XCTUnwrap(element, host.dump())))
        }
        await host.settle(timeout: 5) { words()?.sound != nil }
        var tops = Set<CGFloat>()
        for value in stride(from: CGFloat(610), through: 1110, by: 25) {
            (page.width, page.height) = (value, 1000)
            await host.settle(timeout: 0.1)
            // As low as the note goes without a scroll bar, so that the player brings one.
            let scroll = try XCTUnwrap(words()?.enclosingScrollView, host.dump())
            page.height -= scroll.contentView.frame.height - (try XCTUnwrap(scroll.documentView).frame.height) - 10
            host.showScrollBars()
            await host.settle(timeout: 0.1)
            let text = try XCTUnwrap(words(), host.dump()), place = host.frameInWindow(text)
            let bar = try XCTUnwrap(text.enclosingScrollView?.verticalScroller)
            XCTAssertTrue(bar.isHidden, "At a width of \(value)")
            tops.insert(place.maxY.rounded())
            host.click(try host.point(of: "today", in: text), throughApplication: true)
            await host.settle(timeout: 5) { host.playerSays("Recording position") }
            await host.settle(timeout: 0.06)
            XCTAssertEqual(host.frameInWindow(text), place, "At a width of \(value)")
            XCTAssertTrue(host.playerSays("Approximate place"), "\(value)\n\(host.dump())")
            XCTAssertGreaterThan(try frame("Recording position").width, 60, "Room to choose a place at a width of \(value)")
            XCTAssertLessThan(try frame("Close audio player").maxX, value, "At a width of \(value)")
            XCTAssertFalse(bar.isHidden, "The player brings a scroll bar at a width of \(value)")
            try await host.closePlayer()
        }
        XCTAssertGreaterThan(tops.count, 1, "The buttons change their order at some of these widths")
    }

    private func quietFile() throws -> URL {
        let folder = PichiMeetingUIFixtures.temporaryDirectory("PichiHistoryPageTests"), file = folder.appendingPathComponent("quiet.wav")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let sound = try PichiMeetingUIFixtures.quietBuffer(seconds: 2)
        try AVAudioFile(forWriting: file, settings: sound.format.settings).write(from: sound)
        return file
    }

    /// Whoever begins to correct a word before its recording is there hears nothing until the next click or its button.
    func testARecordingPausedBeforeItIsThereWaits() async throws {
        let file = try self.quietFile(), playback = HistoryInlineAudioPlayback()
        defer { playback.stop() }
        XCTAssertFalse(playback.setPaused(true), "Nothing was asked for")
        playback.start { file }
        playback.play(from: 1, isApproximate: false)
        XCTAssertTrue(playback.setPaused(true))
        XCTAssertFalse(playback.setPaused(true), "It waits already")
        for _ in 0..<500 where !playback.hasPlayer { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(playback.hasPlayer)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertEqual(playback.elapsed, 1, accuracy: 0.01, "It stands at the word")
        XCTAssertTrue(playback.setPaused(false))
        XCTAssertTrue(playback.isPlaying)
    }

    /// The beginning of a recording is known, whatever word led to its end, and so is a place chosen in the player.
    func testARecordingThatStartsOverIsNoEstimate() async throws {
        let file = try self.quietFile(), playback = HistoryInlineAudioPlayback()
        defer { playback.stop() }
        playback.start { file }
        playback.play(from: 2, isApproximate: true)
        for _ in 0..<500 where !playback.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(playback.isPlaying)
        XCTAssertTrue(playback.isApproximate)
        if playback.isPlaying { playback.togglePlayback() }
        playback.togglePlayback()
        XCTAssertTrue(playback.isPlaying)
        XCTAssertLessThan(playback.elapsed, 1)
        XCTAssertFalse(playback.isApproximate)
        playback.play(from: 1, isApproximate: true)
        XCTAssertTrue(playback.isApproximate)
        playback.setPosition(0.5)
        XCTAssertFalse(playback.isApproximate)
    }

    /// The note marks what its list is searched for, or once what led to it from the search of the whole app.
    func testWordsThatWereSearchedForAreMarkedInTheNote() async throws {
        let store = TranscriptionHistoryStore.shared, search = AppSearchService.shared
        let previousSelection = store.selectedEntryID
        let spoken = "Pichitag asks for the new budget today.", note = UUID(), other = UUID()
        store.addEntry(id: other, rawText: "Pichitag asks for nothing.", processedText: "Pichitag asks for nothing.", appName: "Notes", windowTitle: "")
        store.addEntry(id: note, rawText: spoken, processedText: spoken, appName: "Notes", windowTitle: "")
        store.selectedEntryID = note
        defer {
            for id in [note, other] { store.deleteEntry(id: id) }
            store.selectedEntryID = previousSelection
        }
        let host = PichiMeetingUIHost(TranscriptionHistoryView(), size: NSSize(width: 1000, height: 760))
        defer { host.close() }
        func marked() -> [String]? {
            let text = host.descendants(DictionarySelectableTextView.self).last { !$0.isSelectable && !$0.isHiddenOrHasHiddenAncestor }
            return text.map { text in text.searchedRanges.map { (text.string as NSString).substring(with: $0) } }
        }
        await host.settle(timeout: 5) { host.transcript(showing: spoken) != nil }
        XCTAssertEqual(marked(), [])

        // The search field is the topmost editable field of the list column.
        let field = try XCTUnwrap(host.descendants(NSTextField.self).filter { $0.isEditable && host.frameInWindow($0).minX < 200 }
            .max { host.frameInWindow($0).maxY < host.frameInWindow($1).maxY }, host.dump())
        try host.type("BUDGET", into: field)
        await host.settle(timeout: 3) { marked() == ["budget"] }
        XCTAssertEqual(marked(), ["budget"])
        XCTAssertNotNil(field.currentEditor(), "The reader goes on typing")
        try host.type("", into: field)
        await host.settle(timeout: 3) { marked() == [] }
        XCTAssertEqual(marked(), [])

        // The search of the whole app finds words that stand apart. The list, still searched for something else, shows
        // every note again to have this one, which does not take the marks away.
        try host.type("nothing", into: field)
        await host.settle(timeout: 3) { marked() == ["nothing"] }
        XCTAssertEqual(marked(), ["nothing"])
        search.query = "today asks "
        search.finish(with: AppSearchHit(kind: .history, target: .history(note), title: "", snippet: "", date: nil))
        XCTAssertEqual(search.query, "", "The results make room for the note")
        store.selectEntryFromSearch(id: note)
        await host.settle(timeout: 3) { marked() == ["asks", "today"] && field.stringValue.isEmpty }
        await host.settle(timeout: 0.3)
        XCTAssertEqual(marked(), ["asks", "today"])
        XCTAssertEqual(field.stringValue, "")
        // Another search can lead to the same note.
        search.query = "budget"
        search.finish(with: AppSearchHit(kind: .history, target: .history(note), title: "", snippet: "", date: nil))
        store.selectEntryFromSearch(id: note)
        await host.settle(timeout: 3) { marked() == ["budget"] }
        XCTAssertEqual(marked(), ["budget"])
        store.selectedEntryID = other
        await host.settle(timeout: 3) { host.transcript(showing: "Pichitag asks for nothing.") != nil }
        XCTAssertEqual(marked(), [], "Another note was not searched for")
        store.selectedEntryID = note
        await host.settle(timeout: 3) { host.transcript(showing: spoken) != nil }
        XCTAssertEqual(marked(), [], "Chosen in the list, the note marks nothing")
    }
}
