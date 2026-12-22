import Foundation

/// Bind the adapter's opaque resource to the registry and full immutable configuration.
/// The ordinary runtime receives the inner resource only after both bindings still match.
nonisolated struct MeetingBackendIdlePreparedResource: MeetingIdlePreparedResource {
    let backendID: MeetingBackendID
    let configuration: MeetingFinalProcessingConfiguration
    let resource: any MeetingIdlePreparedResource
    var releaseAdditionalResources: (@Sendable () async -> Void)? = nil
    var configurationIdentity: String { Self.identity(backendID: backendID, configuration: configuration) }
    static func identity(backendID: MeetingBackendID, configuration: MeetingFinalProcessingConfiguration) -> String {
        MeetingConfigFingerprintEncoding.encode([("backend", backendID.rawValue),
            ("configuration", configuration.identityFingerprint),
            ("artifactDirectory", configuration.asrArtifactDirectory?.absoluteString ?? "")])
    }
    func cleanup() async { await resource.cleanup(); await releaseAdditionalResources?() }
}

/// Optional prefix resources retain the same admission even when the selected backend
/// has no native pair capability. A cancelled pair never starts an unadmitted fallback.
nonisolated struct MeetingIdlePrefixResource: MeetingIdlePreparedResource {
    let configurationIdentity: String
    let release: @Sendable () async -> Void
    func cleanup() async { await release() }
}

@MainActor
final class MeetingMemoryProcessingAttempt {
    let request: MeetingBackendRequest
    let descriptor: MeetingBackendDescriptor
    let runtime: any MeetingParakeetNemotronRunning
    let redactor: (any TranscriptTextRedacting)?
    private let redactorIdentity: String?
    private var privacyPreparation: Task<Void, Error>?
    let privacyContext: MeetingTranscriptPrivacyContext?
    /// Saved rules frozen at attempt start; Stop normalization reuses this snapshot.
    let dictionaryRules: MeetingDictionaryRuleSnapshot
    /// Live rule hits on hidden text (issue #182), present only with privacy and rules.
    let privacyRuleHits: MeetingPrivacyRuleHitLedger?
    let checkpoint: @MainActor @Sendable (MeetingPCMTranscriptBatch) async throws -> Void
    let preview: (@MainActor @Sendable (MeetingAudioTrackKind, MeetingLivePartial?) async throws -> Void)?
    let confidentlyNonSpeech: MeetingConfidentNonSpeechQuery?
    var trackConfidentlyNonSpeech: MeetingTrackConfidentNonSpeechQuery?
    let speechPreviewID = UUID()
    let archive: MeetingMemoryAudioArchive
    var consumer: (any MeetingMemoryAudioConsuming)?
    var recordingConsumer: MeetingArchivedMemoryAudioConsumer?
    var analysisTask: Task<MeetingProcessingResult, Error>?
    var streamingControllers: [MeetingAudioTrackID: MeetingStreamingPCMController] = [:]
    var streamingTranscripts: [MeetingAudioTrackID: MeetingStreamingTranscriptState] = [:]
    var streamingTracks: [MeetingAudioTrackID: MeetingAudioTrack] = [:]
    var streamingProgress: [MeetingAudioTrackID: @Sendable (MeetingStreamingPCMObservation) async throws -> Void] = [:]
    var streamingConsumers: [MeetingAudioTrackID: any MeetingMemoryAudioConsuming] = [:]
    var sourceTimelines: [MeetingAudioTrackID: MeetingPCMSourceTimeline] = [:]
    var echoAdmission: MeetingStreamingEchoAdmission?
    var streamingFailureTask: Task<Void, Never>?
    var delivery: MeetingProtectedPCMDelivery?
    lazy var streamingPublication = MeetingStreamingPublication(checkpoint: self.checkpoint, delivery: self.delivery)

    func cancelStreamingAfterFailure() async {
        if let task = streamingFailureTask { await task.value; return }
        let controllers = Array(streamingControllers.values)
        let echo = echoAdmission
        let task = Task {
            await withTaskGroup(of: Void.self) { group in
                for controller in controllers { group.addTask { await controller.cancelAndWait() } }
            }
            await echo?.cancel()
        }
        streamingFailureTask = task
        await task.value
    }

    init(request: MeetingBackendRequest, descriptor: MeetingBackendDescriptor, runtime: any MeetingParakeetNemotronRunning,
         archive: MeetingMemoryAudioArchive,
         redactor: (any TranscriptTextRedacting)?,
         dictionaryRules: MeetingDictionaryRuleSnapshot = .empty,
         checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
         preview: (@MainActor @Sendable (MeetingAudioTrackKind, MeetingLivePartial?) async throws -> Void)?,
         confidentlyNonSpeech: MeetingConfidentNonSpeechQuery? = nil) {
        self.request = request; self.descriptor = descriptor; self.runtime = runtime; self.archive = archive
        self.redactor = redactor; self.checkpoint = checkpoint
        self.redactorIdentity = redactor?.checkpointIdentity
        self.dictionaryRules = dictionaryRules
        let ruleHits = redactor == nil ? nil : MeetingPrivacyRuleHitLedger(snapshot: dictionaryRules)
        self.privacyRuleHits = ruleHits
        self.privacyContext = redactor.map { MeetingTranscriptPrivacyContext(redactor: $0, ruleHits: ruleHits) }
        self.preview = preview
        self.confidentlyNonSpeech = confidentlyNonSpeech
    }

    /// Only recognized text needs NER readiness. The single PCM worker owns this joined
    /// preparation after capture starts; no raw text can enter its preview or checkpoint
    /// before it returns. Replay reuses the same immutable resource identity and outcome.
    func preparePrivacy() async throws {
        try Task.checkCancellation()
        guard let redactor else { return }
        guard redactor.checkpointIdentity == self.redactorIdentity else {
            throw MeetingRetainedProcessingCheckpoint.Failure.changedConfiguration
        }
        let task: Task<Void, Error>
        if let existing = self.privacyPreparation { task = existing }
        else {
            let identity = self.redactorIdentity
            task = Task {
                guard redactor.checkpointIdentity == identity else {
                    throw MeetingRetainedProcessingCheckpoint.Failure.changedConfiguration
                }
                try await redactor.prepareForMeeting()
                try Task.checkCancellation()
                guard redactor.checkpointIdentity == identity else {
                    throw MeetingRetainedProcessingCheckpoint.Failure.changedConfiguration
                }
            }
            self.privacyPreparation = task
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        guard !task.isCancelled else { throw CancellationError() }
        try Task.checkCancellation()
    }
}

/// Orders echo revisions and protected source-time acknowledgements off the UI executor.
actor MeetingStreamingPublication {
    private let checkpoint: @MainActor @Sendable (MeetingPCMTranscriptBatch) async throws -> Void
    private let delivery: MeetingProtectedPCMDelivery?
    private let publicationGate = MeetingProcessingSerializationGate()
    private var sourceTimelines: [MeetingAudioTrackID: MeetingPCMSourceTimeline] = [:]
    private var publishedSourceThroughSamples: [MeetingAudioTrackID: Int] = [:]
    private var streamingControllers: [MeetingAudioTrackID: MeetingStreamingPCMController] = [:]
    private var echoAdmission: MeetingStreamingEchoAdmission?

    init(checkpoint: @escaping @MainActor @Sendable (MeetingPCMTranscriptBatch) async throws -> Void,
         delivery: MeetingProtectedPCMDelivery?) {
        self.checkpoint = checkpoint
        self.delivery = delivery
    }

    func configure(controllers: [MeetingAudioTrackID: MeetingStreamingPCMController],
                   timelines: [MeetingAudioTrackID: MeetingPCMSourceTimeline],
                   echo: MeetingStreamingEchoAdmission?) {
        self.streamingControllers = controllers
        self.sourceTimelines = timelines
        self.echoAdmission = echo
    }

    func observeEcho(_ observation: MeetingStreamingPCMObservation, track: MeetingAudioTrack) async throws -> MeetingStreamingPCMObservation {
        guard let echoAdmission else { return observation }
        let result: MeetingStreamingPCMObservation
        do { result = try await echoAdmission.observe(track: track, observation: observation) }
        catch let error as MeetingStreamingEchoAdmission.Failure {
            // This enum has scalar cases only. Never log the observation or raw words.
            DebugLogger.shared.warning("echo_admission_failure reason=\(String(describing: error))", source: "MeetingStreamingPCM")
            throw error
        }
        if let revisions = await echoAdmission.pendingRevisionBatch() { try await publish(revisions) }
        return result
    }

    func sealEcho(trackID: MeetingAudioTrackID) async throws {
        guard let echoAdmission else { return }
        try await echoAdmission.markSealed(trackID: trackID)
        if let revisions = await echoAdmission.pendingRevisionBatch() { try await publish(revisions) }
    }

    func projectedPreview(_ partial: MeetingLivePartial?, trackID: MeetingAudioTrackID) throws -> MeetingLivePartial? {
        guard var partial, let timeline = sourceTimelines[trackID] else { return partial }
        guard let start = timeline.mapTime(partial.start) else { throw MeetingPCMSourceTimeline.Failure.invalidTimestamp }
        partial.start = start
        if let end = partial.end {
            guard let mapped = timeline.mapEndTime(end) else { throw MeetingPCMSourceTimeline.Failure.invalidTimestamp }
            partial.end = mapped
        }
        return partial
    }

    func projectedBatch(_ input: MeetingPCMTranscriptBatch) throws -> MeetingPCMTranscriptBatch {
        guard let track = input.sourceTrack, let timeline = sourceTimelines[track.id] else { return input }
        var batch = input
        for index in batch.segments.indices {
            let native = batch.segments[index].nativeTiming
            guard let start = timeline.mapTime(native?.start ?? batch.segments[index].start.seconds),
                  let end = timeline.mapEndTime(native?.end ?? batch.segments[index].end.seconds), end > start else {
                throw MeetingPCMSourceTimeline.Failure.invalidTimestamp
            }
            batch.segments[index].start = .init(value: Int64((start * 1_000_000).rounded()), timescale: 1_000_000)
            batch.segments[index].end = .init(value: Int64((end * 1_000_000).rounded()), timescale: 1_000_000)
            // The stored native envelope is defined in meeting presentation time, as
            // in canonical assembly. Keep full precision while mapping the genuine bounds;
            // inference state/activity retain their unchanged compact source clock.
            if native != nil { batch.segments[index].nativeTiming = .init(start: start, end: end) }
        }
        batch.livePreview = try projectedPreview(batch.livePreview, trackID: track.id)
        if let through = batch.protectedSourceThroughSample {
            // Projection is pure. Advance the publication cursor only after the protected
            // sink accepts the batch, so a refused batch cannot advance delivery coverage.
            let from = self.publishedSourceThroughSamples[track.id] ?? 0
            if through > from {
                batch.protectedSourceIntervals = try timeline.measuredIntervals(fromSample: from, throughSample: through)
            }
            batch.protectedSourceThroughSample = nil
        }
        return batch
    }

    func controller(for trackID: MeetingAudioTrackID) throws -> MeetingStreamingPCMController {
        guard let controller = streamingControllers[trackID] else { throw MeetingStreamingPCMControllerError.invalidScope }
        return controller
    }

    func publish(_ batch: MeetingPCMTranscriptBatch) async throws {
        try await publicationGate.acquire()
        do {
            var safe = try projectedBatch(batch)
            if let echoAdmission { safe = try await echoAdmission.admitting(safe) }
            if !safe.segments.isEmpty || !safe.speakers.isEmpty || !safe.speakerRevisions.isEmpty
                || !safe.echoRevisions.isEmpty || safe.protectedSourceThroughSample != nil || !safe.protectedSourceIntervals.isEmpty {
                if let delivery { try delivery.checkpoint(safe) }
                else { try await checkpoint(safe) }
                if let track = batch.sourceTrack, let through = batch.protectedSourceThroughSample {
                    self.publishedSourceThroughSamples[track.id] = max(self.publishedSourceThroughSamples[track.id] ?? 0, through)
                }
            }
            await publicationGate.release()
        } catch {
            await publicationGate.release()
            throw error
        }
    }
}

extension MeetingProcessingPipeline {
    /// Foreground idle preparation is metadata-only until a registered adapter explicitly
    /// opens installed resources. It creates no session, audio lease or microphone identity.
    func prepareSelectedIdleResources(
        recordingTimePolicy: MeetingRecordingTimePolicy? = nil,
        prepareFirst: @escaping @MainActor @Sendable () async throws -> (@Sendable () async -> Void)? = { nil }
    ) async throws -> MeetingIdlePreparationToken? {
        let modelID = settings.selectedSpeechModel.rawValue
        guard let owner = idlePreparedResourceOwner else {
            MeetingTimelineTrace.shared?.record("idle_preparation_selection", fields: ["hasOwner": "false"])
            return nil
        }
        let speakerMode = settings.meetingSpeakerProcessingMode(for: .inRoom)
        // Speech is kept ready with or without speaker labels; the runtime decides which models that needs.
        let nativeIdleEnabled = PichiMeetingProviderFactory.registeredModelsExistOnDisk(for: modelID) == true
            && speakerMode == .streaming && idleResourcePreparation != nil
        MeetingTimelineTrace.shared?.record("idle_preparation_selection", fields: ["hasOwner": "true",
            "nativeIdleEnabled": String(nativeIdleEnabled), "streaming": String(speakerMode == .streaming),
            "speakerLabels": String(settings.meetingSpeakerLabelsEnabled), "hasIdleFactory": String(idleResourcePreparation != nil)])
        let supported = PichiMeetingProviderFactory.registeredLanguageCodes(for: modelID) ?? []
        let language = settings.meetingRecordingDefaults.languageCode.flatMap { supported.contains($0) ? $0 : nil }
            ?? PichiMeetingProviderFactory.defaultLanguageCode(for: modelID) ?? "auto"
        let backendID = PichiMeetingProviderFactory.selectedBackendID(languageCode: language,
            selectedModelID: modelID, savedBackendID: settings.meetingTranscriptionBackendID)
        var configuration = try await PichiMeetingProviderFactory.frozenConfiguration(backendID: backendID, languageCode: language,
            diarizationEnabled: settings.meetingSpeakerLabelsEnabled, speakerProcessingMode: speakerMode)
        configuration.recordingTimePolicy = recordingTimePolicy
        let backend = try backendRegistry.makeBackend(id: backendID, context: .init(legacyExecutor: { _, _ in
            throw MeetingModelResidencyError.unsupportedProvider
        }, idleResourcePreparation: idleResourcePreparation))
        let identity = MeetingBackendIdlePreparedResource.identity(backendID: backendID, configuration: configuration)
        return try await owner.prepare(identity: identity) {
            let releaseFirst = try await prepareFirst()
            do {
                try Task.checkCancellation()
                if !nativeIdleEnabled {
                    return releaseFirst.map { MeetingIdlePrefixResource(configurationIdentity: identity, release: $0) }
                }
                guard let resource = try await backend.prepareIdleResources(configuration: configuration) else {
                    return releaseFirst.map { MeetingIdlePrefixResource(configurationIdentity: identity, release: $0) }
                }
                guard resource.configurationIdentity == configuration.identityFingerprint else {
                    await resource.cleanup()
                    throw MeetingModelResidencyError.staleGrant
                }
                return MeetingBackendIdlePreparedResource(backendID: backendID, configuration: configuration,
                    resource: resource, releaseAdditionalResources: releaseFirst)
            } catch {
                if !Task.isCancelled, !(error is CancellationError), let releaseFirst {
                    return MeetingIdlePrefixResource(configurationIdentity: identity, release: releaseFirst)
                }
                await releaseFirst?()
                throw error
            }
        }
    }

    func releaseIdleResources(_ token: MeetingIdlePreparationToken) async { await idlePreparedResourceOwner?.cancel(token) }
    /// Pure capability admission can run before download owners, permission prompts and the
    /// audio lease. The actual session request is frozen and bound separately at preparation.
    func validateMemoryAudioInput(configuration: MeetingCaptureConfiguration, backendID: MeetingBackendID) throws -> MeetingBackendDescriptor {
        guard configuration.audioStorageMode == .memoryOnly || configuration.effectiveSpeakerProcessingMode == .streaming else {
            throw MeetingMemoryAudioError.invalidBudget
        }
        let processingConfiguration = PichiMeetingProviderFactory.validationConfiguration(backendID: backendID,
            languageCode: configuration.languageCode, diarizationEnabled: configuration.speakerLabelsEnabled ?? true,
            speakerProcessingMode: configuration.effectiveSpeakerProcessingMode)
        let admissionContext = self.pcmAdmissionContextProvider(configuration.piiRedactionEnabled == true)
        return try self.resolveMemoryInputBackend(backendID: backendID, configuration: processingConfiguration,
            mode: configuration.mode, admissionContext: admissionContext).descriptor
    }

    private func resolveMemoryInputBackend(backendID: MeetingBackendID, configuration: MeetingFinalProcessingConfiguration,
                                          mode: MeetingCaptureMode,
                                          admissionContext: MeetingPCMAdmissionContext) throws -> any MeetingTranscriptionBackend {
        let backend = try self.backendRegistry.makeBackend(id: backendID,
            context: MeetingBackendHostContext(legacyExecutor: { _, _ in
                throw MeetingBackendError.unsupportedInput(backend: backendID, input: .boundedMicrophonePCM)
            }))
        try backend.descriptor.validatePCMInput(configuration: configuration, mode: mode, admissionContext: admissionContext)
        try backend.validatePCMInput(configuration: configuration, mode: mode, admissionContext: admissionContext)
        return backend
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void) async throws {
        try await prepareMemoryAudioAttempt(session: session, sessionDirectory: sessionDirectory, checkpoint: checkpoint, preview: nil)
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
                            preview: @escaping @MainActor @Sendable (MeetingLivePartial?) async throws -> Void) async throws {
        try await prepareMemoryAudioAttempt(session: session, sessionDirectory: sessionDirectory, checkpoint: checkpoint, preview: { _, partial in try await preview(partial) })
    }

    private func prepareMemoryAudioAttempt(session: MeetingSession, sessionDirectory: URL,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
                            preview: (@MainActor @Sendable (MeetingAudioTrackKind, MeetingLivePartial?) async throws -> Void)?,
                            confidentlyNonSpeech: MeetingConfidentNonSpeechQuery? = nil,
                            frozenPrivacyProvider: (@MainActor () throws -> (any TranscriptTextRedacting)?)? = nil) async throws {
        guard session.audioStorageMode == .memoryOnly || session.effectiveSpeakerProcessingMode == .streaming,
              self.memoryAttempts[session.id] == nil else { throw MeetingMemoryAudioError.invalidBudget }
        // Freeze local publication rules before backend discovery can suspend.
        let redactor = session.piiRedactionEnabled == true ? try (frozenPrivacyProvider ?? self.privacyRedactorProvider)() : nil
        if session.piiRedactionEnabled == true, redactor == nil { throw MeetingPrivacyPublicationError.redactorUnavailable }
        // Live privacy matching and Stop normalization share one saved-rule snapshot.
        let dictionaryRules = MeetingDictionaryRuleSnapshot(entries: self.dictionaryEntriesProvider())
        let backendID = session.recordingBackendID.map(MeetingBackendID.init(rawValue:)) ?? .productionDefault
        let attemptID = UUID()
        let admissionContext = self.pcmAdmissionContextProvider(session.piiRedactionEnabled == true)
        func requestSnapshot() -> MeetingBackendRequest {
            var configuration = PichiMeetingProviderFactory.configuration(
                    backendID: backendID, languageCode: session.languageCode,
                    artifactFingerprintOverride: session.recordingASRArtifactFingerprint,
                    diarizationEnabled: session.speakerLabelsEnabled ?? true,
                    speakerProcessingMode: session.effectiveSpeakerProcessingMode)
            configuration.recordingTimePolicy = session.timebase.recordingTimePolicy
            return MeetingBackendRequest(attemptID: attemptID, session: session, sessionDirectory: sessionDirectory,
                configuration: configuration)
        }
        // Resolve the actual registered factory before preparing any weights. This metadata-only
        // context grants no executor/runtime. A declared descriptor alone cannot authorize PCM:
        // bare factories are inspected too, and the backend must implement strict-input admission.
        var preflightConfiguration = PichiMeetingProviderFactory.validationConfiguration(backendID: backendID,
                languageCode: session.languageCode, diarizationEnabled: session.speakerLabelsEnabled ?? true,
                artifactFingerprintOverride: session.recordingASRArtifactFingerprint,
                speakerProcessingMode: session.effectiveSpeakerProcessingMode)
        preflightConfiguration.recordingTimePolicy = session.timebase.recordingTimePolicy
        let preflightRequest = MeetingBackendRequest(attemptID: attemptID, session: session,
            sessionDirectory: sessionDirectory, configuration: preflightConfiguration)
        let preflightBackend = try self.resolveMemoryInputBackend(backendID: backendID,
            configuration: preflightRequest.configuration, mode: session.mode, admissionContext: admissionContext)
        let descriptor = preflightBackend.descriptor
        try descriptor.validatePCMInput(preflightRequest, admissionContext: admissionContext)
        try await self.prepareSpeakerDependencies(for: descriptor, session: session)
        try Task.checkCancellation()

        // Speaker resources can change the dependency fingerprint, so freeze the final request
        // after their preparation and resolve its executable factory with exact host binding.
        // The second resolution must retain the admitted factory capabilities, including for a
        // bare registration whose metadata is available only from its constructed backend.
        let request = requestSnapshot()
        let backend = try self.backendRegistry.makeBackend(id: backendID,
            context: MeetingBackendHostContext(legacyExecutor: { _, _ in
                throw MeetingBackendError.unsupportedInput(backend: backendID, input: .boundedMicrophonePCM)
            }, parakeetNemotronRuntimeFactory: { [self] callbackRequest in
                guard callbackRequest == request else {
                    throw MeetingBackendError.hostCapabilityRequestMismatch(backend: backendID)
                }
                return try self.meetingRuntimeFactory(callbackRequest)
            }))
        guard backend.descriptor == descriptor else {
            throw MeetingBackendError.backendDescriptorMismatch(backend: backendID)
        }
        try descriptor.validatePCMInput(request, admissionContext: admissionContext)
        try backend.validatePCMInput(configuration: request.configuration, mode: session.mode, admissionContext: admissionContext)
        let runtime = try backend.makePCMRuntime(request)
        let configuration = request.configuration
        if configuration.effectiveSpeakerProcessingMode == .streaming,
           !runtime.supportsStreamingPCMProcessing || (session.mode.capturesComputerAudio && !runtime.supportsMultiTrackStreamingPCMProcessing) {
            throw MeetingPCMInputError.unsupportedRuntime
        }
        // Pin offline resources without a throwaway ASR load/unload. The first bounded
        // window already owns its prepared provider scope. Streaming opens both native
        // engines only after capture supplies PCM; its controller owns joined preparation.
        let service = self.asrServiceProvider()
        if configuration.effectiveSpeakerProcessingMode != .streaming {
            try await DebugLogger.$pipelineID.withValue(request.attemptID.uuidString) {
                let started = ProcessInfo.processInfo.systemUptime
                var prepared = false
                DebugLogger.shared.info("prepare_started session=\(session.id) backend=\(backendID.rawValue) model=\(configuration.asrModel)", source: "MeetingMemoryAudio")
                defer {
                    let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    DebugLogger.shared.info("prepare_finished success=\(prepared) elapsedMs=\(elapsed)", source: "MeetingMemoryAudio")
                }
                try await service.withMeetingModelResidency(attemptID: request.attemptID, acceptsCompletedCancellation: { _ in false }) {
                    try await runtime.preparePCMResources(attemptID: request.attemptID, configuration: configuration)
                }
                prepared = true
            }
        }
        try Task.checkCancellation()
        self.memoryAttempts[session.id] = MeetingMemoryProcessingAttempt(request: request, descriptor: descriptor,
            runtime: runtime, archive: try MeetingMemoryAudioArchive(), redactor: redactor,
            dictionaryRules: dictionaryRules, checkpoint: checkpoint, preview: preview, confidentlyNonSpeech: confidentlyNonSpeech)
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
                            preview: @escaping @MainActor @Sendable (MeetingLivePartial?) async throws -> Void,
                            confidentlyNonSpeech: MeetingConfidentNonSpeechQuery?) async throws {
        try await self.prepareMemoryAudioAttempt(session: session, sessionDirectory: sessionDirectory,
            checkpoint: checkpoint, preview: { _, partial in try await preview(partial) }, confidentlyNonSpeech: confidentlyNonSpeech)
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            privacyRedactor: (any TranscriptTextRedacting)?,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
                            preview: @escaping @MainActor @Sendable (MeetingLivePartial?) async throws -> Void,
                            confidentlyNonSpeech: MeetingConfidentNonSpeechQuery?) async throws {
        try await self.prepareMemoryAudioAttempt(session: session, sessionDirectory: sessionDirectory,
            checkpoint: checkpoint, preview: { _, partial in try await preview(partial) }, confidentlyNonSpeech: confidentlyNonSpeech,
            frozenPrivacyProvider: { privacyRedactor })
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            privacyRedactor: (any TranscriptTextRedacting)?,
                            checkpoint: @escaping @MainActor (MeetingPCMTranscriptBatch) async throws -> Void,
                            trackPreview: @escaping @MainActor @Sendable (MeetingAudioTrackKind, MeetingLivePartial?) async throws -> Void,
                            trackConfidentlyNonSpeech: MeetingTrackConfidentNonSpeechQuery?) async throws {
        try await self.prepareMemoryAudioAttempt(session: session, sessionDirectory: sessionDirectory,
            checkpoint: checkpoint, preview: trackPreview,
            frozenPrivacyProvider: { privacyRedactor })
        self.memoryAttempts[session.id]?.trackConfidentlyNonSpeech = trackConfidentlyNonSpeech
    }

    func prepareMemoryAudio(session: MeetingSession, sessionDirectory: URL,
                            privacyRedactor: (any TranscriptTextRedacting)?,
                            delivery: MeetingProtectedPCMDelivery,
                            trackConfidentlyNonSpeech: MeetingTrackConfidentNonSpeechQuery?) async throws {
        try await self.prepareMemoryAudioAttempt(session: session, sessionDirectory: sessionDirectory,
            checkpoint: { try delivery.checkpoint($0) }, preview: nil,
            frozenPrivacyProvider: { privacyRedactor })
        let attempt = self.memoryAttempts[session.id]
        attempt?.trackConfidentlyNonSpeech = trackConfidentlyNonSpeech
        attempt?.delivery = delivery
    }

    func memoryConsumer(for sessionID: UUID, track: MeetingAudioTrack,
                        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void) async throws -> any MeetingMemoryAudioConsuming {
        guard let attempt = self.memoryAttempts[sessionID],
              attempt.consumer == nil || (attempt.request.configuration.effectiveSpeakerProcessingMode == .streaming
                && attempt.streamingConsumers[track.id] == nil) else { throw MeetingMemoryAudioError.invalidBudget }
        guard (track.kind == .microphone || (attempt.request.session.mode.capturesComputerAudio
                && attempt.request.configuration.effectiveSpeakerProcessingMode == .streaming)),
              attempt.descriptor.supportedTrackKinds.contains(track.kind) else {
            throw MeetingBackendError.unsupportedTrackTopology(backend: attempt.descriptor.id)
        }
        if attempt.request.configuration.effectiveSpeakerProcessingMode == .streaming {
            guard !attempt.streamingTracks.values.contains(where: { $0.kind == track.kind }) else {
                throw MeetingBackendError.unsupportedTrackTopology(backend: attempt.descriptor.id)
            }
        }
        let service = self.asrServiceProvider()
        let runtime = attempt.runtime
        let configuration = attempt.request.configuration
        let attemptID = attempt.request.attemptID
        let trackID = track.id
        let privacyContext = attempt.privacyContext
        let checkpoint = attempt.checkpoint
        let publishPreview = attempt.preview
        let speechPreviewID = attempt.speechPreviewID
        let observeSpeech: (@Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?
        if let publishPreview {
            observeSpeech = { speech in
                var speech = speech
                speech.sourceTrack = track
                let partial: MeetingLivePartial?
                let admission: String
                if let privacyContext {
                    partial = try await privacyContext.previewSpeech(speech,
                        preservingPendingPreview: configuration.effectiveSpeakerProcessingMode == .streaming)
                    admission = await privacyContext.speechAdmissionDiagnosticFields
                } else {
                    admission = "privacy=false"
                    partial = speech.speechPreview(id: speechPreviewID)
                }
                try Task.checkCancellation()
                try await publishPreview(track.kind, partial)
                DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                    let nativeTiming = speech.speechObservationHasNativeTiming.map { String($0) } ?? "legacy"
                    let coverageEnd = partial?.end.map { String($0) } ?? "none"
                    DebugLogger.shared.info("speech_preview visible=\(partial != nil) sourceSegments=\(speech.segments.count) nativeTiming=\(nativeTiming) sealed=\(speech.speechObservationIsFinal) coverageEnd=\(coverageEnd) \(admission)", source: "MeetingMemoryAudio")
                }
            }
        } else { observeSpeech = nil }
        if configuration.effectiveSpeakerProcessingMode == .streaming {
            return try await self.makeStreamingMemoryConsumer(attempt: attempt, track: track,
                service: service, eventHandler: eventHandler)
        }
        DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
            DebugLogger.shared.info("strict_capture session=\(sessionID) track=\(trackID) backend=\(attempt.descriptor.id.rawValue) model=\(configuration.asrModel) speakers=\(configuration.speakerLabelsEnabled) privacy=\(privacyContext != nil)", source: "MeetingMemoryAudio")
        }
        let protect: @Sendable (MeetingPCMTranscriptBatch, TimeInterval, Double, Bool) async throws -> MeetingPCMTranscriptBatch = { input, offset, elapsed, progressive in
            var batch = input
            batch.sourceTrack = track
            let recognized = ProcessInfo.processInfo.systemUptime
            if let privacyContext { batch = try await privacyContext.redact(batch) }
            let privacyElapsed = Int((ProcessInfo.processInfo.systemUptime - recognized) * 1000)
            DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                DebugLogger.shared.info("stage=window offset=\(offset) elapsedMs=\(Int(elapsed * 1000)) progressive=\(progressive) privacyMs=\(privacyElapsed) publishedSegments=\(batch.segments.count)", source: "MeetingMemoryAudio")
            }
            return batch
        }
        let finalize: @Sendable () async throws -> MeetingPCMTranscriptBatch? = { try await privacyContext?.finish() }
        let diagnostic: @Sendable (String) -> Void = { message in
            DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                DebugLogger.shared.info(message, source: "MeetingMemoryAudio")
            }
        }
        let failure: @Sendable (Error) -> Void = { _ in
            // RAM recording remains authoritative when optional live recognition falls behind.
            // The joined consumer requests a fresh protected replay after Stop. Error payloads
            // and unredacted text never enter diagnostics or a durable checkpoint.
            diagnostic("live_speech_deferred_until_stop")
        }
        let consumer: any MeetingMemoryAudioConsuming
        // Amortize sequential model preparation and voice matching without accumulating a
        // meeting's audio. The registered runtime accepts at most 20 seconds of mono PCM.
        // Physical strict GigaAM measured ~10.7s work per 20s, versus ~8.9s per 12s.
        let windowSeconds: Double = 20
        if let policy = attempt.descriptor.pcmObservationPolicy, runtime.supportsProgressivePCMInput {
            consumer = try Self.makeProgressiveMemoryAudioConsumer(
                chunkSeconds: windowSeconds,
                initialPreviewSeconds: policy.initialSeconds, previewIntervalSeconds: policy.intervalSeconds,
                recognize: { window, offset in
                    try await attempt.preparePrivacy()
                    return try await service.withMeetingModelResidency(attemptID: attemptID, acceptsCompletedCancellation: { _ in false }) {
                        let started = ProcessInfo.processInfo.systemUptime
                        let batch = try await DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                            try await runtime.recognizePCM(window: window, offset: offset, trackID: trackID,
                                attemptID: attemptID, configuration: configuration, preview: observeSpeech)
                        }
                        return try await protect(batch, offset, ProcessInfo.processInfo.systemUptime - started, true)
                    }
                }, checkpoint: { try await checkpoint($0) }, finalize: finalize,
                diagnostic: diagnostic, failure: failure)
        } else {
            // Existing injected runtimes retain their sealed input contract. A scheduling
            // preference does not falsely grant an unimplemented runtime capability.
            consumer = try Self.makeMemoryAudioConsumer(chunkSeconds: windowSeconds, initialChunkSeconds: 3,
                recognize: { samples, offset in
                    try await attempt.preparePrivacy()
                    return try await service.withMeetingModelResidency(attemptID: attemptID, acceptsCompletedCancellation: { _ in false }) {
                        let started = ProcessInfo.processInfo.systemUptime
                        let batch = try await DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                            try await runtime.recognizePCM(samples: samples, offset: offset, trackID: trackID,
                                attemptID: attemptID, configuration: configuration, preview: observeSpeech)
                        }
                        return try await protect(batch, offset, ProcessInfo.processInfo.systemUptime - started, false)
                    }
                }, checkpoint: { try await checkpoint($0) }, finalize: finalize,
                diagnostic: diagnostic, failure: failure)
        }
        let recording = MeetingArchivedMemoryAudioConsumer(archive: attempt.archive, speech: consumer)
        attempt.recordingConsumer = recording
        attempt.consumer = recording
        return recording
    }

    func cancelMemoryAudio(sessionID: MeetingSessionID) async {
        guard let attempt = self.memoryAttempts[sessionID] else { return }
        // A post-stop replay can still own Nemotron or a prepared ASR scope. Join that
        // task before releasing its archive or letting the coordinator retire its lease.
        if let analysis = attempt.analysisTask {
            analysis.cancel()
            _ = try? await analysis.value
        }
        await attempt.cancelStreamingAfterFailure()
        for state in attempt.streamingTranscripts.values { await state.cancel() }
        for consumer in attempt.streamingConsumers.values { try? await consumer.finish() }
        try? await attempt.consumer?.finish()
        attempt.streamingControllers.removeAll()
        attempt.streamingTranscripts.removeAll()
        attempt.streamingConsumers.removeAll()
        attempt.streamingProgress.removeAll()
        attempt.sourceTimelines.removeAll()
        attempt.echoAdmission = nil
        attempt.streamingFailureTask = nil
        attempt.consumer = nil
        attempt.archive.clear()
        attempt.privacyRuleHits?.reset()
        if self.memoryAttempts[sessionID] === attempt { self.memoryAttempts.removeValue(forKey: sessionID) }
    }

    func finishMemoryAudio(session: MeetingSession, progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        guard let attempt = self.memoryAttempts[session.id],
              attempt.consumer != nil || !attempt.streamingConsumers.isEmpty else { throw MeetingProcessingError.noRecoverableAudio }
        let task: Task<MeetingProcessingResult, Error>
        if let existing = attempt.analysisTask { task = existing }
        else {
            task = Task { @MainActor in
                try await self.completeMemoryAudio(session: session, attempt: attempt, progress: progress)
            }
            attempt.analysisTask = task
        }
        return try await withTaskCancellationHandler {
            do {
                let result = try await task.value
                await self.releaseMemoryAttempt(attempt, sessionID: session.id)
                return result
            } catch {
                await self.releaseMemoryAttempt(attempt, sessionID: session.id)
                throw error
            }
        } onCancel: { task.cancel() }
    }

    private func releaseMemoryAttempt(_ attempt: MeetingMemoryProcessingAttempt, sessionID: MeetingSessionID) async {
        // Even a publication/finalizer failure may leave the shared sibling command idle.
        // Join that exact resource stack before releasing references or its audio archive.
        await attempt.cancelStreamingAfterFailure()
        guard self.memoryAttempts[sessionID] === attempt else { return }
        let began = MeetingPCMRuntimeDiagnostics.beginDetailed(.archiveRelease)
        attempt.archive.clear()
        attempt.analysisTask = nil
        attempt.consumer = nil
        attempt.streamingConsumers.removeAll()
        attempt.streamingControllers.removeAll()
        attempt.streamingTranscripts.removeAll()
        attempt.streamingProgress.removeAll()
        attempt.sourceTimelines.removeAll()
        attempt.echoAdmission = nil
        attempt.streamingFailureTask = nil
        self.memoryAttempts.removeValue(forKey: sessionID)
        MeetingPCMRuntimeDiagnostics.completedDetailed(.archiveRelease, since: began)
    }

    private func completeMemoryAudio(session: MeetingSession, attempt: MeetingMemoryProcessingAttempt,
                                     progress: @escaping @MainActor (MeetingProcessingStage) -> Void) async throws -> MeetingProcessingResult {
        guard attempt.consumer != nil || !attempt.streamingConsumers.isEmpty else { throw MeetingProcessingError.noRecoverableAudio }
        progress(.transcribing)
        do {
            let began = MeetingPCMRuntimeDiagnostics.beginDetailed(.speechTail)
            var succeeded = false
            defer { MeetingPCMRuntimeDiagnostics.completedDetailed(.speechTail, since: began, succeeded: succeeded) }
            if attempt.request.configuration.effectiveSpeakerProcessingMode == .streaming {
                let consumers = Array(attempt.streamingConsumers.values)
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for consumer in consumers { group.addTask { try await consumer.finish() } }
                    do { while try await group.next() != nil {} }
                    catch {
                        group.cancelAll()
                        for controller in attempt.streamingControllers.values { await controller.cancelAndWait() }
                        throw error
                    }
                }
            } else { try await attempt.consumer?.finish() }
            succeeded = true
        }
        try Task.checkCancellation()
        let track = session.audioTracks.first(where: { $0.kind == .microphone })
        var batch: MeetingPCMTranscriptBatch
        if attempt.recordingConsumer?.requiresSpeechReplay == true {
            guard let track else { throw MeetingProcessingError.noRecoverableAudio }
            batch = try await self.replayMemorySpeech(attempt: attempt, track: track)
        } else {
            batch = MeetingPCMTranscriptBatch(segments: session.transcriptSegments,
                speakers: session.speakers, isComplete: session.transcriptIsComplete ?? true)
        }
        if attempt.request.configuration.speakerLabelsEnabled, !batch.segments.isEmpty,
           attempt.request.configuration.effectiveSpeakerProcessingMode != .streaming {
            guard let track else { throw MeetingProcessingError.noRecoverableAudio }
            progress(.identifyingSpeakers)
            let service = self.asrServiceProvider()
            let transcript = batch
            do {
                let began = MeetingPCMRuntimeDiagnostics.beginDetailed(.diarizationRequest)
                var succeeded = false
                defer { MeetingPCMRuntimeDiagnostics.completedDetailed(.diarizationRequest, since: began, succeeded: succeeded) }
                batch = try await service.withMeetingModelResidency(attemptID: attempt.request.attemptID,
                    acceptsCompletedCancellation: { _ in false }) {
                    try await attempt.runtime.diarizePCMRecording(source: attempt.archive, transcript: transcript,
                        trackID: track.id, attemptID: attempt.request.attemptID,
                        configuration: attempt.request.configuration)
                }
                succeeded = true
            }
        }
        try Task.checkCancellation()
        if attempt.request.configuration.speakerLabelsEnabled, track != nil,
           attempt.request.configuration.effectiveSpeakerProcessingMode != .streaming
            || attempt.request.configuration.speakerAttributionPolicy?.enableCompleteReadingAssignment == true {
            // Recognition/replay has already passed the existing privacy gate. Final batch
            // diarization can still abstain; use the same protected reading identity policy
            // as streaming without replaying speech or inventing native speaker evidence.
            let scopes = MeetingReadingSpeakerResolver.readingScopes(for: batch.segments)
            let readingBarriers = Dictionary(grouping: session.transcriptCoverageGaps ?? [], by: \.trackID)
                .mapValues { $0.map { MeetingSpeakerAttributionInterval(start: $0.start, end: $0.end) } }
            batch = try MeetingStreamingProtectedWordTail.finalizingProtectedTranscript(batch,
                attemptID: attempt.request.attemptID,
                policy: attempt.request.configuration.speakerAttributionPolicy,
                speakerNameFormat: batch.speakerNameFormat ?? AppLocalization.text("Speaker %lld"),
                trackKinds: Dictionary(session.audioTracks.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first }),
                barriersByTrack: readingBarriers,
                epochForSegment: { scopes[$0.id] })
        }
        progress(.finalizing)
        // Stop-time pending records can predate or differ from the admitted PCM request.
        // As in canonicalResult, preserve only the matching identity and record all lineage
        // from the immutable configuration that actually owned inference.
        var record = session.processingAttempts.last(where: {
            $0.completedAt == nil && $0.id == attempt.request.attemptID
        }) ?? MeetingProcessingAttempt(
            id: attempt.request.attemptID, startedAt: attempt.request.session.startedAt, completedAt: nil, stage: .pending,
            pipelineVersion: attempt.request.configuration.pipelineVersion, asrProvider: nil,
            asrModel: nil, languageCode: nil,
            diarizationModel: attempt.request.configuration.diarizationFingerprint, lastCompletedTrackID: nil, errorCode: nil
        )
        record.completedAt = Date(); record.stage = .completed
        record.pipelineVersion = attempt.request.configuration.pipelineVersion
        record.languageCode = attempt.request.configuration.languageCode
        record.diarizationModel = attempt.request.configuration.diarizationFingerprint
        record.asrModel = attempt.request.configuration.asrModel
        record.asrArtifactFingerprint = attempt.request.configuration.asrArtifactFingerprint
        record.asrProvider = attempt.descriptor.id.rawValue
        record.backendID = attempt.descriptor.id.rawValue
        record.backendVersion = attempt.descriptor.version
        progress(.completed)
        return MeetingProcessingResult(speakers: batch.speakers, segments: batch.segments,
                                       attempt: record, isComplete: batch.isComplete)
    }

    /// A failed live recognizer never removes audio from the recording. Retry the complete
    /// sealed RAM source in bounded windows with the original model and a fresh privacy context.
    private func replayMemorySpeech(attempt: MeetingMemoryProcessingAttempt,
                                    track: MeetingAudioTrack) async throws -> MeetingPCMTranscriptBatch {
        let service = self.asrServiceProvider()
        try await attempt.preparePrivacy()
        // Live hits name segment IDs that the replay replaces. Only the replay records now.
        attempt.privacyRuleHits?.reset()
        let privacy = attempt.redactor.map { MeetingTranscriptPrivacyContext(redactor: $0, ruleHits: attempt.privacyRuleHits) }
        var output = MeetingPCMTranscriptBatch(segments: [])
        var indices: [UUID: Int] = [:]
        func merge(_ batch: MeetingPCMTranscriptBatch) {
            for segment in batch.segments {
                if let index = indices[segment.id] {
                    if segment.revision >= output.segments[index].revision { output.segments[index] = segment }
                } else {
                    indices[segment.id] = output.segments.count
                    output.segments.append(segment)
                }
            }
            output.isComplete = output.isComplete && batch.isComplete
        }
        for start in stride(from: 0, to: attempt.archive.totalSampleCount, by: 320_000) {
            try Task.checkCancellation()
            let end = min(attempt.archive.totalSampleCount, start + 320_000)
            let samples = try await attempt.archive.readSamples(in: start..<end)
            var batch = try await service.withMeetingModelResidency(attemptID: attempt.request.attemptID,
                acceptsCompletedCancellation: { _ in false }) {
                try await attempt.runtime.recognizePCM(samples: samples, offset: Double(start) / 16_000,
                    trackID: track.id, attemptID: attempt.request.attemptID,
                    configuration: attempt.request.configuration)
            }
            batch.sourceTrack = track
            if let privacy { batch = try await privacy.redact(batch) }
            merge(batch)
        }
        if let tail = try await privacy?.finish() { merge(tail) }
        return output
    }
}
