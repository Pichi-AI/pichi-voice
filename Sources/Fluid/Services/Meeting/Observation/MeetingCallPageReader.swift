#if os(macOS)
import ApplicationServices
import CoreMedia
import Foundation

nonisolated protocol MeetingCallPageElementReading: MeetingCommunicationAXHierarchyReading {
    mutating func windowDocument(_ window: Element) throws -> String?
    mutating func frame(_ element: Element) throws -> CGRect?
}

extension MeetingMuteControlLocator.Reader: MeetingCallPageElementReading {
    mutating func windowDocument(_ window: AXUIElement) throws -> String? { try self.string(window, kAXDocumentAttribute as String) }
}

extension MeetingCommunicationObservationReading {
    func readPage(_ page: MeetingCallPage, now: @escaping @Sendable () -> CMTime, completion: @escaping @Sendable (MeetingCallPageCheck) -> Void) {
        let time = now()
        completion(.init(reading: .unanswered, begunAt: time, endedAt: time))
    }

    func readWindows(of call: MeetingCallPage, _ signs: MeetingBrowserSharingSigns, completion: @escaping @Sendable (MeetingBrowserWindows?) -> Void) {
        completion(nil)
    }
}

/// Checks a page that the shared reader has found. It has a queue of its own: a picture waits for the answer,
/// and reading all the buttons of a call can take longer than that picture may wait.
final nonisolated class MeetingCallPageReader: @unchecked Sendable {
    typealias Surface = MeetingCommunicationAXHierarchy<AXUIElement>.Surface
    typealias Elements = (path: [AXUIElement], surface: Surface)

    private let queue = DispatchQueue(label: "meeting.call-page.ax", qos: .userInitiated)
    private var pinned: (page: MeetingCallPage, elements: Elements)?
    private var tabs: [(page: MeetingCallPage, window: AXUIElement)] = []
    /// Stays while the browser leaves its window out of the list.
    private var pinnedTab: (page: MeetingCallPage, window: AXUIElement)?

    func read(
        _ page: MeetingCallPage,
        now: @escaping @Sendable () -> CMTime,
        find: @escaping @Sendable () -> Elements?,
        completion: @escaping @Sendable (MeetingCallPageCheck) -> Void
    ) {
        self.queue.async {
            let begunAt = now(), reading = self.reading(of: page, find: find)
            completion(.init(reading: reading, begunAt: begunAt, endedAt: now()))
        }
    }

    func readWindows(of call: MeetingCallPage, _ signs: MeetingBrowserSharingSigns, completion: @escaping @Sendable (MeetingBrowserWindows?) -> Void) {
        self.queue.async {
            let found = MeetingBrowserTabTree.windows(of: call, signs)
            if let found { self.tabs = found.elements }
            completion(found?.windows)
        }
    }

    func invalidate() {
        self.queue.async {
            self.pinned = nil
            self.tabs = []
            self.pinnedTab = nil
        }
    }

    func window(of page: MeetingCallPage, find: () -> Elements?) -> AXUIElement? {
        self.queue.sync { page.tabSigns == nil ? self.elements(of: page, find: find)?.path.first : self.window(ofTab: page) }
    }

    private func window(ofTab page: MeetingCallPage) -> AXUIElement? {
        if let pinnedTab, pinnedTab.page.isSamePage(as: page) { return pinnedTab.window }
        guard let window = self.tabs.first(where: { $0.page.isSamePage(as: page) })?.window else { return nil }
        self.pinnedTab = (page, window)
        return window
    }

    private func elements(of page: MeetingCallPage, find: () -> Elements?) -> Elements? {
        if let pinned, pinned.page.isSamePage(as: page) { return pinned.elements }
        guard let elements = find(), elements.surface.document == page.document, elements.surface.documentVersion == page.version,
              elements.path.allSatisfy({ MeetingWindowFocus.owned($0, pid: page.window.processID) != nil }) else { return nil }
        self.pinned = (page, elements)
        return elements
    }

    private func reading(of page: MeetingCallPage, find: () -> Elements?) -> MeetingCallPageReading {
        guard AXIsProcessTrusted() else { return .unanswered }
        var reader = MeetingMuteControlLocator.Reader()
        if let signs = page.tabSigns {
            guard let window = self.window(ofTab: page), let element = page.version.frames.first else { return .unanswered }
            return (try? MeetingBrowserTabTree.reading(of: element, in: window, signs, reader: &reader)) ?? .unanswered
        }
        guard let elements = self.elements(of: page, find: find) else { return .unanswered }
        return (try? Self.reading(of: elements.surface, at: elements.path, reader: &reader)) ?? .unanswered
    }

    /// The address of the window comes first: it alone is read while another tab is open. The same address is not enough,
    /// so the page must also be the same element inside the window.
    static func reading<R: MeetingCallPageElementReading>(
        of surface: MeetingCommunicationAXHierarchy<R.Element>.Surface,
        at path: [R.Element],
        reader: inout R
    ) throws -> MeetingCallPageReading {
        guard let window = path.first, let page = path.last, path.count > 1, let document = surface.document,
              let shown = try reader.windowDocument(window), MeetingCommunicationAXProbe.documentIdentity(shown) == document else { return .elsewhere }
        for (parent, child) in zip(path, path.dropFirst()) {
            // The browser gives an incomplete tree while a bar appears above its pages.
            let children = try reader.children(parent)
            guard !children.isEmpty else { return .unanswered }
            guard children.contains(child) else { return .elsewhere }
        }
        guard try surface.stillOwnsFrames(reader: &reader) else { return .elsewhere }
        guard let windowFrame = try reader.frame(window), let pageFrame = try reader.frame(page) else { return .unanswered }
        return .shown(windowSize: windowFrame.size, area: pageFrame.offsetBy(dx: -windowFrame.minX, dy: -windowFrame.minY))
    }
}
#endif
