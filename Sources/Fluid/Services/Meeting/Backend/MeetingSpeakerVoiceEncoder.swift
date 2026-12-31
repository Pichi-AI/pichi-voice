import CryptoKit
import Foundation
#if arch(arm64)
import CoreML
import FluidAudio
#endif

/// Meeting inference and explicit enrollment share clip admission and extraction.
/// Only a prepared streaming session can keep the validated graph between requests.
nonisolated enum MeetingSpeakerVoiceEncoder {
    static func encode(
        samples: [MeetingSpeakerVoiceSamples],
        directory: URL = MeetingSpeakerVoiceModelArtifacts.packageURL(),
        validateDefaultRoot: Bool = true
    ) throws -> [MeetingSpeakerVoiceProfile] {
        let result = try self.encode(samples: samples, directory: directory, validateDefaultRoot: validateDefaultRoot, bound: nil)
        guard case let .measured(profiles) = result else { return [] }
        return profiles
    }

    static func encode(samples: [MeetingSpeakerVoiceSamples], directory: URL, validateDefaultRoot: Bool,
                       bound: MeetingOwnerVoiceVerifier.SingleVoiceBound?) throws -> MeetingOwnerVoiceVerifier.Encoding {
        #if arch(arm64)
        guard !samples.isEmpty else { return .measured([]) }
        return try self.withPreparedEncoder(directory: directory, validateDefaultRoot: validateDefaultRoot) { extractor, mask in
            try self.encodeClips(samples, bound: bound, extract: self.extraction(extractor, mask: mask))
        }
        #else
        return .measured([])
        #endif
    }

    static func encodeClips(_ samples: [MeetingSpeakerVoiceSamples], bound: MeetingOwnerVoiceVerifier.SingleVoiceBound?,
                            extract: ([Float]) throws -> [Float]) throws -> MeetingOwnerVoiceVerifier.Encoding {
        var profiles: [MeetingSpeakerVoiceProfile] = []
        for sample in samples.prefix(MeetingSpeakerVoiceSamples.maximumProfiles) {
            try Task.checkCancellation()
            guard sample.clips.count == 2 else { continue }
            var embeddings: [[Float]] = []
            for (index, clip) in sample.clips.enumerated() {
                try Task.checkCancellation()
                guard (48_000...160_000).contains(clip.count) else { continue }
                let embedding = try extract(clip)
                guard embedding.count == 256, embedding.allSatisfy(\.isFinite) else { continue }
                try Task.checkCancellation()
                if index == 0, samples.count == 1, bound?.excludes(embedding, for: sample) == true {
                    return .excludedByFirstClip
                }
                embeddings.append(embedding)
            }
            if embeddings.count == 2 { profiles.append(.init(token: sample.token, embeddings: embeddings)) }
        }
        return .measured(profiles)
    }

    /// The extractor is not Sendable. The lock serializes its synchronous use after
    /// transfer from the loading executor. Neither closure captures clips or a profile.
    final nonisolated class Prepared: @unchecked Sendable {
        private let lock = NSLock()
        private let validate: () throws -> Void
        private let extract: ([Float]) throws -> [Float]
        /// What the encoder said about the clips of the last request. The first clip of a voice stays
        /// the same while the last one moves on, so only one of them is new. Never keeps their sound.
        private var answers: [SHA256.Digest: [Float]] = [:]

        init(validate: @escaping () throws -> Void, extract: @escaping ([Float]) throws -> [Float]) {
            self.validate = validate
            self.extract = extract
        }

        var encoder: MeetingPreparedStreamingRuntime.OwnerEncoder {
            { samples, bound in try self.encode(samples: samples, bound: bound) }
        }

        private func encode(samples: [MeetingSpeakerVoiceSamples], bound: MeetingOwnerVoiceVerifier.SingleVoiceBound?) throws
            -> MeetingOwnerVoiceVerifier.Encoding {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return .measured([]) }
            let began = MeetingPCMRuntimeDiagnostics.begin(.voice)
            defer { MeetingPCMRuntimeDiagnostics.completed(.voice, since: began, samples: samples.count) }
            return try self.lock.withLock {
                try autoreleasepool {
                    try Task.checkCancellation()
                    try self.validate()
                    var answers: [SHA256.Digest: [Float]] = [:]
                    let encoding = try MeetingSpeakerVoiceEncoder.encodeClips(samples, bound: bound) { clip in
                        let id = clip.withUnsafeBytes { SHA256.hash(data: $0) }
                        let answer = try self.answers[id] ?? self.extract(clip)
                        if answer.count == 256, answer.allSatisfy(\.isFinite) { answers[id] = answer }
                        return answer
                    }
                    self.answers = answers
                    return encoding
                }
            }
        }
    }

    /// Guarded by the idle resource's existing lock. Never transport a reference
    /// voice from the idle runtime into the attempt that claims its weights.
    nonisolated struct IdleGraph {
        nonisolated struct Selection: Equatable, Sendable {
            let directory: URL
            let profileGeneration: UUID
            let enrollmentGeneration: UUID
        }
        private var value: (Selection, Prepared)?

        mutating func park(_ graph: Prepared, for selection: Selection) { self.value = (selection, graph) }

        mutating func take(for selection: Selection?) -> Prepared? {
            defer { self.value = nil }
            guard let (original, graph) = self.value, original == selection else { return nil }
            return graph
        }
    }

    #if arch(arm64)
    /// Cold capture only opens the graph. Idle preparation also primes it with
    /// synthetic silence before the existing one-shot resource handoff.
    static func prepareGraph(directory: URL, validateDefaultRoot: Bool, prime: Bool) throws -> Prepared {
        try self.withPreparedEncoder(directory: directory, validateDefaultRoot: validateDefaultRoot) { extractor, mask in
            if prime {
                _ = try extractor.getEmbeddings(audio: [Float](repeating: 0, count: 48_000), masks: [mask])
            }
            try Task.checkCancellation()
            return Prepared(validate: { try self.validate(directory, defaultRoot: validateDefaultRoot) },
                            extract: self.extraction(extractor, mask: mask))
        }
    }

    private static func extraction(_ extractor: EmbeddingExtractor, mask: [Float]) -> ([Float]) throws -> [Float] {
        { clip in try autoreleasepool { try extractor.getEmbeddings(audio: clip, masks: [mask]).first ?? [] } }
    }

    private static func validate(_ directory: URL, defaultRoot: Bool) throws {
        if defaultRoot { try MeetingSpeakerVoiceModelArtifacts.validateRootContainment() }
        try MeetingSpeakerVoiceModelArtifacts.validate(at: directory)
    }

    private static func withPreparedEncoder<T>(directory: URL, validateDefaultRoot: Bool,
        _ body: (EmbeddingExtractor, [Float]) throws -> T) throws -> T {
        try autoreleasepool {
            try Task.checkCancellation()
            #if os(iOS)
            let computeUnits: MLComputeUnits = .cpuOnly
            #else
            let computeUnits: MLComputeUnits = .cpuAndNeuralEngine
            #endif
            try self.validate(directory, defaultRoot: validateDefaultRoot)
            let configuration = MLModelConfiguration()
            configuration.computeUnits = computeUnits
            let model = try MLModel(contentsOf: directory, configuration: configuration)
            try Task.checkCancellation()
            guard let maskFrames = model.modelDescription.inputDescriptionsByName["mask"]?.multiArrayConstraint?.shape.last?.intValue,
                  (1...4096).contains(maskFrames) else {
                throw MeetingModelResidencyError.unsupportedProvider
            }
            let extractor = EmbeddingExtractor(embeddingModel: model)
            let mask = [Float](repeating: 1, count: maskFrames)
            return try body(extractor, mask)
        }
    }
    #endif

}
