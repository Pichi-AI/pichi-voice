@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Loading the history decodes every saved meeting. Home asks for it on each visit and each return
/// to the app, so those requests share one load per 30 seconds and none of them is lost.
@MainActor
final class MeetingHistoryRefreshPacingTests: XCTestCase {
    private let loads = LoadCounter()
    private let pause = ManualPause()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeSnapshot() -> MeetingHistorySnapshot {
        MeetingHistorySnapshot(load: { [loads] in try await loads.load() },
                               now: { self.time }, pause: { [pause] in await pause.wait($0) })
    }

    func testReturningToTheAppRepeatedlyLoadsTheHistoryOnce() async {
        let snapshot = self.makeSnapshot()
        await snapshot.refreshIfStale()
        XCTAssertTrue(snapshot.hasLoaded, "The first visit loads at once")
        self.time += 10
        for _ in 0..<20 { await snapshot.refreshIfStale() }
        await self.pause.started(1)
        var count = await self.loads.count
        XCTAssertEqual(count, 1, "Twenty returns within 30 seconds decode nothing again")
        let waits = await self.pause.waits
        XCTAssertEqual(waits, [.seconds(20)], "They share one refresh at the end of the 30 seconds")

        // A meeting that finished meanwhile appears without another visit.
        self.time += 20
        await self.pause.finish()
        await self.settle { await self.loads.count == 2 }
        count = await self.loads.count
        XCTAssertEqual(count, 2)

        self.time += 30
        await snapshot.refreshIfStale()
        count = await self.loads.count
        XCTAssertEqual(count, 3, "After 30 seconds a visit loads at once again")
    }

    func testExplicitRefreshNeverWaitsAndCoversThePostponedOne() async {
        let snapshot = self.makeSnapshot()
        await snapshot.refreshIfStale()
        self.time += 5
        await snapshot.refreshIfStale()
        await self.pause.started(1)
        self.time += 5
        await snapshot.refresh()
        var count = await self.loads.count
        XCTAssertEqual(count, 2, "Try again and committed changes load at once")
        await self.pause.finish()
        await self.pause.started(2)
        count = await self.loads.count
        XCTAssertEqual(count, 2, "The postponed refresh waits for the rest of the newer 30 seconds")
        try? await snapshot.prepareForPrivateProfileTransition()
        await self.pause.finish()
    }

    func testARequestAfterAnExplicitRefreshIsNotLostWithThePostponedOne() async {
        let snapshot = self.makeSnapshot()
        await snapshot.refreshIfStale()
        self.time += 5
        await snapshot.refreshIfStale()
        await self.pause.started(1)
        self.time += 5
        await snapshot.refresh()
        // A meeting finishes now, and Home asks for it while the first wait is still running.
        self.time += 5
        await snapshot.refreshIfStale()

        self.time += 15
        await self.pause.finish()
        await self.pause.started(2)
        var count = await self.loads.count
        XCTAssertEqual(count, 2, "The explicit load is 20 seconds old, so nothing is decoded yet")
        let waits = await self.pause.waits
        XCTAssertEqual(waits, [.seconds(25), .seconds(10)], "The request waits for the rest of the newer 30 seconds")
        self.time += 10
        await self.pause.finish()
        await self.settle { await self.loads.count == 3 }
        count = await self.loads.count
        XCTAssertEqual(count, 3, "The meeting appears without another visit")
    }

    func testFailedLoadAndProfileSwitchDoNotCountAsFresh() async throws {
        let snapshot = self.makeSnapshot()
        await self.loads.failNext()
        await snapshot.refreshIfStale()
        XCTAssertNotNil(snapshot.errorMessage)
        await snapshot.refreshIfStale()
        XCTAssertNil(snapshot.errorMessage, "A failure is retried on the next visit")
        try await snapshot.prepareForPrivateProfileTransition()
        await snapshot.refreshIfStale()
        let count = await self.loads.count
        XCTAssertEqual(count, 3, "Another profile's history loads at once")
        XCTAssertTrue(snapshot.hasLoaded)
    }

    private func settle(_ condition: () async -> Bool) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}

private actor LoadCounter {
    private(set) var count = 0
    private var fails = false

    func failNext() { self.fails = true }

    func load() throws -> [MeetingSession] {
        self.count += 1
        defer { self.fails = false }
        if self.fails { throw CocoaError(.fileReadUnknown) }
        return []
    }
}

/// A pause that ends only when the test says so.
private actor ManualPause {
    private(set) var waits: [Duration] = []
    private var waiter: CheckedContinuation<Void, Never>?

    func wait(_ duration: Duration) async {
        self.waits.append(duration)
        await withCheckedContinuation { self.waiter = $0 }
    }

    func started(_ count: Int) async {
        while self.waits.count < count || self.waiter == nil { await Task.yield() }
    }

    func finish() {
        self.waiter?.resume()
        self.waiter = nil
    }
}
