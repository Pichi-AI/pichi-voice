import ActivityKit
import Foundation

/// The single data contract between the app and its Live Activity extension, compiled into both.
/// The extension cannot read the app's interface language, imported appearance or settings, so the
/// app resolves copy, product name, accent and type design once per recording. The extension only
/// renders these values and has no String Catalog, brand package or settings of its own.
nonisolated struct MobileRecordingActivityAttributes: ActivityAttributes, Sendable {
    /// The timer anchor is the session's own start, so the system counts without app updates.
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var startedAt: Date
        /// Optional so that an activity of an earlier build still decodes and can be ended.
        var isPaused: Bool? = nil
    }

    /// Resolved sRGB components, so the extension never parses brand data.
    nonisolated struct Swatch: Codable, Hashable, Sendable {
        var red: Double
        var green: Double
        var blue: Double
    }

    /// The shared typography's system design choice for one text role.
    nonisolated enum TypeDesign: String, Codable, Hashable, Sendable {
        case standard
        case serif
        case rounded
    }

    var sessionID: UUID
    var productName: String
    /// Shown while the app keeps the activity fresh.
    var liveStatus: String
    /// Shown once the system marks the activity stale: the process stopped refreshing it, so the
    /// recording cannot still be live.
    var interruptedStatus: String
    /// Shown while the system holds the microphone.
    var pausedStatus: String? = nil
    /// Empty when the status already says what is recorded.
    var meetingKind: String
    var accentLight: Swatch
    var accentDark: Swatch
    /// A packaged distribution asset that the extension also compiles. Nil for imported appearance,
    /// whose logo data stays inside the app.
    var markAsset: String?
    var titleDesign: TypeDesign
    var bodyDesign: TypeDesign
}
