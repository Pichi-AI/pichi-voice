import UIKit
import XCTest
@testable import PichiVoiceMobile

/// iOS closes an app that holds a background task when its time is up, so Pichi must never do that.
@MainActor
final class MobileBackgroundTimeTests: XCTestCase {
    /// The system's side: numbers the tasks, and keeps those that have not ended.
    @MainActor
    private final class FakeSystem {
        /// Tasks end on any thread.
        private final class Ended: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [UIBackgroundTaskIdentifier] = []
            var all: [UIBackgroundTaskIdentifier] { lock.withLock { ids } }
            func add(_ id: UIBackgroundTaskIdentifier) { lock.withLock { ids.append(id) } }
        }

        var remaining = TimeInterval.greatestFiniteMagnitude
        var refuses = false
        private(set) var begun: [String] = []
        private var expiries: [UIBackgroundTaskIdentifier: @MainActor () -> Void] = [:]
        private let ended = Ended()

        var open: [UIBackgroundTaskIdentifier: @MainActor () -> Void] {
            let ids = ended.all
            XCTAssertEqual(ids.count, Set(ids).count, "a task ends once")
            return expiries.filter { !ids.contains($0.key) }
        }

        var system: MobileBackgroundTime.System {
            .init(remaining: { self.remaining },
                  begin: { name, expire in
                      if self.refuses { return .invalid }
                      self.begun.append(name)
                      let id = UIBackgroundTaskIdentifier(rawValue: self.begun.count)
                      self.expiries[id] = expire
                      return id
                  },
                  end: { [ended] in ended.add($0) })
        }

        func warn() {
            for expire in open.values { expire() }
        }
    }

    private func waitUntilNothingIsHeld(_ fake: FakeSystem) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !fake.open.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(fake.open.isEmpty)
    }

    func testAllWorkSharesOneTaskUntilTheLastOfItIsDone() {
        let fake = FakeSystem()
        let time = MobileBackgroundTime(system: fake.system)
        let first = time.hold("first"), second = time.hold("second")
        XCTAssertEqual(fake.begun, ["first"])
        first()
        first()
        XCTAssertEqual(fake.open.count, 1, "the second still needs it")
        second()
        XCTAssertTrue(fake.open.isEmpty)
        let third = time.hold("third")
        XCTAssertEqual(fake.begun, ["first", "third"])
        third()
        XCTAssertTrue(fake.open.isEmpty)
    }

    /// Nothing is held a moment after the warning, and until then whoever held it can say goodbye. iOS gives no
    /// second warning, so a task begun after it ends by the clock.
    func testNoTaskIsHeldWhenTheTimeIsUp() async throws {
        let fake = FakeSystem()
        let time = MobileBackgroundTime(system: fake.system, checkEvery: .milliseconds(5))
        var goodbyes: [String] = []
        let words = time.hold("last words") {
            XCTAssertEqual(fake.open.count, 1, "Pichi still runs")
            goodbyes.append("last words")
        }
        fake.remaining = 5
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fake.open.count, 1, "there is time left")
        XCTAssertEqual(goodbyes, [])
        fake.warn()
        XCTAssertEqual(goodbyes, ["last words"])
        XCTAssertEqual(fake.open.count, 1, "what was said goodbye to has a moment to leave")
        // The task ends although the main thread is busy.
        let deadline = Date(timeIntervalSinceNow: 15)
        while !fake.open.isEmpty, Date() < deadline { usleep(5000) }
        XCTAssertTrue(fake.open.isEmpty)
        let events = time.hold("final events") { goodbyes.append("final events") }
        XCTAssertEqual(fake.begun, ["last words", "final events"])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(fake.open.count, 1, "what is left of the time can still be used")
        fake.remaining = 2.9
        try await waitUntilNothingIsHeld(fake)
        XCTAssertEqual(goodbyes.sorted(), ["final events", "last words", "last words"], "everybody who still holds it")

        // Somebody opens Pichi, and the work goes on.
        fake.remaining = .greatestFiniteMagnitude
        let anew = time.hold("last words")
        XCTAssertEqual(fake.begun.count, 3)
        words()
        events()
        XCTAssertEqual(fake.open.count, 1)
        anew()
        XCTAssertTrue(fake.open.isEmpty)
    }

    func testARefusedTaskChangesNothing() {
        let fake = FakeSystem()
        let time = MobileBackgroundTime(system: fake.system)
        fake.refuses = true
        let refused = time.hold("refused")
        XCTAssertTrue(fake.begun.isEmpty)
        fake.refuses = false
        let later = time.hold("later")
        XCTAssertEqual(fake.begun, ["later"])
        refused()
        XCTAssertEqual(fake.open.count, 1)
        later()
        XCTAssertTrue(fake.open.isEmpty)
    }

    /// The app's own link and server use it.
    func testTheSystemsOwnTaskBeginsAndEnds() {
        let time = MobileBackgroundTime(system: .application)
        let release = time.hold("Pichi test")
        release()
        XCTAssertGreaterThan(UIApplication.shared.backgroundTimeRemaining, 0)
    }
}
