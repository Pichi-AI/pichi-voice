#if os(macOS)
import ApplicationServices
import CoreGraphics
import Foundation

/// The page that one window of the browser shows, and the bar above it that tells of a shared tab.
nonisolated struct MeetingBrowserTab: Equatable {
    enum Bar { case absent, single, other }

    let page: MeetingCallPage
    let bar: Bar
}

nonisolated protocol MeetingBrowserTabElementReading: MeetingCallPageElementReading {
    mutating func classes(_ element: Element) throws -> [String]
}

extension MeetingMuteControlLocator.Reader: MeetingBrowserTabElementReading {}

/// Reads the frame of the browser around a page: never the page itself, an address, a tab title or a label.
nonisolated enum MeetingBrowserTabTree {
    struct Found<Element> {
        let page: Element
        let bar: MeetingBrowserTab.Bar
        let windowFrame: CGRect
        let pageFrame: CGRect

        var reading: MeetingCallPageReading {
            .shown(windowSize: self.windowFrame.size, area: self.pageFrame.offsetBy(dx: -self.windowFrame.minX, dy: -self.windowFrame.minY))
        }
    }

    enum Failure: Error { case unclear }

    /// Nil for a window without a page. An incomplete tree could hide a second button, so it is an error.
    static func read<R: MeetingBrowserTabElementReading>(
        _ window: R.Element,
        _ signs: MeetingBrowserSharingSigns,
        reader: inout R
    ) throws -> Found<R.Element>? {
        var pending = [(node: window, depth: 0)], pages: [R.Element] = [], buttons: [R.Element] = []
        while let (node, depth) = pending.popLast() {
            switch try reader.role(node) {
            case "AXWebArea":
                pages.append(node)
            case "AXButton":
                if try reader.classes(node).contains(signs.tabButtonClass) { buttons.append(node) }
            case "AXTabGroup", "AXTextField", "AXTextArea", "AXComboBox", "AXImage", "AXStaticText", "AXMenu", "AXMenuBar":
                continue
            case "AXToolbar":
                guard let height = try reader.frame(node)?.height, abs(height - signs.tabBarHeight) <= 2 else { continue }
                fallthrough
            default:
                guard depth < 24 else { throw Failure.unclear }
                pending += try reader.children(node).map { ($0, depth + 1) }
            }
        }
        guard let page = pages.first else { return nil }
        guard pages.count == 1, let windowFrame = try reader.frame(window), let pageFrame = try reader.frame(page) else { throw Failure.unclear }
        let bar = CGRect(x: windowFrame.minX, y: pageFrame.minY - signs.tabBarHeight, width: windowFrame.width, height: signs.tabBarHeight)
        var above: [CGRect] = []
        for button in buttons {
            guard let frame = try reader.frame(button) else { throw Failure.unclear }
            if frame.midY < pageFrame.minY { above.append(frame) }
        }
        let isSingle = above.count == 1 && bar.insetBy(dx: -2, dy: -2).contains(above[0])
        return .init(page: page, bar: above.isEmpty ? .absent : isSingle ? .single : .other, windowFrame: windowFrame, pageFrame: pageFrame)
    }

    /// Another page or another bar in the window: this tab is not shown or not shared any more.
    static func reading<R: MeetingBrowserTabElementReading>(
        of page: R.Element,
        in window: R.Element,
        _ signs: MeetingBrowserSharingSigns,
        reader: inout R
    ) throws -> MeetingCallPageReading {
        guard let found = try self.read(window, signs, reader: &reader) else { return .unanswered }
        return found.page == page && found.bar == .single ? found.reading : .elsewhere
    }

    /// One budget for all windows. Nil when any of them gives no clear answer: it could show a second shared tab.
    static func tabs(of call: MeetingCallPage, _ signs: MeetingBrowserSharingSigns) -> [(tab: MeetingBrowserTab, window: AXUIElement)]? {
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
            var reader = MeetingMuteControlLocator.Reader(), tabs: [(tab: MeetingBrowserTab, window: AXUIElement)] = []
            let windows = try reader.elements(AXUIElementCreateApplication(processID), kAXWindowsAttribute as String)
            guard !windows.isEmpty else { return nil }
            for window in windows where MeetingWindowFocus.owned(window, pid: processID) != nil {
                guard let found = try self.read(window, signs, reader: &reader) else { continue }
                let title = try reader.string(window, kAXTitleAttribute as String)
                guard let known = MeetingMuteControlLocator.matchingWindow(
                    processID: processID,
                    frame: found.windowFrame,
                    title: title,
                    windows: listed
                ) else { return nil }
                let page = MeetingCallPage(
                    window: .init(windowID: known.windowID, processID: processID, bundleIdentifier: bundle),
                    document: "",
                    version: .init(urlFingerprint: 0, frames: [found.page]),
                    tabSigns: signs
                )
                tabs.append((.init(page: page, bar: found.bar), window))
            }
            return tabs
        } catch { return nil }
    }
}
#endif
