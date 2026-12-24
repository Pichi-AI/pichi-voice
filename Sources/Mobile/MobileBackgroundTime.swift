import UIKit

/// The half a minute or so that iOS lets an app run on after it has left the screen.
///
/// iOS closes an app that still holds a background task when this time is up, instead of suspending it. It warns
/// some seconds before, but not about a task begun after the warning. So everything in Pichi that needs the time
/// shares one task, which ends soon after the warning, or by the clock when none came. Suspended, Pichi goes on
/// where it was as soon as somebody opens it.
@MainActor
final class MobileBackgroundTime {
    static let shared = MobileBackgroundTime(system: .application)

    struct System {
        /// Practically endless while Pichi is on screen.
        var remaining: @MainActor () -> TimeInterval
        var begin: @MainActor (String, @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier
        var end: @Sendable (UIBackgroundTaskIdentifier) -> Void

        static let application = System(
            remaining: { UIApplication.shared.backgroundTimeRemaining },
            begin: { name, expire in
                // Called on the main thread.
                UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { expire() } }
            },
            end: { UIApplication.shared.endBackgroundTask($0) })
    }

    /// The warning comes about five seconds before the end.
    static let lastSeconds: TimeInterval = 3
    /// For what the holders end when the time is up, such as open connections: it has to leave Pichi before iOS
    /// suspends it.
    static let farewell: TimeInterval = 0.5

    private let system: System
    private let checkEvery: Duration
    private var task = UIBackgroundTaskIdentifier.invalid
    /// What each holder still does when the time is up, before Pichi is suspended.
    private var holds: [UUID: @MainActor () -> Void] = [:]

    init(system: System, checkEvery: Duration = .milliseconds(250)) {
        self.system = system
        self.checkEvery = checkEvery
    }

    /// Asks for the time until the returned closure is called. iOS counts it anew each time Pichi has been on
    /// screen; if it ran out before, it has to be asked for again there. `timeIsUp` runs when it runs out.
    func hold(_ name: String, timeIsUp: @escaping @MainActor () -> Void = {}) -> @MainActor () -> Void {
        let hold = UUID()
        holds[hold] = timeIsUp
        if task == .invalid {
            task = system.begin(name) { [weak self] in self?.runOut() }
            if task != .invalid { watch(task) }
        }
        return { [weak self] in
            guard let self, self.holds.removeValue(forKey: hold) != nil, self.holds.isEmpty else { return }
            self.end()
        }
    }

    private func runOut() {
        guard task != .invalid else { return }
        let ended = task
        task = .invalid
        for timeIsUp in Array(holds.values) { timeIsUp() }
        // Not on the main thread: were it busy until the time is up, iOS would close Pichi.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Self.farewell) { [end = system.end] in end(ended) }
    }

    private func end() {
        guard task != .invalid else { return }
        let ended = task
        task = .invalid
        system.end(ended)
    }

    /// The first look comes a moment after the beginning, when iOS knows the time of the new task.
    private func watch(_ watched: UIBackgroundTaskIdentifier) {
        Task { [weak self, checkEvery] in
            while (try? await Task.sleep(for: checkEvery)) != nil, let self, self.task == watched {
                if self.system.remaining() < Self.lastSeconds { return self.runOut() }
            }
        }
    }
}
