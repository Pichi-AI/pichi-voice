import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Meeting failures reach the diagnostics log as a code. Error descriptions can carry paths and user text.
@MainActor
final class MeetingDiagnosticErrorCodeTests: XCTestCase {
    private var number = 0

    override func setUp() async throws {
        try await super.setUp()
        self.number = Int.random(in: 10000000...99999999)
    }

    func testUnreadableSessionManifestIsLoggedWithCodeOnly() async throws {
        let store = MeetingSessionStore(rootDirectory: self.makeTempDirectory())
        let session = self.makeSession()
        try await store.create(session)
        let manifest = try await store.sessionDirectory(for: session.id).appendingPathComponent("session.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: manifest.path)

        do {
            _ = try await store.loadAll()
            XCTFail("The only manifest is unreadable")
        } catch MeetingSessionStoreError.historyUnavailable {}

        let lines = await MeetingDiagnosticsLog.lines(containing: "Failed to load meeting session \(session.id)")
        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertNotNil(lines.first?.range(of: ": errorCode=\(NSCocoaErrorDomain)\\.[0-9]+$", options: .regularExpression), "\(lines)")
    }

    func testInvalidTrackManifestIsLoggedWithCodeOnly() async throws {
        let store = MeetingSessionStore(rootDirectory: self.makeTempDirectory())
        let session = self.makeSession()
        try await store.create(session)
        var track = try XCTUnwrap(session.audioTracks.first)
        // A positive gap is recoverable. A negative sequence is never a valid part.
        track.chunks = [self.makeChunk(sequence: -1, state: .failed)]
        let directory = try await store.sessionDirectory(for: session.id).appendingPathComponent("tracks/microphone", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(track).write(to: directory.appendingPathComponent("track.json"))
        let message = "Ignored invalid microphone track recovery manifest: "
        let before = await MeetingDiagnosticsLog.lines(containing: message).last

        let loaded = try await store.load(id: session.id)

        XCTAssertEqual(loaded?.audioTracks.first?.chunks, [], "The invalid manifest is ignored")
        let lines = await MeetingDiagnosticsLog.lines(containing: message)
        XCTAssertNotEqual(lines.last, before, "A new line is logged")
        let code = MeetingSessionFailure.diagnosticCode(for: MeetingModelValidationError.invalidChunkSequence)
        XCTAssertTrue(lines.last?.hasSuffix(message + "errorCode=\(code)") == true, "\(lines.suffix(1))")
    }

    func testFailedAutomaticTitleSaveIsLoggedWithCodeOnly() async throws {
        let store = MeetingSessionStore(rootDirectory: self.makeTempDirectory())
        var session = self.makeSession()
        session.state = .completed
        session.defaultTitleBase = "Meeting"
        session.transcriptSegments = [MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: 0, timescale: 1000),
            end: MeetingMediaTime(value: 1000, timescale: 1000),
            sourceTrackID: try XCTUnwrap(session.audioTracks.first).id,
            speakerID: nil,
            text: String(repeating: "Я думаю о вопросе, почему возникает этот вопрос. ", count: 60),
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete
        )]
        try await store.create(session)
        let directory = try await store.sessionDirectory(for: session.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let message = "Could not update automatic meeting title: "
        let before = await MeetingDiagnosticsLog.lines(containing: message).last

        let loaded = try await store.loadTranscript(id: session.id)

        XCTAssertEqual(loaded?.title, session.title, "The recording stays readable under its old title")
        let last = await MeetingDiagnosticsLog.lines(containing: message).last
        XCTAssertNotEqual(last, before, "A new line is logged")
        XCTAssertNotNil(last?.range(of: ": errorCode=\\S+$", options: .regularExpression), last ?? "no line")
    }

    func testMissingResultSidecarIsLoggedWithCodeOnly() async throws {
        let store = MeetingSessionStore(rootDirectory: self.makeTempDirectory())
        var session = self.makeSession()
        let attemptID = UUID()
        session.processingAttempts = [MeetingProcessingAttempt(
            id: attemptID,
            startedAt: session.startedAt,
            completedAt: session.startedAt,
            stage: .completed,
            pipelineVersion: MeetingProcessingPipeline.pipelineVersion,
            asrProvider: nil,
            asrModel: nil,
            diarizationModel: nil,
            lastCompletedTrackID: nil,
            errorCode: nil,
            backendID: MeetingBackendID.productionDefault.rawValue
        )]
        session.transcriptTimeDomain = nil
        session.resultSidecarReference = MeetingResultSidecarReference(
            formatVersion: 1,
            fileName: MeetingResultSidecarStore.fileName(for: attemptID),
            sha256: String(repeating: "a", count: 64),
            byteCount: 128
        )
        try await store.create(session)

        _ = try await store.loadTranscript(id: session.id)

        let marker = "Could not verify canonical transcript sidecar while migrating timeline for \(session.id): "
        let lines = await MeetingDiagnosticsLog.lines(containing: marker)
        XCTAssertFalse(lines.isEmpty)
        for line in lines {
            XCTAssertNotNil(line.range(of: ": errorCode=\\S+$", options: .regularExpression), line)
        }
    }

    func testFailedReadyTerminalIsLoggedWithCodeOnly() async throws {
        let directory = self.makeTempDirectory()
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("tracks/microphone"), withIntermediateDirectories: true)
        var track = self.makeTrack()
        track.chunks = [self.makeChunk(sequence: 0, state: .finalized)]
        let error = self.makePrivateError()
        let delivered = expectation(description: "journal delivered the snapshot")
        let journal = MeetingAudioRecordingJournal(
            directory: directory,
            hook: { operation in if case .terminal = operation { throw error } },
            delivery: { _, failure, _ in
                XCTAssertNil(failure, "An unpublished terminal never fails the journal")
                delivered.fulfill()
            }
        )

        journal.submit(.init(track: track, final: true))
        await fulfillment(of: [delivered], timeout: 5)

        await self.assertSingleLine(
            containing: "errorCode=other.\(self.number)",
            endsWith: "Ready terminal for chunk 0 was not published: errorCode=other.\(self.number)"
        )
    }

    func testFailedModelReloadIsLoggedWithCodeOnly() async throws {
        let owner = MeetingModelResidencyCoordinator()
        let error = self.makePrivateError()
        let participant = MeetingModelParticipant(
            owner: "speech",
            snapshot: { .init(id: "speech", configuration: "original") },
            suspend: {},
            restore: { _ in throw error }
        )

        let value = try await owner.withExclusive(attemptID: UUID(), participants: [participant]) { "saved transcript" }

        XCTAssertEqual(value, "saved transcript")
        await self.assertSingleLine(
            containing: "errorCode=other.\(self.number)",
            endsWith: "Meeting saved; speech model could not reload: errorCode=other.\(self.number)"
        )
    }

    func testFailedSpeakerModelDownloadIsLoggedWithCodeOnly() async throws {
        let error = self.makePrivateError()
        let store = MeetingDiarizationModelStore(
            canDownload: { true },
            validate: { throw error },
            install: { _ in throw error },
            residency: MeetingModelResidencyCoordinator()
        )

        do {
            try await store.ensureInstalled()
            XCTFail("The download must fail")
        } catch {
            XCTAssertTrue(error is MeetingDiarizationModelStore.DownloadError)
        }

        await self.assertSingleLine(
            containing: "errorCode=other.\(self.number)",
            endsWith: "Speaker model download failed: errorCode=other.\(self.number)"
        )
    }

    func testFailedBufferedCaptionsLoadIsLoggedWithCodeAndStillExplainedInTheInterface() async throws {
        let engine = PichiMeetingBufferedTrackEngine(kind: .microphone, recognizer: UnloadableCaptionRecognizer(error: self.makePrivateError()))
        let degraded = expectation(description: "failed load reported")
        await engine.configure(
            onPartial: { _, _, _, _, _ in },
            onUtterance: { _, _, _, _, _ in },
            onDegraded: { _, reason in
                XCTAssertEqual(reason, "Buffered captions could not load: Private /Users/someone/path")
                degraded.fulfill()
            },
            onReady: { _ in XCTFail("A failed load is never ready") }
        )

        await engine.start()
        await fulfillment(of: [degraded], timeout: 5)
        await engine.stop()

        await self.assertSingleLine(
            containing: "errorCode=other.\(self.number)",
            endsWith: "Buffered captions model load failed: errorCode=other.\(self.number)"
        )
    }

    func testFailedBufferedRecognitionIsLoggedWithCodeOnly() async throws {
        let scenarios: [(speech: Double, silence: Double, message: String)] = [
            (1.3, 0, "Buffered captions preview failed"),
            (0.4, 0.75, "Buffered captions phrase failed"),
        ]
        for scenario in scenarios {
            self.number = Int.random(in: 10000000...99999999)
            let engine = PichiMeetingBufferedTrackEngine(kind: .microphone, recognizer: FailingCaptionRecognizer(error: self.makePrivateError()))
            let degraded = expectation(description: scenario.message)
            await engine.configure(
                onPartial: { _, _, _, _, _ in },
                onUtterance: { _, _, _, _, _ in },
                onDegraded: { _, reason in
                    XCTAssertEqual(reason, "Buffered captions hit an error and resynced.")
                    degraded.fulfill()
                },
                onReady: { _ in }
            )

            await engine.consumeForTesting(try self.makeSample(start: 0, seconds: scenario.speech, value: 0.1))
            if scenario.silence > 0 {
                await engine.consumeForTesting(try self.makeSample(start: scenario.speech, seconds: scenario.silence, value: 0))
            }
            await fulfillment(of: [degraded], timeout: 5)
            await engine.stop()

            await self.assertSingleLine(
                containing: "errorCode=other.\(self.number)",
                endsWith: "\(scenario.message) track=microphone errorCode=other.\(self.number)"
            )
        }
    }

    func testDroppedBufferedAudioIsLogged() async throws {
        let engine = PichiMeetingBufferedTrackEngine(kind: .microphone, recognizer: EmptyCaptionRecognizer(), storage: .memoryOnly)
        let degraded = expectation(description: "dropped audio reported")
        degraded.assertForOverFulfill = false
        await engine.configure(
            onPartial: { _, _, _, _, _ in },
            onUtterance: { _, _, _, _, _ in },
            onDegraded: { _, _ in degraded.fulfill() },
            onReady: { _ in }
        )
        let message = "Buffered captions dropped audio track=microphone dropped="
        let before = await MeetingDiagnosticsLog.lines(containing: message).last
        for packet in 0..<2_000 {
            engine.offer(try self.makeSample(start: Double(packet) / 10, seconds: 0.1, value: 0))
        }

        await engine.start()
        await fulfillment(of: [degraded], timeout: 5)
        await engine.stop()

        let last = await MeetingDiagnosticsLog.lines(containing: message).last
        XCTAssertNotNil(last)
        XCTAssertNotEqual(last, before, "A new line is logged")
    }

    #if arch(arm64)
    func testFailedLiveCaptionsPhraseFlushIsLoggedWithCodeOnly() async throws {
        let clock = CaptionClock()
        let engine = MeetingLiveTrackEngine(
            kind: .microphone,
            recognizer: ScriptedLiveRecognizer(error: self.makePrivateError(), script: .failsFinish),
            uptime: { clock.now() }
        )
        let degraded = expectation(description: "flush failure reported")
        await engine.configure(
            onPartial: { _, _, _, _, _ in },
            onUtterance: { _, _, _, _, _ in },
            onDegraded: { _, reason in
                XCTAssertEqual(reason, "Live captions could not finish a phrase and resynced.")
                degraded.fulfill()
            },
            onReady: { _ in }
        )
        await engine.diagnosticInstallCallbacks()

        await engine.diagnosticConsume(try self.makeSample(start: 0, seconds: 0.02, value: 0))
        clock.set(120)
        await engine.diagnosticConsume(try self.makeSample(start: 1, seconds: 0.02, value: 0))
        await fulfillment(of: [degraded], timeout: 5)
        await engine.stop()

        await self.assertSingleLine(
            containing: "errorCode=other.\(self.number)",
            endsWith: "Live captions phrase flush failed track=microphone errorCode=other.\(self.number)"
        )
    }

    func testMissedLiveCaptionUpdatesAreLogged() async throws {
        let engine = MeetingLiveTrackEngine(kind: .microphone, recognizer: ScriptedLiveRecognizer(error: self.makePrivateError(), script: .floodsUpdates))
        let degraded = expectation(description: "missed updates reported")
        await engine.configure(
            onPartial: { _, _, _, _, _ in },
            onUtterance: { _, _, _, _, _ in },
            onDegraded: { _, _ in degraded.fulfill() },
            onReady: { _ in }
        )
        let message = "Live captions missed model updates track=microphone dropped="
        let before = await MeetingDiagnosticsLog.lines(containing: message).last
        await engine.diagnosticInstallCallbacks()

        await engine.diagnosticConsume(try self.makeSample(start: 0, seconds: 0.02, value: 0))
        await fulfillment(of: [degraded], timeout: 5)
        await engine.stop()

        let last = await MeetingDiagnosticsLog.lines(containing: message).last
        XCTAssertNotNil(last)
        XCTAssertNotEqual(last, before, "A new line is logged")
    }

    func testDroppedLiveCaptionAudioIsLogged() async throws {
        let engine = MeetingLiveTrackEngine(kind: .microphone, recognizer: ScriptedLiveRecognizer(error: self.makePrivateError(), script: .works))
        let ready = expectation(description: "captions ready")
        let degraded = expectation(description: "dropped audio reported")
        degraded.assertForOverFulfill = false
        await engine.configure(
            onPartial: { _, _, _, _, _ in },
            onUtterance: { _, _, _, _, _ in },
            onDegraded: { _, _ in degraded.fulfill() },
            onReady: { _ in ready.fulfill() }
        )
        let message = "Live captions dropped audio track=microphone dropped="
        let before = await MeetingDiagnosticsLog.lines(containing: message).last
        for packet in 0..<600 {
            engine.offer(try self.makeSample(start: Double(packet) / 50, seconds: 0.02, value: 0))
        }

        await engine.start()
        await fulfillment(of: [ready], timeout: 5)
        engine.offer(try self.makeSample(start: 12, seconds: 0.02, value: 0))
        await fulfillment(of: [degraded], timeout: 5)
        await engine.stop()

        let last = await MeetingDiagnosticsLog.lines(containing: message).last
        XCTAssertNotNil(last)
        XCTAssertNotEqual(last, before, "A new line is logged")
    }

    func testFailedLiveCaptionsLoadIsLoggedWithCodeAndStillExplainedInTheInterface() async throws {
        let engine = MeetingLiveTrackEngine(kind: .microphone, recognizer: ScriptedLiveRecognizer(error: self.makePrivateError(), script: .failsLoad))
        let degraded = expectation(description: "failed load reported")
        await engine.configure(
            onPartial: { _, _, _, _, _ in },
            onUtterance: { _, _, _, _, _ in },
            onDegraded: { _, reason in
                XCTAssertEqual(reason, "Live captions could not load: Private /Users/someone/path")
                degraded.fulfill()
            },
            onReady: { _ in XCTFail("A failed load is never ready") }
        )

        await engine.start()
        await fulfillment(of: [degraded], timeout: 5)
        await engine.stop()

        await self.assertSingleLine(
            containing: "errorCode=other.\(self.number)",
            endsWith: "Live captions model load failed: errorCode=other.\(self.number)"
        )
    }

    func testFailedLiveCaptionsWarmupIsLoggedWithCodeOnly() async throws {
        let engine = MeetingLiveTrackEngine(kind: .microphone, recognizer: ScriptedLiveRecognizer(error: self.makePrivateError(), script: .failsAppend))
        let ready = expectation(description: "captions start despite the warmup failure")
        await engine.configure(
            onPartial: { _, _, _, _, _ in },
            onUtterance: { _, _, _, _, _ in },
            onDegraded: { _, _ in XCTFail("A warmup failure is not a degradation") },
            onReady: { _ in ready.fulfill() }
        )

        await engine.start()
        await fulfillment(of: [ready], timeout: 5)
        await engine.stop()

        await self.assertSingleLine(
            containing: "errorCode=other.\(self.number)",
            endsWith: "Live captions warmup failed (continuing): errorCode=other.\(self.number)"
        )
    }

    func testFailedLiveCaptionsProcessingIsLoggedWithCodeOnly() async throws {
        let engine = MeetingLiveTrackEngine(kind: .microphone, recognizer: ScriptedLiveRecognizer(error: self.makePrivateError(), script: .failsAppend))
        let degraded = expectation(description: "processing failure reported")
        await engine.configure(
            onPartial: { _, _, _, _, _ in },
            onUtterance: { _, _, _, _, _ in },
            onDegraded: { _, reason in
                XCTAssertEqual(reason, "Live captions hit an error and resynced.")
                degraded.fulfill()
            },
            onReady: { _ in }
        )

        await engine.diagnosticConsume(try self.makeSample(start: 0, seconds: 0.02, value: 0))
        await fulfillment(of: [degraded], timeout: 5)
        await engine.stop()

        await self.assertSingleLine(
            containing: "errorCode=other.\(self.number)",
            endsWith: "Live captions audio processing failed: errorCode=other.\(self.number)"
        )
    }
    #endif

    private func assertSingleLine(containing marker: String, endsWith suffix: String, file: StaticString = #filePath, line: UInt = #line) async {
        let lines = await MeetingDiagnosticsLog.lines(containing: marker)
        XCTAssertEqual(lines.count, 1, "\(lines)", file: file, line: line)
        XCTAssertTrue(lines.first?.hasSuffix(suffix) == true, "\(lines)", file: file, line: line)
    }

    private func makePrivateError() -> NSError {
        NSError(domain: "PrivateDomain", code: self.number, userInfo: [NSLocalizedDescriptionKey: "Private /Users/someone/path"])
    }

    private func makeSample(start: Double, seconds: Double, value: Float) throws -> MeetingLiveSampleCopy.Sample {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let count = AVAudioFrameCount((seconds * 16_000).rounded())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count))
        buffer.frameLength = count
        try XCTUnwrap(buffer.floatChannelData?[0]).update(repeating: value, count: Int(count))
        return MeetingLiveSampleCopy.Sample(
            buffer: buffer,
            pts: CMTime(seconds: start, preferredTimescale: 16_000),
            duration: CMTime(value: CMTimeValue(count), timescale: 16_000)
        )
    }

    private func makeTempDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingDiagnosticErrorCodeTests-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeTrack() -> MeetingAudioTrack {
        MeetingAudioTrack(
            id: UUID(),
            kind: .microphone,
            sourceIdentifier: "test-mic",
            sourceDisplayName: "Test Microphone",
            format: nil,
            timebase: self.makeTimebase(),
            health: .waiting,
            chunks: []
        )
    }

    private func makeChunk(sequence: Int, state: MeetingAudioChunkFinalizationState) -> MeetingAudioChunk {
        MeetingAudioChunk(
            id: UUID(),
            sequence: sequence,
            relativeFilePath: "tracks/microphone/chunk_\(sequence).caf",
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [],
            sha256: "abc123",
            byteCount: 128,
            finalizationState: state
        )
    }

    private func makeTimebase() -> MeetingTimebaseMetadata {
        MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
    }

    private func makeSession() -> MeetingSession {
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom,
                title: "Test",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "test-mic", displayName: "Test Microphone")
            ),
            startedAt: Date(timeIntervalSinceNow: -3600),
            timebase: self.makeTimebase()
        )
        session.state = .interrupted
        session.endedAt = Date()
        session.audioTracks = [self.makeTrack()]
        return session
    }
}

private actor UnloadableCaptionRecognizer: PichiMeetingCaptionRecognizing {
    private let error: NSError

    init(error: NSError) { self.error = error }

    func prepare() throws { throw self.error }
    func recognize(_ samples: [Float]) -> PichiMeetingCaptionRecognition { .init(text: "", endOfUtteranceProbability: nil) }
    func unload() {}
}

private actor FailingCaptionRecognizer: PichiMeetingCaptionRecognizing {
    private let error: NSError

    init(error: NSError) { self.error = error }

    func prepare() {}
    func recognize(_ samples: [Float]) throws -> PichiMeetingCaptionRecognition { throw self.error }
    func unload() {}
}

private actor EmptyCaptionRecognizer: PichiMeetingCaptionRecognizing {
    func prepare() {}
    func recognize(_ samples: [Float]) -> PichiMeetingCaptionRecognition { .init(text: "", endOfUtteranceProbability: nil) }
    func unload() {}
}

#if arch(arm64)
private final nonisolated class CaptionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double = 0
    func now() -> Double { self.lock.withLock { self.value } }
    func set(_ value: Double) { self.lock.withLock { self.value = value } }
}

private actor ScriptedLiveRecognizer: MeetingLiveRecognizer {
    nonisolated enum Script { case failsLoad, failsAppend, failsFinish, floodsUpdates, works }

    private let error: NSError
    private let script: Script
    private var partial: (@Sendable (String) -> Void)?
    private var calls = 0

    init(error: NSError, script: Script) {
        self.error = error
        self.script = script
    }

    func prepareModels() async throws { if self.script == .failsLoad { throw self.error } }
    func appendAudio(_ buffer: AVAudioPCMBuffer) async throws { if self.script == .failsAppend { throw self.error } }
    func processBufferedAudio() async throws {
        self.calls += 1
        if self.script == .failsFinish, self.calls == 1 { self.partial?("hello") }
        if self.script == .floodsUpdates { (0..<1_000).forEach { self.partial?("hello \($0)") } }
    }

    func finish() async throws -> String {
        if self.script == .failsFinish { throw self.error }
        return ""
    }

    func reset() async {}
    func setEouCallback(_ callback: @escaping @Sendable (String) -> Void) async {}
    func setPartialTranscriptCallback(_ callback: @escaping @Sendable (String) -> Void) async { self.partial = callback }
}
#endif
