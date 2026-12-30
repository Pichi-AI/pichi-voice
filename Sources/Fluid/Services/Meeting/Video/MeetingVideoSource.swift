import Foundation

nonisolated enum MeetingVideoSource: Equatable {
    case window(MeetingCallWindow)
    case display(MeetingVideoDisplay)
    /// Only the area of the page inside its browser window.
    case page(MeetingCallPage)
}

/// A whole monitor. The program of the call is here because its own windows are left out of the picture.
nonisolated struct MeetingVideoDisplay: Equatable {
    let displayID: UInt32
    let callProcessID: Int32
    let callBundleIdentifier: String
}
