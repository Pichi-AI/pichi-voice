import CoreGraphics
import Foundation

/// What the page of a call shares, by the signs around it. The page itself stays visible meanwhile.
/// Any doubt means nil: the page is recorded, never a window or a screen that may not be shared.
nonisolated struct MeetingVideoBrowserShareSelector {
    struct Moment {
        let uptime: TimeInterval
        let windows: [MeetingVideoListedWindow]
        let monitors: [MeetingVideoMonitor]
    }

    /// Outlives a list without the bar: the system can leave a window out once.
    private struct Bar {
        let screen: UInt32?
        /// Not made by this sharing.
        let earlierMarks: Set<UInt32>
        var sharesWindow = false
    }

    private enum Marked { case window(MeetingCallWindow), doubt, nothing }

    private var bars: [UInt32: Bar] = [:]
    private var picked: (screen: UInt32, uptime: TimeInterval)?
    private var marks: Set<UInt32> = []
    /// A mark belongs to one window for as long as it is there, wherever that window is moved.
    private var owners: [UInt32: MeetingCallWindow] = [:]

    mutating func source(
        page: MeetingCallPage,
        signs: MeetingBrowserSharingSigns,
        current: MeetingVideoSource?,
        at moment: Moment
    ) -> MeetingVideoSource? {
        let visible = moment.windows.filter(\.isOnScreen)
        self.notePicker(among: visible, signs, at: moment)
        let shown = visible.filter { $0.window.processID == page.window.processID && $0.layer == signs.barLayer }
        for bar in shown where self.bars[bar.window.windowID] == nil {
            let isRecent = self.picked.map { moment.uptime - $0.uptime <= signs.longestPickerAge } ?? false
            self.bars[bar.window.windowID] = Bar(screen: isRecent ? self.picked?.screen : nil, earlierMarks: self.marks)
            self.picked = nil
        }
        let marked = self.readMarks(among: visible, signs, callWindow: page.window)
        self.marks = Set(marked.keys)

        guard shown.count == 1, var bar = self.bars[shown[0].window.windowID],
              let host = URLComponents(string: page.document)?.host, let title = shown[0].title, Self.names(host, in: title) else { return nil }
        var windows: [MeetingCallWindow] = [], isDoubtful = false
        for (mark, found) in marked where !bar.earlierMarks.contains(mark) {
            switch found {
            case let .window(window): if !windows.contains(where: window.isSameWindow) { windows.append(window) }
            case .doubt: isDoubtful = true
            case .nothing: break
            }
        }
        if isDoubtful || !windows.isEmpty { bar.sharesWindow = true }
        self.bars[shown[0].window.windowID] = bar
        guard !isDoubtful, windows.count <= 1 else { return nil }
        if let window = windows.first {
            guard visible.contains(where: { $0.window.isSameWindow(as: window) }) else { return nil }
            if case let .window(kept) = current, kept.isSameWindow(as: window) { return current }
            return .window(window)
        }
        guard !bar.sharesWindow, let screen = bar.screen, moment.monitors.contains(where: { $0.displayID == screen }) else { return nil }
        return .display(.init(
            displayID: screen,
            callProcessID: page.window.processID,
            callBundleIdentifier: page.window.bundleIdentifier,
            hidesCall: false
        ))
    }

    private mutating func notePicker(among windows: [MeetingVideoListedWindow], _ signs: MeetingBrowserSharingSigns, at moment: Moment) {
        let pickers = windows.filter { $0.window.bundleIdentifier == signs.pickerBundleIdentifier && $0.layer == signs.pickerLayer }
        let screens = moment.monitors.filter { monitor in pickers.contains { $0.frame == monitor.frame } }
        guard !screens.isEmpty else { return }
        self.picked = screens.count == 1 ? (screens[0].displayID, moment.uptime) : nil
    }

    private mutating func readMarks(
        among windows: [MeetingVideoListedWindow],
        _ signs: MeetingBrowserSharingSigns,
        callWindow: MeetingCallWindow
    ) -> [UInt32: Marked] {
        let ordinary = windows.filter { $0.layer == 0 }, marks = ordinary.filter { Self.isMark($0, signs) }
        var found: [UInt32: Marked] = [:], owners: [UInt32: MeetingCallWindow] = [:]
        for mark in marks {
            let holders = ordinary.filter { !Self.isMark($0, signs) && Self.holds($0, mark, signs) }.map(\.window)
            let known = self.owners[mark.window.windowID]
            // Our capture of the page marks its window. Where another window has the same corner, the mark can be ours.
            let isOfCall = known?.isSameWindow(as: callWindow) ?? holders.contains { $0.isSameWindow(as: callWindow) }
            let owner = isOfCall ? callWindow : known ?? (holders.count == 1 ? holders[0] : nil)
            var answer = owner.map(Marked.window) ?? (holders.isEmpty ? .nothing : .doubt)
            if isOfCall { answer = .nothing }
            // For a moment a mark can stay behind the window that is being moved, but not at the corner of another one.
            if !isOfCall, let known, !holders.isEmpty, !holders.contains(where: known.isSameWindow) {
                answer = .doubt
            } else {
                owners[mark.window.windowID] = owner
            }
            found[mark.window.windowID] = answer
        }
        self.owners = owners
        return found
    }

    private static func isMark(_ window: MeetingVideoListedWindow, _ signs: MeetingBrowserSharingSigns) -> Bool {
        abs(window.frame.width - signs.markSize.width) <= 1 && abs(window.frame.height - signs.markSize.height) <= 1
    }

    private static func holds(_ window: MeetingVideoListedWindow, _ mark: MeetingVideoListedWindow, _ signs: MeetingBrowserSharingSigns) -> Bool {
        window.window.processID == mark.window.processID && signs.markDistance.contains(mark.frame.minX - window.frame.minX)
            && signs.markDistance.contains(mark.frame.minY - window.frame.minY)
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
