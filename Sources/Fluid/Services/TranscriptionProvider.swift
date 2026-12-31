import Foundation

nonisolated enum ModelPreparationPhase: Equatable {
    case preparingDownload
    case downloading
    case optimizing
    case loading
}

nonisolated struct ModelPreparationProgress: Equatable {
    let phase: ModelPreparationPhase
    let fractionCompleted: Double?

    init(phase: ModelPreparationPhase, fractionCompleted: Double? = nil) {
        self.phase = phase
        self.fractionCompleted = fractionCompleted.map { max(0.0, min(1.0, $0)) }
    }

    static let preparingDownload = ModelPreparationProgress(phase: .preparingDownload)
    static let optimizing = ModelPreparationProgress(phase: .optimizing)
    static let loading = ModelPreparationProgress(phase: .loading)

    static func downloading(_ fractionCompleted: Double) -> ModelPreparationProgress {
        ModelPreparationProgress(phase: .downloading, fractionCompleted: fractionCompleted)
    }
}

/// Bridges provider callbacks into dependencies whose progress handlers are `@Sendable`.
/// The callback is immutable; callers remain responsible for hopping to their UI actor.
final nonisolated class ModelPreparationProgressRelay: @unchecked Sendable {
    private static let minimumDeliveryInterval: TimeInterval = 0.1

    private let handler: ((ModelPreparationProgress) -> Void)?
    private let lock = NSLock()
    private var lastPhase: ModelPreparationPhase?
    private var lastDeliveredPercentage: Int?
    private var lastDeliveryTime: TimeInterval = 0
    private var pendingProgress: ModelPreparationProgress?
    private var deliveryScheduled = false

    init(_ handler: ((ModelPreparationProgress) -> Void)?) {
        self.handler = handler
    }

    func report(_ progress: ModelPreparationProgress) {
        let now = ProcessInfo.processInfo.systemUptime
        let delivery = self.lock.withLock { () -> (immediate: Bool, delay: TimeInterval?) in
            if progress.phase != self.lastPhase {
                self.lastPhase = progress.phase
                self.pendingProgress = nil
                self.lastDeliveredPercentage = nil
                self.lastDeliveryTime = now
                return (true, nil)
            }

            // Within a step, only a changed percent goes out: downloads always count, other steps when they report one.
            guard progress.phase == .downloading || progress.fractionCompleted != nil else { return (false, nil) }

            let percentage = Int((progress.fractionCompleted ?? 0) * 100)
            guard percentage != self.lastDeliveredPercentage else { return (false, nil) }

            let elapsed = now - self.lastDeliveryTime
            if elapsed >= Self.minimumDeliveryInterval {
                self.pendingProgress = nil
                self.lastDeliveredPercentage = percentage
                self.lastDeliveryTime = now
                return (true, nil)
            }

            self.pendingProgress = progress
            guard !self.deliveryScheduled else { return (false, nil) }
            self.deliveryScheduled = true
            return (false, Self.minimumDeliveryInterval - elapsed)
        }

        if delivery.immediate {
            self.handler?(progress)
        } else if let delay = delivery.delay {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flushPendingProgress()
            }
        }
    }

    private func flushPendingProgress() {
        let progress = self.lock.withLock { () -> ModelPreparationProgress? in
            self.deliveryScheduled = false
            guard let progress = self.pendingProgress,
                  progress.phase == self.lastPhase
            else {
                self.pendingProgress = nil
                return nil
            }

            self.pendingProgress = nil
            self.lastDeliveredPercentage = Int((progress.fractionCompleted ?? 0) * 100)
            self.lastDeliveryTime = ProcessInfo.processInfo.systemUptime
            return progress
        }
        if let progress {
            self.handler?(progress)
        }
    }
}

// MARK: - Transcription Result

/// Unified result type for ASR transcription across all providers
/// Named ASRTranscriptionResult to avoid conflict with MeetingTranscriptionService.TranscriptionResult
nonisolated struct ASRTranscriptionResult {
    let text: String
    let confidence: Float
    /// Optional calibrated endpoint evidence from providers that actually expose an EOU head.
    let endOfUtteranceProbability: Float?
    /// FluidAudio's own Parakeet processing time. This excludes FluidVoice
    /// executor queueing, provider setup, and post-transcription work.
    let parakeetProcessingDurationMilliseconds: Int?
    let pronunciationEnrollment: PronunciationEnrollmentCapture?
    let dictionaryLearningAlignment: DictionaryLearningAlignment?
    /// Native utterance intervals, when a provider cannot supply word alignment.
    /// These retain coarser timing precision and must never be presented as word times.
    let segmentTimings: [ASRSegmentTiming]
    /// Pichi: when the model heard the words of its own text, also where that text was corrected afterwards. They find a
    /// place in the sound. A meeting needs words that are its text, and asks `transcribeWithWordTimings` for them.
    let wordTimings: [ASRWordTiming]

    init(
        text: String,
        confidence: Float = 1.0,
        endOfUtteranceProbability: Float? = nil,
        parakeetProcessingDurationMilliseconds: Int? = nil,
        pronunciationEnrollment: PronunciationEnrollmentCapture? = nil,
        dictionaryLearningAlignment: DictionaryLearningAlignment? = nil,
        segmentTimings: [ASRSegmentTiming] = [],
        wordTimings: [ASRWordTiming] = []
    ) {
        self.text = text
        self.confidence = confidence
        self.endOfUtteranceProbability = endOfUtteranceProbability
        self.parakeetProcessingDurationMilliseconds = parakeetProcessingDurationMilliseconds
        self.pronunciationEnrollment = pronunciationEnrollment
        self.dictionaryLearningAlignment = dictionaryLearningAlignment
        self.segmentTimings = segmentTimings
        self.wordTimings = wordTimings
    }
}

nonisolated struct ASRWordTiming: Codable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval
    let timingProvenance: ASRWordTimingProvenance?

    init(text: String, start: TimeInterval, end: TimeInterval,
         timingProvenance: ASRWordTimingProvenance? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.timingProvenance = timingProvenance
    }
}

// MARK: - Transcription Provider Protocol

/// Protocol that abstracts speech-to-text transcription.
/// Implementations can use different backends (FluidAudio, transcribe.cpp, etc.)
protocol TranscriptionProvider {
    /// Display name of the provider
    var name: String { get }

    /// Whether this provider is available on the current system
    var isAvailable: Bool { get }

    /// Whether models are downloaded and ready
    var isReady: Bool { get }

    /// Non-nil only for a prepared, on-device pronunciation encoder.
    /// History learning must not send retained recordings to an unsupported service.
    var pronunciationProfileModelKey: String? { get }

    /// Current prepared execution policy, or nil when the provider does not report it.
    var executionStatus: TranscriptionExecutionStatus? { get }

    /// Keep preview starts on the capture clock when the admitted backend can sustain it.
    @MainActor var usesFixedPreviewCadence: Bool { get }

    /// Download/prepare models for transcription.
    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws

    /// Freeze provider-owned transcription options before the admitted operation first suspends.
    /// The caller retains this same provider until all streaming/final work has joined.
    /// Admission is atomic: on failure the provider releases any partially acquired options.
    @MainActor func beginAdmittedTranscription(leaseID: UUID) throws

    /// Release only the matching operation's immutable private options after its work joins.
    @MainActor func endAdmittedTranscription(leaseID: UUID) async

    /// End a preview stream that no final pass followed, as after a silent recording. The next one starts its own.
    func cancelStreamingSession() async

    /// Transcribe audio samples
    /// - Parameter samples: 16kHz mono PCM float samples
    /// - Returns: Transcription result with text and confidence
    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult

    /// Transcribe audio for live streaming updates.
    /// Providers can use faster/lighter paths than final transcription when needed.
    func transcribeStreaming(_ samples: [Float]) async throws -> ASRTranscriptionResult

    /// Transcribe audio for final output when recording stops.
    /// Providers can use higher-quality passes (e.g., vocabulary rescoring) here.
    func transcribeFinal(_ samples: [Float]) async throws -> ASRTranscriptionResult

    /// Transcribe audio captured while training dictionary replacements.
    /// Providers can bypass final-output transforms that would distort the saved phrase.
    func transcribeDictionaryTraining(_ samples: [Float]) async throws -> ASRTranscriptionResult
    func transcribeDictionaryTraining(_ samples: [Float], capturePronunciation: Bool) async throws -> ASRTranscriptionResult

    /// Validate the provider's own acoustic representation before the shared wizard
    /// commits it. Counting recordings alone does not establish a usable template.
    func validateDictionaryPronunciations(_ captures: [PronunciationEnrollmentCapture]) async throws -> Bool

    /// Extract a pronunciation example from the immutable source occurrence, when compatible.
    /// Providers own feature-format and artifact validation; nil leaves legacy extraction available.
    func originalAudioEnrollment(_ evidence: DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture?

    /// Meeting word alignment only; dictation never calls the method this gates.
    var supportsWordTimings: Bool { get }

    func transcribeWithWordTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming])

    /// Whether this provider prefers to handle long-form file transcription itself.
    /// This is useful when the backend already has model-native long-audio chunking/reassembly.
    var prefersNativeFileTranscription: Bool { get }

    /// Transcribe a complete audio/video file.
    /// Providers that do not implement this can rely on MeetingTranscriptionService fallback chunking.
    func transcribeFile(at fileURL: URL) async throws -> ASRTranscriptionResult

    /// Check if models exist on disk (without loading them)
    func modelsExistOnDisk() -> Bool

    /// Release owned runtime allocations after pending work has drained, without deleting weights.
    /// The caller awaits this hook before discarding its provider references or loading a successor.
    func releaseResidency() async

    /// Install a supported local model folder. Implementations validate and atomically publish
    /// artifacts; cancellation must join any file operation before returning.
    func importModel(from directory: URL) async throws

    /// Restore the registered download source after an explicit local import, retaining weights.
    /// Callers use the same maintenance admission and joined cleanup as folder import.
    func restoreDefaultModelSource() async throws

    /// Clear cached models
    func clearCache() async throws

    /// Whether cancellation should discard an incomplete app-managed model cache.
    var shouldClearCacheAfterCancellation: Bool { get }

    /// Whether live and final transcription execute heavy GPU/Metal compute that would contend
    /// with concurrent local LLM Metal work (prewarm, live partial prefill, stop wake).
    var usesGPUDuringTranscription: Bool { get }

    /// Whether a cancelled transcription returns after the current short piece of sound, not after the whole file.
    var stopsPromptlyWhenCancelled: Bool { get }
}

/// Optional capability for providers that maintain an incremental streaming session
/// and can accept newly captured PCM deltas instead of full recording prefixes.
protocol IncrementalStreamingPreviewProvider: TranscriptionProvider {
    func incrementalPreviewDeltaStart(totalSampleCount: Int) -> Int?
    func transcribeStreamingDelta(_ newSamples: [Float], totalSampleCount: Int) async throws -> ASRTranscriptionResult
}

/// Default implementation for optional methods
extension TranscriptionProvider {
    func modelsExistOnDisk() -> Bool {
        return false
    }

    func clearCache() async throws {}
    var shouldClearCacheAfterCancellation: Bool {
        true
    }

    var usesGPUDuringTranscription: Bool {
        false
    }

    var prefersNativeFileTranscription: Bool {
        false
    }

    var stopsPromptlyWhenCancelled: Bool {
        true
    }

    var supportsWordTimings: Bool {
        false
    }

    func transcribeWithWordTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        try (await self.transcribe(samples), [])
    }

    func transcribeStreaming(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        try await self.transcribe(samples)
    }

    func transcribeFinal(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        try await self.transcribe(samples)
    }

    func transcribeDictionaryTraining(_ samples: [Float], capturePronunciation: Bool) async throws -> ASRTranscriptionResult {
        try await self.transcribeDictionaryTraining(samples)
    }

    func transcribeDictionaryTraining(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        try await self.transcribeFinal(samples)
    }

    func transcribeFile(at fileURL: URL) async throws -> ASRTranscriptionResult {
        throw NSError(
            domain: "TranscriptionProvider",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "\(self.name) does not implement native file transcription."]
        )
    }
}

// MARK: - Architecture Detection

/// Utility to detect the current CPU architecture
enum CPUArchitecture {
    case applesilicon
    case intel

    static var current: CPUArchitecture {
        #if arch(arm64)
        return .applesilicon
        #else
        return .intel
        #endif
    }

    static var isAppleSilicon: Bool {
        current == .applesilicon
    }

    static var isIntel: Bool {
        current == .intel
    }
}
