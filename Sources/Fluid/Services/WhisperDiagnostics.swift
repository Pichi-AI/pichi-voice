import Foundation

/// Aggregate diagnostics only. No PCM is retained; thresholds describe sample
/// amplitude, not voice activity or a decision to discard quiet speech.
nonisolated struct WhisperSignalDiagnostics: Sendable, Equatable {
    static let sampleRate = 16_000
    static let quietAmplitude: Double = 0.001 // -60 dBFS per sample, not a VAD threshold.
    let sampleCount: Int
    let rms: Double
    let peak: Double
    let dc: Double
    let clippingFraction: Double
    let quietFraction: Double

    var durationMilliseconds: Double { Double(sampleCount) * 1_000 / Double(Self.sampleRate) }

    /// Also performs the provider's finite-input validation in the same pass.
    static func measure(_ samples: [Float]) -> Self? {
        guard !samples.isEmpty else { return nil }
        var squares: Double = 0
        var sum: Double = 0
        var peak: Double = 0
        var clipped = 0
        var quiet = 0
        for sample in samples {
            guard sample.isFinite else { return nil }
            let value = Double(sample)
            let amplitude = abs(value)
            squares += value * value
            sum += value
            peak = max(peak, amplitude)
            if amplitude >= 1 { clipped += 1 }
            if amplitude <= Self.quietAmplitude { quiet += 1 }
        }
        let count = Double(samples.count)
        return .init(sampleCount: samples.count, rms: sqrt(squares / count), peak: peak,
                     dc: sum / count, clippingFraction: Double(clipped) / count,
                     quietFraction: Double(quiet) / count)
    }
}

/// The library calls token.p a family-specific confidence hint. This summary
/// does not replace the app's confidence contract or imply calibrated accuracy.
nonisolated struct WhisperProbabilityDiagnostics: Sendable, Equatable {
    let validCount: Int
    let invalidCount: Int
    let mean: Double?

    static func measure<S: Sequence>(_ probabilities: S) -> Self where S.Element == Float {
        var count = 0
        var invalid = 0
        var sum: Double = 0
        for probability in probabilities {
            guard probability.isFinite, probability >= 0, probability <= 1 else {
                invalid += 1
                continue
            }
            count += 1
            sum += Double(probability)
        }
        return .init(validCount: count, invalidCount: invalid, mean: count == 0 ? nil : sum / Double(count))
    }

    /// Only registered language codes enter support logs, never arbitrary strings
    /// passed through the library's language fields.
    static func languageField(_ value: String?, supportedCodes: Set<String>, absent: String) -> String {
        guard let value else { return absent }
        return supportedCodes.contains(value) ? value : "unsupported"
    }

    /// Native timing zero means unmeasured. Invalid values must not look like a
    /// fast measured stage or enter logs as NaN/Inf.
    static func timingField(_ milliseconds: Float) -> String {
        guard milliseconds.isFinite, milliseconds > 0 else { return "unmeasured" }
        return String(format: "%.3f", milliseconds)
    }
}

/// Short Tiny calls use one bounded decode. Native quality scalars distinguish
/// uncertain wording from silence and repetition; low likelihood alone must not
/// erase speech. The policy follows the loaded artifact, never the UI language.
nonisolated enum WhisperShortInputPolicy {
    static let maximumSamples = 20 * WhisperSignalDiagnostics.sampleRate

    static func applies(modelFile: String?, sampleCount: Int) -> Bool {
        modelFile == "whisper-tiny-Q8_0.gguf" && (1...maximumSamples).contains(sampleCount)
    }

    struct Chunk: Sendable, Equatable {
        let temperature: Float
        let avgLogprob: Float
        let compressionRatio: Float
        let noSpeechProbability: Float
        let fallbacks: Int32
        let noSpeechTriggered: Bool
    }

    enum Decision: String, Sendable {
        case accepted, empty
        case missingQuality = "missing_quality"
        case invalidQuality = "invalid_quality"
        case noSpeech = "no_speech"
        case lowLogprob = "low_logprob"
        case compression = "compression"

        var preservesText: Bool { self == .accepted || self == .lowLogprob }
    }

    static func evaluate(hasText: Bool, chunks: [Chunk]) -> Decision {
        guard hasText else { return .empty }
        guard !chunks.isEmpty else { return .missingQuality }
        var uncertain = false
        for chunk in chunks {
            guard chunk.temperature.isFinite, chunk.temperature >= 0,
                  chunk.avgLogprob.isFinite, chunk.avgLogprob <= 0,
                  chunk.compressionRatio.isFinite, chunk.compressionRatio >= 0,
                  chunk.noSpeechProbability.isFinite, (0...1).contains(chunk.noSpeechProbability),
                  chunk.fallbacks >= 0 else { return .invalidQuality }
            // Logprob is a retry criterion, not proof that this audio contains no
            // words. Preserve the native final hypothesis when only wording is
            // uncertain. Still reject silence, malformed evidence and repetition
            // across every chunk, including chunks after an uncertain one.
            if chunk.noSpeechTriggered || chunk.noSpeechProbability >= 0.9 { return .noSpeech }
            if chunk.compressionRatio > 2.4 { return .compression }
            uncertain = uncertain || chunk.avgLogprob < -1
        }
        return uncertain ? .lowLogprob : .accepted
    }
}
