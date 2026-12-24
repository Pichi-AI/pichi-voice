import AppKit
import AVFoundation
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the parent's file transcription page over the shared history store. Search, rename, the
/// delete-all confirmation, a dropped file, a revealed transcript with speakers and its export menu
/// are driven through the hosted page, never by calling its private state.
@MainActor
final class PichiFileTranscriptionPageTests: XCTestCase {
    private final class ClickWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private final class ClickHostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    }

    private final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    /// A file dragged from Finder: one file URL on a private pasteboard.
    private final class FileDrag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingLocation: NSPoint
        weak var draggingDestinationWindow: NSWindow?
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1

        init(url: URL, location: NSPoint, window: NSWindow) {
            self.draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("ai.pichi.tests.drop.\(UUID().uuidString)"))
            self.draggingPasteboard.clearContents()
            self.draggingPasteboard.writeObjects([url as NSURL])
            self.draggingLocation = location
            self.draggingDestinationWindow = window
        }

        var draggingSourceOperationMask: NSDragOperation { [.copy, .generic, .link] }
        var draggedImageLocation: NSPoint { self.draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to _: NSPoint) {}
        func resetSpringLoading() {}

        func enumerateDraggingItems(
            options _: NSDraggingItemEnumerationOptions = [], for _: NSView?, classes classArray: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
            using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {
            var stop: ObjCBool = false
            for (index, object) in (self.draggingPasteboard.readObjects(forClasses: classArray, options: searchOptions) ?? []).enumerated() {
                guard let writer = object as? NSPasteboardWriting else { continue }
                block(NSDraggingItem(pasteboardWriter: writer), index, &stop)
                if stop.boolValue { break }
            }
        }
    }

    private var eventNumber = 0
    /// Resolved on each use, as the page resolves it when it is built. XCTest creates every test case before
    /// the run, and a profile transition in an earlier class empties the per-profile object cache, so a store
    /// kept from that moment can be another instance than the one the page shows.
    private var store: FileTranscriptionHistoryStore { FileTranscriptionHistoryStore.shared }
    private let tag = String(UUID().uuidString.prefix(8)).lowercased()

    // MARK: - Hosting

    /// A titled window, so alerts and sheets attach to it as sheets, ordered in off screen.
    private func host(_ view: some View, size: NSSize = NSSize(width: 900, height: 700), theme: AppTheme = .light) -> (NSWindow, NSView) {
        let page = view.frame(width: size.width, height: size.height).appTheme(theme)
        // Without it the page speaks the language that an earlier run left for this test program.
        let host = ClickHostingView(rootView: AnyView(page.environment(\.locale, AppLocalization.locale)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = ClickWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        return (window, host)
    }

    private func close(_ window: NSWindow) {
        if let sheet = window.attachedSheet { _ = try? self.press(53, "\u{1b}", in: sheet) }
        window.contentView = nil
        window.close()
    }

    /// Lays the view out until the condition holds. A wait for a condition returns as soon as it holds, so its
    /// timeout only matters on a slow or busy machine, where SwiftUI can take seconds to render a change.
    private func settle(_ view: NSView, timeout: TimeInterval = 10, until condition: () -> Bool = { false }) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A SwiftUI alert run as an app-modal panel would block the test; stop such a session instead.
    private func modalGuard() -> Timer {
        let timer = Timer(timeInterval: 3, repeats: true) { _ in
            MainActor.assumeIsolated { if NSApp.modalWindow != nil { NSApp.abortModal() } }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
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

    private func frame(of view: NSView, in host: NSView) -> CGRect {
        view.convert(view.bounds, to: host)
    }

    /// Row and toolbar menus of the page that is on screen; the library slides left while a transcript is open,
    /// and a lazy list may keep a removed row's views hidden for reuse.
    private func visibleMenus(in host: NSView) -> [NSPopUpButton] {
        self.all(NSPopUpButton.self, in: host)
            .filter { !$0.isHiddenOrHasHiddenAncestor && $0.alphaValue > 0 && self.frame(of: $0, in: host).minX >= 0 }
            .sorted { self.frame(of: $0, in: host).minY < self.frame(of: $1, in: host).minY }
    }

    /// A transcript text as the page shows it, ready to be corrected. The library keeps its hidden rows left of the page.
    private func shownText(_ value: String, in host: NSView) -> NSView? {
        self.all(DictionarySelectableTextView.self, in: host)
            .first { $0.string == value && !$0.isHiddenOrHasHiddenAncestor && self.frame(of: $0, in: host).minX >= 0 }
    }

    private func menuDump(_ host: NSView) -> String {
        self.all(NSPopUpButton.self, in: host).map {
            "\(self.frame(of: $0, in: host)) hidden=\($0.isHiddenOrHasHiddenAncestor) alpha=\($0.alphaValue)"
        }.joined(separator: "; ")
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

    /// The menu AppKit asks the hosting view for on a right click, built from the row's `.contextMenu`.
    private func contextMenu(at point: NSPoint, in window: NSWindow, host: NSView) throws -> NSMenu {
        self.eventNumber += 1
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: host.convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: self.eventNumber, clickCount: 1, pressure: 1
        ))
        return try XCTUnwrap(host.menu(for: event), "No context menu at \(point)")
    }

    @discardableResult
    private func press(_ keyCode: UInt16, _ characters: String, in window: NSWindow) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ))
        if window.performKeyEquivalent(with: event) { return true }
        window.sendEvent(event)
        return false
    }

    private func enter(_ text: String, into field: NSTextField, in window: NSWindow) throws {
        XCTAssertTrue(window.makeFirstResponder(field), "The field takes keyboard focus")
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        // As ParticipantInputContrastTests does: SwiftUI's field takes an edit through its delegate.
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field,
                                                           userInfo: ["NSFieldEditor": editor]))
    }

    /// What the page opened over itself: an alert, which is a sheet, or a pop-up of the app, which is a window of its own.
    private func opened(over window: NSWindow) -> NSWindow? {
        window.attachedSheet ?? window.childWindows?.last
    }

    private func waitForSheet(on window: NSWindow, host: NSView, present: Bool = true) async throws -> NSWindow? {
        try await self.settle(host) { (window.attachedSheet != nil) == present }
        return window.attachedSheet
    }

    /// The number of visible menus once it has held still for half a second: a busy machine lays rows out one by one.
    private func steadyMenuCount(in host: NSView, timeout: TimeInterval = 5) async throws -> Int {
        var count = self.visibleMenus(in: host).count
        var since = Date()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, Date().timeIntervalSince(since) < 0.5 {
            try await self.settle(host, timeout: 0.05)
            let now = self.visibleMenus(in: host).count
            if now != count { count = now; since = Date() }
        }
        return count
    }

    /// A form focuses a field when it appears; typing before that lets the focus change land mid-edit.
    private func awaitInitialFocus(in sheet: NSWindow) async throws {
        guard let content = sheet.contentView else { return }
        try await self.settle(content, timeout: 3) { sheet.firstResponder is NSTextView }
    }

    /// Presses a key on the sheet or pop-up until it closes. SwiftUI enables the default button only once it has rendered
    /// the edit, which a busy machine can delay past the first press.
    private func dismiss(_ sheet: NSWindow, on window: NSWindow, host: NSView, keyCode: UInt16, characters: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while self.opened(over: window) === sheet, Date() < deadline {
            if let content = sheet.contentView { try await self.settle(content, timeout: 0.1) }
            try self.press(keyCode, characters, in: sheet)
            try await self.settle(host, timeout: 0.5) { self.opened(over: window) !== sheet }
        }
    }

    /// SwiftUI's `.onDrop` target view; a click on the zone itself would open a file panel.
    private func dropZones(in host: NSView) -> [NSView] {
        self.all(NSView.self, in: host).filter { String(describing: type(of: $0)).contains("DraggingDestination") }
    }

    private func editableFields(in window: NSWindow) -> [NSTextField] {
        guard let content = window.contentView else { return [] }
        return self.all(NSTextField.self, in: content).filter(\.isEditable)
    }

    private func buttonDump(_ window: NSWindow) -> String {
        guard let content = window.contentView else { return "no content" }
        return self.all(NSButton.self, in: content).map { "\(type(of: $0)) key=\($0.keyEquivalent.debugDescription)" }.joined(separator: ", ")
    }

    // MARK: - Entries

    private func addEntry(_ name: String, text: String, speakers: [SpeakerTranscriptSegment] = []) -> TranscriptionResult {
        let result = TranscriptionResult(text: text, confidence: 0.9, duration: 65, processingTime: 1,
                                         fileName: "pichi-\(self.tag)-\(name).wav", speakerSegments: speakers)
        self.store.addEntry(result)
        return result
    }

    private func entry(_ id: UUID) -> FileTranscriptionEntry? {
        self.store.entries.first { $0.id == id }
    }

    private func withLanguage(_ language: PichiInterfaceLanguage, _ body: () throws -> Void) rethrows {
        let original = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let original { setenv("PICHI_INTERFACE_LANGUAGE", original, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
        try body()
    }

    // MARK: - Library page

    func testSearchRenameAndDeleteAllConfirmationOnTheLibraryPage() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let previousSelection = self.store.selectedEntryID
        let interview = self.addEntry("interview", text: "Alpha words in the interview.")
        let lecture = self.addEntry("lecture", text: "Beta words in the lecture.")
        defer {
            self.store.deleteEntry(id: interview.id)
            self.store.deleteEntry(id: lecture.id)
            self.store.selectedEntryID = previousSelection
        }
        let guardTimer = self.modalGuard()
        defer { guardTimer.invalidate() }
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let service = FileTranscriptionService(asrService: asr)
        let (window, host) = self.host(FileTranscriptionView(asrService: asr, transcriptionService: service))
        defer { self.close(window) }
        try await self.settle(host) { self.visibleMenus(in: host).count >= 2 }
        let total = try await self.steadyMenuCount(in: host)
        XCTAssertGreaterThanOrEqual(total, 2, "Both transcripts are listed: \(self.menuDump(host))")

        // Search narrows the library to the matching transcript.
        let search = try XCTUnwrap(self.all(NSTextField.self, in: host).first(where: \.isEditable), "The library has a search field")
        try self.enter("\(self.tag)-interview", into: search, in: window)
        try await self.settle(host) { self.visibleMenus(in: host).count == 1 }
        XCTAssertEqual(self.visibleMenus(in: host).count, 1, "Only the matching transcript stays listed: \(self.menuDump(host))")

        // Renaming from the row's context menu saves the new title for that transcript only.
        let row = self.frame(of: try XCTUnwrap(self.visibleMenus(in: host).first), in: host)
        let menu = try self.contextMenu(at: NSPoint(x: 200, y: row.midY), in: window, host: host)
        XCTAssertGreaterThanOrEqual(menu.items.count, 4, "Rename, copy, export and delete")
        menu.performActionForItem(at: 0)
        let renameAlert = try await self.waitForSheet(on: window, host: host)
        let alert = try XCTUnwrap(renameAlert, "Rename asks for the new title in an alert")
        let titleField = try XCTUnwrap(self.editableFields(in: alert).first, "The rename alert has a title field")
        let newTitle = "Renamed \(self.tag)"
        try self.enter(newTitle, into: titleField, in: alert)
        try await self.settle(host, timeout: 0.2)
        let confirm = try XCTUnwrap(self.all(NSButton.self, in: try XCTUnwrap(alert.contentView)).first { $0.keyEquivalent == "\r" },
                                    "The alert has a default button: \(self.buttonDump(alert))")
        confirm.performClick(nil)
        try await self.settle(host) { self.entry(interview.id)?.displayTitle == newTitle && window.attachedSheet == nil }
        XCTAssertEqual(self.entry(interview.id)?.displayTitle, newTitle)
        XCTAssertEqual(self.entry(lecture.id)?.displayTitle, lecture.fileName, "The other transcript keeps its name")
        XCTAssertNil(window.attachedSheet)

        // The field shows the title again the next time. It used to open empty.
        try self.contextMenu(at: NSPoint(x: 200, y: row.midY), in: window, host: host).performActionForItem(at: 0)
        let nextAlert = try await self.waitForSheet(on: window, host: host)
        let secondAlert = try XCTUnwrap(nextAlert, "Rename asks again")
        XCTAssertEqual(try XCTUnwrap(self.editableFields(in: secondAlert).first).stringValue, newTitle)
        try XCTUnwrap(self.all(NSButton.self, in: try XCTUnwrap(secondAlert.contentView)).first { $0.keyEquivalent == "\u{1b}" },
                      "The alert can be cancelled: \(self.buttonDump(secondAlert))").performClick(nil)
        _ = try await self.waitForSheet(on: window, host: host, present: false)

        // The clear button beside the narrowed field lists every transcript again.
        let narrowed = self.frame(of: search, in: host)
        for x in stride(from: narrowed.maxX + 2, through: narrowed.maxX + 40, by: 3) where self.visibleMenus(in: host).count != total {
            try self.click(NSPoint(x: x, y: narrowed.midY), in: window, host: host)
            try await self.settle(host, timeout: 0.3) { self.visibleMenus(in: host).count == total }
        }
        XCTAssertEqual(self.visibleMenus(in: host).count, total, "Clearing the search lists every transcript")
        XCTAssertEqual(search.stringValue, "", "The clear button empties the search")

        // Delete all asks first; cancelling keeps every transcript.
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.elements(labelled: AppLocalization.text("Delete all"), under: host).first,
                                              "The library offers to delete every transcript"))
        let confirmation = try await self.waitForSheet(on: window, host: host)
        let deleteAll = try XCTUnwrap(confirmation, "Delete all asks for confirmation")
        let cancel = try XCTUnwrap(self.all(NSButton.self, in: try XCTUnwrap(deleteAll.contentView)).first { $0.keyEquivalent == "\u{1b}" },
                                   "The confirmation can be cancelled: \(self.buttonDump(deleteAll))")
        cancel.performClick(nil)
        _ = try await self.waitForSheet(on: window, host: host, present: false)
        XCTAssertNil(window.attachedSheet)
        XCTAssertNotNil(self.entry(interview.id), "Cancelling keeps the transcripts")
        XCTAssertNotNil(self.entry(lecture.id))
    }

    func testDroppedAudioFileReplacesTheDropZone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pichi-drop-\(self.tag)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("voice-note.wav")
        try Data().write(to: file)

        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let service = FileTranscriptionService(asrService: asr)
        service.error = "Earlier failure \(self.tag)"
        let (window, host) = self.host(FileTranscriptionView(asrService: asr, transcriptionService: service), theme: .dark)
        defer { self.close(window) }
        try await self.settle(host) { !self.dropZones(in: host).isEmpty }
        let zonesBefore = self.dropZones(in: host).count
        let zone = try XCTUnwrap(self.dropZones(in: host).last, "The empty page offers a drop zone")
        let drag = FileDrag(url: file, location: zone.convert(NSPoint(x: zone.bounds.midX, y: zone.bounds.midY), to: nil), window: window)
        defer { drag.draggingPasteboard.releaseGlobally() }
        let destination = zone as NSDraggingDestination
        let entered = destination.draggingEntered?(drag) ?? []
        _ = destination.draggingUpdated?(drag)
        XCTAssertNotEqual(entered, [], "The page accepts a dragged file")
        XCTAssertTrue(destination.prepareForDragOperation?(drag) ?? true)
        XCTAssertTrue(destination.performDragOperation?(drag) ?? false, "The page takes the dropped file")
        destination.concludeDragOperation?(drag)
        try await self.settle(host) { service.error == nil && self.dropZones(in: host).count < zonesBefore }
        XCTAssertNil(service.error, "A dropped file starts over from a clean state")
        XCTAssertLessThan(self.dropZones(in: host).count, zonesBefore, "The selected file replaces the drop zone")
    }

    // MARK: - Transcript page

    func testRevealOpensTheTranscriptWithItsSpeakersExportFormatsAndNameEditor() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let previousSelection = self.store.selectedEntryID
        let meeting = self.addEntry("meeting", text: "Hello there. Hi.", speakers: [
            SpeakerTranscriptSegment(speaker: "Speaker 1", startSeconds: 0, endSeconds: 2, text: "Hello there."),
            SpeakerTranscriptSegment(speaker: "Speaker 2", startSeconds: 2, endSeconds: 3, text: "Hi."),
        ])
        defer {
            self.store.deleteEntry(id: meeting.id)
            self.store.selectedEntryID = previousSelection
        }
        let guardTimer = self.modalGuard()
        defer { guardTimer.invalidate() }
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let service = FileTranscriptionService(asrService: asr)
        service.error = "Synthetic failure \(self.tag)"
        let reveal = Box<AppSearchHit.Target?>(.transcript(meeting.id))
        let binding = Binding(get: { reveal.value }, set: { reveal.value = $0 })
        let (window, host) = self.host(FileTranscriptionView(asrService: asr, transcriptionService: service, revealTarget: binding),
                                       theme: .dark)
        defer { self.close(window) }

        // A search hit opens its transcript once and clears the request. The library slides away and its rows take
        // their menus with them. SwiftUI draws the transcript's own menus, so those are found by name instead.
        let firstSegment = "Hello there."
        try await self.settle(host) {
            reveal.value == nil && self.visibleMenus(in: host).isEmpty && self.shownText(firstSegment, in: host) != nil
        }
        XCTAssertNil(reveal.value, "The reveal request is consumed")
        XCTAssertEqual(self.store.selectedEntryID, meeting.id, "The revealed transcript is the selected one")
        XCTAssertNotNil(service.error, "Opening a transcript keeps the failed upload's error for its header action")
        XCTAssertTrue(self.visibleMenus(in: host).isEmpty, "The transcript page replaces the library rows: \(self.menuDump(host))")
        XCTAssertEqual(AccessibilityTree.elements(labelled: AppLocalization.text("Transcript actions"), under: host).count, 1,
                       "The transcript has its own actions menu")
        XCTAssertNotNil(self.shownText(firstSegment, in: host),
                        "The transcript shows its first segment\n\(PichiMeetingUIHost.viewTree(host))")

        // A speaker name opens the editor; saving renames that speaker in every segment. The name sits on the
        // line above its segment's text. The transcript can still be laying out when the scan starts on a busy
        // machine, so find the text again before each scan and scan until the editor opens.
        func openSpeakerEditor() async throws -> NSWindow {
            let deadline = Date().addingTimeInterval(20)
            while self.opened(over: window) == nil, Date() < deadline {
                try await self.settle(host, timeout: 0.2)
                if let text = self.shownText(firstSegment, in: host).map({ self.frame(of: $0, in: host) }) {
                    for y in stride(from: text.minY - 2, through: text.minY - 40, by: -3) where self.opened(over: window) == nil {
                        for x in [text.minX + 8, text.minX + 26] where self.opened(over: window) == nil {
                            try self.click(NSPoint(x: x, y: y), in: window, host: host)
                        }
                    }
                }
                try await self.settle(host, timeout: 2) { self.opened(over: window) != nil }
            }
            let presented = try XCTUnwrap(self.opened(over: window), "A speaker name opens the editor of the names")
            try await self.awaitInitialFocus(in: presented)
            return presented
        }
        let sheet = try await openSpeakerEditor()
        let fields = self.editableFields(in: sheet)
        XCTAssertEqual(fields.count, 2, "One name field per speaker")
        let name = "Ada \(self.tag)"
        let nameField = try XCTUnwrap(fields.first)
        try self.enter(name, into: nameField, in: sheet)
        try await self.dismiss(sheet, on: window, host: host, keyCode: 36, characters: "\r")
        XCTAssertNil(self.opened(over: window), "Saving closes the editor (the field holds \(nameField.stringValue.debugDescription))")
        XCTAssertEqual(self.entry(meeting.id)?.speakerDisplayName(for: "Speaker 1"), name)
        XCTAssertEqual(self.entry(meeting.id)?.speakerDisplayName(for: "Speaker 2"), "Speaker 2")

        // Cancelling the editor keeps the saved names.
        let again = try await openSpeakerEditor()
        try self.enter("Discarded", into: try XCTUnwrap(self.editableFields(in: again).first), in: again)
        try await self.dismiss(again, on: window, host: host, keyCode: 53, characters: "\u{1b}")
        XCTAssertNil(self.opened(over: window), "Escape closes the editor")
        XCTAssertEqual(self.entry(meeting.id)?.speakerDisplayName(for: "Speaker 1"), name)
    }

    /// A word is corrected where it stands, in a plain transcript and in one speaker's part of another.
    func testAClickOnAWordCorrectsTheStoredTranscript() async throws {
        let previousSelection = self.store.selectedEntryID
        let spoken = "Start with queue books today."
        let plain = self.addEntry("plain", text: spoken)
        let meeting = self.addEntry("speakers", text: "[0:00] Speaker 1: \(spoken)\n\n[0:02] Speaker 2: Hi.", speakers: [
            SpeakerTranscriptSegment(speaker: "Speaker 1", startSeconds: 0, endSeconds: 2, text: spoken),
            SpeakerTranscriptSegment(speaker: "Speaker 2", startSeconds: 2, endSeconds: 3, text: "Hi."),
        ])
        defer {
            self.store.deleteEntry(id: plain.id)
            self.store.deleteEntry(id: meeting.id)
            self.store.selectedEntryID = previousSelection
        }
        let guardTimer = self.modalGuard()
        defer { guardTimer.invalidate() }
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        for (id, expected) in [(plain.id, "Start with queue books tomorrow."),
                               (meeting.id, "[0:00] Speaker 1: Start with queue books tomorrow.\n\n[0:02] Speaker 2: Hi.")] {
            let reveal = Box<AppSearchHit.Target?>(.transcript(id))
            let page = FileTranscriptionView(asrService: asr, transcriptionService: FileTranscriptionService(asrService: asr),
                                             revealTarget: Binding(get: { reveal.value }, set: { reveal.value = $0 }))
            // The page slides in, which an off-screen window may never finish.
            let host = PichiMeetingUIHost(page.transaction { $0.disablesAnimations = true; $0.animation = nil }, size: NSSize(width: 900, height: 700))
            defer { host.close() }
            await host.settle(timeout: 5) { host.transcript(showing: spoken) != nil }
            let text = try XCTUnwrap(host.transcript(showing: spoken), host.dump())
            let below = host.transcript(showing: "Hi."), place = below.map { host.frameInWindow($0) }

            try host.type("draft", into: try await host.openCorrection(of: "today", in: text))
            host.press(53, "\u{1b}")
            await host.settle(timeout: 2) { host.correctionField == nil }
            XCTAssertNotEqual(self.entry(id)?.text, expected, "Escape stores nothing")

            // Another section takes the page out of the window. The words typed there wait for the reader who comes back.
            let field = try await host.openCorrection(of: "today", in: text)
            try host.type("tomorrow", into: field)
            host.window.contentView = NSView()
            try await Task.sleep(for: .milliseconds(100))
            host.window.contentView = host.view
            await host.settle(timeout: 0.5)
            XCTAssertEqual(host.correctionField?.stringValue, "tomorrow", host.dump())
            XCTAssertNotEqual(self.entry(id)?.text, expected)
            host.window.makeFirstResponder(field)
            host.pressReturn()
            await host.settle(timeout: 5) { host.correctionField == nil && self.entry(id)?.text == expected }
            XCTAssertEqual(self.entry(id)?.text, expected)
            XCTAssertEqual(text.string, "Start with queue books tomorrow.", "The page shows what is stored")
            XCTAssertEqual(below.map { host.frameInWindow($0) }, place, "The next part does not move")
        }
        XCTAssertEqual(self.entry(meeting.id)?.speakerSegments.map(\.text), ["Start with queue books tomorrow.", "Hi."])
    }

    /// A long conversation builds its lines as they come into view, so nobody knows beforehand how tall it is.
    func testHomeAndEndReachTheEndsOfALongConversation() async throws {
        let segments: [SpeakerTranscriptSegment] = (0..<150).map { index in
            let line = (0..<(index < 10 ? 1 : 1 + index * 7 % 9)).map { "Sentence \($0) of line \(index) is about the budget." }.joined(separator: " ")
            return SpeakerTranscriptSegment(speaker: "Speaker \(index % 3)", startSeconds: Double(index), endSeconds: Double(index + 1), text: line)
        }
        let talk = self.addEntry("talk", text: segments.map(\.text).joined(separator: "\n\n"), speakers: segments), previousSelection = self.store.selectedEntryID
        defer {
            self.store.deleteEntry(id: talk.id)
            self.store.selectedEntryID = previousSelection
        }
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator()), reveal = Box<AppSearchHit.Target?>(.transcript(talk.id))
        let page = FileTranscriptionView(asrService: asr, transcriptionService: FileTranscriptionService(asrService: asr),
                                         revealTarget: Binding(get: { reveal.value }, set: { reveal.value = $0 }))
        let host = PichiMeetingUIHost(page.transaction { $0.disablesAnimations = true; $0.animation = nil }, size: NSSize(width: 900, height: 700))
        defer { host.close() }
        for (key, code, characters, near, far) in [("End", 119, "\u{F72B}", 0, 149), ("Home", 115, "\u{F729}", 149, 0),
                                                   ("End again", 119, "\u{F72B}", 0, 149)] as [(String, UInt16, String, Int, Int)] {
            await host.settle(timeout: 5) { host.transcript(showing: segments[near].text) != nil }
            let text = try XCTUnwrap(host.transcript(showing: segments[near].text), host.dump()), scroll = try XCTUnwrap(text.enclosingScrollView)
            func isThere() -> Bool {
                guard let end = host.transcript(showing: segments[far].text), let document = scroll.documentView else { return false }
                let sight = scroll.documentVisibleRect
                return sight.contains(end.convert(end.bounds, to: document)) && abs(far == 0 ? sight.minY : document.frame.height - sight.maxY) < 1
            }
            XCTAssertTrue(host.window.makeFirstResponder(text))
            host.press(code, characters, modifiers: .function)
            await host.settle(timeout: 2, until: isThere)
            await host.settle(timeout: 0.4)
            XCTAssertTrue(isThere(), "\(key): \(scroll.documentVisibleRect) of \(scroll.documentView?.frame.height ?? 0)")
        }
    }

    /// A click on a word plays the transcribed file from there, for as long as the file can be found.
    func testAClickOnAWordPlaysTheTranscribedFileFromThere() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let folder = PichiMeetingUIFixtures.temporaryDirectory("PichiFileTranscriptionPageTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let recorded = folder.appendingPathComponent("call.wav"), renamed = folder.appendingPathComponent("Call with Vera.wav")
        let sound = try PichiMeetingUIFixtures.quietBuffer(seconds: 8)
        try AVAudioFile(forWriting: recorded, settings: sound.format.settings).write(from: sound)

        // A word a second, in a plain transcript and in the parts of two speakers.
        let first = "Start with queue books", second = "please ask Vera today"
        var plain = TranscriptionResult(text: "\(first) \(second)", confidence: 0.9, duration: 8, processingTime: 1, fileName: "pichi-\(self.tag)-plain.wav")
        plain.wordTimes = ["0 100 100 100 100 100 100 100"]
        var parts = TranscriptionResult(
            text: "[0:00] Speaker 1: \(first)\n\n[0:04] Speaker 2: \(second)", confidence: 0.9, duration: 8, processingTime: 1,
            fileName: "pichi-\(self.tag)-parts.wav",
            speakerSegments: [SpeakerTranscriptSegment(speaker: "Speaker 1", startSeconds: 0, endSeconds: 4, text: first),
                              SpeakerTranscriptSegment(speaker: "Speaker 2", startSeconds: 4, endSeconds: 8, text: second)])
        parts.wordTimes = ["0 100 100 100", "400 100 100 100"]
        let bookmark = try recorded.bookmarkData(includingResourceValuesForKeys: [.fileSizeKey])
        (plain.sourceBookmark, parts.sourceBookmark) = (bookmark, bookmark)
        let previousSelection = self.store.selectedEntryID
        for result in [plain, parts] { self.store.addEntry(result) }
        defer {
            for result in [plain, parts] { self.store.deleteEntry(id: result.id) }
            self.store.selectedEntryID = previousSelection
        }
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        func open(_ id: UUID) -> PichiMeetingUIHost {
            let reveal = Box<AppSearchHit.Target?>(.transcript(id))
            let page = FileTranscriptionView(asrService: asr, transcriptionService: FileTranscriptionService(asrService: asr),
                                             revealTarget: Binding(get: { reveal.value }, set: { reveal.value = $0 }))
            return PichiMeetingUIHost(page.transaction { $0.disablesAnimations = true; $0.animation = nil }, size: NSSize(width: 900, height: 700))
        }

        for (id, shown) in [(plain.id, plain.text), (parts.id, second)] {
            let host = open(id)
            defer { host.close() }
            await host.settle(timeout: 5) { host.transcript(showing: shown)?.sound != nil }
            let text = try XCTUnwrap(host.transcript(showing: shown), host.dump()), place = try host.point(of: "Vera", in: text)
            XCTAssertNotNil(text.sound, "The file is found")
            host.click(try host.point(of: "Vera", in: text), throughApplication: true)
            await host.settle(timeout: 10) { host.playerSays("Pause recording") }
            XCTAssertTrue(host.playerSays("Pause recording"), host.dump())
            XCTAssertTrue((5...8).contains(try XCTUnwrap(host.playerSecond)), "\(String(describing: host.playerSecond))")
            XCTAssertFalse(host.playerSays("Approximate place"))
            XCTAssertEqual(try host.point(of: "Vera", in: text), place, "The player moves no word")

            // Two words in the place of one.
            try host.type("Vera Lane", into: try await host.openCorrection(of: "Vera", in: text))
            XCTAssertTrue(host.playerSays("Play recording"), "Whoever types does not listen\n\(host.dump())")
            host.pressReturn()
            await host.settle(timeout: 5) { host.correctionField == nil && text.string.contains("Vera Lane") }
            host.click(try host.point(of: "today", in: text), throughApplication: true)
            await host.settle(timeout: 5) { host.playerSays("Pause recording") && (host.playerSecond ?? 0) >= 6 }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(host.playerSecond, host.dump()), 6)
            XCTAssertFalse(host.playerSays("Approximate place"), "A corrected word does not move the others")
            try await host.closePlayer()
            // Its owner gives the file another name while the transcript is open.
            if id == plain.id { try FileManager.default.moveItem(at: recorded, to: renamed) }
            host.click(try host.point(of: "ask", in: text), throughApplication: true)
            await host.settle(timeout: 10) { host.playerSays("Pause recording") }
            XCTAssertTrue(host.playerSays("Pause recording"), host.dump())
        }

        // Without its file a transcript is read and corrected as before. Another recording that was saved under the same
        // name is not its file.
        let another = try PichiMeetingUIFixtures.quietBuffer(seconds: 9)
        try AVAudioFile(forWriting: renamed, settings: another.format.settings).write(from: another)
        for isGone in [false, true] {
            if isGone { try FileManager.default.removeItem(at: renamed) }
            let host = open(plain.id)
            defer { host.close() }
            let shown = try XCTUnwrap(self.entry(plain.id)?.text)
            await host.settle(timeout: 5) { host.transcript(showing: shown) != nil }
            await host.settle(timeout: 0.5)
            let text = try XCTUnwrap(host.transcript(showing: shown), host.dump())
            XCTAssertNil(text.sound, "Gone: \(isGone)")
            host.click(try host.point(of: "today", in: text), throughApplication: true)
            await host.settle(timeout: NSEvent.doubleClickInterval + 0.2)
            XCTAssertNil(host.player)
            XCTAssertNil(host.correctionField)
            let field = try await host.openCorrection(of: "today", in: text)
            XCTAssertEqual(field.stringValue, "today")
        }
    }

    /// Found by a word, a transcript opens where it was said: in one long text, and in a part that is not built yet. There it
    /// can stand at the end of a long part, and one of its words in a part that is in sight at once.
    func testATranscriptFoundByAWordOpensThere() async throws {
        let line = "Nothing to see in this line. ", found = "Vera asked for the new budget."
        let long = String(repeating: line, count: 400) + found + String(repeating: " \(line)", count: 100)
        let plain = TranscriptionResult(text: long, confidence: 0.9, duration: 900, processingTime: 1, fileName: "pichi-\(self.tag)-plain.wav")
        func inParts(_ name: String, _ found: String, other: String) -> TranscriptionResult {
            let segments: [SpeakerTranscriptSegment] = (0..<80).map { index in
                let speaker = index.isMultiple(of: 2) ? "Speaker 1" : "Speaker 2", text = index == 50 ? found : "\(other)\(index)"
                return SpeakerTranscriptSegment(speaker: speaker, startSeconds: Double(index), endSeconds: Double(index + 1), text: text)
            }
            return TranscriptionResult(text: segments.map(\.text).joined(separator: "\n\n"), confidence: 0.9, duration: 80, processingTime: 1,
                                       fileName: "pichi-\(self.tag)-\(name).wav", speakerSegments: segments)
        }
        let parts = inParts("parts", found, other: line)
        let told = String(repeating: line, count: 150) + found, longParts = inParts("long", told, other: "The budget again. ")
        let previousSelection = self.store.selectedEntryID
        for result in [plain, parts, longParts] { self.store.addEntry(result) }
        defer {
            for result in [plain, parts, longParts] { self.store.deleteEntry(id: result.id) }
            self.store.selectedEntryID = previousSelection
        }
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator()), search = AppSearchService.shared
        for (id, shown, query, marked) in [(plain.id, plain.text, "BUDGET Vera", ["Vera", "budget"]), (parts.id, found, "BUDGET Vera", ["Vera", "budget"]),
                                           (longParts.id, told, "new budget", ["new budget"])] {
            search.query = query
            search.finish(with: AppSearchHit(kind: .transcripts, target: .transcript(id), title: "", snippet: "", date: nil))
            let reveal = Box<AppSearchHit.Target?>(.transcript(id))
            let page = FileTranscriptionView(asrService: asr, transcriptionService: FileTranscriptionService(asrService: asr),
                                             revealTarget: Binding(get: { reveal.value }, set: { reveal.value = $0 }))
            let host = PichiMeetingUIHost(page.transaction { $0.disablesAnimations = true; $0.animation = nil }, size: NSSize(width: 900, height: 700))
            defer { host.close() }
            func isInView() -> Bool {
                guard let text = host.transcript(showing: shown), let scroller = text.enclosingScrollView,
                      let place = try? host.point(of: "budget", in: text) else { return false }
                return scroller.convert(scroller.bounds, to: nil).contains(place)
            }
            await host.settle(timeout: 5) { isInView() }
            await host.settle(timeout: 0.3)
            XCTAssertTrue(isInView(), host.dump())
            let text = try XCTUnwrap(host.transcript(showing: shown))
            XCTAssertEqual(text.searchedRanges, marked.map { (shown as NSString).range(of: $0) }, "As it was typed, or each word by itself")
            XCTAssertNil(search.takeWords(thatOpened: .transcript(id)), "The words are told once")
        }
    }

    func testATranscriptFromAnOlderVersionIsStillRead() throws {
        let saved = FileTranscriptionEntry(timestamp: Date(timeIntervalSince1970: 0), fileName: "old.wav", duration: 9, processingTime: 1,
                                           confidence: 0.9, text: "Start with queue books today")
        let data = try JSONEncoder().encode(saved)
        XCTAssertFalse(["sourceBookmark", "wordTimes"].contains { String(decoding: data, as: UTF8.self).contains($0) })
        var entry = try JSONDecoder().decode(FileTranscriptionEntry.self, from: data)
        XCTAssertNil(entry.sourceBookmark)
        XCTAssertEqual(entry.wordTimes, [])
        XCTAssertTrue(entry.correctText(segmentID: nil, from: saved.text, to: "Start with QuickBooks today"))
        XCTAssertEqual(entry.wordTimes, [], "A correction invents no times")
        let place = try XCTUnwrap(entry.times(ofSegment: nil).place(of: (entry.text as NSString).range(of: "today")))
        XCTAssertFalse(place.isExact)
        XCTAssertTrue((3...9).contains(place.seconds), "\(place)")
    }

    // MARK: - Library list

    /// A transcript opened from elsewhere takes the list off the page while its alert is open.
    func testTheRenameAlertGoesWithItsList() async throws {
        final class Model: ObservableObject { @Published var isShown = true }
        struct Page: View {
            @ObservedObject var model: Model
            let list: FileTranscriptionHomeList
            var body: some View { self.list.modifier(FluidKeptBehindDetail(isShown: self.model.isShown)) }
        }
        let entry = FileTranscriptionEntry(timestamp: Date(), fileName: "row.wav", duration: 65, processingTime: 1, confidence: 0.9, text: "Row")
        let model = Model()
        let (window, host) = self.host(Page(model: model, list: FileTranscriptionHomeList(
            sections: [FileTranscriptDaySection(date: Calendar.current.startOfDay(for: Date()), entries: [entry])],
            previews: [:], isSearching: false, onOpen: { _ in }, onRename: { _, _ in XCTFail("Nothing was confirmed") },
            onCopy: { _ in }, onExport: { _, _ in }, onDelete: { _ in }
        )), size: NSSize(width: 700, height: 500))
        defer { self.close(window) }
        try await self.settle(host) { self.visibleMenus(in: host).count == 1 }
        let row = self.frame(of: try XCTUnwrap(self.visibleMenus(in: host).first), in: host)
        let menu = try self.contextMenu(at: NSPoint(x: 200, y: row.midY), in: window, host: host)
        menu.performActionForItem(at: 0)
        try await self.settle(host) { window.attachedSheet != nil }
        XCTAssertNotNil(window.attachedSheet, "Rename opens an alert")
        model.isShown = false
        try await self.settle(host, timeout: 3) { window.attachedSheet == nil }
        XCTAssertNil(window.attachedSheet, "The alert goes with its list, whose buttons no longer work")
        menu.performActionForItem(at: 0)
        try await self.settle(host, timeout: 0.5) { window.attachedSheet != nil }
        XCTAssertNil(window.attachedSheet, "A menu still open when the page came asks for no alert either")
        model.isShown = true
        try await self.settle(host, timeout: 0.5) { window.attachedSheet != nil }
        XCTAssertNil(window.attachedSheet, "Nor does the alert come back with the list")
    }

    func testRowContextMenuExportsTheChosenFormatAndRowTimesFollowTheInterfaceLanguage() async throws {
        let entries = (1...2).map { index in
            FileTranscriptionEntry(timestamp: Date().addingTimeInterval(-Double(index) * 60), fileName: "row-\(index).wav",
                                   duration: 65, processingTime: 1, confidence: 0.9, text: "Привет, Ёж! Row \(index)")
        }
        var exported: [(UUID, FileTranscriptionView.ExportFormat)] = []
        let list = FileTranscriptionHomeList(
            sections: [FileTranscriptDaySection(date: Calendar.current.startOfDay(for: Date()), entries: entries)],
            previews: [:], isSearching: false,
            onOpen: { _ in }, onRename: { _, _ in }, onCopy: { _ in },
            onExport: { exported.append(($0.id, $1)) }, onDelete: { _ in }
        )
        let (window, host) = self.host(list, size: NSSize(width: 700, height: 500))
        defer { self.close(window) }
        try await self.settle(host) { self.visibleMenus(in: host).count == 2 }
        let rows = self.visibleMenus(in: host).map { self.frame(of: $0, in: host) }
        XCTAssertEqual(rows.count, 2)

        let menu = try self.contextMenu(at: NSPoint(x: 200, y: try XCTUnwrap(rows.first).midY), in: window, host: host)
        let export = try XCTUnwrap(menu.items.first { $0.submenu != nil }?.submenu, "The row menu has an export submenu")
        XCTAssertEqual(export.items.count, FileTranscriptionView.ExportFormat.allCases.count)
        let json = try XCTUnwrap(FileTranscriptionView.ExportFormat.allCases.firstIndex(of: .json))
        export.performActionForItem(at: json)
        try await self.settle(host) { !exported.isEmpty }
        XCTAssertEqual(exported.map(\.0), [entries[0].id], "The row exports itself")
        XCTAssertEqual(exported.map(\.1), [.json], "in the chosen format")

        // A row's time uses the interface locale, never the system one.
        var afternoon = DateComponents()
        afternoon.year = 2026; afternoon.month = 3; afternoon.day = 4; afternoon.hour = 15; afternoon.minute = 5
        let date = try XCTUnwrap(Calendar.current.date(from: afternoon))
        var times: [PichiInterfaceLanguage: String] = [:]
        for language in [PichiInterfaceLanguage.english, .russian] {
            self.withLanguage(language) {
                times[language] = FileTranscriptDaySection.time(of: date)
                XCTAssertEqual(times[language], date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(language.locale)))
            }
        }
        XCTAssertNotEqual(times[.english], times[.russian], "English and Russian show the time differently")
    }

    func testAFailedExportIsShownUntilItIsDismissed() async throws {
        let guardTimer = self.modalGuard()
        defer { guardTimer.invalidate() }
        let projection = FileTranscriptionPrivateProjection(clearReveal: {})
        let (window, host) = self.host(ExportFailureProbe(projection: projection), size: NSSize(width: 400, height: 300))
        defer { self.close(window) }
        try await self.settle(host, timeout: 0.3)
        XCTAssertNil(window.attachedSheet)

        projection.exportError = "The disk is full."
        let presented = try await self.waitForSheet(on: window, host: host)
        let alert = try XCTUnwrap(presented, "A transcript that was not saved must not look saved")
        let content = try XCTUnwrap(alert.contentView)
        XCTAssertTrue(self.all(NSTextField.self, in: content).contains { $0.stringValue.contains("The disk is full.") })

        try XCTUnwrap(PichiMeetingUIHost.alertButtons(in: alert).first, self.buttonDump(alert)).performClick(nil)
        _ = try await self.waitForSheet(on: window, host: host, present: false)
        XCTAssertNil(window.attachedSheet)
        XCTAssertNil(projection.exportError, "The same alert does not come back")
        XCTAssertEqual(AppLocalization.text("Transcript Export Failed", language: .russian, bundle: .main),
                       "Не удалось экспортировать расшифровку")
    }

    private struct ExportFailureProbe: View {
        @ObservedObject var projection: FileTranscriptionPrivateProjection
        var body: some View { Text("Page").fileExportFailureAlert(self.projection) }
    }
}
