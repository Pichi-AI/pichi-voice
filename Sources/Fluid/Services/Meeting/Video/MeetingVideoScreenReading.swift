import AppKit
import CoreGraphics

/// Windows and monitors as the system lists them, without Accessibility. Nil means that the system gave no answer.
nonisolated enum MeetingVideoScreenReading {
    static func description(of window: MeetingCallWindow) -> [[String: Any]]? {
        var number = UnsafeRawPointer(bitPattern: UInt(window.windowID))
        guard let numbers = CFArrayCreate(nil, &number, 1, nil) else { return nil }
        return CGWindowListCreateDescriptionFromArray(numbers) as? [[String: Any]]
    }

    static func isOnScreen(_ window: MeetingCallWindow) -> Bool? {
        self.description(of: window).map { self.isOnScreen(window, in: $0) }
    }

    static func windows() -> [MeetingVideoListedWindow]? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return self.windows(in: rows) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }

    /// With minimized windows and those of other desktops.
    static func windows(ofProcess processID: Int32) -> [MeetingVideoListedWindow]? {
        guard let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return self.windows(in: rows.filter { self.number(kCGWindowOwnerPID, in: $0)?.int32Value == processID }) { _ in nil }
    }

    static func monitors() -> [MeetingVideoMonitor]? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 32), count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).map { .init(displayID: $0, frame: CGDisplayBounds($0)) }
    }

    /// The system leaves the flag out for a window that is not on screen.
    static func isOnScreen(_ window: MeetingCallWindow, in rows: [[String: Any]]) -> Bool {
        rows.contains { row in
            self.number(kCGWindowNumber, in: row)?.uint32Value == window.windowID
                && self.number(kCGWindowOwnerPID, in: row)?.int32Value == window.processID && self.isOnScreen(row)
        }
    }

    /// Each program is looked up once, however many windows it has. An unknown one gets an empty identifier.
    static func windows(in rows: [[String: Any]], bundleIdentifier: (Int32) -> String?) -> [MeetingVideoListedWindow] {
        var bundleIdentifiers: [Int32: String] = [:]
        return rows.compactMap { row in
            guard let windowID = self.number(kCGWindowNumber, in: row)?.uint32Value,
                  let processID = self.number(kCGWindowOwnerPID, in: row)?.int32Value,
                  let layer = self.number(kCGWindowLayer, in: row)?.intValue,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            let bundle = bundleIdentifiers[processID] ?? bundleIdentifier(processID) ?? ""
            bundleIdentifiers[processID] = bundle
            return .init(
                window: .init(windowID: windowID, processID: processID, bundleIdentifier: bundle),
                layer: layer,
                frame: frame,
                title: row[kCGWindowName as String] as? String,
                isOnScreen: self.isOnScreen(row)
            )
        }
    }

    private static func isOnScreen(_ row: [String: Any]) -> Bool { self.number(kCGWindowIsOnscreen, in: row)?.boolValue == true }

    private static func number(_ key: CFString, in row: [String: Any]) -> NSNumber? { row[key as String] as? NSNumber }
}
