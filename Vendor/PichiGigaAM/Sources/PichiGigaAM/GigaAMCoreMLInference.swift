@preconcurrency import CoreML
import Foundation

public struct GigaAMExecutionStatus: Sendable, Equatable {
    public enum Backend: String, Sendable { case cpu, gpu, neuralEngine }
    public enum FallbackReason: String, Sendable {
        case compatibleExportMissing, invalidExport, gpuUnavailable, incompatibleExport
        case acceleratorLoadFailed, acceleratorInferenceFailed, explicitCPU, unsupportedInputShape
        case memoryBudget, backgroundExecution
    }
    public let backend: Backend
    public let fallbackReason: FallbackReason?

    public init(backend: Backend, fallbackReason: FallbackReason? = nil) {
        self.backend = backend
        self.fallbackReason = fallbackReason
    }
}

/// A compiled GigaAM graph can expose both CTC scores and encoder features. This object owns its
/// private compilation derivative and one loaded model at a time.
final class GigaAMCoreMLInference {
    struct Output {
        let values: [Float]
        let frameCount: Int
        let vocabularySize: Int
        var encoderValues: [Float]?
    }

    private var compiledURL: URL
    /// Private graphs are removed with this object; cached graphs outlive it.
    private var ownsCompiledGraph: Bool
    /// How to look the cached graph up again when it no longer opens.
    private var cache: (key: GigaAMCompiledModelStore.CacheKey, store: GigaAMCompiledModelStore, stage: (URL) throws -> Void)?
    private var graph: GigaAMCompiledModelStore.CompiledGraph?
    /// A reused entry that is still in place and does not open is discarded at most once,
    /// so a device that cannot open any graph does not recompile on every load.
    private var mayDiscardEntry = false
    private let featureFrameCount: Int
    private var model: MLModel?
    private var logitsName: String?
    private var lengthName: String?
    var isLoaded: Bool { self.model != nil }
    var capacity: Int { self.featureFrameCount }

    init(packageURL: URL, featureFrameCount: Int, store: GigaAMCompiledModelStore = .process) throws {
        guard featureFrameCount == 599 || (2_199...8_000).contains(featureFrameCount) else {
            throw GigaAMError.incompatibleModel
        }
        self.featureFrameCount = featureFrameCount
        store.sweepAbandonedEntries()
        self.compiledURL = try store.adoptCompiled(try store.compile(packageURL))
        self.ownsCompiledGraph = true
    }

    /// A derived graph kept in the store's cache directory. `stage` writes its source package.
    init(cachedGraph key: GigaAMCompiledModelStore.CacheKey, featureFrameCount: Int,
         store: GigaAMCompiledModelStore, stage: @escaping (URL) throws -> Void) throws {
        guard featureFrameCount == 599 || (2_199...8_000).contains(featureFrameCount) else {
            throw GigaAMError.incompatibleModel
        }
        self.featureFrameCount = featureFrameCount
        let graph = try store.compiledGraph(for: key, stage: stage)
        self.compiledURL = graph.url
        self.ownsCompiledGraph = graph.isPrivate
        self.cache = (key, store, stage)
        self.graph = graph
        self.mayDiscardEntry = graph.reused
    }

    /// A shared entry that does not open is looked up again instead of failing the load:
    /// an entry that is gone, incomplete or replaced since is compiled again or reused,
    /// and a reused entry that is still in place is discarded once and compiled again.
    private func replaceCachedGraph() throws -> GigaAMCompiledModelStore.CompiledGraph? {
        guard let cache = self.cache, let graph = self.graph, !graph.isPrivate else { return nil }
        if GigaAMCompiledModelStore.isComplete(graph.url, for: cache.key),
           GigaAMCompiledModelStore.fileNumber(of: graph.url) == graph.fileNumber {
            guard self.mayDiscardEntry else { return nil }
            self.mayDiscardEntry = false
            cache.store.discard(graph.url, ifFileNumber: graph.fileNumber)
        }
        return try cache.store.compiledGraph(for: cache.key, stage: cache.stage)
    }

    deinit {
        self.model = nil
        if self.ownsCompiledGraph { try? FileManager.default.removeItem(at: self.compiledURL) }
    }

    func load(gpu: Bool) throws {
        try self.load(computeUnits: gpu ? .cpuAndGPU : .cpuOnly)
    }

    func load(computeUnits: MLComputeUnits) throws {
        self.model = nil
        self.logitsName = nil
        self.lengthName = nil
        try Task.checkCancellation()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        let model: MLModel
        do {
            model = try MLModel(contentsOf: self.compiledURL, configuration: configuration)
        } catch {
            guard !(error is CancellationError), let fresh = try self.replaceCachedGraph() else { throw error }
            self.graph = fresh
            self.compiledURL = fresh.url
            self.ownsCompiledGraph = fresh.isPrivate
            try Task.checkCancellation()
            model = try MLModel(contentsOf: self.compiledURL, configuration: configuration)
        }
        let inputs = model.modelDescription.inputDescriptionsByName
        guard inputs["features"]?.multiArrayConstraint?.shape.map(\.intValue) == [1, GigaAMFrontend.melCount, self.featureFrameCount],
              inputs["features"]?.multiArrayConstraint?.dataType == .float32,
              inputs["feature_lengths"]?.multiArrayConstraint?.shape.map(\.intValue) == [1],
              inputs["feature_lengths"]?.multiArrayConstraint?.dataType == .int32 else { throw GigaAMError.incompatibleModel }
        let outputs = model.modelDescription.outputDescriptionsByName
        let logits = outputs.filter {
            let type = $0.value.multiArrayConstraint?.dataType
            return $0.key != GigaAMEncoderGraph.outputName &&
                $0.value.multiArrayConstraint?.shape.count == 3 && (type == .float16 || type == .float32)
        }
        let lengths = outputs.filter { $0.value.multiArrayConstraint?.shape.map(\.intValue) == [1] && $0.value.multiArrayConstraint?.dataType == .int32 }
        guard logits.count == 1, lengths.count == 1 else { throw GigaAMError.incompatibleModel }
        try Task.checkCancellation()
        self.logitsName = logits.first!.key
        self.lengthName = lengths.first!.key
        self.model = model
    }

    func unloadModel() {
        self.model = nil
        self.logitsName = nil
        self.lengthName = nil
    }

    func predict(features: [Float], frameCount: Int, captureEncoderFeatures: Bool = false) throws -> Output {
        try Task.checkCancellation()
        guard let model = self.model, let logitsName = self.logitsName, let lengthName = self.lengthName else { throw GigaAMError.notPrepared }
        guard frameCount > 0, frameCount <= self.featureFrameCount,
              features.count == GigaAMFrontend.melCount * frameCount else { throw GigaAMError.invalidAudio }
        let input = try MLMultiArray(shape: [1, NSNumber(value: GigaAMFrontend.melCount), NSNumber(value: self.featureFrameCount)], dataType: .float32)
        let data = input.dataPointer.bindMemory(to: Float.self, capacity: input.count)
        data.initialize(repeating: 0, count: input.count)
        for mel in 0..<GigaAMFrontend.melCount {
            for frame in 0..<frameCount {
                data[mel * self.featureFrameCount + frame] = features[mel * frameCount + frame]
            }
        }
        let lengths = try MLMultiArray(shape: [1], dataType: .int32)
        lengths[0] = NSNumber(value: Int32(frameCount))
        let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["features": input, "feature_lengths": lengths]))
        try Task.checkCancellation()
        guard let logits = result.featureValue(for: logitsName)?.multiArrayValue,
              let outputLengths = result.featureValue(for: lengthName)?.multiArrayValue else { throw GigaAMError.invalidOutput }
        let shape = logits.shape.map(\.intValue)
        guard shape.count == 3, shape[0] == 1, shape[2] > 1 else { throw GigaAMError.invalidOutput }
        let validFrames = try Self.validFrameCount(inputFrames: frameCount,
                                                   reportedFrames: outputLengths[0].intValue,
                                                   availableFrames: shape[1])
        var output = try Self.readLogits(logits, validFrames: validFrames)
        if captureEncoderFeatures {
            let states = result.featureValue(for: GigaAMEncoderGraph.outputName)?.multiArrayValue
            output.encoderValues = Self.readEncoder(states, outputFrames: shape[1], validFrames: validFrames)
        }
        try Task.checkCancellation()
        return output
    }

    /// Keep transcript readback independent of an unavailable optional dictionary output.
    static func readEncoder(_ states: MLMultiArray?, outputFrames: Int, validFrames: Int) -> [Float]? {
        guard let states, states.shape.map(\.intValue) == [1, outputFrames, GigaAMEncoderFeatures.dimension] else { return nil }
        return try? Self.readLogits(states, validFrames: validFrames).values
    }

    static func validFrameCount(inputFrames: Int, reportedFrames: Int, availableFrames: Int) throws -> Int {
        // The published FP16 graph rounds its length arithmetic above 2048
        // input frames: e.g. 2199 reports 551 rather than 550. Bound readback by
        // the true audio length and physical output, as on the ONNX path.
        guard inputFrames > 0, reportedFrames > 0, availableFrames > 0,
              reportedFrames <= availableFrames + 1 else { throw GigaAMError.invalidOutput }
        return min((inputFrames + 3) / 4, reportedFrames, availableFrames)
    }

    /// Published models may return FP16 and padded rows despite the model card.
    static func readLogits(_ logits: MLMultiArray, validFrames: Int) throws -> Output {
        let shape = logits.shape.map(\.intValue)
        let strides = logits.strides.map(\.intValue)
        guard shape.count == 3, strides.count == 3, shape[0] == 1,
              validFrames > 0, validFrames <= shape[1], shape[2] > 1,
              strides.allSatisfy({ $0 > 0 }), [.float16, .float32].contains(logits.dataType) else {
            throw GigaAMError.invalidOutput
        }
        let span = (shape[1] - 1) * strides[1] + (shape[2] - 1) * strides[2] + 1
        var values = [Float](repeating: 0, count: validFrames * shape[2])
        if logits.dataType == .float16 {
            #if arch(arm64)
            let source = logits.dataPointer.bindMemory(to: Float16.self, capacity: span)
            for frame in 0..<validFrames {
                for token in 0..<shape[2] {
                    values[frame * shape[2] + token] = Float(source[frame * strides[1] + token * strides[2]])
                }
            }
            #else
            // Swift Float16 is unavailable on Intel macOS. Core ML's numeric
            // subscript reads the same FP16 tensor using its actual strides.
            for frame in 0..<validFrames {
                for token in 0..<shape[2] {
                    let index = [NSNumber(value: 0), NSNumber(value: frame), NSNumber(value: token)]
                    values[frame * shape[2] + token] = logits[index].floatValue
                }
            }
            #endif
        } else {
            let source = logits.dataPointer.bindMemory(to: Float.self, capacity: span)
            for frame in 0..<validFrames {
                for token in 0..<shape[2] {
                    values[frame * shape[2] + token] = source[frame * strides[1] + token * strides[2]]
                }
            }
        }
        guard GigaAMFrontend.allFinite(values) else { throw GigaAMError.invalidOutput }
        return Output(values: values, frameCount: validFrames, vocabularySize: shape[2])
    }
}
