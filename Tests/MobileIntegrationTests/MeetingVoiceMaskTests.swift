import Foundation
@testable import PichiVoiceMobile
import XCTest

final class MeetingVoiceMaskTests: XCTestCase {
    func testStreamingThroughUnevenPacketsPreservesEveryFrameAndFilterState() {
        let input = self.voice(pitch: 120, seconds: 0.5)
        let expected = masked(input)
        var streamed = input
        let mask = MeetingVoiceMask(seed: 32)
        streamed.withUnsafeMutableBufferPointer { all in
            // Include an empty packet and packet boundaries unrelated to the analysis.
            for range in [0..<0, 0..<1, 1..<39, 39..<3_211, 3_211..<all.count] {
                mask.process(UnsafeMutableBufferPointer(rebasing: all[range]))
            }
        }
        XCTAssertEqual(streamed, expected)
    }

    func testFreshOrResetMaskKeepsSilenceAndDropsEarlierSpeech() {
        let mask = MeetingVoiceMask(seed: 32)
        XCTAssertEqual(masked([Float](repeating: 0, count: 400), by: mask), [Float](repeating: 0, count: 400))
        let speech = self.voice(pitch: 210, seconds: 0.3)
        mask.reset()
        let first = masked(speech, by: mask)
        mask.reset()
        XCTAssertEqual(masked([Float](repeating: 0, count: 2_011), by: mask), [Float](repeating: 0, count: 2_011))
        mask.reset()
        XCTAssertEqual(masked(speech, by: mask), first, "A reset mask starts as a new one")
    }

    /// A low voice goes up and a high one goes down, for every recording.
    func testTheVoiceMovesToAnotherRegister() throws {
        for seed: UInt32 in [0, 1, 32, 0xffff, .max] {
            let low = try XCTUnwrap(self.pitch(of: masked(self.voice(pitch: 120, seconds: 1.5), by: .init(seed: seed))))
            XCTAssertTrue((175...230).contains(low), "seed \(seed): \(low) Hz")
            let high = try XCTUnwrap(self.pitch(of: masked(self.voice(pitch: 215, seconds: 1.5), by: .init(seed: seed))))
            XCTAssertTrue((98...142).contains(high), "seed \(seed): \(high) Hz")
        }
    }

    /// A person far from the microphone is as quiet as this.
    func testAQuietVoiceMovesAsWell() throws {
        let quiet = self.voice(pitch: 120, seconds: 1.5).map { $0 * 0.003 }
        XCTAssertLessThan(self.level(quiet[...]), 0.002)
        let moved = try XCTUnwrap(self.pitch(of: masked(quiet).map { $0 * 300 }))
        XCTAssertTrue((175...230).contains(moved), "\(moved) Hz")
    }

    /// What makes one vowel differ from another stays in its order, and no longer where the speaker had it.
    func testTheSoundOfTheVocalTractMovesAndStaysClear() throws {
        let formant = 1_400.0
        for (pitch, moved) in [(120.0, 1_520.0...1_960.0), (215.0, 900.0...1_290.0)] {
            let output = masked(self.voice(pitch: pitch, formant: formant, seconds: 1.5))
            let (peak, contrast) = self.outlinePeak(Array(output.suffix(1_600)), in: 800...2_300)
            XCTAssertTrue(moved.contains(peak), "\(pitch) Hz voice: the peak is at \(peak) Hz")
            XCTAssertGreaterThan(contrast, 2.5, "\(pitch) Hz voice: the peak is flattened")
        }
    }

    func testLoudnessAndPausesFollowTheSource() {
        let word = self.voice(pitch: 130, seconds: 0.6), pause = [Float](repeating: 0, count: 6_400)
        for loudness: Float in [0.05, 0.3, 1] {
            let output = masked((word + pause + word).map { $0 * loudness })
            let delay = MeetingVoiceMask.delay
            let second = word.count + pause.count
            for start in [0, second] {
                let steady = start + 3_200..<start + word.count - 800
                let change = 20 * log10(self.level(output[steady.lowerBound + delay..<min(output.count, steady.upperBound + delay)])
                    / self.level(word[steady.lowerBound - start..<steady.upperBound - start].map { $0 * loudness }[...]))
                XCTAssertLessThan(abs(change), 1.5, "\(loudness)")
            }
            let silent = word.count + delay + 1_600..<second
            XCTAssertLessThan(self.level(output[silent]), 0.000_1, "A pause stays silent")
        }
    }

    func testRecordingProfilesProduceDifferentVoices() {
        let speech = self.voice(pitch: 120, seconds: 0.3)
        XCTAssertNotEqual(masked(speech, by: .init(seed: 0)), masked(speech, by: .init(seed: 0xffff)))
        XCTAssertEqual(masked(speech, by: .init(seed: 7)), masked(speech, by: .init(seed: 7)))
    }

    func testHostileInputCannotPersistNonFiniteOrOutOfRangeAudio() {
        let pattern: [Float] = [.nan, .infinity, -.infinity, .greatestFiniteMagnitude,
                                0, -.greatestFiniteMagnitude, 0.5, -0.75]
        let mask = MeetingVoiceMask(seed: 32)
        let output = masked(Array(repeating: pattern, count: 500).flatMap { $0 }, by: mask)
        XCTAssertTrue(output.allSatisfy { $0.isFinite && abs($0) <= 1 })
        XCTAssertTrue(output.contains { abs($0) > 0.001 })
        // What came before does not spoil the speech that follows.
        let speech = masked(self.voice(pitch: 120, seconds: 1), by: mask)
        XCTAssertTrue(speech.allSatisfy(\.isFinite))
        XCTAssertGreaterThan(self.level(speech.suffix(4_000)), 0.02)
    }

    private func masked(_ input: [Float], by mask: MeetingVoiceMask = MeetingVoiceMask(seed: 32)) -> [Float] {
        var result = input
        result.withUnsafeMutableBufferPointer { mask.process($0) }
        return result
    }

    /// Harmonics of one pitch under a smooth outline with a single peak.
    private func voice(pitch: Double, formant: Double = 700, seconds: Double) -> [Float] {
        let harmonics = (1...Int(5_000 / pitch)).map { number -> (frequency: Double, weight: Double) in
            let frequency = Double(number) * pitch, distance = (frequency - formant) / 250
            return (frequency, (0.05 + exp(-distance * distance)) / (1 + frequency / 1_500))
        }
        return (0..<Int(seconds * 16_000)).map { frame in
            let time = Double(frame) / 16_000
            return Float(0.12 * harmonics.reduce(0) { $0 + $1.weight * sin(2 * .pi * $1.frequency * time + $1.frequency) })
        }
    }

    private func level(_ samples: ArraySlice<Float>) -> Float {
        (samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, samples.count))).squareRoot()
    }

    private func pitch(of samples: [Float]) -> Double? {
        let steady = Array(samples.suffix(4_000))
        let scores = (60...200).map { lag -> (lag: Int, score: Float) in
            var sum: Float = 0
            for index in 0..<3_000 { sum += steady[index] * steady[index + lag] }
            return (lag, sum)
        }
        guard let best = scores.map(\.score).max(), best > 0,
              // The shortest of nearly equal delays is the period, the others are its multiples.
              let first = scores.indices.dropFirst().dropLast().first(where: {
                  scores[$0].score > 0.85 * best && scores[$0].score >= scores[$0 - 1].score && scores[$0].score >= scores[$0 + 1].score
              }) else { return nil }
        return 16_000 / Double(scores[first].lag)
    }

    /// Where the energy of 300 Hz wide bands is highest, and how far it stands above the quietest one.
    /// A tenth of a second tells 10 Hz apart, the step between the tones asked for.
    private func outlinePeak(_ samples: [Float], in range: ClosedRange<Double>) -> (Double, Double) {
        let bands = stride(from: range.lowerBound, through: range.upperBound, by: 50).map { center -> (Double, Double) in
            let parts = stride(from: center - 150, through: center + 150, by: 10).map { hertz -> Double in
                let weight = 1 - abs(hertz - center) / 160
                return weight * pow(self.toneAmplitude(samples, hertz), 2)
            }
            return (center, parts.reduce(0, +).squareRoot())
        }
        guard let best = bands.max(by: { $0.1 < $1.1 }), let least = bands.map(\.1).min() else { return (0, 0) }
        return (best.0, best.1 / max(least, 1e-9))
    }

    private func toneAmplitude(_ samples: [Float], _ hz: Double) -> Double {
        var real = 0.0
        var imaginary = 0.0
        for (frame, sample) in samples.enumerated() {
            let angle = Double(frame) * 2 * .pi * hz / 16_000
            real += Double(sample) * cos(angle)
            imaginary += Double(sample) * sin(angle)
        }
        return hypot(real, imaginary)
    }
}
