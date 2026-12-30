#if os(macOS)
import CoreGraphics

/// What a browser draws while one of its pages shares a window or the screen. No text of it is known here: it is translated.
nonisolated struct MeetingBrowserSharingSigns: Sendable, Equatable {
    /// A bar with a stop button, a window of the browser. Its title names the host of the page that shares.
    let barLayer: Int
    /// A small window of the program whose window is shared, at the corner of that window.
    let markSize: CGSize
    let markOffset: CGFloat
    /// The first macOS where the mark is known. Without it a shared screen cannot be told from a shared window.
    let firstSystemWithMark: Int
}

nonisolated struct MeetingCallPageBrowser: Sendable, Equatable {
    let bundleIdentifier: String
    /// Nil: video keeps to the page of the call.
    var sharing: MeetingBrowserSharingSigns?

    static let chrome = Self(
        bundleIdentifier: "com.google.Chrome",
        sharing: .init(barLayer: 25, markSize: .init(width: 66, height: 20), markOffset: 16, firstSystemWithMark: 27)
    )
}
#endif
