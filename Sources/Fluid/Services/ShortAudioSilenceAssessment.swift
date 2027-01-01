import Foundation

/// FluidVoice short-audio measurements shared by dictation and optional meeting previews.
nonisolated struct ShortAudioSilenceAssessment: Equatable {
    let durationMilliseconds: Int
    let isEligible: Bool
    let shouldSkipTranscription: Bool
    let peakAmplitude: Float
    let rmsAmplitude: Float
    let maximumFrameRMS: Float

    static func assess(
        _ samples: ArraySlice<Float>,
        sampleRate: Int = 16_000
    ) -> Self {
        let durationMilliseconds = sampleRate > 0
            ? Int((Double(samples.count) / Double(sampleRate) * 1000).rounded())
            : 0
        let maximumSampleCount = max(sampleRate, 0) * 4
        guard !samples.isEmpty, sampleRate > 0, samples.count <= maximumSampleCount else {
            return Self(
                durationMilliseconds: durationMilliseconds,
                isEligible: false,
                shouldSkipTranscription: false,
                peakAmplitude: 0,
                rmsAmplitude: 0,
                maximumFrameRMS: 0
            )
        }

        let frameSize = max(sampleRate / 50, 1) // 20 ms
        var peak: Float = 0
        var totalSquareSum = 0.0
        var frameSquareSum = 0.0
        var frameSampleCount = 0
        var maximumFrameRMS: Float = 0

        for sample in samples {
            guard sample.isFinite else {
                return Self(
                    durationMilliseconds: durationMilliseconds,
                    isEligible: true,
                    shouldSkipTranscription: false,
                    peakAmplitude: peak,
                    rmsAmplitude: 0,
                    maximumFrameRMS: maximumFrameRMS
                )
            }

            let magnitude = abs(sample)
            peak = max(peak, magnitude)
            let square = Double(sample) * Double(sample)
            totalSquareSum += square
            frameSquareSum += square
            frameSampleCount += 1

            if frameSampleCount == frameSize {
                maximumFrameRMS = max(
                    maximumFrameRMS,
                    Float(sqrt(frameSquareSum / Double(frameSampleCount)))
                )
                frameSquareSum = 0
                frameSampleCount = 0
            }
        }

        if frameSampleCount > 0 {
            maximumFrameRMS = max(
                maximumFrameRMS,
                Float(sqrt(frameSquareSum / Double(frameSampleCount)))
            )
        }
        let rms = Float(sqrt(totalSquareSum / Double(samples.count)))

        // Calibrated conservatively against real FluidVoice captures. Requiring
        // all three conditions keeps quiet speech and short words on the ASR path.
        let shouldSkip = peak < 0.01 && rms < 0.002 && maximumFrameRMS < 0.0045
        return Self(
            durationMilliseconds: durationMilliseconds,
            isEligible: true,
            shouldSkipTranscription: shouldSkip,
            peakAmplitude: peak,
            rmsAmplitude: rms,
            maximumFrameRMS: maximumFrameRMS
        )
    }
}
