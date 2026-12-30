#if os(macOS)
import ApplicationServices
import Foundation

/// Tells about changes in the windows of one program: of the foreground input owner while waiting for its connected UI,
/// or of the browser whose call page is recorded.
/// Keep AX messaging on a serial worker and its notification source on the main
/// run loop. The callback never dereferences a UI element or an unretained pointer.
@MainActor
final class MeetingPendingJoinFocus {
    private static var callbacks: [ObjectIdentifier: @MainActor (String) -> Void] = [:]
    private let queue = DispatchQueue(label: "meeting.pending-join.focus", qos: .userInitiated)
    private var registration: Registration?
    private var generation: UInt64 = 0
    private let register: @Sendable (Int32) -> Registration?

    init(register: @escaping @Sendable (Int32) -> Registration? = { Registration(pid: $0) }) {
        self.register = register
    }

    nonisolated static let joinNotifications = [
        kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXWindowCreatedNotification,
    ]
    nonisolated static let pageNotifications = [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification]
    /// Of the window itself: a timer in any tab can rename something of the browser every second.
    nonisolated static let pageWindowNotifications = [kAXTitleChangedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification]

    /// All of them or none: without one of them a tab could be opened and left unseen.
    static func forCallPage(in window: @escaping @Sendable () -> AXUIElement?) -> MeetingPendingJoinFocus {
        MeetingPendingJoinFocus { pid in
            window().flatMap { Registration(pid: pid, notifications: Self.pageNotifications, needsAll: true, window: $0) }
        }
    }

    nonisolated final class Registration: @unchecked Sendable {
        let observer: AXObserver

        init?(pid: Int32, notifications: [String] = MeetingPendingJoinFocus.joinNotifications, needsAll: Bool = false, window: AXUIElement? = nil) {
            guard AXIsProcessTrusted() else { return nil }
            var result: AXObserver?
            let callback: AXObserverCallback = { observer, _, notification, _ in
                let key = ObjectIdentifier(observer), name = notification as String
                MainActor.assumeIsolated { MeetingPendingJoinFocus.callbacks[key]?(name) }
            }
            let status = AXObserverCreate(pid, callback, &result)
            guard status == .success, let observer = result else { return nil }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.08)
            guard MeetingPendingJoinFocus.subscribe(to: notifications, needsAll: needsAll, { notification in
                AXObserverAddNotification(observer, app, notification as CFString, nil) == .success
            }) else { return nil }
            if let window {
                AXUIElementSetMessagingTimeout(window, 0.08)
                guard MeetingPendingJoinFocus.subscribe(to: MeetingPendingJoinFocus.pageWindowNotifications, needsAll: true, { notification in
                    AXObserverAddNotification(observer, window, notification as CFString, nil) == .success
                }) else { return nil }
            }
            self.observer = observer
        }
    }

    /// Some clients only signal the newly created main window. Register all
    /// supported notifications once per owner, even if an earlier one succeeds.
    nonisolated static func subscribe(to notifications: [String] = joinNotifications, needsAll: Bool = false, _ install: (String) -> Bool) -> Bool {
        let installed = notifications.filter(install)
        return needsAll ? installed.count == notifications.count : !installed.isEmpty
    }

    func observe(processID: Int32?, changed: @escaping @MainActor () -> Void) {
        self.observe(processID: processID, installed: { _ in }, changed: { _ in changed() })
    }

    func observe(processID: Int32?, installed: @escaping @MainActor (Bool) -> Void, changed: @escaping @MainActor (String) -> Void) {
        stop()
        guard let pid = processID, pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return installed(false) }
        let current = generation
        install(pid: pid, current: current, retry: true, installed: installed, changed: changed)
    }

    private func install(
        pid: Int32,
        current: UInt64,
        retry: Bool,
        installed: @escaping @MainActor (Bool) -> Void,
        changed: @escaping @MainActor (String) -> Void
    ) {
        queue.async { [weak self, register] in
            let registration = register(pid)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == current else { return }
                guard let registration else {
                    if retry {
                        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(350)) { [weak self] in
                            guard let self, self.generation == current else { return }
                            self.install(pid: pid, current: current, retry: false, installed: installed, changed: changed)
                        }
                    } else {
                        installed(false)
                    }
                    return
                }
                self.registration = registration
                Self.callbacks[ObjectIdentifier(registration.observer)] = changed
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
                installed(true)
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
