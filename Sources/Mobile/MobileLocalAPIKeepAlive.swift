import Foundation

/// Ends a recording whose app went silent. An app asks for this in its start link
/// (`keepalive_s`) and from then on gives a sign at least that often; without the parameter
/// nothing here runs. Time counts only while the app can reach Pichi: a server that closes or
/// restarts pauses the countdown, and the app gets the whole period again.
@MainActor
final class MobileLocalAPIKeepAlive {
    struct Watch: Equatable {
        let sessionID: UUID
        let app: MobileLocalAPI.Grant.ID
        var seconds: Int
    }

    private(set) var watch: Watch?
    /// The whole period passed without a sign. Called again after each further one, so a stop
    /// that failed is tried again.
    var onSilence: ((Watch) -> Void)?
    /// The app can give a sign now.
    var isReachable = false {
        didSet { if isReachable != oldValue { restart() } }
    }
    private var countdown: Task<Void, Never>?
    private let second: Duration
    private let now: () -> ContinuousClock.Instant
    private let sleep: (ContinuousClock.Instant) async -> Void

    /// Waking up later than this means that iOS had suspended Pichi, which then heard nothing.
    /// Short sleeps notice it at any point of the period, not only at its end.
    static let suspensionLimit: Duration = .seconds(10)
    static let longestSleep: Duration = .seconds(5)

    /// - Parameter second: shorter in tests.
    init(second: Duration = .seconds(1), now: @escaping () -> ContinuousClock.Instant = { .now },
         sleep: @escaping (ContinuousClock.Instant) async -> Void = {
             try? await Task.sleep(until: $0, tolerance: .seconds(1), clock: .continuous)
         }) {
        self.second = second
        self.now = now
        self.sleep = sleep
    }

    /// Starts counting for this recording, or starts over with the period given now.
    func begin(_ watch: Watch) {
        self.watch = watch
        restart()
    }

    func end() {
        watch = nil
        restart()
    }

    func seconds(of sessionID: UUID, for app: MobileLocalAPI.Grant.ID) -> Int? {
        guard let watch, watch.sessionID == sessionID, watch.app == app else { return nil }
        return watch.seconds
    }

    func restart() {
        countdown?.cancel()
        countdown = nil
        guard let watch, isReachable else { return }
        countdown = Task { @MainActor [weak self, now, sleep, period = second * watch.seconds] in
            var began = now()
            while !Task.isCancelled {
                let wake = min(began.advanced(by: period), now().advanced(by: Self.longestSleep))
                await sleep(wake)
                guard !Task.isCancelled else { return }
                let isSuspended = now() - wake > Self.suspensionLimit
                guard isSuspended || now() >= began.advanced(by: period) else { continue }
                began = now()
                if !isSuspended { self?.onSilence?(watch) }
            }
        }
    }
}
