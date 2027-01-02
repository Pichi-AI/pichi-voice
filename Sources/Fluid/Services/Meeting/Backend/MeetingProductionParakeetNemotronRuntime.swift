import Foundation
#if os(iOS)
import UIKit
#endif

#if arch(arm64)
import CoreML
import FluidAudio
#endif

// Stage E of `MEETING_TRANSCRIPTION_IMPLEMENTATION_PLAN.md`: the production runtime behind
// `MeetingParakeetNemotronRunning`. It owns the model capabilities for one attempt:
//
// - Nemotron diarization: one shared weight load per attempt, one *fresh* `SortformerDiarizer`
//   state per track (`initialize(models:)` re-creates streaming state), released before the ASR
//   phase begins — the loaded-set sequence is none -> Nemotron -> drained -> Parakeet -> drained.
// - Prepared-provider ASR: one `ASRService.withPreparedMeetingASR` scope per attempt, with the heavy body
//   bounced off the main actor so materialization and inference never block the UI.
// - Optional local WeSpeaker encoding in its own phase, using bounded voice excerpts.
// - The default strict PCM route runs ASR during capture and one global Nemotron pass
//   after Stop, followed by optional owner encoding in its own phase.
// - The explicit streaming capability holds one prepared ASR and one incremental Nemotron
//   state under the same outer attempt grant. Their native calls remain serial, and Stop
//   flushes only the unscored tail. Live owner recipes use this grant too. Single-track
//   iOS V5 can retain one prepared encoder until the streaming worker joins.
//
// Parakeet does ASR only; Nemotron does diarization only. Neither capability sees anything beyond
// the request the host froze.

nonisolated enum MeetingParakeetNemotronRuntimeError: LocalizedError, Equatable {
    case unsupportedArchitecture
    case invalidPCMWindow
    case concurrentPCMWindow

    var errorDescription: String? {
        switch self {
        case .unsupportedArchitecture:
            return "The local Parakeet + Nemotron meeting backend requires Apple Silicon."
        case .invalidPCMWindow:
            return "The meeting PCM window is outside the bounded inference contract."
        case .concurrentPCMWindow:
            return "Another PCM window still owns the meeting inference runtime."
        }
    }
}

/// Buffered providers decode each growing prefix again. Keep optional observations only
/// while the measured whole window leaves headroom for the next captured audio window.
/// Scalar scheduling state contains no audio/text and resets with the frozen attempt identity.
nonisolated struct MeetingPCMPreviewPacing {
    private(set) var permitsIntermediateObservations = true
    private let judgedAudioSeconds: TimeInterval
    private var recentAudio: TimeInterval
    private var recentCompute: TimeInterval = 0

    /// Zero judges every window by itself, as macOS does.
    #if os(iOS)
    static let platformJudgedAudioSeconds: TimeInterval = 10
    #else
    static let platformJudgedAudioSeconds: TimeInterval = 0
    #endif

    /// Speaker analysis runs about once in ten seconds, and its work is charged to whichever window is open then, often
    /// a single second of silence. On iPhone and iPad the load is judged over ten seconds of sound: judged by that one
    /// window alone it would take the live text away from the whole phrase that follows. A window of ten seconds or more
    /// stands alone.
    init(judgedAudioSeconds: TimeInterval = Self.platformJudgedAudioSeconds) {
        self.judgedAudioSeconds = judgedAudioSeconds
        self.recentAudio = judgedAudioSeconds
    }

    static func shouldInfer(hasNewPCM: Bool, isFinal: Bool, permitsIntermediateObservations: Bool) -> Bool {
        (hasNewPCM && permitsIntermediateObservations) || (isFinal && !permitsIntermediateObservations)
    }

    mutating func record(computeSeconds: TimeInterval, audioSeconds: TimeInterval,
                         chargedPendingFrames: Int = 0, maximumPendingFrames: Int? = nil) {
        guard computeSeconds.isFinite, computeSeconds >= 0,
              audioSeconds.isFinite, audioSeconds > 0, chargedPendingFrames >= 0,
              maximumPendingFrames.map({ $0 > 0 && chargedPendingFrames <= $0 }) ?? (chargedPendingFrames == 0) else { return }
        // Match the compute hysteresis: shed repeated prefixes before the admission ceiling,
        // and restore them only after both processing and the charged queue have headroom.
        let pressure = maximumPendingFrames.map { Double(chargedPendingFrames) / Double($0) } ?? 0
        let kept = self.judgedAudioSeconds > 0 ? max(0, 1 - audioSeconds / self.judgedAudioSeconds) : 0
        self.recentAudio = self.recentAudio * kept + audioSeconds
        self.recentCompute = self.recentCompute * kept + computeSeconds
        if self.permitsIntermediateObservations, self.recentCompute * 5 >= self.recentAudio * 3 || pressure >= 0.6 {
            self.permitsIntermediateObservations = false
        } else if !self.permitsIntermediateObservations, self.recentCompute * 5 < self.recentAudio * 2, pressure < 0.4 {
            self.permitsIntermediateObservations = true
        }
    }
}

/// Measures owned window work across executor hops. Waiting for future PCM is excluded;
/// awaited protected publication remains charged because it delays the next live window.
final nonisolated class MeetingPCMWindowComputeTiming: @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> TimeInterval
    private let started: TimeInterval
    private var excluded: TimeInterval = 0

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
        self.started = now()
    }

    func beginExclusion() -> TimeInterval { self.now() }

    func endExclusion(since start: TimeInterval) {
        let interval = max(0, self.now() - start)
        self.lock.withLock { self.excluded += interval }
    }

    var computeSeconds: TimeInterval {
        self.lock.withLock { max(0, self.now() - self.started - self.excluded) }
    }
}

/// Holds the existing native loading scope open without running inference in its idle task.
/// A later consumer borrows the ready factory once in its own TaskLocal context. Cleanup
/// cancels and joins that consumer before releasing and joining the parked loading scope.
final nonisolated class MeetingRetainedDiarizationScope: Sendable {
    private actor State {
        private var factory: (any MeetingNemotronDiarizerFactory)?
        private var readyWaiters: [CheckedContinuation<Void, Error>] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var borrowWaiters: [CheckedContinuation<Void, Never>] = []
        private var borrowID: UUID?
        private var cancelBorrow: (@Sendable () -> Void)?
        private var claimed = false
        private var closed = false
        private var finished = false
        private var failure: (any Error)?

        func publish(_ factory: any MeetingNemotronDiarizerFactory) throws {
            guard !self.closed, !self.finished, self.factory == nil else { throw CancellationError() }
            self.factory = factory
            let waiters = self.readyWaiters
            self.readyWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }

        func ready() async throws {
            guard !self.closed else { throw CancellationError() }
            if self.factory != nil { return }
            if self.finished { throw self.failure ?? CancellationError() }
            try await withCheckedThrowingContinuation { self.readyWaiters.append($0) }
        }

        func waitForRelease() async {
            guard !self.closed else { return }
            await withCheckedContinuation { self.releaseWaiter = $0 }
        }

        func claim() throws -> (UUID, any MeetingNemotronDiarizerFactory) {
            guard !self.closed, !self.finished, !self.claimed, let factory = self.factory else {
                throw CancellationError()
            }
            self.claimed = true
            let id = UUID()
            self.borrowID = id
            return (id, factory)
        }

        func registerBorrow(id: UUID, cancel: @escaping @Sendable () -> Void) {
            guard self.borrowID == id else { cancel(); return }
            self.cancelBorrow = cancel
            if self.closed { cancel() }
        }

        func finishBorrow(id: UUID) {
            guard self.borrowID == id else { return }
            self.borrowID = nil
            self.cancelBorrow = nil
            let waiters = self.borrowWaiters
            self.borrowWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }

        func close() async {
            self.closed = true
            self.cancelBorrow?()
            let waiters = self.readyWaiters
            self.readyWaiters.removeAll()
            for waiter in waiters { waiter.resume(throwing: CancellationError()) }
            if self.borrowID != nil {
                await withCheckedContinuation { self.borrowWaiters.append($0) }
            }
            self.releaseWaiter?.resume()
            self.releaseWaiter = nil
        }

        func finish(_ failure: (any Error)?) {
            self.finished = true
            self.failure = failure
            self.factory = nil
            let waiters = self.readyWaiters
            self.readyWaiters.removeAll()
            for waiter in waiters { waiter.resume(throwing: failure ?? CancellationError()) }
        }
    }

    private let state: State
    private let work: Task<Void, Error>

    init(open: @escaping @Sendable (
        @escaping @Sendable (any MeetingNemotronDiarizerFactory) async throws -> Void
    ) async throws -> Void) {
        let state = State()
        self.state = state
        self.work = Task.detached(priority: .utility) {
            do {
                try await open { factory in
                    try await state.publish(factory)
                    await state.waitForRelease()
                }
                await state.finish(nil)
            } catch {
                await state.finish(error)
                throw error
            }
        }
    }

    func waitUntilReady() async throws {
        do {
            try await withTaskCancellationHandler {
                try await self.state.ready()
                try Task.checkCancellation()
            } onCancel: {
                self.work.cancel()
                Task { await self.state.close() }
            }
        } catch {
            await self.cleanup()
            throw error
        }
    }

    func withFactory<Result: Sendable>(
        _ body: @escaping @Sendable (any MeetingNemotronDiarizerFactory) async throws -> Result
    ) async throws -> Result {
        let (id, factory) = try await self.state.claim()
        // This task inherits the actual meeting caller's context, never the parked idle
        // scope's grant or pipeline correlation. Native work remains serial in the body.
        let consumer = Task { try await body(factory) }
        await self.state.registerBorrow(id: id, cancel: { consumer.cancel() })
        do {
            let result = try await withTaskCancellationHandler {
                try await consumer.value
            } onCancel: { consumer.cancel() }
            try Task.checkCancellation()
            await self.state.finishBorrow(id: id)
            await self.cleanup()
            return result
        } catch {
            await self.state.finishBorrow(id: id)
            await self.cleanup()
            throw error
        }
    }

    func cleanup() async {
        self.work.cancel()
        await self.state.close()
        _ = await self.work.result
    }
}

/// Adapter-owned prepared weights only. No audio lease, attempt, track, diarizer state or
/// transcript exists until the normal meeting controller consumes this exact pair.
private final nonisolated class MeetingIdleParakeetNemotronResources: MeetingIdlePreparedResource, @unchecked Sendable {
    let configuration: MeetingFinalProcessingConfiguration
    /// Absent together when the recording requests no speaker labels.
    let artifact: MeetingNemotronModelArtifact?
    let asr: MeetingASRPreparedProvider
    let speakerScope: MeetingRetainedDiarizationScope?
    var configurationIdentity: String { self.configuration.identityFingerprint }
    private let lock = NSLock()
    private var adopted = false
    private var claimed = false
    private var closed = false
    #if os(iOS) && arch(arm64)
    private var ownerGraph = MeetingSpeakerVoiceEncoder.IdleGraph()
    // Only a production idle task injects a preparation. Detached loads,
    // recovery and offline passes cannot acquire the optional layout.
    let shortPreparation = MobileSpeakerPreparation.current
    let shortSlot = MobileSpeakerPreparation.Slot()

    func parkOwnerGraph(_ graph: MeetingSpeakerVoiceEncoder.Prepared, for selection: MeetingSpeakerVoiceEncoder.IdleGraph.Selection) {
        self.lock.withLock {
            guard !self.closed, !self.adopted else { return }
            self.ownerGraph.park(graph, for: selection)
        }
    }

    func takeOwnerGraph(for selection: MeetingSpeakerVoiceEncoder.IdleGraph.Selection?) -> MeetingSpeakerVoiceEncoder.Prepared? {
        self.lock.withLock {
            guard self.claimed, !self.closed else { return nil }
            return self.ownerGraph.take(for: selection)
        }
    }
    #endif

    init(configuration: MeetingFinalProcessingConfiguration, artifact: MeetingNemotronModelArtifact?,
         asr: MeetingASRPreparedProvider, speakerScope: MeetingRetainedDiarizationScope?) {
        self.configuration = configuration
        self.artifact = artifact
        self.asr = asr
        self.speakerScope = speakerScope
    }

    func adopt(configuration: MeetingFinalProcessingConfiguration, artifact: MeetingNemotronModelArtifact?) throws {
        try self.lock.withLock {
            guard !self.closed, !self.adopted, !self.claimed,
                  self.configuration == configuration, self.artifact == artifact else {
                throw MeetingModelResidencyError.staleGrant
            }
            self.adopted = true
        }
    }

    func claim(configuration: MeetingFinalProcessingConfiguration, artifact: MeetingNemotronModelArtifact?) throws {
        try self.lock.withLock {
            guard !self.closed, self.adopted, !self.claimed,
                  self.configuration == configuration, self.artifact == artifact else {
                throw MeetingModelResidencyError.staleGrant
            }
            self.claimed = true
        }
    }

    func cleanup() async {
        self.lock.withLock {
            self.closed = true
            #if os(iOS) && arch(arm64)
            self.ownerGraph = .init()
            #endif
        }
        #if os(iOS) && arch(arm64)
        await self.shortPreparation?.release(self.shortSlot)
        #endif
        await self.speakerScope?.cleanup()
        await self.asr.cleanup()
    }
}

private final nonisolated class MeetingIdleNativeResourceSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var resource: MeetingIdleParakeetNemotronResources?

    func adopt(_ resource: MeetingIdleParakeetNemotronResources, configuration: MeetingFinalProcessingConfiguration,
               artifact: MeetingNemotronModelArtifact?) throws {
        try self.lock.withLock {
            guard self.resource == nil else { throw MeetingModelResidencyError.busy }
            try resource.adopt(configuration: configuration, artifact: artifact)
            self.resource = resource
        }
    }

    func take() -> MeetingIdleParakeetNemotronResources? {
        self.lock.withLock {
            let resource = self.resource
            self.resource = nil
            return resource
        }
    }
}

#if arch(arm64)

/// Shared-weight Nemotron factory: one `SortformerModels` load, fresh streaming state for each
/// diarizer it makes. The backend makes one per track, so slots never merge across tracks.
private final nonisolated class NemotronDiarizerFactory: MeetingNemotronDiarizerFactory, @unchecked Sendable {
    let config: SortformerConfig
    let models: SortformerModels
    private let lock = NSLock()
    private var created: [SortformerDiarizer] = []

    init(config: SortformerConfig, models: SortformerModels) {
        self.config = config
        self.models = models
    }

    func makeDiarizer(epoch _: MeetingAnalysisEpochID) async throws -> any MeetingNemotronDiarizerSession {
        try Task.checkCancellation()
        // Retain only enough raw probabilities for post-processing context. Final speaker
        // intervals remain available for whole-recording assignment; model cache stays fixed.
        var timelineConfig = DiarizerTimelineConfig.sortformerDefault
        timelineConfig.maxStoredFrames = 4096
        let diarizer = SortformerDiarizer(config: self.config, timelineConfig: timelineConfig)
        diarizer.initialize(models: self.models)
        self.lock.withLock { self.created.append(diarizer) }
        return NemotronDiarizerSession(diarizer: diarizer)
    }

    func cleanup() {
        let diarizers = self.lock.withLock {
            let pending = self.created
            self.created.removeAll()
            return pending
        }
        for diarizer in diarizers {
            diarizer.cleanup()
        }
    }
}

private nonisolated struct NemotronDiarizerSession: MeetingNemotronDiarizerSession, @unchecked Sendable {
    /// The diarizer is used strictly serially: one epoch, one caller, one call.
    let diarizer: SortformerDiarizer

    func diarize(source: any MeetingPCMReplaySource) async throws -> [MeetingNemotronSpeakerSegment] {
        try Task.checkCancellation()
        let began = MeetingPCMRuntimeDiagnostics.begin(.diarize)
        defer { MeetingPCMRuntimeDiagnostics.completed(.diarize, since: began, samples: source.totalSampleCount) }
        // This is a stopped recording replay, never a live diarization path. Feed bounded
        // decoded slices to the SAME model state, drain every available result, then finalize
        // exactly once. No processComplete call can reset speaker slots between slices.
        try await source.replay { samples in
            try autoreleasepool {
                _ = try self.diarizer.process(samples: samples, sourceSampleRate: nil)
                while try self.diarizer.process() != nil { try Task.checkCancellation() }
            }
        }
        try autoreleasepool { _ = try self.diarizer.finalizeSession() }
        try Task.checkCancellation()
        return self.segments(from: self.diarizer.timeline, duration: Double(source.totalSampleCount) / 16_000)
    }

    func diarize(samples: [Float]) async throws -> [MeetingNemotronSpeakerSegment] {
        try Task.checkCancellation()
        let began = MeetingPCMRuntimeDiagnostics.begin(.diarize)
        defer { MeetingPCMRuntimeDiagnostics.completed(.diarize, since: began, samples: samples.count) }
        // The native prediction loop is synchronous. Drain its Objective-C tensors
        // before this phase releases weights and another model becomes resident.
        let timeline = try autoreleasepool {
            try self.diarizer.processComplete(
                samples,
                sourceSampleRate: nil,
                keepingEnrolledSpeakers: false,
                finalizeOnCompletion: true
            )
        }
        try Task.checkCancellation()
        return self.segments(from: timeline, duration: Double(samples.count) / 16_000)
    }

    private func segments(from timeline: DiarizerTimeline, duration physicalDuration: TimeInterval) -> [MeetingNemotronSpeakerSegment] {
        return timeline.speakers
            .sorted { $0.key < $1.key }
            .flatMap { index, speaker in
                speaker.finalizedSegments.compactMap { segment in
                    // FluidAudio's finalize() promotes tentative segments into this
                    // finalized list but leaves their old isFinalized flag untouched.
                    // processComplete finalized the timeline; trust its finalized list.
                    let start = max(0, min(physicalDuration, TimeInterval(segment.startTime)))
                    let end = max(0, min(physicalDuration, TimeInterval(segment.endTime)))
                    guard start.isFinite, end.isFinite, end > start else { return nil }
                    return MeetingNemotronSpeakerSegment(
                        slotIndex: index,
                        start: start,
                        end: end
                    )
                }
            }
    }
}

#endif

/// The prepared provider session. The inherited interface name is retained; both references use ASRService's
/// own main-actor scope and meeting executor, never from the caller's context directly.
private nonisolated struct PreparedParakeetASRSession: MeetingParakeetASRSession, @unchecked Sendable {
    let asrService: any MeetingASRServicing
    let provider: any TranscriptionProvider
    let modelID: String

    func allowsIntermediatePCMObservations() async -> Bool {
        #if os(iOS)
        // Background audio capture still requires canonical recognition. Avoid decoding
        // speculative prefixes for an interface that cannot display their updates, unless
        // another app reads them.
        await MeetingLiveTextAudience.shared.wantsDrafts(savesPower: ProcessInfo.processInfo.isLowPowerModeEnabled) {
            await MainActor.run { UIApplication.shared.applicationState != .background }
        }
        #else
        true
        #endif
    }

    func growingPhrasePolicy() async -> MeetingGrowingPhrasePolicy {
        #if os(iOS)
        .forDevice(isRead: MeetingLiveTextAudience.shared.isPresent(),
                   keepsUp: MeetingRecognizerSpeed.shared.speed(of: self.modelID) == .quick,
                   savesPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                   thermalState: ProcessInfo.processInfo.thermalState)
        #else
        .wholePhrase
        #endif
    }

    func transcribeWithTimings(
        _ samples: [Float]
    ) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        let began = MeetingPCMRuntimeDiagnostics.begin(.asrInfer)
        defer { MeetingPCMRuntimeDiagnostics.completed(.asrInfer, since: began, samples: samples.count) }
        #if os(iOS)
        let started = ProcessInfo.processInfo.systemUptime
        let pass = try await self.asrService.transcribeMeetingSamplesWithTimings(samples, provider: self.provider)
        // A hot device is slow for every model.
        if ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue {
            MeetingRecognizerSpeed.shared.measured(ProcessInfo.processInfo.systemUptime - started,
                heard: Double(samples.count) / 16_000, by: self.modelID)
        }
        return pass
        #else
        return try await self.asrService.transcribeMeetingSamplesWithTimings(samples, provider: self.provider)
        #endif
    }
}

final nonisolated class MeetingParakeetNemotronRuntime: MeetingParakeetNemotronRunning {
    private let asrServiceProvider: @MainActor () -> any MeetingASRServicing
    private let modelLocator: any MeetingNemotronModelLocating
    private let voiceModelDirectory: URL
    private let usesDefaultVoiceModelDirectory: Bool
    #if os(iOS) && arch(arm64)
    private let ownerGraphSelection: MeetingSpeakerVoiceEncoder.IdleGraph.Selection?
    #endif
    private let ownerVoiceVerificationEnabled: Bool
    private let pcmIdentityState = MeetingPCMIdentityState()
    private let idleResources = MeetingIdleNativeResourceSlot()
    let ownerVoiceProfileSnapshot: MeetingOwnerVoiceProfileSnapshot?
    private let compiledNemotron = MeetingNemotronCompiledModelOwner { source, target in
        #if arch(arm64)
        let began = MeetingPCMRuntimeDiagnostics.begin(.compile)
        defer { MeetingPCMRuntimeDiagnostics.completed(.compile, since: began) }
        let temporary = try await MLModel.compileModel(at: source)
        // CoreML returns a newly compiled temporary directory. Adopt only this derivative,
        // never an installed source package or another model owner's cache.
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: target)
        #else
        throw MeetingParakeetNemotronRuntimeError.unsupportedArchitecture
        #endif
    }
    private let pcmSpeakerNameFormat = AppLocalization.text("Speaker %lld")

    init(
        asrServiceProvider: @escaping @MainActor () -> any MeetingASRServicing,
        modelLocator: any MeetingNemotronModelLocating,
        voiceModelDirectory: URL? = nil,
        ownerVoiceProfileSnapshot: MeetingOwnerVoiceProfileSnapshot? = try? MeetingOwnerVoiceProfileStore().load()
    ) {
        let ownerVoiceVerificationEnabled = modelLocator.supportsOwnerVoiceVerification
        self.ownerVoiceVerificationEnabled = ownerVoiceVerificationEnabled
        self.ownerVoiceProfileSnapshot = ownerVoiceVerificationEnabled ? ownerVoiceProfileSnapshot : nil
        self.asrServiceProvider = asrServiceProvider
        self.modelLocator = modelLocator
        self.voiceModelDirectory = voiceModelDirectory ?? MeetingSpeakerVoiceModelArtifacts.packageURL()
        self.usesDefaultVoiceModelDirectory = voiceModelDirectory == nil
        #if os(iOS) && arch(arm64)
        if voiceModelDirectory == nil, let owner = self.ownerVoiceProfileSnapshot {
            self.ownerGraphSelection = .init(
                directory: self.voiceModelDirectory,
                profileGeneration: PrivateProfileStorage.current.generation,
                enrollmentGeneration: owner.metadata.generation
            )
        } else { self.ownerGraphSelection = nil }
        #endif
    }

    func preparePCMResources(attemptID: UUID, configuration: MeetingFinalProcessingConfiguration) async throws {
        try Task.checkCancellation()
        _ = try MeetingProviderOptions.resolve(configuration)
        let artifact: MeetingNemotronModelArtifact?
        if configuration.speakerLabelsEnabled {
            guard !PichiMeetingProviderFactory.isTranscriptOnlyDiarizationFingerprint(configuration.diarizationFingerprint) else {
                throw MeetingNemotronModelReadinessError.modelNotInstalled(path: MeetingNemotronModelLocator.defaultPackageURL().path)
            }
            let located = try self.modelLocator.locate()
            artifact = located
            if configuration.effectiveSpeakerProcessingMode == .streaming {
                try Self.validateStreamingSelection(artifact: located, configuration: configuration)
            }
            if self.ownerVoiceVerificationEnabled,
               configuration.effectiveSpeakerProcessingMode != .streaming || self.ownerVoiceProfileSnapshot != nil {
                do {
                    if self.usesDefaultVoiceModelDirectory { try MeetingSpeakerVoiceModelArtifacts.validateRootContainment() }
                    try MeetingSpeakerVoiceModelArtifacts.validate(at: self.voiceModelDirectory)
                } catch {
                    if configuration.effectiveSpeakerProcessingMode != .streaming { throw error }
                    // Explicit owner identity is optional. A missing encoder cannot discard
                    // a valid anonymous streaming meeting; encode revalidates the pinned files.
                    DebugLogger.shared.info("mode=streaming owner_verification_resources=unavailable", source: "MeetingPCMRuntime")
                }
            }
            // Freeze validated selection only. Compile/open weights inside the owned model
            // scope: the offline speaker phase or the explicitly prepared streaming pair.
        } else { artifact = nil }
        try Task.checkCancellation()
        try self.pcmIdentityState.pin(attemptID: attemptID, configuration: configuration.identityFingerprint, artifact: artifact)
    }

    var supportsStreamingPCMProcessing: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    var supportsMultiTrackStreamingPCMProcessing: Bool { self.supportsStreamingPCMProcessing }

    /// The registered installed-provider capability rejects unsupported or missing ASR
    /// selections before preparation. Existing native open scopes retain the actual weights.
    func prepareIdleResources(configuration: MeetingFinalProcessingConfiguration) async throws -> (any MeetingIdlePreparedResource)? {
        #if arch(arm64)
        try Task.checkCancellation()
        guard configuration.effectiveSpeakerProcessingMode == .streaming,
              await self.asrServiceProvider().supportsPreparedProviderAdoption else { return nil }
        DebugLogger.shared.info("idle_preparation=started resources=streaming", source: "MeetingPCMRuntime")
        _ = try MeetingProviderOptions.resolve(configuration)
        // Without speaker labels only speech is kept ready; no speaker model is located.
        guard configuration.speakerLabelsEnabled else {
            guard let asr = try await Self.prepareIdleASR(configuration: configuration) else { return nil }
            let resources = MeetingIdleParakeetNemotronResources(configuration: configuration, artifact: nil,
                asr: asr, speakerScope: nil)
            do { try Task.checkCancellation() } catch {
                await resources.cleanup()
                throw error
            }
            DebugLogger.shared.info("idle_preparation=ready resources=speech", source: "MeetingPCMRuntime")
            return resources
        }
        let artifact = try self.modelLocator.locate()
        try Self.validateStreamingSelection(artifact: artifact, configuration: configuration)
        guard let asr = try await Self.prepareIdleASR(configuration: configuration) else { return nil }
        let speakerScope = MeetingRetainedDiarizationScope { body in
            _ = try await self.withNemotronDiarization(artifact: artifact) { factory in
                try await body(factory)
                return MeetingNemotronPhaseResult()
            }
        }
        let resources = MeetingIdleParakeetNemotronResources(configuration: configuration, artifact: artifact,
            asr: asr, speakerScope: speakerScope)
        do {
            try await speakerScope.waitUntilReady()
            try Task.checkCancellation()
            if self.ownerVoiceProfileSnapshot != nil,
               artifact.profile.verifiesLiveStreamingOwner(implementationFingerprint: configuration.diarizationFingerprint) {
                let began = MeetingPCMRuntimeDiagnostics.begin(.voicePrepare)
                defer { MeetingPCMRuntimeDiagnostics.completed(.voicePrepare, since: began) }
                do {
                    let directory = self.voiceModelDirectory
                    let validateRoot = self.usesDefaultVoiceModelDirectory
                    // Idle preparation is requested by the UI owner. Use the existing
                    // joined blocking executor so native compilation cannot inherit it.
                    try await TranscriptionExecutor().runBlocking {
                        #if os(iOS)
                        if let selection = self.ownerGraphSelection,
                           artifact.profile.allowsShortOwnerAtEOF(implementationFingerprint: configuration.diarizationFingerprint) {
                            let graph = try MeetingSpeakerVoiceEncoder.prepareGraph(directory: directory, validateDefaultRoot: validateRoot, prime: true)
                            resources.parkOwnerGraph(graph, for: selection)
                            return
                        }
                        #endif
                        _ = try MeetingSpeakerVoiceEncoder.prepareGraph(directory: directory, validateDefaultRoot: validateRoot, prime: true)
                    }
                } catch {
                    try Task.checkCancellation()
                    // Optional voice preparation never replaces a valid anonymous recording.
                    DebugLogger.shared.info("idle_preparation=owner_encoder_unavailable", source: "MeetingPCMRuntime")
                }
            }
            try Task.checkCancellation()
            guard try self.modelLocator.recheck(artifact) == artifact else {
                throw MeetingNemotronModelReadinessError.artifactChanged(path: artifact.packageURL.path)
            }
            #if os(iOS)
            await resources.shortPreparation?.prepare(artifact, for: resources.shortSlot)
            #endif
            DebugLogger.shared.info("idle_preparation=ready resources=streaming", source: "MeetingPCMRuntime")
            return resources
        } catch {
            await resources.cleanup()
            throw error
        }
        #else
        return nil
        #endif
    }

    @MainActor
    private static func prepareIdleASR(configuration: MeetingFinalProcessingConfiguration) async throws -> MeetingASRPreparedProvider? {
        let began = MeetingPCMRuntimeDiagnostics.begin(.asrPrepare)
        defer { MeetingPCMRuntimeDiagnostics.completed(.asrPrepare, since: began) }
        guard let provider = try PichiMeetingProviderFactory.makeInstalledProviderForIdle(configuration) else { return nil }
        let prepared = MeetingASRPreparedProvider(configuration: configuration, provider: provider)
        do {
            try await provider.prepare(progressHandler: nil)
            try Task.checkCancellation()
            guard provider.isReady else { throw MeetingModelResidencyError.unsupportedProvider }
            return prepared
        } catch {
            await prepared.cleanup()
            throw error
        }
    }

    func adoptIdleResources(_ resource: any MeetingIdlePreparedResource,
                            configuration: MeetingFinalProcessingConfiguration) async throws {
        try Task.checkCancellation()
        guard let resources = resource as? MeetingIdleParakeetNemotronResources else {
            throw MeetingModelResidencyError.unsupportedProvider
        }
        var artifact: MeetingNemotronModelArtifact?
        if configuration.speakerLabelsEnabled {
            let located = try self.modelLocator.locate()
            try Self.validateStreamingSelection(artifact: located, configuration: configuration)
            guard try self.modelLocator.recheck(located) == located else {
                throw MeetingNemotronModelReadinessError.artifactChanged(path: located.packageURL.path)
            }
            try await resources.speakerScope?.waitUntilReady()
            artifact = located
        }
        try Task.checkCancellation()
        try self.idleResources.adopt(resources, configuration: configuration, artifact: artifact)
        DebugLogger.shared.info("idle_preparation=adopted resources=streaming", source: "MeetingPCMRuntime")
    }

    /// Cold single-track mobile capture opens the graph without running inference.
    @discardableResult
    func prepareOwnerGraph() async -> MeetingPreparedStreamingRuntime.OwnerEncoder? {
        #if os(iOS) && arch(arm64)
        guard let selection = self.ownerGraphSelection, !Task.isCancelled else { return nil }
        let began = MeetingPCMRuntimeDiagnostics.begin(.voicePrepare)
        defer { MeetingPCMRuntimeDiagnostics.completed(.voicePrepare, since: began) }
        do {
            let graph = try await TranscriptionExecutor().runBlocking {
                try MeetingSpeakerVoiceEncoder.prepareGraph(directory: selection.directory, validateDefaultRoot: true, prime: false)
            }
            return graph.encoder
        } catch {
            // Verification revalidates and opens its own pinned input on demand.
            DebugLogger.shared.info("streaming_owner_graph=unavailable", source: "MeetingPCMRuntime")
        }
        #endif
        return nil
    }

    private func takeIdleResources() -> MeetingIdleParakeetNemotronResources? {
        self.idleResources.take()
    }

    static func validateStreamingSelection(artifact: MeetingNemotronModelArtifact,
                                          configuration: MeetingFinalProcessingConfiguration) throws {
        guard configuration.speakerLabelsEnabled, configuration.effectiveSpeakerProcessingMode == .streaming,
              artifact.compiledModelURL != nil, artifact.profile.isExperimental,
              artifact.profile.computePreference == .cpuOnly,
              artifact.profile.acceptsStreamingImplementationFingerprint(configuration.diarizationFingerprint) else {
            throw MeetingModelResidencyError.staleGrant
        }
    }

    private final nonisolated class StreamingOwnerEvidenceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: MeetingPreparedStreamingRuntime.OwnerEvidence?
        func set(_ value: MeetingPreparedStreamingRuntime.OwnerEvidence?) { self.lock.withLock { self.value = value } }
        func take() -> MeetingPreparedStreamingRuntime.OwnerEvidence? {
            self.lock.withLock { let value = self.value; self.value = nil; return value }
        }
    }

    /// Retain one prepared ASR scope through the established single-source API wrapper.
    func withPreparedStreamingPCM(
        trackID: MeetingAudioTrackID, attemptID: UUID,
        configuration: MeetingFinalProcessingConfiguration,
        onProgress: @escaping @Sendable (MeetingStreamingPCMObservation) async throws -> Void,
        body: @escaping @Sendable (any MeetingPreparedStreamingPCMProcessing) async throws -> Void
    ) async throws {
        try await self.withPreparedStreamingPCMTracks(trackIDs: [trackID], attemptID: attemptID,
            configuration: configuration, onProgress: { _, observation in try await onProgress(observation) },
            body: { sessions in
                guard let session = sessions[trackID] else { throw MeetingPCMInputError.unsupportedRuntime }
                try await body(session)
            })
    }

    /// One immutable attempt owns one prepared ASR scope and one speaker-weight scope.
    /// The bounded source set receives independent native speaker state and clocks.
    /// Shared native admission serializes inference without retaining it across PCM waits.
    func withPreparedStreamingPCMTracks(
        trackIDs: [MeetingAudioTrackID], attemptID: UUID,
        configuration: MeetingFinalProcessingConfiguration,
        onProgress: @escaping @Sendable (MeetingAudioTrackID, MeetingStreamingPCMObservation) async throws -> Void,
        body: @escaping @Sendable ([MeetingAudioTrackID: any MeetingPreparedStreamingPCMProcessing]) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard !trackIDs.isEmpty, trackIDs.count <= 2, Set(trackIDs).count == trackIDs.count else {
            throw MeetingPCMInputError.unsupportedRuntime
        }
        _ = try MeetingProviderOptions.resolve(configuration)
        // The preparation pin is required either way. It holds a speaker artifact exactly when
        // the attempt requests speaker labels.
        let artifact = try self.pcmIdentityState.pinnedArtifact(
            attemptID: attemptID, configuration: configuration.identityFingerprint)
        guard (artifact != nil) == configuration.speakerLabelsEnabled,
              configuration.effectiveSpeakerProcessingMode == .streaming else {
            throw MeetingModelResidencyError.staleGrant
        }
        if let artifact { try Self.validateStreamingSelection(artifact: artifact, configuration: configuration) }
        _ = try self.pcmIdentityState.begin(attemptID: attemptID)
        defer { self.pcmIdentityState.end() }
        let ownerEvidence = Dictionary(uniqueKeysWithValues: trackIDs.map { ($0, StreamingOwnerEvidenceBox()) })
        // The single-source path retains its established call ordering. Multiple source
        // adapters share only installed weights and this native admission, never cursors.
        let inferenceGate = trackIDs.count > 1 ? MeetingStreamingInferenceGate() : nil
        let profile = artifact?.profile
        let fingerprint = configuration.diarizationFingerprint
        let adaptiveOwnerEvidence = profile?.usesAdaptiveStreamingOwnerEvidence(
            implementationFingerprint: fingerprint) ?? false
        let ownerPolicy: MeetingOwnerVoiceVerifier.Policy = profile?.requiresFullStreamingOwnerEvidence(
            implementationFingerprint: fingerprint) == true ? .streamingV4
            : adaptiveOwnerEvidence ? .streamingV2 : .legacy
        let collectOwnerEvidence = self.ownerVoiceProfileSnapshot != nil
            && profile?.verifiesStreamingOwner(implementationFingerprint: fingerprint) == true
        let liveOwnerVerification = profile?.verifiesLiveStreamingOwner(implementationFingerprint: fingerprint) ?? false
        let preserveOwnerCadenceAtEOF = profile?.preservesStreamingOwnerCadenceAtEOF(
            implementationFingerprint: fingerprint) ?? false
        let preserveOwnerEvidenceOnInconclusiveRefresh = profile?.preservesStreamingOwnerEvidenceOnInconclusiveRefresh(
            implementationFingerprint: fingerprint) ?? false
        let allowShortOwnerAtEOF = trackIDs.count == 1 && profile?.allowsShortOwnerAtEOF(
            implementationFingerprint: fingerprint) == true
        let idleResources = self.takeIdleResources()
        do {
            try idleResources?.claim(configuration: configuration, artifact: artifact)
            _ = try await self.withPreparedASR(attemptID: attemptID, configuration: configuration,
                preparedProvider: idleResources?.asr) { asr in
                let sharedASR: any MeetingParakeetASRSession
                if let inferenceGate { sharedASR = MeetingSerializedParakeetASRSession(session: asr, gate: inferenceGate) }
                else { sharedASR = asr }
                let consume: @Sendable (any MeetingNemotronDiarizerFactory) async throws -> MeetingNemotronPhaseResult = { factory in
                    var sessions: [MeetingAudioTrackID: MeetingPreparedStreamingRuntime] = [:]
                    do {
                        #if os(iOS) && arch(arm64)
                        if trackIDs.count == 1, let idleResources, idleResources.shortPreparation != nil,
                           let native = factory as? Fast32NemotronDiarizerFactory {
                            native.useInitialLayout(idleResources.shortSlot)
                        }
                        #endif
                        for trackID in trackIDs {
                            let epoch = MeetingAnalysisEpochID(trackID: trackID, ordinal: 0)
                            guard let diarizer = try await factory.makeDiarizer(epoch: epoch)
                                as? any MeetingIncrementalNemotronDiarizerSession else {
                                throw MeetingPCMInputError.unsupportedRuntime
                            }
                            let session = MeetingPreparedStreamingRuntime(runtime: self, asr: sharedASR,
                                diarizer: MeetingDiarizerBesideRecognition.placed(diarizer, sharesInference: inferenceGate != nil),
                                trackID: trackID, attemptID: attemptID, configuration: configuration,
                                speakerNameFormat: self.pcmSpeakerNameFormat, collectOwnerEvidence: collectOwnerEvidence,
                                useAdaptiveOwnerEvidence: adaptiveOwnerEvidence,
                                verifyOwnerDuringCapture: liveOwnerVerification,
                                ownerVerificationPolicy: ownerPolicy,
                                preserveOwnerCadenceAtEOF: preserveOwnerCadenceAtEOF,
                                preserveOwnerEvidenceOnInconclusiveRefresh: preserveOwnerEvidenceOnInconclusiveRefresh,
                                allowShortOwnerAtEOF: allowShortOwnerAtEOF,
                                inferenceGate: inferenceGate, onProgress: { try await onProgress(trackID, $0) })
                            #if os(iOS) && arch(arm64)
                            // The idle claim may belong to a different enrollment. Consume
                            // or discard it once, before handing the session to its worker.
                            if let graph = idleResources?.takeOwnerGraph(for: allowShortOwnerAtEOF ? self.ownerGraphSelection : nil) {
                                session.prepareOwnerGraphIfNeeded { graph.encoder }
                            }
                            #endif
                            if idleResources == nil, allowShortOwnerAtEOF {
                                session.prepareOwnerGraphIfNeeded {
                                    #if os(iOS) && arch(arm64)
                                    return await self.prepareOwnerGraph()
                                    #else
                                    await self.prepareOwnerGraph()
                                    return nil
                                    #endif
                                }
                            }
                            sessions[trackID] = session
                        }
                        let prepared = sessions.mapValues { $0 as any MeetingPreparedStreamingPCMProcessing }
                        try await body(prepared)
                        try Task.checkCancellation()
                        // Validate every source before preserving any optional evidence. The
                        // body must have joined all commands, including an empty source's EOF.
                        for trackID in trackIDs { try sessions[trackID]?.requireFinished() }
                        if !liveOwnerVerification {
                            for trackID in trackIDs {
                                try ownerEvidence[trackID]?.set(sessions[trackID]?.ownerEvidence())
                            }
                        }
                    } catch {
                        for trackID in trackIDs { await sessions[trackID]?.cleanup() }
                        throw error
                    }
                    for trackID in trackIDs { await sessions[trackID]?.cleanup() }
                    return MeetingNemotronPhaseResult()
                }
                if let speakerScope = idleResources?.speakerScope {
                    _ = try await speakerScope.withFactory(consume)
                } else if let artifact {
                    _ = try await self.withNemotronDiarization(artifact: artifact, consume)
                } else {
                    _ = try await consume(MeetingSpeakerFreeDiarizerFactory())
                }
                return MeetingParakeetPhaseResult()
            }
            await idleResources?.cleanup()
            if idleResources != nil { DebugLogger.shared.info("idle_preparation=retired beforeOwnerVoice=true", source: "MeetingPCMRuntime") }
        } catch {
            await idleResources?.cleanup()
            throw error
        }
        // Both inference scopes and their native cleanup have joined. The box retains only
        // bounded admitted clips, so the additional encoder never co-resides with either model.
        try Task.checkCancellation()
        for trackID in trackIDs {
            if let evidence = ownerEvidence[trackID]?.take() {
                let profiles: [MeetingSpeakerVoiceProfile]
                do { profiles = try await self.speakerVoiceProfiles(samples: evidence.samples) }
                catch {
                    try Task.checkCancellation()
                    DebugLogger.shared.info("mode=streaming owner_verification=unavailable preservedAnonymousSpeech=true", source: "MeetingPCMRuntime")
                    continue
                }
                try Task.checkCancellation()
                let clipFrames = MeetingOwnerVoiceVerifier.clipFramesByToken(samples: evidence.samples, profiles: profiles)
                let confirmed = MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.ownerVoiceProfileSnapshot,
                    profiles: profiles, policy: ownerPolicy, clipFramesByToken: clipFrames,
                    diagnostics: MeetingPCMRuntimeDiagnostics.ownerVerificationObserver(samples: evidence.samples, profiles: profiles,
                        streaming: true, clipFramesByToken: clipFrames))
                DebugLogger.shared.info("mode=streaming owner_verification=completed profileCount=\(profiles.count) confirmedCount=\(confirmed.count)", source: "MeetingPCMRuntime")
                let identities = MeetingTranscriptAssembler.applyingLocalUserTokens(to: evidence.speakers,
                    attemptID: attemptID, tokens: confirmed)
                let value = evidence.observation
                try await onProgress(trackID, .init(batch: .init(segments: [], speakers: identities), activity: value.activity,
                    acceptedThroughSample: value.acceptedThroughSample, processedThroughSample: value.processedThroughSample,
                    retainedFromSample: value.retainedFromSample, isFinal: false))
                try Task.checkCancellation()
            }
        }
    }

    /// The strict privacy capture sink supplies bounded mono16k PCM directly. Each
    /// window uses the original residency scope, diarizer, prepared ASR and assembler;
    /// it never invokes a file materializer or writes an intermediate audio file.
    func recognizePCM(
        samples: [Float], offset: TimeInterval, trackID: UUID, attemptID: UUID,
        configuration: MeetingFinalProcessingConfiguration
    ) async throws -> MeetingPCMTranscriptBatch {
        try await self.recognizePCM(samples: samples, offset: offset, trackID: trackID,
                                    attemptID: attemptID, configuration: configuration, preview: nil)
    }

    func recognizePCM(
        samples: [Float], offset: TimeInterval, trackID: UUID, attemptID: UUID,
        configuration: MeetingFinalProcessingConfiguration,
        preview: (@Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?
    ) async throws -> MeetingPCMTranscriptBatch {
        guard !samples.isEmpty, samples.count <= 320_000, samples.allSatisfy(\.isFinite),
              offset.isFinite, offset >= 0, offset <= 31_536_000
        else {
            throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
        }
        _ = try MeetingProviderOptions.resolve(configuration)
        _ = try self.pcmIdentityState.pinnedArtifact(attemptID: attemptID, configuration: configuration.identityFingerprint)
        _ = try self.pcmIdentityState.begin(attemptID: attemptID)
        defer { self.pcmIdentityState.end() }
        // The pipeline owns the outer withMeetingModelResidency scope, just as it
        // does for file-backed epochs. Nested resource claims are not permitted.
        let pipelineID = DebugLogger.pipelineID
        let work = Task.detached(priority: .userInitiated) {
            try await DebugLogger.$pipelineID.withValue(pipelineID) {
                try await self.recognizePCMPhases(samples: samples, offset: offset, trackID: trackID,
                                                 attemptID: attemptID, configuration: configuration,
                                                 preview: preview)
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    var supportsProgressivePCMInput: Bool { true }

    /// One prepared provider consumes growing observations serially. Its final
    /// hypothesis is checkpointed without running speaker models during capture.
    func recognizePCM(
        window: MeetingPCMProgressiveWindow, offset: TimeInterval, trackID: UUID,
        attemptID: UUID, configuration: MeetingFinalProcessingConfiguration,
        preview: (@Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?
    ) async throws -> MeetingPCMTranscriptBatch {
        guard offset.isFinite, offset >= 0, offset <= 31_536_000 else {
            throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
        }
        _ = try MeetingProviderOptions.resolve(configuration)
        _ = try self.pcmIdentityState.pinnedArtifact(attemptID: attemptID, configuration: configuration.identityFingerprint)
        let permitsIntermediateObservations = try self.pcmIdentityState.begin(attemptID: attemptID)
        defer { self.pcmIdentityState.end() }
        let epoch = MeetingAnalysisEpochID(trackID: trackID, ordinal: Int((offset * 16_000).rounded()))
        let pipelineID = DebugLogger.pipelineID
        let work = Task.detached(priority: .userInitiated) {
            try await DebugLogger.$pipelineID.withValue(pipelineID) {
                let timing = MeetingPCMWindowComputeTiming()
                let phase = try await self.withPreparedASR(attemptID: attemptID, configuration: configuration) { session in
                    try await self.recognizeProgressivePCMPhase(session: session, window: window,
                        offset: offset, epoch: epoch, attemptID: attemptID, timing: timing,
                        permitsIntermediateObservations: permitsIntermediateObservations, preview: preview)

                }
                try Task.checkCancellation()
                guard phase.outputs.count == 1, let output = phase.outputs.first,
                      output.sampleCount == phase.boundedPCMSamples.count else {
                    throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
                }
                // withPreparedASR has joined and released its weights. Live canonical
                // checkpoints remain transcript-only; whole-recording speakers run after Stop.
                var batch = try await self.attributePCMSpeech(samples: phase.boundedPCMSamples, output: output,
                    epoch: epoch, offset: offset, attemptID: attemptID, configuration: configuration,
                    priorSpeakers: [])
                let physicalSampleCount = phase.boundedPCMSourceSampleCount ?? phase.boundedPCMSamples.count
                guard physicalSampleCount >= output.sampleCount, physicalSampleCount <= 320_000 else {
                    throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
                }
                if output.sampleCount < physicalSampleCount {
                    batch.isComplete = false
                    for index in batch.segments.indices { batch.segments[index].completeness = .incompleteTrack }
                }
                DebugLogger.shared.info("progressive_coverage offset=\(offset) coveredFrames=\(output.sampleCount) physicalFrames=\(physicalSampleCount) complete=\(batch.isComplete)", source: "MeetingPCMRuntime")
                let computeSeconds = timing.computeSeconds
                self.pcmIdentityState.recordCompute(
                    computeSeconds: computeSeconds,
                    audioSeconds: Double(physicalSampleCount) / 16_000
                )
                let computeMS = Int64(min(86_400, computeSeconds) * 1000)
                DebugLogger.shared.info("preview_headroom computeMS=\(computeMS) physicalFrames=\(physicalSampleCount) intermediate=\(permitsIntermediateObservations)", source: "MeetingPCMRuntime")
                return batch
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Shared bounded ASR loop. A prepared streaming adapter can consume each exact PCM
    /// delta on the same owned worker before ASR, without owning a second whole window.
    func recognizeProgressivePCMPhase(
        session: any MeetingParakeetASRSession, window: MeetingPCMProgressiveWindow,
        offset: TimeInterval, epoch: MeetingAnalysisEpochID, attemptID: UUID,
        timing: MeetingPCMWindowComputeTiming, permitsIntermediateObservations: Bool,
        preview: (@Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?,
        endOfRecording: (@Sendable (Int) async throws -> Void)? = nil,
        consumePCM: (@Sendable ([Float], Int) async throws -> Void)? = nil
    ) async throws -> MeetingParakeetPhaseResult {
        let maximumFrames = 320_000
        var samples: [Float] = []
        var output: MeetingParakeetEpochOutput?
        var latest: MeetingParakeetEpochOutput?
        var inferredSampleCount = 0
        var phrase = MeetingGrowingPhrase()
        var sealedSampleCount: Int?
        while true {
            let waitStarted = timing.beginExclusion()
            let next: MeetingPCMWindowUpdate?
            do {
                next = try await window.next()
                timing.endExclusion(since: waitStarted)
            } catch {
                timing.endExclusion(since: waitStarted)
                throw error
            }
            guard var update = next else { break }
            try Task.checkCancellation()
            guard update.totalFrames > 0, update.totalFrames <= maximumFrames,
                  update.totalFrames == samples.count + update.samples.count,
                  !update.samples.isEmpty || update.isFinal,
                  update.samples.allSatisfy(\.isFinite) else {
                throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
            }
            // The prior native inference has joined before this append.
            // Incoming deltas live in the consumer's charged queue meanwhile.
            let hasNewPCM = !update.samples.isEmpty
            if hasNewPCM, let consumePCM {
                try await consumePCM(update.samples, Int((offset * 16_000).rounded()) + samples.count)
                try Task.checkCancellation()
            }
            // Stop can deliver the last samples or just a marker after a complete preview.
            // A pause or a full phrase window alone never ends the source.
            if update.endsRecording, update.isFinal, let endOfRecording {
                try await endOfRecording(Int((offset * 16_000).rounded()) + update.totalFrames)
                try Task.checkCancellation()
            }
            if samples.isEmpty { samples = update.samples }
            else { samples.append(contentsOf: update.samples) }
            update.samples = []
            // A pause closes exactly this delivered prefix. Capture may have advanced
            // while its VAD evidence arrived; the transport transfers that untouched
            // suffix to the next window, preserving the immutable inference input.
            if !update.isFinal,
               await window.sealAtSpeechBoundaryIfConfident(totalFrames: update.totalFrames, offset: offset) {
                try Task.checkCancellation()
                MeetingTimelineTrace.shared?.record("asr_pause_endpoint", fields: [
                    "attemptID": attemptID.uuidString, "windowOrdinal": String(epoch.ordinal),
                    "sourceEndSample": String(Int((offset * 16_000).rounded()) + samples.count)])
                // The following empty final marker runs final ASR once, even below
                // the optional preview cadence or when headroom suppresses previews.
                continue
            }
            let sessionAllowsObservations = await session.allowsIntermediatePCMObservations()
            let phrasePolicy = await session.growingPhrasePolicy()
            try Task.checkCancellation()
            // Consume every delta regardless of optional observations. Lifecycle changes
            // cannot let an empty final marker reuse an older, shorter inferred prefix.
            // Subsecond PCM delivery serves VAD and the incremental diarizer. Buffered
            // providers re-decode a complete prefix, so do not repeat batch inference
            // on every such delivery. Final endpoints always bypass this cadence.
            let previewIsDue = !window.usesPauseEndpoint || samples.count - inferredSampleCount >= phrase.samplesBeforeNextPass(phrasePolicy)
            var draftAllowed: Bool {
                phrase.allowsDraft(
                    phrasePolicy,
                    endingRecording: update.endsRecording,
                    samples: samples,
                    isRead: MeetingLiveTextAudience.shared.isPresent()
                )
            }
            // Until a prefix can stand in for an empty final result, another pass can be the only backup.
            var alreadyAcceptedSpeech: Bool {
                output?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            // The last draft may have covered all of the speech, but it heard only the end of it.
            let shouldInfer = update.isFinal ? inferredSampleCount != samples.count || phrase.isDrafted
                : previewIsDue && MeetingPCMPreviewPacing.shouldInfer(
                    hasNewPCM: hasNewPCM,
                    isFinal: false,
                    permitsIntermediateObservations: permitsIntermediateObservations && sessionAllowsObservations)
            if shouldInfer {
                // Only one prefix can be recovered. Keep looking for sentence boundaries
                // while another pass at the measured cost fits before the window closes.
                if !update.isFinal, !draftAllowed, alreadyAcceptedSpeech,
                   phrase.lastPassSeconds >= Double(maximumFrames - samples.count) / 16_000,
                   phrase.deferScreenPass(at: samples.count) {
                    continue
                }
                let inferenceStarted = ProcessInfo.processInfo.systemUptime
                let inferenceID = UUID().uuidString
                var skippedNonSpeech = false
                var passCount = 0
                MeetingTimelineTrace.shared?.record("asr_request", fields: ["attemptID": attemptID.uuidString,
                    "windowOrdinal": String(epoch.ordinal), "inferenceID": inferenceID,
                    "sourceOffsetSample": String(Int((offset * 16_000).rounded())),
                    "sampleCount": String(samples.count), "sealed": String(update.isFinal)])
                let recognized: (result: ASRTranscriptionResult, words: [ASRWordTiming])
                var confidentlyNonSpeech = false
                if !alreadyAcceptedSpeech {
                    confidentlyNonSpeech = await window.confidentlyNonSpeech(start: offset, end: offset + Double(samples.count) / 16_000)
                }
                try Task.checkCancellation()
                if confidentlyNonSpeech {
                    // The same capture-owned VAD scores this complete physical interval.
                    // Speaker input above remains contiguous, and an empty result advances
                    // ASR coverage without inventing words or discarding an accepted prefix.
                    skippedNonSpeech = true
                    recognized = (ASRTranscriptionResult(text: "", confidence: 0), [])
                    DebugLogger.shared.info("progressive_nonspeech_skip offset=\(offset) frames=\(samples.count) sealed=\(update.isFinal)", source: "MeetingPCMRuntime")
                } else {
                    let draftStarted = timing.beginExclusion()
                    // Only the optional tail obeys the draft limit. A sentence join can still need its boundaries.
                    let wantsDraft = preview != nil && permitsIntermediateObservations && sessionAllowsObservations && draftAllowed
                    recognized = try await phrase.recognize(samples,
                        isFinal: update.isFinal,
                        policy: phrasePolicy,
                        wantsDraft: wantsDraft,
                        endsRecording: update.endsRecording,
                        now: { timing.computeSeconds },
                        draft: { draft in
                            guard let preview, !draft.words.isEmpty else { return }
                            try Task.checkCancellation()
                            try await preview(self.pcmSpeechObservation(output: .init(epochID: epoch, text: draft.result.text,
                                words: draft.words, sampleRate: 16_000, sampleCount: samples.count, spanSamples: []), epoch: epoch,
                                offset: offset, duration: Double(samples.count) / 16_000, attemptID: attemptID, isFinal: false,
                                endsRecording: update.endsRecording))
                        },
                        with: { input in
                            passCount += 1
                            return try await session.transcribeWithTimings(input)
                        })
                    // Drafts that rest in proportion to their own cost must not switch themselves off.
                    // A model that suddenly falls behind pays for them as at the calm pace.
                    if !update.isFinal, phrasePolicy.rest > 0, draftAllowed { timing.endExclusion(since: draftStarted) }
                }
                try Task.checkCancellation()
                inferredSampleCount = samples.count
                let observed = MeetingParakeetEpochOutput(
                    epochID: epoch,
                    text: recognized.result.text,
                    words: recognized.words,
                    segmentTimings: recognized.result.segmentTimings,
                    sampleRate: 16_000,
                    sampleCount: samples.count,
                    spanSamples: []
                )
                MeetingTimelineTrace.shared?.record(
                    "asr_hypothesis",
                    fields: [
                        "attemptID": attemptID.uuidString,
                        "windowOrdinal": String(epoch.ordinal),
                        "inferenceID": inferenceID,
                        "sourceOffsetSample": String(Int((offset * 16_000).rounded())),
                        "sampleCount": String(samples.count),
                        "sealed": String(update.isFinal),
                        "skippedConfidentNonSpeech": String(skippedNonSpeech),
                        "passes": String(passCount),
                        "wallMilliseconds": String((ProcessInfo.processInfo.systemUptime - inferenceStarted) * 1000),
                        "confidence": String(recognized.result.confidence),
                        "acceptedByPrefixPolicy": String(
                            !observed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || output == nil || output?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
                        ),
                    ],
                    text: observed.text,
                    words: observed.words.map { .init(text: $0.text, start: $0.start, end: $0.end) }
                )
                // An empty observation can be silence or a provider's rejected
                // hypothesis. Neither invalidates speech already accepted for
                // a shorter prefix. Keep its original coverage and timings.
                let hasSpeech = !observed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let mayBeSaved = update.isFinal || !phrase.isDrafted
                    && phrasePolicy.mayBeSaved(draftOf: samples.count, after: output?.sampleCount ?? 0)
                latest = observed
                if mayBeSaved, hasSpeech || output == nil || output?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                    output = observed
                }
                if let preview, hasSpeech || !mayBeSaved || output?.sampleCount == observed.sampleCount {
                    try await preview(self.pcmSpeechObservation(output: observed, epoch: epoch,
                        offset: offset, duration: Double(samples.count) / 16_000,
                        attemptID: attemptID, isFinal: update.isFinal, endsRecording: update.isFinal && update.endsRecording))
                }
                let updateMS = Int((ProcessInfo.processInfo.systemUptime - inferenceStarted) * 1_000)
                DebugLogger.shared.info("progressive_speech offset=\(offset) frames=\(samples.count) sealed=\(update.isFinal) "
                    + "heardFrom=\(phrase.heardFrom) passMS=\(Int(phrase.lastPassSeconds * 1_000)) passes=\(passCount) updateMS=\(updateMS)",
                    source: "MeetingPCMRuntime")
            }
            if update.isFinal {
                // The last draft already heard the whole phrase, so it is the last pass.
                if !shouldInfer, let latest, latest.sampleCount == samples.count, output == nil
                    || !latest.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { output = latest }
                // Only a rejected final leaves the accepted speech short of the window.
                // Charge recovery to this same window without feeding its PCM to speakers again.
                if let accepted = output, accepted.sampleCount < update.totalFrames,
                   let recovered = try await phrase.recoverPrefix(in: &samples,
                       after: accepted.sampleCount,
                       with: { prefix in
                           let began = timing.computeSeconds
                           defer {
                               let passMS = Int((timing.computeSeconds - began) * 1_000)
                               DebugLogger.shared.info("progressive_prefix_recovery offset=\(offset) frames=\(prefix.count) passMS=\(passMS)", source: "MeetingPCMRuntime")
                           }
                           return try await session.transcribeWithTimings(prefix)
                       }) {
                    output = MeetingParakeetEpochOutput(
                        epochID: epoch,
                        text: recovered.result.text,
                        words: recovered.words,
                        segmentTimings: recovered.result.segmentTimings,
                        sampleRate: 16_000,
                        sampleCount: samples.count,
                        spanSamples: []
                    )
                }
                // A final longer observation may reject its tail. Seal
                // the retained accepted prefix at its own sample count,
                // even when the final update brought additional PCM.
                if let output, let preview,
                   (!hasNewPCM && !shouldInfer) || output.sampleCount != update.totalFrames {
                    try await preview(self.pcmSpeechObservation(output: output, epoch: epoch,
                        offset: offset, duration: Double(output.sampleCount) / 16_000,
                        attemptID: attemptID, isFinal: true, endsRecording: update.endsRecording))
                }
                sealedSampleCount = update.totalFrames
                break
            }
        }
        guard let physicalSampleCount = sealedSampleCount, let output, output.sampleCount > 0, output.sampleCount <= samples.count else {
            throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
        }
        // Native inference has joined. Transfer only the same array's covered
        // prefix to attribution; the scalar records the consumed physical tail.
        samples.removeSubrange(output.sampleCount..<samples.count)
        MeetingTimelineTrace.shared?.record("asr_window_finalized", fields: ["attemptID": attemptID.uuidString,
            "windowOrdinal": String(epoch.ordinal), "sourceOffsetSample": String(Int((offset * 16_000).rounded())),
            "physicalSampleCount": String(physicalSampleCount), "acceptedSampleCount": String(output.sampleCount)],
            text: output.text, words: output.words.map { .init(text: $0.text, start: $0.start, end: $0.end) })
        return MeetingParakeetPhaseResult(outputs: [output], boundedPCMSamples: samples,
            boundedPCMSourceSampleCount: physicalSampleCount)
    }

    func pcmSpeechObservation(output: MeetingParakeetEpochOutput, epoch: MeetingAnalysisEpochID,
                                      offset: TimeInterval, duration: TimeInterval,
                                      attemptID: UUID, isFinal: Bool = true,
                                      endsRecording: Bool = false) throws -> MeetingPCMTranscriptBatch {
        let units = try MeetingParakeetNemotronBackend.pcmUnits(
            result: ASRTranscriptionResult(text: output.text, segmentTimings: output.segmentTimings),
            words: output.words, epoch: epoch, duration: duration, activity: [], identityTokens: [])
        var observation = try MeetingTranscriptAssembler(speakerNameFormat: self.pcmSpeakerNameFormat)
            .assemblePCMWindow(attemptID: attemptID, epoch: epoch, offset: offset, duration: duration,
                units: units, identityLinks: [], priorSpeakers: [])
        observation.isComplete = false
        observation.speechObservationIsFinal = isFinal
        observation.speechObservationEndsRecording = endsRecording
        observation.speechObservationIdentity = .init(attemptID: attemptID, epochID: epoch)
        observation.speechObservationHasNativeTiming = !units.isEmpty && (
            units.allSatisfy { $0.precision == .word }
                || !ASRSegmentTiming.validated(output.segmentTimings, text: output.text, duration: duration).isEmpty)
        for index in observation.segments.indices { observation.segments[index].status = .provisional }
        return observation
    }

    private func recognizePCMPhases(
        samples: [Float], offset: TimeInterval, trackID: UUID, attemptID: UUID,
        configuration: MeetingFinalProcessingConfiguration,
        preview: (@Sendable (MeetingPCMTranscriptBatch) async throws -> Void)?
    ) async throws -> MeetingPCMTranscriptBatch {
        try Task.checkCancellation()
        let duration = Double(samples.count) / 16_000
        let epoch = MeetingAnalysisEpochID(trackID: trackID, ordinal: Int((offset * 16_000).rounded()))
        // Strict capture needs speech before expensive attribution. The prepared ASR scope
        // has released its weights when it returns. Retain only this bounded text/timing output
        // and reuse it for the canonical assembly after the separate speaker phases.
        let phase = try await self.withPreparedASR(attemptID: attemptID, configuration: configuration) { session in
            let output = try await session.transcribeWithTimings(samples)
            return MeetingParakeetPhaseResult(outputs: [.init(epochID: epoch, text: output.result.text,
                                                              words: output.words, segmentTimings: output.result.segmentTimings,
                                                              sampleRate: 16_000,
                                                              sampleCount: samples.count, spanSamples: [])])
        }
        try Task.checkCancellation()
        guard phase.outputs.count == 1, let output = phase.outputs.first else {
            throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
        }
        if let preview {
            try Task.checkCancellation()
            try await preview(self.pcmSpeechObservation(output: output, epoch: epoch, offset: offset,
                duration: duration, attemptID: attemptID))
            try Task.checkCancellation()
        }
        return try await self.attributePCMSpeech(samples: samples, output: output, epoch: epoch,
            offset: offset, attemptID: attemptID, configuration: configuration,
            priorSpeakers: [])
    }

    func attributePCMSpeech(samples: [Float], output: MeetingParakeetEpochOutput,
                                   epoch: MeetingAnalysisEpochID, offset: TimeInterval, attemptID: UUID,
                                   configuration: MeetingFinalProcessingConfiguration,
                                   priorSpeakers: [MeetingSessionSpeaker]) async throws -> MeetingPCMTranscriptBatch {
        try Task.checkCancellation()
        let duration = Double(samples.count) / 16_000
        // Assemble the ASR-native words before assigning speakers. The caller either keeps
        // this transcript-only checkpoint or adds the continuous streaming epoch's evidence.
        guard !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return MeetingPCMTranscriptBatch(segments: [])
        }
        let units = try MeetingParakeetNemotronBackend.pcmUnits(
            result: ASRTranscriptionResult(text: output.text, segmentTimings: output.segmentTimings),
            words: output.words, epoch: epoch, duration: duration, activity: [], identityTokens: [],
            speakerAttributionPolicy: configuration.speakerAttributionPolicy ?? .standard)
        return try MeetingTranscriptAssembler(speakerNameFormat: self.pcmSpeakerNameFormat)
            .assemblePCMWindow(attemptID: attemptID, epoch: epoch, offset: offset,
                duration: duration, units: units, priorSpeakers: priorSpeakers,
                speakerAttributionPolicy: configuration.speakerAttributionPolicy)
    }

    func diarizePCMRecording(
        source: any MeetingPCMReplaySource, transcript: MeetingPCMTranscriptBatch,
        trackID: MeetingAudioTrackID, attemptID: UUID,
        configuration: MeetingFinalProcessingConfiguration
    ) async throws -> MeetingPCMTranscriptBatch {
        try Task.checkCancellation()
        guard configuration.speakerLabelsEnabled, !transcript.segments.isEmpty else { return transcript }
        guard source.totalSampleCount > 0 else { throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow }
        guard let artifact = try self.pcmIdentityState.pinnedArtifact(
            attemptID: attemptID, configuration: configuration.identityFingerprint) else {
            throw MeetingModelResidencyError.staleGrant
        }
        _ = try self.pcmIdentityState.begin(attemptID: attemptID)
        defer { self.pcmIdentityState.end() }
        let epoch = MeetingAnalysisEpochID(trackID: trackID, ordinal: 0)
        let pipelineID = DebugLogger.pipelineID
        let work = Task.detached(priority: .userInitiated) {
            try await DebugLogger.$pipelineID.withValue(pipelineID ?? attemptID.uuidString) {
                let recordingBegan = MeetingPCMRuntimeDiagnostics.begin(.recordingDiarize)
                var recordingSucceeded = false
                defer {
                    MeetingPCMRuntimeDiagnostics.completed(.recordingDiarize, since: recordingBegan,
                        samples: source.totalSampleCount, succeeded: recordingSucceeded)
                }
                let replaySource: any MeetingPCMReplaySource = MeetingPCMRuntimeDiagnostics.detailedProfilingEnabled
                    ? MeetingProfiledPCMReplaySource(wrapping: source) : source
                let phase = try await self.withNemotronDiarization(artifact: artifact) { factory in
                    let diarizer = try await factory.makeDiarizer(epoch: epoch)
                    let began = MeetingPCMRuntimeDiagnostics.begin(.diarize)
                    var succeeded = false
                    defer {
                        MeetingPCMRuntimeDiagnostics.completed(.diarize, since: began,
                            samples: source.totalSampleCount, succeeded: succeeded)
                    }
                    let segments = try await diarizer.diarize(source: replaySource)
                    let duration = Double(source.totalSampleCount) / 16_000
                    guard segments.allSatisfy({ (0..<8).contains($0.slotIndex)
                        && $0.start.isFinite && $0.end.isFinite && $0.start >= 0
                        && $0.end > $0.start && $0.end <= duration + 1e-6 }) else {
                        throw MeetingParakeetNemotronRuntimeError.invalidPCMWindow
                    }
                    succeeded = true
                    return MeetingNemotronPhaseResult(activity: segments.map {
                        .init(token: .init(analysisEpochID: epoch, label: "slot-\($0.slotIndex)"), start: $0.start, end: $0.end)
                    })
                }
                // Nemotron has joined and released its weights before the optional owner
                // encoder loads. Stable global slots already establish anonymous identities.
                try Task.checkCancellation()
                var confirmedOwner = Set<MeetingBackendSpeakerToken>()
                if self.ownerVoiceProfileSnapshot != nil {
                    let segments = phase.activity.compactMap { activity -> MeetingNemotronSpeakerSegment? in
                        guard let slot = Int(activity.token.label.dropFirst("slot-".count)) else { return nil }
                        return .init(slotIndex: slot, start: activity.start, end: activity.end)
                    }
                    // This entry point historically applies the legacy batch policy. Keep
                    // that behavior for saved recipes; a direct V4 streaming request must
                    // still carry the same full-clip eligibility as its live/retry route.
                    let fullOwnerEvidence = configuration.effectiveSpeakerProcessingMode == .streaming
                        && artifact.profile.requiresFullStreamingOwnerEvidence(
                            implementationFingerprint: configuration.diarizationFingerprint)
                    // Saved batch recipes retain their original read-failure behavior.
                    // V4 and later treat a strict optional identity reread failure as abstention.
                    let legacyExcerpts = fullOwnerEvidence ? []
                        : try await MeetingSpeakerVoiceSamples.collect(epoch: epoch, source: source, segments: segments)
                    do {
                        let excerpts = fullOwnerEvidence
                            ? try await MeetingSpeakerVoiceSamples.collectFirstAndLatest(epoch: epoch, source: source,
                                segments: segments, requireSuccessfulRead: true)
                            : legacyExcerpts
                        let profiles = try await self.speakerVoiceProfiles(samples: excerpts)
                        let clipFrames = MeetingOwnerVoiceVerifier.clipFramesByToken(samples: excerpts, profiles: profiles)
                        let complete = !fullOwnerEvidence || MeetingOwnerVoiceVerifier.hasCompleteEncoderResults(
                            samples: excerpts, profiles: profiles)
                        let ownerPolicy: MeetingOwnerVoiceVerifier.Policy = fullOwnerEvidence ? .streamingV4 : .legacy
                        let singleVoice = fullOwnerEvidence && artifact.profile.allowsShortOwnerAtEOF(
                            implementationFingerprint: configuration.diarizationFingerprint)
                            && Set(segments.lazy.map(\.slotIndex)).count == 1
                        confirmedOwner = complete ? MeetingOwnerVoiceVerifier.confirmedTokens(owner: self.ownerVoiceProfileSnapshot, profiles: profiles,
                            policy: singleVoice ? ownerPolicy.forSingleVoiceAtEOF(excerpts) : ownerPolicy, clipFramesByToken: clipFrames,
                            diagnostics: MeetingPCMRuntimeDiagnostics.ownerVerificationObserver(samples: excerpts, profiles: profiles,
                                streaming: false, clipFramesByToken: clipFrames)) : []
                    } catch { try Task.checkCancellation() }
                }
                try Task.checkCancellation()
                let attributionBegan = MeetingPCMRuntimeDiagnostics.beginDetailed(.wordAttribution)
                var attributionSucceeded = false
                defer {
                    MeetingPCMRuntimeDiagnostics.completedDetailed(.wordAttribution, since: attributionBegan,
                        samples: transcript.segments.count, succeeded: attributionSucceeded)
                }
                let batch = try MeetingPCMRecordingAttribution.assemble(transcript: transcript,
                    activity: phase.activity, epoch: epoch, attemptID: attemptID,
                    duration: Double(source.totalSampleCount) / 16_000,
                    speakerNameFormat: self.pcmSpeakerNameFormat, confirmedLocalUserTokens: confirmedOwner,
                    speakerAttributionPolicy: configuration.speakerAttributionPolicy)
                try Task.checkCancellation()
                attributionSucceeded = true
                recordingSucceeded = true
                return batch
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Scoped local encoder. Streaming V3 invokes it serially inside the existing owned
    /// model grant; earlier recipes invoke it after ASR and Nemotron residency ends.
    /// Only short, admitted single-speaker excerpts reach this local model; no audio is uploaded.
    func speakerVoiceProfiles(samples: [MeetingSpeakerVoiceSamples]) async throws -> [MeetingSpeakerVoiceProfile] {
        let result = try await self.speakerVoiceProfiles(samples: samples, bound: nil)
        guard case let .measured(profiles) = result else { return [] }
        return profiles
    }

    func speakerVoiceProfiles(samples: [MeetingSpeakerVoiceSamples], bound: MeetingOwnerVoiceVerifier.SingleVoiceBound?)
        async throws -> MeetingOwnerVoiceVerifier.Encoding {
        try Task.checkCancellation()
        // Anonymous profiles never load an encoder absent from their resource plan.
        guard self.ownerVoiceVerificationEnabled, !samples.isEmpty else { return .measured([]) }
        let began = MeetingPCMRuntimeDiagnostics.begin(.voice)
        defer { MeetingPCMRuntimeDiagnostics.completed(.voice, since: began, samples: samples.count) }
        return try MeetingSpeakerVoiceEncoder.encode(
            samples: samples,
            directory: self.voiceModelDirectory,
            validateDefaultRoot: self.usesDefaultVoiceModelDirectory,
            bound: bound
        )
    }

    func withNemotronDiarization(
        artifact: MeetingNemotronModelArtifact,
        _ body: @escaping @Sendable (any MeetingNemotronDiarizerFactory) async throws -> MeetingNemotronPhaseResult
    ) async throws -> MeetingNemotronPhaseResult {
        #if arch(arm64)
        // Recheck at open time: the artifact located at plan/readiness time is validated again
        // before CoreML touches it (plan §5).
        let locator = self.modelLocator
        let compiledURL = try await self.compiledNemotron.compiledModel(for: artifact) { try locator.recheck($0) }
        if artifact.compiledModelURL != nil {
            // Keep the existing attempt/phase owner, ASR sequencing and per-track factory contract.
            // The validated artifact profile fixes its compute policy. The existing default
            // prefers ANE when available; explicitly selected evaluated FP16 profiles use CPU.
            // CoreML errors remain errors; this route never substitutes legacy weights.
            let configuration = MLModelConfiguration()
            configuration.computeUnits = artifact.profile.computePreference == .cpuOnly ? .cpuOnly
                : MeetingFast32ComputePolicy.preferredUnits
            let computeName = configuration.computeUnits == .cpuOnly ? "cpuOnly"
                : configuration.computeUnits == .cpuAndNeuralEngine ? "cpuAndNeuralEngine" : "cpuAndGPU"
            DebugLogger.shared.log("[meeting/pcm] model=\(artifact.profile.rawValue) computeUnits=\(computeName)", source: "MeetingPCMRuntime")
            let loadBegan = MeetingPCMRuntimeDiagnostics.begin(.load)
            let model = try MLModel(contentsOf: compiledURL, configuration: configuration)
            try Task.checkCancellation()
            let silence = try MeetingModelInstaller.validatedSilenceEmbedding(
                at: MeetingModelInstaller.silenceEmbeddingURL(besides: artifact.packageURL))
            let projection: [Float]?
            if let fileName = artifact.profile.projectionFileName {
                let projectionData = try Data(contentsOf: artifact.packageURL.appendingPathComponent(fileName))
                guard projectionData.count == 1024 * 512 * MemoryLayout<Float>.size else { throw MeetingModelInstaller.InstallError.wrongPackage }
                projection = projectionData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            } else { projection = nil }
            guard let config = Nemotron3Config.preset(named: artifact.profile.presetName) else {
                throw MeetingNemotronModelReadinessError.invalidModelPackage(reason: "runtimePresetMissing")
            }
            let models = try Nemotron3Models(config: config, model: model, silenceEmbedding: silence, preEncodeProjection: projection)
            MeetingPCMRuntimeDiagnostics.completed(.load, since: loadBegan, sourceBytes: artifact.totalByteCount)
            // Keep chunk JSON and outer phase rows on the same existing serial log
            // queue. AppLogger's separate stderr writer can split JSON inside XCTest.
            let factory = Fast32NemotronDiarizerFactory(config: config, models: models, profileLogSink: {
                DebugLogger.shared.log($0, source: "Nemotron3Diarizer")
            })
            defer { factory.cleanup() }
            try Task.checkCancellation()
            return try await body(factory)
        }
        // The checkpoint's trained cache settings: one silence frame per speaker, filled with its
        // learned silence embedding. Anything else splits one voice across several slots.
        let config = try SortformerConfig.nemotron(
            spkcacheUpdatePeriod: 300,
            spkcacheSilFramesPerSpk: 1,
            predScoreThreshold: 0.25,
            learnedSilenceEmbedding: MeetingModelInstaller.validatedSilenceEmbedding(
                at: MeetingModelInstaller.silenceEmbeddingURL(besides: artifact.packageURL)
            )
        )
        let mlConfiguration = MLModelConfiguration()
        #if os(iOS)
        mlConfiguration.computeUnits = .cpuOnly
        #else
        mlConfiguration.computeUnits = .cpuAndGPU
        #endif
        let loadBegan = MeetingPCMRuntimeDiagnostics.begin(.load)
        let models = try await SortformerModels.load(
            config: config,
            mainModelPath: compiledURL,
            configuration: mlConfiguration
        )
        MeetingPCMRuntimeDiagnostics.completed(.load, since: loadBegan, sourceBytes: artifact.totalByteCount)
        let factory = NemotronDiarizerFactory(config: config, models: models)
        do {
            let result = try await body(factory)
            factory.cleanup()
            return result
        } catch {
            factory.cleanup()
            throw error
        }
        #else
        throw MeetingParakeetNemotronRuntimeError.unsupportedArchitecture
        #endif
    }

    func withPreparedASR(
        attemptID: UUID,
        configuration: MeetingFinalProcessingConfiguration,
        body: @escaping @Sendable (any MeetingParakeetASRSession) async throws -> MeetingParakeetPhaseResult
    ) async throws -> MeetingParakeetPhaseResult {
        try await self.withPreparedASR(attemptID: attemptID, configuration: configuration,
            preparedProvider: nil, body: body)
    }

    private func withPreparedASR(
        attemptID: UUID,
        configuration: MeetingFinalProcessingConfiguration,
        preparedProvider: MeetingASRPreparedProvider?,
        body: @escaping @Sendable (any MeetingParakeetASRSession) async throws -> MeetingParakeetPhaseResult
    ) async throws -> MeetingParakeetPhaseResult {
        let asrService = await self.asrServiceProvider()
        let began = MeetingPCMRuntimeDiagnostics.begin(.asrPrepare)
        return try await asrService.withPreparedMeetingASR(
            attemptID: attemptID,
            configuration: configuration,
            preparedProvider: preparedProvider
        ) { provider in
            MeetingPCMRuntimeDiagnostics.completed(.asrPrepare, since: began)
            let session = PreparedParakeetASRSession(asrService: asrService, provider: provider, modelID: configuration.asrModel)
            // ASRService runs this scope body on the main actor; the attempt's epoch loop
            // (materialization + model calls) must not live there. Cancellation of the scope
            // cancels this bridging await, which cancels the detached body.
            let pipelineID = DebugLogger.pipelineID
            let work = Task.detached(priority: .userInitiated) {
                try await DebugLogger.$pipelineID.withValue(pipelineID) { try await body(session) }
            }
            return try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
        }
    }
}

/// Metadata-only diagnostic adapter. The existing replay protocol still owns bounded reads,
/// validation and cancellation; the wrapped source retains all audio/cache ownership.
private nonisolated struct MeetingProfiledPCMReplaySource: MeetingPCMReplaySource {
    let wrapping: any MeetingPCMReplaySource
    var totalSampleCount: Int {
        self.wrapping.totalSampleCount
    }

    func readSamples(in range: Range<Int>) async throws -> [Float] {
        let began = MeetingPCMRuntimeDiagnostics.begin(.replayRead)
        var succeeded = false
        defer {
            MeetingPCMRuntimeDiagnostics.completed(.replayRead, since: began, samples: range.count,
                succeeded: succeeded, sourceOffset: range.lowerBound)
        }
        let samples = try await wrapping.readSamples(in: range)
        succeeded = true
        return samples
    }
}
