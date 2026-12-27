#if os(macOS)
import ApplicationServices
import Foundation

/// One foreground input owner, only while waiting for its connected UI.
/// Keep AX messaging on a serial worker and its notification source on the main
/// run loop. The callback never dereferences a UI element or an unretained pointer.
@MainActor
final class MeetingPendingJoinFocus {
    private static var callbacks: [ObjectIdentifier: @MainActor () -> Void] = [:]
    private let queue = DispatchQueue(label: "meeting.pending-join.focus", qos: .userInitiated)
    private var registration: Registration?
    private var generation: UInt64 = 0
    private let register: @Sendable (Int32) -> Registration?

    init(register: @escaping @Sendable (Int32) -> Registration? = { Registration(pid: $0) }) {
        self.register = register
    }

    nonisolated final class Registration: @unchecked Sendable {
        let observer: AXObserver

        init?(pid: Int32) {
            guard AXIsProcessTrusted() else { return nil }
            var result: AXObserver?
            let callback: AXObserverCallback = { observer, _, _, _ in
                let key = ObjectIdentifier(observer)
                MainActor.assumeIsolated { MeetingPendingJoinFocus.callbacks[key]?() }
            }
            let status = AXObserverCreate(pid, callback, &result)
            guard status == .success, let observer = result else { return nil }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.08)
            guard MeetingPendingJoinFocus.subscribe({ notification in
                AXObserverAddNotification(observer, app, notification as CFString, nil) == .success
            }) else { return nil }
            self.observer = observer
        }
    }

    /// Some clients only signal the newly created main window. Register all
    /// supported notifications once per owner, even if an earlier one succeeds.
    nonisolated static func subscribe(_ install: (String) -> Bool) -> Bool {
        var available = false
        for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                     kAXMainWindowChangedNotification, kAXWindowCreatedNotification] {
            if install(name as String) { available = true }
        }
        return available
    }

    func observe(processID: Int32?, changed: @escaping @MainActor () -> Void) {
        stop()
        guard let pid = processID, pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return }
        let current = generation
        install(pid: pid, current: current, retry: true, changed: changed)
    }

    private func install(pid: Int32, current: UInt64, retry: Bool, changed: @escaping @MainActor () -> Void) {
        queue.async { [weak self, register] in
            let registration = register(pid)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == current else { return }
                guard let registration else {
                    if retry {
                        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                            guard let self, self.generation == current else { return }
                            self.install(pid: pid, current: current, retry: false, changed: changed)
                        }
                    }
                    return
                }
                self.registration = registration
                Self.callbacks[ObjectIdentifier(registration.observer)] = changed
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
            }
        }
    }

    func stop() {
        generation &+= 1
        guard let registration else { return }
        Self.callbacks.removeValue(forKey: ObjectIdentifier(registration.observer))
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
        self.registration = nil
        // AX automatically removes the notifications when its observer is released.
        queue.async { withExtendedLifetime(registration) {} }
    }

    isolated deinit { stop() }
}
#endif
