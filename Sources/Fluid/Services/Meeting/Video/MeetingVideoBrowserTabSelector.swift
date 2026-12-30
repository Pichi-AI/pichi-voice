import Foundation

/// Which tab the page of a call shares. The user first chooses it in a window of the browser. The browser then puts a bar
/// above every page, and the one above the shared tab and the call differs from all others. Other bars look alike, so
/// without that window nothing counts as sharing. Any doubt means nil, and the page of the call is recorded.
nonisolated struct MeetingVideoBrowserTabSelector {
    private enum Phase {
        case idle
        case choosing(picker: UInt32, seenAt: TimeInterval, earlier: [MeetingCallPage])
        case chosen(at: TimeInterval, earlier: [MeetingCallPage])
        /// The call has its bar, and the shared tab has not been open yet.
        case sharing(earlier: [MeetingCallPage])
        /// No other tab takes its place without another choice.
        case shared(MeetingCallPage)
    }

    private static let mostReadings = 3

    private var phase = Phase.idle
    private var bareSince: TimeInterval?
    private var missingSince: TimeInterval?
    private var readings: [UInt32: Int] = [:]

    var isUrgent: Bool {
        switch self.phase {
        case .choosing, .chosen: true
        case .idle, .sharing, .shared: false
        }
    }

    /// Returns whether the windows have to be read: a new one can be where a tab is chosen, and then all until the sharing ends.
    mutating func note(_ windows: Set<UInt32>, sharesWindow: Bool, _ signs: MeetingBrowserSharingSigns, at time: TimeInterval) -> Bool {
        self.readings = self.readings.filter { windows.contains($0.key) }
        guard !sharesWindow else {
            self.phase = .idle
            return false
        }
        if case let .choosing(picker, seenAt, earlier) = self.phase {
            self.phase = windows.contains(picker) ? .choosing(picker: picker, seenAt: time, earlier: earlier) : .chosen(at: seenAt, earlier: earlier)
        }
        if case let .chosen(chosenAt, _) = self.phase, time - chosenAt > signs.longestChoiceAge { self.phase = .idle }
        guard case .idle = self.phase else { return true }
        return windows.contains { self.readings[$0, default: 0] < Self.mostReadings }
    }

    /// Nil when the browser gave no whole answer. The checks of the tab itself decide then.
    mutating func accept(
        _ read: MeetingBrowserWindows?,
        call: MeetingCallPage,
        _ windows: Set<UInt32>,
        _ signs: MeetingBrowserSharingSigns,
        at time: TimeInterval
    ) {
        for window in windows { self.readings[window] = read == nil ? self.readings[window, default: 0] + 1 : Self.mostReadings }
        guard let read else { return }
        let own = read.tabs.first { Self.isSameElement($0.page, call) }?.bar
        let shared = read.tabs.filter { !Self.isSameElement($0.page, call) && $0.bar == .ofSharing }.map(\.page)
        if self.isBare(read, call, own: own, signs, at: time) { return self.notePicker(read, windows, own: own, shared, at: time) }
        self.notePicker(read, windows, own: own, shared, at: time)
        switch self.phase {
        case let .chosen(_, earlier), let .sharing(earlier):
            guard own == nil || own == .ofSharing else { return }
            if own == .ofSharing { self.phase = .sharing(earlier: earlier) }
            let found = shared.filter { page in
                windows.contains(page.window.windowID) && !earlier.contains { Self.isSameElement($0, page) }
            }
            if found.count == 1 { self.phase = .shared(found[0]) }
        case .idle, .choosing, .shared: break
        }
    }

    /// The shared tab while it is open and in sight.
    mutating func tab(in read: MeetingBrowserWindows, _ windows: Set<UInt32>, _ signs: MeetingBrowserSharingSigns, at time: TimeInterval) -> MeetingCallPage? {
        guard case let .shared(page) = self.phase, windows.contains(page.window.windowID), self.bareSince == nil else { return nil }
        guard !read.tabs.contains(where: { $0.page.window.isSameWindow(as: page.window) }) else {
            self.missingSince = nil
            return read.tabs.contains { $0.page.isSamePage(as: page) && $0.bar == .ofSharing } ? page : nil
        }
        // The browser can leave a covered window out of its list for a moment.
        let missingSince = self.missingSince ?? time
        self.missingSince = missingSince
        return time - missingSince <= signs.longestGap ? page : nil
    }

    /// Only the call itself can choose, and only from a page without any bar: later nothing would tell the two bars apart.
    private mutating func notePicker(
        _ read: MeetingBrowserWindows,
        _ windows: Set<UInt32>,
        own bar: MeetingBrowserTab.Bar?,
        _ shared: [MeetingCallPage],
        at time: TimeInterval
    ) {
        guard let picker = read.pickers.first, read.pickers.count == 1, windows.contains(picker) else { return }
        var earlier = shared
        switch self.phase {
        case .choosing: return
        case let .shared(page):
            guard bar != nil else { return }
            earlier.removeAll { Self.isSameElement($0, page) }
        case .idle, .chosen, .sharing: guard bar == .absent else { return }
        }
        self.phase = .choosing(picker: picker, seenAt: time, earlier: earlier)
    }

    /// The bars are above all pages of the browser at once, so a page without one means that there is no sharing.
    private mutating func isBare(_ read: MeetingBrowserWindows, _ call: MeetingCallPage, own bar: MeetingBrowserTab.Bar?, _ signs: MeetingBrowserSharingSigns, at time: TimeInterval) -> Bool {
        var places = [call.window]
        switch self.phase {
        case .choosing:
            self.bareSince = nil
            return false
        case let .shared(page): places.append(page.window)
        case .idle, .chosen, .sharing: break
        }
        guard bar == .absent || bar == nil && read.tabs.contains(where: { tab in
            tab.bar == .absent && places.contains { $0.isSameWindow(as: tab.page.window) }
        }) else {
            self.bareSince = nil
            return false
        }
        let bareSince = self.bareSince ?? time
        self.bareSince = bareSince
        if time - bareSince >= signs.markDelay {
            self.phase = .idle
            self.bareSince = nil
        }
        return true
    }

    private static func isSameElement(_ page: MeetingCallPage, _ other: MeetingCallPage) -> Bool {
        page.version.frames.first == other.version.frames.first
    }
}
