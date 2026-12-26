import AVFoundation
import Foundation

/// Finds where the voice begins after a silence, so that a chosen word is heard at once.
nonisolated enum MeetingSoundStart {
    /// The levels are compared in steps of this many seconds.
    private static let step = 0.01
    /// How much sound around the silence shows what is quiet in this recording and what is a voice.
    private static let around = 1.0
    /// A voice begins a little before it can be told from the silence.
    private static let lead = 0.05
    private static let rate = 16_000.0

    /// The first sound between two moments of what plays, in one of its tracks. Without a silence there it is the first moment itself.
    static func find(in asset: AVAsset, track: CMPersistentTrackID? = nil, from start: Double, to end: Double) async -> Double {
        guard end > start else { return start }
        let from = max(0, start - self.around)
        guard let samples = try? await self.samples(of: asset, track: track, from: from, to: end + self.around), !Task.isCancelled else { return start }
        return from + self.find(in: samples, from: start - from, to: end - from)
    }

    /// The same in samples at 16 kHz. It only passes over silence and never over a sound.
    static func find(in samples: [Float], from start: Double, to end: Double) -> Double {
        let levels = self.levels(of: samples), sorted = levels.sorted()
        let first = Int(start / self.step), last = min(levels.count, Int(end / self.step))
        guard first >= 0, last - first > 1 else { return start }
        let quiet = sorted[sorted.count / 10], loud = sorted[sorted.count * 95 / 100]
        // A window that is all voice or all silence has nothing to tell.
        guard loud - quiet >= 12 else { return start }
        let limit = quiet + max(6, (loud - quiet) / 5)
        guard let sound = (first..<last - 1).first(where: { levels[$0] >= limit && levels[$0 + 1] >= limit }) else { return start }
        return max(start, Double(sound) * self.step - self.lead)
    }

    /// Decibels. High tones count more, or a weak consonant such as "с" would pass for silence.
    private static func levels(of samples: [Float]) -> [Float] {
        let size = Int(self.rate * self.step)
        guard samples.count >= size else { return [] }
        var before: Float = 0
        let powers = stride(from: 0, through: samples.count - size, by: size).map { start -> Float in
            var sum: Float = 0
            for sample in samples[start..<start + size] {
                let change = sample - 0.9 * before
                sum += change * change
                before = sample
            }
            return sum / Float(size)
        }
        return powers.indices.map { index in
            let near = powers[max(0, index - 1)...min(powers.count - 1, index + 1)]
            return 10 * log10(near.reduce(0, +) / Float(near.count) + 1e-10)
        }
    }

    private static func samples(of asset: AVAsset, track trackID: CMPersistentTrackID?, from start: Double, to end: Double) async throws -> [Float] {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first(where: { trackID == nil || $0.trackID == trackID }) else { return [] }
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000), end: CMTime(seconds: end, preferredTimescale: 48_000))
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: self.rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }
        defer { reader.cancelReading() }
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var part = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size)
            let status = part.withUnsafeMutableBytes { bytes in
                bytes.baseAddress.map { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: $0) } ?? noErr
            }
            guard status == noErr else { return [] }
            samples += part
        }
        return reader.status == .completed ? samples : []
    }
}
