import Foundation
import TranscribeCpp

/// Uses the already bundled native engine and the published GGUF unchanged.
/// Its owning GigaAMRuntime actor serializes loading, prediction and teardown.
final class GigaAMGGUFInference {
    private let modelURL: URL
    private let modelSHA256: String
    private var model: Model?
    private var session: Session?
    /// Set when the engine hands out its frame scores, for lost word boundaries.
    private var vocabulary: GigaAMVocabulary?
    private(set) var usesGPU = false
    var isLoaded: Bool { self.session != nil }
    var supportsEncoderFeatures: Bool { self.session?.supportsEncoderFeatureSnapshots == true }
    /// Whether the loaded engine hands out what restoring a lost word start needs.
    var restoresLostBoundaries: Bool { self.vocabulary != nil }

    init(modelURL: URL, modelSHA256: String) {
        self.modelURL = modelURL
        self.modelSHA256 = modelSHA256
    }

    deinit { self.unload() }

    func load(gpu: Bool) throws {
        self.unload()
        try autoreleasepool {
            try Task.checkCancellation()
            // Backend recovery must never reopen a different external file
            // under the frozen attempt's fingerprint.
            guard try GigaAMModelDescriptor.sha256(of: self.modelURL) == self.modelSHA256 else {
                throw GigaAMError.checksumMismatch(self.modelURL.lastPathComponent)
            }
            let model = try Model(path: self.modelURL.path, options: .init(backend: gpu ? .metal : .cpu))
            let capabilities = model.capabilities
            let device = try model.device
            guard model.arch == "gigaam", model.variant == "gigaam-v3-e2e-ctc",
                  capabilities.nativeSampleRate == 16_000,
                  capabilities.languages.contains("ru"), capabilities.maxTimestampKind == .token else {
                throw GigaAMError.incompatibleModel
            }
            guard gpu ? device.kind == "metal" : device.kind == "cpu" else {
                throw TranscribeError.backend("The requested GigaAM execution backend was not selected.")
            }
            let session = try model.session(.init(nThreads: Int32(min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)))))
            try Task.checkCancellation()
            self.model = model
            self.session = session
            self.vocabulary = Self.vocabulary(pieces: model.tokenPieces)
            self.usesGPU = gpu
        }
    }

    func unload() {
        autoreleasepool {
            self.session?.clearCancellationToken()
            self.session = nil
            self.model = nil
            self.vocabulary = nil
            self.usesGPU = false
        }
    }

    struct Output { let words: [GigaAMWordTiming]; let encoderFeatures: EncoderFeatureSnapshot? }

    /// The pinned model's tokenizer: 256 pieces and the CTC blank as its last entry.
    static func vocabulary(pieces: [String]?) -> GigaAMVocabulary? {
        guard let pieces, pieces.count == 257 else { return nil }
        return GigaAMVocabulary(tokens: pieces, blankID: 256,
                                unknownID: pieces.firstIndex(of: "<unk>"), subword: true)
    }

    private func compute<Result>(_ pass: () throws -> Result) throws -> Result {
        #if os(iOS)
        return self.usesGPU ? try pass() : try GigaAMPassThread.run(pass)
        #else
        return try pass()
        #endif
    }

    func predict(_ samples: [Float], cancellationToken: CancellationToken? = nil) throws -> [GigaAMWordTiming] {
        try self.predictDetailed(samples, cancellationToken: cancellationToken).words
    }

    func predictDetailed(_ samples: [Float], cancellationToken: CancellationToken? = nil,
                         captureEncoderFeatures: Bool = false) throws -> Output {
        try autoreleasepool {
            try Task.checkCancellation()
            guard let session = self.session else { throw GigaAMError.notPrepared }
            guard samples.count <= 22 * 16_000, samples.allSatisfy(\.isFinite) else { throw GigaAMError.invalidAudio }
            guard !samples.isEmpty else { return Output(words: [], encoderFeatures: nil) }
            if cancellationToken?.isCancelled == true { throw CancellationError() }
            // The native SDK requires a complete first analysis window, as the
            // legacy frontend does. Keep the unpadded duration for word bounds.
            let pcm = samples.count < GigaAMFrontend.fftSize
                ? samples + [Float](repeating: 0, count: GigaAMFrontend.fftSize - samples.count)
                : samples
            if let cancellationToken { session.setCancellationToken(cancellationToken) }
            defer { if cancellationToken != nil { session.clearCancellationToken() } }
            let result: Transcript
            var encoderFeatures: EncoderFeatureSnapshot?
            do {
                if captureEncoderFeatures {
                    let snapshot = try self.compute { try session.runWithOptionalEncoderFeatures(pcm,
                        options: .init(timestamps: .token, language: "ru")) }
                    result = snapshot.transcript
                    encoderFeatures = snapshot.encoderFeatures
                } else {
                    result = try self.compute { try session.run(pcm, options: .init(timestamps: .token, language: "ru")) }
                }
            } catch TranscribeError.aborted {
                // Native partial output must not escape cancellation as a result.
                throw CancellationError()
            }
            try Task.checkCancellation()
            if cancellationToken?.isCancelled == true { throw CancellationError() }
            guard result.timestampKind == .token,
                  result.tokens.count <= (pcm.count + 639) / 640 + 1 else { throw GigaAMError.invalidOutput }
            let tokens = try result.tokens.compactMap { token -> GigaAMCTC.EngineToken? in
                guard token.id >= 0, token.id <= 256, token.t0Ms >= 0, token.t1Ms >= token.t0Ms else {
                    throw GigaAMError.invalidOutput
                }
                if token.id == 0 || token.id == 256 { return nil }
                return GigaAMCTC.EngineToken(id: Int(token.id), startFrame: Int(token.t0Ms) / 40,
                    emission: GigaAMCTCEmission(piece: token.text, start: Double(token.t0Ms) / 1_000,
                                                end: Double(token.t1Ms) / 1_000, confidence: token.p))
            }
            // An engine without frame scores keeps its text as it is.
            let emissions: [GigaAMCTCEmission]
            if let vocabulary = self.vocabulary, let scores = try? session.ctcScores(),
               scores.classCount == vocabulary.tokens.count {
                emissions = GigaAMCTC.restoringLostBoundaries(in: tokens, logProbabilities: scores.logProbabilities,
                                                              vocabulary: vocabulary)
            } else {
                emissions = tokens.map(\.emission)
            }
            let words = try GigaAMCTC.words(emissions: emissions, subword: true,
                                           audioDuration: Double(samples.count) / 16_000)
            return Output(words: words, encoderFeatures: encoderFeatures)
        }
    }
}
