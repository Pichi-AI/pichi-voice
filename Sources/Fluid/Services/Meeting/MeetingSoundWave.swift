import Accelerate
import AVFoundation
import Foundation

/// How loud a recording is from its beginning to its end, for a picture of its sound.
nonisolated struct MeetingSoundWave: Equatable, Sendable {
    /// More than the widest page has bars. An hour and a short paragraph take the same memory.
    static let steps = 960

    let duration: Double
    /// The sound power of each step. Nil where nothing was recorded, or where it has not been read yet.
    private(set) var powers: [Float?]
    /// Every piece of the sound was read to its end.
    private(set) var isComplete = false

    init(duration: Double, powers: [Float?] = Array(repeating: nil, count: Self.steps)) {
        self.duration = duration
        self.powers = powers
    }

    /// Heights from 0, silence, to 1. They compare a recording with itself, so a quiet one and one whose bars last
    /// ten seconds each still show where somebody speaks.
    func bars(_ count: Int) -> [Float] {
        guard count > 0 else { return [] }
        let levels = (0..<count).map { bar -> Float? in
            let first = bar * self.powers.count / count, last = max(first + 1, (bar + 1) * self.powers.count / count)
            // Count only the part already read, without allocating an array for each bar.
            var sum: Float = 0, known = 0
            for case let power? in self.powers[first..<min(last, self.powers.count)] {
                sum += power
                known += 1
            }
            return known == 0 ? nil : 10 * log10(sum / Float(known) + 1e-10)
        }
        let sorted = levels.compactMap { $0 }.sorted()
        guard !sorted.isEmpty else { return Array(repeating: 0, count: count) }
        let loud = sorted[(sorted.count - 1) * 95 / 100], quiet = sorted[sorted.count / 20]
        // Even noise is no speech, and the deepest silence does not press everything else to the top.
        guard loud > -75 else { return Array(repeating: 0, count: count) }
        let floor = max(loud - 36, min(loud - 14, quiet))
        // Squared, or the voices of a conversation would all look equally loud.
        return levels.map { level in level.map { pow(min(1, max(0, ($0 - floor) / (loud - floor))), 2) } ?? 0 }
    }

    /// An output can finish normally at an early EOF. Count internal time lost
    /// across the whole interval, separately from resampler delay at its end.
    struct DecodedInterval {
        private var through: TimeInterval
        private var gaps: TimeInterval = 0
        private var rate: Double = 0

        init(start: TimeInterval) { self.through = start }

        mutating func include(start: TimeInterval, frames: Int, rate: Double) {
            self.gaps += max(0, start - self.through)
            self.through = max(self.through, start + Double(frames) / rate)
            self.rate = rate
        }

        func covers(end: TimeInterval, isMix: Bool, step: TimeInterval) -> Bool {
            guard self.rate > 0 else { return false }
            let sample = 1 / self.rate
            let rounding = sample + 1.0 / 48_000
            guard self.gaps <= rounding else { return false }
            // AVAssetReaderAudioMixOutput trims six samples in our 16/48 kHz mix.
            // Leave at least one sample in the last visible interval.
            let tail = isMix ? min(0.001, max(0, step - sample)) : min(rounding, step / 2)
            return self.through + tail >= end
        }
    }

    /// Reads the sound piece by piece and shows what is known so far. An hour takes a while on an old iPad.
    static func read(_ asset: AVAsset, stretches: [MeetingSegmentPlaybackPlan.Stretch], duration: Double,
                     show: @Sendable (MeetingSoundWave) async -> Void) async throws -> MeetingSoundWave {
        var wave = MeetingSoundWave(duration: duration)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard duration.isFinite, duration > 0, !stretches.isEmpty, let track = tracks.first else { return wave }
        var sums = [Double](repeating: 0, count: self.steps), counts = [Int](repeating: 0, count: self.steps)
        let clock = ContinuousClock()
        var began = clock.now, unread = stretches.count
        for stretch in stretches {
            try Task.checkCancellation()
            // One damaged minute stays flat, the others are shown.
            guard stretch.position.isFinite, stretch.position >= 0, stretch.position < duration,
                  stretch.elapsed.isFinite, stretch.elapsed >= 0, stretch.duration.isFinite, stretch.duration > 0,
                  let reader = try? AVAssetReader(asset: asset) else { continue }
            reader.timeRange = CMTimeRange(start: CMTime(seconds: stretch.elapsed, preferredTimescale: 48_000),
                                           duration: CMTime(seconds: stretch.duration, preferredTimescale: 48_000))
            var settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ]
            let output: AVAssetReaderOutput
            if tracks.count == 1 {
                output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            } else {
                // The voices of a call lie in tracks of their own and are shown as they are heard, together.
                settings[AVSampleRateKey] = 16_000; settings[AVNumberOfChannelsKey] = 1
                output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
            }
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { continue }
            reader.add(output)
            guard reader.startReading() else { continue }
            defer { reader.cancelReading() }
            // A completed reader can still have returned no data or stopped at a
            // short source. Track each requested interval independently of the
            // deliberate gaps between them.
            var interval = DecodedInterval(start: stretch.elapsed)
            var decoded = true
            while let buffer = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                let origin = buffer.presentationTimeStamp.seconds
                let start = origin - stretch.elapsed + stretch.position
                guard let rate = self.add(buffer, at: start, of: duration, to: &sums, counts: &counts) else {
                    decoded = false
                    continue
                }
                interval.include(start: origin, frames: buffer.numSamples, rate: rate)
                guard clock.now - began > .milliseconds(200) else { continue }
                wave.powers = self.powers(sums, counts)
                await show(wave)
                // Half of the time belongs to the sound that plays. iPadOS also ends a hidden app that never rests.
                try await Task.sleep(for: .milliseconds(200))
                began = clock.now
            }
            if reader.status == .completed, decoded,
               interval.covers(end: stretch.elapsed + stretch.duration, isMix: tracks.count > 1, step: duration / Double(self.steps)) {
                unread -= 1
            }
        }
        wave.powers = self.powers(sums, counts)
        wave.isComplete = unread == 0
        return wave
    }

    private static func powers(_ sums: [Double], _ counts: [Int]) -> [Float?] {
        zip(sums, counts).map { $1 == 0 ? nil : Float($0 / Double($1)) }
    }

    /// Return the rate only when every frame was read as interleaved Float32.
    private static func add(
        _ buffer: CMSampleBuffer, at start: Double, of duration: Double, to sums: inout [Double], counts: inout [Int]
    ) -> Double? {
        guard let description = buffer.formatDescription?.audioStreamBasicDescription,
              description.mSampleRate.isFinite, description.mSampleRate > 0, buffer.numSamples > 0,
              description.mChannelsPerFrame > 0, start.isFinite else { return nil }
        let channels = Int(description.mChannelsPerFrame), step = duration / Double(self.steps)
        let rate = description.mSampleRate
        return try? buffer.withAudioBufferList { list, _ -> Double? in
            guard list.count == 1, let audio = list.first, audio.mNumberChannels == description.mChannelsPerFrame,
                  buffer.numSamples <= Int(audio.mDataByteSize) / MemoryLayout<Float>.size / channels,
                  let data = audio.mData?.assumingMemoryBound(to: Float.self) else { return nil }
            var frame = 0
            while frame < buffer.numSamples {
                let index = Int(min(Double(self.steps - 1), max(0, (start + Double(frame) / rate) / step)))
                let end = Int(min(Double(buffer.numSamples), max(0, ((Double(index + 1) * step - start) * rate).rounded(.up))))
                let next = index == self.steps - 1 ? buffer.numSamples : min(buffer.numSamples, max(frame + 1, end))
                var sum: Float = 0
                vDSP_svesq(data + frame * channels, 1, &sum, vDSP_Length((next - frame) * channels))
                guard sum.isFinite else { return nil }
                sums[index] += Double(sum)
                counts[index] += (next - frame) * channels
                frame = next
            }
            return rate
        }
    }
}
