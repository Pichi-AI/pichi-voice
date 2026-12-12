import Foundation

/// A provider's actual segment boundary, in seconds from its input PCM start.
/// Unlike word alignment, one interval may contain multiple words or a sentence.
nonisolated struct ASRSegmentTiming: Codable, Sendable, Equatable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval

    /// Partial or malformed timing metadata must not silently discard wording or
    /// invent a speaker boundary. Admit only an ordered, physically valid complete
    /// segmentation whose rendered text still equals the provider's whole result.
    static func validated(_ segments: [Self], text: String, duration: TimeInterval) -> [Self] {
        guard duration.isFinite, duration > 0, !segments.isEmpty, segments.count <= 8_192 else { return [] }
        var previousEnd: TimeInterval = 0
        for segment in segments {
            guard !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  segment.start.isFinite, segment.end.isFinite, segment.start >= previousEnd,
                  segment.end > segment.start, segment.end <= duration + 1e-6 else { return [] }
            previousEnd = segment.end
        }
        func normalized(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        guard normalized(segments.map(\.text).joined(separator: " ")) == normalized(text) else { return [] }
        return segments
    }
}

/// The prepared execution policy reported by a provider. This is configuration,
/// not a measurement of GPU or Neural Engine utilization.
nonisolated struct TranscriptionExecutionStatus: Sendable, Equatable {
    enum Backend: String, Sendable {
        case cpu
        case gpu
        case neuralEngine

        var label: String {
            switch self {
            case .cpu: return "CPU"
            case .gpu: return "GPU"
            case .neuralEngine: return "Neural Engine"
            }
        }
    }

    let backend: Backend
    /// A bounded localization key supplied by the adapter, never a raw inference error.
    let fallbackReason: String?

    init(backend: Backend, fallbackReason: String? = nil) {
        self.backend = backend
        self.fallbackReason = fallbackReason
    }
}

enum IncrementalPreviewRequest: Error {
    case needsFullAudio
}

/// Providers using the existing append-only microphone route. A failed delta retries the
/// full PCM prefix through the same admitted provider and executor.
nonisolated protocol IncrementalDictationPreviewProviding: AnyObject {
    @MainActor func incrementalPreviewDeltaStart(totalSampleCount: Int) -> Int?
    func transcribeStreamingDelta(_ newSamples: [Float], totalSampleCount: Int) async throws -> ASRTranscriptionResult
}

extension TranscriptionProvider {
    @MainActor var usesFixedPreviewCadence: Bool { false }
    var pronunciationProfileModelKey: String? { nil }
    var executionStatus: TranscriptionExecutionStatus? { nil }
    @MainActor func beginAdmittedTranscription(leaseID: UUID) throws {}
    @MainActor func endAdmittedTranscription(leaseID: UUID) async {}
    /// Legacy providers with no pooled runtime retain their existing reference-owned teardown.
    func releaseResidency() async {}
    func importModel(from directory: URL) async throws {
        throw NSError(domain: "TranscriptionProvider", code: -2, userInfo: [
            NSLocalizedDescriptionKey: AppBrand.text("This speech model does not support importing a model folder."),
        ])
    }
    func restoreDefaultModelSource() async throws {
        throw NSError(domain: "TranscriptionProvider", code: -3, userInfo: [
            NSLocalizedDescriptionKey: AppBrand.text("This speech model does not support changing its model source."),
        ])
    }
    func validateDictionaryPronunciations(_ captures: [PronunciationEnrollmentCapture]) async throws -> Bool { true }

    func originalAudioEnrollment(_ evidence: DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture? {
        nil
    }
}
