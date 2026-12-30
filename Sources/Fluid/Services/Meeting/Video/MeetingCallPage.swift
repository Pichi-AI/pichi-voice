import CoreGraphics
import CoreMedia

/// The page of a call in a browser window: the exact element that showed it, not only its address.
/// The address stays in memory. It is never logged or saved.
nonisolated struct MeetingCallPage: Equatable {
    let window: MeetingCallWindow
    let document: String
    let version: MeetingAXDocumentVersion
    /// Empty until a check of the page gives them.
    var windowSize = CGSize.zero
    /// The page inside its window, from the top left corner.
    var area = CGRect.zero

    func isSamePage(as other: Self) -> Bool {
        self.window.isSameWindow(as: other.window) && self.document == other.document && self.version == other.version
    }
}

nonisolated enum MeetingCallPageReading: Equatable, Sendable {
    case shown(windowSize: CGSize, area: CGRect)
    case elsewhere
    case unanswered
}

/// The page was as the reading says at some moment between the two times.
nonisolated struct MeetingCallPageCheck: Sendable {
    let reading: MeetingCallPageReading
    let begunAt: CMTime
    let endedAt: CMTime
}
