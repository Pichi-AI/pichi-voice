import Foundation

/// A bounded recording and fixed verdict shared by the staged installer and its tests.
/// This runs only for newly downloaded compact weights, never for a healthy installed copy.
nonisolated enum CompactSpeechModelRuntimeCheck {
    static let words = ["quick", "brown", "fox", "jumps", "over", "lazy", "dog", "near", "quiet"]
    static let maximumSamples = 240_000

    enum Failure: LocalizedError, Equatable {
        case missingRecording
        case invalidRecording
        case incorrectTranscript
        case timedOut

        var errorDescription: String? {
            switch self {
            case .missingRecording, .invalidRecording:
                "The app's voice model verification recording is unavailable. Your previous model was kept."
            case .incorrectTranscript:
                "The updated voice model failed its test sentence. Your previous model was kept."
            case .timedOut:
                "The updated voice model took too long to verify. Your previous model was kept."
            }
        }
    }

    static var recordingURL: URL? {
        #if SWIFT_PACKAGE
        Bundle.module.url(forResource: "speech-model-check", withExtension: "pcm")
        #else
        Bundle(for: FluidAudioProvider.self).url(forResource: "speech-model-check", withExtension: "pcm")
        #endif
    }

    static func samples() throws -> [Float] {
        guard let url = self.recordingURL else { throw Failure.missingRecording }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        // A damaged resource cannot allocate an unbounded audio buffer.
        let data = try file.read(upToCount: self.maximumSamples * 2 + 1) ?? Data()
        return try self.decode(data)
    }

    static func decode(_ data: Data) throws -> [Float] {
        guard data.count >= 32_000, data.count <= self.maximumSamples * 2,
              data.count.isMultiple(of: 2)
        else { throw Failure.invalidRecording }
        // Byte decoding also works for unaligned Data slices; no Int16 pointer assumptions.
        return data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 2).map { offset in
                let bits = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
                return Float(Int16(bitPattern: bits)) / 32_768
            }
        }
    }

    static func accepts(_ text: String) -> Bool {
        let heard = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        return self.words.filter(heard.contains).count * 2 >= self.words.count
    }

    /// Requests cancellation at the deadline, then joins the work before returning.
    /// Core ML's in-flight native prediction is cooperative, not forcibly preemptible.
    static func withDeadline(
        _ timeout: Duration = .seconds(240),
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw Failure.timedOut
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
        try Task.checkCancellation()
    }

    #if arch(arm64)
    /// Validate unpublished files. A missing app resource is not evidence that a release is bad.
    static func validateStagedWeights(
        at directory: URL,
        descriptor: ParakeetSpeechModelCatalog.Descriptor
    ) async throws {
        let samples = try self.samples()
        do {
            try await self.withDeadline {
                let stagedModels = try await LocalParakeetModelLoader.load(
                    from: directory,
                    version: descriptor.asrModelVersion,
                    archiveSHA256: descriptor.archiveSHA256
                )
                let manager = AsrManager(config: ASRConfig.default)
                do {
                    try await manager.initialize(models: stagedModels)
                    try Task.checkCancellation()
                    // An isolated manager never receives custom vocabulary or dictionary boosting.
                    let result = try await manager.transcribe(samples, source: .microphone)
                    try Task.checkCancellation()
                    guard self.accepts(result.text) else { throw Failure.incorrectTranscript }
                    await manager.cleanup()
                } catch {
                    await manager.cleanup()
                    throw error
                }
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let manifestSHA256 = descriptor.manifestSHA256 {
                await CompactSpeechModelReleaseCatalog.shared.reject(manifestSHA256: manifestSHA256)
            }
            throw error
        }
    }
    #endif
}

/// Rejection of a meeting ASR configuration outside the fixed supported policy.
nonisolated enum MeetingProviderOptionsError: LocalizedError, Equatable {
    case unsupportedASRModel(String)
    case unsupportedLanguageCode(String)
    case unsupportedFeature(String)
    case unsupportedArchitecture

    var errorDescription: String? {
        switch self {
        case let .unsupportedASRModel(model):
            return AppLocalization.format("The meeting backend cannot use the requested speech model (%@).", String(describing: model))
        case let .unsupportedLanguageCode(language):
            return AppLocalization.format("The selected speech model does not support meeting language %@. Choose a compatible model or change the meeting language.", String(describing: language))
        case let .unsupportedFeature(feature):
            return AppLocalization.format("Meeting transcription does not support %@.", String(describing: feature))
        case .unsupportedArchitecture:
            return AppBrand.text("The selected meeting model requires Apple Silicon.")
        }
    }
}

/// Immutable provider options for the meeting post-processing path. The compiled provider
/// registrations and Parakeet descriptors own supported languages, without coercing providers.
/// Unsupported model/language combinations and enhancement features are rejected.
nonisolated struct MeetingProviderOptions: Equatable {
    static let supportedModels: Set<SettingsStore.SpeechModel> = [
        .parakeetTDTv2, .parakeetTDT, .fluidParakeetPro,
    ]

    /// Choose once before freezing the processing request. An empty installation starts
    /// Pro's normal download; an existing v3 installation can transcribe offline.
    static func defaultModel(installedModelIDs: Set<String>) -> SettingsStore.SpeechModel {
        if installedModelIDs.contains(SettingsStore.SpeechModel.fluidParakeetPro.rawValue) { return .fluidParakeetPro }
        if installedModelIDs.contains(SettingsStore.SpeechModel.parakeetTDT.rawValue) { return .parakeetTDT }
        return .fluidParakeetPro
    }

    static func preferredModel(
        for languageCode: String,
        selected: SettingsStore.SpeechModel?
    ) -> SettingsStore.SpeechModel {
        if let selected, self.supportedModels.contains(selected),
           ParakeetSpeechModelCatalog.descriptor(forModelID: selected.rawValue)?.supportedLanguageCodes.contains(languageCode) == true
        { return selected }
        return .fluidParakeetPro
    }

    let model: SettingsStore.SpeechModel
    let vocabularyBoostingEnabled: Bool
    let pronunciationMatchingEnabled: Bool
    let customDictionaryRewritingEnabled: Bool
    let experimentalUnifiedFinalEnabled: Bool

    static func resolve(
        _ configuration: MeetingFinalProcessingConfiguration
    ) throws -> MeetingProviderOptions {
        guard let model = SettingsStore.SpeechModel(rawValue: configuration.asrModel),
              self.supportedModels.contains(model)
                || PichiMeetingProviderFactory.registeredLanguageCodes(for: configuration.asrModel) != nil
        else {
            throw MeetingProviderOptionsError.unsupportedASRModel(configuration.asrModel)
        }
        let languageSupported = PichiMeetingProviderFactory.registeredLanguageCodes(for: configuration.asrModel)
            .map { $0.contains(configuration.languageCode) }
            ?? (ParakeetSpeechModelCatalog.descriptor(forModelID: model.rawValue)?
                .supportedLanguageCodes.contains(configuration.languageCode) == true)
        guard languageSupported
        else {
            throw MeetingProviderOptionsError.unsupportedLanguageCode(configuration.languageCode)
        }
        guard !configuration.vocabularyBoostingEnabled else {
            throw MeetingProviderOptionsError.unsupportedFeature("vocabularyBoosting")
        }
        guard !configuration.pronunciationMatchingEnabled else {
            throw MeetingProviderOptionsError.unsupportedFeature("pronunciationMatching")
        }
        // Saved replacements run on final speaker turns in the meeting pipeline, never inside
        // ASR where they would disagree with raw word timings or read live dictation settings.
        guard !configuration.experimentalUnifiedFinalEnabled else {
            throw MeetingProviderOptionsError.unsupportedFeature("experimentalUnifiedFinal")
        }
        return MeetingProviderOptions(
            model: model,
            vocabularyBoostingEnabled: false,
            pronunciationMatchingEnabled: false,
            customDictionaryRewritingEnabled: false,
            experimentalUnifiedFinalEnabled: false
        )
    }
}

/// Immutable enhancement options pinned at construction for offline/baseline runs. When
/// provided, these values replace the live `SettingsStore` reads for these enhancements.
/// Full settings isolation also requires an explicit model and disabled vocabulary boosting.
nonisolated struct FluidAudioProviderEnhancementOptions {
    let experimentalUnifiedFinalEnabled: Bool
    let pronunciationMatchingEnabled: Bool
    let customDictionaryEntries: [SettingsStore.CustomDictionaryEntry]
}

#if arch(arm64)
import CoreML
import FluidAudio
import PichiGigaAM

/// TranscriptionProvider implementation using FluidAudio (optimized for Apple Silicon)
/// This wraps the existing FluidAudio-based ASR for use on Apple Silicon Macs.
final class FluidAudioProvider: TranscriptionProvider, IncrementalStreamingPreviewProvider {
    /// Mobile capture and strict text-only inference keep the same model resident when
    /// the app backgrounds. Select the documented CPU route at load time, never Metal.
    static var platformModelConfiguration: MLModelConfiguration? {
        #if os(iOS)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        return configuration
        #else
        return nil
        #endif
    }

    /// Explicitly nonisolated: on macOS 15.4+ the synthesized main-actor deinit can abort until the OS runtime has the fix (swiftlang/swift#88036).
    nonisolated deinit {}

    private static let incrementalChunkingThresholdSamples = 240_000
    private static let incrementalAppendBlockSamples = 240_000
    /// Mac capture opens on ~0.17 s of dead audio; 0.25 s of silence first lets Parakeet catch the first word.
    static let finalLeadInSamples = 4000

    typealias NativeReference = (profile: PronunciationDictionaryProfile, key: String)

    /// Stable admission keeps a ninth word from evicting references used by the next match.
    struct TemporalReferenceCache {
        // Keep the incremental prototype with its exact frames. Pruning or releasing
        // the existing private, model-scoped cache retires both in the same operation.
        private struct Entry {
            let frames: [DictionaryMatchFrames]
            let prototype: PronunciationEmbedding?
            let bytes: Int
        }
        private var entries: [String: Entry] = [:]
        private(set) var byteCount = 0
        let byteLimit: Int

        init(byteLimit: Int = 32 * 1024 * 1024) {
            self.byteLimit = byteLimit
        }

        // swiftlint:disable:next discouraged_optional_collection
        subscript(key: String) -> [DictionaryMatchFrames]? {
            self.entries[key]?.frames
        }

        func transferPrototype(for key: String, hiddenSize: Int) -> PronunciationEmbedding? {
            guard let prototype = self.entries[key]?.prototype, prototype.values.count == hiddenSize else { return nil }
            return prototype
        }

        /// A save during dictation may change the active samples between reads.
        /// A new generation always starts cold, even if the word list survived.
        static func changedWhileResident(
            previous: [NativeReference], preparedGeneration: String?,
            current: [NativeReference], generation: String
        ) -> Bool {
            preparedGeneration == generation && !current.elementsEqual(previous, by: { $0.key == $1.key })
        }

        func needsWarmup(
            _ profiles: [NativeReference], transfers: [ParakeetPronunciationTransfer],
            edges: [UUID: PronunciationEmbedding]
        ) -> Bool {
            if transfers.contains(where: { self.entries[$0.cacheKey] == nil }) { return true }
            return profiles.contains { profile, key in
                if self.entries[key] == nil { return profile.hasTemporalRecordings }
                return !profile.hasOriginalAudio && profile.enrollments.contains { capture in
                    guard capture.edgeEmbedding == nil, let id = capture.inspectionID else { return false }
                    return edges[id] == nil
                }
            }
        }

        func canFit(_ bytes: Int) -> Bool {
            bytes >= 0 && bytes <= self.byteLimit - self.byteCount
        }

        @discardableResult mutating func insert(
            _ frames: [DictionaryMatchFrames], for key: String,
            prototype: @autoclosure () -> PronunciationEmbedding? = nil
        ) -> Bool {
            if self.entries[key] != nil { return true }
            guard !frames.isEmpty, frames.allSatisfy(\.isValid) else { return false }
            let bytes = frames.reduce(0) { $0 + $1.values.count * MemoryLayout<Float>.size }
            guard self.canFit(bytes) else { return false }
            // The existing byte limit is for frame admission. At most 128 transferred
            // words add one vector each (up to 1024 floats), never another PCM buffer.
            self.entries[key] = Entry(frames: frames, prototype: prototype(), bytes: bytes)
            self.byteCount += bytes
            return true
        }

        mutating func retain(keys: Set<String>) {
            guard !self.entries.keys.allSatisfy(keys.contains) else { return }
            self.entries = self.entries.filter { keys.contains($0.key) }
            self.byteCount = self.entries.values.reduce(0) { $0 + $1.bytes }
        }

        mutating func removeAll() {
            self.entries.removeAll(); self.byteCount = 0
        }
    }

    struct PronunciationTextReplacement {
        let wordRange: ClosedRange<Int>
        let label: String
    }

    struct TemporalMatchKey: Hashable {
        let prototypeIndex: Int
        let frameRange: Range<Int>
    }

    static func dictionaryLabels(
        from entries: [SettingsStore.CustomDictionaryEntry]
    ) -> [UUID: String] {
        Dictionary(
            entries.map { ($0.id, $0.replacement) },
            uniquingKeysWith: { _, last in last }
        )
    }

    let name = "FluidAudio (Apple Silicon Optimized)"

    /// Whether this provider is supported on the current system.
    /// FluidAudio is optimized for Apple Silicon, but may still function on Intel.
    var isAvailable: Bool {
        true
    }

    /// Boosting rescores tokens without moving their timings. Checked up front so a chunk that
    /// cannot be aligned is never transcribed twice.
    var supportsWordTimings: Bool {
        !self.isWordBoostingActive
    }

    private var streamingAsrManager: AsrManager?
    private var finalAsrManager: AsrManager?
    private var latestStreamingPreviewText: String = ""
    private var latestStreamingPreviewSampleCount: Int = 0
    private var latestStreamingPreviewFinishedAt: TimeInterval?
    private var incrementalSession: ParakeetIncrementalSession?
    private var incrementalAcceptedSampleCount = 0
    private var recordingGeneration = UUID()
    private var incrementalPronunciationProfiles: [PronunciationDictionaryProfile] = []
    private var hasEligibleExplicitPronunciationProfiles = false
    private var automaticPronunciationProfiles: [PronunciationDictionaryProfile] = []
    private var didLoadAutomaticPronunciationProfiles = false

    private var usesIncrementalDictation: Bool {
        self.effectiveExperimentalUnifiedFinalEnabled || self.effectivePronunciationMatchingEnabled
    }

    private(set) var isReady: Bool = false
    private(set) var isWordBoostingActive: Bool = false
    private(set) var boostedVocabularyTermsCount: Int = 0
    private var boostedTermLookup: [String] = []
    private var pronunciationModelKey = ""
    var pronunciationProfileModelKey: String? {
        self.isReady && !self.pronunciationModelKey.isEmpty ? self.pronunciationModelKey : nil
    }
    #if DEBUG
    var modelCacheRootForTesting: URL?
    var pronunciationModelKeyForTesting: String {
        self.pronunciationModelKey
    }
    #endif
    private var edgeReferenceCache: [UUID: PronunciationEmbedding] = [:]
    private var incrementalSharedFeatures = false

    /// Chunk-relative word times change as the recognizer revises the tail. Keep the
    /// encoder interval used by the matcher until it accepts a final span of words.
    struct IncrementalPronunciationEvidence {
        private var chunks: [Int: [DictionaryAcousticEvidence]] = [:]

        mutating func replace(sampleOffset: Int, frameCount: Int, evidence: [DictionaryAcousticEvidence]) {
            guard sampleOffset >= 0 else { return }
            let offset = sampleOffset / ASRConstants.samplesPerEncoderFrame
            // ParakeetChunkLayout applies the same offset to PronunciationWindowMatch.
            // Rounding out to the start and end of whole words can lose the correct
            // match or attach its audio to a different occurrence of the same entry.
            self.chunks[sampleOffset] = evidence.compactMap { item in
                guard let local = item.matchFrameRange, !local.isEmpty,
                      local.lowerBound >= 0, local.upperBound <= frameCount,
                      local.upperBound <= Int.max - offset, item.frames.count == local.count
                else { return nil }
                var global = item
                global.matchFrameRange = (local.lowerBound + offset)..<(local.upperBound + offset)
                return global
            }
            if self.chunks.count > 8, let first = self.chunks.keys.min() {
                self.chunks.removeValue(forKey: first)
            }
        }

        var candidates: [DictionaryAcousticEvidence] {
            self.chunks.keys.sorted().flatMap { self.chunks[$0] ?? [] }
        }

        /// The recognizer keeps all finalized hits, but we keep only eight chunks of audio.
        /// A duplicate in an evicted chunk must still disqualify the surviving sample.
        func candidates(for matches: [PronunciationWindowMatch], profiles: [PronunciationDictionaryProfile]) -> [DictionaryAcousticEvidence] {
            guard !matches.isEmpty else { return [] }
            let items = self.candidates
            guard !items.isEmpty else { return [] }

            struct Window: Hashable {
                let id: UUID
                let frames: Range<Int>
            }
            // Limit the index to retained audio even for a long recording.
            var counts: [Window: Int] = [:]
            for item in items {
                if let frames = item.matchFrameRange {
                    counts[Window(id: item.entryID, frames: frames)] = 0
                }
            }
            for match in matches where profiles.indices.contains(match.prototypeIndex) {
                let id = profiles[match.prototypeIndex].dictionaryEntryID
                counts[Window(id: id, frames: match.frameRange)]? += 1
            }
            return items.filter { item in
                guard let frames = item.matchFrameRange else { return false }
                return counts[Window(id: item.entryID, frames: frames)] == 1
            }
        }

        mutating func removeAll() {
            self.chunks.removeAll()
        }
    }

    private var incrementalSharedEvidence = IncrementalPronunciationEvidence()
    private var temporalModels: AsrModels?
    private final class TemporalReferenceCaches {
        var values: [String: TemporalReferenceCache] = [:]
    }

    /// Reuse prepared frames across provider replacement only within this immutable profile.
    /// The existing profile cache removes its reference after joined profile retirement.
    private let sharedTemporalReferenceCaches: TemporalReferenceCaches = PrivateProfileObjectCache.value(
        key: "FluidAudioProvider.TemporalReferenceCaches", create: { TemporalReferenceCaches() }
    )
    private var temporalReferenceCache: TemporalReferenceCache {
        get { self.sharedTemporalReferenceCaches.values[self.pronunciationModelKey] ?? TemporalReferenceCache() }
        set { self.sharedTemporalReferenceCaches.values[self.pronunciationModelKey] = newValue }
    }

    private enum WarmupSource {
        case saved
        case active([NativeReference])
    }

    private var temporalWarmTask: Task<Void, Never>?
    private var temporalWarmRequest: (source: WarmupSource, generation: String)?
    private var pronunciationProfilesToWarm: [NativeReference] = []
    // Only an already prepared recognizer can encounter new references between
    // recordings. A disabled or newly enabled cold cache keeps its existing policy.
    private var preparedPronunciationGeneration: String?
    private var pronunciationTransfers: [ParakeetPronunciationTransfer] = [] {
        didSet { self.transfersByProfile = Dictionary(uniqueKeysWithValues: self.pronunciationTransfers.map { ($0.source.id, $0) }) }
    }
    private var transfersByProfile: [String: ParakeetPronunciationTransfer] = [:]

    /// Optional model override - if set, uses this model instead of the global setting.
    /// Used for downloading specific models without changing the active selection.
    let modelOverride: SettingsStore.SpeechModel?
    private let configureWordBoosting: Bool
    private let updateCompactWeights: Bool
    /// Opt-in pinned meeting options. When nil (legacy dictation), enhancement switches and
    /// the custom dictionary are still read live from `SettingsStore` at each call site.
    private let meetingOptions: MeetingProviderOptions?
    private let meetingConfiguration: MeetingFinalProcessingConfiguration?
    /// Explicitly pinned enhancement options for offline/baseline runs. Precedence for each
    /// effective getter: fixed meeting policy, then this, then live `SettingsStore`.
    private let enhancementOptions: FluidAudioProviderEnhancementOptions?
    private let pronunciationStore: PronunciationDictionaryStore
    /// The existing instance retains immutable capture options and bounded private reference
    /// handles. These capabilities never change the visibility of preferences or UI stores.
    private struct DictationCaptureOptions {
        let leaseID: UUID
        let model: SettingsStore.SpeechModel
        let descriptor: ParakeetSpeechModelCatalog.Descriptor?
        let enhancements: FluidAudioProviderEnhancementOptions
        let automaticLearning: Bool
        let sharedFeatures: Bool
        let pronunciationGeneration: String
        let pronunciationModelKey: String
        let collectNegatives: Bool
        let compareNegatives: Bool
        let captureInspection: Bool
        let vocabularyStore: ParakeetVocabularyStore
        let vocabulary: Result<ParakeetVocabularyStore.ResolvedConfig, Error>?
        let pronunciation: PronunciationDictionaryStore.CaptureRead?
        let negatives: DictionaryNegativeExampleStore.CaptureRead?
    }
    private var dictationCaptureOptions: DictationCaptureOptions?

    func beginAdmittedTranscription(leaseID: UUID) throws {
        if let capture = self.dictationCaptureOptions {
            guard capture.leaseID == leaseID else { throw CancellationError() }
            return
        }
        let model = self.resolvedSpeechModel
        let descriptor = CompactSpeechModelReleaseCatalog.shared.descriptor(for: model) ?? model.parakeetDescriptor
        let sharedFeatures = DictionaryMatcherExperiment.sharedFeaturesEnabled
        let enhancements = FluidAudioProviderEnhancementOptions(
            experimentalUnifiedFinalEnabled: self.effectiveExperimentalUnifiedFinalEnabled,
            pronunciationMatchingEnabled: self.explicitPronunciationMatchingEnabled,
            customDictionaryEntries: self.effectiveCustomDictionaryEntries
        )
        let automaticLearning = SettingsStore.shared.automaticDictionaryLearningEnabled
        let entryIDs = Set(enhancements.customDictionaryEntries.map(\.id))
        #if DEBUG
        let cacheDirectory = self.modelCacheRootForTesting ?? AppBrand.modelsDirectory
        #else
        let cacheDirectory = AppBrand.modelsDirectory
        #endif
        let modelKey: String
        if !self.pronunciationModelKey.isEmpty {
            modelKey = self.pronunciationModelKey
        } else if let descriptor {
            let installedHash = descriptor.installedArchiveSHA256(at: descriptor.cacheDirectory(in: cacheDirectory))
            modelKey = installedHash.map { descriptor.modelID + ":sha256:" + $0 } ?? descriptor.pronunciationModelKey
        } else {
            modelKey = ""
        }
        #if canImport(PichiGigaAM)
        let pronunciation = sharedFeatures && !entryIDs.isEmpty
            ? try self.admitPronunciations(leaseID: leaseID, modelKey: modelKey, enhancements: enhancements, automaticLearning: automaticLearning) : nil
        #else
        let pronunciation = sharedFeatures && !entryIDs.isEmpty
            ? try self.pronunciationStore.admitCaptureRead(leaseID: leaseID, modelKey: modelKey, entryIDs: entryIDs, includingSharedFamilies: true) : nil
        #endif
        let negatives: DictionaryNegativeExampleStore.CaptureRead?
        do {
            #if canImport(PichiGigaAM)
            let transfers = Set(pronunciation?.transferProfiles.map(\.dictionaryEntryID) ?? [])
            negatives = sharedFeatures && DictionaryMatcherExperiment.compareNegatives
                ? try DictionaryNegativeExampleStore.shared.admitCaptureRead(leaseID: leaseID, modelKey: modelKey, entryIDs: entryIDs, transferEntryIDs: transfers) : nil
            #else
            negatives = sharedFeatures && DictionaryMatcherExperiment.compareNegatives
                ? try DictionaryNegativeExampleStore.shared.admitCaptureRead(leaseID: leaseID, modelKey: modelKey, entryIDs: entryIDs) : nil
            #endif
        } catch {
            pronunciation?.close(leaseID: leaseID)
            throw error
        }
        let vocabularyStore = ParakeetVocabularyStore.shared
        let vocabulary: Result<ParakeetVocabularyStore.ResolvedConfig, Error>? = self.configureWordBoosting && !self.isReady
            ? Result { try vocabularyStore.loadResolvedConfig(maximumBytes: 2 * 1024 * 1024) } : nil
        self.dictationCaptureOptions = DictationCaptureOptions(
            leaseID: leaseID,
            model: model,
            descriptor: descriptor,
            enhancements: enhancements,
            automaticLearning: automaticLearning,
            sharedFeatures: sharedFeatures,
            pronunciationGeneration: DictionaryMatcherExperiment.generation,
            pronunciationModelKey: modelKey,
            collectNegatives: DictionaryMatcherExperiment.collectNegatives,
            compareNegatives: DictionaryMatcherExperiment.compareNegatives,
            captureInspection: DictionaryPronunciationExperiment.keepTrainingExample,
            vocabularyStore: vocabularyStore,
            vocabulary: vocabulary,
            pronunciation: pronunciation,
            negatives: negatives
        )
        // A file can reuse a warm provider after the dictionary changed, without microphone startup.
        // Reset per-recording decisions once per new lease, keeping the trained reference caches.
        self.resetStreamingPreviewCache()
    }

    func endAdmittedTranscription(leaseID: UUID) async {
        guard let capture = self.dictationCaptureOptions, capture.leaseID == leaseID else { return }
        self.temporalWarmRequest = nil
        let warmTask = self.temporalWarmTask
        warmTask?.cancel()
        await warmTask?.value
        guard self.dictationCaptureOptions?.leaseID == leaseID else { return }
        capture.pronunciation?.close(leaseID: leaseID)
        capture.negatives?.close(leaseID: leaseID)
        self.dictationCaptureOptions = nil
    }

    private var sharedFeaturesEnabled: Bool {
        self.dictationCaptureOptions?.sharedFeatures ?? DictionaryMatcherExperiment.sharedFeaturesEnabled
    }
    private var pronunciationGeneration: String {
        self.dictationCaptureOptions?.pronunciationGeneration ?? DictionaryMatcherExperiment.generation
    }
    private var automaticLearningEnabled: Bool {
        self.dictationCaptureOptions?.automaticLearning ?? SettingsStore.shared.automaticDictionaryLearningEnabled
    }
    private var collectNegativeExamples: Bool {
        self.dictationCaptureOptions?.collectNegatives ?? DictionaryMatcherExperiment.collectNegatives
    }
    private var compareNegativeExamples: Bool {
        self.dictationCaptureOptions?.compareNegatives ?? DictionaryMatcherExperiment.compareNegatives
    }
    private var captureInspectionEnabled: Bool {
        self.dictationCaptureOptions?.captureInspection ?? DictionaryPronunciationExperiment.keepTrainingExample
    }
    private func storedPronunciationProfiles(hiddenSize: Int? = nil) async -> [PronunciationDictionaryProfile] {
        if let capture = self.dictationCaptureOptions {
            return PronunciationDictionaryStore.selectSharedProfiles(
                capture.pronunciation?.profiles ?? [], modelKey: capture.pronunciationModelKey, hiddenSize: hiddenSize
            )
        }
        return await self.pronunciationStore.sharedProfiles(modelKey: self.pronunciationModelKey, hiddenSize: hiddenSize)
    }
    private func pronunciationInspection(for id: UUID) async throws -> DictionaryAudioInspection {
        if let capture = self.dictationCaptureOptions {
            guard let snapshot = capture.pronunciation else { throw PronunciationDictionaryStoreError.staleEvidence }
            return try snapshot.inspection(for: id)
        }
        return try await self.pronunciationStore.inspection(for: id)
    }
    private func pronunciationOriginalAudio(for capture: PronunciationEnrollmentCapture, entryID: UUID) async throws -> [Float] {
        if let options = self.dictationCaptureOptions {
            guard let snapshot = options.pronunciation else { throw PronunciationDictionaryStoreError.staleEvidence }
            return try snapshot.originalAudioSamples(for: capture, entryID: entryID)
        }
        return try await self.pronunciationStore.originalAudioSamples(for: capture, entryID: entryID)
    }

    init(
        modelOverride: SettingsStore.SpeechModel? = nil,
        configureWordBoosting: Bool = true,
        updateCompactWeights: Bool = false,
        enhancementOptions: FluidAudioProviderEnhancementOptions? = nil,
        pronunciationStore: PronunciationDictionaryStore = .shared
    ) {
        self.modelOverride = modelOverride
        self.configureWordBoosting = configureWordBoosting
        self.updateCompactWeights = updateCompactWeights
        self.meetingOptions = nil
        self.meetingConfiguration = nil
        self.enhancementOptions = enhancementOptions
        self.pronunciationStore = pronunciationStore
    }

    /// Opt-in meeting post-processing provider. The model is pinned immutably and every
    /// dictation enhancement (vocabulary store, pronunciation training/matching, custom
    /// dictionary, experimental unified final) is disabled explicitly rather than read from
    /// live settings. Unsupported configurations are rejected, never silently coerced.
    init(meetingConfiguration configuration: MeetingFinalProcessingConfiguration) throws {
        let options = try MeetingProviderOptions.resolve(configuration)
        guard MeetingProviderOptions.supportedModels.contains(options.model) else {
            throw MeetingProviderOptionsError.unsupportedASRModel(configuration.asrModel)
        }
        self.modelOverride = options.model
        self.configureWordBoosting = false
        self.updateCompactWeights = false
        self.meetingOptions = options
        self.meetingConfiguration = configuration
        self.enhancementOptions = nil
        self.pronunciationStore = .shared
    }

    private var effectiveExperimentalUnifiedFinalEnabled: Bool {
        self.meetingOptions?.experimentalUnifiedFinalEnabled
            ?? self.dictationCaptureOptions?.enhancements.experimentalUnifiedFinalEnabled
            ?? self.enhancementOptions?.experimentalUnifiedFinalEnabled
            ?? SettingsStore.shared.experimentalParakeetUnifiedFinalEnabled
    }

    private var resolvedSpeechModel: SettingsStore.SpeechModel {
        let selected = self.dictationCaptureOptions?.model ?? self.modelOverride ?? SettingsStore.shared.selectedSpeechModel
        // Preserve the established fallback for old Qwen selections.
        return selected == .qwen3Asr ? .parakeetTDT : selected
    }

    private var explicitPronunciationMatchingEnabled: Bool {
        self.meetingOptions?.pronunciationMatchingEnabled
            ?? self.dictationCaptureOptions?.enhancements.pronunciationMatchingEnabled
            ?? self.enhancementOptions?.pronunciationMatchingEnabled
            ?? true
    }

    private var automaticPronunciationMatchingEnabled: Bool {
        self.meetingOptions == nil && self.enhancementOptions == nil
            && (
                self.automaticLearningEnabled
                    || self.automaticPronunciationProfiles.contains { $0.automaticMatchingEnabled == true }
            )
    }

    private var effectivePronunciationMatchingEnabled: Bool {
        self.sharedFeaturesEnabled && (
            (self.explicitPronunciationMatchingEnabled && self.hasEligibleExplicitPronunciationProfiles)
                || (self.automaticPronunciationMatchingEnabled && !self.automaticPronunciationProfiles.isEmpty)
        )
    }

    /// Read the actor-owned store once after capture begins, never on the microphone startup path.
    private func refreshAutomaticPronunciationProfiles(warmReferences: Bool = true) async throws {
        guard self.sharedFeaturesEnabled else {
            self.hasEligibleExplicitPronunciationProfiles = false
            self.automaticPronunciationProfiles = []
            self.didLoadAutomaticPronunciationProfiles = false
            return
        }
        guard !self.didLoadAutomaticPronunciationProfiles else { return }
        let generation = self.recordingGeneration
        let entries = self.effectiveCustomDictionaryEntries
        guard self.meetingOptions == nil, self.enhancementOptions == nil || self.explicitPronunciationMatchingEnabled, !entries.isEmpty else {
            // A new dictation can reuse a ready engine after the last word was deleted.
            // Join old work before pruning. A meeting or a fixed preset with no words
            // must never evict a dictation's shared references.
            if entries.isEmpty, self.meetingOptions == nil, self.enhancementOptions == nil {
                if let warming = self.temporalWarmTask {
                    self.temporalWarmRequest = nil
                    warming.cancel()
                    await warming.value
                    try self.requireCurrentRecording(generation)
                }
                self.updatePronunciationReferences([])
            }
            self.hasEligibleExplicitPronunciationProfiles = false
            self.automaticPronunciationProfiles = []
            self.didLoadAutomaticPronunciationProfiles = true
            return
        }
        let stored = await self.storedPronunciationProfiles(hiddenSize: self.temporalModels?.version.encoderHiddenSize)
        try self.requireCurrentRecording(generation)
        self.automaticPronunciationProfiles = Self.matchingProfiles(
            stored,
            entries: self.effectiveCustomDictionaryEntries,
            includeManual: false,
            includeOriginal: self.automaticLearningEnabled
        )
        let activeProfiles = Self.matchingProfiles(stored, entries: self.effectiveCustomDictionaryEntries, includeManual: self.explicitPronunciationMatchingEnabled)
        // The switch allows matching; only eligible saved words should change dictation routing.
        let transfers = await self.transfers(supplementing: activeProfiles)
        try self.requireCurrentRecording(generation)
        self.didLoadAutomaticPronunciationProfiles = true
        self.hasEligibleExplicitPronunciationProfiles = self.explicitPronunciationMatchingEnabled && (!activeProfiles.isEmpty || !transfers.isEmpty)
        // A save may have completed while the recognizer was busy. Start the same
        // bounded worker when the first read discovers a new reference, even for a
        // recording with no preview. Never wait for a graph on microphone startup.
        let changed = self.updatePronunciationReferences(activeProfiles, transfers: transfers)
        if warmReferences || changed || !transfers.isEmpty { self.scheduleTemporalWarmup() }
    }

    /// Free space for retrained words before checking either cache's limit.
    @discardableResult
    private func updatePronunciationReferences(_ activeProfiles: [PronunciationDictionaryProfile], transfers: [ParakeetPronunciationTransfer] = []) -> Bool {
        let references: [NativeReference] = activeProfiles.map { ($0, DictionaryNegativeEvidenceResolver.profileKey($0)) }
        let generation = self.pronunciationGeneration
        let changed = TemporalReferenceCache.changedWhileResident(
            previous: self.pronunciationProfilesToWarm,
            preparedGeneration: self.preparedPronunciationGeneration,
            current: references,
            generation: generation
        )
        self.preparedPronunciationGeneration = generation
        self.pronunciationTransfers = transfers
        self.pronunciationProfilesToWarm = references
        let activeKeys = Set(self.pronunciationProfilesToWarm.map(\.key))
        self.temporalReferenceCache.retain(keys: activeKeys.union(transfers.map(\.cacheKey)))
        let inspectionIDs = Set(activeProfiles.flatMap(\.enrollments).compactMap(\.inspectionID))
        self.edgeReferenceCache = self.edgeReferenceCache.filter { inspectionIDs.contains($0.key) }
        return changed
    }

    static func matchingProfiles(
        _ stored: [PronunciationDictionaryProfile],
        entries: [SettingsStore.CustomDictionaryEntry], includeManual: Bool, includeOriginal: Bool = true
    ) -> [PronunciationDictionaryProfile] {
        let labels = Self.dictionaryLabels(from: entries)
        return stored.filter { profile in
            guard profile.isEligibleForMatching,
                  profile.enrollments.allSatisfy({
                      $0.extractorVersion == nil || $0.extractorVersion == "parakeet-encoder-mean-l2-v1"
                  }),
                  includeManual || profile.automaticMatchingEnabled == true || (includeOriginal && profile.hasOriginalAudio),
                  let label = labels[profile.dictionaryEntryID]
            else { return false }
            return !profile.hasOriginalAudio || profile.label.caseInsensitiveCompare(label) == .orderedSame
        }
    }

    private var effectiveCustomDictionaryEntries: [SettingsStore.CustomDictionaryEntry] {
        if let meetingOptions = self.meetingOptions, !meetingOptions.customDictionaryRewritingEnabled {
            return []
        }
        return self.dictationCaptureOptions?.enhancements.customDictionaryEntries
            ?? self.enhancementOptions?.customDictionaryEntries
            ?? SettingsStore.shared.customDictionaryEntries
    }

    #if DEBUG
    func setWordBoostingActiveForTesting(_ active: Bool) {
        self.isWordBoostingActive = active
    }

    func refreshPronunciationRoutingForTesting(modelKey: String) async throws -> Bool {
        self.pronunciationModelKey = modelKey
        try await self.refreshAutomaticPronunciationProfiles(warmReferences: false)
        return self.usesIncrementalDictation
    }

    /// Read-only snapshot of the actual effective enhancement getters for baseline tests.
    var effectiveEnhancementOptionsForTesting: FluidAudioProviderEnhancementOptions {
        FluidAudioProviderEnhancementOptions(
            experimentalUnifiedFinalEnabled: self.effectiveExperimentalUnifiedFinalEnabled,
            pronunciationMatchingEnabled: self.effectivePronunciationMatchingEnabled,
            customDictionaryEntries: self.effectiveCustomDictionaryEntries
        )
    }
    #endif

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        guard self.isReady == false else { return }

        let selectedModel = self.resolvedSpeechModel
        if self.updateCompactWeights { await CompactSpeechModelReleaseCatalog.shared.refreshIfNeeded() }
        try Task.checkCancellation()
        guard var descriptor = self.dictationCaptureOptions?.descriptor
            ?? CompactSpeechModelReleaseCatalog.shared.descriptor(for: selectedModel)
            ?? selectedModel.parakeetDescriptor
        else {
            throw NSError(domain: "FluidAudioProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "Choose a supported Parakeet model."])
        }
        let asrModelVersion = descriptor.asrModelVersion
        let modelVersion = descriptor.variant.rawValue
        #if DEBUG
        let cacheDirectory = self.modelCacheRootForTesting ?? AppBrand.modelsDirectory
        #else
        let cacheDirectory = AppBrand.modelsDirectory
        #endif
        let pinnedDirectory = self.meetingConfiguration?.asrArtifactDirectory
        let modelCacheDirectory = pinnedDirectory ?? descriptor.cacheDirectory(in: cacheDirectory)
        if let pinnedDirectory, !descriptor.artifactsAreComplete(at: pinnedDirectory) {
            // A frozen external attempt is read-only. Setup owns installation/repair.
            throw NSError(domain: "FluidAudioProvider", code: -4, userInfo: [
                NSLocalizedDescriptionKey: "The pinned meeting model artifacts are unavailable. Restore them or start a new processing run.",
            ])
        }
        DebugLogger.shared.info(
            "FluidAudioProvider: Starting model preparation for \(selectedModel.displayName) [version=\(modelVersion)]",
            source: "FluidAudioProvider"
        )
        DebugLogger.shared.debug("FluidAudioProvider: target cache directory=\(cacheDirectory.path)", source: "FluidAudioProvider")
        let progressRelay = ModelPreparationProgressRelay(progressHandler)
        progressRelay.report(.preparingDownload)
        if self.updateCompactWeights {
            guard descriptor.supportsWeightUpdates else {
                throw NSError(domain: "FluidAudioProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: AppLocalization.text("This model does not support weight updates.")])
            }
            let release = descriptor
            _ = try await ParakeetArchiveDownloader.ensurePresent(
                descriptor: descriptor,
                in: cacheDirectory,
                progressHandler: { progressRelay.report($0) },
                replaceExisting: true,
                stageValidator: { directory in
                    progressRelay.report(.loading)
                    try await CompactSpeechModelRuntimeCheck.validateStagedWeights(at: directory, descriptor: release)
                }
            )
            // Publication is the commit point. A later cancellation cannot turn a
            // completed replacement into a failure or remove its validated files.
            return
        }
        let inspectionDescriptor = descriptor
        let inspection = Task.detached(priority: .userInitiated) { () throws -> String? in
            try Task.checkCancellation()
            if let installedHash = inspectionDescriptor.installedArchiveSHA256(at: modelCacheDirectory) {
                return installedHash
            }
            try Task.checkCancellation()
            // An export can disappear after the completeness check. A pinned meeting
            // may fail validation, but must never remove or repair the installation.
            if pinnedDirectory == nil, FileManager.default.fileExists(atPath: modelCacheDirectory.path),
               !inspectionDescriptor.artifactsAreComplete(at: modelCacheDirectory)
            {
                try FileManager.default.removeItem(at: modelCacheDirectory)
            }
            return nil
        }
        let installedHash = try await withTaskCancellationHandler {
            try await inspection.value
        } onCancel: {
            inspection.cancel()
        }
        try Task.checkCancellation()
        if pinnedDirectory == nil, self.dictationCaptureOptions == nil, installedHash == nil, descriptor.supportsWeightUpdates {
            // Keep an installed checkpoint usable without a network wait. Only a
            // first download needs the bounded signed-catalog freshness check.
            await CompactSpeechModelReleaseCatalog.shared.refreshIfNeeded()
            try Task.checkCancellation()
            descriptor = CompactSpeechModelReleaseCatalog.shared.descriptor(for: selectedModel) ?? descriptor
        }
        self.pronunciationModelKey = installedHash.map { descriptor.modelID + ":sha256:" + $0 }
            ?? descriptor.pronunciationModelKey
        let fluidAudioProgressHandler: DownloadUtils.ProgressHandler = { progress in
            switch progress.phase {
            case .listing:
                progressRelay.report(.preparingDownload)
            case .downloading:
                // FluidAudio reserves 0.0-0.5 for transfer bytes. Show percent only for that
                // real download phase, not for later Core ML work.
                progressRelay.report(.downloading(progress.fractionCompleted / 0.5))
            case .compiling:
                progressRelay.report(.optimizing)
            }
        }

        let loadStart = Date()
        if let expected = self.meetingConfiguration?.asrArtifactFingerprint {
            let verificationDescriptor = descriptor
            let verification = Task.detached(priority: .userInitiated) {
                try verificationDescriptor.installedArtifactFingerprint(at: modelCacheDirectory)
            }
            let actual = try await withTaskCancellationHandler {
                try await verification.value
            } onCancel: { verification.cancel() }
            guard actual == expected else {
                throw NSError(domain: "FluidAudioProvider", code: -5, userInfo: [
                    NSLocalizedDescriptionKey: "The installed meeting model changed after this attempt was scheduled. Start a new processing run.",
                ])
            }
        }
        // Download and load models
        let models: AsrModels
        do {
            if let pinnedDirectory {
                progressRelay.report(.loading)
                models = try await LocalParakeetModelLoader.load(
                    from: pinnedDirectory,
                    version: asrModelVersion,
                    archiveSHA256: installedHash ?? descriptor.archiveSHA256,
                    configuration: Self.platformModelConfiguration
                )
            } else if descriptor.archiveURL != nil {
                if installedHash == nil {
                    let release = descriptor
                    let validator: ParakeetArchiveDownloader.StageValidator?
                    if release.isHostedPack {
                        validator = { directory in
                            progressRelay.report(.loading)
                            try await CompactSpeechModelRuntimeCheck.validateStagedWeights(at: directory, descriptor: release)
                        }
                    } else {
                        validator = nil
                    }
                    _ = try await ParakeetArchiveDownloader.ensurePresent(
                        descriptor: release,
                        in: cacheDirectory,
                        progressHandler: { progressRelay.report($0) },
                        stageValidator: validator
                    )
                }
                try Task.checkCancellation()
                progressRelay.report(.loading)
                models = try await LocalParakeetModelLoader.load(
                    from: modelCacheDirectory,
                    version: asrModelVersion,
                    archiveSHA256: installedHash ?? descriptor.archiveSHA256,
                    configuration: Self.platformModelConfiguration
                )
            } else {
                models = try await AsrModels.downloadAndLoad(
                    to: modelCacheDirectory,
                    configuration: Self.platformModelConfiguration,
                    version: asrModelVersion,
                    progressHandler: fluidAudioProgressHandler
                )
            }
        } catch {
            // A canceled transfer can still leave files that require user cleanup.
            // Keep that repair path visible instead of reporting an ordinary cancel.
            if ParakeetArchiveDownloader.isCleanupFailure(error) { throw error }
            let nsError = error as NSError
            if Task.isCancelled
                || error is CancellationError
                || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled)
            {
                throw CancellationError()
            }
            throw error
        }
        try Task.checkCancellation()
        DebugLogger.shared.debug(
            "FluidAudioProvider: Models downloadAndLoad returned in \(String(format: "%.2f", Date().timeIntervalSince(loadStart)))s",
            source: "FluidAudioProvider"
        )

        self.temporalModels = models
        // Streaming manager: lightweight, no vocab boosting → avoids CTC/ANE contention
        // that causes intermittent SIGTRAP crashes during streaming inference.
        let streamingManager = AsrManager(config: ASRConfig.default)
        try await streamingManager.initialize(models: models)
        try Task.checkCancellation()
        DebugLogger.shared.debug("FluidAudioProvider: Streaming AsrManager initialized", source: "FluidAudioProvider")

        self.isWordBoostingActive = false
        self.boostedVocabularyTermsCount = 0
        self.boostedTermLookup = []

        // Final manager: separate instance with vocab boosting for end-of-recording rescoring.
        // Shares the same underlying MLModel objects (reference types) so memory overhead
        // is only the decoder state (~100KB).
        let finalManager: AsrManager
        if self.configureWordBoosting, selectedModel.supportsCustomVocabulary {
            do {
                let resolvedVocabulary = try self.dictationCaptureOptions?.vocabulary?.get()
                let vocabularyStore = self.dictationCaptureOptions?.vocabularyStore ?? ParakeetVocabularyStore.shared
                if let vocabBundle = try await vocabularyStore.loadTokenizedVocabularyBundle(resolvedConfig: resolvedVocabulary) {
                    DebugLogger.shared.debug(
                        "FluidAudioProvider: Vocabulary bundle loaded with \(vocabBundle.vocabulary.terms.count) terms",
                        source: "FluidAudioProvider"
                    )
                    let boostedManager = AsrManager(config: ASRConfig.default)
                    try await boostedManager.initialize(models: models)
                    try await boostedManager.configureVocabularyBoosting(
                        vocabulary: vocabBundle.vocabulary,
                        ctcModels: vocabBundle.ctcModels
                    )
                    self.isWordBoostingActive = true
                    self.boostedVocabularyTermsCount = vocabBundle.vocabulary.terms.count
                    self.boostedTermLookup = Self.makeBoostedTermLookup(from: vocabBundle.vocabulary.terms)
                    DebugLogger.shared.info(
                        "FluidAudioProvider: Enabled vocabulary boosting with \(self.boostedVocabularyTermsCount) terms (final only)",
                        source: "FluidAudioProvider"
                    )
                    finalManager = boostedManager
                } else {
                    DebugLogger.shared.debug("FluidAudioProvider: No vocabulary boost terms found; using base ASR manager", source: "FluidAudioProvider")
                    finalManager = streamingManager
                }
            } catch {
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                DebugLogger.shared.warning("FluidAudioProvider: Failed to configure vocabulary boosting: \(error)", source: "FluidAudioProvider")
                finalManager = streamingManager
            }
        } else {
            DebugLogger.shared.debug("FluidAudioProvider: Word boosting disabled by configuration", source: "FluidAudioProvider")
            finalManager = streamingManager
        }

        if self.sharedFeaturesEnabled, self.meetingOptions == nil {
            let profiles = await self.savedPronunciationProfiles()
            let transfers = await self.transfers(supplementing: profiles)
            self.updatePronunciationReferences(profiles, transfers: transfers)
            self.scheduleTemporalWarmup()
        }
        self.streamingAsrManager = streamingManager
        self.finalAsrManager = finalManager
        self.latestStreamingPreviewText = ""
        self.latestStreamingPreviewSampleCount = 0
        self.latestStreamingPreviewFinishedAt = nil
        self.recordingGeneration = UUID()
        self.hasEligibleExplicitPronunciationProfiles = false
        self.automaticPronunciationProfiles = []
        self.didLoadAutomaticPronunciationProfiles = false
        self.resetIncrementalSession()

        try Task.checkCancellation()
        self.isReady = true
        progressRelay.report(.loading)
        DebugLogger.shared.info(
            "FluidAudioProvider: Models ready [isWordBoostingActive=\(self.isWordBoostingActive), terms=\(self.boostedVocabularyTermsCount)]",
            source: "FluidAudioProvider"
        )
    }

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        try await self.transcribeFinal(samples)
    }

    /// The library requires one second even when the meeting's final physical tail
    /// is shorter. Pad only the inference input; capture duration and saved timing
    /// remain the original PCM window. Ordinary dictation retains its existing policy.
    private func meetingInferenceSamples(_ samples: [Float]) -> [Float] {
        guard self.meetingOptions != nil, !samples.isEmpty, samples.count < 16_000 else { return samples }
        return samples + [Float](repeating: 0, count: 16_000 - samples.count)
    }

    func resetStreamingPreviewCache() {
        self.latestStreamingPreviewText = ""
        self.latestStreamingPreviewSampleCount = 0
        self.latestStreamingPreviewFinishedAt = nil
        self.recordingGeneration = UUID()
        self.hasEligibleExplicitPronunciationProfiles = false
        self.automaticPronunciationProfiles = []
        self.didLoadAutomaticPronunciationProfiles = false
        self.resetIncrementalSession()
    }

    func transcribeStreaming(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        guard let fullPreviewManager = self.streamingAsrManager else {
            throw NSError(
                domain: "FluidAudioProvider",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "ASR manager not initialized"]
            )
        }

        let generation = self.recordingGeneration
        try await self.refreshAutomaticPronunciationProfiles()
        let startedAt = Date().timeIntervalSince1970
        let result: ASRResult
        if self.usesIncrementalDictation,
           samples.count > Self.incrementalChunkingThresholdSamples,
           let incrementalManager = self.finalAsrManager ?? self.streamingAsrManager
        {
            do {
                result = try await self.transcribeIncrementalPreview(
                    samples,
                    manager: incrementalManager
                )
            } catch {
                if self.recordingGeneration == generation { self.resetIncrementalSession() }
                try self.requireCurrentRecording(generation)
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                DebugLogger.shared.warning(
                    "FluidAudioProvider: Incremental preview failed (\(error.localizedDescription)); using full preview",
                    source: "FluidAudioProvider"
                )
                result = try await Self.readable(fullPreviewManager.transcribe(self.meetingInferenceSamples(samples), source: AudioSource.microphone))
            }
        } else {
            if !self.usesIncrementalDictation
                || samples.count < self.incrementalAcceptedSampleCount
            {
                self.resetIncrementalSession()
            }
            result = try await Self.readable(fullPreviewManager.transcribe(self.meetingInferenceSamples(samples), source: AudioSource.microphone))
        }
        try self.requireCurrentRecording(generation)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.latestStreamingPreviewText = text
        self.latestStreamingPreviewSampleCount = samples.count
        self.latestStreamingPreviewFinishedAt = Date().timeIntervalSince1970
        let elapsedMs = Int(((Date().timeIntervalSince1970 - startedAt) * 1000).rounded())
        let audioMs = Int((Double(samples.count) / 16_000.0 * 1000).rounded())
        let rtf = audioMs > 0 ? Double(elapsedMs) / Double(audioMs) : 0
        DebugLogger.shared.debug(
            """
            ASR_BENCH provider_streaming_done samples=\(samples.count) audioMs=\(audioMs) \
            elapsedMs=\(elapsedMs) textChars=\(text.trimmingCharacters(in: .whitespacesAndNewlines).count) \
            rtf=\(String(format: "%.3f", rtf))
            """,
            source: "ASRBenchmark"
        )
        return ASRTranscriptionResult(text: result.text, confidence: result.confidence)
    }

    /// Returns the first sample not yet accepted by the active incremental session.
    /// Callers can use this to copy only newly captured PCM instead of the full
    /// growing recording on every live-preview tick.
    func incrementalPreviewDeltaStart(totalSampleCount: Int) -> Int? {
        Self.incrementalPreviewDeltaRange(
            enabled: self.usesIncrementalDictation,
            hasSession: self.incrementalSession != nil,
            acceptedSampleCount: self.incrementalAcceptedSampleCount,
            totalSampleCount: totalSampleCount
        )?.lowerBound
    }

    static func incrementalPreviewDeltaRange(
        enabled: Bool,
        hasSession: Bool,
        acceptedSampleCount: Int,
        totalSampleCount: Int
    ) -> Range<Int>? {
        guard enabled,
              hasSession,
              acceptedSampleCount > self.incrementalChunkingThresholdSamples,
              totalSampleCount > acceptedSampleCount
        else { return nil }
        return acceptedSampleCount..<totalSampleCount
    }

    /// Advances an existing incremental session with only the newly captured PCM.
    /// Any failure invalidates the session; the caller should retry through
    /// `transcribeStreaming(_:)` with the full prefix so normal fallback remains intact.
    func transcribeStreamingDelta(
        _ newSamples: [Float],
        totalSampleCount: Int
    ) async throws -> ASRTranscriptionResult {
        let generation = self.recordingGeneration
        guard let session = self.incrementalSession,
              self.incrementalAcceptedSampleCount + newSamples.count == totalSampleCount
        else {
            self.resetIncrementalSession()
            throw NSError(
                domain: "FluidAudioProvider",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "Incremental preview delta no longer matches the recording"]
            )
        }

        let startedAt = Date().timeIntervalSince1970
        do {
            try await session.append(newSamples)
            try self.requireCurrentRecording(generation)
            self.incrementalAcceptedSampleCount = totalSampleCount
            let result = try await Self.readable(session.preview())
            try self.requireCurrentRecording(generation)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            self.latestStreamingPreviewText = text
            self.latestStreamingPreviewSampleCount = totalSampleCount
            self.latestStreamingPreviewFinishedAt = Date().timeIntervalSince1970
            self.logStreamingBenchmark(
                sampleCount: totalSampleCount,
                text: text,
                startedAt: startedAt,
                inputSampleCount: newSamples.count
            )
            return ASRTranscriptionResult(text: result.text, confidence: result.confidence)
        } catch {
            if self.recordingGeneration == generation { self.resetIncrementalSession() }
            try self.requireCurrentRecording(generation)
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            throw error
        }
    }

    /// Reuse the loaded unboosted encoder; the library API owns and releases only its prepared handles.
    func originalAudioEnrollment(_ evidence: DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture? {
        guard self.sharedFeaturesEnabled, self.isReady, evidence.modelKey == self.pronunciationModelKey,
              let manager = self.streamingAsrManager else { return nil }
        let embedding = try await manager.pronunciationEmbedding(
            audioSamples: evidence.samples,
            focalSampleRange: evidence.focalSampleRange
        )
        guard self.sharedFeaturesEnabled else { return nil }
        return PronunciationEnrollmentCapture(
            values: embedding.values,
            sourceFrameCount: embedding.sourceFrameCount,
            modelKey: evidence.modelKey
        )
    }

    func transcribeDictionaryTraining(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        try await self.transcribeDictionaryTraining(samples, capturePronunciation: self.explicitPronunciationMatchingEnabled)
    }

    func transcribeDictionaryTraining(_ samples: [Float], capturePronunciation: Bool) async throws -> ASRTranscriptionResult {
        let pronunciationGeneration = self.pronunciationGeneration
        guard let manager = self.streamingAsrManager else {
            throw NSError(
                domain: "FluidAudioProvider",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "ASR manager not initialized"]
            )
        }
        let shouldCapture = capturePronunciation && self.sharedFeaturesEnabled
        let keepAudio = shouldCapture && self.captureInspectionEnabled
        await manager.setPronunciationCustomizationEnabled(shouldCapture)
        do {
            let result = try await Self.readable(manager.transcribe(samples, source: AudioSource.microphone))
            let features = await manager.consumePronunciationEncoderFeatures()
            await manager.setPronunciationCustomizationEnabled(false)
            let captureIsCurrent = shouldCapture && self.sharedFeaturesEnabled
                && self.pronunciationGeneration == pronunciationGeneration
            var capture = captureIsCurrent ? self.makeEnrollment(result: result, features: features, samples: samples, keepAudio: keepAudio) : nil
            if capture != nil, self.sharedFeaturesEnabled,
               let range = DictionaryPronunciationExperiment.trimmedRange(samples)
            {
                let embedding = try await self.encodeEdge(Array(samples[range]), manager: manager)
                capture?.edgeEmbedding = embedding.values
                capture?.edgeFrameCount = embedding.sourceFrameCount
            }
            if !self.sharedFeaturesEnabled || self.pronunciationGeneration != pronunciationGeneration {
                capture = nil
            }
            return ASRTranscriptionResult(text: result.text, confidence: result.confidence, pronunciationEnrollment: capture)
        } catch {
            _ = await manager.consumePronunciationEncoderFeatures()
            await manager.setPronunciationCustomizationEnabled(false)
            throw error
        }
    }

    func transcribeFinal(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        let generation = self.recordingGeneration
        try await self.refreshAutomaticPronunciationProfiles(warmReferences: false)
        try self.requireCurrentRecording(generation)
        defer { self.scheduleTemporalWarmup() }
        defer {
            let resetStartedAt = ProcessInfo.processInfo.systemUptime
            if self.recordingGeneration == generation { self.resetIncrementalSession() }
            let resetFinishedAt = ProcessInfo.processInfo.systemUptime
            DebugLogger.shared.debug(
                "ASR_BENCH t=\(resetFinishedAt) incremental_reset_done elapsedMs=\((resetFinishedAt - resetStartedAt) * 1000)",
                source: "ASRBenchmark"
            )
        }
        guard let manager = self.finalAsrManager ?? self.streamingAsrManager else {
            throw NSError(
                domain: "FluidAudioProvider",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "ASR manager not initialized"]
            )
        }

        if self.usesIncrementalDictation,
           samples.count > Self.incrementalChunkingThresholdSamples,
           self.incrementalSession != nil
        {
            do {
                let startedAt = Date().timeIntervalSince1970
                let result = try await self.transcribeIncrementalFinal(samples)
                try self.requireCurrentRecording(generation)
                self.logFinalBenchmark(
                    samples: samples,
                    text: result.text,
                    startedAt: startedAt,
                    usedFallback: false,
                    source: "incremental"
                )
                return result
            } catch {
                try self.requireCurrentRecording(generation)
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                DebugLogger.shared.warning(
                    "FluidAudioProvider: Incremental final failed (\(error.localizedDescription)); using full final",
                    source: "FluidAudioProvider"
                )
            }
        }

        let leadIn = self.meetingOptions == nil
        let outcome = try await self.runFinalRecognition(samples, manager: manager, fallback: self.streamingAsrManager, source: "full") {
            try await self.transcribeFinalResult(samples, manager: $0, leadIn: leadIn)
        }
        return outcome.result
    }

    private func transcribeIncrementalPreview(
        _ samples: [Float],
        manager: AsrManager
    ) async throws -> ASRResult {
        if samples.count < self.incrementalAcceptedSampleCount {
            self.resetIncrementalSession()
        }
        if self.incrementalSession == nil {
            try await self.startIncrementalSession(manager: manager)
        }
        guard let session = self.incrementalSession else {
            throw NSError(
                domain: "FluidAudioProvider",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Incremental ASR session unavailable"]
            )
        }
        if samples.count > self.incrementalAcceptedSampleCount {
            try await self.appendIncrementalSamples(samples, to: session)
        }
        return try await Self.readable(session.preview())
    }

    private func transcribeIncrementalFinal(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        guard let session = self.incrementalSession,
              samples.count >= self.incrementalAcceptedSampleCount
        else {
            throw NSError(
                domain: "FluidAudioProvider",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "Incremental ASR session cannot finalize this recording"]
            )
        }
        let generation = self.recordingGeneration
        let profiles = self.incrementalPronunciationProfiles
        let startedAt = ProcessInfo.processInfo.systemUptime
        let acceptedBeforeFinal = self.incrementalAcceptedSampleCount
        if samples.count > acceptedBeforeFinal {
            try await self.appendIncrementalSamples(samples, to: session)
        }
        let appendFinishedAt = ProcessInfo.processInfo.systemUptime
        let result = try await Self.readable(session.finish(finalAudioSamples: samples))
        try self.requireCurrentRecording(generation)
        var matches = await session.pronunciationMatches
        let originalText = await session.unboostedText.map { UnknownLetters.read($0) }
        try self.requireCurrentRecording(generation)
        var eligibleIDs = Set(Self.matchingProfiles(
            profiles,
            entries: self.effectiveCustomDictionaryEntries,
            includeManual: self.explicitPronunciationMatchingEnabled,
            includeOriginal: self.automaticLearningEnabled
        ).map(\.dictionaryEntryID))
        eligibleIDs.formUnion(self.pronunciationTransfers.map(\.source.dictionaryEntryID))
        var acousticEvidence: [DictionaryAcousticEvidence] = []
        var temporalMatches: Set<TemporalMatchKey> = []
        if self.incrementalSharedFeatures {
            if !self.sharedFeaturesEnabled { matches.removeAll() }
            matches = matches.filter { match in
                guard profiles.indices.contains(match.prototypeIndex) else { return false }
                temporalMatches.insert(TemporalMatchKey(prototypeIndex: match.prototypeIndex, frameRange: match.frameRange))
                return true
            }
            acousticEvidence = self.incrementalSharedEvidence.candidates(for: matches, profiles: profiles)
        } else if let manager = self.finalAsrManager ?? self.streamingAsrManager, originalText == result.text {
            matches = try await self.refineEdgeMatches(matches, profiles: profiles, samples: samples, manager: manager, transcript: result.text, timings: result.tokenTimings ?? [], evidence: &acousticEvidence, temporalMatches: &temporalMatches)
        }
        try self.requireCurrentRecording(generation)
        let canCorrect = self.effectivePronunciationMatchingEnabled && originalText == result.text
        let final = self.finalizingPronunciation(
            for: result, matches: canCorrect ? matches : [], profiles: profiles, eligibleIDs: eligibleIDs,
            temporalMatches: temporalMatches, acousticEvidence: acousticEvidence
        )
        let finishFinishedAt = ProcessInfo.processInfo.systemUptime
        DebugLogger.shared.debug(
            "ASR_BENCH incremental_final_split acceptedBefore=\(acceptedBeforeFinal) " +
                "appended=\(samples.count - acceptedBeforeFinal) " +
                "appendMs=\(Self.milliseconds(from: startedAt, to: appendFinishedAt)) " +
                "finishMs=\(Self.milliseconds(from: appendFinishedAt, to: finishFinishedAt))",
            source: "ASRBenchmark"
        )
        return final
    }

    private static func parakeetProcessingMilliseconds(for result: ASRResult) -> Int {
        max(0, Int((result.processingTime * 1000).rounded()))
    }

    private static func milliseconds(from start: TimeInterval, to end: TimeInterval) -> String {
        String(format: "%.1f", (end - start) * 1000)
    }

    private func appendIncrementalSamples(
        _ samples: [Float],
        to session: ParakeetIncrementalSession
    ) async throws {
        let generation = self.recordingGeneration
        var offset = self.incrementalAcceptedSampleCount
        while offset < samples.count {
            let end = min(offset + Self.incrementalAppendBlockSamples, samples.count)
            try await session.append(Array(samples[offset..<end]))
            try self.requireCurrentRecording(generation)
            offset = end
            self.incrementalAcceptedSampleCount = offset
        }
    }

    private func resetIncrementalSession() {
        self.incrementalSession = nil
        self.incrementalAcceptedSampleCount = 0
        self.incrementalPronunciationProfiles = []
        self.incrementalSharedFeatures = false
        self.incrementalSharedEvidence.removeAll()
    }

    private func requireCurrentRecording(_ generation: UUID) throws {
        try Task.checkCancellation()
        guard self.recordingGeneration == generation else { throw CancellationError() }
    }

    private func pronunciationProfiles() async -> [PronunciationDictionaryProfile] {
        guard self.effectivePronunciationMatchingEnabled else { return [] }
        let stored: [PronunciationDictionaryProfile]
        if self.explicitPronunciationMatchingEnabled {
            stored = await self.storedPronunciationProfiles(hiddenSize: self.temporalModels?.version.encoderHiddenSize)
        } else {
            stored = self.automaticPronunciationProfiles
        }
        return Self.matchingProfiles(
            stored,
            entries: self.effectiveCustomDictionaryEntries,
            includeManual: self.explicitPronunciationMatchingEnabled,
            includeOriginal: self.automaticLearningEnabled
        )
    }

    private func startIncrementalSession(manager: AsrManager) async throws {
        let generation = self.recordingGeneration
        let profiles = Self.preparedEdgeProfiles(await self.pronunciationProfiles(), cache: self.edgeReferenceCache, enabled: self.sharedFeaturesEnabled)
        try self.requireCurrentRecording(generation)
        let references = try await self.matchingReferences(profiles, hiddenSize: self.temporalModels?.version.encoderHiddenSize)
        try self.requireCurrentRecording(generation)
        let useSharedFeatures = self.sharedFeaturesEnabled
        let pronunciationGeneration = self.pronunciationGeneration
        let admittedSharedFeatures = self.dictationCaptureOptions?.sharedFeatures
        let refiner: PronunciationChunkRefiner?
        if useSharedFeatures {
            refiner = { [weak self] chunk in
                guard let self else { throw CancellationError() }
                return try await self.refineSharedChunk(chunk, references: references, manager: manager, generation: generation)
            }
        } else {
            refiner = nil
        }
        let session = try await manager.makeIncrementalSession(
            source: .microphone,
            pronunciationPrototypes: references.map(\.embedding),
            pronunciationThreshold: profiles.contains { $0.edgeCalibration(enabled: self.sharedFeaturesEnabled) != nil } ? 0.25 : DictionaryPronunciationDecision.minimumSearchScore(profiles: profiles),
            pronunciationRefiner: refiner,
            pronunciationEnabled: {
                if let admittedSharedFeatures { return admittedSharedFeatures }
                return DictionaryMatcherExperiment.sharedFeaturesEnabled && DictionaryMatcherExperiment.generation == pronunciationGeneration
            }
        )
        try self.requireCurrentRecording(generation)
        self.incrementalPronunciationProfiles = references.map(\.profile)
        self.incrementalSession = session
        self.incrementalSharedFeatures = useSharedFeatures
        self.incrementalAcceptedSampleCount = 0
    }

    private func refineSharedChunk(_ chunk: PronunciationChunk, references: [DictionaryPronunciationReferences.Reference], manager: AsrManager, generation: UUID) async throws -> [PronunciationWindowMatch] {
        try self.requireCurrentRecording(generation)
        guard self.sharedFeaturesEnabled else { return [] }
        let result = Self.readable(chunk.result)
        // Repeat only the cheap vector search with the same candidate windows as short dictation.
        let vectors = references.prefix { !ParakeetPronunciationTransfer.supports($0.profile.modelKey) }
        let matches = PronunciationEmbeddingMatcher.allMatches(prototypes: vectors.map(\.embedding), in: chunk.features, threshold: 0.25, windowFrameCounts: vectors.map { reference in
            reference.profile.edgeCalibration(enabled: self.sharedFeaturesEnabled) != nil ? Array(5...32) : PronunciationEmbeddingMatcher.nearbyWindowCounts(around: reference.embedding.sourceFrameCount)
        }).enumerated().flatMap { index, hits in hits.map { PronunciationWindowMatch(prototypeIndex: index, score: $0.score, frameRange: $0.frameRange) } }
        var evidence: [DictionaryAcousticEvidence] = []
        var accepted: Set<TemporalMatchKey> = []
        let refined = try await self.refineEdgeMatches(
            matches,
            profiles: references.map(\.profile),
            samples: chunk.samples,
            manager: manager,
            transcript: result.text,
            timings: result.tokenTimings ?? [],
            evidence: &evidence,
            temporalMatches: &accepted,
            features: chunk.features,
            sharedChunk: true
        )
        try self.requireCurrentRecording(generation)
        self.incrementalSharedEvidence.replace(sampleOffset: chunk.sampleOffset, frameCount: chunk.features.frameCount, evidence: evidence)
        return refined
    }

    func transcribeWithWordTimings(_ samples: [Float]) async throws -> (result: ASRTranscriptionResult, words: [ASRWordTiming]) {
        let generation = self.recordingGeneration
        try await self.refreshAutomaticPronunciationProfiles(warmReferences: false)
        try self.requireCurrentRecording(generation)
        defer { self.scheduleTemporalWarmup() }
        guard let manager = self.finalAsrManager ?? self.streamingAsrManager else {
            throw NSError(
                domain: "FluidAudioProvider",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "ASR manager not initialized"]
            )
        }

        let outcome = try await self.runFinalRecognition(samples, manager: manager, fallback: self.streamingAsrManager, source: "meeting") {
            try await self.transcribeFinalResult(samples, manager: $0)
        }
        let words = Self.meetingWords(for: outcome.result, textMayBeCorrected: outcome.textMayBeCorrected, sampleCount: samples.count)
        return (outcome.result, words)
    }

    /// The provider always keeps the original times for audio lookup. A meeting
    /// may use them as its transcript only when the words are still the same.
    static func meetingWords(for result: ASRTranscriptionResult, textMayBeCorrected: Bool, sampleCount: Int) -> [ASRWordTiming] {
        guard !textMayBeCorrected else { return [] }
        let duration = Double(sampleCount) / 16_000
        guard result.wordTimings.allSatisfy({
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start && $0.end <= duration + 1e-6
        }) else { return [] }
        return result.wordTimings
    }

    static func makeWordTimings(from tokenTimings: [TokenTiming]) -> [ASRWordTiming] {
        var words: [ASRWordTiming] = []
        var text = ""
        var startTime: TimeInterval?
        var endTime: TimeInterval = 0

        func appendCurrentWord() {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let startTime else { return }
            words.append(ASRWordTiming(text: trimmed, start: startTime, end: endTime))
        }

        for timing in tokenTimings {
            let token = timing.token.replacingOccurrences(of: "\u{2581}", with: " ")
            guard !token.isEmpty, token != "<blank>", token != "<pad>" else { continue }

            let startsNewWord = token.first?.isWhitespace == true
            let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else {
                if startsNewWord, !text.isEmpty {
                    appendCurrentWord()
                    text = ""
                    startTime = nil
                    endTime = 0
                }
                continue
            }

            let isStandalonePunctuation = cleaned.allSatisfy { !$0.isLetter && !$0.isNumber }
            let startsNumber = ["-", "+", "#", "№", "−"].contains(cleaned)
            if startsNewWord, !text.isEmpty, !isStandalonePunctuation || startsNumber {
                appendCurrentWord()
                text = ""
                startTime = nil
                endTime = 0
            }

            if startTime == nil {
                startTime = timing.startTime
                endTime = max(timing.endTime, timing.startTime)
            } else if !isStandalonePunctuation {
                endTime = max(endTime, max(timing.endTime, timing.startTime))
            }
            text += startsNewWord ? cleaned : token
        }

        appendCurrentWord()
        return words
    }

    /// Pronunciation matching reads encoder frames against the recording itself, and a full window has no room left.
    static func usesFinalLeadIn(sampleCount: Int, hasPronunciationProfiles: Bool) -> Bool {
        !hasPronunciationProfiles && sampleCount + self.finalLeadInSamples <= self.incrementalChunkingThresholdSamples
    }

    static func withLeadIn(_ samples: [Float]) -> [Float] {
        [Float](repeating: 0, count: self.finalLeadInSamples) + samples
    }

    /// Puts timings back on the recording's own clock after transcribing `withLeadIn(_:)`.
    static func removingLeadIn(from result: ASRResult) -> ASRResult {
        let offset = TimeInterval(Self.finalLeadInSamples) / 16_000
        return ASRResult(
            text: result.text,
            confidence: result.confidence,
            duration: max(0, result.duration - offset),
            processingTime: result.processingTime,
            tokenTimings: result.tokenTimings?.map {
                TokenTiming(
                    token: $0.token,
                    tokenId: $0.tokenId,
                    startTime: max(0, $0.startTime - offset),
                    endTime: max(0, $0.endTime - offset),
                    confidence: $0.confidence
                )
            },
            performanceMetrics: result.performanceMetrics,
            ctcDetectedTerms: result.ctcDetectedTerms,
            ctcAppliedTerms: result.ctcAppliedTerms
        )
    }

    /// Pichi: the text and the times of its words, both without the mark for a sign that the model cannot write.
    static func readable(_ result: ASRResult) -> ASRResult {
        let timings = result.tokenTimings ?? []
        guard result.text.contains(UnknownLetters.mark) || timings.contains(where: { $0.token == UnknownLetters.mark }) else { return result }
        let tokens = UnknownLetters.read(timings.map { $0.token.replacingOccurrences(of: "\u{2581}", with: " ") })
        // A separator has no sound of its own. Carry its boundary to the next real token so
        // both FluidAudio and the transcript start the word at the same acoustic frame.
        var boundary = false
        let readableTimings = zip(timings, tokens).compactMap { timing, token -> TokenTiming? in
            guard !token.isEmpty else { return nil }
            if token.allSatisfy(\.isWhitespace) {
                boundary = true
                return nil
            }
            let word = boundary && token.first?.isWhitespace != true ? " " + token : token
            boundary = false
            return TokenTiming(
                token: word,
                tokenId: timing.tokenId,
                startTime: timing.startTime,
                endTime: timing.endTime,
                confidence: timing.confidence
            )
        }
        return ASRResult(
            text: UnknownLetters.read(result.text),
            confidence: result.confidence,
            duration: result.duration,
            processingTime: result.processingTime,
            tokenTimings: result.tokenTimings == nil ? nil : readableTimings,
            performanceMetrics: result.performanceMetrics,
            ctcDetectedTerms: result.ctcDetectedTerms,
            ctcAppliedTerms: result.ctcAppliedTerms
        )
    }

    private var learningModelKey: String? {
        self.sharedFeaturesEnabled && !self.isWordBoostingActive ? self.pronunciationModelKey : nil
    }

    /// Shared by single-pass and incremental recognition. Only replacements that survive
    /// the dictionary checks can attach a spelling or its exact audio window to the result.
    func finalizingPronunciation(
        for result: ASRResult, matches: [PronunciationWindowMatch], profiles: [PronunciationDictionaryProfile],
        eligibleIDs: Set<UUID>? = nil, temporalMatches: Set<TemporalMatchKey> = [],
        acousticEvidence: [DictionaryAcousticEvidence] = []
    ) -> ASRTranscriptionResult {
        guard !matches.isEmpty else {
            return Self.finalResult(for: result, learningModelKey: self.learningModelKey, acousticOutput: result.text)
        }
        let entries = self.effectiveCustomDictionaryEntries
        var labels = Self.dictionaryLabels(from: entries)
        if let eligibleIDs {
            labels = labels.filter { eligibleIDs.contains($0.key) }
        }
        var acceptedEvidence: [DictionaryAcousticEvidence] = []
        var voiceSpellings: [DictionaryVoiceSpelling] = []
        let corrected = Self.applyPronunciationMatches(
            result: result,
            matches: matches,
            profiles: profiles,
            labels: labels,
            temporalMatches: temporalMatches,
            entries: entries + BuiltInDictionary.entries,
            onAccepted: { id, label, range, frames in
                acceptedEvidence += Self.acceptedAcousticEvidence(
                    acousticEvidence, entryID: id, label: label, wordRange: range, frameRange: frames
                )
            },
            onReplaced: { voiceSpellings.append($0) }
        )
        return Self.finalResult(
            for: result, learningModelKey: self.learningModelKey, acousticOutput: corrected,
            acousticEvidence: acceptedEvidence, voiceSpellings: voiceSpellings
        )
    }

    /// Group tokens once. Audio lookup and dictionary learning both refer to
    /// what was heard, even when pronunciation matching changes the output.
    static func finalResult(
        for result: ASRResult, learningModelKey: String?, acousticOutput: String? = nil,
        acousticEvidence: [DictionaryAcousticEvidence] = [], voiceSpellings: [DictionaryVoiceSpelling] = []
    ) -> ASRTranscriptionResult {
        let timings = result.tokenTimings ?? []
        let words = Self.makeWordTimings(from: timings)
        let alignment: DictionaryLearningAlignment?
        if let learningModelKey, !timings.isEmpty {
            alignment = DictionaryLearningAlignment(
                modelKey: learningModelKey, words: words, originalText: result.text,
                acousticOutput: acousticOutput, acousticEvidence: acousticEvidence, voiceSpellings: voiceSpellings
            )
        } else {
            alignment = nil
        }
        return ASRTranscriptionResult(
            text: acousticOutput ?? result.text,
            confidence: result.confidence,
            parakeetProcessingDurationMilliseconds: Self.parakeetProcessingMilliseconds(for: result),
            dictionaryLearningAlignment: alignment,
            wordTimings: words
        )
    }

    typealias FinalRecognition = (result: ASRTranscriptionResult, textMayBeCorrected: Bool)

    /// Dictation and meeting alignment may retry an actual inference failure once
    /// with the unboosted manager. Neither may revive a cancelled or replaced recording.
    func runFinalRecognition(
        _ samples: [Float], manager: AsrManager, fallback: AsrManager?, source: String,
        recognize: (AsrManager) async throws -> FinalRecognition
    ) async throws -> FinalRecognition {
        let generation = self.recordingGeneration
        try Task.checkCancellation()
        var startedAt = Date().timeIntervalSince1970
        let outcome: FinalRecognition
        let usedFallback: Bool
        do {
            outcome = try await recognize(manager)
            usedFallback = false
        } catch {
            try self.requireCurrentRecording(generation)
            guard !(error is CancellationError), let fallback, fallback !== manager else { throw error }
            DebugLogger.shared.warning(
                "FluidAudioProvider: Final transcription failed (\(error.localizedDescription)), retrying without vocab boost",
                source: "FluidAudioProvider"
            )
            startedAt = Date().timeIntervalSince1970
            outcome = try await recognize(fallback)
            usedFallback = true
        }
        try self.requireCurrentRecording(generation)
        self.logFinalBenchmark(samples: samples, text: outcome.result.text, startedAt: startedAt, usedFallback: usedFallback, source: source)
        return outcome
    }

    private func transcribeFinalResult(
        _ samples: [Float], manager: AsrManager, leadIn: Bool = false
    ) async throws -> FinalRecognition {
        let generation = self.recordingGeneration
        let profiles = self.effectivePronunciationMatchingEnabled ? Self.preparedEdgeProfiles(await self.pronunciationProfiles(), cache: self.edgeReferenceCache, enabled: self.sharedFeaturesEnabled) : []
        try self.requireCurrentRecording(generation)
        let hasProfiles = !profiles.isEmpty || (self.effectivePronunciationMatchingEnabled && !self.pronunciationTransfers.isEmpty)
        if hasProfiles, samples.count > Self.incrementalChunkingThresholdSamples {
            self.resetIncrementalSession()
            try await self.startIncrementalSession(manager: manager)
            return try (await self.transcribeIncrementalFinal(samples), true)
        }
        // Rewritten text leaves timings on the old tokens; realigning would revert corrections.
        let textMayBeCorrected = self.isWordBoostingActive || hasProfiles
        await manager.setPronunciationCustomizationEnabled(hasProfiles)
        do {
            let result: ASRResult
            if leadIn, Self.usesFinalLeadIn(sampleCount: samples.count, hasPronunciationProfiles: hasProfiles) {
                result = try await Self.readable(Self.removingLeadIn(from: manager.transcribe(Self.withLeadIn(samples), source: AudioSource.microphone)))
            } else {
                result = try await Self.readable(manager.transcribe(self.meetingInferenceSamples(samples), source: AudioSource.microphone))
            }
            let features = await manager.consumePronunciationEncoderFeatures()
            await manager.setPronunciationCustomizationEnabled(false)
            guard self.sharedFeaturesEnabled, let features, hasProfiles else {
                return (Self.finalResult(for: result, learningModelKey: self.learningModelKey), textMayBeCorrected)
            }
            let references = try await self.matchingReferences(profiles, hiddenSize: features.hiddenSize)
            try self.requireCurrentRecording(generation)
            // Transfer prototypes are appended only for FluidAudio's incremental capture contract.
            // Their matches come exclusively from the existing batched temporal search below.
            let vectors = references.prefix { !ParakeetPronunciationTransfer.supports($0.profile.modelKey) }
            let matches = PronunciationEmbeddingMatcher.allMatches(
                prototypes: vectors.map(\.embedding),
                in: features,
                threshold: vectors.contains { $0.profile.edgeCalibration(enabled: self.sharedFeaturesEnabled) != nil } ? 0.25 : DictionaryPronunciationDecision.minimumSearchScore(profiles: profiles),
                windowFrameCounts: vectors.map { reference in
                    reference.profile.edgeCalibration(enabled: self.sharedFeaturesEnabled) != nil ? Array(5...32) : PronunciationEmbeddingMatcher.nearbyWindowCounts(around: reference.embedding.sourceFrameCount)
                }
            ).enumerated().flatMap { index, hits in
                hits.map { PronunciationWindowMatch(prototypeIndex: index, score: $0.score, frameRange: $0.frameRange) }
            }
            var acousticEvidence: [DictionaryAcousticEvidence] = []
            var temporalMatches: Set<TemporalMatchKey> = []
            let refined = try await self.refineEdgeMatches(
                matches,
                profiles: references.map(\.profile),
                samples: samples,
                manager: manager,
                transcript: result.text,
                timings: result.tokenTimings ?? [],
                evidence: &acousticEvidence,
                temporalMatches: &temporalMatches,
                features: features
            )
            let final = self.finalizingPronunciation(
                for: result, matches: self.sharedFeaturesEnabled ? refined : [], profiles: references.map(\.profile),
                temporalMatches: temporalMatches, acousticEvidence: acousticEvidence
            )
            return (final, textMayBeCorrected)
        } catch {
            _ = await manager.consumePronunciationEncoderFeatures()
            await manager.setPronunciationCustomizationEnabled(false)
            throw error
        }
    }

    private func encodeEdge(_ samples: [Float], manager: AsrManager) async throws -> PronunciationEmbedding {
        let end = min(samples.count, max(1, Int((Double(samples.count) / 1280).rounded()) * 1280))
        return try await manager.pronunciationEmbedding(audioSamples: samples, focalSampleRange: 0..<end)
    }

    /// Final matching only reads prepared values. Incomplete legacy profiles wait for background warming.
    static func preparedEdgeProfiles(_ profiles: [PronunciationDictionaryProfile], cache: [UUID: PronunciationEmbedding], enabled: Bool = DictionaryMatcherExperiment.sharedFeaturesEnabled) -> [PronunciationDictionaryProfile] {
        guard enabled else { return [] }
        return profiles.compactMap { profile in
            if profile.hasOriginalAudio || !profile.hasTemporalRecordings { return profile }
            var prepared = profile
            for index in prepared.enrollments.indices {
                if prepared.enrollments[index].edgeEmbedding != nil { continue }
                guard let id = prepared.enrollments[index].inspectionID, let embedding = cache[id] else { return nil }
                prepared.enrollments[index].edgeEmbedding = embedding.values
                prepared.enrollments[index].edgeFrameCount = embedding.sourceFrameCount
            }
            return prepared.edgeCalibration(enabled: enabled) == nil ? nil : prepared
        }
    }

    private func warmEdgeProfile(_ profile: PronunciationDictionaryProfile, manager: AsrManager, generation: String) async throws {
        guard !profile.hasOriginalAudio else { return }
        for capture in profile.enrollments where capture.edgeEmbedding == nil {
            try Task.checkCancellation()
            guard self.sharedFeaturesEnabled,
                  generation == self.pronunciationGeneration,
                  let id = capture.inspectionID else { return }
            if self.edgeReferenceCache[id] != nil { continue }
            guard self.edgeReferenceCache.count < 512 else { return }
            let audio = try await self.pronunciationInspection(for: id)
            guard let range = DictionaryPronunciationExperiment.trimmedRange(Array(audio.samples.prefix(audio.recordedSampleCount))) else { return }
            let embedding = try await self.encodeEdge(Array(audio.samples[range]), manager: manager)
            try Task.checkCancellation()
            guard self.sharedFeaturesEnabled,
                  generation == self.pronunciationGeneration else { return }
            self.edgeReferenceCache[id] = embedding
        }
    }

    // Carry both frame decisions and exact accepted evidence through this bounded refinement pass.
    // swiftlint:disable:next function_parameter_count
    private func refineEdgeMatches(
        _ matches: [PronunciationWindowMatch],
        profiles: [PronunciationDictionaryProfile],
        samples: [Float],
        manager: AsrManager,
        transcript: String,
        timings: [TokenTiming],
        evidence: inout [DictionaryAcousticEvidence],
        temporalMatches: inout Set<TemporalMatchKey>,
        features: EncoderFeatureSequence? = nil,
        sharedChunk: Bool = false
    ) async throws -> [PronunciationWindowMatch] {
        guard self.sharedFeaturesEnabled, let features else { return [] }
        let pronunciationGeneration = self.pronunciationGeneration
        var output: [PronunciationWindowMatch] = []
        let words = WordAudioChunkExtractor.words(from: timings)
        let wordIndex = WordAudioOverlapIndex(words: words)
        let compareNegatives = self.compareNegativeExamples
        let collectNegatives = self.collectNegativeExamples
        let negativeRevision = compareNegatives ? await self.negativeRevision() : nil
        // Words recorded in the Add Word screen: slide each recording along the whole dictation.
        // This does not depend on the averaged-window shortlist, which misses words said differently in a sentence.
        let query = DictionaryStampMatcher.prepare(DictionaryMatchFrames(hiddenSize: features.hiddenSize, values: features.values))
        if self.pronunciationTransfers.isEmpty {
            try await self.waitForTemporalReferences(profiles, transfers: [])
        }
        var stampedProfiles = Set<String>()
        var stamped: [(index: Int, profile: PronunciationDictionaryProfile, referenceKey: String, references: [DictionaryMatchFrames])] = []
        let transfers = self.transfersByProfile
        for (index, profile) in profiles.enumerated() {
            let transfer = transfers[profile.id]
            guard transfer != nil || profile.hasTemporalRecordings else { continue }
            let referenceKey = transfer?.sourceKey ?? DictionaryNegativeEvidenceResolver.profileKey(profile)
            guard stampedProfiles.insert(referenceKey).inserted,
                  let references = self.temporalReferenceCache[transfer?.cacheKey ?? referenceKey] else { continue }
            stamped.append((index, profile, referenceKey, references))
        }
        // One comparison for every recorded word at once; per word it costs a fraction of a millisecond.
        let stampHits = query.map { DictionaryStampMatcher.hits(words: stamped.map(\.references), in: $0) } ?? []
        for (word, hits) in zip(stamped, stampHits) {
            try Task.checkCancellation()
            let (index, profile, referenceKey, references) = word
            // Old isolated-query negatives must not be compared with sentence-context queries.
            let targetSuffix = profile.modelKey == self.pronunciationModelKey ? "" : ":" + self.pronunciationModelKey
            let suffix = ":shared-features-v1" + targetSuffix
            let evidenceKey = referenceKey + suffix
            let keys = transfers[profile.id]?.vetoKeys ?? [referenceKey]
            let negatives = compareNegatives && !hits.isEmpty
                ? try await self.negativeFrames(entryID: profile.dictionaryEntryID, keys: keys, suffix: suffix) : []
            for hit in hits {
                let indices = wordIndex.substantiallyOverlappingWordIndices(
                    startTime: Double(hit.frames.lowerBound) * 0.08,
                    endTime: Double(hit.frames.upperBound) * 0.08,
                    minimumOverlapRatio: 0
                )
                guard let first = indices.first, let last = indices.last else { continue }
                let hitFrames = DictionaryMatchFrames(
                    hiddenSize: features.hiddenSize,
                    values: Array(features.values[(hit.frames.lowerBound * features.hiddenSize)..<(hit.frames.upperBound * features.hiddenSize)])
                )
                if compareNegatives {
                    let allowed = await DictionaryExperimentalMatcher.compareNegative(query: hitFrames, references: references, negatives: negatives)
                    if !allowed, self.compareNegativeExamples,
                       await self.negativeRevision() == negativeRevision { continue }
                }
                try Task.checkCancellation()
                guard self.sharedFeaturesEnabled else { continue }
                temporalMatches.insert(TemporalMatchKey(prototypeIndex: index, frameRange: hit.frames))
                output.append(PronunciationWindowMatch(prototypeIndex: index, score: 1 - hit.distance, frameRange: hit.frames))
                if collectNegatives, self.collectNegativeExamples {
                    evidence.append(DictionaryAcousticEvidence(
                        id: UUID(),
                        entryID: profile.dictionaryEntryID,
                        label: profile.label,
                        profileKey: evidenceKey,
                        modelKey: self.pronunciationModelKey,
                        sourceWordRange: first..<(last + 1),
                        frames: hitFrames,
                        matchFrameRange: hit.frames
                    ))
                }
                DebugLogger.shared.info(
                    "DICTIONARY_STAMP_MATCH distance=\(String(format: "%.3f", hit.distance)) frames=\(hit.frames.lowerBound)-\(hit.frames.upperBound)",
                    source: "PronunciationMatching"
                )
            }
        }
        output += try self.correctionMatches(matches, profiles: profiles, words: words, wordIndex: wordIndex, entries: self.effectiveCustomDictionaryEntries + BuiltInDictionary.entries)
        return self.sharedFeaturesEnabled && self.pronunciationGeneration == pronunciationGeneration ? output : []
    }

    func correctionMatches(
        _ matches: [PronunciationWindowMatch], profiles: [PronunciationDictionaryProfile],
        words: [TimedTranscriptWord], wordIndex: WordAudioOverlapIndex, entries: [SettingsStore.CustomDictionaryEntry]
    ) throws -> [PronunciationWindowMatch] {
        lazy var claimed = DictionaryAudioSpan.textClaimed(words: words.map(\.text), entries: entries)
        var output: [PronunciationWindowMatch] = []
        var used: [Int: [Range<Int>]] = [:]
        for match in matches.sorted(by: { $0.score > $1.score }) {
            try Task.checkCancellation()
            guard self.sharedFeaturesEnabled else { break }
            guard profiles.indices.contains(match.prototypeIndex), match.score.isFinite,
                  (used[match.prototypeIndex]?.count ?? 0) < 3 else { continue }
            let profile = profiles[match.prototypeIndex]
            let range = match.frameRange
            guard !ParakeetPronunciationTransfer.supports(profile.modelKey), !profile.hasTemporalRecordings,
                  match.score >= DictionaryPronunciationDecision.minimumScore(for: profile),
                  !(used[match.prototypeIndex] ?? []).contains(where: { $0.overlaps(range) }) else { continue }
            // Score the complete overlapping transcript span, never just the prefix of a split word.
            let indices = wordIndex.substantiallyOverlappingWordIndices(
                startTime: Double(match.frameRange.lowerBound) * 0.08,
                endTime: Double(match.frameRange.upperBound) * 0.08,
                minimumOverlapRatio: 0
            )
            guard !indices.isEmpty else { continue }
            let heard = indices.map { words[$0].text }.joined(separator: " ")
            guard DictionaryPronunciationDecision.accepts(score: match.score, heardText: heard, profile: profile) else { continue }
            // A high score for an existing text rule cannot reserve an audio slot.
            let covered = wordIndex.substantiallyOverlappingWordIndices(
                startTime: Double(range.lowerBound) * 0.08, endTime: Double(range.upperBound) * 0.08
            )
            guard !covered.isEmpty, covered.allSatisfy({ !claimed.contains($0) }) else { continue }
            if covered != indices {
                let finalText = covered.map { words[$0].text }.joined(separator: " ")
                guard DictionaryPronunciationDecision.accepts(score: match.score, heardText: finalText, profile: profile) else { continue }
            }
            // Only accepted occurrences count. An unknown variant can score above
            // a known one while still falling short of its stricter threshold.
            used[match.prototypeIndex, default: []].append(range)
            output.append(match)
        }
        return output
    }

    /// Reuse the exact sentence frames covering the selected PCM span; never run inference here.
    static func sharedPronunciationFrames(_ features: EncoderFeatureSequence, sampleRange: Range<Int>) -> DictionaryMatchFrames? {
        guard features.hiddenSize > 0, features.frameCount > 0,
              features.values.count == features.hiddenSize * features.frameCount,
              sampleRange.lowerBound >= 0, !sampleRange.isEmpty else { return nil }
        let first = sampleRange.lowerBound / 1280
        let last = min(features.frameCount, (sampleRange.upperBound + 1279) / 1280)
        guard first < last else { return nil }
        let frames = DictionaryMatchFrames(hiddenSize: features.hiddenSize, values: Array(features.values[(first * features.hiddenSize)..<(last * features.hiddenSize)]))
        return frames.isValid ? frames : nil
    }

    #if DEBUG
    /// Test synchronization observes actual preparation; it never starts inference itself.
    var pronunciationReferencePreparationTask: Task<Void, Never>? {
        self.temporalWarmTask
    }

    var pronunciationWarmupProfileCount: Int { self.pronunciationProfilesToWarm.count + self.pronunciationTransfers.count }

    func hasCachedReferences(for profile: PronunciationDictionaryProfile) -> Bool {
        self.temporalReferenceCache[DictionaryNegativeEvidenceResolver.profileKey(profile)] != nil
            || self.pronunciationTransfers.contains { $0.source == profile && self.temporalReferenceCache[$0.cacheKey] != nil }
            || profile.enrollments.compactMap(\.inspectionID).contains { self.edgeReferenceCache[$0] != nil }
    }

    var pronunciationReferencesReady: Bool {
        self.pronunciationWarmupProfileCount > 0
            && self.pronunciationTransfers.allSatisfy { self.temporalReferenceCache[$0.cacheKey] != nil }
            && self.pronunciationProfilesToWarm.allSatisfy { self.temporalReferenceCache[$0.key] != nil }
            && Self.preparedEdgeProfiles(self.pronunciationProfilesToWarm.map(\.profile), cache: self.edgeReferenceCache, enabled: self.sharedFeaturesEnabled).count == self.pronunciationProfilesToWarm.count
    }
    #endif

    private func savedPronunciationProfiles() async -> [PronunciationDictionaryProfile] {
        let stored = await self.storedPronunciationProfiles(hiddenSize: self.temporalModels?.version.encoderHiddenSize)
        return Self.matchingProfiles(stored, entries: self.effectiveCustomDictionaryEntries, includeManual: self.explicitPronunciationMatchingEnabled)
    }

    /// A short dictation can finish without ever requesting a streaming preview.
    func prepareSavedPronunciations() {
        guard self.isReady, self.meetingOptions == nil else { return }
        self.enqueueTemporalWarmup(.saved)
    }

    private func scheduleTemporalWarmup() {
        let profiles = self.pronunciationProfilesToWarm
        guard self.temporalReferenceCache.needsWarmup(profiles, transfers: self.pronunciationTransfers, edges: self.edgeReferenceCache) else { return }
        self.enqueueTemporalWarmup(.active(profiles))
    }

    /// Coalesce saves in the existing worker. An older recording must not replace a pending store read.
    private func enqueueTemporalWarmup(_ source: WarmupSource) {
        guard self.sharedFeaturesEnabled, let models = self.temporalModels else { return }
        let generation = self.pronunciationGeneration
        if let pending = self.temporalWarmRequest, pending.generation == generation, case .saved = pending.source { return }
        self.temporalWarmRequest = (source, generation)
        guard self.temporalWarmTask == nil else { return }
        self.temporalWarmTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.temporalWarmTask = nil }
            while let request = self.temporalWarmRequest, !Task.isCancelled {
                self.temporalWarmRequest = nil
                let references: [NativeReference]
                switch request.source {
                case let .active(active):
                    references = active
                case .saved:
                    let profiles = await self.savedPronunciationProfiles()
                    let transfers = await self.transfers(supplementing: profiles)
                    guard !Task.isCancelled, self.sharedFeaturesEnabled,
                          request.generation == self.pronunciationGeneration else { continue }
                    self.updatePronunciationReferences(profiles, transfers: transfers)
                    references = self.pronunciationProfilesToWarm
                }
                let transfers = self.pronunciationTransfers
                for (profile, key) in references {
                    guard !Task.isCancelled, self.sharedFeaturesEnabled,
                          request.generation == self.pronunciationGeneration else { break }
                    _ = try? await self.temporalReferences(profile, key: key, models: models)
                    if self.temporalReferenceCache[key] != nil, let manager = self.finalAsrManager ?? self.streamingAsrManager {
                        try? await self.warmEdgeProfile(profile, manager: manager, generation: request.generation)
                    }
                }
                for transfer in transfers {
                    guard !Task.isCancelled, self.sharedFeaturesEnabled,
                          request.generation == self.pronunciationGeneration else { break }
                    try? await self.warmTransfer(transfer, models: models, generation: request.generation)
                }
            }
        }
    }

    private func temporalReferences(_ profile: PronunciationDictionaryProfile, key: String, models: AsrModels) async throws -> [DictionaryMatchFrames] {
        guard self.sharedFeaturesEnabled else { return [] }
        guard profile.modelKey == self.pronunciationModelKey ||
            ParakeetSpeechModelCatalog.sharesPronunciationFamily(profile.modelKey, with: self.pronunciationModelKey),
            profile.enrollments.allSatisfy({ $0.modelKey == profile.modelKey })
        else { throw PronunciationDictionaryStoreError.outdatedModelRevision }
        if let cached = self.temporalReferenceCache[key] { return cached }
        guard profile.hasTemporalRecordings else { return [] }
        // Reserve a worst-case three-reference slot before encoding. Stable admission avoids
        // repeatedly evicting and encoding words when the active dictionary exceeds the budget.
        let reservation = 3 * 192 * 1024 * MemoryLayout<Float>.size
        guard self.temporalReferenceCache.canFit(reservation) else { return [] }
        let pronunciationGeneration = self.pronunciationGeneration
        var result: [DictionaryMatchFrames] = []
        for capture in profile.matchingEnrollments {
            try Task.checkCancellation()
            guard self.sharedFeaturesEnabled,
                  pronunciationGeneration == self.pronunciationGeneration else { return [] }
            let samples: [Float]
            if let id = capture.inspectionID {
                let audio = try await self.pronunciationInspection(for: id)
                let recorded = Array(audio.samples.prefix(audio.recordedSampleCount))
                // Encode the whole recording, then keep only the word's frames. The word keeps its
                // natural surroundings for the encoder, and the reference excludes silence and noise.
                if let word = DictionaryPronunciationExperiment.wordRange(recorded, words: audio.words),
                   recorded.count <= 240_000
                {
                    let encoded = try await DictionaryTemporalEncoder.encode(recorded, models: models)
                    guard let frames = Self.spokenFrames(encoded, recorded: recorded, word: word) else { return [] }
                    result.append(frames)
                    continue
                }
                samples = recorded
            } else if capture.originalAudioID != nil {
                samples = try await self.pronunciationOriginalAudio(for: capture, entryID: profile.dictionaryEntryID)
            } else { return [] }
            guard let range = DictionaryPronunciationExperiment.trimmedRange(samples) else { return [] }
            try result.append(await DictionaryTemporalEncoder.encode(Array(samples[range]), models: models))
        }
        try Task.checkCancellation()
        guard self.sharedFeaturesEnabled,
              pronunciationGeneration == self.pronunciationGeneration else { return [] }
        guard self.temporalReferenceCache.insert(result, for: key) else { return [] }
        return result
    }

    /// Encode with the recorded context, retain only the selected word. Both
    /// native and transferred inspections use the target encoder's 80 ms clock.
    nonisolated static func spokenFrames(_ encoded: DictionaryMatchFrames, recorded: [Float], word: Range<Int>) -> DictionaryMatchFrames? {
        guard encoded.isValid, word.lowerBound >= 0, !word.isEmpty, word.upperBound <= recorded.count else { return nil }
        let first = min(encoded.count - 1, word.lowerBound / 1280)
        let last = min(encoded.count, max(first + 1, (word.upperBound + 1279) / 1280))
        let hidden = encoded.hiddenSize
        let spoken = DictionaryPronunciationExperiment.spokenFrames(recorded, frames: first..<last)
        return DictionaryMatchFrames(hiddenSize: hidden, values: spoken.flatMap { encoded.values[($0 * hidden)..<(($0 + 1) * hidden)] })
    }

    private func makeEnrollment(
        result: ASRResult,
        features: EncoderFeatureSequence?,
        samples: [Float],
        keepAudio: Bool
    ) -> PronunciationEnrollmentCapture? {
        guard let features,
              let timings = result.tokenTimings,
              let first = timings.first,
              let last = timings.last
        else { return nil }
        let start = max(0, Int(floor(first.startTime / features.frameDuration)))
        let end = min(features.frameCount, Int(ceil(last.endTime / features.frameDuration)))
        guard start < end,
              let embedding = PronunciationEmbeddingMatcher.embedding(from: features, frameRange: start..<end)
        else { return nil }
        var capture = PronunciationEnrollmentCapture(
            values: embedding.values,
            sourceFrameCount: embedding.sourceFrameCount,
            modelKey: self.pronunciationModelKey
        )
        if keepAudio, samples.count <= 16_000 * 15 {
            capture.pendingInspection = DictionaryAudioInspection(
                samples: samples,
                recordedSampleCount: samples.count,
                frames: [.init(offset: 0, frameDuration: features.frameDuration, hiddenSize: features.hiddenSize, values: features.values)],
                words: WordAudioChunkExtractor.words(from: timings).map { .init(text: $0.text, start: $0.startTime, end: $0.endTime) },
                selectedStart: Double(start) * features.frameDuration,
                selectedEnd: Double(end) * features.frameDuration
            )
        }
        return capture
    }

    /// Keep the selected acoustic hit's identity while aligning its rough word times to the final replacement.
    static func acceptedAcousticEvidence(
        _ evidence: [DictionaryAcousticEvidence], entryID: UUID, label: String, wordRange: Range<Int>, frameRange: Range<Int>
    ) -> [DictionaryAcousticEvidence] {
        // Overlapping chunks may find the same word at the same absolute frames.
        // Keep the text but never feed back an arbitrary chunk's feature vector.
        var selected: DictionaryAcousticEvidence?
        for item in evidence where item.entryID == entryID && item.matchFrameRange == frameRange {
            guard selected == nil else { return [] }
            selected = item
        }
        guard let selected else { return [] }
        return [selected.aligned(to: wordRange, label: label)]
    }

    static func applyPronunciationMatches(
        result: ASRResult,
        matches: [PronunciationWindowMatch],
        profiles: [PronunciationDictionaryProfile],
        labels: [UUID: String],
        temporalMatches: Set<TemporalMatchKey> = [],
        entries: [SettingsStore.CustomDictionaryEntry] = [],
        onAccepted: ((UUID, String, Range<Int>, Range<Int>) -> Void)? = nil,
        onReplaced: ((DictionaryVoiceSpelling) -> Void)? = nil
    ) -> String {
        guard let timings = result.tokenTimings else { return result.text }
        let words = WordAudioChunkExtractor.words(from: timings)
        guard !words.isEmpty else { return result.text }

        let wordIndex = WordAudioOverlapIndex(words: words)
        // The text layer runs after this and owns every word a saved spelling already covers.
        let textClaimed = DictionaryAudioSpan.textClaimed(words: words.map(\.text), entries: entries)

        struct Candidate {
            let entryID: UUID
            let label: String
            let score: Float
            let wordIndices: [Int]
            let frameRange: Range<Int>
        }
        var candidates: [Candidate] = []
        for match in matches {
            guard match.score.isFinite,
                  profiles.indices.contains(match.prototypeIndex),
                  let label = labels[profiles[match.prototypeIndex].dictionaryEntryID],
                  !match.frameRange.isEmpty, match.frameRange.lowerBound >= 0
            else { continue }
            let startTime = Double(match.frameRange.lowerBound) * 0.08
            let endTime = Double(match.frameRange.upperBound) * 0.08
            let profile = profiles[match.prototypeIndex]
            let temporalAccepted = temporalMatches.contains(TemporalMatchKey(prototypeIndex: match.prototypeIndex, frameRange: match.frameRange))
            if ParakeetPronunciationTransfer.supports(profile.modelKey) {
                guard temporalAccepted, profile.label == label else { continue }
            }
            let indices: [Int]
            if temporalAccepted {
                // Recognizer word times are rough, so start from every word the match touches and
                // settle on the whole run of free words that looks most like this word.
                let touched = wordIndex.substantiallyOverlappingWordIndices(startTime: startTime, endTime: endTime, minimumOverlapRatio: 0)
                let spellings = entries.first { $0.id == profile.dictionaryEntryID }?.triggers ?? []
                let targets = [label] + spellings
                guard let run = DictionaryAudioSpan.span(words: words.map(\.text), touched: touched, claimed: textClaimed, targets: targets)
                else { continue }
                // Grey zone: the sound is close but not certain, so the words must also look like the word.
                if 1 - match.score >= DictionaryStampMatcher.sureDistance,
                   DictionaryAudioSpan.resemblance(words: words.map(\.text), run: run, targets: targets)
                   < DictionaryAudioSpan.greyZoneMinimumResemblance
                { continue }
                indices = Array(run)
            } else {
                indices = wordIndex.substantiallyOverlappingWordIndices(startTime: startTime, endTime: endTime)
                guard indices.allSatisfy({ !textClaimed.contains($0) }) else { continue }
            }
            guard !indices.isEmpty else { continue }
            let heard = indices.map { words[$0].text }.joined(separator: " ")
            guard temporalAccepted || DictionaryPronunciationDecision.accepts(score: match.score, heardText: heard, profile: profile) else { continue }
            var correctedLabel = label
            if profile.hasOriginalAudio {
                guard profile.label.caseInsensitiveCompare(label) == .orderedSame else { continue }
                correctedLabel = DictionaryPronunciationDecision.labelPreservingPossessive(
                    label, heardText: heard, profile: profile
                )
            }
            candidates.append(Candidate(entryID: profile.dictionaryEntryID, label: correctedLabel, score: match.score, wordIndices: indices, frameRange: match.frameRange))
        }

        var leaders: [Int: [(label: String, score: Float)]] = [:]
        let sortedCandidates = candidates.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.wordIndices.first != $1.wordIndices.first { return ($0.wordIndices.first ?? 0) < ($1.wordIndices.first ?? 0) }
            return $0.label < $1.label
        }
        // Only the two strongest distinct labels per word are needed for a confidence margin.
        for candidate in sortedCandidates {
            let label = candidate.label.lowercased()
            for index in candidate.wordIndices {
                var top = leaders[index] ?? []
                if top.count < 2, !top.contains(where: { $0.label == label }) {
                    top.append((label, candidate.score))
                    leaders[index] = top
                }
            }
        }
        var claimed = Set<Int>()
        var accepted: [Candidate] = []
        for candidate in sortedCandidates {
            guard candidate.wordIndices.allSatisfy({ !claimed.contains($0) }) else { continue }
            let label = candidate.label.lowercased()
            let ambiguous = candidate.wordIndices.contains { index in
                (leaders[index] ?? []).contains { $0.label != label && $0.score > candidate.score - 0.05 }
            }
            guard !ambiguous else { continue }
            accepted.append(candidate)
            claimed.formUnion(candidate.wordIndices)
        }
        guard !accepted.isEmpty else { return result.text }

        let replacements = accepted.compactMap { candidate -> PronunciationTextReplacement? in
            guard let first = candidate.wordIndices.first, let last = candidate.wordIndices.last else { return nil }
            let heard = candidate.wordIndices.map { words[$0].text }.joined(separator: " ")
            if DictionaryNegativeEvidenceResolver.normalized(heard) != DictionaryNegativeEvidenceResolver.normalized(candidate.label) {
                onAccepted?(candidate.entryID, candidate.label, first..<(last + 1), candidate.frameRange)
                onReplaced?(DictionaryVoiceSpelling(entryID: candidate.entryID, label: candidate.label, spelling: heard))
            }
            return PronunciationTextReplacement(wordRange: first...last, label: candidate.label)
        }
        return Self.applyingPronunciationReplacements(
            to: result.text,
            wordTexts: words.map(\.text),
            replacements: replacements
        )
    }

    static func applyingPronunciationReplacements(
        to text: String,
        wordTexts: [String],
        replacements: [PronunciationTextReplacement]
    ) -> String {
        DictionaryTranscriptReplacement.apply(
            to: text,
            wordTexts: wordTexts,
            replacements: replacements.map { .init(wordRange: $0.wordRange, label: $0.label) }
        )
    }

    private func logFinalBenchmark(
        samples: [Float],
        text: String,
        startedAt: TimeInterval,
        usedFallback: Bool,
        source: String = "full"
    ) {
        guard DebugLogger.diagnosticsEnabled else { return }
        let elapsedMs = Int(((Date().timeIntervalSince1970 - startedAt) * 1000).rounded())
        let audioMs = Int((Double(samples.count) / 16_000.0 * 1000).rounded())
        let rtf = audioMs > 0 ? Double(elapsedMs) / Double(audioMs) : 0
        DebugLogger.shared.debug(
            """
            ASR_BENCH provider_final_done samples=\(samples.count) audioMs=\(audioMs) \
            elapsedMs=\(elapsedMs) textChars=\(text.trimmingCharacters(in: .whitespacesAndNewlines).count) \
            rtf=\(String(format: "%.3f", rtf)) fallback=\(usedFallback) source=\(source)
            """,
            source: "ASRBenchmark"
        )
    }

    private func logStreamingBenchmark(
        sampleCount: Int,
        text: String,
        startedAt: TimeInterval,
        inputSampleCount: Int
    ) {
        guard DebugLogger.diagnosticsEnabled else { return }
        let elapsedMs = Int(((Date().timeIntervalSince1970 - startedAt) * 1000).rounded())
        let audioMs = Int((Double(sampleCount) / 16_000.0 * 1000).rounded())
        let rtf = audioMs > 0 ? Double(elapsedMs) / Double(audioMs) : 0
        DebugLogger.shared.debug(
            """
            ASR_BENCH provider_streaming_delta_done samples=\(sampleCount) inputSamples=\(inputSampleCount) \
            audioMs=\(audioMs) elapsedMs=\(elapsedMs) textChars=\(text.count) \
            rtf=\(String(format: "%.3f", rtf))
            """,
            source: "ASRBenchmark"
        )
    }

    func modelsExistOnDisk() -> Bool {
        let selectedModel = self.resolvedSpeechModel
        switch selectedModel {
        case .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
            return SpeechModelInstallationSnapshot.shared.isInstalled(modelID: selectedModel.id)
        case .parakeetTDT, .parakeetTDTv2:
            return selectedModel.isInstalled
        default:
            return false
        }
    }

    /// Preparation uses a fresh off-main check; synchronous consumers only read
    /// the event-refreshed installation snapshot for hosted compact models.
    func refreshModelsExistOnDiskAsync() async throws -> Bool {
        let model = self.resolvedSpeechModel
        guard let descriptor = model.parakeetDescriptor, descriptor.archiveURL != nil else {
            return self.modelsExistOnDisk()
        }
        let installed = try await SpeechModelInstallationSnapshot.scan([
            .init(modelID: model.id, kind: .parakeet(descriptor)),
        ])
        try Task.checkCancellation()
        return installed.contains(model.id)
    }

    var preservesInstalledCompactWeights: Bool {
        [.fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro].contains(self.resolvedSpeechModel)
    }

    var shouldClearCacheAfterCancellation: Bool {
        // Hosted downloads own their unpublished temporary files. A later load
        // cancellation must retain the verified, atomically published model.
        self.meetingConfiguration?.asrArtifactDirectory == nil && self.resolvedSpeechModel.parakeetDescriptor?.archiveURL == nil
    }

    func releaseResidency() async {
        self.automaticPronunciationProfiles = []
        self.didLoadAutomaticPronunciationProfiles = false
        self.recordingGeneration = UUID()
        self.resetIncrementalSession()
        // Refuse saves while the old warmup is joining.
        self.isReady = false
        self.temporalWarmRequest = nil
        let warmTask = self.temporalWarmTask
        warmTask?.cancel()
        await warmTask?.value
        let streamingManager = self.streamingAsrManager
        let finalManager = self.finalAsrManager
        self.streamingAsrManager = nil
        self.finalAsrManager = nil
        self.temporalModels = nil
        self.pronunciationProfilesToWarm = []
        self.preparedPronunciationGeneration = nil
        self.pronunciationTransfers = []
        self.edgeReferenceCache.removeAll()
        self.temporalReferenceCache.removeAll()
        self.isWordBoostingActive = false
        self.boostedVocabularyTermsCount = 0
        self.boostedTermLookup = []
        await streamingManager?.cleanup()
        if let finalManager, finalManager !== streamingManager { await finalManager.cleanup() }
    }

    func clearCache() async throws {
        let selectedModel = self.resolvedSpeechModel
        await self.releaseResidency()

        guard let descriptor = selectedModel.parakeetDescriptor else {
            throw NSError(domain: "FluidAudioProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "Choose a supported Parakeet model."])
        }
        #if DEBUG
        let directory = self.modelCacheRootForTesting.map { descriptor.cacheDirectory(in: $0) }
            ?? descriptor.cacheDirectory(in: AppBrand.modelsDirectory)
        #else
        let directory = descriptor.cacheDirectory(in: AppBrand.modelsDirectory)
        #endif
        try await Task.detached(priority: .userInitiated) {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }.value
        DebugLogger.shared.info("FluidAudioProvider: Deleted cache for \(selectedModel.displayName)", source: "FluidAudioProvider")
    }

    /// Provides direct access to the underlying AsrManager for advanced use cases
    /// (e.g., MeetingTranscriptionService sharing)
    var underlyingManager: AsrManager? {
        return self.streamingAsrManager
    }

    func detectBoostedTerms(in text: String, limit: Int = 2) -> [String] {
        guard self.isWordBoostingActive, !self.boostedTermLookup.isEmpty else { return [] }
        let normalizedText = " \(Self.normalizeForLookup(text)) "
        guard normalizedText.count > 2 else { return [] }

        var hits: [String] = []
        hits.reserveCapacity(min(limit, 2))
        for candidate in self.boostedTermLookup where normalizedText.contains(" \(candidate) ") {
            hits.append(candidate)
            if hits.count >= limit {
                break
            }
        }
        return hits
    }

    private static func makeBoostedTermLookup(from terms: [CustomVocabularyTerm]) -> [String] {
        var unique: Set<String> = []
        unique.reserveCapacity(terms.count * 2)
        for term in terms {
            let normalized = self.normalizeForLookup(term.text)
            if !normalized.isEmpty {
                unique.insert(normalized)
            }
            for alias in term.aliases ?? [] {
                let normalizedAlias = self.normalizeForLookup(alias)
                if !normalizedAlias.isEmpty {
                    unique.insert(normalizedAlias)
                }
            }
        }
        return unique.sorted { lhs, rhs in
            if lhs.count == rhs.count {
                return lhs < rhs
            }
            return lhs.count > rhs.count
        }
    }

    private static func normalizeForLookup(_ text: String) -> String {
        let lowercase = text.lowercased()
        let words = lowercase
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        return words.joined(separator: " ")
    }
}

extension FluidAudioProvider {
    private func negativeRevision() async -> UUID {
        if let capture = self.dictationCaptureOptions { return capture.negatives?.revision ?? capture.leaseID }
        return await DictionaryNegativeExampleStore.shared.revision()
    }
    private func negativeFrames(entryID: UUID, profileKey: String, modelKey: String) async -> [DictionaryMatchFrames] {
        if let capture = self.dictationCaptureOptions {
            return capture.negatives?.frames(entryID: entryID, profileKey: profileKey, modelKey: modelKey) ?? []
        }
        return await DictionaryNegativeExampleStore.shared.frames(entryID: entryID, profileKey: profileKey, modelKey: modelKey)
    }

    private func negativeFrames(entryID: UUID, keys: Set<String>, suffix: String) async throws -> [DictionaryMatchFrames] {
        var result: [DictionaryMatchFrames] = []
        for key in keys.sorted() {
            try Task.checkCancellation()
            result += await self.negativeFrames(entryID: entryID, profileKey: key + suffix, modelKey: self.pronunciationModelKey)
        }
        return result
    }

    private func admitPronunciations(
        leaseID: UUID, modelKey: String, enhancements: FluidAudioProviderEnhancementOptions, automaticLearning: Bool
    ) throws -> PronunciationDictionaryStore.CaptureRead {
        let labels = Self.dictionaryLabels(from: enhancements.customDictionaryEntries)
        return try self.pronunciationStore.admitCaptureRead(
            leaseID: leaseID,
            modelKey: modelKey,
            entryIDs: Set(labels.keys),
            includingSharedFamilies: true,
            transfer: { source in
                guard enhancements.pronunciationMatchingEnabled else { return [] }
                return ParakeetPronunciationTransfer.captures(from: source, target: modelKey, label: labels[source.dictionaryEntryID], automaticLearning: automaticLearning)
            }
        )
    }

    private func transfers(supplementing native: [PronunciationDictionaryProfile]) async -> [ParakeetPronunciationTransfer] {
        guard self.meetingOptions == nil, self.sharedFeaturesEnabled, self.explicitPronunciationMatchingEnabled,
              !self.effectiveCustomDictionaryEntries.isEmpty else { return [] }
        let selected: [ParakeetPronunciationTransfer]
        if let capture = self.dictationCaptureOptions {
            guard let read = capture.pronunciation,
                  ParakeetSpeechModelCatalog.descriptor(forInstalledPronunciationModelKey: self.pronunciationModelKey) != nil else { return [] }
            selected = ParakeetPronunciationTransfer.select(admitted: read, native: native, reusing: self.transfersByProfile)
        } else {
            // Idle preparation and offline providers use the same visible store as native warming.
            let sources = await self.pronunciationStore.allProfiles()
            guard self.dictationCaptureOptions == nil else { return [] }
            selected = ParakeetPronunciationTransfer.select(
                sources,
                native: native,
                target: self.pronunciationModelKey,
                labels: Self.dictionaryLabels(from: self.effectiveCustomDictionaryEntries),
                automaticLearning: self.automaticLearningEnabled,
                reusing: self.transfersByProfile
            )
        }
        guard !selected.isEmpty, self.compareNegativeExamples else { return selected }
        if let capture = self.dictationCaptureOptions {
            return selected.filter { capture.negatives?.blocksTransfer(for: $0.source.dictionaryEntryID) == false }
        }
        // Unleased warm-up and offline reads must also respect foreign rejections.
        let lease = UUID()
        let ids = Set(selected.map(\.source.dictionaryEntryID))
        guard let negatives = try? DictionaryNegativeExampleStore.shared.admitCaptureRead(
            leaseID: lease, modelKey: self.pronunciationModelKey, entryIDs: ids, transferEntryIDs: ids
        ) else { return [] }
        defer { negatives.close(leaseID: lease) }
        return selected.filter { !negatives.blocksTransfer(for: $0.source.dictionaryEntryID) }
    }

    private func warmTransfer(_ transfer: ParakeetPronunciationTransfer, models: AsrModels, generation: String) async throws {
        guard self.temporalReferenceCache[transfer.cacheKey] == nil,
              self.temporalReferenceCache.canFit(transfer.captures.count * 192 * models.version.encoderHiddenSize * MemoryLayout<Float>.size),
              self.transfersByProfile[transfer.source.id]?.cacheKey == transfer.cacheKey else { return }
        let lease = self.dictationCaptureOptions?.leaseID
        let read = self.dictationCaptureOptions?.pronunciation
        guard lease == nil || read?.isOpen == true else { return }
        let frames = try await transfer.frames(store: self.pronunciationStore, read: read, hiddenSize: models.version.encoderHiddenSize) {
            try await DictionaryTemporalEncoder.encode($0, models: models)
        }
        try Task.checkCancellation()
        guard self.sharedFeaturesEnabled, generation == self.pronunciationGeneration,
              self.dictationCaptureOptions?.leaseID == lease, read?.isOpen != false,
              self.transfersByProfile[transfer.source.id]?.cacheKey == transfer.cacheKey else { return }
        self.temporalReferenceCache.insert(
            frames, for: transfer.cacheKey, prototype: transfer.prototype(frames, hiddenSize: models.version.encoderHiddenSize)
        )
    }

    private func matchingReferences(_ profiles: [PronunciationDictionaryProfile], hiddenSize: Int?) async throws -> [DictionaryPronunciationReferences.Reference] {
        var references = DictionaryPronunciationReferences.make(
            profiles: profiles, hiddenSize: hiddenSize, compatibleModelKey: self.pronunciationModelKey, pronunciationEnabled: self.sharedFeaturesEnabled
        )
        // FluidAudio captures incremental encoder frames only for a nonempty prototype list.
        // Wait once per session, also covering a first short dictation without any preview.
        let transfers = self.pronunciationTransfers
        guard !transfers.isEmpty, let hiddenSize else { return references }
        try await self.waitForTemporalReferences(profiles, transfers: transfers)
        guard self.effectivePronunciationMatchingEnabled else { return references }
        let cache = self.temporalReferenceCache
        for transfer in transfers {
            guard let embedding = cache.transferPrototype(for: transfer.cacheKey, hiddenSize: hiddenSize) else { continue }
            references.append(.init(profile: transfer.source, sampleNumber: 0, embedding: embedding))
        }
        return references
    }

    private func waitForTemporalReferences(_ profiles: [PronunciationDictionaryProfile], transfers: [ParakeetPronunciationTransfer]) async throws {
        guard self.temporalWarmTask != nil else { return }
        let keys = Set(profiles.filter(\.hasTemporalRecordings).map(DictionaryNegativeEvidenceResolver.profileKey)).union(transfers.map(\.cacheKey))
        let deadline = ContinuousClock.now + .seconds(2)
        while self.temporalWarmTask != nil, ContinuousClock.now < deadline {
            let cache = self.temporalReferenceCache
            guard keys.contains(where: { cache[$0] == nil }) else { return }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}

/// Only the original source identifies feedback. The frame cache additionally identifies
/// the exact pinned subset and is already scoped to the private profile and target model.
nonisolated struct ParakeetPronunciationTransfer {
    let source: PronunciationDictionaryProfile
    let captures: [PronunciationEnrollmentCapture]
    let sourceKey: String
    let cacheKey: String
    var vetoKeys: Set<String> = []

    private static let encoderKeys = Set([GigaAMModelCatalog.coreMLModel, GigaAMModelCatalog.downloadableModel].map {
        GigaAMEncoderDictionaryStorage.modelKey(fingerprint: $0.fingerprint)
    })
    private static let acousticKeys = Set(GigaAMModelCatalog.models.map { GigaAMDictionaryAcoustics.modelKey(fingerprint: $0.fingerprint) })

    static func supports(_ key: String) -> Bool {
        self.encoderKeys.contains(key) || self.acousticKeys.contains(key)
    }

    static func captures(
        from source: PronunciationDictionaryProfile, target: String, label: String?, automaticLearning: Bool
    ) -> [PronunciationEnrollmentCapture] {
        guard self.supports(source.modelKey), ParakeetSpeechModelCatalog.descriptor(forInstalledPronunciationModelKey: target) != nil,
              source.label == label, !source.label.isEmpty, source.isEligibleForMatching else { return [] }
        let encoder = self.encoderKeys.contains(source.modelKey)
        let version = encoder ? GigaAMEncoderFeatures.extractorVersion : GigaAMAcousticFeatures.extractorVersion
        guard source.hiddenSize == (encoder ? GigaAMEncoderFeatures.dimension : GigaAMAcousticFeatures.dimension),
              source.enrollments.allSatisfy({ $0.extractorVersion == version }) else { return [] }
        let selected = PronunciationDictionaryStore.transferCaptures(source).filter {
            $0.isManualReference || automaticLearning || source.automaticMatchingEnabled == true
        }
        return selected.count >= 3 ? selected : []
    }

    /// admitPronunciations already applied captures(from:) with the immutable label and
    /// consent. The store pins an ordered subset, which can differ on every admission.
    static func select(
        admitted read: PronunciationDictionaryStore.CaptureRead, native: [PronunciationDictionaryProfile], reusing previous: [String: Self]
    ) -> [Self] {
        self.rank(read.transferProfiles, native: native, reusing: previous) { read.matchingEnrollments(for: $0) }
    }

    static func select(
        _ sources: [PronunciationDictionaryProfile], native: [PronunciationDictionaryProfile],
        target: String, labels: [UUID: String], automaticLearning: Bool, reusing previous: [String: Self] = [:]
    ) -> [Self] {
        self.rank(sources, native: native, reusing: previous) {
            self.captures(from: $0, target: target, label: labels[$0.dictionaryEntryID], automaticLearning: automaticLearning)
        }
    }

    /// Swift equality alone conflates signed zeros and equivalent Unicode spellings.
    /// Feedback keys hash the actual bytes, so reuse only byte-identical inputs.
    private func matchesSource(_ profile: PronunciationDictionaryProfile) -> Bool {
        self.source == profile && self.source.label.utf8.elementsEqual(profile.label.utf8) &&
            zip(self.source.enrollments, profile.enrollments).allSatisfy { old, new in
                old.values.withUnsafeBytes { a in new.values.withUnsafeBytes { b in a.elementsEqual(b) } }
            }
    }

    private static func rank(
        _ sources: [PronunciationDictionaryProfile], native: [PronunciationDictionaryProfile],
        reusing previous: [String: Self], captures: (PronunciationDictionaryProfile) -> [PronunciationEnrollmentCapture]
    ) -> [Self] {
        guard !sources.isEmpty else { return [] }
        let complete = Set(native.filter(\.hasTemporalRecordings).map(\.dictionaryEntryID))
        var chosen: [UUID: Self] = [:]
        var keys: [UUID: Set<String>] = [:]
        for source in sources where !complete.contains(source.dictionaryEntryID) {
            if Task.isCancelled { return [] }
            let id = source.dictionaryEntryID
            let selected = captures(source)
            guard selected.count >= 3, chosen[id] != nil || chosen.count < 128 else { continue }
            let prior = previous[source.id]
            let unchanged = prior?.matchesSource(source) == true ? prior : nil
            let key = unchanged?.sourceKey ?? DictionaryNegativeEvidenceResolver.profileKey(source)
            keys[id, default: []].insert(key)
            if let previous = chosen[id], previous.captures.count > selected.count ||
                (previous.captures.count == selected.count && previous.source.modelKey <= source.modelKey) { continue }
            if let unchanged, unchanged.captures == selected {
                // Only derived keys survive. Use this admission's source and pinned captures.
                chosen[id] = Self(source: source, captures: selected, sourceKey: key, cacheKey: unchanged.cacheKey)
                continue
            }
            let ids = selected.compactMap { $0.inspectionID ?? $0.originalAudioID }.map(\.uuidString)
            chosen[id] = Self(source: source, captures: selected, sourceKey: key, cacheKey: key + ":" + ids.joined(separator: ":"))
        }
        // A different donor may win the next ranking. Every still-admitted
        // donor retains its negative evidence in the target frame space.
        for (id, set) in keys { chosen[id]?.vetoKeys = set }
        return chosen.values.sorted { $0.source.id < $1.source.id }
    }

    /// A correction's sourceFocalRange is absolute in the dictation. selectedStart/End
    /// are local to the saved inspection. Never widen the cut using adjacent words or padding.
    static func focalRange(_ inspection: DictionaryAudioInspection, capture: PronunciationEnrollmentCapture) throws -> Range<Int> {
        guard inspection.isValid, inspection.selectedEnd <= inspection.duration,
              inspection.frames.count == 1, let frame = inspection.frames.first,
              frame.frameDuration == GigaAMEncoderFeatures.frameDuration, frame.hiddenSize == capture.values.count,
              frame.offset <= inspection.selectedStart + 1e-9,
              frame.offset + Double(frame.count) * frame.frameDuration >= inspection.selectedEnd - 1e-9 else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        let lower = Int((inspection.selectedStart * 16_000).rounded())
        let upper = Int((inspection.selectedEnd * 16_000).rounded())
        guard lower < upper, upper <= inspection.recordedSampleCount, upper - lower <= 240_000,
              capture.sourceFocalRange.map({ $0.lowerBound >= 0 && $0.count == upper - lower }) != false else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        return lower..<upper
    }

    /// Silence around an isolated word is not additional context. Encoding
    /// it can make unrelated single-word utterances look deceptively close.
    static func encoderInput(_ inspection: DictionaryAudioInspection, capture: PronunciationEnrollmentCapture) throws
        -> (samples: [Float], word: Range<Int>?) {
        let range = try Self.focalRange(inspection, capture: capture)
        guard inspection.recordedSampleCount <= 240_000 else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        let recorded = Array(inspection.samples.prefix(inspection.recordedSampleCount))
        guard DictionaryPronunciationExperiment.trimmedRange(recorded, within: 0..<range.lowerBound) != nil ||
            DictionaryPronunciationExperiment.trimmedRange(recorded, within: range.upperBound..<recorded.count) != nil else {
            return (Array(recorded[range]), nil)
        }
        return (recorded, range)
    }

    @concurrent func frames(
        store: PronunciationDictionaryStore, read: PronunciationDictionaryStore.CaptureRead?, hiddenSize: Int,
        encode: @Sendable ([Float]) async throws -> DictionaryMatchFrames
    ) async throws -> [DictionaryMatchFrames] {
        var result: [DictionaryMatchFrames] = []
        for (index, capture) in self.captures.enumerated() {
            try Task.checkCancellation()
            guard read?.isOpen != false else { throw PronunciationDictionaryStoreError.staleEvidence }
            // No remaining recording can rescue a donor with fewer than three possible votes.
            guard result.count + self.captures.count - index >= 3 else { return [] }
            do {
                let samples: [Float], word: Range<Int>?
                if let id = capture.inspectionID {
                    let inspection: DictionaryAudioInspection
                    if let read {
                        inspection = try read.inspection(for: id)
                    } else {
                        inspection = try await store.inspection(for: id)
                    }
                    (samples, word) = try Self.encoderInput(inspection, capture: capture)
                } else {
                    word = nil
                    if let read {
                        samples = try read.originalAudioSamples(for: capture, entryID: self.source.dictionaryEntryID)
                    } else {
                        samples = try await store.originalAudioSamples(for: capture, entryID: self.source.dictionaryEntryID)
                    }
                }
                guard DictionaryPronunciationExperiment.trimmedRange(samples, within: word) != nil else { continue }
                let encoded = try await encode(samples)
                let frames: DictionaryMatchFrames
                if let word {
                    guard let selected = FluidAudioProvider.spokenFrames(encoded, recorded: samples, word: word) else { continue }
                    frames = selected
                } else {
                    frames = encoded
                }
                try Task.checkCancellation()
                guard read?.isOpen != false else { throw PronunciationDictionaryStoreError.staleEvidence }
                if frames.isValid, frames.hiddenSize == hiddenSize { result.append(frames) }
            } catch is CancellationError {
                throw CancellationError()
            } catch PronunciationDictionaryStoreError.staleEvidence {
                throw PronunciationDictionaryStoreError.staleEvidence
            } catch {
                continue
            }
        }
        return result.count >= 3 ? result : []
    }

    func prototype(_ frames: [DictionaryMatchFrames], hiddenSize: Int) -> PronunciationEmbedding? {
        guard frames.count >= 3, let first = frames.first, first.isValid, first.hiddenSize == hiddenSize else { return nil }
        return PronunciationEmbeddingMatcher.embedding(from: EncoderFeatureSequence(
            hiddenSize: hiddenSize, frameCount: first.count, values: first.values
        ))
    }
}
#else
/// Check-shim for Intel Macs where FluidAudio is not available
final class FluidAudioProvider: TranscriptionProvider {
    /// Explicitly nonisolated: on macOS 15.4+ the synthesized main-actor deinit can abort until the OS runtime has the fix (swiftlang/swift#88036).
    nonisolated deinit {}

    let name = "FluidAudio (Apple Silicon ONLY)"
    var isAvailable: Bool {
        false
    }

    var isReady: Bool {
        false
    }

    private(set) var isWordBoostingActive: Bool = false
    private(set) var boostedVocabularyTermsCount: Int = 0

    var preservesInstalledCompactWeights: Bool {
        false
    }

    init(
        modelOverride: SettingsStore.SpeechModel? = nil,
        configureWordBoosting: Bool = true,
        updateCompactWeights: Bool = false,
        enhancementOptions: FluidAudioProviderEnhancementOptions? = nil
    ) {
        // Intel stub - parameters ignored
    }

    init(meetingConfiguration configuration: MeetingFinalProcessingConfiguration) throws {
        // Intel stub - validates the meeting policy but never loads FluidAudio models
        let options = try MeetingProviderOptions.resolve(configuration)
        guard options.model == .parakeetTDTv2 || options.model == .parakeetTDT else {
            throw MeetingProviderOptionsError.unsupportedASRModel(configuration.asrModel)
        }
    }

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {
        throw NSError(
            domain: "FluidAudioProvider",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "FluidAudio is not supported on Intel Macs"]
        )
    }

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        throw NSError(
            domain: "FluidAudioProvider",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "FluidAudio is not supported on Intel Macs"]
        )
    }

    func detectBoostedTerms(in text: String, limit: Int = 2) -> [String] {
        []
    }

    func resetStreamingPreviewCache() {}
}
#endif
