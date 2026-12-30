#if os(macOS)
import CoreGraphics
import Foundation

/// What a browser and the system draw while a page shares a window or the screen. No text of it is known here: it is translated.
nonisolated struct MeetingBrowserSharingSigns: Sendable, Equatable {
    /// A bar with a stop button. Its title names the host of the page that shares.
    let barLayer: Int
    /// The system marks any captured window, for our own capture too, near its top left corner. The distance depends on the program.
    let markSize: CGSize
    let markDistance: ClosedRange<CGFloat>
    /// Covers the monitor that is being chosen until the bar appears. Not drawn when a window is chosen.
    let pickerBundleIdentifier: String
    let pickerLayer: Int
    /// Between two lists of windows that follow each other.
    let longestGap: TimeInterval
    /// A mark can come later than the bar.
    let markDelay: TimeInterval
    /// The signs of a shared screen are known from here on.
    let firstSystemWithPicker: Int
    /// While a tab is shared, a bar of this height is above every page, with buttons of this class.
    let tabBarHeight: CGFloat
    let tabButtonClass: String
    /// Above the shared tab and the page that shares it. Above any other tab there are more.
    let sharedTabButtons: Int
    /// A tab is chosen in a window of the browser without a page, with such a switch and at least so many buttons.
    let choiceToggleClass: String
    let choiceButtons: Int
    /// From the moment that window closes until the bar is there.
    let longestChoiceAge: TimeInterval
}

nonisolated struct MeetingCallPageBrowser: Sendable, Equatable {
    let bundleIdentifier: String
    /// Nil: video keeps to the page of the call.
    var sharing: MeetingBrowserSharingSigns?

    /// Observed in Chrome 159 on macOS 27: marks at 16 points in Finder, 10 in Chrome and 6 in Teams.
    static let chrome = Self(
        bundleIdentifier: "com.google.Chrome",
        sharing: .init(
            barLayer: 25,
            markSize: .init(width: 66, height: 20),
            markDistance: 3...19,
            pickerBundleIdentifier: "com.apple.controlcenter",
            pickerLayer: 498,
            longestGap: 2,
            markDelay: 0.5,
            firstSystemWithPicker: 27,
            tabBarHeight: 56,
            tabButtonClass: "MdTextButton",
            sharedTabButtons: 2,
            choiceToggleClass: "ToggleButton",
            choiceButtons: 2,
            longestChoiceAge: 2
        )
    )
}
#endif
