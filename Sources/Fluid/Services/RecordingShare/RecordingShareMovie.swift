@preconcurrency import AVFoundation
import Foundation

/// The exported mix keeps gaps and starts at the meeting origin. Place a completed
/// silent window capture on that same clock. Never pass the capture file to HTTP.
nonisolated struct RecordingShareMovie: Decodable, Equatable {
    let version: Int
    let status: String
    let startSeconds: Double
    let endSeconds: Double
    /// Read instead of the movie file when the times in the file are not enough.
    var pictures: AVAsset?

    private enum CodingKeys: String, CodingKey { case version, status, startSeconds, endSeconds }

    var earlyVideoEnd: Double? { status == "windowChanged" || status == "paused" ? endSeconds : nil }

    static func load(from index: URL, movie: URL) throws -> Self {
        func size(_ url: URL) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attributes[.size] as? Int, bytes > 0 else { throw RecordingShare.Failure.invalid }
            return bytes
        }
        guard try size(index) <= 4096, try size(movie) > 0 else { throw RecordingShare.Failure.invalid }
        let timing = try JSONDecoder().decode(Self.self, from: Data(contentsOf: index))
        // Leaving a call or pausing capture can finalize video before audio ends.
        // The writer only persists these reasons on a successful finish.
        guard timing.version == 1, timing.status == "completed" || timing.earlyVideoEnd != nil,
              timing.startSeconds >= 0,
              timing.endSeconds > timing.startSeconds, timing.endSeconds <= 86400 else { throw RecordingShare.Failure.invalid }
        return timing
    }

    /// Use the existing mix at the encoding boundary. Passthrough of an
    /// already encoded AAC mix can lose its priming edit (88 ms at 24 kHz).
    func export(movie: URL, composition: AVMutableComposition, mix: AVAudioMix, to output: URL) async throws {
        try Task.checkCancellation()
        let asset = self.pictures ?? AVURLAsset(url: movie)
        let tracks = try await asset.load(.tracks)
        guard tracks.count == 1, let video = tracks.first, video.mediaType == .video,
              let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw RecordingShare.Failure.invalid }
        let videoTime = try await video.load(.timeRange)
        let start = CMTime(seconds: startSeconds, preferredTimescale: 60_000)
        // Pictures from before the first sound have no place in the mix.
        let offset = max(start, .zero), early = offset - start
        let span = min(videoTime.duration, CMTime(seconds: endSeconds - startSeconds, preferredTimescale: 60_000)) - early
        guard composition.duration > offset, videoTime.duration.isNumeric, span > .zero else { throw RecordingShare.Failure.invalid }
        try picture.insertTimeRange(.init(start: videoTime.start + early, duration: span), of: video, at: offset)
        picture.preferredTransform = try await video.load(.preferredTransform)
        try Task.checkCancellation()
        guard let encoder = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)
        else { throw RecordingShare.Failure.invalid }
        encoder.metadata = []
        encoder.audioMix = mix
        encoder.shouldOptimizeForNetworkUse = true
        try await encoder.export(to: output, as: .mp4)
        try Task.checkCancellation()
        let result = AVURLAsset(url: output)
        let encoded = try await result.load(.tracks)
        guard encoded.count == 2, let soundTrack = encoded.first(where: { $0.mediaType == .audio }),
              let imageTrack = encoded.first(where: { $0.mediaType == .video }),
              try await soundTrack.load(.formatDescriptions).first?.mediaSubType.rawValue == kAudioFormatMPEG4AAC,
              try await imageTrack.load(.formatDescriptions).first?.mediaSubType.rawValue == kCMVideoCodecType_H264
        else { throw RecordingShare.Failure.invalid }
    }
}
