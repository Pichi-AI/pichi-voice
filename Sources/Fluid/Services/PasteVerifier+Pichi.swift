import CoreGraphics
import Darwin

extension PasteVerifier {
    /// Counts since the Mac started. A held key counts once, a modifier alone does not count.
    nonisolated static func keysPressed() -> Int {
        Int(CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown))
    }

    /// Right Option, Fn or another modifier went down or up after the last counted key.
    nonisolated static func endsWithModifier() -> Bool {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .flagsChanged)
            < CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
    }

    nonisolated static func hasQuit(_ pid: pid_t) -> Bool {
        kill(pid, 0) != 0 && errno == ESRCH
    }
}
