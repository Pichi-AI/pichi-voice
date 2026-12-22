import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Meeting failures reach the diagnostics log as a code. Error descriptions can carry paths and user text.
@MainActor
final class MeetingDiagnosticErrorCodeTests: XCTestCase {
    private var domain = ""

    override func setUp() async throws {
        try await super.setUp()
        self.domain = "MeetingProbe-\(UUID().uuidString)"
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
        track.chunks = [self.makeChunk(sequence: 5, state: .failed)]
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
            containing: self.domain,
            endsWith: "Ready terminal for chunk 0 was not published: errorCode=\(self.domain).5"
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
            containing: self.domain,
            endsWith: "Meeting saved; speech model could not reload: errorCode=\(self.domain).5"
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
            containing: self.domain,
            endsWith: "Speaker model download failed: errorCode=\(self.domain).5"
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
            containing: self.domain,
            endsWith: "Buffered captions model load failed: errorCode=\(self.domain).5"
        )
    }

    #if arch(arm64)
    func testFailedLiveCaptionsLoadIsLoggedWithCodeAndStillExplainedInTheInterface() async throws {
        let engine = MeetingLiveTrackEngine(kind: .microphone, recognizer: FailingLiveRecognizer(error: self.makePrivateError(), failsLoad: true))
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
            containing: self.domain,
            endsWith: "Live captions model load failed: errorCode=\(self.domain).5"
        )
    }

    func testFailedLiveCaptionsWarmupIsLoggedWithCodeOnly() async throws {
        let engine = MeetingLiveTrackEngine(kind: .microphone, recognizer: FailingLiveRecognizer(error: self.makePrivateError(), failsLoad: false))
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
            containing: self.domain,
            endsWith: "Live captions warmup failed (continuing): errorCode=\(self.domain).5"
        )
    }

    func testFailedLiveCaptionsProcessingIsLoggedWithCodeOnly() async throws {
        let engine = MeetingLiveTrackEngine(kind: .microphone, recognizer: FailingLiveRecognizer(error: self.makePrivateError(), failsLoad: false))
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
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
        pcm.frameLength = 320
        try XCTUnwrap(pcm.floatChannelData?[0]).update(repeating: 0, count: 320)

        await engine.diagnosticConsume(.init(
            buffer: pcm,
            pts: CMTime(value: 0, timescale: 16_000),
            duration: CMTime(value: 320, timescale: 16_000)
        ))
        await fulfillment(of: [degraded], timeout: 5)
        await engine.stop()

        await self.assertSingleLine(
            containing: self.domain,
            endsWith: "Live captions audio processing failed: errorCode=\(self.domain).5"
        )
    }
    #endif

    private func assertSingleLine(containing marker: String, endsWith suffix: String, file: StaticString = #filePath, line: UInt = #line) async {
        let lines = await MeetingDiagnosticsLog.lines(containing: marker)
        XCTAssertEqual(lines.count, 1, "\(lines)", file: file, line: line)
        XCTAssertTrue(lines.first?.hasSuffix(suffix) == true, "\(lines)", file: file, line: line)
    }

    private func makePrivateError() -> NSError {
        NSError(domain: self.domain, code: 5, userInfo: [NSLocalizedDescriptionKey: "Private /Users/someone/path"])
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

#if arch(arm64)
private actor FailingLiveRecognizer: MeetingLiveRecognizer {
    private let error: NSError
    private let failsLoad: Bool

    init(error: NSError, failsLoad: Bool) {
        self.error = error
        self.failsLoad = failsLoad
    }

    func prepareModels() async throws { if self.failsLoad { throw self.error } }
    func appendAudio(_ buffer: AVAudioPCMBuffer) async throws { throw self.error }
    func processBufferedAudio() async throws {}
    func finish() async throws -> String { "" }
    func reset() async {}
    func setEouCallback(_ callback: @escaping @Sendable (String) -> Void) async {}
    func setPartialTranscriptCallback(_ callback: @escaping @Sendable (String) -> Void) async {}
}
#endif
