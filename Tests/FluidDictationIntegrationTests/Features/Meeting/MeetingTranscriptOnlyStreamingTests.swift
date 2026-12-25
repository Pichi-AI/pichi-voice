import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Recordings without speaker labels stream through the same pipeline as recordings with them:
/// text becomes final while recording and Stop only recognizes what is left.
@MainActor
final class MeetingTranscriptOnlyStreamingTests: XCTestCase {
    func testSpeakerFreeSessionKeepsTheClocksAndReportsNoVoices() async throws {
        let factory = MeetingSpeakerFreeDiarizerFactory()
        let made = try await factory.makeDiarizer(epoch: .init(trackID: UUID(), ordinal: 0))
        let session = try XCTUnwrap(made as? any MeetingIncrementalNemotronDiarizerSession)
        let first = try await session.appendStreaming([Float](repeating: 0.2, count: 1_600), sourceStartSample: 0)
        XCTAssertEqual(first, .init(activity: [], acceptedThroughSample: 1_600, processedThroughSample: 1_600,
                                    retainedFromSample: 0, isFinal: false))
        do {
            _ = try await session.appendStreaming([0], sourceStartSample: 800)
            XCTFail("A gap or overlap is not contiguous input")
        } catch { XCTAssertEqual(error as? MeetingIncrementalDiarizationError, .nonContiguousInput) }
        try await session.discardActivity(beforeSample: 1_000)
        do {
            try await session.discardActivity(beforeSample: 999)
            XCTFail("The retained cursor cannot move back")
        } catch { XCTAssertEqual(error as? MeetingIncrementalDiarizationError, .invalidWatermark) }
        let second = try await session.appendStreaming([0, 0], sourceStartSample: 1_600)
        XCTAssertEqual(second.acceptedThroughSample, 1_602)
        XCTAssertEqual(second.processedThroughSample, 1_602, "Nothing waits for scoring")
        XCTAssertEqual(second.retainedFromSample, 1_000)
        let final = try await session.finishStreaming(totalSamples: 1_602)
        XCTAssertTrue(final.isFinal)
        XCTAssertEqual(final.activity, [])
        do {
            _ = try await session.appendStreaming([0], sourceStartSample: 1_602)
            XCTFail("A finished session accepts nothing")
        } catch { XCTAssertEqual(error as? MeetingIncrementalDiarizationError, .alreadyFinished) }
        await session.cleanupStreaming()
        do {
            try await session.discardActivity(beforeSample: 1_602)
            XCTFail("A closed session refuses every command")
        } catch { XCTAssertEqual(error as? MeetingIncrementalDiarizationError, .closed) }
    }

    func testOnlyAModelThatCanStreamKeepsStreamingWithoutSpeakerLabels() {
        func applied(model: String, language: String = "en", mode: MeetingCaptureMode = .inRoom,
                     appleSilicon: Bool = true, labels: Bool = false) -> MeetingSpeakerProcessingMode {
            var configuration = self.configuration(mode: mode, language: language)
            configuration.speakerLabelsEnabled = labels
            return PichiMeetingProviderFactory.applyingTranscriptOnlyStreamingSupport(
                to: configuration, selectedModelID: model, isAppleSilicon: appleSilicon
            ).effectiveSpeakerProcessingMode
        }
        XCTAssertEqual(applied(model: PichiMeetingProviderFactory.parakeetV3ModelID), .streaming)
        XCTAssertEqual(applied(model: PichiMeetingProviderFactory.parakeetV3ModelID, mode: .onlineCall), .streaming)
        XCTAssertEqual(applied(model: PichiMeetingProviderFactory.gigaamModelID, language: "ru"), .streaming)
        XCTAssertEqual(applied(model: PichiMeetingProviderFactory.gigaamModelID, language: "en"), .afterRecording,
                       "A language the model cannot stream keeps recognition after Stop")
        XCTAssertEqual(applied(model: "apple-speech"), .afterRecording)
        XCTAssertEqual(applied(model: PichiMeetingProviderFactory.parakeetV3ModelID, appleSilicon: false), .afterRecording)
        XCTAssertEqual(applied(model: "apple-speech", labels: true), .streaming,
                       "Recordings with speaker labels keep their established admission")
    }

    func testWithoutSpeakerLabelsNoSpeakerModelIsLocatedOrRequired() async throws {
        let configuration = MeetingFinalProcessingConfiguration(
            asrModel: PichiMeetingProviderFactory.parakeetV3ModelID, languageCode: "en",
            diarizationFingerprint: PichiMeetingProviderFactory.transcriptOnlyDiarizationFingerprint,
            speakerLabelsEnabled: false, speakerProcessingMode: .streaming)
        XCTAssertNoThrow(try PichiMeetingProviderFactory.validateRecordingConfiguration(configuration, isAppleSilicon: true))
        XCTAssertNoThrow(try PichiMeetingProviderFactory.validateRecordingConfiguration(
            configuration, isAppleSilicon: true, captureMode: .onlineCall))

        let locator = RefusingSpeakerModelLocator()
        let service = CountingASRService()
        service.supportsPreparedProviderAdoption = true
        let runtime = MeetingParakeetNemotronRuntime(asrServiceProvider: { service }, modelLocator: locator,
                                                     ownerVoiceProfileSnapshot: nil)
        let attemptID = UUID()
        try await runtime.preparePCMResources(attemptID: attemptID, configuration: configuration)
        // No speech model is installed for this synthetic run, so nothing is kept ready.
        let idle = try await runtime.prepareIdleResources(configuration: configuration)
        await idle?.cleanup()
        XCTAssertEqual(locator.locateCalls, 0)
    }

    func testTranscriptStateWithoutSpeakerLabelsPublishesWordsAndAssignsNobody() async throws {
        let track = self.track(kind: .microphone)
        let attemptID = UUID()
        let epoch = MeetingAnalysisEpochID(trackID: track.id, ordinal: 0)
        let units = (0..<6).map { index in
            MeetingFinalTextUnit(id: "word-\(index)", trackID: track.id, analysisEpochID: epoch, precision: .word,
                                 text: "word\(index)", analysisStart: Double(index), analysisEnd: Double(index) + 0.5,
                                 speaker: .unassigned, analysisSpanIDs: [], confidence: nil)
        }
        var batch = try MeetingTranscriptAssembler().assemblePCMWindow(attemptID: attemptID, epoch: epoch,
                                                                       offset: 0, duration: 6, units: units)
        batch.sourceTrack = track
        let configuration = MeetingFinalProcessingConfiguration(languageCode: "en", speakerLabelsEnabled: false,
                                                                speakerProcessingMode: .streaming)
        let state = try MeetingStreamingTranscriptState(attemptID: attemptID, track: track,
                                                        configuration: configuration, privacyContext: nil)
        let emission = try await state.observe(.init(batch: batch, activity: [], acceptedThroughSample: 96_000,
                                                     processedThroughSample: 96_000, retainedFromSample: 0,
                                                     isFinal: false, asrStableThroughSample: 96_000))
        XCTAssertFalse(emission.safeBatch.segments.isEmpty, "Words do not wait for any speaker evidence")
        XCTAssertTrue(emission.safeBatch.segments.allSatisfy { $0.speakerID == nil })
        XCTAssertTrue(emission.safeBatch.speakers.isEmpty)
        await state.cancel()
    }

    func testRecordingFooterPromisesNoSpeakerNamesWithoutLabels() {
        for mode: MeetingSpeakerProcessingMode in [.streaming, .afterRecording] {
            XCTAssertNil(MeetingRecordingCanvas.recordingFooterText(
                isStopping: false, speakerLabelsEnabled: false, processingMode: mode))
            XCTAssertNotNil(MeetingRecordingCanvas.recordingFooterText(
                isStopping: true, speakerLabelsEnabled: false, processingMode: mode))
        }
        XCTAssertNotEqual(MeetingRecordingCanvas.recordingFooterText(
            isStopping: false, speakerLabelsEnabled: true, processingMode: .streaming),
        MeetingRecordingCanvas.recordingFooterText(
            isStopping: false, speakerLabelsEnabled: true, processingMode: .afterRecording))
    }

    /// The recording names a backend that no registry knows and nothing replaces, so an attempt that
    /// keeps the recording's own model is refused by that name.
    func testLaterAttemptWithoutLabelsFollowsAStreamingSelectionAndOtherwiseKeepsItsModel() async throws {
        let keptRecordingModel = MeetingBackendError.unknownBackend(Self.recordedElsewhere)
        let followed = try await self.laterAttemptError(selected: .parakeetTDT, labels: false)
        XCTAssertNotNil(followed, "The synthetic runtime never finishes an attempt")
        XCTAssertNotEqual(followed as? MeetingBackendError, keptRecordingModel,
                          "Another attempt may use the newly selected model")
        let labelled = try await self.laterAttemptError(selected: .parakeetTDT, labels: true)
        XCTAssertEqual(labelled as? MeetingBackendError, keptRecordingModel)
        let cannotStream = try await self.laterAttemptError(selected: .appleSpeech, labels: false)
        XCTAssertEqual(cannotStream as? MeetingBackendError, keptRecordingModel)
    }

    /// The exact model: a selection that streams takes a later attempt over. In a language the
    /// recording model does not know (GigaAM has no English), a selection that cannot serve a
    /// meeting still leads to a model that knows it and streams.
    func testLaterAttemptWithoutLabelsOpensTheSelectedModelOrOneThatKnowsTheLanguage() async throws {
        let followed = try await self.laterAttemptModel(selected: .parakeetTDT, language: "ru")
        XCTAssertEqual(followed, SettingsStore.SpeechModel.parakeetTDT.rawValue)
        let requested = try await self.laterAttemptModel(selected: .appleSpeech, language: "en")
        let model = try XCTUnwrap(requested)
        XCTAssertNotEqual(model, PichiMeetingProviderFactory.gigaamModelID)
        let descriptor = try XCTUnwrap(PichiMeetingProviderFactory.registeredBackendDescriptor(for: model))
        XCTAssertTrue(descriptor.supportedLanguageCodes.contains("en"))
        XCTAssertTrue(descriptor.supportedSpeakerProcessingModes.contains(.streaming))
    }

    /// The model the processing runtime is asked to open for a second attempt on a GigaAM recording
    /// without speaker labels.
    private func laterAttemptModel(selected: SettingsStore.SpeechModel, language: String) async throws -> String? {
        let suite = "TranscriptOnlyRetryModel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = selected
        var requested: String?
        let pipeline = MeetingProcessingPipeline(
            asrServiceProvider: { XCTFail("Choosing a model prepares no recognizer"); return ASRService() },
            managesModelResidency: false, settings: settings, serializationGate: MeetingProcessingSerializationGate(),
            chunkObserver: UnreadableChunkObserver(), meetingRuntimeFactory: { request in
                requested = request.configuration.asrModel
                throw SyntheticFailure.unexpected
            })
        var configuration = self.configuration(mode: .inRoom, language: language)
        configuration.speakerLabelsEnabled = false
        configuration.piiRedactionEnabled = false
        var session = MeetingSession(configuration: configuration,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                            firstPresentationTime: nil))
        session.recordingBackendID = MeetingBackendID.gigaam.rawValue
        session.processingAttempts = [.init(id: UUID(), startedAt: Date(), completedAt: Date(),
                                            stage: .completed, pipelineVersion: MeetingProcessingPipeline.pipelineVersion)]
        var track = self.track(kind: .microphone)
        track.chunks = [.init(id: UUID(), sequence: 0, relativeFilePath: "synthetic.caf",
            presentationStart: .init(value: 0, timescale: 1_000), presentationEnd: .init(value: 1_000, timescale: 1_000),
            discontinuities: [], sha256: String(repeating: "a", count: 64), byteCount: 1_024,
            finalizationState: .finalized)]
        session.audioTracks = [track]
        do {
            _ = try await pipeline.process(session: session, sessionDirectory: try self.temporaryDirectory(),
                                           progress: { _ in })
            XCTFail("The synthetic runtime never finishes an attempt")
        } catch {
            if requested == nil { throw error }
        }
        return requested
    }

    private static let recordedElsewhere = MeetingBackendID(rawValue: "recorded-elsewhere")

    private func laterAttemptError(selected: SettingsStore.SpeechModel, labels: Bool) async throws -> Error? {
        let suite = "TranscriptOnlyRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = selected
        let service = CountingASRService()
        let pipeline = MeetingProcessingPipeline(asrServiceProvider: { service }, managesModelResidency: false,
            settings: settings, serializationGate: MeetingProcessingSerializationGate(),
            meetingRuntimeFactory: { _ in throw SyntheticFailure.unexpected })
        var configuration = self.configuration(mode: .inRoom, language: "en")
        configuration.speakerLabelsEnabled = labels
        configuration.piiRedactionEnabled = false
        var session = MeetingSession(configuration: configuration,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                            firstPresentationTime: nil))
        session.recordingBackendID = Self.recordedElsewhere.rawValue
        session.processingAttempts = [.init(id: UUID(), startedAt: Date(), completedAt: Date(),
                                            stage: .completed, pipelineVersion: 1)]
        var track = self.track(kind: .microphone)
        track.chunks = [.init(id: UUID(), sequence: 0, relativeFilePath: "synthetic.caf",
            presentationStart: .init(value: 0, timescale: 1_000), presentationEnd: .init(value: 1_000, timescale: 1_000),
            discontinuities: [], sha256: String(repeating: "a", count: 64), byteCount: 1_024,
            finalizationState: .finalized)]
        session.audioTracks = [track]
        do {
            _ = try await pipeline.process(session: session, sessionDirectory: try self.temporaryDirectory(),
                                           progress: { _ in })
            return nil
        } catch { return error }
    }

    func testRecordingWithoutSpeakerLabelsPublishesFinalTextBeforeStopAndRecognizesOnlyTheTail() async throws {
        try await self.assertStreamsWithoutSpeakerLabels(mode: .inRoom)
    }

    func testOnlineCallWithoutSpeakerLabelsStreamsBothSources() async throws {
        try await self.assertStreamsWithoutSpeakerLabels(mode: .onlineCall)
    }

    /// A dictation-only selection is served by a meeting model, which streams like any other.
    func testRecordingWithADictationOnlySelectionStaysStreaming() async throws {
        try await self.assertStreamsWithoutSpeakerLabels(mode: .inRoom, selected: .appleSpeech)
    }

    /// A call pauses the input: time passes without audio and a restarted producer carries on.
    /// Nothing delivered before or after the pause is lost.
    func testRecordingWithoutSpeakerLabelsKeepsItsAudioAcrossAPause() async throws {
        try await self.assertStreamsWithoutSpeakerLabels(mode: .inRoom, gapHalfSeconds: 10)
    }

    /// Text that became final while recording gets the dictionary words when the recording stops.
    func testStoppingAStreamedRecordingRestoresDictionaryWords() async throws {
        let corrector = WordDictionaryCorrector(words: [.init(text: "Nearest", heardAs: ["near0"])])
        let completed = try await self.assertStreamsWithoutSpeakerLabels(mode: .inRoom) { turns, _ in
            turns.map { WordRowEdits.rows($0.rows, readAs: $0.text, applying: corrector.corrections(in: $0.text, isRussian: false)) }
        }
        let restored = completed.transcriptSegments.filter { $0.text == "Nearest" }
        XCTAssertFalse(restored.isEmpty)
        XCTAssertTrue(restored.allSatisfy { $0.heardText == "near0" })
        XCTAssertFalse(completed.transcriptSegments.contains { $0.text == "near0" })
        XCTAssertTrue(completed.transcriptSegments.allSatisfy { $0.text == "Nearest" || $0.heardText == nil })
    }

    // MARK: - Production path

    /// The coordinator, the pipeline, the meeting runtime, the capture tee and the transcript
    /// state are real. Only the devices, the speech model and the store location are synthetic.
    @discardableResult
    private func assertStreamsWithoutSpeakerLabels(mode: MeetingCaptureMode,
                                                   selected: SettingsStore.SpeechModel = .parakeetTDT,
                                                   gapHalfSeconds: Int = 0,
                                                   correctingWords: MeetingProcessingPipeline.WordCorrection? = nil) async throws -> MeetingSession {
        let suite = "TranscriptOnlyStreaming.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = selected
        settings.meetingAudioRetentionPolicy = .never
        let store = MeetingSessionStore(rootDirectory: try self.temporaryDirectory())
        let service = CountingASRService()
        let locator = RefusingSpeakerModelLocator()
        let pipeline = MeetingProcessingPipeline(asrServiceProvider: { service }, managesModelResidency: true,
            serializationGate: MeetingProcessingSerializationGate(), meetingRuntimeFactory: { _ in
                MeetingParakeetNemotronRuntime(asrServiceProvider: { service }, modelLocator: locator,
                                               ownerVoiceProfileSnapshot: nil)
            }, wordCorrectionProvider: { correctingWords })
        let capture = SyntheticTeeCapture(consumerFactory: { session, _, track, event in
            try await pipeline.memoryConsumer(for: session.id, track: track, eventHandler: event)
        })
        let coordinator = MeetingSessionCoordinator(store: store, capture: capture, processing: pipeline,
            audioArbiter: SyntheticArbiter(), settings: settings,
            prepareRegisteredSpeakerResources: { _ in XCTFail("No speaker model is prepared without speaker labels") },
            registeredModelsExistOnDisk: { $0 != SettingsStore.SpeechModel.fluidParakeetPro.rawValue })
        addTeardownBlock { @MainActor in
            await coordinator.shutdownForTermination()
            defaults.removePersistentDomain(forName: suite)
        }
        var configuration = self.configuration(mode: mode, language: "en")
        configuration.speakerLabelsEnabled = false
        let started = try await coordinator.startRecording(configuration: configuration)
        XCTAssertEqual(started.effectiveSpeakerProcessingMode, .streaming)
        XCTAssertEqual(started.recordingASRModel, SettingsStore.SpeechModel.parakeetTDT.rawValue)
        XCTAssertNotNil(pipeline.memoryAttempts[started.id], "Live recognition was admitted at Start")
        let kinds: [MeetingAudioTrackKind] = mode == .onlineCall ? [.microphone, .applicationAudio] : [.microphone]

        // Seventy seconds of speech: several recognition windows and an unfinished one.
        let halfSeconds = 140
        for index in 0..<halfSeconds {
            if index == 70, gapHalfSeconds > 0 { capture.restartProducers() }
            try await capture.offer(halfSecond: index < 70 ? index : index + gapHalfSeconds, kinds: kinds)
        }
        let recordedEnd = Double(halfSeconds + gapHalfSeconds) / 2
        func published(_ session: MeetingSession?, _ kind: MeetingAudioTrackKind) -> [MeetingTranscriptSegment] {
            let trackID = session?.audioTracks.first { $0.kind == kind }?.id
            return (session?.transcriptSegments ?? []).filter { $0.sourceTrackID == trackID }
        }
        try await self.settle("Final text is published while recording") {
            kinds.allSatisfy { (published(coordinator.activeSession, $0).last?.start.seconds ?? 0) > 40 }
        }
        XCTAssertEqual(coordinator.state, .recording(started.id))
        let publishedBeforeStop = try XCTUnwrap(coordinator.activeSession).transcriptSegments
        XCTAssertTrue(publishedBeforeStop.allSatisfy { $0.status == .final && $0.speakerID == nil })
        // Let recognition of the delivered audio finish before counting what Stop adds.
        var seen = -1
        try await self.settle("Recognition is idle") {
            defer { seen = service.calls.count }
            return seen == service.calls.count
        }
        let callsBeforeStop = service.calls.count

        for kind in kinds {
            try capture.supplySavedAudio(kind: kind, store: try await store.sessionDirectory(for: started.id),
                                         endMilliseconds: Int64(recordedEnd * 1_000) + 1_000)
        }
        let completed = try await coordinator.stopAndTranscribe()

        XCTAssertEqual(completed.state, .completed)
        XCTAssertEqual(completed.transcriptIsComplete, true)
        XCTAssertTrue(completed.speakers.isEmpty)
        XCTAssertTrue(completed.transcriptSegments.allSatisfy { $0.speakerID == nil })
        for kind in kinds {
            let segments = published(completed, kind)
            XCTAssertGreaterThan(segments.last?.end.seconds ?? 0, recordedEnd - 1,
                                 "\(kind): the tail is in the finished transcript")
            XCTAssertEqual(Set(segments.map(\.id)).count, segments.count)
            // One word every half second: a longer silence in the text outside the pause
            // (36 s to 41 s of recorded time) is audio that was lost.
            let lost = zip(segments, segments.dropFirst()).filter { earlier, later in
                later.start.seconds - earlier.end.seconds > 3
                    && !(gapHalfSeconds > 0 && earlier.end.seconds > 30 && later.start.seconds < 46)
            }
            XCTAssertTrue(lost.isEmpty, "\(kind): \(lost.map { ($0.0.end.seconds, $0.1.start.seconds) })")
            XCTAssertLessThan(segments.first?.start.seconds ?? .infinity, 4, "\(kind): the start is kept")
        }
        let before = Set(publishedBeforeStop.map(\.id))
        XCTAssertTrue(before.isSubset(of: Set(completed.transcriptSegments.map(\.id))),
                      "Text shown as final while recording is the saved text")
        let afterStop = service.calls.dropFirst(callsBeforeStop)
        let total = halfSeconds * 8_000
        XCTAssertFalse(afterStop.contains { $0 >= total / 2 }, "Stop never recognizes the recording again")
        XCTAssertLessThan(afterStop.reduce(0, +), kinds.count * total / 2,
                          "Stop recognizes only the unfinished tail, got \(Array(afterStop))")
        XCTAssertEqual(locator.locateCalls, 0, "No speaker model is located, validated or loaded")
        return completed
    }

    private func settle(_ detail: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "TranscriptOnlyStreaming", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func configuration(mode: MeetingCaptureMode, language: String) -> MeetingCaptureConfiguration {
        var configuration = MeetingCaptureConfiguration(mode: mode, title: "Synthetic meeting",
            application: mode == .onlineCall
                ? MeetingApplicationIdentity(bundleIdentifier: "com.example.call", displayName: "Call") : nil,
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic"))
        configuration.audioStorageMode = .retainedFiles
        configuration.speakerProcessingMode = .streaming
        configuration.languageCode = language
        return configuration
    }

    private func track(kind: MeetingAudioTrackKind) -> MeetingAudioTrack {
        var health = MeetingTrackHealth.waiting
        health.status = .healthy
        return MeetingAudioTrack(id: UUID(), kind: kind, sourceIdentifier: "synthetic", sourceDisplayName: "Synthetic",
            format: nil, timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                         firstPresentationTime: nil), health: health, chunks: [])
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-only-streaming-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

private enum SyntheticFailure: Error { case unexpected }

private nonisolated struct UnreadableChunkObserver: MeetingChunkAudioObserving {
    func observe(chunk _: MeetingAudioChunk, trackID _: MeetingAudioTrackID) -> MeetingChunkObservationResult {
        .failed(.unreadable, detail: "fixture")
    }
}

/// Any use of a speaker model is a failure of the contract under test.
private final nonisolated class RefusingSpeakerModelLocator: MeetingNemotronModelLocating, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var locateCalls: Int { self.lock.withLock { self.calls } }
    func locate() throws -> MeetingNemotronModelArtifact {
        self.lock.withLock { self.calls += 1 }
        throw SyntheticFailure.unexpected
    }

    func recheck(_: MeetingNemotronModelArtifact) throws -> MeetingNemotronModelArtifact {
        self.lock.withLock { self.calls += 1 }
        throw SyntheticFailure.unexpected
    }
}

private final class SyntheticSpeechProvider: TranscriptionProvider {
    let name = "SyntheticSpeech"
    var isAvailable: Bool { true }
    var isReady: Bool { true }
    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}
    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult { .init(text: "") }
}

/// A deterministic recognizer that counts the samples it is given: one word every half second,
/// named after the loudness of its source so the two sides of a call never repeat each other.
@MainActor
private final class CountingASRService: MeetingASRServicing {
    private(set) var calls: [Int] = []
    var supportsPreparedProviderAdoption = false
    var isRunning: Bool { false }
    var fileTranscriptionProvider: any TranscriptionProvider { SyntheticSpeechProvider() }
    func acquireExclusiveActivity(_ activity: ASRExclusiveActivity) throws -> ASRActivityLease { .init(id: UUID(), activity: activity) }
    func releaseExclusiveActivity(_ lease: ASRActivityLease) {}
    func prepareMeetingAudioHandoff(_ lease: ASRActivityLease) async throws {}
    func completeMeetingAudioHandback(_ lease: ASRActivityLease) async {}
    func ensureAsrReady() async throws { throw SyntheticFailure.unexpected }
    func meetingResidencyParticipant() -> MeetingModelParticipant {
        .init(owner: "synthetic", snapshot: { nil }, suspend: {}, restore: { _ in })
    }

    func withMeetingModelResidency<T>(attemptID: UUID, acceptsCompletedCancellation: (T) -> Bool,
        work: nonisolated(nonsending) () async throws -> T) async throws -> T { try await work() }
    func withPreparedMeetingASR<T>(attemptID: UUID, configuration: MeetingFinalProcessingConfiguration,
        body: nonisolated(nonsending) @escaping (any TranscriptionProvider) async throws -> T) async throws -> T {
        try await body(SyntheticSpeechProvider())
    }

    func transcribeMeetingSamples(_ samples: [Float], provider: any TranscriptionProvider,
                                  languageCode: String) async throws -> ASRTranscriptionResult { throw SyntheticFailure.unexpected }
    func transcribeMeetingSamplesWithTimings(_ samples: [Float], provider: any TranscriptionProvider)
    async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        self.calls.append(samples.count)
        let source = (samples.map(abs).max() ?? 0) > 0.15 ? "far" : "near"
        let words = stride(from: 0, to: samples.count - 6_400, by: 8_000).map { frame in
            ASRWordTiming(text: "\(source)\(frame / 8_000)", start: Double(frame) / 16_000,
                          end: Double(frame + 6_400) / 16_000)
        }
        return (.init(text: words.map(\.text).joined(separator: " ")), words)
    }

    func transcribeMeetingFile(at fileURL: URL, provider: any TranscriptionProvider) async throws -> ASRTranscriptionResult {
        throw SyntheticFailure.unexpected
    }
}

private final class SyntheticArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { .init(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}

/// A capture runtime without devices around the production tee, recording clock and consumer
/// factory, for one or two sources.
private final nonisolated class SyntheticTeeCapture: MeetingCaptureControlling, @unchecked Sendable {
    private struct Source {
        var track: MeetingAudioTrack
        let clock: MeetingRecordingClockContext
        let epoch: UInt64
    }

    private let consumerFactory: MeetingCaptureEngine.MemoryConsumerFactory
    private let lock = NSLock()
    private let continuity = MeetingCaptureContinuityState()
    private var tee: MeetingMultiTrackCaptureTee?
    private var sources: [MeetingAudioTrackKind: Source] = [:]

    init(consumerFactory: @escaping MeetingCaptureEngine.MemoryConsumerFactory) { self.consumerFactory = consumerFactory }

    var recordingTimePolicy: MeetingRecordingTimePolicy? { .hostMonotonicV1 }

    func preflightPermissions() async throws {}

    func start(session: MeetingSession, configuration: MeetingCaptureConfiguration, sessionDirectory: URL,
               eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
               liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?) async throws -> MeetingCaptureStartResult {
        let kinds: [MeetingAudioTrackKind] = configuration.mode == .onlineCall
            ? [.microphone, .applicationAudio] : [.microphone]
        var health = MeetingTrackHealth.waiting
        health.status = .healthy
        let tracks = kinds.map { kind in
            MeetingAudioTrack(id: UUID(), kind: kind, sourceIdentifier: kind.rawValue, sourceDisplayName: kind.rawValue,
                              format: nil, timebase: session.timebase, health: health, chunks: [])
        }
        let recordingClock = try MeetingRecordingClock(timebase: session.timebase)
        var contexts: [MeetingAudioTrackKind: MeetingRecordingClockContext] = [:]
        for track in tracks { contexts[track.kind] = recordingClock.source(track.id) }
        let continuity = self.continuity
        let observed: @Sendable (MeetingCaptureEvent) -> Void = { event in
            continuity.observe(event)
            eventHandler(event)
        }
        guard let tee = try await MeetingMultiTrackCaptureTee.prepare(session: session, configuration: configuration,
            tracks: tracks, consumerFactory: self.consumerFactory, eventHandler: observed,
            liveAudioHandler: liveAudioHandler, privacyGate: nil, clockContexts: contexts) else {
            throw SyntheticFailure.unexpected
        }
        var sources: [MeetingAudioTrackKind: Source] = [:]
        for track in tracks {
            guard let clock = contexts[track.kind] else { throw SyntheticFailure.unexpected }
            sources[track.kind] = .init(track: track, clock: clock, epoch: clock.reserveEpoch())
        }
        self.lock.withLock {
            self.tee = tee
            self.sources = sources
        }
        return .init(tracks: tracks, firstPresentationTime: nil)
    }

    /// What rebuilding the input after an interruption does to the clock identity.
    func restartProducers() {
        self.lock.withLock {
            for (kind, source) in self.sources {
                self.sources[kind] = .init(track: source.track, clock: source.clock, epoch: source.clock.reserveEpoch())
            }
        }
    }

    /// Half-second packets on the recording clock. The first starts one second after the origin,
    /// and each is joined through the tee's conversion queue before the next.
    func offer(halfSecond index: Int, kinds: [MeetingAudioTrackKind]) async throws {
        let (tee, sources) = self.lock.withLock { (self.tee, self.sources) }
        guard let tee else { throw SyntheticFailure.unexpected }
        for kind in kinds {
            guard let source = sources[kind] else { throw SyntheticFailure.unexpected }
            let origin = source.clock.origin.convertScale(1_000_000_000, method: .default).value + 1_000_000_000
            let start = CMTime(value: origin + Int64(index) * 500_000_000, timescale: 1_000_000_000)
            let end = CMTime(value: origin + Int64(index + 1) * 500_000_000, timescale: 1_000_000_000)
            let mapping = try source.clock.mapping(frameCount: 8_000, start: start, end: end, discontinuityBefore: false)
            let level: Float = kind == .microphone ? 0.1 : 0.2
            let sample = try source.clock.timedCopy(try Self.sampleBuffer(level: level, startFrame: index * 8_000),
                mapping: mapping, producerEpoch: source.epoch)
            tee.offer(kind: kind, sample: sample)
        }
        await tee.drainEnqueuedPackets()
    }

    /// The finalized audio a writer would hand back at Stop. This capture has no writer.
    func supplySavedAudio(kind: MeetingAudioTrackKind, store directory: URL, endMilliseconds: Int64) throws {
        let chunk = MeetingAudioChunk(id: UUID(), sequence: 0, relativeFilePath: "tracks/\(kind.rawValue)/chunk_0.caf",
            presentationStart: .init(value: 1_000, timescale: 1_000), presentationEnd: .init(value: endMilliseconds, timescale: 1_000),
            discontinuities: [], sha256: String(repeating: "a", count: 64), byteCount: 1_024, finalizationState: .finalized)
        let url = chunk.fileURL(relativeTo: directory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1_024).write(to: url)
        try self.lock.withLock {
            guard self.sources[kind] != nil else { throw SyntheticFailure.unexpected }
            self.sources[kind]?.track.chunks = [chunk]
        }
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        let (tee, sources) = self.lock.withLock {
            defer { self.tee = nil }
            return (self.tee, self.sources)
        }
        guard let tee else { throw MeetingCaptureError.noActiveCapture }
        try await tee.finish()
        let tracks = sources.values.map { source in
            var track = source.track
            track.health.status = .stopped
            return track
        }
        return MeetingCaptureStopResult(tracks: tracks, stoppedAt: Date(),
            transcriptionDeferred: self.continuity.transcriptionDeferred,
            liveCoverageIncomplete: self.continuity.liveCoverageIncomplete,
            liveAudioShed: self.continuity.liveAudioShed)
    }

    func shutdownForTermination() async {
        let tee = self.lock.withLock {
            defer { self.tee = nil }
            return self.tee
        }
        _ = try? await tee?.finish()
    }

    private static func sampleBuffer(level: Float, startFrame: Int) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                                 channels: 1, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = 8_000
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for frame in 0..<8_000 { channel[frame] = level }
        return try MeetingCapturePCMConverter.sampleBuffer(buffer: buffer,
            presentationTime: CMTime(value: Int64(startFrame), timescale: 16_000))
    }
}
