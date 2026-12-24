@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: the local text model leaves memory after a quiet period, and never while something still uses it. Kept from
/// the standalone probe that the parent dropped.
final class PrivateAIIdleUnloadTests: XCTestCase {
    private actor Recorder {
        private(set) var unloads = 0
        private(set) var delayMs: Int?
        private(set) var busy: Bool

        init(delayMs: Int?, busy: Bool = false) {
            self.delayMs = delayMs
            self.busy = busy
        }

        func noteUnload() { self.unloads += 1 }
        func set(delayMs: Int?) { self.delayMs = delayMs }
        func set(busy: Bool) { self.busy = busy }
    }

    private func makeUnloader(_ recorder: Recorder) -> PrivateAIIdleUnloader {
        PrivateAIIdleUnloader(
            delay: { await recorder.delayMs.map { .milliseconds($0) } },
            isBusy: { await recorder.busy },
            unload: { await recorder.noteUnload() }
        )
    }

    private func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

    private func assertUnloadsOnce(_ recorder: Recorder, _ message: String, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await recorder.unloads == 0, ContinuousClock.now < deadline { await self.pause(10) }
        await self.pause(150)
        let unloads = await recorder.unloads
        XCTAssertEqual(unloads, 1, message, line: line)
    }

    private func assertStaysLoaded(_ recorder: Recorder, _ message: String, line: UInt = #line) async {
        await self.pause(250)
        let unloads = await recorder.unloads
        XCTAssertEqual(unloads, 0, message, line: line)
    }

    func testUnloadsOnceAfterTheQuietPeriodAlsoWhenTheRequestFailed() async {
        struct Boom: Error {}
        let recorder = Recorder(delayMs: 60)
        let unloader = self.makeUnloader(recorder)
        do { try await unloader.tracking { throw Boom() } } catch {}
        await self.assertUnloadsOnce(recorder, "A failed request still releases its hold")
    }

    func testActivityRestartsTheCountdown() async {
        // The countdown is long enough for a loaded machine to stretch a 60 ms pause, and the activity lasts 780 ms,
        // more than 1.5 times the countdown, so only a restart on each activity avoids the unload.
        let recorder = Recorder(delayMs: 500)
        let unloader = self.makeUnloader(recorder)
        for _ in 0..<13 {
            await unloader.tracking {}
            await self.pause(60)
        }
        let unloads = await recorder.unloads
        XCTAssertEqual(unloads, 0)
        await self.assertUnloadsOnce(recorder, "Unloads after activity stops")
    }

    func testOverlappingRequestsHoldTheModelUntilTheLastEnds() async {
        let recorder = Recorder(delayMs: 60)
        let unloader = self.makeUnloader(recorder)
        await unloader.begin()
        await unloader.tracking {}
        await self.assertStaysLoaded(recorder, "Never unloads while a request is in flight")
        await unloader.end()
        await self.assertUnloadsOnce(recorder, "Unloads once the last request finishes")
    }

    func testNeverMeansNeverUntilAPeriodIsPicked() async {
        let recorder = Recorder(delayMs: nil)
        let unloader = self.makeUnloader(recorder)
        await unloader.tracking {}
        await self.assertStaysLoaded(recorder, "Does nothing when set to never")
        await recorder.set(delayMs: 60)
        await unloader.settingsChanged()
        await self.assertUnloadsOnce(recorder, "Picking a period starts the countdown without new activity")
    }

    func testARecordingInProgressKeepsTheModel() async {
        let recorder = Recorder(delayMs: 60, busy: true)
        let unloader = self.makeUnloader(recorder)
        await unloader.tracking {}
        await self.assertStaysLoaded(recorder, "Waits while a recording is in progress")
        await recorder.set(busy: false)
        await self.assertUnloadsOnce(recorder, "Unloads after the recording ends")
    }
}
