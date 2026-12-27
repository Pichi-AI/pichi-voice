@testable import FluidVoice_Debug
import XCTest

final class MeetingCallReadingPauseTests: XCTestCase {
    func testEveryPauseBeginsANewPeriod() {
        let pause = MeetingCallReadingPause()
        let first = pause.current
        XCTAssertNotNil(first)
        XCTAssertNil(first?.resumedAt)
        pause.setPaused(false, at: 5)
        XCTAssertEqual(pause.current, first, "Nothing was paused")

        pause.setPaused(true, at: 10)
        XCTAssertNil(pause.current)
        pause.setPaused(true, at: 11)
        pause.setPaused(false, at: 12)
        let second = pause.current
        XCTAssertEqual(second?.resumedAt, 12)
        pause.setPaused(true, at: 12)
        pause.setPaused(false, at: 12)
        XCTAssertNotEqual(pause.current, second)

        pause.setPaused(true, at: 20)
        pause.reset()
        XCTAssertNotNil(pause.current)
        XCTAssertNil(pause.current?.resumedAt)
    }

    func testCaptureEnginePausesAndResumesNameReading() async {
        let pause = MeetingCallReadingPause.shared
        pause.reset()
        defer { pause.reset() }
        let queue = DispatchQueue(label: "meeting.call.pause.tests")
        let source = CountedPageSource()
        let monitor = MeetingCallSpeakerMonitor(source: source, timelines: MeetingCallSpeakerTimelineStore(), queue: queue, logger: { _ in })
        let target = MeetingCallSpeakerTarget(
            application: MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 42, displayName: "Chrome"),
            document: nil,
            modules: MeetingCommunicationModuleHost.snapshot
        )
        let engine = MeetingCaptureEngine()

        engine.setPaused(true)
        monitor.request(target)
        await self.drain(queue)
        XCTAssertEqual(source.readCount, 0)

        engine.setPaused(false)
        monitor.request(target)
        await self.drain(queue)
        XCTAssertEqual(source.readCount, 1)
        XCTAssertNotNil(pause.current?.resumedAt)
        monitor.stop()
    }

    @MainActor
    func testStartAndStopOfARecordingForgetThePause() async throws {
        let pause = MeetingCallReadingPause()
        let service = MeetingCallObservationService(
            automaticScheduling: false,
            microphoneFactory: { application, onStatus, handler in
                MeetingMicrophoneMuteMonitor(application: application, onStatus: onStatus, handler: handler)
            },
            keyListenerFactory: { _ in SilentKeys() }
        )
        func observation() -> MeetingCallMicrophoneObservation {
            MeetingCallMicrophoneObservation(service: service, application: nil, pause: pause, onStatus: { _ in }, handler: { _ in })
        }

        pause.setPaused(true)
        let first = observation()
        try first.start()
        XCTAssertNotNil(pause.current, "A new recording starts without the pause of the previous one")
        XCTAssertNil(pause.current?.resumedAt)

        pause.setPaused(true)
        await first.stop()
        XCTAssertNotNil(pause.current, "Stop ends the pause")

        pause.setPaused(true)
        await observation().stop()
        XCTAssertNotNil(pause.current, "A failed start ends the pause too")
        await service.shutdown()
    }

    private func drain(_ queue: DispatchQueue) async {
        let drained = self.expectation(description: "queue drained")
        queue.async { drained.fulfill() }
        await self.fulfillment(of: [drained], timeout: 5)
    }
}

private final nonisolated class CountedPageSource: MeetingCallSpeakerReadingSource, @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0

    var readCount: Int { self.lock.withLock { self.reads } }

    func read(_: MeetingCallSpeakerTarget) -> (moduleID: String, reading: MeetingCallSpeakerReading)? {
        self.lock.withLock { self.reads += 1 }
        return nil
    }
}

private final nonisolated class SilentKeys: MeetingCallKeyListening {
    func start() -> Bool { false }
    func stop() {}
}
