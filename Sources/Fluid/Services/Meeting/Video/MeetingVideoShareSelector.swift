import CoreGraphics

/// A window from the system's list. Frames of windows and monitors are in the same global points.
nonisolated struct MeetingVideoListedWindow: Equatable {
    let window: MeetingVideoWindow
    let layer: Int
    let frame: CGRect
    let title: String?
    let isOnScreen: Bool
}

nonisolated struct MeetingVideoMonitor: Equatable {
    let displayID: UInt32
    let frame: CGRect
}

/// A program of the call and the title of the frame that it draws around what is shared.
nonisolated struct MeetingVideoSharingProgram: Equatable {
    let processID: Int32
    let bundleIdentifier: String
    let frameTitle: String
}

/// What to record while the user shares a window or a screen: the program of the call hides its window
/// and draws a frame around what is shared. Any doubt means nil, never a screen that is not shared.
nonisolated enum MeetingVideoShareSelector {
    static let tolerance: CGFloat = 3

    static func source(
        callWindow: MeetingVideoWindow?,
        programs: [MeetingVideoSharingProgram],
        current: MeetingVideoSource?,
        windows: [MeetingVideoListedWindow],
        monitors: [MeetingVideoMonitor]
    ) -> MeetingVideoSource? {
        let visible = windows.filter(\.isOnScreen)
        if let callWindow, visible.contains(where: { $0.window.isSameWindow(as: callWindow) }) { return nil }
        let frames = programs.flatMap { program in
            visible.filter { $0.window.processID == program.processID && $0.title == program.frameTitle }.map { (program, $0.frame) }
        }
        guard frames.count == 1 else { return nil }
        let (program, frame) = frames[0]

        let shareable = visible.filter { $0.layer == 0 && $0.window.processID != program.processID }
        let matching = shareable.filter { self.matches($0.frame, frame) }
        let kept: MeetingVideoWindow? = if case let .window(window) = current { window } else { nil }
        if matching.count == 1 {
            let found = matching[0].window
            return kept?.isSameWindow(as: found) == true ? current : .window(found)
        }

        let shared = monitors.filter { self.matches($0.frame, frame) }
        if shared.count == 1 {
            return .display(.init(
                displayID: shared[0].displayID,
                callProcessID: program.processID,
                callBundleIdentifier: program.bundleIdentifier
            ))
        }

        // The frame lags behind a window that is being moved.
        if let kept, shareable.contains(where: { $0.window.isSameWindow(as: kept) }) { return current }
        return nil
    }

    private static func matches(_ first: CGRect, _ second: CGRect) -> Bool {
        abs(first.minX - second.minX) <= self.tolerance && abs(first.minY - second.minY) <= self.tolerance
            && abs(first.maxX - second.maxX) <= self.tolerance && abs(first.maxY - second.maxY) <= self.tolerance
    }
}
