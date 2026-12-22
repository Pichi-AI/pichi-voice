import AVFoundation
import Combine
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Silent windows on the retained streaming path: they acknowledge their measured source time without
/// saving or republishing the session, and keep their order behind a running projection. Moved from
/// MeetingRecoveryTests.swift, a parent file; the helpers below are local copies of its private ones.
@MainActor
final class MeetingRetainedPCMSilentWindowTests: XCTestCase {
    /// A long meeting is mostly windows that add no word. On the retained streaming path such
    /// a window only acknowledges its measured source time: the stored session keeps its
    /// change stamp, no whole-session write is queued and the reading history is not rebuilt
    /// or republished. A window that changes what the session claims is still content.
    func testRetainedPCMSilentWindowsNeitherSaveNorRepublishHistory() async throws {
        let suite = "RetainedPCMSilentWindows.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.fluidMeetEnabled = true
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory()
        let disk = MeetingSessionStore(rootDirectory: directory)
        let store = GatedHealthPersistenceStore(inner: disk)
        let capture = StubCaptureController(), processing = MemoryCheckpointProcessingController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        capture.startResult = .init(tracks: [microphone], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: processing, audioArbiter: StubArbiter(), settings: settings,
            registeredModelsExistOnDisk: { _ in true })
        self.addTeardownBlock { @MainActor in
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.audioStorageMode = .retainedFiles
        configuration.languageCode = "en"
        configuration.speakerProcessingMode = .streaming
        let session = try await coordinator.startRecording(configuration: configuration)
        XCTAssertFalse(session.events.contains { $0.kind == .liveTranscriptionDeferred })
        func settle(_ detail: String, _ condition: () async -> Bool) async throws {
            for _ in 0..<5_000 {
                if await condition() { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            throw NSError(domain: "RetainedPCMSilentWindows", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
        }

        var words = MeetingPCMTranscriptBatch(segments: [self.makeTranscriptSegment(sourceTrackID: microphone.id, speakerID: nil)])
        words.sourceTrack = microphone
        try await processing.checkpoint(words)
        try await settle("The stored words are shown and written") {
            guard coordinator.liveTranscript.utterances.count == 1 else { return false }
            return await store.snapshots.last?.transcriptSegments.count == 1
        }
        // Six seconds of voiced microphone audio on the session clock wait for their text.
        try self.emitVoicedMicrophoneAudio(0..<6, of: session, through: capture)
        try await settle("Captured speech waits for its own acknowledgement") {
            coordinator.pendingSpeech.tokens.contains { $0.source == .you && $0.end > 5 }
        }
        var opening = MeetingPCMTranscriptBatch(segments: [])
        opening.sourceTrack = microphone
        // The stored word ends at one second, so only this window can release audio up to 1.5.
        opening.protectedSourceIntervals = [0..<1.5]
        try await processing.checkpoint(opening)
        try await settle("The opening window is acknowledged") {
            !coordinator.pendingSpeech.tokens.contains { $0.source == .you && $0.start < 1.5 - 0.000_001 }
        }
        XCTAssertTrue(coordinator.pendingSpeech.tokens.contains { $0.source == .you && $0.end > 5 })

        let savesBefore = await store.snapshots.count
        let revisionBefore = coordinator.liveTranscript.revision
        let storedBefore = try XCTUnwrap(coordinator.currentSession)
        var publications = 0
        let observation = coordinator.$liveTranscript.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }
        for window in 15..<60 {
            var silent = MeetingPCMTranscriptBatch(segments: [])
            silent.sourceTrack = microphone
            silent.protectedSourceIntervals = [Double(window) * 0.1..<Double(window + 1) * 0.1]
            try await processing.checkpoint(silent)
        }
        try await settle("Each silent window still acknowledges its measured source interval") {
            !coordinator.pendingSpeech.tokens.contains { $0.source == .you && $0.start < 6 - 0.000_001 }
        }
        XCTAssertEqual(coordinator.currentSession, storedBefore, "The session is untouched, including its change stamp")
        XCTAssertEqual(publications, 0, "A window without stored content never republishes the reading history")
        XCTAssertEqual(coordinator.liveTranscript.revision, revisionBefore)
        let savesAfterSilence = await store.snapshots.count
        XCTAssertEqual(savesAfterSilence, savesBefore, "A window without stored content never saves the session")

        // A window that changes only what the session claims is content, not an acknowledgement.
        var incomplete = MeetingPCMTranscriptBatch(segments: [], isComplete: false)
        incomplete.sourceTrack = microphone
        try await processing.checkpoint(incomplete)
        try await settle("The changed claim is written") { await store.snapshots.last?.transcriptIsComplete == false }
        let savesAfterClaim = await store.snapshots.count
        XCTAssertEqual(savesAfterClaim, savesBefore + 1, "The silent windows and this one cost exactly the one write that carried a change")
        let persisted = try await disk.load(id: session.id)
        XCTAssertEqual(persisted?.transcriptIsComplete, false)
        XCTAssertEqual(persisted?.transcriptSegments.count, 1)
    }

    /// A silent window can arrive while the history projection of an earlier word is still
    /// running. It keeps its place behind that word: the speech evidence of its source time
    /// stays until the word is shown, and one more coalesced projection pass releases it.
    func testRetainedPCMSilentWindowBehindRunningProjectionKeepsItsOrder() async throws {
        let suite = "RetainedPCMSilentWindowOrder.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.fluidMeetEnabled = true
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        let directory = self.makeTempDirectory()
        let store = MeetingSessionStore(rootDirectory: directory)
        let capture = StubCaptureController(), processing = MemoryCheckpointProcessingController()
        let microphone = self.makeMicrophoneTrack(chunks: [])
        var application = self.makeMicrophoneTrack(chunks: [])
        application.kind = .applicationAudio
        capture.startResult = .init(tracks: [microphone, application], firstPresentationTime: nil)
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture,
            processing: processing, audioArbiter: StubArbiter(), settings: settings,
            registeredModelsExistOnDisk: { _ in true })
        self.addTeardownBlock { @MainActor in
            await coordinator.shutdownForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        var configuration = self.makeConfiguration()
        configuration.mode = .onlineCall
        configuration.application = .init(bundleIdentifier: "us.zoom.xos", displayName: "Synthetic Zoom")
        configuration.audioStorageMode = .retainedFiles
        configuration.languageCode = "en"
        configuration.speakerProcessingMode = .streaming
        let session = try await coordinator.startRecording(configuration: configuration)
        XCTAssertFalse(session.events.contains { $0.kind == .liveTranscriptionDeferred })
        func settle(_ detail: String, _ condition: () async -> Bool) async throws {
            for _ in 0..<10_000 {
                if await condition() { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            throw NSError(domain: "RetainedPCMSilentWindowOrder", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
        }
        func word(from start: Double, on track: MeetingAudioTrack) -> MeetingTranscriptSegment {
            MeetingTranscriptSegment(id: UUID(), start: .init(value: Int64((start * 1_000).rounded()), timescale: 1_000),
                end: .init(value: Int64(((start + 0.5) * 1_000).rounded()), timescale: 1_000),
                sourceTrackID: track.id, speakerID: nil, text: "Hello", revision: 1,
                status: .final, overlap: .none, completeness: .complete)
        }

        // A long call: one pass over 4 000 stored words of the other side takes measurable
        // time off the main actor, so a window delivered right behind a word finds it running.
        // Words of the other source release no microphone evidence.
        var history = MeetingPCMTranscriptBatch(segments: (0..<4_000).map { word(from: Double($0) * 0.9, on: application) })
        history.sourceTrack = application
        try await processing.checkpoint(history)
        try await settle("The stored words of the call are shown") { coordinator.liveTranscript.utterances.count == 4_000 }

        var arrivedBehindRunningProjection = false
        for attempt in 0..<12 where !arrivedBehindRunningProjection {
            // Two seconds of microphone speech: a word in the first one, nothing recognized in the second.
            let start = Double(attempt) * 2
            let silence = (start + 1)..<(start + 2)
            func waitsInSilence(_ pending: MeetingPendingSpeechSnapshot) -> Bool {
                pending.tokens.contains {
                    $0.source == .you && $0.start < silence.upperBound - 0.000_001 && $0.end > silence.lowerBound + 0.000_001
                }
            }
            try self.emitVoicedMicrophoneAudio(start..<(start + 2), of: session, through: capture)
            try await settle("Captured speech of the silent second waits for its acknowledgement") {
                waitsInSilence(coordinator.pendingSpeech)
            }
            let spoken = word(from: start, on: microphone)
            var words = MeetingPCMTranscriptBatch(segments: [spoken])
            words.sourceTrack = microphone
            words.protectedSourceIntervals = [start..<(start + 1)]
            var silent = MeetingPCMTranscriptBatch(segments: [])
            silent.sourceTrack = microphone
            silent.protectedSourceIntervals = [silence]

            var publications = 0
            var heldWhenWordWasShown: Bool?, wordShownWhenReleased: Bool?
            let shown = coordinator.$liveTranscript.dropFirst().sink { next in
                publications += 1
                if heldWhenWordWasShown == nil, next.utterances.contains(where: { $0.id == spoken.id }) {
                    heldWhenWordWasShown = waitsInSilence(coordinator.pendingSpeech)
                }
            }
            let released = coordinator.$pendingSpeech.dropFirst().sink { next in
                if wordShownWhenReleased == nil, !waitsInSilence(next) {
                    wordShownWhenReleased = coordinator.liveTranscript.utterances.contains { $0.id == spoken.id }
                }
            }
            // Both windows are queued before the delivery worker reaches the main actor, so
            // the silent one is delivered as soon as the word has started its projection.
            try await processing.checkpoint(words)
            try await processing.checkpoint(silent)
            try await settle("The silent window is acknowledged") { wordShownWhenReleased != nil }
            shown.cancel()
            released.cancel()
            XCTAssertEqual(heldWhenWordWasShown, true,
                           "Attempt \(attempt): the speech evidence of the silent window stays until the earlier word is shown")
            XCTAssertEqual(wordShownWhenReleased, true,
                           "Attempt \(attempt): the acknowledgement of a silent window never overtakes the word before it")
            XCTAssertFalse(waitsInSilence(coordinator.pendingSpeech), "Attempt \(attempt): the silent window is released afterwards")
            XCTAssertLessThanOrEqual(publications, 2, "Attempt \(attempt): a waiting window costs at most one more projection pass")
            // One publication: the window arrived after the projection had finished and was
            // acknowledged at once. Two: it waited behind the running projection and joined
            // one more coalesced pass. Only that order is the subject of this test.
            arrivedBehindRunningProjection = publications == 2
        }
        XCTAssertTrue(arrivedBehindRunningProjection,
                      "No silent window arrived while the projection of the earlier word was running")
    }

    /// The end-of-meeting question waits while somebody is talking. Streaming recordings, with and
    /// without saved audio, publish their words past the older caption route and must say so too.
    func testStreamedWordsCountAsRecentSpeechWithAndWithoutSavedAudio() async throws {
        for storage in [MeetingAudioStorageMode.retainedFiles, .memoryOnly] {
            let suite = "StreamedSpeechTime.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let settings = SettingsStore(defaults: defaults)
            settings.fluidMeetEnabled = true
            settings.selectedSpeechModel = .parakeetTDTv2
            settings.meetingTranscriptionBackendID = .productionDefault
            let directory = self.makeTempDirectory()
            let capture = StubCaptureController(), processing = MemoryCheckpointProcessingController()
            let microphone = self.makeMicrophoneTrack(chunks: [])
            capture.startResult = .init(tracks: [microphone], firstPresentationTime: nil)
            let coordinator = MeetingSessionCoordinator(store: MeetingSessionStore(rootDirectory: directory), capture: capture,
                processing: processing, audioArbiter: StubArbiter(), settings: settings,
                registeredModelsExistOnDisk: { _ in true })
            self.addTeardownBlock { @MainActor in
                await coordinator.shutdownForTermination()
                try? FileManager.default.removeItem(at: directory)
            }
            var configuration = self.makeConfiguration()
            configuration.audioStorageMode = storage
            configuration.languageCode = "en"
            if storage == .retainedFiles { configuration.speakerProcessingMode = .streaming }
            else { configuration.speakerLabelsEnabled = false }
            _ = try await coordinator.startRecording(configuration: configuration)
            XCTAssertNil(coordinator.lastLiveSpeechAt, "\(storage): nobody has spoken yet")
            XCTAssertEqual(coordinator.liveTranscript.availability, .available, "\(storage): a quiet start is listening, not a fault")
            XCTAssertGreaterThan(coordinator.liveTranscript.revision, 0, "\(storage): a poller learns that captions work")

            var heard: [Date] = []
            for count in 1...2 {
                let spokenAfter = Date()
                var words = MeetingPCMTranscriptBatch(segments: [self.makeTranscriptSegment(sourceTrackID: microphone.id, speakerID: nil)])
                words.sourceTrack = microphone
                try await processing.checkpoint(words)
                for _ in 0..<5_000 where coordinator.liveTranscript.utterances.count < count {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
                XCTAssertEqual(coordinator.liveTranscript.utterances.count, count, "\(storage)")
                let time = try XCTUnwrap(coordinator.lastLiveSpeechAt, "\(storage): shown words are speech")
                XCTAssertGreaterThanOrEqual(time, spokenAfter, "\(storage): every new word moves the time")
                heard.append(time)
            }

            // A window without words may republish the captions, but nobody said anything in it.
            var silent = MeetingPCMTranscriptBatch(segments: [])
            silent.sourceTrack = microphone
            try await processing.checkpoint(silent)
            XCTAssertEqual(coordinator.lastLiveSpeechAt, heard.last, "\(storage): silence is not speech")
        }
    }

    /// Voiced microphone audio on the session clock, in the 20 ms packets a capture callback delivers.
    private func emitVoicedMicrophoneAudio(_ seconds: Range<Double>, of session: MeetingSession,
                                           through capture: StubCaptureController) throws {
        let clock = Double(session.timebase.startedHostTime) * Double(session.timebase.machTimebaseNumerator)
            / Double(session.timebase.machTimebaseDenominator) / 1_000_000_000
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                channels: 1, interleaved: false))
        for frame in Int((seconds.lowerBound / 0.02).rounded())..<Int((seconds.upperBound / 0.02).rounded()) {
            let start = Double(frame) * 0.02
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 320))
            buffer.frameLength = 320
            try XCTUnwrap(buffer.floatChannelData?[0]).update(repeating: 0.018 + 0.011 * Float(sin(start * 6 * .pi)), count: 320)
            capture.emitLive(kind: .microphone, sampleBuffer: try XCTUnwrap(meetingMicrophoneSynthesizeSampleBuffer(
                from: buffer, presentationTime: CMTime(seconds: clock + start, preferredTimescale: 1_000_000_000))))
        }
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

    private func makeTranscriptSegment(
        sourceTrackID: MeetingAudioTrackID,
        speakerID: SessionSpeakerID?
    ) -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: 0, timescale: 1000),
            end: MeetingMediaTime(value: 1000, timescale: 1000),
            sourceTrackID: sourceTrackID,
            speakerID: speakerID,
            text: "Hello",
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete
        )
    }
}

/// A smaller copy of the StubCaptureController in MeetingRecoveryTests.swift: these tests use only its
/// start result and its live audio handler.
private final class StubCaptureController: MeetingCaptureControlling, @unchecked Sendable {
    var startResult = MeetingCaptureStartResult(tracks: [], firstPresentationTime: nil)
    private var liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?

    func emitLive(kind: MeetingAudioTrackKind, sampleBuffer: CMSampleBuffer) {
        self.liveAudioHandler?(kind, sampleBuffer)
    }

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        self.liveAudioHandler = liveAudioHandler
        return self.startResult
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        MeetingCaptureStopResult(tracks: [], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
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

/// A smaller copy of the GatedHealthPersistenceStore in MeetingRecoveryTests.swift: these tests never
/// arm its gate, so only the real disk store and the record of saved snapshots remain.
private actor GatedHealthPersistenceStore: MeetingSessionStoring {
    private let inner: MeetingSessionStore
    private(set) var snapshots: [MeetingSession] = []
    init(inner: MeetingSessionStore) { self.inner = inner }
    func create(_ session: MeetingSession) async throws { try await inner.create(session) }
    func save(_ session: MeetingSession) async throws {
        try await inner.save(session)
        snapshots.append(session)
    }
    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.load(id: id) }
    func loadAll() async throws -> [MeetingSession] { try await inner.loadAll() }
    func loadRecoverable() async throws -> [MeetingSession] { try await inner.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await inner.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? { try await inner.existingSessionDirectory(for: id) }
    func delete(id: MeetingSessionID) async throws { try await inner.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await inner.deleteAudioFiles(for: id) }
}

@MainActor
private final class MemoryCheckpointProcessingController: MeetingProcessingControlling {
    private(set) var validatedBackendIDs: [MeetingBackendID] = []
    private(set) var preparedSession: MeetingSession?
    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        // This explicit synthetic processor implements the memory checkpoint path under test.
        self.validatedBackendIDs.append(backendID)
        guard let descriptor = MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID) else {
            throw MeetingBackendError.unknownBackend(backendID)
        }
        return descriptor
    }
    private var operation: (@MainActor (MeetingPCMTranscriptBatch) async throws -> Void)?
    private(set) var cancelCount = 0
    var processError: Error?
    private(set) var processCount = 0
    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL, checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws { preparedSession = session; operation = checkpoint }
    func checkpoint(_ batch: MeetingPCMTranscriptBatch) async throws { try await operation?(batch) }
    var onCancel: (@MainActor () async -> Void)?
    func cancelMemoryAudio(sessionID: MeetingSessionID) async {
        cancelCount += 1
        await onCancel?()
        operation = nil
    }
    func process(session: MeetingSession, sessionDirectory: URL, progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        processCount += 1
        if let processError { throw processError }
        let attempt = MeetingProcessingAttempt(id: UUID(), startedAt: session.startedAt, completedAt: Date(), stage: .completed,
            pipelineVersion: 13, asrProvider: "synthetic", asrModel: "synthetic", languageCode: session.languageCode,
            diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil)
        return MeetingProcessingResult(speakers: session.speakers, segments: session.transcriptSegments, attempt: attempt)
    }
}
