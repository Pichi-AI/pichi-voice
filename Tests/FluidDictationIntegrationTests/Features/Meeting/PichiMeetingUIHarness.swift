@testable import FluidVoice_Debug
import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import SwiftUI
import XCTest

/// The test host stays in the background, where AppKit keeps the click that activates a window from its text.
extension DictionarySelectableTextView {
    override public func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
}

/// Pichi: hosts a meeting view in an ordered-in, off-screen window, where synthesized clicks, key equivalents
/// and context menus reach SwiftUI controls. The SwiftUI accessibility tree is empty in the test host, so the
/// tests find native controls by type and read user data from them, never translated labels.
@MainActor
final class PichiMeetingUIHost {
    private final class Window: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private final class HostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    }

    let window: NSWindow
    let view: NSView
    private var eventNumber = 0
    private weak var firstHit: NSView?
    private var isPointerInside = false

    init(_ content: some View, size: NSSize, dark: Bool = false) {
        // A page takes the interface language from the window it is in. Without one it speaks the language this
        // process was started in, and that is the language the last run on this Mac left in the settings.
        let view = HostingView(rootView: AnyView(content
                .frame(width: size.width, height: size.height)
                .environment(\.locale, AppLocalization.locale)
                .appTheme(dark ? .dark : .light)))
        view.frame = NSRect(origin: .zero, size: size)
        let window = Window(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        self.window = window
        self.view = view
    }

    /// Removing the content runs the views' disappearance handlers before the window goes.
    func close() {
        if let sheet = self.window.attachedSheet { self.window.endSheet(sheet) }
        self.window.contentView = nil
        self.window.orderOut(nil)
        self.window.close()
    }

    /// Lays out and draws for the whole timeout, letting tasks and animations run.
    func settle(timeout: TimeInterval = 1) async {
        _ = await self.settle(atMost: timeout) { false }
    }

    /// Lays out and draws until `condition` holds or the timeout passes, letting tasks and animations run.
    /// Below a second the timeout checks that something stays away, and is kept. From a second on it only ends a
    /// hang, and the shared CI machine gets more of it: it can stand still longer than two or three seconds.
    @discardableResult
    func settle(timeout: TimeInterval = 1, until condition: () -> Bool) async -> Bool {
        await self.settle(atMost: timeout < 1 ? timeout : max(timeout, 30), until: condition)
    }

    /// The same with exactly this limit, for a question whose answer may also be no.
    func settle(atMost limit: TimeInterval, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        repeat {
            self.view.layoutSubtreeIfNeeded()
            self.view.displayIfNeeded()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        } while Date() < deadline
        self.view.layoutSubtreeIfNeeded()
        return condition()
    }

    func descendants<T: NSView>(_ type: T.Type, in root: NSView? = nil) -> [T] {
        let root = root ?? self.view
        return ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { self.descendants(type, in: $0) }
    }

    /// As on a Mac with a mouse, where scroll bars always show and take their width from the page.
    func showScrollBars() {
        self.descendants(NSScrollView.self).forEach { $0.scrollerStyle = .legacy }
    }

    /// Native text the user typed or the meeting holds, as AppKit draws it beside SwiftUI.
    func texts() -> [String] {
        self.descendants(NSTextField.self).map(\.stringValue) + self.descendants(NSTextView.self).map(\.string)
    }

    func frameInWindow(_ view: NSView) -> NSRect {
        view.convert(view.bounds, to: nil)
    }

    /// On the page in view: the meeting list stays built, left of the page, while a meeting is open.
    func isOnPage(_ view: NSView) -> Bool {
        !view.isHiddenOrHasHiddenAncestor && view.convert(view.bounds, to: self.view).maxX > 0
    }

    /// The pop-up buttons that back SwiftUI menus and pickers.
    func popUpButtons() -> [NSPopUpButton] {
        self.descendants(NSPopUpButton.self).filter { self.isOnPage($0) && $0.window != nil }
    }

    /// macOS 27 can draw menus and menu pickers in SwiftUI itself, without the AppKit pop-up buttons that
    /// these tests drive (see NativePaletteAppearanceTests). Earlier systems always back them with pop-ups.
    static var menusMayBeDrawnInSwiftUI: Bool {
        if #available(macOS 27, *) { return true }
        return false
    }

    /// The view a click at this window point reaches. `hitTest` takes the point in the superview's coordinates.
    func hitView(at point: NSPoint) -> NSView? {
        self.view.hitTest(self.view.superview?.convert(point, from: nil) ?? point)
    }

    /// The window frames of the focus rings AppKit keeps for SwiftUI buttons and toggles, one per control.
    /// Their class is private, so an empty result only means this system draws focus differently.
    func focusableFrames() -> [NSRect] {
        self.descendants(NSView.self)
            .filter { String(describing: Swift.type(of: $0)).contains("FocusRing") && self.isOnPage($0) }
            .map { self.frameInWindow($0) }
            .filter { $0.width > 4 && $0.height > 4 }
    }

    /// Points to try for a control inside `area`: the focus rings there, else a grid across it.
    func candidatePoints(in area: NSRect, step: CGFloat = 12) -> [NSPoint] {
        let rings = self.focusableFrames().filter { area.contains(NSPoint(x: $0.midX, y: $0.midY)) }
        if !rings.isEmpty {
            return rings.sorted { $0.maxX > $1.maxX }.map { NSPoint(x: $0.midX, y: $0.midY) }
        }
        var points: [NSPoint] = []
        for y in stride(from: area.minY + step / 2, to: area.maxY, by: step) {
            for x in stride(from: area.maxX - step / 2, to: area.minX, by: -step) { points.append(NSPoint(x: x, y: y)) }
        }
        return points
    }

    /// A visible native text, editable or not, that holds exactly this value: a field or a text view, or on
    /// macOS 27 a view that draws read-only text itself (see `PichiDrawnText`).
    func textView(showing value: String, editable: Bool) -> NSView? {
        let fields = self.descendants(NSTextField.self)
            .filter { $0.isEditable == editable && $0.stringValue == value && self.isOnPage($0) }
        let views = self.descendants(NSTextView.self)
            .filter { $0.isEditable == editable && $0.string == value && self.isOnPage($0) }
        return fields.first ?? views.first ?? PichiDrawnText.views(showing: value, editable: editable, in: self.view).first { self.isOnPage($0) }
    }

    /// Clicks at a point in window coordinates. Points over a pop-up button are refused: clicking one
    /// starts a modal menu-tracking loop that a test cannot end.
    /// Event monitors see only a click that comes `throughApplication`, as every real one does.
    @discardableResult
    func click(_ point: NSPoint, count: Int = 1, throughApplication: Bool = false) -> Bool {
        // AppKit sends the later clicks of a series to the view that got the first one, whatever lies there by then.
        let hit = count > 1 ? self.firstHit ?? self.hitView(at: point) : self.hitView(at: point)
        self.firstHit = hit
        if let hit, Self.isInsidePopUp(hit) { return false }
        // These follow the pointer themselves until the release, which must already wait in the queue.
        let followsPointer = hit is NSButton || (hit as? NSTextField)?.isEditable == true || (hit as? NSTextView)?.isSelectable == true
        let timestamp = ProcessInfo.processInfo.systemUptime
        for (offset, type) in (followsPointer ? [NSEvent.EventType.leftMouseUp, .leftMouseDown] : [.leftMouseDown, .leftMouseUp]).enumerated() {
            self.eventNumber += 1
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: timestamp + Double(offset) * 0.05,
                windowNumber: self.window.windowNumber, context: nil, eventNumber: self.eventNumber,
                clickCount: count, pressure: type == .leftMouseDown ? 1 : 0
            ) else { return false }
            if followsPointer, type == .leftMouseUp { NSApp.postEvent(event, atStart: false); continue }
            if throughApplication { NSApp.sendEvent(event) } else { self.window.sendEvent(event) }
            // Let SwiftUI's gesture recognizer observe the press before the release.
            for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
        return true
    }

    /// Presses at one point, moves to another in steps and releases there, as a person drags over a phrase.
    func drag(from start: NSPoint, to end: NSPoint, steps: Int = 6) {
        let points = (0...steps).map { step in
            let part = CGFloat(step) / CGFloat(steps)
            return NSPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part)
        }
        let events = [(NSEvent.EventType.leftMouseDown, start)] + points.map { (.leftMouseDragged, $0) } + [(.leftMouseUp, end)]
        for (type, point) in events {
            self.eventNumber += 1
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: self.window.windowNumber, context: nil, eventNumber: self.eventNumber,
                clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            ) else { return }
            self.window.sendEvent(event)
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// The transcript corrected in place that shows this text. An open field stands in it as one placeholder.
    func transcript(showing text: String) -> DictionarySelectableTextView? {
        self.descendants(DictionarySelectableTextView.self).first { $0.string == text && !$0.isHiddenOrHasHiddenAncestor }
    }

    /// The field of a correction, on whichever text it was opened. It stays, unseen, until its correction is stored.
    var correctionField: NSTextField? {
        self.descendants(DictionarySelectableTextView.self).compactMap(\.inlineEditor).first
    }

    /// The window point in the middle of a phrase of a text, or at its start or end for a drag.
    func point(of phrase: String, in text: NSTextView, at part: CGFloat = 0.5) throws -> NSPoint {
        let range = (text.string as NSString).range(of: phrase)
        XCTAssertNotEqual(range.location, NSNotFound, "\(phrase) is in \(text.string.prefix(80))")
        let manager = try XCTUnwrap(text.layoutManager), container = try XCTUnwrap(text.textContainer)
        manager.ensureLayout(for: container)
        let box = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container)
        let x = min(max(box.minX + box.width * part, box.minX + 1), box.maxX - 1)
        return text.convert(NSPoint(x: x + text.textContainerOrigin.x, y: box.midY + text.textContainerOrigin.y), to: nil)
    }

    /// Clicks a word of a transcript twice, as a person does, and waits for its field.
    func openCorrection(of word: String, in text: NSTextView) async throws -> NSTextField {
        // A page slides in. On its way the second click would land beside the word.
        var place = NSRect.null
        await self.settle(timeout: 2) {
            defer { place = self.frameInWindow(text) }
            return place == self.frameInWindow(text)
        }
        self.doubleClick(try self.point(of: word, in: text))
        await self.settle(timeout: 2) { self.correctionField != nil }
        return try XCTUnwrap(self.correctionField, "A double click on \(word) opens its field\n\(self.dump())")
    }

    /// Both clicks of a double click. The first one is a click of its own.
    func doubleClick(_ point: NSPoint, throughApplication: Bool = false) {
        self.click(point, throughApplication: throughApplication)
        self.click(point, count: 2, throughApplication: throughApplication)
    }

    /// Presses a key as the keyboard does. The event goes through the application's queue, so it is the current one while the window handles it.
    func press(_ keyCode: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            self.eventNumber += 1
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: self.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
            ) else { return }
            NSApp.postEvent(event, atStart: false)
            while let next = NSApp.nextEvent(matching: [.keyDown, .keyUp], until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) {
                self.window.sendEvent(next)
            }
        }
    }

    /// Moves the pointer to a point in window coordinates. SwiftUI's hover starts when the hosting view's tracking
    /// area reports that the pointer entered, and then follows the moves the view gets; a move sent to the window
    /// alone reaches no `onHover`.
    func movePointer(to point: NSPoint) {
        self.eventNumber += 1
        let timestamp = ProcessInfo.processInfo.systemUptime
        if !self.isPointerInside, let area = self.view.trackingAreas.first,
           let entered = NSEvent.enterExitEvent(with: .mouseEntered, location: point, modifierFlags: [], timestamp: timestamp,
                                                windowNumber: self.window.windowNumber, context: nil, eventNumber: self.eventNumber,
                                                trackingNumber: unsafeBitCast(area, to: Int.self), userData: nil)
        {
            self.isPointerInside = true
            self.view.mouseEntered(with: entered)
        }
        guard let moved = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: timestamp,
                                             windowNumber: self.window.windowNumber, context: nil, eventNumber: self.eventNumber,
                                             clickCount: 0, pressure: 0) else { return }
        self.view.mouseMoved(with: moved)
        // An embedded AppKit view has a tracking area of its own.
        if let text = self.hitView(at: point) as? DictionarySelectableTextView { text.mouseMoved(with: moved) }
        for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// Whether anything is drawn over the plain background of this part of the window.
    func hasInk(in area: NSRect) throws -> Bool {
        let bounds = self.view.convert(area, from: nil)
        let image = try XCTUnwrap(self.view.bitmapImageRepForCachingDisplay(in: bounds))
        self.view.cacheDisplay(in: bounds, to: image)
        let background = try XCTUnwrap(image.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
        for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: image.pixelsWide, by: 2) {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                // A view without a background draws on a transparent one, where black differs only by its opacity.
                let difference = max(abs(color.redComponent - background.redComponent), abs(color.greenComponent - background.greenComponent),
                                     abs(color.blueComponent - background.blueComponent), abs(color.alphaComponent - background.alphaComponent))
                if difference > 0.05 { return true }
            }
        }
        return false
    }

    /// The color this point of the window is drawn in, from 0 to 255 for red, green and blue.
    func rgb(at point: NSPoint) throws -> [Int] {
        let area = self.view.convert(NSRect(x: point.x, y: point.y, width: 1, height: 1), from: nil)
        let image = try XCTUnwrap(self.view.bitmapImageRepForCachingDisplay(in: area))
        self.view.cacheDisplay(in: area, to: image)
        let color = try XCTUnwrap(image.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
        return [color.redComponent, color.greenComponent, color.blueComponent].map { Int(($0 * 255).rounded()) }
    }

    private static func isInsidePopUp(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate is NSPopUpButton { return true }
            current = candidate.superview
        }
        return false
    }

    /// Sends a key equivalent such as Command-N to the window, as the keyboard would.
    @discardableResult
    func keyEquivalent(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = .command, in window: NSWindow? = nil) -> Bool {
        let window = window ?? self.window
        self.eventNumber += 1
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
        ) else { return false }
        return window.performKeyEquivalent(with: event)
    }

    /// Presses and releases Return in the key window's first responder, as the keyboard does.
    func pressReturn(in window: NSWindow? = nil) {
        let window = window ?? self.window
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            self.eventNumber += 1
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36
            ) else { return }
            window.sendEvent(event)
            for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        }
    }

    /// The context menu a right click at this window point would open, without tracking it.
    func contextMenu(at point: NSPoint) -> NSMenu? {
        self.eventNumber += 1
        guard let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: self.window.windowNumber, context: nil, eventNumber: self.eventNumber, clickCount: 1, pressure: 1
        ) else { return nil }
        let target = self.hitView(at: point) ?? self.view
        return target.menu(for: event) ?? self.view.menu(for: event)
    }

    /// Asks SwiftUI to build a menu's items the way AppKit does just before it opens.
    func populate(_ menu: NSMenu) -> [NSMenuItem] {
        menu.delegate?.menuNeedsUpdate?(menu)
        if menu.items.isEmpty { menu.delegate?.menuWillOpen?(menu) }
        menu.update()
        return menu.items
    }

    /// The window center of a view, where a click on it lands.
    func center(of view: NSView) -> NSPoint {
        let frame = self.frameInWindow(view)
        return NSPoint(x: frame.midX, y: frame.midY)
    }

    /// The window centers of the controls with this name. SwiftUI draws most buttons and menus itself, so there is
    /// no native view to find; an assistive app finds them by name. Needs `PichiHostedAccessibility.turnOn(for:)`.
    func centers(ofControlsLabelled label: String) -> [NSPoint] {
        AccessibilityTree.elements(labelled: label, under: self.view).map { control in
            let frame = self.window.convertFromScreen(AccessibilityTree.frame(of: control))
            return NSPoint(x: frame.midX, y: frame.midY)
        }
    }

    /// Clicks the control at this window point as a user does to open its menu. While the menu tracks, its
    /// items go to `choose` and the item it picks is performed; then the menu closes. SwiftUI builds the
    /// items of its pop-up buttons only while they open, and draws some menus without a pop-up button, so
    /// this is the one way to read and pick them. Returns the visible item titles, or nil if no menu opened.
    /// A menu that stays open past `timeout` is closed, and Escape is sent, so a failed test cannot hang.
    /// `sheet` is the window of the control when it is not the page's own. A right click, or a click with Control, opens a context menu.
    @discardableResult
    func chooseFromMenu(at point: NSPoint, in sheet: NSWindow? = nil, rightClick: Bool = false, modifiers: NSEvent.ModifierFlags = [], timeout: TimeInterval = 3,
                        choose: @escaping @MainActor ([NSMenuItem]) -> Int? = { _ in nil }) -> [String]? {
        let window = sheet ?? self.window
        final class Tracking {
            var menu: NSMenu?
            var titles: [String]?
        }
        let tracking = Tracking()
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { note in
            guard tracking.menu == nil, let menu = note.object as? NSMenu, menu !== NSApp.mainMenu else { return }
            tracking.menu = menu
            // Read the items once the menu is up. Timers in the common modes run inside the menu's own loop.
            let finish = Timer(timeInterval: 0.05, repeats: false) { _ in
                MainActor.assumeIsolated {
                    let items = menu.items
                    tracking.titles = items.filter { !$0.isSeparatorItem && !$0.isHidden }.map(\.title)
                    if let index = choose(items), items.indices.contains(index) { menu.performActionForItem(at: index) }
                    menu.cancelTracking()
                }
            }
            RunLoop.current.add(finish, forMode: .common)
        }
        let deadline = Date().addingTimeInterval(timeout)
        let watchdog = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard Date() > deadline else { return }
                if let menu = tracking.menu { menu.cancelTracking(); return }
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let escape = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: 0, context: nil, characters: "\u{1b}",
                                                     charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) {
                        NSApp.postEvent(escape, atStart: true)
                    }
                }
            }
        }
        RunLoop.main.add(watchdog, forMode: .common)
        defer {
            watchdog.invalidate()
            NotificationCenter.default.removeObserver(observer)
        }
        // A pop-up button's own tracking ends the click; a menu that SwiftUI draws still waits for the release,
        // and without it the next menu of the window does not open.
        let endsItsClick = (sheet == nil ? self.hitView(at: point) : window.contentView?.hitTest(point)).map(Self.isInsidePopUp) ?? false
        let timestamp = ProcessInfo.processInfo.systemUptime
        let press: [NSEvent.EventType] = rightClick ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
        for (offset, type) in press.enumerated() {
            self.eventNumber += 1
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: modifiers, timestamp: timestamp + Double(offset) * 0.05,
                windowNumber: window.windowNumber, context: nil, eventNumber: self.eventNumber,
                clickCount: 1, pressure: offset == 0 ? 1 : 0
            ) else { return nil }
            window.sendEvent(event)
            for _ in 0..<5 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
            if tracking.titles != nil, endsItsClick { break }
        }
        return tracking.titles
    }

    /// Types into a text field through its field editor, or into a text view, which is how SwiftUI bindings
    /// observe typing.
    func type(_ text: String, into control: NSView, replacing: Bool = true) throws {
        let window = try XCTUnwrap(control.window)
        let editor: NSTextView
        if let field = control as? NSTextField {
            XCTAssertTrue(window.makeFirstResponder(field), "The field takes keyboard focus")
            editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        } else {
            editor = try XCTUnwrap(control as? NSTextView)
            XCTAssertTrue(window.makeFirstResponder(editor), "The text view takes keyboard focus")
        }
        if replacing { editor.selectAll(nil) }
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    /// The alert or sheet the view presented on its window, once it appears.
    func presentedSheet(timeout: TimeInterval = 2) async -> NSWindow? {
        var sheet: NSWindow?
        await self.settle(timeout: timeout) {
            sheet = self.window.attachedSheet
                ?? NSApp.windows.first { $0 !== self.window && $0.isVisible && $0.sheetParent === self.window }
                ?? NSApp.modalWindow
            return sheet != nil
        }
        return sheet
    }

    /// The push buttons of an alert or sheet.
    static func alertButtons(in window: NSWindow) -> [NSButton] {
        Self.allDescendants(NSButton.self, in: window.contentView)
            .filter { !$0.isHiddenOrHasHiddenAncestor && !$0.title.isEmpty && !($0 is NSPopUpButton) }
    }

    /// The alert's action: the one button that Escape does not press.
    static func actionButton(in window: NSWindow) -> NSButton? {
        let actions = Self.alertButtons(in: window).filter { $0.keyEquivalent != "\u{1b}" }
        return actions.count == 1 ? actions[0] : actions.first { $0.keyEquivalent == "\r" }
    }

    static func describeButtons(in window: NSWindow) -> String {
        Self.alertButtons(in: window).map { "[\($0.keyEquivalent.unicodeScalars.map { $0.value }) enabled=\($0.isEnabled)]" }
            .joined(separator: " ")
    }

    static func allDescendants<T: NSView>(_ type: T.Type, in root: NSView?) -> [T] {
        guard let root else { return [] }
        return ((root as? T).map { [$0] } ?? []) + root.subviews.flatMap { Self.allDescendants(type, in: $0) }
    }

    /// A tree of the AppKit views for a failure message.
    func dump(_ root: NSView? = nil, depth: Int = 0) -> String {
        Self.viewTree(root ?? self.view, depth: depth)
    }

    /// A tree of the AppKit views below `root`, with the text each one shows, for a failure message.
    static func viewTree(_ root: NSView, depth: Int = 0) -> String {
        let frame = root.convert(root.bounds, to: nil)
        var line = String(repeating: "  ", count: depth)
            + "\(Swift.type(of: root)) (\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height)))"
        if let field = root as? NSTextField { line += " field=\"\(field.stringValue.prefix(40))\"" }
        if let text = root as? NSTextView { line += " text=\"\(text.string.prefix(40))\"" }
        line += PichiDrawnText.describe(root)
        return ([line] + root.subviews.map { Self.viewTree($0, depth: depth + 1) }).joined(separator: "\n")
    }
}

/// Selectable text that SwiftUI on macOS 27 draws itself, without the field that earlier systems put behind
/// it: CI run 48990880602 found each transcript paragraph there in an `AppKitTextInteractionView` and no field.
/// The macOS 27 SDK adds `NSView.textSelectionManager` for views that draw their own text, with a data source
/// that holds the text, and this reads the text there; CI run 49763349203 found each paragraph's text in its
/// view's data source. Before macOS 27 this finds and reads nothing, and the tests read fields as before.
@MainActor
enum PichiDrawnText {
    /// The text the view's selection manager covers, and whether that manager's mode is editable; nil for
    /// fields, text views and views without a selection manager. The mode does not tell whether the user may
    /// edit the text: SwiftUI leaves it at the API's default, editable, on read-only text too (every transcript
    /// paragraph and timestamp in CI run 49763349203).
    static func read(_ view: NSView) -> (text: String, editableMode: Bool)? {
        guard #available(macOS 27, *), !(view is NSTextField), !(view is NSTextView),
              let manager = view.textSelectionManager, let source = manager.textSelectionDataSource else { return nil }
        var text = ""
        source.enumerateSubstrings(from: source.documentRange.location, options: .byComposedCharacterSequences) { substring, _, _, _ in
            text += substring ?? ""
        }
        return (text, manager.textSelectionMode == .editable)
    }

    /// The visible views below `root` that draw exactly this text. They stand only for read-only text: SwiftUI's
    /// editable text on macOS 27 is still an AppKit field (CI run 49763349203 found a SwiftUI text field as an
    /// `AppKitTextField`), the meeting notes editor is a text view of its own, and a drawn view's mode cannot
    /// tell read-only text apart.
    static func views(showing value: String, editable: Bool, in root: NSView) -> [NSView] {
        guard !editable else { return [] }
        return PichiMeetingUIHost.allDescendants(NSView.self, in: root).filter { view in
            !view.isHiddenOrHasHiddenAncestor && self.read(view)?.text == value
        }
    }

    /// What a view tree dump shows for a view that draws its own text, so a failure on macOS 27 tells whether
    /// the view had a selection manager, what its data source held, and whether it takes typing or has focus.
    static func describe(_ view: NSView) -> String {
        if let shown = self.read(view) {
            let mode = shown.editableMode ? " mode=editable" : ""
            let input = view is NSTextInputClient ? " input-client" : ""
            let focus = view.window?.firstResponder === view ? " focused" : ""
            return " drawn=\"\(shown.text.prefix(40))\"\(mode)\(input)\(focus)"
        }
        guard #available(macOS 27, *), !(view is NSTextField), !(view is NSTextView) else { return "" }
        if view.textSelectionManager != nil { return " drawn=<no data source>" }
        if String(describing: type(of: view)).contains("Text") {
            let label = (view.accessibilityValue() as? String) ?? view.accessibilityLabel() ?? ""
            return " no-selection-manager ax=\"\(label.prefix(40))\""
        }
        return ""
    }
}

/// Synthetic meetings for the meeting interface tests. Names and addresses are invented.
@MainActor
enum PichiMeetingUIFixtures {
    static let timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                                  firstPresentationTime: nil)

    static func session(_ title: String, state: MeetingSessionState, startedAt: Date = Date().addingTimeInterval(-600),
                        mode: MeetingCaptureMode = .inRoom) -> MeetingSession {
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(mode: mode, title: title, languageCode: "en",
                                                       microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic")),
            startedAt: startedAt,
            timebase: self.timebase
        )
        session.state = state
        if ![.recording, .recordingDegraded, .preparing].contains(state) { session.endedAt = startedAt.addingTimeInterval(1800) }
        return session
    }

    /// The same meeting stored word by word, as a finished transcription stores it.
    static func wordByWord(_ base: MeetingSession) -> MeetingSession {
        var session = base
        session.transcriptSegments = base.transcriptSegments.flatMap { line in
            let words = line.text.split(separator: " ").map(String.init)
            let length = (line.end.seconds - line.start.seconds) / Double(max(1, words.count))
            return words.enumerated().map { index, word in
                var part = line
                let start = line.start.seconds + Double(index) * length
                part.id = UUID()
                part.text = word
                part.start = .init(value: Int64((start * 1000).rounded()), timescale: 1000)
                part.end = .init(value: Int64(((start + length) * 1000).rounded()), timescale: 1000)
                part.nativeUnitID = "\(line.nativeUnitID ?? "synthetic")-\(index)"
                part.nativeTiming = .init(start: part.start.seconds, end: part.end.seconds)
                return part
            }
        }
        return session
    }

    /// Two named speakers and three final paragraphs: Ada, Grace, Ada.
    static func withTranscript(_ base: MeetingSession, texts: [String] = ["Hello there.", "Let us start.", "Agreed."],
                               names: [String] = ["Ada", "Grace"], unknownLast: Bool = false) -> MeetingSession {
        var session = base
        session.speakers = names.map {
            .init(id: UUID(), displayName: $0, diarizationClusterID: nil, trackKind: .microphone, isLocalUser: false, identityCandidates: [])
        }
        // A stored meeting's paragraphs must name one of its tracks.
        let track = base.audioTracks.first?.id ?? UUID()
        session.transcriptSegments = texts.enumerated().map { index, text in
            let speakerID = unknownLast && index == texts.count - 1 ? nil : session.speakers[index % session.speakers.count].id
            return .init(id: UUID(), start: .init(value: Int64(index * 2000), timescale: 1000),
                         end: .init(value: Int64(index * 2000 + 1500), timescale: 1000), sourceTrackID: track,
                         speakerID: speakerID, text: text, revision: 0,
                         status: .final, overlap: .none, completeness: .complete,
                         attributionState: speakerID == nil ? .unassigned : .assigned,
                         nativePrecision: .word, nativeUnitID: "synthetic-\(index)",
                         nativeTiming: .init(start: Double(index * 2), end: Double(index * 2) + 1.5))
        }
        return session
    }

    static func withFinalizedAudio(_ base: MeetingSession) -> MeetingSession {
        var session = base
        let chunk = MeetingAudioChunk(id: UUID(), sequence: 0, relativeFilePath: "tracks/microphone/chunk_0.caf",
                                      presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
                                      presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
                                      discontinuities: [], sha256: "abc", byteCount: 128, finalizationState: .finalized)
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic", sourceDisplayName: "Mic",
                                      format: nil, timebase: self.timebase, health: .waiting, chunks: [chunk])
        session.audioTracks = [track]
        for index in session.transcriptSegments.indices { session.transcriptSegments[index].sourceTrackID = track.id }
        return session
    }

    static func attendee(_ name: String, organizer: Bool = false, me: Bool = false) -> MeetingCalendarAttendee {
        MeetingCalendarAttendee(url: "mailto:\(name.lowercased())@example.invalid", name: name, isCurrentUser: me,
                                isOrganizer: organizer, response: .accepted)!
    }

    static func event(_ title: String, start: Date, attendees: [MeetingCalendarAttendee]? = nil) -> MeetingCalendarEvent {
        MeetingCalendarEvent(id: "event-\(title)", calendarID: "calendar", title: title, start: start, end: start.addingTimeInterval(1800),
                             attendees: attendees ?? [self.attendee("Ada", organizer: true), self.attendee("Grace"), self.attendee("Me", me: true)])
    }

    /// Something to play that nobody hears, 16 000 samples a second.
    static func quietSound(seconds: Int) -> [Float] {
        (0..<seconds * 16_000).map { 0.001 * sin(Float($0 % 16_000) * 0.1) }
    }

    static func quietBuffer(seconds: Int) throws -> AVAudioPCMBuffer {
        let samples = self.quietSound(seconds: seconds)
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for (frame, sample) in samples.enumerated() { channel[frame] = sample }
        return buffer
    }

    static func temporaryDirectory(_ name: String) -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

/// Selects a fresh guest profile, as a first launch does, and restores the previous one afterwards.
@MainActor
struct PichiMeetingGuestProfile {
    private let previous = PrivateProfileStorage.current
    private let previousAdmitted = PrivateProfileStorage.acceptsNewWork

    /// `composingAccount` builds the account service first, as the app does at launch. A meeting's result
    /// page shows the account's cloud status, and composing that service closes profile admission until a
    /// profile opens; composed later, it would close admission in the middle of a test.
    init(composingAccount: Bool = false) throws {
        if composingAccount { _ = AppServices.shared.accountSession }
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
    }

    func restore() {
        PrivateProfileStorage.select(self.previous)
        if !self.previousAdmitted { PrivateProfileStorage.closeAdmission() }
    }
}

/// Ends an application-modal alert that a failed test left open, so the run cannot hang on it. SwiftUI
/// presents alerts as window sheets, which `PichiMeetingUIHost.close()` ends; this covers a modal fallback.
@MainActor
final class PichiModalWatchdog {
    private var timer: Timer?

    init(timeout: TimeInterval = 15) {
        let deadline = Date().addingTimeInterval(timeout)
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                if Date() > deadline, NSApp.modalWindow != nil { NSApp.abortModal() }
            }
        }
        // Common modes include the modal panel mode, where a modal session runs.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        self.timer?.invalidate()
        self.timer = nil
        if NSApp.modalWindow != nil { NSApp.abortModal() }
    }
}

/// Saves the listed user defaults and puts them back, so a view that persists a choice leaves no trace.
struct PichiDefaultsSnapshot {
    private let defaults: UserDefaults
    private let values: [String: Any?]

    init(_ defaults: UserDefaults, keys: [String]) {
        self.defaults = defaults
        self.values = Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.object(forKey: $0)) })
    }

    func restore() {
        for (key, value) in self.values {
            if let value { self.defaults.set(value, forKey: key) } else { self.defaults.removeObject(forKey: key) }
        }
    }
}

/// The player at the lower edge of a transcript's page, as an assistive app reads it. `PichiHostedAccessibility.turnOn(for:)`
/// comes before the first look.
extension PichiMeetingUIHost {
    var player: NSObject? { AccessibilityTree.element("transcript.player", under: self.view) }

    /// What the player says of itself: its buttons and the mark of an estimate.
    func playerSays(_ text: String) -> Bool {
        self.player.map { AccessibilityTree.texts(under: $0).contains(AppLocalization.text(text)) } ?? false
    }

    /// The whole second it has reached. The length of the sound stands beside it and is never smaller.
    var playerSecond: Int? {
        guard let player = self.player else { return nil }
        return AccessibilityTree.texts(under: player).compactMap { text in
            let parts = (text.components(separatedBy: " / ").first ?? "").split(separator: ":").compactMap { Int($0) }
            return parts.count == 2 ? parts[0] * 60 + parts[1] : nil
        }.min()
    }

    func closePlayer() async throws {
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element("transcript.player.close", under: self.view), self.dump()))
        await self.settle(timeout: 2) { self.player == nil }
        XCTAssertNil(self.player, self.dump())
    }
}

// MARK: - Coordinator doubles, copies of the private ones in MeetingCalendarOwnershipPichiTests.swift

final class PichiMeetingUIStubCapture: MeetingCaptureControlling, @unchecked Sendable {
    private(set) var pauses: [Bool] = []
    func setPaused(_ paused: Bool) { self.pauses.append(paused) }
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?
    /// Delivers a capture event to the recording started last.
    private(set) var emit: (@Sendable (MeetingCaptureEvent) -> Void)?
    /// Runs where the real capture opens the microphone.
    var onStart: (@MainActor () -> Void)?

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.emit = eventHandler
        await self.onStart?()
        return self.startResult
    }

    /// Capture stops when asked, after the recording started, whenever the test prepared the tracks.
    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        MeetingCaptureStopResult(tracks: self.stopResult?.tracks ?? [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

@MainActor
final class PichiMeetingUIStubProcessing: MeetingProcessingControlling {
    /// While true, transcription waits in its first stage until `finish()` or cancellation.
    var isHeld = false
    /// These meetings wait too, also after `finish(holding:)` released another one.
    private var heldSessionIDs: Set<MeetingSessionID> = []
    var failure: Error?
    /// What is said in the next recordings.
    var spoken: [String] = []
    private var held: CheckedContinuation<Void, Never>?

    func finish(holding sessionIDs: Set<MeetingSessionID> = []) {
        self.isHeld = false
        self.heldSessionIDs = sessionIDs
        self.held?.resume()
        self.held = nil
    }

    private func waitWhileHeld(_ sessionID: MeetingSessionID) async throws {
        guard self.isHeld || self.heldSessionIDs.contains(sessionID) else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { self.held = continuation }
            }
        } onCancel: {
            Task { @MainActor in
                self.held?.resume()
                self.held = nil
            }
        }
        try Task.checkCancellation()
    }

    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        progress(.transcribing)
        try await self.waitWhileHeld(session.id)
        if let failure = self.failure { throw failure }
        let transcribed = PichiMeetingUIFixtures.withTranscript(session, texts: self.spoken)
        return MeetingProcessingResult(
            speakers: self.spoken.isEmpty ? [] : transcribed.speakers,
            segments: transcribed.transcriptSegments,
            attempt: MeetingProcessingAttempt(
                id: UUID(), startedAt: Date(), completedAt: Date(), stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion, asrProvider: nil, asrModel: nil,
                diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil
            )
        )
    }
}

@MainActor
final class PichiMeetingUIStubArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async {}
}

/// A calendar with fixed events and access, recording access requests. It never reads Apple Calendar.
final class PichiMeetingUIFakeCalendar: MeetingCalendarProviding, @unchecked Sendable {
    var currentAccess: MeetingCalendarAccess
    var fixedEvents: [MeetingCalendarEvent]
    var fixedCalendars: [MeetingCalendarSource] = []
    private(set) var accessRequests = 0

    init(access: MeetingCalendarAccess, events: [MeetingCalendarEvent] = []) {
        self.currentAccess = access
        self.fixedEvents = events
    }

    func access() -> MeetingCalendarAccess { self.currentAccess }

    func requestAccess() async throws -> Bool {
        self.accessRequests += 1
        return self.currentAccess == .granted
    }

    func calendars() -> [MeetingCalendarSource] { self.fixedCalendars }

    func events(from start: Date, to end: Date, excludingCalendarIDs: Set<String>) -> [MeetingCalendarEvent] {
        self.fixedEvents
    }
}

/// Speech settings for a coordinator double that records English meetings. Start admission checks the selected
/// model against the meeting's language before any double runs, so the test host's own selection must not decide
/// it: with fresh preferences, as on the CI runner, the host selects the packaged Russian-only model, and an
/// English recording then starts with its transcription deferred. One suite serves every run, so runs add no
/// preferences domain of their own.
@MainActor
enum PichiMeetingEnglishSpeechSettings {
    static func make() throws -> SettingsStore {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PichiMeetingEnglishSpeechSettings"))
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        return settings
    }
}

@MainActor
enum PichiMeetingUICoordinators {
    /// A coordinator over a temporary store whose capture, processing and calendar are doubles.
    /// Meetings are never named by the Mac's own model here; a test that names them passes its own generator.
    static func make(store: MeetingSessionStore, capture: PichiMeetingUIStubCapture = PichiMeetingUIStubCapture(),
                     processing: PichiMeetingUIStubProcessing? = nil,
                     calendar: PichiMeetingUIFakeCalendar? = nil,
                     titleGenerator: @escaping MeetingTitleGenerator = { _ in throw MeetingTitleGeneration.Failure.unavailable }
    ) throws -> MeetingSessionCoordinator {
        let calendarEnabled = calendar != nil
        return MeetingSessionCoordinator(
            store: store, capture: capture, processing: processing ?? PichiMeetingUIStubProcessing(), audioArbiter: PichiMeetingUIStubArbiter(),
            settings: try PichiMeetingEnglishSpeechSettings.make(),
            prepareRegisteredSpeakerResources: { _ in },
            registeredModelsExistOnDisk: { _ in nil },
            calendarProvider: calendar ?? PichiMeetingUIFakeCalendar(access: .denied),
            isCalendarEnabled: { calendarEnabled },
            readCallLink: { _ in nil },
            calendarRetryDelays: [],
            titleGenerator: titleGenerator
        )
    }

    static func microphoneTrack() -> MeetingAudioTrack {
        let chunk = MeetingAudioChunk(id: UUID(), sequence: 0, relativeFilePath: "tracks/microphone/chunk_0.caf",
                                      presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
                                      presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
                                      discontinuities: [], sha256: "abc123", byteCount: 128, finalizationState: .finalized)
        return MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic", format: nil,
                                 timebase: PichiMeetingUIFixtures.timebase, health: .waiting, chunks: [chunk])
    }
}
