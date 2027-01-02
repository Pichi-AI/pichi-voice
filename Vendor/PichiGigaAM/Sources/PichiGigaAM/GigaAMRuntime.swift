import CoreML
import Foundation
import Metal
import OnnxRuntimeBindings
import TranscribeCpp

public enum GigaAMExecutionProvider: String, Sendable {
    case automatic
    case cpu
    case coreML
}

/// One serialized native session. Reuse an instance across the meeting's two tracks.
/// Releasing this actor releases model weights; unload() permits explicit residency control.
public actor GigaAMRuntime {
    private var environment: ORTEnv?
    private var session: ORTSession?
    private var vocabulary: GigaAMVocabulary?
    private var descriptor: GigaAMModelDescriptor?
    private var loadedURL: URL?
    private var frontend: GigaAMFrontend
    private var coreML: GigaAMCoreMLInference?
    private var shortCoreML: GigaAMCoreMLInference?
    private var preparingShort = false
    private var gguf: GigaAMGGUFInference?
    private var loadedIdentity: String?
    private let resources: @Sendable () -> GigaAMResourcePolicy
    /// Where derived graphs are staged and compiled; tests inject a private directory.
    var compiledModelStore: GigaAMCompiledModelStore
    /// Persistent compiled graphs of the default Core ML model, or nil to compile per load.
    public var compiledModelCacheDirectory: URL? { self.compiledModelStore.cacheDirectory }

    func setCompiledModelStore(_ store: GigaAMCompiledModelStore) { self.compiledModelStore = store }
    public private(set) var executionStatus: GigaAMExecutionStatus?
    public private(set) var lastTranscriptionWork = GigaAMTranscriptionWork()
    private var windowReuse = GigaAMWindowReuse()
    /// Numbers the times the app was on screen; nil while it is not. iOS stops GPU work off screen.
    private let screen: (@Sendable () -> Int?)?
    private var screenGPU: GigaAMGGUFInference?
    /// The time on screen in which the GPU failed. It gets its next chance when the app comes back.
    private var refusedScreen: Int?
    private var isScreenPass = false
    /// Whether the GPU of this device was faster than its processor; nil until both heard the same sound.
    private var screenGPUPays: Bool?
    private var slowComparisons = 0
    #if DEBUG
    private var windowInferenceForTesting: (@Sendable ([Float], Bool) throws -> GigaAMTranscript)?
    private var screenInferenceForTesting: (@Sendable ([Float]) throws -> GigaAMTranscript)?
    private var duringScreenGPULoadForTesting: (@Sendable () -> Void)?
    func setDuringScreenGPULoadForTesting(_ action: (@Sendable () -> Void)?) { self.duringScreenGPULoadForTesting = action }

    init(resources: @escaping @Sendable () -> GigaAMResourcePolicy = { .current }, screen: (@Sendable () -> Int?)? = nil,
         screenGPUPays: Bool? = true, screenInferenceForTesting: (@Sendable ([Float]) throws -> GigaAMTranscript)? = nil,
         windowInferenceForTesting: @escaping @Sendable ([Float], Bool) throws -> GigaAMTranscript) throws {
        self.resources = resources
        self.screen = screen
        self.screenGPUPays = screenGPUPays
        self.screenInferenceForTesting = screenInferenceForTesting
        self.frontend = try GigaAMFrontend()
        self.compiledModelStore = .process
        self.windowInferenceForTesting = windowInferenceForTesting
    }
    #endif

    /// `compiledModelCacheDirectory` keeps the compiled graphs of the default Core ML model
    /// across loads and launches. The app passes a directory in its own caches; without
    /// one, each load compiles into the temporary directory and removes it on unload.
    /// `screen` lets short passes use the GPU where the processor is the rule (iPhone and iPad).
    public init(resources: @escaping @Sendable () -> GigaAMResourcePolicy = { .current },
                compiledModelCacheDirectory: URL? = nil, screen: (@Sendable () -> Int?)? = nil) throws {
        self.resources = resources
        self.screen = screen
        self.frontend = try GigaAMFrontend()
        self.compiledModelStore = .process(cacheDirectory: compiledModelCacheDirectory)
    }

    public var isReady: Bool {
        #if DEBUG
        if self.windowInferenceForTesting != nil { return true }
        #endif
        return self.session != nil || self.coreML?.isLoaded == true || self.gguf?.isLoaded == true
    }
    public static var encoderFeatureAPIAvailable: Bool { TranscribeCpp.Session.nativeEncoderFeatureAPIAvailable }
    public var supportsEncoderFeatureCapture: Bool {
        #if os(macOS)
        if self.coreML?.isLoaded == true && self.descriptor == GigaAMModelCatalog.coreMLModel { return true }
        #endif
        return self.gguf?.supportsEncoderFeatures == true
    }

    public var supportsAdaptivePreview: Bool {
        GigaAMNeuralPreviewEngine.isSupportedPlatform && self.descriptor == GigaAMModelCatalog.coreMLModel &&
            !self.resources().requiresBackgroundExecution
    }

    public func load(descriptor: GigaAMModelDescriptor, directory: URL, executionProvider: GigaAMExecutionProvider = .automatic) throws {
        try autoreleasepool {
            try Task.checkCancellation()
            let modelURL = directory.appendingPathComponent(descriptor.modelFile)
            let identity = descriptor.fingerprint + "/" + modelURL.path + "/" + executionProvider.rawValue
            if self.loadedIdentity == identity, self.isReady { return }
            self.unload()
            do {
                // Integrity and vocabulary errors are outside execution fallback.
                try descriptor.verify(in: directory)
                switch descriptor.format {
                case .gguf:
                    let native = GigaAMGGUFInference(modelURL: modelURL, modelSHA256: descriptor.modelSHA256)
                    self.gguf = native
                    if executionProvider == .cpu {
                        try self.loadGGUFCPU(native, reason: .explicitCPU)
                    } else if let reason = self.resources().gpuAdmissionReason {
                        try self.loadGGUFCPU(native, reason: reason)
                    } else {
                        try self.loadGGUFGPUOrFallback(native)
                    }
                case .onnx:
                    if let file = descriptor.vocabularyFile {
                        self.vocabulary = try GigaAMVocabulary(contents: String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8))
                    } else { self.vocabulary = .russianCharacters }
                    self.frontend = try GigaAMFrontend()
                    let backgroundReason: GigaAMExecutionStatus.FallbackReason? = self.resources().requiresBackgroundExecution ? .backgroundExecution : nil
                    let useGPU = executionProvider == .coreML && backgroundReason == nil
                    try self.loadONNX(modelURL: modelURL, useGPU: useGPU)
                    self.executionStatus = useGPU
                        ? .init(backend: .gpu, fallbackReason: nil)
                        : .init(backend: .cpu, fallbackReason: executionProvider == .cpu ? .explicitCPU : (backgroundReason ?? .incompatibleExport))
                case .coreML(let configuration):
                    // Explicit legacy imports do not bypass capacity admission.
                    // In particular, do not compile the FP16 package on a 4 GB
                    // device before finding out that its GPU route is unsuitable.
                    try self.requireCoreMLCapacity()
                    guard let vocabularyFile = descriptor.vocabularyFile else { throw GigaAMError.invalidVocabulary }
                    let pieces = try String(contentsOf: directory.appendingPathComponent(vocabularyFile), encoding: .utf8)
                        .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                    var tokens = pieces
                    if tokens.last == "" { tokens.removeLast() }
                    guard !tokens.isEmpty, tokens.count <= 65_535, tokens.first == "<unk>",
                          !tokens.contains("<blk>") else { throw GigaAMError.invalidVocabulary }
                    self.vocabulary = GigaAMVocabulary(tokens: tokens + ["<blk>"], blankID: tokens.count, unknownID: 0, subword: true)
                    self.frontend = try GigaAMFrontend(windowURL: directory.appendingPathComponent(configuration.windowFile),
                                                       melFilterbankURL: directory.appendingPathComponent(configuration.melFilterbankFile))
                    let native: GigaAMCoreMLInference
                    #if os(macOS)
                    if descriptor == GigaAMModelCatalog.coreMLModel {
                        native = try Self.compileDerivedGraph(
                            from: modelURL,
                            fingerprint: descriptor.fingerprint,
                            short: false,
                            frameCount: configuration.featureFrameCount,
                            store: self.compiledModelStore
                        )
                    } else {
                        native = try GigaAMCoreMLInference(packageURL: modelURL, featureFrameCount: configuration.featureFrameCount)
                    }
                    #else
                    native = try GigaAMCoreMLInference(packageURL: modelURL, featureFrameCount: configuration.featureFrameCount)
                    #endif
                    self.coreML = native
                    try self.requireCoreMLCapacity()
                    if executionProvider == .cpu {
                        try native.load(gpu: false)
                        self.executionStatus = .init(backend: .cpu, fallbackReason: .explicitCPU)
                    } else if self.resources().requiresBackgroundExecution || !self.resources().hasGPU {
                        try native.load(gpu: false)
                        self.executionStatus = .init(backend: .cpu, fallbackReason: self.resources().requiresBackgroundExecution ? .backgroundExecution : .gpuUnavailable)
                    } else {
                        do {
                            try self.loadCoreMLAccelerator(native, descriptor: descriptor)
                        } catch {
                            try Task.checkCancellation()
                            guard Self.permitsExecutionFallback(error) else { throw error }
                            native.unloadModel()
                            try self.requireCoreMLCapacity()
                            try native.load(gpu: false)
                            self.executionStatus = .init(backend: .cpu, fallbackReason: .acceleratorLoadFailed)
                        }
                    }
                }
                try Task.checkCancellation()
                self.descriptor = descriptor
                self.loadedURL = modelURL
                self.loadedIdentity = identity
            } catch {
                self.unload()
                throw error
            }
        }
    }

    /// Both derived graphs of one build; a change to either recipe gives new cache entries.
    static let derivedGraphRecipes = "encoder:\(GigaAMEncoderGraph.specSHA256)/short:\(GigaAMShortGraph.specSHA256)"

    /// `fingerprint` belongs to the package the caller has just verified.
    private static func compileDerivedGraph(from package: URL, fingerprint: String, short: Bool, frameCount: Int,
                                            store: GigaAMCompiledModelStore) throws -> GigaAMCoreMLInference {
        let materialize: (URL) throws -> Void = { staging in
            if short {
                try GigaAMShortGraph.materialize(from: package, into: staging)
            } else {
                try GigaAMEncoderGraph.materialize(from: package, into: staging)
            }
        }
        if store.cacheDirectory != nil {
            let key = GigaAMCompiledModelStore.CacheKey(fingerprint: fingerprint, derivation: Self.derivedGraphRecipes, graph: "\(frameCount)")
            return try GigaAMCoreMLInference(cachedGraph: key, featureFrameCount: frameCount, store: store, stage: materialize)
        }
        let staging = store.newURL(extension: GigaAMCompiledModelStore.packageExtension)
        defer { try? FileManager.default.removeItem(at: staging) }
        try materialize(staging)
        try Task.checkCancellation()
        return try GigaAMCoreMLInference(packageURL: staging, featureFrameCount: frameCount, store: store)
    }

    private func loadCoreMLAccelerator(_ native: GigaAMCoreMLInference, descriptor: GigaAMModelDescriptor) throws {
        let neural = descriptor == GigaAMModelCatalog.coreMLModel && GigaAMNeuralPreviewEngine.isSupportedPlatform
        try native.load(computeUnits: neural ? .cpuAndNeuralEngine : .cpuAndGPU)
        let smoke = self.frontend.features([Float](repeating: 0, count: GigaAMFrontend.fftSize))
        _ = try native.predict(features: smoke.values, frameCount: smoke.frameCount)
        self.executionStatus = .init(backend: neural ? .neuralEngine : .gpu)
    }

    /// Optional six-second specialization, prepared from the same verified
    /// package. Canonical recognition stays available if preparation fails.
    public func prepareAdaptivePreview() async throws -> Bool {
        try Task.checkCancellation()
        guard let package = self.loadedURL, let descriptor = self.descriptor, descriptor == GigaAMModelCatalog.coreMLModel,
              self.executionStatus?.backend == .neuralEngine else { return false }
        if self.shortCoreML != nil { return true }
        guard !self.preparingShort, let canonical = self.coreML else { return false }
        self.preparingShort = true
        defer { self.preparingShort = false }
        do {
            let prepared = try await Self.loadPreview(from: package, fingerprint: descriptor.fingerprint,
                                                      store: self.compiledModelStore)
            try Task.checkCancellation()
            guard self.coreML === canonical, self.executionStatus?.backend == .neuralEngine else { return false }
            self.shortCoreML = prepared
            return true
        } catch {
            try Task.checkCancellation()
            return false
        }
    }

    // Specializing a graph for a new device can take seconds. Hand off the
    // unpublished instance exclusively so the runtime remains free for Stop.
    @concurrent
    private static func loadPreview(from package: URL, fingerprint: String,
                                    store: GigaAMCompiledModelStore) async throws -> sending GigaAMCoreMLInference {
        try Task.checkCancellation()
        let short = try Self.compileDerivedGraph(from: package, fingerprint: fingerprint, short: true,
                                                frameCount: GigaAMShortGraph.frameCount, store: store)
        try Task.checkCancellation()
        try short.load(computeUnits: .cpuAndNeuralEngine)
        return short
    }

    public func recognizePreview(_ samples: [Float], longContext: Bool) async throws -> [GigaAMWordTiming] {
        try Task.checkCancellation()
        try GigaAMNeuralPreviewEngine.validate(samples, longContext: longContext)
        // A short request can arrive even before the utility task enters this actor.
        // Only the owner prepares the specialization. No request waits for it.
        guard self.executionStatus?.backend == .neuralEngine,
              let backend = longContext ? self.coreML : (self.shortCoreML ?? self.coreML),
              let vocabulary = self.vocabulary else { throw GigaAMError.notPrepared }
        return try autoreleasepool {
            let features = self.frontend.features(samples)
            let output = try backend.predict(features: features.values, frameCount: features.frameCount)
            guard output.vocabularySize == vocabulary.tokens.count else { throw GigaAMError.invalidOutput }
            return try GigaAMCTC.decode(logProbabilities: output.values, frameCount: output.frameCount,
                vocabulary: vocabulary, audioDuration: Double(samples.count) / Double(GigaAMFrontend.sampleRate))
        }
    }

    private func loadONNX(modelURL: URL, useGPU: Bool) throws {
        let environment = try ORTEnv(loggingLevel: .warning)
        let options = try ORTSessionOptions()
        try options.setIntraOpNumThreads(Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))))
        #if os(iOS)
        try options.addConfigEntry(withKey: "session.intra_op.allow_spinning", value: "0")
        try options.addConfigEntry(withKey: "session.inter_op.allow_spinning", value: "0")
        #endif
        try options.setGraphOptimizationLevel(.all)
        if useGPU {
            let optionsCoreML = ORTCoreMLExecutionProviderOptions()
            optionsCoreML.createMLProgram = true
            optionsCoreML.useCPUAndGPU = true
            try options.appendCoreMLExecutionProvider(with: optionsCoreML)
        }
        let session = try ORTSession(env: environment, modelPath: modelURL.path, sessionOptions: options)
        guard Set(try session.inputNames()).isSuperset(of: ["features", "feature_lengths"]),
              Set(try session.outputNames()).contains("log_probs") else { throw GigaAMError.incompatibleModel }
        try Task.checkCancellation()
        self.environment = environment
        self.session = session
    }

    private static func permitsExecutionFallback(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let error = error as? GigaAMError {
            if case .invalidOutput = error { return true }
            return false
        }
        if let error = error as? TranscribeError {
            switch error {
            case .backend, .outOfMemory, .notImplemented: return true
            default: return false
            }
        }
        return true
    }

    private func loadGGUFCPU(_ native: GigaAMGGUFInference, reason: GigaAMExecutionStatus.FallbackReason) throws {
        if let bytes = self.resources().availableProcessMemory, bytes < 512 * 1_024 * 1_024 {
            throw GigaAMError.memoryBudgetExceeded
        }
        try native.load(gpu: false)
        self.executionStatus = .init(backend: .cpu, fallbackReason: reason)
    }

    private func requireCoreMLCapacity() throws {
        let resources = self.resources()
        guard resources.physicalMemory >= 8_000_000_000,
              resources.availableProcessMemory.map({ $0 >= 1_536 * 1_024 * 1_024 }) ?? true else {
            throw GigaAMError.memoryBudgetExceeded
        }
    }

    private func loadGGUFGPUOrFallback(_ native: GigaAMGGUFInference) throws {
        do {
            try native.load(gpu: true)
            _ = try native.predict([Float](repeating: 0, count: 16_000))
            self.executionStatus = .init(backend: .gpu, fallbackReason: nil)
        } catch {
            try Task.checkCancellation()
            guard Self.permitsExecutionFallback(error) else { throw error }
            native.unload()
            try self.loadGGUFCPU(native, reason: .acceleratorLoadFailed)
        }
    }

    /// A transient fallback is sticky within an admitted operation. A later
    /// operation tries GPU again using the same frozen compilation derivative.
    public func beginAttempt() throws {
        self.windowReuse.removeAll()
        try autoreleasepool {
            try Task.checkCancellation()
            if let native = self.gguf {
                guard self.executionStatus?.backend == .cpu,
                      let reason = self.executionStatus?.fallbackReason,
                      [.gpuUnavailable, .memoryBudget, .acceleratorLoadFailed, .acceleratorInferenceFailed].contains(reason),
                      self.resources().gpuAdmissionReason == nil else { return }
                try self.loadGGUFGPUOrFallback(native)
                return
            }
            guard let native = self.coreML, let descriptor = self.descriptor, native.isLoaded, self.executionStatus?.backend == .cpu,
                  let reason = self.executionStatus?.fallbackReason,
                  [.gpuUnavailable, .memoryBudget, .acceleratorLoadFailed, .acceleratorInferenceFailed].contains(reason),
                  self.resources().hasGPU else { return }
            do { try self.requireCoreMLCapacity() }
            catch GigaAMError.memoryBudgetExceeded {
                self.executionStatus = .init(backend: .cpu, fallbackReason: .memoryBudget)
                return
            }
            do {
                try self.loadCoreMLAccelerator(native, descriptor: descriptor)
            } catch {
                try Task.checkCancellation()
                guard Self.permitsExecutionFallback(error) else { throw error }
                native.unloadModel()
                do { try self.requireCoreMLCapacity(); try native.load(gpu: false) }
                catch { self.unload(); throw error }
                self.executionStatus = .init(backend: .cpu, fallbackReason: .acceleratorLoadFailed)
            }
        }
    }

    public func unload() {
        self.windowReuse.removeAll()
        #if DEBUG
        self.windowInferenceForTesting = nil
        #endif
        autoreleasepool {
            self.releaseScreenGPU()
            self.gguf?.unload()
            self.gguf = nil
            self.shortCoreML = nil
            self.coreML?.unloadModel()
            self.coreML = nil
            self.session = nil
            self.environment = nil
            self.vocabulary = nil
            self.descriptor = nil
            self.loadedURL = nil
            self.loadedIdentity = nil
            self.executionStatus = nil
        }
    }

    /// Audio is 16 kHz mono float PCM. Long inputs use overlapping, bounded windows.
    /// Every word keeps its CTC-derived timing; midpoint ownership avoids duplicated overlap.
    public func transcribe(_ samples: [Float], captureEncoderFeatures: Bool = false,
                           reusingWindowsFor session: GigaAMWindowReuseSession? = nil) async throws -> GigaAMTranscript {
        self.lastTranscriptionWork = GigaAMTranscriptionWork()
        let cancellation = TranscribeCpp.CancellationToken()
        return try await withTaskCancellationHandler {
            // Independent requests (including saved pronunciations) must neither
            // read nor evict dictation windows. No suspension inside this scope.
            let saved = session == nil ? self.windowReuse : nil
            let backend = self.executionStatus?.backend
            if saved != nil { self.windowReuse = GigaAMWindowReuse() }
            defer {
                if var saved {
                    if saved.session?.isOpen != true || self.executionStatus?.backend != backend { saved.removeAll() }
                    self.windowReuse = saved
                }
            }
            do {
                try Task.checkCancellation()
                self.windowReuse.prepare(session: session, sampleCount: samples.count)
                let result = try self.transcribeWithFallback(samples, cancellation: cancellation, captureEncoderFeatures: captureEncoderFeatures)
                return GigaAMTranscript(text: result.text, confidence: result.confidence, words: result.words,
                    endOfUtteranceProbability: result.endOfUtteranceProbability, processingDuration: result.processingDuration,
                    encoderWindows: result.encoderWindows, inferenceWork: self.lastTranscriptionWork)
            } catch {
                self.windowReuse.removeAll()
                throw error
            }
        } onCancel: { cancellation.cancel() }
    }

    #if os(macOS)
    /// Uses the same native prediction as finalization. Only the full input
    /// range including both margins is eligible. Stop rechecks the PCM digest.
    public func recognizeCompletedWindow(_ samples: [Float], endingAt end: Int, captureEncoderFeatures: Bool,
                                         session: GigaAMWindowReuseSession) throws -> [GigaAMWordTiming] {
        try Task.checkCancellation()
        guard session.isOpen else { throw CancellationError() }
        guard self.isReady else { throw GigaAMError.notPrepared }
        guard let range = GigaAMWindowReuse.completedRange(endingAt: end), range.count == samples.count else {
            throw GigaAMError.invalidAudio
        }
        try GigaAMNeuralPreviewEngine.validate(samples, longContext: true)
        let coreStart = end - GigaAMWindowReuse.overlap - GigaAMWindowReuse.core
        let digest = GigaAMWindowReuse.digest(samples[...])
        self.windowReuse.prepare(session: session, sampleCount: end)
        let capture = captureEncoderFeatures && session.permitsFeatures
        if let hit = self.windowReuse.output(coreStart: coreStart, sampleRange: range, digest: digest,
                                             captureFeatures: capture) {
            return hit.words
        }
        let output = try self.infer(samples, cancellation: TranscribeCpp.CancellationToken(),
                                    captureEncoderFeatures: capture)
        try Task.checkCancellation()
        guard session.isOpen else { throw CancellationError() }
        self.windowReuse.store(output, coreStart: coreStart, sampleRange: range, digest: digest,
                               capturedFeatures: capture && !output.encoderWindows.isEmpty)
        return output.words
    }
    #endif

    public func discardWindowReuse(for sessionID: UUID) {
        self.windowReuse.discard(for: sessionID)
    }

    private func transcribeWithFallback(_ samples: [Float], cancellation: TranscribeCpp.CancellationToken, captureEncoderFeatures: Bool) throws -> GigaAMTranscript {
        let start = ProcessInfo.processInfo.systemUptime
        if let result = try self.transcribeOnScreen(samples, cancellation: cancellation, captureEncoderFeatures: captureEncoderFeatures) { return result }
        do { return try self.transcribeAttempt(samples, cancellation: cancellation, captureEncoderFeatures: captureEncoderFeatures) }
        catch {
            try Task.checkCancellation()
            // A fallback result must contain only the replacement backend's work.
            let reuseSession = self.windowReuse.session
            self.windowReuse.removeAll()
            self.windowReuse.prepare(session: reuseSession, sampleCount: samples.count)
            if samples.allSatisfy(\.isFinite), Self.permitsExecutionFallback(error),
               self.executionStatus?.backend == .gpu, let native = self.gguf {
                do {
                    try autoreleasepool {
                        native.unload()
                        try self.loadGGUFCPU(native, reason: .acceleratorInferenceFailed)
                    }
                } catch { self.unload(); throw error }
                let result = try self.transcribeAttempt(samples, cancellation: cancellation, captureEncoderFeatures: captureEncoderFeatures)
                return GigaAMTranscript(text: result.text, confidence: result.confidence, words: result.words,
                                        endOfUtteranceProbability: result.endOfUtteranceProbability,
                                        processingDuration: ProcessInfo.processInfo.systemUptime - start, encoderWindows: result.encoderWindows)
            }
            guard samples.allSatisfy(\.isFinite), Self.permitsExecutionFallback(error),
                  self.executionStatus?.backend != .cpu, let native = self.coreML else { throw error }
            // The failed synchronous prediction has joined. Retire its GPU model
            // before loading CPU from the same frozen compilation derivative.
            do {
                try autoreleasepool {
                    self.shortCoreML = nil
                    native.unloadModel()
                    try self.requireCoreMLCapacity()
                    try native.load(gpu: false)
                }
            }
            catch {
                self.unload()
                throw error
            }
            self.executionStatus = .init(backend: .cpu, fallbackReason: .acceleratorInferenceFailed)
            // Re-run the complete input to avoid mixing internal window backends.
            let result = try self.transcribeAttempt(samples, cancellation: cancellation, captureEncoderFeatures: captureEncoderFeatures)
            return GigaAMTranscript(text: result.text, confidence: result.confidence, words: result.words,
                                    endOfUtteranceProbability: result.endOfUtteranceProbability,
                                    processingDuration: ProcessInfo.processInfo.systemUptime - start, encoderWindows: result.encoderWindows)
        }
    }

    /// A short pass on the GPU while the app is on screen, or nil when the processor has to do it:
    /// off screen, after a failure, and when the app left the screen before the pass was over. The
    /// caller then recognizes the same sound anew, so nothing of an unfinished pass is ever used.
    private func transcribeOnScreen(_ samples: [Float], cancellation: TranscribeCpp.CancellationToken,
                                    captureEncoderFeatures: Bool) throws -> GigaAMTranscript? {
        guard let screen = self.screen else { return nil }
        self.reportProcessor()
        // One window only: a long input must not mix the words of both engines.
        guard let time = screen(), time != self.refusedScreen, self.screenGPUPays != false,
              self.executionStatus?.fallbackReason != .explicitCPU,
              !samples.isEmpty, samples.count <= 20 * GigaAMFrontend.sampleRate,
              self.windowReuse.session == nil, samples.allSatisfy(\.isFinite) else { return nil }
        do {
            // A shorter piece says little about the speed.
            guard self.screenGPUPays == true || samples.count >= 2 * GigaAMFrontend.sampleRate,
                  try self.prepareScreenGPU() else { return nil }
            // Loading takes a moment, in which the app may have left the screen.
            guard screen() == time else { self.releaseScreenGPU(); return nil }
            self.isScreenPass = true
            defer { self.isScreenPass = false }
            var result = try self.transcribeAttempt(samples, cancellation: cancellation, captureEncoderFeatures: captureEncoderFeatures)
            if self.screenGPUPays == nil {
                // The first pass also prepares the GPU, so the second one counts.
                result = try self.transcribeAttempt(samples, cancellation: cancellation, captureEncoderFeatures: captureEncoderFeatures)
            }
            guard screen() == time else {
                self.releaseScreenGPU()
                self.lastTranscriptionWork = GigaAMTranscriptionWork()
                return nil
            }
            if self.screenGPUPays == nil {
                self.isScreenPass = false
                self.lastTranscriptionWork = GigaAMTranscriptionWork()
                let processor = try self.transcribeAttempt(samples, cancellation: cancellation, captureEncoderFeatures: captureEncoderFeatures)
                self.compareScreenGPU(result.processingDuration, with: processor.processingDuration)
                return processor
            }
            self.executionStatus = .init(backend: .gpu)
            return result
        } catch {
            self.releaseScreenGPU()
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            self.refusedScreen = time
            self.lastTranscriptionWork = GigaAMTranscriptionWork()
            return nil
        }
    }

    /// The generation of a GPU says that it can be worth using, this says that it is, on this very device.
    /// One slow pass can come from other work on the screen, three in a row cannot.
    private func compareScreenGPU(_ gpu: TimeInterval, with processor: TimeInterval) {
        if gpu * 1.5 <= processor { self.screenGPUPays = true; return }
        self.slowComparisons += 1
        guard self.slowComparisons >= 3 else { return }
        self.screenGPUPays = false
        self.releaseScreenGPU()
    }

    private func prepareScreenGPU() throws -> Bool {
        #if DEBUG
        if self.screenInferenceForTesting != nil {
            self.duringScreenGPULoadForTesting?()
            return self.resources().admitsScreenGPU
        }
        #endif
        if self.screenGPU?.isLoaded == true { return true }
        guard let loadedURL = self.loadedURL, let descriptor = self.descriptor, self.gguf?.isLoaded == true,
              self.resources().admitsScreenGPU else { return false }
        let native = GigaAMGGUFInference(modelURL: loadedURL, modelSHA256: descriptor.modelSHA256)
        try native.load(gpu: true)
        self.screenGPU = native
        return true
    }

    /// Gives back the memory of the GPU's model when the app goes to the background, where it has to
    /// stay small. The processor's model stays. A moment behind Control Center does not count.
    public func leaveScreen() { self.releaseScreenGPU() }

    private func releaseScreenGPU() {
        self.screenGPU?.unload()
        self.screenGPU = nil
        self.reportProcessor()
    }

    private func reportProcessor() {
        if self.screen != nil, self.executionStatus?.backend == .gpu {
            self.executionStatus = .init(backend: .cpu, fallbackReason: .backgroundExecution)
        }
    }

    private func transcribeAttempt(_ samples: [Float], cancellation: TranscribeCpp.CancellationToken, captureEncoderFeatures: Bool) throws -> GigaAMTranscript {
        try Task.checkCancellation()
        guard GigaAMFrontend.allFinite(samples) else { throw GigaAMError.invalidAudio }
        guard self.isReady else { throw GigaAMError.notPrepared }
        let start = ProcessInfo.processInfo.systemUptime
        guard !samples.isEmpty else { return GigaAMTranscript(text: "", confidence: 0, words: [], endOfUtteranceProbability: nil, processingDuration: 0) }
        let coreSamples = GigaAMWindowReuse.core
        let overlapSamples = GigaAMWindowReuse.overlap
        var words: [GigaAMWordTiming] = []
        var encoderWindows: [GigaAMEncoderWindow] = []
        var featureBytes = 0
        // Optional correction/learning keeps the existing fifteen-minute bound.
        var capture = captureEncoderFeatures && samples.count <= GigaAMWindowReuseSession.featureSampleLimit
        var finalProbability: Float?
        for coreStart in stride(from: 0, to: samples.count, by: coreSamples) {
            try Task.checkCancellation()
            if self.windowReuse.session?.permitsFeatures == false { capture = false }
            let coreEnd = min(samples.count, coreStart + coreSamples)
            let windowStart = max(0, coreStart - overlapSamples)
            let windowEnd = min(samples.count, coreEnd + overlapSamples)
            // Hash in place. Only an actual inference call needs an owned PCM array.
            let windowSamples = samples[windowStart..<windowEnd]
            let digest = self.windowReuse.sessionID.map { _ in GigaAMWindowReuse.digest(windowSamples) }
            let output: GigaAMTranscript
            if let digest, let reused = self.windowReuse.output(coreStart: coreStart, sampleRange: windowStart..<windowEnd,
                                                    digest: digest, captureFeatures: capture) {
                output = reused
                self.lastTranscriptionWork.reusedWindows += 1
            } else {
                self.lastTranscriptionWork.inferredWindows += 1
                self.lastTranscriptionWork.inferredSamples += windowSamples.count
                output = try self.infer(Array(windowSamples), cancellation: cancellation, captureEncoderFeatures: capture)
                try Task.checkCancellation()
                if let digest {
                    self.windowReuse.store(output, coreStart: coreStart, sampleRange: windowStart..<windowEnd,
                                           digest: digest, capturedFeatures: capture && !output.encoderWindows.isEmpty)
                }
            }
            let offset = Double(windowStart) / Double(GigaAMFrontend.sampleRate)
            let lower = Double(coreStart) / Double(GigaAMFrontend.sampleRate)
            let upper = Double(coreEnd) / Double(GigaAMFrontend.sampleRate)
            words.append(contentsOf: try Self.ownedWords(output.words,
                windowSampleRange: windowStart..<windowEnd, coreSampleRange: coreStart..<coreEnd))
            for window in output.encoderWindows {
                let ownLower = max(lower, window.ownership.lowerBound + offset)
                let ownUpper = min(upper, window.ownership.upperBound + offset)
                guard ownLower < ownUpper else { continue }
                let bytes = window.features.values.count * MemoryLayout<Float>.size
                guard bytes <= 128 * 1_024 * 1_024 - featureBytes, encoderWindows.count < 256 else {
                    encoderWindows.removeAll()
                    featureBytes = 0
                    capture = false
                    break
                }
                encoderWindows.append(try GigaAMEncoderWindow(offset: window.offset + offset,
                    ownership: ownLower..<ownUpper, features: window.features))
                featureBytes += bytes
            }
            finalProbability = output.endOfUtteranceProbability
        }
        try Task.checkCancellation()
        return GigaAMTranscript(
            text: words.map(\.text).joined(separator: " "),
            confidence: words.isEmpty ? 0 : words.map(\.confidence).reduce(0, +) / Float(words.count),
            words: words,
            // EOU is meaningful for an isolated current utterance, not long meeting audio.
            endOfUtteranceProbability: samples.count <= 8 * GigaAMFrontend.sampleRate ? finalProbability : nil,
            processingDuration: ProcessInfo.processInfo.systemUptime - start, encoderWindows: encoderWindows
        )
    }

    /// Midpoint ownership changes neither the native word position nor its inference window.
    /// Enumerate before filtering: after an empty core, the first retained word may be native
    /// word one or later from the overlapping context of the following inference call.
    nonisolated static func ownedWords(_ words: [GigaAMWordTiming],
                                      windowSampleRange: Range<Int>, coreSampleRange: Range<Int>) throws -> [GigaAMWordTiming] {
        guard windowSampleRange.lowerBound >= 0, !windowSampleRange.isEmpty,
              !coreSampleRange.isEmpty, coreSampleRange.lowerBound >= windowSampleRange.lowerBound,
              coreSampleRange.upperBound <= windowSampleRange.upperBound else { throw GigaAMError.invalidAudio }
        let sampleRate = Double(GigaAMFrontend.sampleRate)
        let offset = Double(windowSampleRange.lowerBound) / sampleRate
        let lower = Double(coreSampleRange.lowerBound) / sampleRate
        let upper = Double(coreSampleRange.upperBound) / sampleRate
        return try words.enumerated().compactMap { index, word in
            try Task.checkCancellation()
            let midpoint = (word.start + word.end) / 2 + offset
            guard midpoint >= lower, midpoint < upper else { return nil }
            return GigaAMWordTiming(text: word.text, start: word.start + offset, end: word.end + offset,
                confidence: word.confidence,
                sourceContext: .init(sampleRange: windowSampleRange, wordIndex: index))
        }
    }

    private static func encoderWindows(_ snapshot: TranscribeCpp.EncoderFeatureSnapshot?, duration: Double) throws -> [GigaAMEncoderWindow] {
        guard let snapshot else { return [] }
        guard snapshot.dimension == GigaAMEncoderFeatures.dimension, snapshot.sampleRate == 16_000,
              snapshot.frameHopSamples == 640, snapshot.recipeVersion == 1,
              snapshot.values.count == snapshot.frameCount * snapshot.dimension,
              snapshot.frameCount <= 600,
              abs(snapshot.frameCount - Int(ceil(duration / 0.04))) <= 1 else { throw GigaAMError.invalidOutput }
        return try self.encoderWindows(values: snapshot.values, frameCount: snapshot.frameCount, duration: duration)
    }

    private static func encoderWindows(values: [Float], frameCount: Int, duration: Double) throws -> [GigaAMEncoderWindow] {
        guard frameCount > 0, frameCount <= 600, values.count == frameCount * GigaAMEncoderFeatures.dimension,
              abs(frameCount - Int(ceil(duration / GigaAMEncoderFeatures.frameDuration))) <= 1 else { throw GigaAMError.invalidOutput }
        var windows: [GigaAMEncoderWindow] = []
        for coreStart in stride(from: 0, to: frameCount, by: 250) {
            try Task.checkCancellation()
            let lower = max(0, coreStart - 62), upper = min(frameCount, coreStart + 312)
            let ownStart = Double(coreStart) * 0.04
            let ownEnd = min(duration, Double(min(frameCount, coreStart + 250)) * 0.04)
            guard ownStart < ownEnd else { continue }
            let features = try GigaAMEncoderFeatures(values: Array(values[(lower * 768)..<(upper * 768)]))
            windows.append(try GigaAMEncoderWindow(offset: Double(lower) * 0.04,
                ownership: ownStart..<ownEnd, features: features))
        }
        return windows
    }

    private func infer(_ samples: [Float], cancellation: TranscribeCpp.CancellationToken, captureEncoderFeatures: Bool) throws -> GigaAMTranscript {
        #if DEBUG
        if self.isScreenPass, let infer = self.screenInferenceForTesting { return try infer(samples) }
        if let infer = self.windowInferenceForTesting { return try infer(samples, captureEncoderFeatures) }
        #endif
        // A model call can create autoreleased Objective-C tensors and backing buffers.
        // Only the Swift transcript escapes this bounded window.
        return try autoreleasepool {
            guard self.isReady else { throw GigaAMError.notPrepared }
            let start = ProcessInfo.processInfo.systemUptime
            if let native = self.isScreenPass ? self.screenGPU : self.gguf {
                let output = try native.predictDetailed(samples, cancellationToken: cancellation,
                    captureEncoderFeatures: captureEncoderFeatures)
                try Task.checkCancellation()
                let windows: [GigaAMEncoderWindow]
                do { windows = try Self.encoderWindows(output.encoderFeatures, duration: Double(samples.count) / 16_000) }
                catch is CancellationError { throw CancellationError() }
                catch { windows = [] } // Optional features cannot invalidate usable ASR.
                return GigaAMTranscript(text: output.words.map(\.text).joined(separator: " "), confidence: 0,
                                        words: output.words, endOfUtteranceProbability: nil,
                                        processingDuration: ProcessInfo.processInfo.systemUptime - start,
                                        encoderWindows: windows)
            }
            guard let vocabulary = self.vocabulary else { throw GigaAMError.notPrepared }
            let features = self.frontend.features(samples)
            let values: [Float]
            let frameCount: Int
            var probability: Float?
            var windows: [GigaAMEncoderWindow] = []
            if let native = self.coreML {
                let output = try native.predict(features: features.values, frameCount: features.frameCount,
                                                captureEncoderFeatures: captureEncoderFeatures)
                guard output.vocabularySize == vocabulary.tokens.count else { throw GigaAMError.invalidOutput }
                values = output.values
                frameCount = output.frameCount
                if let encoder = output.encoderValues {
                    do { windows = try Self.encoderWindows(values: encoder, frameCount: frameCount, duration: Double(samples.count) / 16_000) }
                    catch is CancellationError { throw CancellationError() }
                    catch { windows = [] }
                }
            } else {
                guard let session = self.session else { throw GigaAMError.notPrepared }
                let featureData = features.values.withUnsafeBytes { NSMutableData(bytes: $0.baseAddress!, length: $0.count) }
                var length = Int64(features.frameCount)
                let lengthData = NSMutableData(bytes: &length, length: MemoryLayout<Int64>.size)
                let inputs = [
                    "features": try ORTValue(tensorData: featureData, elementType: .float, shape: [1, NSNumber(value: GigaAMFrontend.melCount), NSNumber(value: features.frameCount)]),
                    "feature_lengths": try ORTValue(tensorData: lengthData, elementType: .int64, shape: [1]),
                ]
                var outputNames: Set<String> = ["log_probs"]
                if self.descriptor?.endOfUtteranceThreshold != nil { outputNames.insert("eou_prob") }
                let outputs = try session.run(withInputs: inputs, outputNames: outputNames, runOptions: nil)
                try Task.checkCancellation()
                guard let logits = outputs["log_probs"] else { throw GigaAMError.invalidOutput }
                let shape = try logits.tensorTypeAndShapeInfo().shape.map(\.intValue)
                guard shape.count == 3, shape[0] == 1, shape[2] == vocabulary.tokens.count else { throw GigaAMError.invalidOutput }
                frameCount = min(shape[1], (features.frameCount - 1) / 4 + 1)
                let allValues = try Self.floatValues(logits)
                values = Array(allValues.prefix(frameCount * vocabulary.tokens.count))
                if let output = outputs["eou_prob"], let threshold = self.descriptor?.endOfUtteranceThreshold, let raw = try Self.floatValues(output).first {
                    let clipped = min(1 - 1e-6, max(1e-6, raw))
                    let calibratedLogit = (log(clipped / (1 - clipped)) - log(threshold / (1 - threshold))) * 2
                    probability = 1 / (1 + exp(-calibratedLogit))
                }
            }
            let duration = Double(samples.count) / Double(GigaAMFrontend.sampleRate)
            let words = try GigaAMCTC.decode(logProbabilities: values, frameCount: frameCount, vocabulary: vocabulary, audioDuration: duration)
            return GigaAMTranscript(text: words.map(\.text).joined(separator: " "), confidence: words.isEmpty ? 0 : words.map(\.confidence).reduce(0, +) / Float(words.count), words: words, endOfUtteranceProbability: probability, processingDuration: ProcessInfo.processInfo.systemUptime - start, encoderWindows: windows)
        }
    }

    private static func floatValues(_ value: ORTValue) throws -> [Float] {
        let type = try value.tensorTypeAndShapeInfo().elementType
        let data = try value.tensorData() as Data
        if type == .float {
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        throw GigaAMError.invalidOutput
    }
}
