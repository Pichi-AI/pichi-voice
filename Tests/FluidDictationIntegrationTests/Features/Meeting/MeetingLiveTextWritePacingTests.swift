@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Every save rewrites the whole meeting file, and a three hour meeting holds tens of thousands of
/// words. New words therefore share one write per pause, while everything else is stored at once.
@MainActor
final class MeetingLiveTextWritePacingTests: XCTestCase {
    func testWordsOfARecordingShareOneWritePerPause() async throws {
        let store = CountingSaveStore(), pause = ManualPause()
        let queue = MeetingSessionPersistenceQueue(store: store, liveTextPause: { await pause.wait() })
        var session = self.makeSession()
        for count in 1...50 {
            session.title = "words \(count)"
            queue.enqueueLiveText(session)
            await pause.started(1)
        }
        await self.settle { await store.titles == ["words 1"] }
        var saved = await store.titles
        XCTAssertEqual(saved, ["words 1"], "The first words are stored at once, the next ones wait together")

        await pause.finish()
        await self.settle { await store.titles.count == 2 }
        saved = await store.titles
        XCTAssertEqual(saved, ["words 1", "words 50"], "One write carries everything recognized during the pause")

        // Nothing new during the second pause: it ends without a write, and later words are still stored.
        await pause.started(2)
        await pause.finish()
        session.title = "words 51"
        queue.enqueueLiveText(session)
        await self.settle { await store.titles.count == 3 }
        saved = await store.titles
        XCTAssertEqual(saved, ["words 1", "words 50", "words 51"])
        await pause.started(3)
        await pause.finish()
    }

    func testFlushAndOtherUpdatesNeverWaitForThePause() async throws {
        let store = CountingSaveStore(), pause = ManualPause()
        let queue = MeetingSessionPersistenceQueue(store: store, liveTextPause: { await pause.wait() })
        var session = self.makeSession()
        session.title = "first"
        queue.enqueueLiveText(session)
        await pause.started(1)
        session.title = "held"
        queue.enqueueLiveText(session)
        session.title = "status with held words"
        queue.enqueue(session)
        await self.settle { await store.titles.count == 2 }
        var saved = await store.titles
        XCTAssertEqual(saved, ["first", "status with held words"], "Another update carries the held words and replaces them")

        session.title = "last words"
        queue.enqueueLiveText(session)
        await queue.flush()
        saved = await store.titles
        XCTAssertEqual(saved.last, "last words", "Stop writes the newest words before it goes on")
        await pause.finish()
        await queue.flush()
        saved = await store.titles
        XCTAssertEqual(saved.count, 3, "An ended pause cannot write older words over a newer state")
    }

    private func settle(_ condition: () async -> Bool) async {
        for _ in 0..<5_000 {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func makeSession() -> MeetingSession {
        var session = MeetingSession(
            configuration: .init(mode: .inRoom, title: "Synthetic", microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        session.state = .recording
        return session
    }
}

/// A pause that ends only when the test says so.
private actor ManualPause {
    private var starts = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        self.starts += 1
        await withCheckedContinuation { self.waiter = $0 }
    }

    func started(_ count: Int) async {
        while self.starts < count || self.waiter == nil { await Task.yield() }
    }

    func finish() {
        self.waiter?.resume()
        self.waiter = nil
    }
}

private actor CountingSaveStore: MeetingSessionStoring {
    private(set) var titles: [String] = []

    func save(_ session: MeetingSession) async throws { self.titles.append(session.title) }
    func create(_ session: MeetingSession) async throws {}
    func load(id: MeetingSessionID) async throws -> MeetingSession? { nil }
    func loadAll() async throws -> [MeetingSession] { [] }
    func loadRecoverable() async throws -> [MeetingSession] { [] }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { throw CocoaError(.featureUnsupported) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { nil }
    func delete(id: MeetingSessionID) async throws {}
    func deleteAudioFiles(for id: MeetingSessionID) async throws {}
}
