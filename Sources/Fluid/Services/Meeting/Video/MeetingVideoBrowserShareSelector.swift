import CoreGraphics
import Foundation

/// What the page of a call shares, by the signs that its browser draws. The page itself stays visible meanwhile.
/// Any doubt means nil: the page is recorded, never a window or a screen that may not be shared.
nonisolated struct MeetingVideoBrowserShareSelector {
    /// Everything that is needed of one moment. Both lists are complete.
    struct Moment {
        let uptime: TimeInterval
        let windows: [MeetingVideoListedWindow]
        let monitors: [MeetingVideoMonitor]
        let systemVersion: Int
    }

    private struct Sharing {
        let barID: UInt32
        /// A window is shared, even after it is minimized or closed and its mark is gone.
        var hadMark = false
        var withoutMark: (since: TimeInterval, last: TimeInterval)?
    }

    /// The mark appears a little later than the bar.
    static let longestMarkDelay: TimeInterval = 2
    private static let longestGap: TimeInterval = 3
    private var sharing: Sharing?

    mutating func noAnswer() { self.sharing?.withoutMark = nil }

    mutating func source(
        page: MeetingCallPage,
        signs: MeetingBrowserSharingSigns,
        current: MeetingVideoSource?,
        at moment: Moment
    ) -> MeetingVideoSource? {
        let visible = moment.windows.filter(\.isOnScreen)
        let bars = visible.filter { $0.window.processID == page.window.processID && $0.layer == signs.barLayer }
        guard bars.count == 1 else {
            self.sharing = nil
            return nil
        }
        var sharing = self.sharing?.barID == bars[0].window.windowID ? self.sharing : nil
        sharing = sharing ?? Sharing(barID: bars[0].window.windowID)
        defer { self.sharing = sharing }
        guard let host = URLComponents(string: page.document)?.host, let title = bars[0].title, Self.names(host, in: title) else {
            sharing?.withoutMark = nil
            return nil
        }

        let ordinary = visible.filter { $0.layer == 0 }
        let marks = ordinary.filter { Self.isMark($0, signs) }
        guard marks.isEmpty else {
            sharing?.hadMark = true
            sharing?.withoutMark = nil
            return Self.window(with: marks, among: ordinary.filter { !Self.isMark($0, signs) }, signs, current: current)
        }
        guard sharing?.hadMark == false, moment.systemVersion >= signs.firstSystemWithMark, moment.monitors.count == 1 else {
            sharing?.withoutMark = nil
            return nil
        }
        var since = moment.uptime
        if let before = sharing?.withoutMark, moment.uptime - before.last <= Self.longestGap { since = before.since }
        sharing?.withoutMark = (since, moment.uptime)
        guard moment.uptime - since >= Self.longestMarkDelay else { return nil }
        return .display(.init(
            displayID: moment.monitors[0].displayID,
            callProcessID: page.window.processID,
            callBundleIdentifier: page.window.bundleIdentifier,
            hidesCall: false
        ))
    }

    private static func isMark(_ window: MeetingVideoListedWindow, _ signs: MeetingBrowserSharingSigns) -> Bool {
        abs(window.frame.width - signs.markSize.width) <= 1 && abs(window.frame.height - signs.markSize.height) <= 1
    }

    private static func window(
        with marks: [MeetingVideoListedWindow],
        among windows: [MeetingVideoListedWindow],
        _ signs: MeetingBrowserSharingSigns,
        current: MeetingVideoSource?
    ) -> MeetingVideoSource? {
        let marked = windows.filter { window in
            marks.contains { mark in
                mark.window.processID == window.window.processID
                    && abs(mark.frame.minX - window.frame.minX - signs.markOffset) <= MeetingVideoShareSelector.tolerance
                    && abs(mark.frame.minY - window.frame.minY - signs.markOffset) <= MeetingVideoShareSelector.tolerance
            }
        }
        let kept: MeetingCallWindow? = if case let .window(window) = current { window } else { nil }
        if marked.count == 1 {
            let found = marked[0].window
            return kept?.isSameWindow(as: found) == true ? current : .window(found)
        }
        // The mark lags behind a window that is being moved.
        guard marked.isEmpty, let kept, marks.contains(where: { $0.window.processID == kept.processID }),
              windows.contains(where: { $0.window.isSameWindow(as: kept) }) else { return nil }
        return current
    }

    /// The whole name, so that neither `evil-host` nor `host.example` passes. A language without spaces may write right after it.
    static func names(_ host: String, in title: String) -> Bool {
        let title = title.lowercased(), host = host.lowercased()
        var rest = title.startIndex..<title.endIndex
        while !host.isEmpty, let found = title.range(of: host, range: rest) {
            let before = title[..<found.lowerBound].last, after = title[found.upperBound...].prefix(2)
            let isEnd = switch after.first {
            case "."?: after.dropFirst().first.map { !$0.isLetter && !$0.isNumber } ?? true
            case ":"?: after.dropFirst().first?.isNumber != true
            case let next?: !Self.isPartOfName(next)
            case nil: true
            }
            if isEnd, before.map({ !Self.isPartOfName($0) && $0 != "." }) ?? true { return true }
            rest = found.upperBound..<title.endIndex
        }
        return false
    }

    private static func isPartOfName(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber) || character == "-" || character == "_"
    }
}
