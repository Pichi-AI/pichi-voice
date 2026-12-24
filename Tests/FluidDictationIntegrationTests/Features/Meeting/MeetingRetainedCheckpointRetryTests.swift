import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Retry of a retained recording whose working state the real reader refuses. Moved from
/// MeetingRecoveryTests.swift, a parent file; the helpers below are local copies of its private ones.
@MainActor
final class MeetingRetainedCheckpointRetryTests: XCTestCase {
    /// A checkpoint the real reader refuses (here: pinned to dictionary rules that are gone) is
    /// discarded once and processing starts again from the retained audio, like the parent's
    /// stale checkpoint.json, instead of failing until the user presses Start processing again.
    func testRetryRestartsOnceFromRetainedAudioWhenCheckpointCannotBeResumed() async throws {
        let fixture = try await self.staleCheckpointFixture(mode: .readRealCheckpoint)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let completed = try await fixture.coordinator.retryProcessing(sessionID: fixture.session.id)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(fixture.processing.sawCleanWorkingState, [false, true], "The second attempt starts without working state")
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.audioBytes)
        for name in [MeetingRetainedProcessingCheckpoint.fileName, MeetingRetainedProcessingCheckpoint.keyFileName, "checkpoint.json"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(name).path))
        }
        XCTAssertEqual(fixture.lines().filter { $0.contains("reason=staleCheckpoint") }.count, 1)
        XCTAssertEqual(fixture.arbiter.acquireCount, fixture.arbiter.releaseCount)
        let saved = try await fixture.store.load(id: fixture.session.id)
        XCTAssertEqual(saved?.state, .completed)
    }

    /// A recording interrupted while it was processed without participants gets them on the next try.
    func testRetryDropsACheckpointMadeWithoutParticipants() async throws {
        let fixture = try await self.staleCheckpointFixture(mode: .readRealCheckpoint, speakerLabels: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let completed = try await fixture.coordinator.retryProcessing(sessionID: fixture.session.id)
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.speakerLabelsEnabled, true)
        XCTAssertEqual(fixture.processing.sawCleanWorkingState, [false, true])
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.audioBytes)
    }

    func testRetryRestartsAStaleCheckpointOnlyOnceAndNeverForASaveFailure() async throws {
        for failure in [MeetingRetainedProcessingCheckpoint.Failure.changedInput, .invalid, .changedConfiguration, .unavailable] {
            let fixture = try await self.staleCheckpointFixture(mode: .alwaysThrow(failure))
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            do {
                _ = try await fixture.coordinator.retryProcessing(sessionID: fixture.session.id)
                XCTFail("A repeated \(failure) must surface")
            } catch let thrown as MeetingRetainedProcessingCheckpoint.Failure {
                XCTAssertEqual(thrown, failure)
            }
            let expectedAttempts = failure == .unavailable ? 1 : 2
            XCTAssertEqual(fixture.processing.sawCleanWorkingState.count, expectedAttempts, "\(failure)")
            XCTAssertEqual(FileManager.default.fileExists(atPath: fixture.directory
                .appendingPathComponent(MeetingRetainedProcessingCheckpoint.fileName).path), failure == .unavailable,
                "Only a resumable-state failure discards the working state: \(failure)")
            XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.audioBytes)
            guard case .failed = fixture.coordinator.state else { return XCTFail("\(failure) must remain visible") }
            XCTAssertEqual(fixture.arbiter.acquireCount, fixture.arbiter.releaseCount)
        }
    }

    func testTerminationDuringAStaleCheckpointRetryKeepsAudioAndStartsNoSecondAttempt() async throws {
        let fixture = try await self.staleCheckpointFixture(mode: .terminateThenThrow(.changedConfiguration))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        do {
            _ = try await fixture.coordinator.retryProcessing(sessionID: fixture.session.id)
            XCTFail("Termination must cancel the retry")
        } catch {
            XCTAssertTrue(error is CancellationError, "Got \(error)")
        }
        await fixture.processing.termination?.value
        XCTAssertEqual(fixture.processing.sawCleanWorkingState, [false])
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.audioBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(MeetingRetainedProcessingCheckpoint.fileName).path))
        XCTAssertTrue(fixture.lines().allSatisfy { !$0.contains("reason=staleCheckpoint") })
    }

    /// A refusal while no retained working state exists cannot come from a stale checkpoint (for
    /// example a privacy capability that changed during the attempt): nothing restarts, the
    /// failure stays visible and the legacy checkpoint.json is kept.
    func testRetryWithoutRetainedWorkingStateKeepsACheckpointRefusalWithoutRestarting() async throws {
        let fixture = try await self.staleCheckpointFixture(mode: .alwaysThrow(.changedConfiguration), writesWorkingState: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        do {
            _ = try await fixture.coordinator.retryProcessing(sessionID: fixture.session.id)
            XCTFail("A refusal without a checkpoint must surface")
        } catch let thrown as MeetingRetainedProcessingCheckpoint.Failure {
            XCTAssertEqual(thrown, .changedConfiguration)
        }
        XCTAssertEqual(fixture.processing.sawCleanWorkingState.count, 1, "No second attempt starts")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("checkpoint.json").path))
        XCTAssertTrue(fixture.lines().allSatisfy { !$0.contains("reason=staleCheckpoint") })
        XCTAssertEqual(try Data(contentsOf: fixture.audio), fixture.audioBytes)
        guard case .failed = fixture.coordinator.state else { return XCTFail("The refusal must remain visible") }
        XCTAssertEqual(fixture.arbiter.acquireCount, fixture.arbiter.releaseCount)
    }

    private struct StaleCheckpointFixture {
        let root: URL
        let store: MeetingSessionStore
        let session: MeetingSession
        let directory: URL
        let audio: URL
        let audioBytes: Data
        let processing: StaleCheckpointProcessingController
        let arbiter: StubArbiter
        let coordinator: MeetingSessionCoordinator
        let lines: () -> [String]
    }

    private func staleCheckpointFixture(mode: StaleCheckpointProcessingController.Mode,
                                        writesWorkingState: Bool = true,
                                        speakerLabels: Bool? = nil) async throws -> StaleCheckpointFixture {
        let root = self.makeTempDirectory()
        let store = MeetingSessionStore(rootDirectory: root)
        var session = self.makeSession(state: .interrupted, endedAt: Date(),
            audioTracks: [self.makeMicrophoneTrack(chunks: [self.makeFinalizedChunk()])])
        session.speakerLabelsEnabled = speakerLabels
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        if writesWorkingState {
            try StaleCheckpointProcessingController.writeDictionaryCheckpoint(session: session, directory: directory)
        }
        try Data("legacy progress".utf8).write(to: directory.appendingPathComponent("checkpoint.json"))
        let audio = directory.appendingPathComponent("tracks/microphone/chunk_0.caf")
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        let audioBytes = Data(repeating: 7, count: 128)
        try audioBytes.write(to: audio)
        let processing = StaleCheckpointProcessingController(mode: mode)
        let arbiter = StubArbiter()
        final class Lines { var values: [String] = [] }
        let lines = Lines()
        let coordinator = MeetingSessionCoordinator(store: store, capture: StubCaptureController(),
            processing: processing, audioArbiter: arbiter, processingLogger: { lines.values.append($0) })
        processing.coordinator = coordinator
        await coordinator.ensureRestored()
        return StaleCheckpointFixture(root: root, store: store, session: session, directory: directory, audio: audio,
            audioBytes: audioBytes, processing: processing, arbiter: arbiter, coordinator: coordinator, lines: { lines.values })
    }

    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeConfiguration(title: String = "Test") -> MeetingCaptureConfiguration {
        MeetingCaptureConfiguration(
            mode: .inRoom,
            title: title,
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
        )
    }

    private func makeTimebase() -> MeetingTimebaseMetadata {
        MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
    }

    private func makeMicrophoneTrack(chunks: [MeetingAudioChunk]) -> MeetingAudioTrack {
        MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "mic-1",
            sourceDisplayName: "Mic",
            format: nil,
            timebase: self.makeTimebase(),
            health: .waiting,
            chunks: chunks
        )
    }

    private func makeFinalizedChunk(
        sequence: Int = 0,
        path: String = "tracks/microphone/chunk_0.caf"
    ) -> MeetingAudioChunk {
        MeetingAudioChunk(
            id: UUID(),
            sequence: sequence,
            relativeFilePath: path,
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [],
            sha256: "abc123",
            byteCount: 128,
            finalizationState: .finalized
        )
    }

    private func makeSession(
        state: MeetingSessionState,
        startedAt: Date = Date(timeIntervalSinceNow: -3600),
        endedAt: Date? = nil,
        audioTracks: [MeetingAudioTrack] = [],
        failures: [MeetingSessionFailure] = [],
        processingAttempts: [MeetingProcessingAttempt] = [],
        recoveryResolvedAt: Date? = nil
    ) -> MeetingSession {
        var session = MeetingSession(configuration: self.makeConfiguration(), startedAt: startedAt, timebase: self.makeTimebase())
        session.state = state
        session.endedAt = endedAt
        session.audioTracks = audioTracks
        session.failures = failures
        session.processingAttempts = processingAttempts
        session.recoveryResolvedAt = recoveryResolvedAt
        session.updatedAt = startedAt
        return session
    }
}

/// A smaller copy of the StubCaptureController in MeetingRecoveryTests.swift: these tests use only its
/// start and stop results and its event handler.
private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    var stopResult: MeetingCaptureStopResult?
    private var eventHandler: (@Sendable (MeetingCaptureEvent) -> Void)?

    func emit(_ event: MeetingCaptureEvent) { self.eventHandler?(event) }

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.eventHandler = eventHandler
        return self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        self.stopResult ?? MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

@MainActor
private final class StubProcessingController: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        MeetingProcessingResult(
            speakers: [],
            segments: [],
            attempt: MeetingProcessingAttempt(
                id: UUID(),
                startedAt: Date(),
                completedAt: Date(),
                stage: .completed,
                pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
                asrProvider: nil,
                asrModel: nil,
                diarizationModel: nil,
                lastCompletedTrackID: nil,
                errorCode: nil
            )
        )
    }
}

@MainActor
private final class StubArbiter: MeetingAudioActivityArbitrating {
    private(set) var acquireCount = 0
    private(set) var releaseCount = 0
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease {
        self.acquireCount += 1
        return MeetingAudioActivityLease(id: UUID())
    }

    func release(_ lease: MeetingAudioActivityLease) async { self.releaseCount += 1 }
}

/// Records whether each attempt found working state, and refuses it like the real pipeline does.
@MainActor
private final class StaleCheckpointProcessingController: MeetingProcessingControlling {
    enum Mode {
        /// Reads the real encrypted checkpoint with no dictionary rules available.
        case readRealCheckpoint
        case alwaysThrow(MeetingRetainedProcessingCheckpoint.Failure)
        /// Starts app termination, waits until it cancels this attempt, then throws.
        case terminateThenThrow(MeetingRetainedProcessingCheckpoint.Failure)
    }
    let mode: Mode
    weak var coordinator: MeetingSessionCoordinator?
    private(set) var sawCleanWorkingState: [Bool] = []
    private(set) var termination: Task<Void, Never>?

    init(mode: Mode) { self.mode = mode }

    static func writeDictionaryCheckpoint(session: MeetingSession, directory: URL) throws {
        let configuration = MeetingFinalProcessingConfiguration(asrModel: "parakeet-tdt-v2", languageCode: session.languageCode,
            customDictionaryRewritingEnabled: true,
            customDictionaryEntries: [.init(triggers: ["synthetic alias"], replacement: "Synthetic Name")],
            speakerLabelsEnabled: session.speakerLabelsEnabled ?? true, speakerProcessingMode: session.effectiveSpeakerProcessingMode,
            recordingTimePolicy: session.timebase.recordingTimePolicy)
        let pin = MeetingRetainedProcessingCheckpoint.Pin(schema: 1, sessionID: session.id,
            backendID: .init(rawValue: "synthetic-stale-checkpoint"), backendVersion: "1", configuration: configuration,
            piiRedactionEnabled: session.piiRedactionEnabled == true, privacyFingerprint: nil)
        try MeetingRetainedProcessingCheckpoint(sessionDirectory: directory).write(
            .init(pin: pin, inputFingerprint: "synthetic-audio", ownerVoiceIdentity: nil, runtimeFingerprint: nil,
                  payload: Data("Earlier inference progress".utf8)),
            session: session)
    }

    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        self.sawCleanWorkingState.append([MeetingRetainedProcessingCheckpoint.fileName, MeetingRetainedProcessingCheckpoint.keyFileName,
            "checkpoint.json"].allSatisfy { !FileManager.default.fileExists(atPath: sessionDirectory.appendingPathComponent($0).path) })
        switch self.mode {
        case .readRealCheckpoint:
            _ = try MeetingRetainedProcessingCheckpoint(sessionDirectory: sessionDirectory).read(session: session, availableDictionary: [])
        case let .alwaysThrow(failure):
            throw failure
        case let .terminateThenThrow(failure):
            let coordinator = self.coordinator
            self.termination = Task { @MainActor in await coordinator?.shutdownForTermination() }
            for _ in 0..<100_000 where !Task.isCancelled { await Task.yield() }
            XCTAssertTrue(Task.isCancelled, "Termination must cancel the running retry")
            throw failure
        }
        return try await StubProcessingController().process(session: session, sessionDirectory: sessionDirectory, progress: progress)
    }
}
