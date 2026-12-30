#if os(macOS)
import ApplicationServices
import CoreGraphics
import Foundation

/// The page that one window of the browser shows, and the bar above it that tells of a shared tab.
nonisolated struct MeetingBrowserTab: Equatable {
    enum Bar { case absent, ofSharing, other }

    let page: MeetingCallPage
    let bar: Bar
}

nonisolated struct MeetingBrowserWindows: Equatable {
    var tabs: [MeetingBrowserTab] = []
    /// Where the user chooses what to share.
    var pickers: Set<UInt32> = []
}

/// Every failure is an error here: an element that seems to have no children could hide a button.
nonisolated protocol MeetingBrowserTabElementReading {
    associatedtype Element: Equatable
    mutating func tabRole(_ element: Element) throws -> String
    mutating func tabChildren(_ element: Element) throws -> [Element]
    mutating func tabClasses(_ element: Element) throws -> [String]
    mutating func tabFrame(_ element: Element) throws -> CGRect?
}

extension MeetingMuteControlLocator.Reader: MeetingBrowserTabElementReading {
    private mutating func answer(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
        guard self.attributesRemaining > 0, ContinuousClock.now < self.deadline else { throw MeetingBrowserTabTree.Failure.unclear }
        self.attributesRemaining -= 1
        _ = AXUIElementSetMessagingTimeout(element, Self.timeout)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute as CFString, &value) {
        case .success: return value
        case .noValue, .attributeUnsupported: return nil
        default: throw MeetingBrowserTabTree.Failure.unclear
        }
    }

    mutating func tabRole(_ element: AXUIElement) throws -> String {
        try self.visit()
        guard let role = try self.answer(element, kAXRoleAttribute as String) as? String else { throw MeetingBrowserTabTree.Failure.unclear }
        return role
    }

    mutating func tabChildren(_ element: AXUIElement) throws -> [AXUIElement] {
        guard let value = try self.answer(element, kAXChildrenAttribute as String) else { return [] }
        guard let children = value as? [AXUIElement], children.count <= 256 else { throw MeetingBrowserTabTree.Failure.unclear }
        return children
    }

    mutating func tabClasses(_ element: AXUIElement) throws -> [String] { try self.answer(element, "AXDOMClassList") as? [String] ?? [] }

    mutating func tabFrame(_ element: AXUIElement) throws -> CGRect? {
        guard try self.answer(element, kAXPositionAttribute as String) != nil else { return nil }
        return try self.frame(element)
    }
}

/// Reads the frame of the browser around a page: never the page itself, an address, a tab title or a label.
nonisolated enum MeetingBrowserTabTree {
    enum Window<Element> {
        case page(Page<Element>)
        case picker
        case other
    }

    struct Page<Element> {
        let element: Element
        let bar: MeetingBrowserTab.Bar
        let windowFrame: CGRect
        let frame: CGRect

        var reading: MeetingCallPageReading {
            .shown(windowSize: self.windowFrame.size, area: self.frame.offsetBy(dx: -self.windowFrame.minX, dy: -self.windowFrame.minY))
        }
    }

    enum Failure: Error { case unclear }

    static func read<R: MeetingBrowserTabElementReading>(
        _ window: R.Element,
        _ signs: MeetingBrowserSharingSigns,
        reader: inout R
    ) throws -> Window<R.Element> {
        var pending = [(node: window, depth: 0)]
        var groups: [R.Element] = [], pages: [R.Element] = [], buttons: [R.Element] = [], hasToggle = false, hasToolbar = false
        while true {
            // The tabs of a browser window can be many, so only a dialog is searched inside such groups.
            if pending.isEmpty, pages.isEmpty, !hasToolbar, let group = groups.popLast() { pending = try reader.tabChildren(group).map { ($0, 1) } }
            guard let (node, depth) = pending.popLast() else {
                if groups.isEmpty || !pages.isEmpty || hasToolbar { break }
                continue
            }
            switch try reader.tabRole(node) {
            case "AXWebArea":
                pages.append(node)
            case "AXButton":
                if try reader.tabClasses(node).contains(signs.tabButtonClass) { buttons.append(node) }
            case "AXCheckBox":
                if try reader.tabClasses(node).contains(signs.choiceToggleClass) { hasToggle = true }
            case "AXTabGroup":
                groups.append(node)
            case "AXTextField", "AXTextArea", "AXComboBox", "AXImage", "AXStaticText", "AXMenu", "AXMenuBar", "AXList", "AXTable", "AXOutline":
                continue
            case "AXToolbar":
                hasToolbar = true
                guard let height = try reader.tabFrame(node)?.height, abs(height - signs.tabBarHeight) <= 2 else { continue }
                fallthrough
            default:
                guard depth < 24 else { throw Failure.unclear }
                pending += try reader.tabChildren(node).map { ($0, depth + 1) }
            }
        }
        guard let page = pages.first else {
            // A toolbar without a page is a browser window that was not read whole.
            guard !hasToolbar else { throw Failure.unclear }
            return hasToggle && buttons.count >= signs.choiceButtons ? .picker : .other
        }
        guard pages.count == 1, let windowFrame = try reader.tabFrame(window), let frame = try reader.tabFrame(page) else { throw Failure.unclear }
        let place = CGRect(x: windowFrame.minX, y: frame.minY - signs.tabBarHeight, width: windowFrame.width, height: signs.tabBarHeight)
        // A button without a frame counts too: not all buttons of the bar have to be visible.
        let above = try buttons.map { try reader.tabFrame($0) }.filter { $0.map { $0.midY < frame.minY } ?? true }
        let visible = above.compactMap(\.self), isRightAbove = !visible.isEmpty && visible.allSatisfy(place.insetBy(dx: -2, dy: -2).contains)
        let isOfSharing = above.count == signs.sharedTabButtons && isRightAbove
        return .page(.init(element: page, bar: above.isEmpty ? .absent : isOfSharing ? .ofSharing : .other, windowFrame: windowFrame, frame: frame))
    }

    /// Another page or another bar in the window: this tab is not shown or not shared any more.
    static func reading<R: MeetingBrowserTabElementReading>(
        of page: R.Element,
        in window: R.Element,
        _ signs: MeetingBrowserSharingSigns,
        reader: inout R
    ) throws -> MeetingCallPageReading {
        guard case let .page(found) = try self.read(window, signs, reader: &reader) else { return .unanswered }
        return found.element == page && found.bar == .ofSharing ? found.reading : .elsewhere
    }

    /// A small window of the call above all others has a page, but no tabs.
    static func isFloating(_ frame: CGRect, _ records: [[String: Any]], processID: Int32, listed: [MeetingMuteControlLocator.WindowDescriptor]) -> Bool {
        guard !listed.contains(where: { MeetingMuteControlLocator.sameWindow(frame, $0.frame) }) else { return false }
        return records.contains { row in
            guard (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                  let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue, layer != 0,
                  let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let other = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return MeetingMuteControlLocator.sameWindow(frame, other)
        }
    }

    /// One budget for all windows. Nil when any of them gives no clear answer: it could show a second shared tab.
    static func windows(
        of call: MeetingCallPage,
        _ signs: MeetingBrowserSharingSigns
    ) -> (windows: MeetingBrowserWindows, elements: [(page: MeetingCallPage, window: AXUIElement)])? {
        let processID = call.window.processID, bundle = call.window.bundleIdentifier
        let identity = MeetingApplicationIdentity(bundleIdentifier: bundle, processID: processID, displayName: bundle)
        guard AXIsProcessTrusted(),
              let records = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              let listed = MeetingCommunicationAXProbe.windowDescriptors(
                  records,
                  application: identity,
                  processID: processID,
                  boundWindowID: nil
              ) else { return nil }
        do {
            var reader = MeetingMuteControlLocator.Reader(), result = MeetingBrowserWindows(), elements: [(page: MeetingCallPage, window: AXUIElement)] = []
            let windows = try reader.elements(AXUIElementCreateApplication(processID), kAXWindowsAttribute as String)
            guard !windows.isEmpty else { return nil }
            for window in windows where MeetingWindowFocus.owned(window, pid: processID) != nil {
                guard let frame = try reader.tabFrame(window) else { return nil }
                if self.isFloating(frame, records, processID: processID, listed: listed) { continue }
                let found = try self.read(window, signs, reader: &reader)
                if case .other = found { continue }
                guard let windowID = MeetingMuteControlLocator.matchingWindow(
                    processID: processID,
                    frame: frame,
                    title: try reader.string(window, kAXTitleAttribute as String),
                    windows: listed
                )?.windowID else { return nil }
                guard case let .page(page) = found else {
                    result.pickers.insert(windowID)
                    continue
                }
                let tab = MeetingCallPage(
                    window: .init(windowID: windowID, processID: processID, bundleIdentifier: bundle),
                    document: "",
                    version: .init(urlFingerprint: 0, frames: [page.element]),
                    tabSigns: signs
                )
                result.tabs.append(.init(page: tab, bar: page.bar))
                elements.append((tab, window))
            }
            return (result, elements)
        } catch { return nil }
    }
}
#endif
