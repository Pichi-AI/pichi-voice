import CoreGraphics
import Foundation

/// Which tab the page of a call shares. The browser then puts a bar above every page: with one button above the shared
/// tab and the call, with two above any other. Any doubt means nil, and the page of the call is recorded.
nonisolated struct MeetingVideoBrowserTabSelector {
    private enum CallBar { case absent, appeared(TimeInterval), shown, foreign }

    /// Where the page of the call begins in its window without the bar.
    private var restTop: CGFloat?
    private var top: CGFloat?
    private var grownSince: TimeInterval?
    private var callBar = CallBar.absent
    private var bareSince: TimeInterval?
    private var missingSince: TimeInterval?

    /// Until something pushes the page of the call down, the other windows are not read at all.
    var isExpected: Bool { self.grownSince != nil }

    /// Returns whether the page has just moved, so that the tabs are looked at before the browser opens the shared one.
    mutating func noteCall(top: CGFloat, _ signs: MeetingBrowserSharingSigns, at time: TimeInterval) -> Bool {
        let hasMoved = self.top != top
        self.top = top
        guard let restTop, top > restTop + 1 else {
            self.rest(at: top)
            return false
        }
        if self.grownSince == nil { self.grownSince = time }
        if abs(top - restTop - signs.tabBarHeight) <= 2 {
            switch self.callBar {
            case .absent, .appeared: self.callBar = .appeared(time)
            case .shown, .foreign: break
            }
        }
        return hasMoved
    }

    mutating func tab(
        in tabs: [MeetingBrowserTab],
        call: MeetingCallPage,
        current: MeetingCallPage?,
        onScreen: Set<UInt32>,
        _ signs: MeetingBrowserSharingSigns,
        at time: TimeInterval
    ) -> MeetingCallPage? {
        let isCall = { (tab: MeetingBrowserTab) in
            tab.page.window.isSameWindow(as: call.window) && tab.page.version.frames.first == call.version.frames.first
        }
        guard self.sharesTab(call: tabs.first(where: isCall)?.bar, tabs, in: call.window, signs, at: time) else { return nil }
        let found = tabs.filter { !isCall($0) && $0.bar == .single && onScreen.contains($0.page.window.windowID) }.map(\.page)
        guard found.count <= 1 else { return nil }
        if let found = found.first {
            self.callBar = .shown
            self.missingSince = nil
            if let current, current.isSamePage(as: found) { return current }
            return found
        }
        // The browser can leave a covered window out of its list for a moment.
        guard let current, onScreen.contains(current.window.windowID),
              !tabs.contains(where: { $0.page.window.isSameWindow(as: current.window) }) else { return nil }
        let missingSince = self.missingSince ?? time
        self.missingSince = missingSince
        return time - missingSince <= signs.longestGap ? current : nil
    }

    private mutating func sharesTab(
        call bar: MeetingBrowserTab.Bar?,
        _ tabs: [MeetingBrowserTab],
        in window: MeetingCallWindow,
        _ signs: MeetingBrowserSharingSigns,
        at time: TimeInterval
    ) -> Bool {
        switch bar {
        case .single?: self.callBar = .shown
        case .other?: self.callBar = .foreign
        case .absent?:
            // Something else moved the page, or the bar is still on its way.
            if let grownSince, time - grownSince >= signs.markDelay, let top { self.rest(at: top) }
            return false
        case nil:
            guard tabs.contains(where: { $0.bar == .absent && $0.page.window.isSameWindow(as: window) })
                || !tabs.isEmpty && tabs.allSatisfy({ $0.bar == .absent }) else {
                self.bareSince = nil
                break
            }
            let bareSince = self.bareSince ?? time
            self.bareSince = bareSince
            if time - bareSince >= signs.markDelay { self.callBar = .absent }
            return false
        }
        return switch self.callBar {
        case .shown: true
        case let .appeared(seenAt): time - seenAt <= signs.longestGap
        case .absent, .foreign: false
        }
    }

    private mutating func rest(at top: CGFloat) {
        self.restTop = top
        self.grownSince = nil
        self.callBar = .absent
        self.bareSince = nil
        self.missingSince = nil
    }
}
