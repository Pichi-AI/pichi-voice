import Foundation

nonisolated final class DebugLogger: @unchecked Sendable {
    static let shared = DebugLogger()
    private let lock = NSLock()
    private var storage: [String] = []
    var entries: [String] { self.lock.lock(); defer { self.lock.unlock() }; return self.storage }
    func clear() { self.lock.lock(); defer { self.lock.unlock() }; self.storage = [] }
    func debug(_ text: String, source: String) { self.record(text) }
    func info(_ text: String, source: String) { self.record(text) }
    func warning(_ text: String, source: String) { self.record(text) }
    func error(_ text: String, source: String) { self.record(text) }
    private func record(_ text: String) { self.lock.lock(); defer { self.lock.unlock() }; self.storage.append(text) }
}

@MainActor enum HotkeyInitializationTestClock {
    struct Wait {
        let id: UUID
        let nanoseconds: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }
    static var waits: [Wait] = []
    static var durations: [UInt64] = []
    static var cooperatesWithCancellation = false

    static func sleep(for duration: Duration) async throws {
        let (seconds, attoseconds) = duration.components
        try await self.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000))
    }

    static func sleep(nanoseconds: UInt64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            if self.cooperatesWithCancellation { try Task.checkCancellation() }
            try await withCheckedThrowingContinuation { continuation in
                self.durations.append(nanoseconds)
                self.waits.append(.init(id: id, nanoseconds: nanoseconds, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor in
                if self.cooperatesWithCancellation,
                   let index = self.waits.firstIndex(where: { $0.id == id }) {
                    self.waits.remove(at: index).continuation.resume(throwing: CancellationError())
                }
            }
        }
    }
    static func release(_ id: UUID) {
        let index = self.waits.firstIndex { $0.id == id }!
        self.waits.remove(at: index).continuation.resume()
    }
    static func releaseAll() {
        let pending = self.waits
        self.waits = []
        for wait in pending { wait.continuation.resume() }
    }
    static func reset() {
        precondition(self.waits.isEmpty, "Every prior owner must have drained its test waits")
        self.durations = []
        self.cooperatesWithCancellation = false
        DebugLogger.shared.clear()
    }
}

@main @MainActor struct HotkeyInitializationTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        self.checks += 1
        precondition(condition(), message)
    }
    static func settle() async { for _ in 0..<100 { await Task.yield() } }
    static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        preconditionFailure("The production task failed to reach the expected deterministic boundary")
    }
    static func finish(_ manager: GlobalHotkeyManager) async {
        let initial = manager.initializationTask
        let health = manager.healthCheckTask
        initial?.cancel()
        health?.cancel()
        for _ in 0..<3 {
            HotkeyInitializationTestClock.releaseAll()
            await self.settle()
        }
        await initial?.value
        await health?.value
        self.check(HotkeyInitializationTestClock.waits.isEmpty, "No retry or health wait survives cancellation")
    }

    static func releaseNext() async {
        await self.waitUntil { HotkeyInitializationTestClock.waits.count == 1 }
        HotkeyInitializationTestClock.release(HotkeyInitializationTestClock.waits[0].id)
        await self.settle()
    }

    static func testFiveAttemptsThenUnavailable() async {
        HotkeyInitializationTestClock.reset()
        let manager = GlobalHotkeyManager()
        manager.initializeWithDelay()
        self.check(manager.listenerStatus == .starting, "Settings says the listener is starting while attempts run")
        for _ in 0..<5 { await self.releaseNext() }
        self.check(manager.setupCount == 5, "Retries must stop at five setup calls; actual \(manager.setupCount)")
        self.check(HotkeyInitializationTestClock.durations == [1_500_000_000] + [UInt64](repeating: 500_000_000, count: 4),
                   "Launch waits once before the first attempt and then only between its five attempts")
        self.check(manager.listenerStatus == .unavailable && manager.healthCheckTask == nil && HotkeyInitializationTestClock.waits.isEmpty,
                   "Exhaustion must not claim ready or start health work")
        self.check(DebugLogger.shared.entries.filter { $0.contains("unavailable after five attempts") }.count == 1,
                   "Terminal exhaustion must be logged exactly once")

        // The Try again button in Settings asks for one more round.
        manager.setupResult = true
        manager.reinitialize()
        self.check(manager.listenerStatus == .starting && manager.resetCount == 1, "Another round starts from a clean modifier state")
        await self.releaseNext()
        self.check(manager.setupCount == 6 && manager.listenerStatus == .ready, "The listener can recover after every attempt failed")
        self.check(HotkeyInitializationTestClock.durations.suffix(2) == [0, 30_000_000_000],
                   "A requested round starts at once and success starts the health schedule")
        await self.finish(manager)
    }

    static func testEventualSuccessAndHealthRecovery() async {
        HotkeyInitializationTestClock.reset()
        let manager = GlobalHotkeyManager()
        manager.onSetup = { $0.setupCount == 3 }
        manager.initializeWithDelay(initialDelay: .zero)
        for _ in 0..<3 { await self.releaseNext() }
        self.check(manager.setupCount == 3 && manager.listenerStatus == .ready, "The successful third attempt commits readiness")
        self.check(HotkeyInitializationTestClock.durations == [0, 500_000_000, 500_000_000, 30_000_000_000],
                   "Success stops retries and starts the existing 30-second health schedule")
        await self.releaseNext()
        self.check(manager.recoverMouseCount == 1 && manager.setupCount == 3, "A healthy tap check only recovers mouse taps")

        manager.onSetup = nil
        manager.setupResult = true
        manager.tapEnabled = false
        let staleHealth = manager.healthCheckTask!
        await self.releaseNext()
        self.check(staleHealth.isCancelled && manager.listenerStatus == .starting, "A disabled tap hands over to a new round")
        await self.releaseNext()
        self.check(manager.setupCount == 4 && manager.listenerStatus == .ready, "The health check recovers a disabled tap")
        await self.waitUntil { HotkeyInitializationTestClock.waits.count == 1 }
        self.check(HotkeyInitializationTestClock.waits[0].nanoseconds == 30_000_000_000, "Exactly one health schedule remains")
        await self.finish(manager)
    }

    static func testRequestsDuringARoundOrWithAWorkingTapAreIgnored() async {
        HotkeyInitializationTestClock.reset()
        let manager = GlobalHotkeyManager()
        manager.initializeWithDelay(initialDelay: .zero)
        await self.waitUntil { HotkeyInitializationTestClock.waits.count == 1 }
        manager.reinitialize()
        manager.initializeWithDelay()
        await self.settle()
        self.check(HotkeyInitializationTestClock.waits.count == 1 && manager.resetCount == 0, "A round in progress is never doubled or restarted")

        manager.setupResult = true
        await self.releaseNext()
        await self.waitUntil { HotkeyInitializationTestClock.waits.count == 1 }
        let health = manager.healthCheckTask!
        manager.reinitialize()
        await self.settle()
        self.check(manager.setupCount == 1 && manager.listenerStatus == .ready && !health.isCancelled && manager.resetCount == 0,
                   "A working tap is left alone, with its health schedule")
        await self.finish(manager)
    }

    static func testCancellationDuringInitialOrRetryWait() async {
        for cooperative in [false, true] {
        for initialWait in [true, false] {
            HotkeyInitializationTestClock.reset()
            HotkeyInitializationTestClock.cooperatesWithCancellation = cooperative
            let manager = GlobalHotkeyManager()
            manager.initializeWithDelay()
            if !initialWait { await self.releaseNext() }
            await self.waitUntil { HotkeyInitializationTestClock.waits.count == 1 }
            let setupBefore = manager.setupCount
            let task = manager.initializationTask!
            task.cancel()
            if cooperative { await self.waitUntil { HotkeyInitializationTestClock.waits.isEmpty } }
            else { HotkeyInitializationTestClock.release(HotkeyInitializationTestClock.waits[0].id) }
            await task.value
            self.check(manager.setupCount == setupBefore, "Cancellation stops setup even if the scheduler resumes normally")
            self.check(manager.listenerStatus == .starting && manager.healthCheckTask == nil, "A canceled wait cannot commit a result or health state")
            self.check(HotkeyInitializationTestClock.waits.isEmpty, "The same owned task includes the retry wait")
            await self.finish(manager)
        }
        }
    }

    static func testTeardownDoesNotRetainRetryOwner() async {
        for cooperative in [false, true] {
            HotkeyInitializationTestClock.reset()
            HotkeyInitializationTestClock.cooperatesWithCancellation = cooperative
            var manager: GlobalHotkeyManager? = GlobalHotkeyManager()
            weak let weakManager = manager
            manager?.initializeWithDelay(initialDelay: .zero)
            await self.releaseNext()
            await self.waitUntil { HotkeyInitializationTestClock.waits.count == 1 }
            let task = manager!.initializationTask!
            manager = nil
            self.check(weakManager == nil, "Retry waiting must not retain the manager and postpone its deinit")
            self.check(task.isCancelled, "Actual production deinit cancels the retained initialization owner")
            await self.settle()
            HotkeyInitializationTestClock.releaseAll()
            await task.value
            self.check(HotkeyInitializationTestClock.waits.isEmpty, "Teardown leaves no continuing retry")
        }
    }

    static func main() async {
        await self.testFiveAttemptsThenUnavailable()
        await self.testEventualSuccessAndHealthRecovery()
        await self.testRequestsDuringARoundOrWithAWorkingTapAreIgnored()
        await self.testCancellationDuringInitialOrRetryWait()
        await self.testTeardownDoesNotRetainRetryOwner()
        print("Hotkey initialization: \(self.checks) checks passed; production lifecycle/real Task cancellation, five attempts/eventual success/another round/teardown; no event taps, permissions, UI or hardware")
    }
}
