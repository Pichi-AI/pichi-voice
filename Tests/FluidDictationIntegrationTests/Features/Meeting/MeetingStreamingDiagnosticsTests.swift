@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Diagnostics of the live meeting path: the main actor stall watchdog and the level of
/// lines that repeat for every window.
final class MeetingStreamingDiagnosticsTests: XCTestCase {
    func testStallIsReportedOnceWhenSeenAndOnceWhenServed() {
        var meter = MeetingMainActorStallMeter(threshold: 2)
        XCTAssertFalse(meter.isWaiting)
        meter.probeSent(at: 100)
        XCTAssertTrue(meter.isWaiting)
        XCTAssertNil(meter.probeStillWaiting(at: 100.5))
        XCTAssertNil(meter.probeStillWaiting(at: 102), "Exactly the threshold is not a stall yet")
        XCTAssertEqual(meter.probeStillWaiting(at: 102.5), .began(waitedMilliseconds: 2500))
        XCTAssertNil(meter.probeStillWaiting(at: 103), "A continuing stall is reported once")
        XCTAssertNil(meter.probeStillWaiting(at: 110))
        XCTAssertEqual(meter.probeServed(at: 112.25), .ended(durationMilliseconds: 12_250))
        XCTAssertFalse(meter.isWaiting)
        XCTAssertNil(meter.probeServed(at: 113), "A probe is served once")
        XCTAssertNil(meter.probeStillWaiting(at: 120), "Nothing waits between probes")
    }

    func testProbeServedWithinTheThresholdReportsNothing() {
        var meter = MeetingMainActorStallMeter(threshold: 2)
        meter.probeSent(at: 10)
        XCTAssertNil(meter.probeServed(at: 11.5))
        meter.probeSent(at: 12)
        XCTAssertNil(meter.probeStillWaiting(at: 13))
        XCTAssertNil(meter.probeServed(at: 14), "Exactly the threshold is not a stall")
    }

    func testStallMissedByTheWaitingCheckStillEndsWithItsDuration() {
        var meter = MeetingMainActorStallMeter(threshold: 2)
        meter.probeSent(at: 10)
        XCTAssertEqual(meter.probeServed(at: 13.5), .ended(durationMilliseconds: 3500))
        // The next probe is a new episode.
        meter.probeSent(at: 14)
        XCTAssertNil(meter.probeStillWaiting(at: 15))
        XCTAssertNil(meter.probeServed(at: 15.25))
        meter.probeSent(at: 16)
        XCTAssertEqual(meter.probeStillWaiting(at: 18.5), .began(waitedMilliseconds: 2500))
        XCTAssertEqual(meter.probeServed(at: 19), .ended(durationMilliseconds: 3000))
    }

    /// The reported milliseconds are whole and rounded down, so a stall first seen just past
    /// the threshold reads as the threshold itself.
    func testStallJustPastTheThresholdReportsWholeMilliseconds() {
        var meter = MeetingMainActorStallMeter(threshold: 0.05)
        meter.probeSent(at: 0)
        XCTAssertNil(meter.probeStillWaiting(at: 0.05), "Exactly the threshold is not a stall yet")
        XCTAssertEqual(meter.probeStillWaiting(at: 0.0505), .began(waitedMilliseconds: 50))
        XCTAssertEqual(meter.probeServed(at: 0.0519), .ended(durationMilliseconds: 51))
    }

    func testStallLinesCarryTheStateAndMilliseconds() {
        XCTAssertEqual(MeetingMainActorStallMeter.Event.began(waitedMilliseconds: 2500).logLine,
                       "main_actor_stall state=began waitedMs=2500")
        XCTAssertEqual(MeetingMainActorStallMeter.Event.ended(durationMilliseconds: 7250).logLine,
                       "main_actor_stall state=ended durationMs=7250")
    }

    /// The runner with an injected clock and a hop the test holds: one line when the stall is
    /// first seen, none while it continues, one with the full duration when the hop is served.
    func testWatchdogReportsOneStallAroundAHeldHop() async throws {
        let clock = DiagnosticsManualClock(0)
        let gate = DiagnosticsHopGate()
        let events = DiagnosticsEventLog()
        let watchdog = MeetingMainActorStallWatchdog(threshold: 2, interval: 0.002,
            now: { clock.value }, hop: { await gate.pass() }, report: { events.append($0) })
        self.addTeardownBlock {
            watchdog.stop()
            await gate.open()
        }
        watchdog.start()
        watchdog.start()
        try await Self.waitUntil("The first probe waits for its hop") { await gate.arrivals == 1 }
        // An absence counts only after the watchdog has checked the new time at least twice.
        func checkedTwice() async throws {
            let reads = clock.reads
            try await Self.waitUntil("The watchdog checks the new time") { clock.reads >= reads + 2 }
        }
        clock.set(1.5)
        try await checkedTwice()
        XCTAssertEqual(events.snapshot, [], "A hop that waits less than the threshold is not reported")
        clock.set(2.5)
        try await Self.waitUntil("The stall is reported") { events.snapshot.count == 1 }
        clock.set(6)
        try await checkedTwice()
        XCTAssertEqual(events.snapshot, [.began(waitedMilliseconds: 2500)], "A continuing stall is reported once")
        let arrivalsWhileHeld = await gate.arrivals
        XCTAssertEqual(arrivalsWhileHeld, 1, "Only one probe is outstanding at a time")
        clock.set(7.25)
        await gate.open()
        try await Self.waitUntil("The end of the stall is reported") { events.snapshot.count == 2 }
        // Later probes are served at once and report nothing.
        try await Self.waitUntil("The watchdog keeps probing") { await gate.arrivals >= 4 }
        try await checkedTwice()
        // Measure, in this run and under its load, how long the running watchdog takes for ten reads.
        let baselineStart = ProcessInfo.processInfo.systemUptime, baselineReads = clock.reads
        try await Self.waitUntil("The running watchdog checks ten times") { clock.reads >= baselineReads + 10 }
        let tenReads = ProcessInfo.processInfo.systemUptime - baselineStart
        watchdog.stop()
        XCTAssertEqual(events.snapshot, [.began(waitedMilliseconds: 2500), .ended(durationMilliseconds: 7250)])
        // A check already running when Stop came may still finish its probe (two reads: sent and served).
        let arrivalsAfterStop = await gate.arrivals, readsAfterStop = clock.reads
        // Twice the measured time: a watchdog still running would read about twenty more times.
        try await Task.sleep(nanoseconds: UInt64(max(2 * tenReads, 0.03) * 1_000_000_000))
        let arrivalsLater = await gate.arrivals
        XCTAssertLessThanOrEqual(arrivalsLater, arrivalsAfterStop + 1, "A stopped watchdog sends no further probes")
        XCTAssertLessThanOrEqual(clock.reads, readsAfterStop + 2, "A stopped watchdog no longer checks")
    }

    /// The default hop is the real main actor. The test keeps it busy until the watchdog has
    /// named the stall, then lets the hop through.
    @MainActor
    func testWatchdogNamesABusyMainActor() async throws {
        let events = DiagnosticsEventLog()
        let watchdog = MeetingMainActorStallWatchdog(threshold: 0.05, interval: 0.005, report: { events.append($0) })
        self.addTeardownBlock { watchdog.stop() }
        watchdog.start()
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        while events.snapshot.isEmpty, ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        try await Self.waitUntil("The held hop is served once the main actor is free") { events.snapshot.count >= 2 }
        watchdog.stop()
        let first = Array(events.snapshot.prefix(2))
        guard first.count == 2, case let .began(waited) = first[0], case let .ended(duration) = first[1] else {
            return XCTFail("Expected one stall that began and ended, got \(first)")
        }
        // Whole milliseconds rounded down: a stall first seen at 50.4 ms reads 50.
        XCTAssertGreaterThanOrEqual(waited, 50)
        XCTAssertGreaterThanOrEqual(duration, waited)
    }

    /// Through the real streaming controller and the real logger and its file. Inference spans
    /// are verbose, which production builds do not record, only on the worker that runs live
    /// windows. The same spans in file processing, a retry or enrollment run outside that
    /// worker and stay in the support log, as every one-off span does everywhere.
    func testInferenceSpansAreVerboseOnlyOnTheLiveStreamingWorker() async throws {
        typealias Phase = MeetingPCMRuntimeDiagnostics.Phase
        let phases: [Phase] = [.asrInfer, .voice, .diarize, .recordingDiarize, .load]
        let live = DiagnosticsSpanLog()
        let controller = MeetingStreamingPCMController.deferred { body in
            try await body(DiagnosticsSpanningSession(phases: phases, spans: live))
        }
        try await controller.discardActivity(beforeSample: 0)
        _ = try await controller.finishStreaming()
        XCTAssertEqual(live.worker, [true], "The prepared session ran on the controller worker")
        XCTAssertFalse(MeetingStreamingPCMController.isRunningLiveWindow)
        let offline = DiagnosticsSpanLog()
        for phase in phases {
            let began = MeetingPCMRuntimeDiagnostics.begin(phase)
            MeetingPCMRuntimeDiagnostics.completed(phase, since: began)
            offline.record(phase, began.id)
        }
        XCTAssertEqual(live.snapshot.map(\.phase), phases)
        for span in live.snapshot {
            let lines = await MeetingDiagnosticsLog.lines(containing: "spanID=\(span.id)")
            if span.phase == .asrInfer || span.phase == .voice {
                XCTAssertEqual(lines.count, DebugLogger.diagnosticsEnabled ? 2 : 0, "\(span.phase.rawValue) repeats for every live window")
                XCTAssertTrue(lines.allSatisfy { $0.contains("[DEBUG]") }, "\(span.phase.rawValue) is verbose on the live worker")
            } else {
                XCTAssertEqual(lines.count, 2, "\(span.phase.rawValue) is not a per-window span")
                XCTAssertTrue(lines.allSatisfy { $0.contains("[INFO]") }, "\(span.phase.rawValue) stays in the support log")
            }
        }
        for span in offline.snapshot {
            let lines = await MeetingDiagnosticsLog.lines(containing: "spanID=\(span.id)")
            XCTAssertEqual(lines.count, 2, "\(span.phase.rawValue) outside the live worker is one request")
            XCTAssertTrue(lines.allSatisfy { $0.contains("[INFO]") }, "\(span.phase.rawValue) stays in the support log outside the live worker")
        }
    }

    private static func waitUntil(_ detail: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<20_000 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw NSError(domain: "MeetingStreamingDiagnosticsTests", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
    }
}

/// Lines of the test host's own diagnostics log, read after the logger queues have drained.
enum MeetingDiagnosticsLog {
    static func lines(containing marker: String) async -> [String] {
        await DebugLogger.shared.joinForProfileTransition()
        // Asking for the URL also waits for every line already handed to the file queue.
        let current = FileLogger.shared.currentLogFileURL()
        let rotated = current.deletingLastPathComponent().appendingPathComponent("diagnostics.log.1", isDirectory: false)
        return [rotated, current].flatMap { url -> [String] in
            guard let data = try? Data(contentsOf: url) else { return [] }
            return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init).filter { $0.contains(marker) }
        }
    }
}

/// Spans in the order they were opened, with where they were opened.
private final nonisolated class DiagnosticsSpanLog: @unchecked Sendable {
    private let lock = NSLock()
    private var spans: [(phase: MeetingPCMRuntimeDiagnostics.Phase, id: UUID)] = []
    private var workerFlags: [Bool] = []
    var snapshot: [(phase: MeetingPCMRuntimeDiagnostics.Phase, id: UUID)] { self.lock.withLock { self.spans } }
    var worker: [Bool] { self.lock.withLock { self.workerFlags } }
    func record(_ phase: MeetingPCMRuntimeDiagnostics.Phase, _ id: UUID) { self.lock.withLock { self.spans.append((phase, id)) } }
    func recordWorker(_ value: Bool) { self.lock.withLock { self.workerFlags.append(value) } }
}

/// A prepared session whose one command opens and closes the runtime's own spans, so they
/// are emitted where production inference emits them: on the controller worker.
private final nonisolated class DiagnosticsSpanningSession: MeetingPreparedStreamingPCMProcessing, @unchecked Sendable {
    private let phases: [MeetingPCMRuntimeDiagnostics.Phase]
    private let spans: DiagnosticsSpanLog
    init(phases: [MeetingPCMRuntimeDiagnostics.Phase], spans: DiagnosticsSpanLog) {
        self.phases = phases
        self.spans = spans
    }

    func recognize(window: MeetingPCMProgressiveWindow, offset: TimeInterval,
                   preview: (nonisolated(nonsending) @Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?) async throws -> MeetingStreamingPCMObservation {
        throw CancellationError()
    }

    func finishStreaming() async throws -> MeetingStreamingPCMObservation {
        .init(batch: .init(segments: []), activity: [], acceptedThroughSample: 0, processedThroughSample: 0,
              retainedFromSample: 0, isFinal: true)
    }

    func discardActivity(beforeSample: Int) async throws {
        self.spans.recordWorker(MeetingStreamingPCMController.isRunningLiveWindow)
        for phase in self.phases {
            let began = MeetingPCMRuntimeDiagnostics.begin(phase)
            MeetingPCMRuntimeDiagnostics.completed(phase, since: began)
            self.spans.record(phase, began.id)
        }
    }
}

/// Counts its reads: the watchdog reads the time on every check, so a count that has moved on
/// proves a check ran after a change.
private final class DiagnosticsManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval
    private var readCount = 0
    init(_ seconds: TimeInterval) { self.seconds = seconds }
    var value: TimeInterval { self.lock.withLock { self.readCount += 1; return self.seconds } }
    var reads: Int { self.lock.withLock { self.readCount } }
    func set(_ seconds: TimeInterval) { self.lock.withLock { self.seconds = seconds } }
}

private final class DiagnosticsEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [MeetingMainActorStallMeter.Event] = []
    var snapshot: [MeetingMainActorStallMeter.Event] { self.lock.withLock { self.events } }
    func append(_ event: MeetingMainActorStallMeter.Event) { self.lock.withLock { self.events.append(event) } }
}

/// The first hop waits until the test opens the gate. Later hops pass at once.
private actor DiagnosticsHopGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    func pass() async {
        self.arrivals += 1
        guard !self.isOpen else { return }
        await withCheckedContinuation { self.waiters.append($0) }
    }

    func open() {
        self.isOpen = true
        let waiting = self.waiters
        self.waiters = []
        for waiter in waiting { waiter.resume() }
    }
}
