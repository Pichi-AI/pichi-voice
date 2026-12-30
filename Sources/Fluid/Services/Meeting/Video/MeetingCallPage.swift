import CoreGraphics
import CoreMedia

/// The page of a call in a browser window: the exact element that showed it, not only its address.
/// The address stays in memory. It is never logged or saved.
nonisolated struct MeetingCallPage: Equatable {
    let window: MeetingCallWindow
    let document: String
    let version: MeetingAXDocumentVersion
    var windowSize = CGSize.zero
    var area = CGRect.zero
    /// Set for a tab that the call shares. Its address is not read, so it has none here.
    var tabSigns: MeetingBrowserSharingSigns?

    func isSamePage(as other: Self) -> Bool {
        self.window.isSameWindow(as: other.window) && self.document == other.document && self.version == other.version
    }
}

nonisolated enum MeetingCallPageReading: Equatable, Sendable {
    case shown(windowSize: CGSize, area: CGRect)
    case elsewhere
    case unanswered

    /// The gate wants a place of whatever it lets out. What a page shares has none.
    static let stillShared = Self.shown(windowSize: .init(width: 1, height: 1), area: .init(x: 0, y: 0, width: 1, height: 1))
}

/// The page was as the reading says at some moment between the two times.
nonisolated struct MeetingCallPageCheck: Sendable {
    let reading: MeetingCallPageReading
    let begunAt: CMTime
    let endedAt: CMTime
}
