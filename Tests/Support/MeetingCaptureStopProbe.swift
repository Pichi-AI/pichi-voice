import CoreMedia
import Foundation

// Only the sink metadata is synthetic. The runner inserts each complete shipping stop
// method so these tests exercise its ordering, concurrent callers and failure cleanup.
typealias MeetingSessionID = UUID
struct MeetingTrackHealth: Sendable { enum Status { case recording, stopped }; var status: Status = .recording }
struct MeetingAudioTrack: Sendable { var health = MeetingTrackHealth() }
// The host-clock boundary and live-transcription deferral receipt join the physical Stop facts (120, 91865f5b).
struct MeetingCaptureStopResult: Sendable {
    let tracks: [MeetingAudioTrack]; let stoppedAt: Date
    var stoppedHostTime: UInt64? = nil
    var transcriptionDeferred: Bool = false
    var liveCoverageIncomplete: Bool = false
    var liveAudioShed: Bool = false
    var nameCallSpeakers: (@Sendable () -> Void)? = nil
}
// PRODUCTION_CAPTURE_ERROR
// PRODUCTION_CAPTURE_CONTINUITY
// PRODUCTION_AUDIO_SAVED

/// How often the end of a recording's sound was announced.
final class MeetingAudioSavedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var observer: NSObjectProtocol?
    init(_ id: MeetingSessionID) {
        observer = NotificationCenter.default.addObserver(forName: .pichiMeetingAudioSaved, object: nil, queue: nil) { [weak self] in
            guard let self, $0.object as? MeetingSessionID == id else { return }
            self.lock.withLock { self.calls += 1 }
        }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    var count: Int { lock.withLock { calls } }
}

actor MeetingCaptureStopLatch {
    private var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        await withCheckedContinuation { value in
            if released { value.resume() } else { waiter = value }
        }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
    func hasEntered() -> Bool { entered }
}

final class MeetingCaptureStopRuntimeProbe: @unchecked Sendable {
    let gate: MeetingCaptureStopLatch
    let failure: Bool
    private let lock = NSLock()
    private var calls = 0
    private var returnedAt: Date?
    init(gate: MeetingCaptureStopLatch, failure: Bool) { self.gate = gate; self.failure = failure }
    func stop() async throws {
        lock.withLock { calls += 1 }
        await gate.wait()
        lock.withLock { returnedAt = Date() }
        if failure { throw NSError(domain: "SyntheticRuntimeStop", code: 1) }
    }
    func drainEchoCapture() { preconditionFailure("Echo capture is outside this transport probe") }
    func healthSnapshot() -> MeetingTrackHealth { .init() }
    var snapshot: (Int, Date?) { lock.withLock { (calls, returnedAt) } }
}

final class MeetingCaptureStopWriterProbe: @unchecked Sendable {
    func stop() async -> MeetingAudioTrack { .init() }
}

final class MeetingCaptureStopConsumerProbe: MeetingMemoryAudioConsuming, @unchecked Sendable {
    let gate: MeetingCaptureStopLatch
    let failure: Bool
    private let lock = NSLock()
    private var calls = 0
    init(gate: MeetingCaptureStopLatch, failure: Bool) { self.gate = gate; self.failure = failure }
    func enqueue(_ sample: CMSampleBuffer) -> Bool { true }
    func finish() async throws {
        lock.withLock { calls += 1 }
        await gate.wait()
        if failure { throw NSError(domain: "SyntheticConsumerFinish", code: 1) }
    }
    var count: Int { lock.withLock { calls } }
}

actor MeetingIOSCaptureStopProbe {
    private struct Capture {
        let sessionID: MeetingSessionID
        let runtime: MeetingCaptureStopRuntimeProbe
        let writer: MeetingCaptureStopWriterProbe?
        let memoryConsumer: MeetingCaptureStopConsumerProbe?
        var track: MeetingAudioTrack
        // No live deferral event reaches this probe. A finalizer failure at Stop is itself the
        // deferral when a file holds the recording, and a Stop failure without one.
        let continuity = MeetingCaptureContinuityState()
    }
    private var active: Capture?
    private var stopTask: Task<MeetingCaptureStopResult, Error>?
    init(id: UUID, runtime: MeetingCaptureStopRuntimeProbe, consumer: MeetingCaptureStopConsumerProbe, retained: Bool) {
        active = Capture(sessionID: id, runtime: runtime, writer: retained ? .init() : nil,
            memoryConsumer: consumer, track: .init())
    }
    var isIdle: Bool { active == nil && stopTask == nil }
    // PRODUCTION_IOS_STOP
}

actor MeetingDesktopCaptureStopProbe {
    struct PrivacyStopProbe: Sendable {
        func stop(drainingEcho: @Sendable () -> Void = {}) async { preconditionFailure("Mute observation is outside this transport probe") }
    }
    struct CallStopProbe: Sendable {
        var speakers: CallStopProbe? { nil }
        func naming(for _: UUID) -> @Sendable () -> Void { { } }
        func stop() async { fatalError("No microphone in the stop probe") }
    }
    struct MicrophoneControlProbe: Sendable {
        func beginFinishing() { fatalError("Microphone control is outside this transport probe") }
        func finish() { fatalError("Microphone control is outside this transport probe") }
    }
    // Explicit diagnostic recording is disabled in this model-free PCM probe.
    // If enabled accidentally, fail rather than create a comparison recording.
    struct ComparisonProbe: Sendable {
        func stop() async { fatalError("Audio comparison recording is outside this probe") }
    }
    struct WindowVideoProbe: Sendable {
        enum End { case completed }
        struct Input: Sendable { func stop(_: End) { fatalError("Window video is outside this transport probe") } }
        let input = Input()
        func finish(within _: Double?) async { fatalError("Window video is outside this transport probe") }
    }
    private struct ActiveCapture {
        let sessionID: MeetingSessionID
        let runtime: MeetingCaptureStopRuntimeProbe
        let writers: [MeetingCaptureStopWriterProbe]
        let windowVideo: WindowVideoProbe? = nil
        let continuity = MeetingCaptureContinuityState()
        let comparisonProbe: ComparisonProbe? = nil
        let streamingTee: MeetingMultiTrackCaptureTee?
        let privacyGate: PrivacyStopProbe? = nil
        let muteMonitor: CallStopProbe? = nil
        let microphoneControl: MicrophoneControlProbe? = nil
    }
    private var activeCapture: ActiveCapture?
    private var stopTask: Task<MeetingCaptureStopResult, Error>?
    private var releasedAssertions = 0
    // The desktop owner joins its streaming consumer only through the shared tee (91865f5b); the real tee is built here.
    init(id: UUID, runtime: MeetingCaptureStopRuntimeProbe, consumer: MeetingCaptureStopConsumerProbe) throws {
        let tee = try MeetingMultiTrackCaptureTee(consumers: [.microphone: consumer], originHostTime: 0,
            eventHandler: { _ in }, liveAudioHandler: nil)
        activeCapture = ActiveCapture(sessionID: id, runtime: runtime, writers: [.init()], streamingTee: tee)
    }
    private static func stopWriters(_ writers: [MeetingCaptureStopWriterProbe]) async -> [MeetingAudioTrack] {
        var tracks: [MeetingAudioTrack] = []
        for writer in writers { tracks.append(await writer.stop()) }
        return tracks
    }
    /// Capture events reach the production continuity receipt before the MainActor consumes them.
    func observe(_ event: MeetingCaptureEvent) { activeCapture?.continuity.observe(event) }
    private func releaseDisplaySleepAssertion() { releasedAssertions += 1 }
    var isIdle: Bool { activeCapture == nil && stopTask == nil && releasedAssertions == 1 }
    // PRODUCTION_DESKTOP_STOP
}

final class MeetingCaptureStopTimerProbe {
    enum State: Equatable { case stopping(UUID), recording(UUID), completed(UUID) }
    struct Session {
        var id: UUID; var startedAt: Date; var endedAt: Date?
        var timebase = MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1,
            machTimebaseDenominator: 1, firstPresentationTime: nil)
    }
    var activeSession: Session?
    var state: State
    var stopRequestedAt: (sessionID: UUID, date: Date, hostTime: UInt64)?
    init(_ session: Session) { activeSession = session; state = .recording(session.id) }
    // PRODUCTION_STOP_TIMER
}

struct MeetingSessionFailure: Sendable, Equatable { let id: UUID; let code: String }
final class MeetingCaptureStopHandoffProbe {
    struct Session { var id: UUID }
    var activeSession: Session?
    var captureStopHandoff: (sessionID: MeetingSessionID, generation: UUID,
        result: MeetingCaptureStopResult?, failure: MeetingSessionFailure?)?
    init(sessionID: UUID, generation: UUID) {
        activeSession = .init(id: sessionID)
        captureStopHandoff = (sessionID, generation, nil, nil)
    }
    func record(_ result: MeetingCaptureStopResult, sessionID: UUID, generation: UUID,
                failure: MeetingSessionFailure? = nil) {
        preserveCaptureStopHandoff(result, sessionID: sessionID, generation: generation, failure: failure)
    }
    func consume(sessionID: UUID, generation: UUID?) -> (result: MeetingCaptureStopResult, failure: MeetingSessionFailure?)? {
        takeCaptureStopHandoff(sessionID: sessionID, generation: generation)
    }
    // PRODUCTION_PRESERVE_HANDOFF
    // PRODUCTION_TAKE_HANDOFF
}

final class MeetingCaptureLossCompletenessProbe {
    enum Storage { case memoryOnly, retainedFiles }
    enum MeetingInterruptionKind { case writerBackpressure, captureStoppedUnexpectedly, microphoneDisconnected }
    struct Session { var audioStorageMode: Storage; var transcriptIsComplete: Bool? }
    typealias MeetingSession = Session
    static func apply(_ session: inout Session, event: MeetingInterruptionKind) {
        markDiscardedMemoryCaptureIncomplete(&session, event: event)
    }
    // PRODUCTION_DISCARDED_CAPTURE_COMPLETENESS
}

extension MeetingCapturePCMTransportTests {
    static func testCaptureStopBoundary() async throws {
        for flag: Bool? in [nil, true, false] {
            var lost = MeetingCaptureLossCompletenessProbe.Session(audioStorageMode: .memoryOnly, transcriptIsComplete: flag)
            MeetingCaptureLossCompletenessProbe.apply(&lost, event: .writerBackpressure)
            try require(lost.transcriptIsComplete == false, "A fresh rejected strict-memory PCM block marks captured coverage incomplete")
            var retained = MeetingCaptureLossCompletenessProbe.Session(audioStorageMode: .retainedFiles, transcriptIsComplete: flag)
            MeetingCaptureLossCompletenessProbe.apply(&retained, event: .writerBackpressure)
            try require(retained.transcriptIsComplete == flag, "The bounded strict-memory loss policy does not reclassify retained-audio attempts")
            for event in [MeetingCaptureLossCompletenessProbe.MeetingInterruptionKind.captureStoppedUnexpectedly, .microphoneDisconnected] {
                var noDemonstratedLoss = MeetingCaptureLossCompletenessProbe.Session(audioStorageMode: .memoryOnly, transcriptIsComplete: flag)
                MeetingCaptureLossCompletenessProbe.apply(&noDemonstratedLoss, event: event)
                try require(noDemonstratedLoss.transcriptIsComplete == flag,
                    "An interruption event alone cannot manufacture missing transcript coverage")
            }
        }
        let sessionID = UUID(), generation = UUID()
        let handoff = MeetingCaptureStopHandoffProbe(sessionID: sessionID, generation: generation)
        let physical = MeetingCaptureStopResult(tracks: [.init()], stoppedAt: Date(timeIntervalSince1970: 17))
        let failure = MeetingSessionFailure(id: UUID(), code: "synthetic-partial-stop")
        handoff.record(physical, sessionID: sessionID, generation: UUID())
        try require(handoff.captureStopHandoff?.result == nil, "An older processing generation cannot overwrite the owned capture handoff")
        handoff.record(physical, sessionID: UUID(), generation: generation)
        try require(handoff.captureStopHandoff?.result == nil, "Another session cannot publish physical Stop facts")
        handoff.record(physical, sessionID: sessionID, generation: generation, failure: failure)
        try require(handoff.consume(sessionID: sessionID, generation: UUID()) == nil && handoff.captureStopHandoff != nil,
            "A mismatched termination generation cannot consume the current owner")
        handoff.activeSession = .init(id: UUID())
        try require(handoff.consume(sessionID: sessionID, generation: generation) == nil,
            "An older capture cannot write physical facts into a new active session")
        handoff.activeSession = .init(id: sessionID)
        let joined = handoff.consume(sessionID: sessionID, generation: generation)
        try require(joined?.result.stoppedAt == physical.stoppedAt && joined?.result.tracks.count == 1 && joined?.failure == failure,
            "The exact joined boundary, final tracks and partial failure pass to their termination owner")
        try require(handoff.captureStopHandoff == nil && handoff.consume(sessionID: sessionID, generation: generation) == nil,
            "A physical Stop handoff is consumed exactly once")
        let id = UUID(), request = Date(), start = Date().addingTimeInterval(-3)
        let timer = MeetingCaptureStopTimerProbe(.init(id: id, startedAt: start, endedAt: nil))
        timer.stopRequestedAt = (id, request, 0); timer.state = .stopping(id)
        let shownAtStop = timer.elapsedTime
        try await Task.sleep(nanoseconds: 30_000_000)
        try require(timer.elapsedTime == shownAtStop, "A Stop request freezes visible duration while model work is joined")
        timer.activeSession?.endedAt = request.addingTimeInterval(0.5)
        try require(timer.elapsedTime == request.addingTimeInterval(0.5).timeIntervalSince(start),
            "The joined capture result supersedes the provisional visible Stop request")
        timer.activeSession?.endedAt = nil
        timer.stopRequestedAt = (UUID(), request.addingTimeInterval(-10), 0)
        try require(timer.elapsedTime > shownAtStop, "An unrelated prior session cannot freeze the next recording timer")
        timer.stopRequestedAt = (id, start.addingTimeInterval(-1), 0)
        try require(timer.elapsedTime == 0, "A backward wall-clock observation never displays negative elapsed time")
        // Host-monotonic recordings (120) freeze the visible timer on the Stop request's host time instead.
        let hostStart: UInt64 = 5_000_000_000
        let hostTimer = MeetingCaptureStopTimerProbe(.init(id: id, startedAt: start, endedAt: nil, timebase: .init(
            startedHostTime: hostStart, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
            firstPresentationTime: nil, recordingTimePolicy: .hostMonotonicV1)))
        hostTimer.stopRequestedAt = (id, request, hostStart + 2_000_000_000); hostTimer.state = .stopping(id)
        try require(hostTimer.elapsedTime == 2, "A host-monotonic Stop request freezes the visible duration at its host time")
        hostTimer.activeSession?.timebase.endedHostTime = hostStart + 2_500_000_000
        try require(hostTimer.elapsedTime == 2.5, "The joined capture host boundary supersedes the provisional Stop request")
        hostTimer.stopRequestedAt = (id, request, hostStart - 1)
        hostTimer.activeSession?.timebase.endedHostTime = nil
        try require(hostTimer.elapsedTime == 0, "A host request before the recording origin never displays negative elapsed time")
        func entered(_ gate: MeetingCaptureStopLatch) async throws {
            for _ in 0..<1_000 {
                if await gate.hasEntered() { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            throw NSError(domain: "CaptureStopGateTimeout", code: 1)
        }
        for platform in ["ios-memory", "ios-retained", "desktop"] {
            for failure in ["none", "runtime", "consumer"] {
                let id = UUID(), runtimeGate = MeetingCaptureStopLatch(), consumerGate = MeetingCaptureStopLatch()
                let runtime = MeetingCaptureStopRuntimeProbe(gate: runtimeGate, failure: failure == "runtime")
                let consumer = MeetingCaptureStopConsumerProbe(gate: consumerGate, failure: failure == "consumer")
                let ios = MeetingIOSCaptureStopProbe(id: id, runtime: runtime, consumer: consumer, retained: platform == "ios-retained")
                let desktop = try MeetingDesktopCaptureStopProbe(id: id, runtime: runtime, consumer: consumer)
                let saved = MeetingAudioSavedCounter(id)
                let first = Task { try await platform == "desktop" ? desktop.stop(sessionID: id) : ios.stop(sessionID: id) }
                try await entered(runtimeGate)
                // Stop must still join an admitted audio runtime before timestamping its result.
                let runtimeHeldAt = Date()
                try require(saved.count == 0, "The sound is not announced as saved while the microphone still runs")
                await runtimeGate.release()
                try await entered(consumerGate)
                let modelTailBegan = Date()
                // An app that asked for the stop gets the person back here, before the model tail.
                let announced = platform == "ios-retained" && failure != "runtime" ? 1 : 0
                try require(saved.count == announced, "Saved sound is announced once, only with a file and a clean stop")
                let second = Task { try await platform == "desktop" ? desktop.stop(sessionID: id) : ios.stop(sessionID: id) }
                first.cancel() // A canceled waiter must not cancel or skip the shared owned tail.
                try await Task.sleep(nanoseconds: 30_000_000)
                let modelTailReleasedAt = Date()
                await consumerGate.release()
                var boundaries: [Date] = []
                // A live consumer failure at Stop is recoverable wherever a file holds the recording.
                let recoverable = failure == "consumer" && platform != "ios-memory"
                for task in [first, second] {
                    do {
                        let result = try await task.value
                        // 9751bfd2: a desktop streaming-consumer failure is a recoverable processing event; the recording
                        // already closed, so only a runtime failure (or a finalizer failure without a file) remains a Stop
                        // failure. iOS with a file does the same and reports the deferral in its Stop receipt. The desktop
                        // continuity is not connected to the tee here, so its `transcriptionDeferred` stays unchecked.
                        try require(failure == "none" || recoverable,
                            "A runtime failure, or a finalizer failure without a file, must remain terminal")
                        if platform != "desktop" {
                            try require(result.transcriptionDeferred == recoverable,
                                "An iOS finalizer failure with a file is reported as a live-text deferral")
                        }
                        if platform == "desktop" { try require(result.stoppedHostTime != nil, "Desktop Stop records the joined host-clock boundary") }
                        boundaries.append(result.stoppedAt)
                    } catch let MeetingCaptureError.captureStopFailed(_, partialResult: result) {
                        try require(failure != "none" && !recoverable,
                            "A canceled waiter cannot fail otherwise valid owned Stop, nor can a recoverable live failure")
                        if platform == "desktop" { try require(result.stoppedHostTime != nil, "Desktop partial Stop keeps its host-clock boundary") }
                        boundaries.append(result.stoppedAt)
                    }
                }
                try require(boundaries.count == 2 && boundaries[0] == boundaries[1],
                    "Concurrent Stop waiters share one immutable audio boundary")
                try require(boundaries[0] >= runtimeHeldAt && boundaries[0] >= runtime.snapshot.1!
                    && boundaries[0] <= modelTailBegan && boundaries[0] < modelTailReleasedAt,
                    "Stop time follows joined audio and excludes delayed model finalization, including partial failures")
                try require(saved.count == announced, "A second Stop waiter announces nothing")
                try require(runtime.snapshot.0 == 1 && consumer.count == 1,
                    "Stop joins the audio runtime and final model tail exactly once")
                try require(await platform == "desktop" ? desktop.isIdle : ios.isIdle,
                    "Successful and failed Stop both release their existing capture owner")
            }
        }
        // The production continuity receipt maps capture events to the Stop result, independent of
        // MainActor delivery: deferred only, coverage incomplete only, both, none, and repeats.
        // A shed interval is its own receipt and always implies incomplete live coverage.
        for (deferred, coverage, shed) in [(false, false, false), (true, false, false), (false, true, false),
                                           (true, true, false), (false, false, true), (true, false, true)] {
            for repeats in [1, 3] {
                let id = UUID(), runtimeGate = MeetingCaptureStopLatch(), consumerGate = MeetingCaptureStopLatch()
                await runtimeGate.release(); await consumerGate.release()
                let desktop = try MeetingDesktopCaptureStopProbe(
                    id: id, runtime: MeetingCaptureStopRuntimeProbe(gate: runtimeGate, failure: false),
                    consumer: MeetingCaptureStopConsumerProbe(gate: consumerGate, failure: false))
                for _ in 0..<repeats {
                    if deferred { await desktop.observe(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil, detail: "")) }
                    if coverage { await desktop.observe(.interrupted(kind: .transcriptCoverageIncomplete, trackID: nil, detail: "")) }
                    if shed { await desktop.observe(.liveAudioShed(trackID: nil, detail: "")) }
                    await desktop.observe(.interrupted(kind: .writerBackpressure, trackID: nil, detail: ""))
                }
                let result = try await desktop.stop(sessionID: id)
                try require(result.transcriptionDeferred == deferred, "Stop carries the deferral receipt exactly when it was observed")
                try require(result.liveCoverageIncomplete == (coverage || shed), "Stop carries the coverage receipt exactly when it was observed")
                try require(result.liveAudioShed == shed, "Stop carries the shed receipt exactly when it was observed")
            }
        }
        print("Capture Stop: actual iOS/desktop methods preserve joined audio boundaries, shared cancellation and partial failures across 9 cases.")
    }
}
