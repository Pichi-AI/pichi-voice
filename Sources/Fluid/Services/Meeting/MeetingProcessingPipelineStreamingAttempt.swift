import Foundation

extension MeetingProcessingPipeline {
    /// Captured speech reaches recognition in pieces of this length. On iPhone and iPad another
    /// app may act on single words, so a word waits less for the piece that contains it.
    #if os(iOS)
    static let pcmDeliverySeconds = 0.25
    #else
    static let pcmDeliverySeconds = 0.5
    #endif

    /// How long a source may deliver nothing before the words already captured are finished.
    static let idleSourceBoundarySeconds = 1.0

    /// The existing PCM transport owns capture backpressure. One scoped controller keeps
    /// prepared inference on a single worker; the transcript owner receives protected words
    /// and speaker-only revisions. A streaming attempt never archives or replays its audio.
    func makeStreamingMemoryConsumer(
        attempt: MeetingMemoryProcessingAttempt, track: MeetingAudioTrack,
        service: any MeetingASRServicing,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void
    ) async throws -> any MeetingMemoryAudioConsuming {
        let configuration = attempt.request.configuration
        let attemptID = attempt.request.attemptID
        let retainsAudio = attempt.request.session.audioStorageMode != .memoryOnly
        let runtime = attempt.runtime
        let publication = attempt.streamingPublication
        let checkpoint: @Sendable (MeetingPCMTranscriptBatch) async throws -> Void = { try await publication.publish($0) }
        let preview: (@Sendable (MeetingLivePartial?) async throws -> Void)?
        if let delivery = attempt.delivery {
            preview = { partial in
                let projected = try await publication.projectedPreview(partial, trackID: track.id)
                try delivery.preview(track.kind, projected)
            }
        } else if let publish = attempt.preview {
            preview = { partial in
                let projected = try await publication.projectedPreview(partial, trackID: track.id)
                try await publish(track.kind, projected)
            }
        } else { preview = nil }
        let publishPreview: @Sendable (MeetingStreamingTranscriptState.Emission) async throws -> Void = { emission in
            guard emission.hasPreviewChanges, let preview else { return }
            // A canonical checkpoint publishes history and its remaining preview atomically.
            // Replacing that display earlier would hide words during persistence awaits.
            guard emission.safeBatch.segments.isEmpty, emission.safeBatch.speakerRevisions.isEmpty else { return }
            try Task.checkCancellation()
            try await preview(emission.safeBatch.livePreview)
        }
        let nonSpeech: MeetingConfidentNonSpeechQuery?
        let endActivityInput: (@Sendable () -> Void)?
        if let query = attempt.trackConfidentlyNonSpeech {
            nonSpeech = { start, end in await query(track.kind, start, end) }
            endActivityInput = { query.finishInput(for: track.kind) }
        } else {
            nonSpeech = attempt.request.session.mode == .inRoom ? attempt.confidentlyNonSpeech : nil
            endActivityInput = nil
        }
        let timebase = attempt.request.session.timebase
        let origin = attempt.request.session.mode.capturesComputerAudio || timebase.recordingTimePolicy == .hostMonotonicV1
            ? Double(timebase.startedHostTime) * Double(timebase.machTimebaseNumerator)
                / Double(timebase.machTimebaseDenominator) / 1_000_000_000 : nil
        let sourceTimeline = try MeetingPCMSourceTimeline(originSeconds: origin,
            recordingTimePolicy: timebase.recordingTimePolicy)
        attempt.sourceTimelines[track.id] = sourceTimeline
        let state = try MeetingStreamingTranscriptState(attemptID: attemptID, track: track,
            configuration: configuration, privacyContext: attempt.request.session.mode.capturesComputerAudio
                ? attempt.redactor.map { MeetingTranscriptPrivacyContext(redactor: $0, ruleHits: attempt.privacyRuleHits) }
                : attempt.privacyContext,
            priorSpeakers: attempt.request.session.speakers)
        let retireSourceTimeline: @Sendable () async -> Void = {
            // Keep every privacy/attribution-held word and the preceding physical ASR
            // window. Echo caches already retain positioned intervals, not source maps.
            let protectedFloor = await state.retainActivityFromSample
            sourceTimeline.discard(beforeSample: max(0, protectedFloor - 20 * 16_000))
        }
        let publish: @Sendable (MeetingStreamingTranscriptState.Emission, String) async throws -> Void = { emission, phase in
            try Task.checkCancellation()
            let batch = emission.safeBatch
            if !batch.segments.isEmpty || !batch.speakerRevisions.isEmpty || emission.hasSpeakerIdentityChanges
                || batch.protectedSourceThroughSample != nil || !batch.protectedSourceIntervals.isEmpty {
                try await checkpoint(batch)
            }
            try await publishPreview(emission)
            // Progress arrives several times a second for every source. Its line belongs to
            // verbose diagnostics; window, finish and overload lines stay in the support log.
            Self.logStreamingEmission(emission, attemptID: attemptID, phase: phase, level: .debug)
        }
        let sessionID = attempt.request.session.id
        let backendID = attempt.descriptor.id.rawValue
        let idleResourceIdentity = MeetingBackendIdlePreparedResource.identity(
            backendID: attempt.descriptor.id, configuration: configuration)
        attempt.streamingTracks[track.id] = track
        attempt.streamingTranscripts[track.id] = state
        attempt.streamingProgress[track.id] = { observation in
            let admitted = try await publication.observeEcho(observation, track: track)
            let emission = try await state.observe(admitted)
            try await publish(emission, "progress")
            await retireSourceTimeline()
        }
        let expectedTrackCount = attempt.request.session.mode.capturesComputerAudio ? 2 : 1
        if attempt.streamingTracks.count == expectedTrackCount {
            let tracks = attempt.streamingTracks
            let progress = attempt.streamingProgress
            if expectedTrackCount > 1 {
                let timelines = attempt.sourceTimelines
                attempt.echoAdmission = try MeetingStreamingEchoAdmission(tracks: Array(tracks.values),
                    preservesTokenEmissions: configuration.speakerAttributionPolicy?.enableTokenEmissionContext == true,
                    presentationInterval: { id, start, end in timelines[id]?.mapInterval(start: start, end: end) },
                    presentationThrough: { id, end in timelines[id]?.mapEndTime(end) })
            }
            let scope: MeetingStreamingPCMController.SharedScopeOperation = { body in
                try await DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                    let started = ProcessInfo.processInfo.systemUptime
                    DebugLogger.shared.info("prepare_started session=\(sessionID) backend=\(backendID) model=\(configuration.asrModel) captureAdmitted=true", source: "MeetingMemoryAudio")
                    // Checkpoints, previews and capture events of a live meeting all cross the
                    // main actor. The watchdog names a stall there while this scope is active.
                    let watchdog = MeetingMainActorStallWatchdog(report: { event in
                        DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                            DebugLogger.shared.info(event.logLine, source: "MeetingMemoryAudio")
                        }
                    })
                    watchdog.start()
                    defer {
                        watchdog.stop()
                        let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                        DebugLogger.shared.info("streaming_scope_finished elapsedMs=\(elapsed)", source: "MeetingMemoryAudio")
                    }
                    try await attempt.preparePrivacy()
                    // Stop waits for this scope; models unloaded for it load again after the result.
                    try await MeetingModelContext.$deliversResultFirst.withValue(true) {
                        try await service.withMeetingModelResidency(attemptID: attemptID, idleResourceIdentity: idleResourceIdentity,
                            acceptsCompletedCancellation: { _ in false }) { prepared in
                            try await runtime.preparePCMResources(attemptID: attemptID, configuration: configuration)
                            if let prepared {
                                do {
                                    guard let bound = try await prepared.resource() as? MeetingBackendIdlePreparedResource,
                                          bound.backendID == attempt.descriptor.id, bound.configuration == configuration else {
                                        throw MeetingModelResidencyError.staleGrant
                                    }
                                    try await runtime.adoptIdleResources(bound.resource, configuration: configuration)
                                } catch {
                                    await prepared.cleanup()
                                    try Task.checkCancellation()
                                    // Optional readiness never changes the actual recording contract.
                                    // The normal pinned runtime still owns the cold preparation path.
                                    DebugLogger.shared.info("idle_preparation=fallback captureAdmitted=true", source: "MeetingMemoryAudio")
                                }
                            }
                            if tracks.count == 1, let only = tracks.values.first {
                                try await runtime.withPreparedStreamingPCM(trackID: only.id, attemptID: attemptID,
                                    configuration: configuration, onProgress: { observation in
                                        try await progress[only.id]?(observation)
                                    }, body: { session in
                                        try await body([only.id: session])
                                    })
                            } else {
                                try await runtime.withPreparedStreamingPCMTracks(trackIDs: Array(tracks.keys), attemptID: attemptID,
                                    configuration: configuration, onProgress: { trackID, observation in
                                        guard let publish = progress[trackID] else { throw MeetingStreamingPCMControllerError.invalidScope }
                                        try await publish(observation)
                                    }, body: body)
                            }
                        }
                    }
                }
            }
            if expectedTrackCount == 1 {
                attempt.streamingControllers[track.id] = MeetingStreamingPCMController.deferred { body in
                    try await scope { sessions in
                        guard let session = sessions[track.id] else { throw MeetingStreamingPCMControllerError.invalidScope }
                        try await body(session)
                    }
                }
            } else {
                attempt.streamingControllers = try MeetingStreamingPCMController.deferredTracks(trackIDs: Array(tracks.keys), using: scope)
            }
            await publication.configure(controllers: attempt.streamingControllers,
                timelines: attempt.sourceTimelines, echo: attempt.echoAdmission)
        }
        let getController: @Sendable () async throws -> MeetingStreamingPCMController = {
            try await publication.controller(for: track.id)
        }
        do {
            try Task.checkCancellation()
            let publishSpeech: (@Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?
            if let preview {
                publishSpeech = { speech in
                    let protected = try await state.observeSpeechPreview(speech)
                    try Task.checkCancellation()
                    try await preview(protected)
                }
            } else { publishSpeech = nil }
            let consumer = try Self.makeProgressiveMemoryAudioConsumer(
                chunkSeconds: 20, maximumPendingSeconds: 60,
                // Small PCM deliveries keep acoustic scoring and pause detection moving.
                // Repeated batch ASR has its own cadence in the existing runtime.
                initialPreviewSeconds: Self.pcmDeliverySeconds, previewIntervalSeconds: Self.pcmDeliverySeconds,
                // Only this source's complete measured quiet interval may suppress ASR.
                confidentlyNonSpeech: nonSpeech,
                endActivityInput: endActivityInput,
                pauseEndpointSilenceSeconds: 0.768,
                // A muted microphone delivers nothing more. Its last words must not wait for unmute.
                idleBoundarySeconds: Self.idleSourceBoundarySeconds,
                sourceTimeline: sourceTimeline,
                recognize: { window, offset in
                    let controller = try await getController()
                    let observation = try await controller.recognize(window: window, offset: offset,
                        preview: publishSpeech)
                    let admitted = try await publication.observeEcho(observation, track: track)
                    let emission = try await state.observe(admitted)
                    try await publishPreview(emission)
                    Self.logStreamingEmission(emission, attemptID: attemptID, phase: "window")
                    return emission.safeBatch
                }, checkpoint: { batch in
                    try await checkpoint(batch)
                    // Progress callbacks run on the controller worker and cannot recursively
                    // submit commands. Eviction is acknowledged only after publication joins.
                    if await state.metadataDiagnostics?.isFinal != true {
                        let controller = try await getController()
                        try await controller.discardActivity(beforeSample: await state.retainActivityFromSample)
                    }
                    await retireSourceTimeline()
                }, didProcessWindow: { feedback in
                    // The timing owner excludes only waits for future PCM. This receipt joins
                    // canonical privacy above and protected checkpoint admission before the
                    // next optional preview decision on the prepared worker.
                    let controller = try await getController()
                    try await controller.recordWindowProcessing(feedback)
                }, finalize: {
                    let controller = try await getController()
                    if expectedTrackCount == 1, controller.cancelIfUnstarted() {
                        await state.cancel()
                        return nil
                    }
                    // The worker has joined the last window, however it was closed: by Stop, by a
                    // pause before it or by its full length. The speaker model can take seconds more.
                    if let preview { try await preview(state.endOfRecognition()) }
                    try await publication.sealEcho(trackID: track.id)
                    let final = try await controller.finishStreaming()
                    let admitted = try await publication.observeEcho(final, track: track)
                    let emission = try await state.finish(admitted)
                    try await publishPreview(emission)
                    Self.logStreamingEmission(emission, attemptID: attemptID, phase: "finish")
                    return emission.safeBatch
                }, diagnostic: { message in
                    DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                        DebugLogger.shared.info(message, source: "MeetingMemoryAudio")
                    }
                }, liveCoverageLost: {
                    // Live recognition continues after a shed interval. The session takes the
                    // coverage receipt, so its transcript is never labelled complete, and a
                    // recording with saved audio is processed from it once after Stop.
                    eventHandler(.liveAudioShed(trackID: track.id,
                        detail: retainsAudio
                            ? AppLocalization.text("Transcription can be retried from the saved audio.")
                            : AppLocalization.text("Some recorded audio was not transcribed.")))
                }, failure: { _ in
                    Task { @MainActor in await attempt.cancelStreamingAfterFailure() }
                    // The transport rejects subsequent input and preserves completed text.
                    // It has no hidden full-audio replay fallback in streaming mode.
                    DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
                        DebugLogger.shared.info("attemptID=\(attemptID) mode=streaming input_rejected replay=false",
                            source: "MeetingStreamingPCM")
                    }
                })
            attempt.streamingConsumers[track.id] = consumer
            if expectedTrackCount == 1 { attempt.consumer = consumer }
            return consumer
        } catch {
            if let controller = attempt.streamingControllers[track.id] { await controller.cancelAndWait() }
            await state.cancel()
            throw error
        }
    }

    private nonisolated static func logStreamingEmission(
        _ emission: MeetingStreamingTranscriptState.Emission, attemptID: UUID, phase: String,
        level: DebugLogger.LogLevel = .info
    ) {
        guard level != .debug || DebugLogger.diagnosticsEnabled else { return }
        let value = emission.diagnostics
        let known = emission.safeBatch.segments.filter { $0.speakerID != nil }.count
        let uptimeMS = Int64(ProcessInfo.processInfo.systemUptime * 1_000)
        let stageTiming = " privacyMs=\(value.privacyMilliseconds) attributionMs=\(value.attributionMilliseconds)"
        DebugLogger.$pipelineID.withValue(attemptID.uuidString) {
            DebugLogger.shared.log(
                "attemptID=\(attemptID) uptimeMs=\(uptimeMS) phase=\(phase) mode=streaming replay=false acceptedThroughSample=\(value.acceptedThroughSample) processedThroughSample=\(value.diarizationProcessedThroughSample) asrStableThroughSample=\(value.asrStableThroughSample) committedThroughSample=\(value.committedThroughSample) privacySafeThroughSample=\(value.privacySafeThroughSample) retainActivityFromSample=\(emission.retainActivityFromSample) pendingWords=\(value.pendingProtectedWords) retainedWords=\(value.retainedAttributionWords) insertedWords=\(value.insertedWords) revisedWords=\(value.revisedWords) knownCount=\(known)"
                + stageTiming, level: level, source: "MeetingStreamingPCM")
        }
    }
}

/// Timing rules of the main actor stall watchdog, free of clocks and tasks. One probe is a
/// trivial hop to the main actor. A probe that waits longer than the threshold is a stall:
/// it is reported once when first seen and once more, with its full duration, when served.
nonisolated struct MeetingMainActorStallMeter: Sendable {
    enum Event: Equatable, Sendable {
        case began(waitedMilliseconds: Int)
        case ended(durationMilliseconds: Int)

        var logLine: String {
            switch self {
            case let .began(waited): "main_actor_stall state=began waitedMs=\(waited)"
            case let .ended(duration): "main_actor_stall state=ended durationMs=\(duration)"
            }
        }
    }

    let threshold: TimeInterval
    private var sentAt: TimeInterval?
    private var reported = false

    init(threshold: TimeInterval = 2) {
        self.threshold = threshold
    }

    var isWaiting: Bool { self.sentAt != nil }

    mutating func probeSent(at now: TimeInterval) {
        self.sentAt = now
        self.reported = false
    }

    /// The probe has not been served yet.
    mutating func probeStillWaiting(at now: TimeInterval) -> Event? {
        guard let sentAt = self.sentAt, !self.reported, now - sentAt > self.threshold else { return nil }
        self.reported = true
        return .began(waitedMilliseconds: Self.milliseconds(now - sentAt))
    }

    /// The probe was served. A stall that outlasted the threshold before the waiting check
    /// could see it still ends with its duration.
    mutating func probeServed(at now: TimeInterval) -> Event? {
        guard let sentAt = self.sentAt else { return nil }
        let waited = now - sentAt
        let stalled = self.reported || waited > self.threshold
        self.sentAt = nil
        self.reported = false
        return stalled ? .ended(durationMilliseconds: Self.milliseconds(waited)) : nil
    }

    private static func milliseconds(_ seconds: TimeInterval) -> Int { Int(max(0, min(86_400, seconds)) * 1_000) }
}

/// Watches the main actor for the lifetime of one streaming scope. A utility task sends one
/// probe at a time and checks on it twice a second. It captures no stack and holds no audio.
nonisolated final class MeetingMainActorStallWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var meter: MeetingMainActorStallMeter
    private var task: Task<Void, Never>?
    private let interval: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private let hop: @Sendable () async -> Void
    private let report: @Sendable (MeetingMainActorStallMeter.Event) -> Void

    init(threshold: TimeInterval = 2, interval: TimeInterval = 0.5,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         hop: @escaping @Sendable () async -> Void = { await MainActor.run {} },
         report: @escaping @Sendable (MeetingMainActorStallMeter.Event) -> Void) {
        self.meter = MeetingMainActorStallMeter(threshold: threshold)
        self.interval = interval
        self.now = now
        self.hop = hop
        self.report = report
    }

    func start() {
        self.lock.withLock {
            guard self.task == nil else { return }
            let nanoseconds = UInt64(max(0.001, self.interval) * 1_000_000_000)
            self.task = Task.detached(priority: .utility) { [self] in
                while !Task.isCancelled {
                    self.check()
                    try? await Task.sleep(nanoseconds: nanoseconds)
                }
            }
        }
    }

    /// A probe that is still waiting finishes on its own and reports the end of its stall.
    func stop() {
        let task = self.lock.withLock { () -> Task<Void, Never>? in
            defer { self.task = nil }
            return self.task
        }
        task?.cancel()
    }

    private func check() {
        let time = self.now()
        let (event, sends) = self.lock.withLock { () -> (MeetingMainActorStallMeter.Event?, Bool) in
            if self.meter.isWaiting { return (self.meter.probeStillWaiting(at: time), false) }
            self.meter.probeSent(at: time)
            return (nil, true)
        }
        if let event { self.report(event) }
        guard sends else { return }
        Task.detached(priority: .utility) { [self] in
            await self.hop()
            let served = self.now()
            let event = self.lock.withLock { self.meter.probeServed(at: served) }
            if let event { self.report(event) }
        }
    }
}
