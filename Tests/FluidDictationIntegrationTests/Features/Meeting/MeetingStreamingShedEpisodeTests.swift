import AVFoundation
import Combine
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// One shed episode of live recognition through the production capture tee, streaming consumer and
/// session owner, then one saved-audio pass at Stop. Moved from MeetingParakeetNemotronBackendTests.swift,
/// a parent file; the fixtures below are local copies of its private ones, with the recognizer hold that
/// only this test uses.
@MainActor
final class MeetingStreamingShedEpisodeTests: XCTestCase {
    /// One shed episode through the production path: the capture tee, the pipeline's streaming
    /// consumer and the session owner. Only the devices and the model are replaced. A held
    /// recognizer fills the 60-second budget and ten seconds are shed. After it recovers the
    /// same attempt keeps transcribing and the session reports incomplete coverage once.
    /// The recording kept the shed interval, so Stop joins the live attempt and takes one
    /// pass over the saved audio: the stored transcript is complete. The microphone delivers
    /// its first packet one second after the recording origin, so the admitted minute covers
    /// seconds 1 to 61 of the recording, the shed interval 61 to 71, and later audio starts at 71.
    func testShedEpisodeKeepsLiveTranscriptionAndStopProcessesSavedAudioOnce() async throws {
        let hold = OnlinePipelineHold()
        let rig = try await self.startRecording(hold: hold)
        let pipeline = rig.pipeline, runtime = rig.runtime, processing = rig.processing
        let capture = rig.capture, coordinator = rig.coordinator, store = rig.store, started = rig.session
        let track = try XCTUnwrap(started.audioTracks.first)
        XCTAssertNotNil(pipeline.memoryAttempts[started.id], "Live transcription was admitted at Start")
        func coverageEvents(_ session: MeetingSession?) -> [MeetingSessionEvent] {
            session?.events.filter { $0.kind == .transcriptCoverageIncomplete } ?? []
        }
        func wordStarts(_ session: MeetingSession?) -> [Double] {
            (session?.transcriptSegments ?? []).map(\.start.seconds).sorted()
        }

        // The recognizer makes no progress. Sixty seconds fill the budget and ten are shed.
        try await Self.offerMicrophone(capture, halfSeconds: 0..<140)
        try await Self.onlineSettle("The shed episode reaches the session") { coverageEvents(coordinator.activeSession).count == 1 }
        XCTAssertEqual(capture.shedReports, 1, "One episode is reported once")
        XCTAssertEqual(capture.interruptions, [], "Nothing is deferred and no other interruption is raised")
        XCTAssertEqual(coverageEvents(coordinator.activeSession).first?.trackID, track.id,
                       "The streaming consumer of this source reported the episode, not the capture intake")
        XCTAssertEqual(coordinator.activeSession?.transcriptIsComplete, false)
        XCTAssertEqual(coordinator.state, .recording(started.id), "A shed interval neither degrades nor ends the recording")
        XCTAssertNotNil(pipeline.memoryAttempts[started.id], "The live attempt is not torn down")
        XCTAssertEqual(wordStarts(coordinator.activeSession), [], "Nothing is published while the recognizer is held")

        // It recovers: the admitted minute is transcribed and admission resumes.
        await hold.release()
        try await Self.onlineSettle("The admitted minute is published") { wordStarts(coordinator.activeSession).count >= 120 }
        try await Self.offerMicrophone(capture, halfSeconds: 140..<190)
        try await Self.onlineSettle("Audio after the shed interval is published") { wordStarts(coordinator.activeSession).count >= 160 }
        let live = wordStarts(coordinator.activeSession)
        XCTAssertFalse(coordinator.activeSession?.events.contains { $0.kind == .liveTranscriptionDeferred } ?? true,
                       "The session owner accepted every live window")
        XCTAssertEqual(live.filter { $0 < 61.25 }.count, 120, "Every word of the admitted minute is published")
        XCTAssertTrue(live.allSatisfy { $0 < 61.25 || $0 > 70.75 }, "No word is placed inside the shed interval: \(live.filter { $0 >= 61.25 && $0 <= 70.75 })")
        // The full window, and the open one as well if this machine paused for a second meanwhile.
        XCTAssertTrue([40, 50].contains(live.filter { $0 > 70.75 }.count), "Audio after the interval is transcribed at its own recording time")
        guard case .available = coordinator.liveTranscript.availability else {
            return XCTFail("The live transcript stays available after a shed interval")
        }
        XCTAssertEqual(coordinator.state, .recording(started.id))
        XCTAssertEqual(capture.shedReports, 1)
        XCTAssertEqual(capture.interruptions, [])
        XCTAssertNotNil(pipeline.memoryAttempts[started.id])

        // The writer kept the whole recording. This capture has no writer, so the test supplies
        // its finalized audio, and the saved-audio pass returns the words of the shed interval.
        let chunk = self.makeChunk(sequence: 0, start: 1, end: 96)
        let chunkURL = chunk.fileURL(relativeTo: try await store.sessionDirectory(for: started.id))
        try FileManager.default.createDirectory(at: chunkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: Int(chunk.byteCount)).write(to: chunkURL)
        capture.savedAudio = [chunk]
        processing.savedAudioWords = (0..<20).map { index in
            let start = 61.25 + Double(index) * 0.5
            return MeetingTranscriptSegment(id: UUID(), start: .init(value: Int64(start * 1_000), timescale: 1_000),
                end: .init(value: Int64((start + 0.25) * 1_000), timescale: 1_000), sourceTrackID: track.id, speakerID: nil,
                text: "saved", revision: 0, status: .final, overlap: .none, completeness: .complete)
        }
        let completed = try await coordinator.stopAndTranscribe()
        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(processing.savedAudioPasses.count, 1,
                       "Stop joins the live attempt and processes the saved audio exactly once")
        let liveWords = try XCTUnwrap(processing.savedAudioPasses.first)
        XCTAssertEqual(liveWords.count, 170,
                       "The live text, with the Stop tail, is stored before the pass and stays if the pass fails")
        XCTAssertTrue(liveWords.allSatisfy { $0 < 61.25 || $0 > 70.75 })
        XCTAssertEqual(completed.transcriptIsComplete, true, "The saved audio covers the shed interval")
        XCTAssertEqual(coverageEvents(completed).count, 0, "The receipt ends with the pass that covers it")
        XCTAssertFalse(completed.events.contains { $0.kind == .liveTranscriptionDeferred })
        XCTAssertEqual(capture.interruptions, [])
        let final = wordStarts(completed)
        XCTAssertEqual(final.count, 190, "The live words and the twenty words of the shed interval")
        XCTAssertEqual(final.filter { $0 >= 61.25 && $0 <= 70.75 }.count, 20)
        XCTAssertEqual(final.first ?? -1, 1, accuracy: 0.01)
        XCTAssertEqual(final.last ?? 0, 95.5, accuracy: 0.01)
        let loaded = try await store.load(id: started.id)
        let stored = try XCTUnwrap(loaded)
        XCTAssertEqual(stored.state, .completed)
        XCTAssertEqual(stored.transcriptIsComplete, true)
        XCTAssertEqual(coverageEvents(stored).count, 0)
        XCTAssertEqual(wordStarts(stored), final)
        XCTAssertEqual(runtime.evidence.count("scope-open"), 1, "One live attempt served the whole recording")
        XCTAssertEqual(runtime.evidence.count("scope-cleaned"), 1)
        XCTAssertEqual(runtime.evidence.count("replay"), 0)
        XCTAssertNil(pipeline.memoryAttempts[started.id])
        let attemptID = try XCTUnwrap(processing.attemptID)
        let overload = await MeetingDiagnosticsLog.lines(containing: attemptID.uuidString).filter { $0.contains("overload state=") }
        XCTAssertEqual(overload.count, 2, "One episode has one opening and one closing line: \(overload)")
        XCTAssertTrue(overload.first?.contains("state=shedding") == true)
        XCTAssertTrue(overload.last?.contains("state=recovered") == true
            && overload.last?.contains("shedFrames=160000 shedMs=10000") == true,
            "Exactly the ten seconds above the budget were shed: \(overload.last ?? "none")")
    }

    /// The microphone is muted right after a phrase: no packet follows, not even silence. The words
    /// of the phrase appear and its waves go away while the microphone is still muted. After unmute
    /// recognition continues at the real recording time.
    func testMutedMicrophoneStillShowsItsLastWordsAndClearsTheirWaves() async throws {
        let rig = try await self.startRecording()
        let coordinator = rig.coordinator, capture = rig.capture
        func wordStarts() -> [Double] { (coordinator.activeSession?.transcriptSegments ?? []).map(\.start.seconds).sorted() }
        func waves() -> [MeetingPendingSpeechToken] { coordinator.pendingSpeech.tokens.filter { $0.source == .you } }

        try await Self.offerMicrophone(capture, halfSeconds: 0..<6)
        try await Self.onlineSettle("The phrase waits for recognition as waves") { !waves().isEmpty || wordStarts().count == 6 }
        try await Self.onlineSettle("The words said before the mute are published") { wordStarts().count == 6 }
        try await Self.onlineSettle("Their waves are gone") { waves().isEmpty }
        XCTAssertEqual(coordinator.state, .recording(rig.session.id))
        XCTAssertEqual(capture.interruptions, [], "A mute is not a loss")

        try await Self.offerMicrophone(capture, halfSeconds: 40..<44, afterGap: true)
        try await Self.onlineSettle("Words after unmute are published") { wordStarts().count == 10 }
        XCTAssertEqual(wordStarts().filter { $0 < 4 }.count, 6)
        XCTAssertEqual(wordStarts().filter { $0 > 20.9 }.count, 4, "The muted time stays in the recording clock: \(wordStarts())")
        XCTAssertNil(coordinator.activeSession?.events.first { $0.kind == .transcriptCoverageIncomplete })
        XCTAssertEqual(rig.runtime.evidence.count("scope-open"), 1)
    }

    /// The speaker model scores sound only together with the sound after it, so at a mute it stays
    /// behind the recognizer. The last words are then shown before their speaker is known, and are
    /// stored once sound comes again. Their waves must not wait for that.
    func testMutedMicrophoneShowsItsLastWordsWhileTheirSpeakerIsStillUnknown() async throws {
        let rig = try await self.startRecording(diarizationLagFrames: 40_000)
        let coordinator = rig.coordinator
        func stored() -> Int { coordinator.activeSession?.transcriptSegments.count ?? 0 }
        func shown() -> String { coordinator.liveTranscript.partials[.you]?.text ?? "" }

        try await Self.offerMicrophone(rig.capture, halfSeconds: 0..<6)
        try await Self.onlineSettle("The last word before the mute is shown") { shown().contains("synthetic-40000") }
        try await Self.onlineSettle("No wave is left") { !coordinator.pendingSpeech.tokens.contains { $0.source == .you } }
        XCTAssertLessThan(stored(), 6, "This speaker model has not reached the last words")

        try await Self.offerMicrophone(rig.capture, halfSeconds: 40..<48, afterGap: true)
        try await Self.onlineSettle("The words before the mute are stored after unmute") {
            (coordinator.activeSession?.transcriptSegments ?? []).filter { $0.start.seconds < 4 }.count == 6
        }
    }

    /// The page says that all the text is here as soon as the last window is recognized, also when a
    /// mute, a pause or its full length closed that window before Stop. The speaker model works on.
    func testStopTellsThatAllTheTextIsHereBeforeTheLastSpeakersAreKnown() async throws {
        for closesBeforeStop in [true, false] {
            let rig = try await self.startRecording(diarizationLagFrames: 40_000)
            let coordinator = rig.coordinator
            var ending: [(text: String, stored: Int)] = []
            let watching = coordinator.$liveTranscript.sink { live in
                guard live.endsRecording else { return }
                ending.append((live.utterances.map(\.text).joined(separator: " ") + " " + (live.partials[.you]?.text ?? ""),
                               coordinator.activeSession?.transcriptSegments.count ?? 0))
            }
            defer { watching.cancel() }
            try await Self.offerMicrophone(rig.capture, halfSeconds: 0..<6)
            if closesBeforeStop {
                try await Self.onlineSettle("The silence of the source closed the window") {
                    coordinator.liveTranscript.partials[.you]?.text.contains("synthetic-40000") == true
                }
            }
            XCTAssertTrue(ending.isEmpty, "The recording goes on")
            let completed = try await coordinator.stopAndTranscribe()
            XCTAssertEqual(completed.transcriptSegments.count, 6)
            let first = try XCTUnwrap(ending.first, "closed before Stop: \(closesBeforeStop)")
            for index in 0..<6 { XCTAssertTrue(first.text.contains("synthetic-\(index * 8_000)"), first.text) }
            XCTAssertLessThan(first.stored, 6, "The last speakers were still unknown")
            await coordinator.shutdownForTermination()
        }
    }

    private struct Rig {
        let pipeline: MeetingProcessingPipeline
        let runtime: OnlinePipelineRuntime
        let processing: OnlineCoordinatorProcessing
        let capture: OnlineTeeCapture
        let coordinator: MeetingSessionCoordinator
        let store: MeetingSessionStore
        let session: MeetingSession
    }

    /// A started recording with saved audio and live text. Only the devices and the model are replaced.
    private func startRecording(hold: OnlinePipelineHold? = nil, diarizationLagFrames: Int = 0) async throws -> Rig {
        let suite = "OnlineStreamingCoordinator.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .parakeetTDTv2
        settings.meetingTranscriptionBackendID = .productionDefault
        settings.meetingAudioRetentionPolicy = .never
        let store = MeetingSessionStore(rootDirectory: try self.makeTempSessionDirectory())
        let service = OnlinePipelineService(), runtime = OnlinePipelineRuntime(hold: hold, diarizationLagFrames: diarizationLagFrames)
        let pipeline = MeetingProcessingPipeline(asrServiceProvider: { service }, managesModelResidency: true,
            serializationGate: MeetingProcessingSerializationGate(), meetingRuntimeFactory: { _ in runtime })
        let processing = OnlineCoordinatorProcessing(pipeline: pipeline, runtime: runtime)
        // The same consumer factory that AppServices gives the capture engine.
        let capture = OnlineTeeCapture(consumerFactory: { session, _, track, event in
            try await pipeline.memoryConsumer(for: session.id, track: track, eventHandler: event)
        })
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: processing,
            audioArbiter: OnlineSessionArbiter(), settings: settings,
            prepareRegisteredSpeakerResources: { _ in }, registeredModelsExistOnDisk: { _ in true })
        addTeardownBlock { @MainActor in
            await hold?.release()
            await coordinator.shutdownForTermination()
            defaults.removePersistentDomain(forName: suite)
        }
        var configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic meeting",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic"))
        configuration.audioStorageMode = .retainedFiles
        configuration.speakerProcessingMode = .streaming
        configuration.languageCode = "en"
        let started = try await coordinator.startRecording(configuration: configuration)
        return .init(pipeline: pipeline, runtime: runtime, processing: processing, capture: capture,
                     coordinator: coordinator, store: store, session: started)
    }

    /// Half-second microphone packets on the recording clock, offered through the capture tee.
    /// The first packet starts one second after the recording origin. Each packet is joined
    /// through the tee's conversion queue before the next one, so the tee's own two-second
    /// intake never fills and only the streaming consumer can shed.
    private static func offerMicrophone(_ capture: OnlineTeeCapture, halfSeconds: Range<Int>,
                                        afterGap: Bool = false) async throws {
        let input = try XCTUnwrap(capture.input)
        let origin = input.clock.origin.convertScale(1_000_000_000, method: .default).value + 1_000_000_000
        for index in halfSeconds {
            let start = CMTime(value: origin + Int64(index) * 500_000_000, timescale: 1_000_000_000)
            let end = CMTime(value: origin + Int64(index + 1) * 500_000_000, timescale: 1_000_000_000)
            let mapping = try input.clock.mapping(frameCount: 8_000, start: start, end: end,
                discontinuityBefore: afterGap && index == halfSeconds.lowerBound)
            let sample = try input.clock.timedCopy(try Self.onlinePCM(samples: Self.voiced(from: index * 8_000), startFrame: index * 8_000),
                mapping: mapping, producerEpoch: input.epoch)
            input.tee.offer(kind: .microphone, sample: sample)
            await input.tee.drainEnqueuedPackets()
        }
    }

    private static func onlineSettle(_ detail: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "OnlinePipelineSettle", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeChunk(
        sequence: Int,
        start: Double,
        end: Double,
        path: String = "tracks/microphone/chunk_0.caf",
        sha256: String = String(repeating: "a", count: 64),
        byteCount: Int64 = 1024
    ) -> MeetingAudioChunk {
        MeetingAudioChunk(
            id: UUID(),
            sequence: sequence,
            relativeFilePath: path,
            presentationStart: MeetingMediaTime(value: Int64((start * 1000).rounded()), timescale: 1000),
            presentationEnd: MeetingMediaTime(value: Int64((end * 1000).rounded()), timescale: 1000),
            discontinuities: [],
            sha256: sha256,
            byteCount: byteCount,
            finalizationState: .finalized
        )
    }

    private func makeTempSessionDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("composite-backend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Half a second whose level rises and falls like a voice, so the capture side shows waves for it.
    private static func voiced(from frame: Int) -> [Float] {
        (0..<8_000).map { 0.018 + 0.011 * Float(sin(Double((frame + $0) / 320) * 0.02 * 6 * .pi)) }
    }
    private static func onlinePCM(samples: [Float], startFrame: Int) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        return try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer,
            presentationTime: CMTime(value: Int64(startFrame), timescale: 16_000))
    }
}

private enum OnlinePipelineFailure: Error { case unexpected }

@MainActor
private final class OnlinePipelineService: MeetingASRServicing {
    var residencyEntries = 0
    var residencyExits = 0
    var isRunning: Bool { false }
    var fileTranscriptionProvider: any TranscriptionProvider { fatalError("Unused synthetic provider") }
    func acquireExclusiveActivity(_ activity: ASRExclusiveActivity) throws -> ASRActivityLease { .init(id: UUID(), activity: activity) }
    func releaseExclusiveActivity(_ lease: ASRActivityLease) {}
    func prepareMeetingAudioHandoff(_ lease: ASRActivityLease) async throws {}
    func completeMeetingAudioHandback(_ lease: ASRActivityLease) async {}
    func ensureAsrReady() async throws { throw OnlinePipelineFailure.unexpected }
    func meetingResidencyParticipant() -> MeetingModelParticipant {
        .init(owner: "synthetic", snapshot: { nil }, suspend: {}, restore: { _ in })
    }
    func withMeetingModelResidency<T>(attemptID: UUID, acceptsCompletedCancellation: (T) -> Bool,
        work: nonisolated(nonsending) () async throws -> T) async throws -> T {
        guard residencyEntries == residencyExits else { throw OnlinePipelineFailure.unexpected }
        residencyEntries += 1
        defer { residencyExits += 1 }
        return try await work()
    }
    func withPreparedMeetingASR<T>(attemptID: UUID, configuration: MeetingFinalProcessingConfiguration,
        body: nonisolated(nonsending) @escaping (any TranscriptionProvider) async throws -> T) async throws -> T { throw OnlinePipelineFailure.unexpected }
    func transcribeMeetingSamples(_ samples: [Float], provider: any TranscriptionProvider, languageCode: String) async throws -> ASRTranscriptionResult { throw OnlinePipelineFailure.unexpected }
    func transcribeMeetingSamplesWithTimings(_ samples: [Float], provider: any TranscriptionProvider) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) { throw OnlinePipelineFailure.unexpected }
    func transcribeMeetingFile(at fileURL: URL, provider: any TranscriptionProvider) async throws -> ASRTranscriptionResult { throw OnlinePipelineFailure.unexpected }
}

private final class OnlineSessionArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}

/// Holds every recognizer call that arrives before the release. Later calls pass at once.
private actor OnlinePipelineHold {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if self.released { return }
        await withCheckedContinuation { self.waiters.append($0) }
    }
    func release() {
        self.released = true
        let waiting = self.waiters
        self.waiters = []
        for waiter in waiting { waiter.resume() }
    }
}

/// The real pipeline behind the session owner. Only model discovery and weights are replaced:
/// the attempt is registered with the synthetic runtime, as `onlinePipelineFixture` does, and
/// carries the coordinator's own protected text delivery and non-speech query, bound the way
/// `MeetingProcessingPipeline.prepareMemoryAudio(session:sessionDirectory:privacyRedactor:delivery:trackConfidentlyNonSpeech:)` binds them.
/// A pass over saved audio needs file-backed model inference. It is replaced by the words the
/// test supplies, added to what the session already stores.
@MainActor
private final class OnlineCoordinatorProcessing: MeetingProcessingControlling {
    let pipeline: MeetingProcessingPipeline
    private let runtime: OnlinePipelineRuntime
    private(set) var attemptID: UUID?
    var savedAudioWords: [MeetingTranscriptSegment] = []
    /// The word starts the session stored when each saved-audio pass began.
    private(set) var savedAudioPasses: [[Double]] = []
    init(pipeline: MeetingProcessingPipeline, runtime: OnlinePipelineRuntime) {
        self.pipeline = pipeline
        self.runtime = runtime
    }

    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        guard let descriptor = MeetingTranscriptionBackendRegistry.makeDefault().descriptor(for: backendID) else {
            throw MeetingBackendError.unknownBackend(backendID)
        }
        return descriptor
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws {
        throw OnlinePipelineFailure.unexpected
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            privacyRedactor: (any TranscriptTextRedacting)?,
                            delivery: MeetingProtectedPCMDelivery,
                            trackConfidentlyNonSpeech: MeetingTrackConfidentNonSpeechQuery?) async throws {
        var configuration = MeetingFinalProcessingConfiguration(asrModel: "synthetic-streaming", languageCode: "en",
            diarizationFingerprint: "synthetic-speaker-state", speakerProcessingMode: .streaming)
        configuration.recordingTimePolicy = session.timebase.recordingTimePolicy
        let descriptor = MeetingBackendDescriptor(id: .init(rawValue: "synthetic-online-stream"), version: "1",
            execution: .local, supportedLanguageCodes: ["en"], supportedTrackKinds: [.microphone, .applicationAudio],
            supportedFinalPrecisions: [.word], resultContract: .canonicalEvidence, knownLimits: [], analysisSampleRate: 16_000,
            supportedInputs: [.boundedMultiTrackPCM, .boundedMicrophonePCM], supportedSpeakerProcessingModes: [.streaming])
        let request = MeetingBackendRequest(attemptID: UUID(), session: session, sessionDirectory: sessionDirectory,
            configuration: configuration)
        let attempt = MeetingMemoryProcessingAttempt(request: request, descriptor: descriptor, runtime: self.runtime,
            archive: try MeetingMemoryAudioArchive(), redactor: privacyRedactor,
            checkpoint: { try delivery.checkpoint($0) }, preview: nil)
        attempt.trackConfidentlyNonSpeech = trackConfidentlyNonSpeech
        attempt.delivery = delivery
        self.attemptID = request.attemptID
        self.pipeline.memoryAttempts[session.id] = attempt
    }

    func cancelMemoryAudio(sessionID: MeetingSessionID) async { await self.pipeline.cancelMemoryAudio(sessionID: sessionID) }

    func process(session: MeetingSession, sessionDirectory: URL,
                 progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        // The pipeline reuses a registered live attempt. Without one it reads the saved audio.
        guard self.pipeline.memoryAttempts[session.id] == nil, session.hasRetryableAudio else {
            return try await self.pipeline.process(session: session, sessionDirectory: sessionDirectory, progress: progress)
        }
        self.savedAudioPasses.append(session.transcriptSegments.map(\.start.seconds))
        let attempt = MeetingProcessingAttempt(id: UUID(), startedAt: session.startedAt, completedAt: Date(), stage: .completed,
            pipelineVersion: 13, asrProvider: "synthetic", asrModel: "synthetic", languageCode: session.languageCode,
            diarizationModel: nil, lastCompletedTrackID: nil, errorCode: nil)
        return MeetingProcessingResult(speakers: session.speakers,
            segments: session.transcriptSegments + self.savedAudioWords, attempt: attempt)
    }
}

/// A capture runtime without devices. It composes the production capture tee, the recording
/// clock and the consumer factory the way `MeetingCaptureEngine.start` does, keeps the same
/// continuity receipt for Stop, and lets the test offer microphone packets.
private final nonisolated class OnlineTeeCapture: MeetingCaptureControlling, @unchecked Sendable {
    private let consumerFactory: MeetingCaptureEngine.MemoryConsumerFactory
    private let lock = NSLock()
    private let continuity = MeetingCaptureContinuityState()
    private var interruptionKinds: [MeetingInterruptionKind] = []
    private var shedReportCount = 0
    private var savedChunks: [MeetingAudioChunk] = []
    private var active: (tee: MeetingMultiTrackCaptureTee, track: MeetingAudioTrack, clock: MeetingRecordingClockContext, epoch: UInt64)?

    init(consumerFactory: @escaping MeetingCaptureEngine.MemoryConsumerFactory) { self.consumerFactory = consumerFactory }

    var recordingTimePolicy: MeetingRecordingTimePolicy? { .hostMonotonicV1 }
    /// Every interruption the capture side emitted, before the session owner deduplicates.
    var interruptions: [MeetingInterruptionKind] { self.lock.withLock { self.interruptionKinds } }
    /// How often the capture side reported a shed interval.
    var shedReports: Int { self.lock.withLock { self.shedReportCount } }
    /// The finalized audio a writer would hand back at Stop. This capture has no writer.
    var savedAudio: [MeetingAudioChunk] {
        get { self.lock.withLock { self.savedChunks } }
        set { self.lock.withLock { self.savedChunks = newValue } }
    }
    var input: (tee: MeetingMultiTrackCaptureTee, clock: MeetingRecordingClockContext, epoch: UInt64)? {
        self.lock.withLock { self.active.map { ($0.tee, $0.clock, $0.epoch) } }
    }

    func preflightPermissions() async throws {}

    func start(session: MeetingSession, configuration: MeetingCaptureConfiguration, sessionDirectory: URL,
               eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
               liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
        var health = MeetingTrackHealth.waiting
        health.status = .healthy
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic",
            format: nil, timebase: session.timebase, health: health, chunks: [])
        let continuity = self.continuity
        let observed: @Sendable (MeetingCaptureEvent) -> Void = { [weak self] event in
            continuity.observe(event)
            if case let .interrupted(kind, _, _) = event { self?.lock.withLock { self?.interruptionKinds.append(kind) } }
            if case .liveAudioShed = event { self?.lock.withLock { self?.shedReportCount += 1 } }
            eventHandler(event)
        }
        let clock = try MeetingRecordingClock(timebase: session.timebase).source(track.id)
        guard let tee = try await MeetingMultiTrackCaptureTee.prepare(session: session, configuration: configuration,
            tracks: [track], consumerFactory: self.consumerFactory, eventHandler: observed,
            liveAudioHandler: liveAudioHandler, privacyGate: nil, clockContexts: [.microphone: clock]) else {
            throw OnlinePipelineFailure.unexpected
        }
        let epoch = clock.reserveEpoch()
        self.lock.withLock { self.active = (tee, track, clock, epoch) }
        return .init(tracks: [track], firstPresentationTime: nil)
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        guard let active = self.lock.withLock({ () -> (tee: MeetingMultiTrackCaptureTee, track: MeetingAudioTrack, clock: MeetingRecordingClockContext, epoch: UInt64)? in
            defer { self.active = nil }
            return self.active
        }) else { throw MeetingCaptureError.noActiveCapture }
        try await active.tee.finish()
        var track = active.track
        track.health.status = .stopped
        track.chunks = self.savedAudio
        return MeetingCaptureStopResult(tracks: [track], stoppedAt: Date(),
            transcriptionDeferred: self.continuity.transcriptionDeferred,
            liveCoverageIncomplete: self.continuity.liveCoverageIncomplete,
            liveAudioShed: self.continuity.liveAudioShed)
    }

    func shutdownForTermination() async {
        let tee = self.lock.withLock { () -> MeetingMultiTrackCaptureTee? in
            defer { self.active = nil }
            return self.active?.tee
        }
        _ = try? await tee?.finish()
    }
}

private final nonisolated class OnlinePipelineEvidence: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    func record(_ event: String) { lock.withLock { events.append(event) } }
    func count(_ event: String) -> Int { lock.withLock { events.filter { $0 == event }.count } }
}

/// A copy of the OnlinePipelineRuntime in MeetingParakeetNemotronBackendTests.swift with the recognizer
/// hold this test needs and without the production assembly option it does not use.
private final nonisolated class OnlinePipelineRuntime: MeetingParakeetNemotronRunning, @unchecked Sendable {
    let evidence = OnlinePipelineEvidence()
    let hold: OnlinePipelineHold?
    /// How far the speaker model stays behind the recognizer until the recording ends.
    let diarizationLagFrames: Int
    init(hold: OnlinePipelineHold? = nil, diarizationLagFrames: Int = 0) {
        self.hold = hold; self.diarizationLagFrames = diarizationLagFrames
    }
    var supportsStreamingPCMProcessing: Bool { true }
    var supportsMultiTrackStreamingPCMProcessing: Bool { true }
    func preparePCMResources(attemptID: UUID, configuration: MeetingFinalProcessingConfiguration) async throws { evidence.record("prepare") }
    func withPreparedStreamingPCM(trackID: UUID, attemptID: UUID, configuration: MeetingFinalProcessingConfiguration,
        onProgress: nonisolated(nonsending) @escaping @Sendable (MeetingStreamingPCMObservation) async throws -> Void,
        body: nonisolated(nonsending) @escaping @Sendable (any MeetingPreparedStreamingPCMProcessing) async throws -> Void) async throws {
        evidence.record("scope-open")
        defer { evidence.record("scope-cleaned") }
        try await body(OnlinePipelinePrepared(track: trackID, attempt: attemptID, evidence: evidence,
            hold: hold, diarizationLagFrames: diarizationLagFrames, progress: onProgress))
    }
    func withPreparedStreamingPCMTracks(trackIDs: [UUID], attemptID: UUID, configuration: MeetingFinalProcessingConfiguration,
        onProgress: nonisolated(nonsending) @escaping @Sendable (UUID, MeetingStreamingPCMObservation) async throws -> Void,
        body: nonisolated(nonsending) @escaping @Sendable ([UUID: any MeetingPreparedStreamingPCMProcessing]) async throws -> Void) async throws {
        evidence.record("scope-open")
        defer { evidence.record("scope-cleaned") }
        let sessions = Dictionary(uniqueKeysWithValues: trackIDs.map { track in
            (track, OnlinePipelinePrepared(track: track, attempt: attemptID, evidence: evidence,
                hold: hold, diarizationLagFrames: diarizationLagFrames,
                progress: { try await onProgress(track, $0) }) as any MeetingPreparedStreamingPCMProcessing)
        })
        try await body(sessions)
    }
    func withNemotronDiarization(artifact: MeetingNemotronModelArtifact,
        _ body: nonisolated(nonsending) @escaping @Sendable (any MeetingNemotronDiarizerFactory) async throws -> MeetingNemotronPhaseResult) async throws -> MeetingNemotronPhaseResult {
        evidence.record("replay"); throw OnlinePipelineFailure.unexpected
    }
    func withPreparedASR(attemptID: UUID, configuration: MeetingFinalProcessingConfiguration,
        body: nonisolated(nonsending) @escaping @Sendable (any MeetingParakeetASRSession) async throws -> MeetingParakeetPhaseResult) async throws -> MeetingParakeetPhaseResult {
        evidence.record("replay"); throw OnlinePipelineFailure.unexpected
    }
}

/// A copy of the OnlinePipelinePrepared in MeetingParakeetNemotronBackendTests.swift with the recognizer
/// hold and without the production assembly branch.
private actor OnlinePipelinePrepared: MeetingPreparedStreamingPCMProcessing {
    let track: UUID
    let attempt: UUID
    let evidence: OnlinePipelineEvidence
    let hold: OnlinePipelineHold?
    let diarizationLagFrames: Int
    let progress: @Sendable (MeetingStreamingPCMObservation) async throws -> Void
    var accepted = 0
    init(track: UUID, attempt: UUID, evidence: OnlinePipelineEvidence,
        hold: OnlinePipelineHold? = nil, diarizationLagFrames: Int = 0,
        progress: @escaping @Sendable (MeetingStreamingPCMObservation) async throws -> Void) {
        self.track = track; self.attempt = attempt; self.evidence = evidence
        self.hold = hold; self.diarizationLagFrames = diarizationLagFrames; self.progress = progress
    }
    func recognize(window: MeetingPCMProgressiveWindow, offset: TimeInterval,
        preview: (nonisolated(nonsending) @Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?) async throws -> MeetingStreamingPCMObservation {
        evidence.record("recognize-entered")
        // A recognizer that makes no progress: the window it owns and those behind it stay pending.
        await hold?.wait()
        let start = Int((offset * 16_000).rounded())
        while let update = try await window.next() {
            accepted = start + update.totalFrames
            try await progress(observation(batch: .init(segments: []), final: false))
        }
        let words = stride(from: start, to: accepted, by: 8_000).map { frame in
            let start = Double(frame) / 16_000, end = min(Double(accepted) / 16_000, start + 0.4)
            return MeetingTranscriptSegment(id: UUID(), start: .init(value: Int64(frame), timescale: 16_000),
                end: .init(value: Int64((end * 16_000).rounded()), timescale: 16_000), sourceTrackID: track,
                speakerID: nil, text: "synthetic-\(frame)", revision: 0, status: .final, overlap: .none, completeness: .complete,
                attributionState: .unassigned, nativePrecision: .word, nativeUnitID: "\(track)-\(frame)",
                nativeSpeakerAssignment: .unassigned, nativeTiming: .init(start: start, end: end))
        }
        let batch = MeetingPCMTranscriptBatch(segments: words)
        if let preview { try await preview(batch) }
        return observation(batch: batch, final: false, asrStable: accepted)
    }
    func finishStreaming() async throws -> MeetingStreamingPCMObservation {
        observation(batch: .init(segments: []), final: true, asrStable: accepted)
    }
    func discardActivity(beforeSample: Int) async throws {}
    private func observation(batch: MeetingPCMTranscriptBatch, final: Bool, asrStable: Int? = nil) -> MeetingStreamingPCMObservation {
        let processed = final ? accepted : max(0, accepted - diarizationLagFrames)
        let end = Double(processed) / 16_000
        let epoch = MeetingAnalysisEpochID(trackID: track, ordinal: 0)
        var activity: [MeetingBackendSpeakerActivity] = []
        if end > 0 { activity.append(.init(token: .init(analysisEpochID: epoch, label: "a"), start: 0, end: min(10, end))) }
        if end > 10 { activity.append(.init(token: .init(analysisEpochID: epoch, label: "b"), start: 10, end: end)) }
        return .init(batch: batch, activity: activity, acceptedThroughSample: accepted, processedThroughSample: processed,
            retainedFromSample: 0, isFinal: final, asrStableThroughSample: asrStable)
    }
}
