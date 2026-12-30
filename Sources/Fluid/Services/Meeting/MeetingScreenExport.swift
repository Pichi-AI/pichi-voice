#if os(macOS)
@preconcurrency import AVFoundation
import Darwin
import Foundation

/// Finalize a local screen recording without transcoding HEVC. Only the
/// selected audio is encoded, once, as a single QuickTime-compatible mix.
nonisolated enum MeetingScreenExport {
    static func export(directory: URL, tracks: [MeetingAudioTrack], origin: CMTime, destination: URL,
                       admitted: @Sendable () -> Bool = { true }) async throws -> URL {
        try Task.checkCancellation()
        guard admitted() else { throw MeetingWindowMovie.Status.profile }
        let manager = FileManager.default
        let movie = MeetingWindowMovie.url(in: directory)
        guard origin.isNumeric, destination.isFileURL, directory.isFileURL,
              destination.pathExtension.lowercased() == "mov",
              let timing = MeetingWindowMovie.read(in: directory), timing.endSeconds != nil,
              MeetingWindowMovie.isRegular(movie) else { throw CocoaError(.fileReadCorruptFile) }
        guard !manager.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }

        let video = AVURLAsset(url: movie)
        let sources = try await video.load(.tracks)
        guard sources.count == 1, let picture = sources.first, picture.mediaType == .video,
              try await picture.load(.isPlayable) else { throw CocoaError(.fileReadCorruptFile) }
        let range = try await picture.load(.timeRange)
        guard range.isValid, range.start.isNumeric, range.duration.isNumeric, range.duration > .zero else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".screen-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let ready = staging.appendingPathComponent("recording.mov")
        let audio = tracks.filter { $0.chunks.contains { $0.finalizationState == .finalized && $0.byteCount > 0 } }
        try Task.checkCancellation()
        if audio.isEmpty {
            try manager.copyItem(at: movie, to: ready)
        } else {
            let start = origin.seconds + timing.startSeconds
            let firstSound = audio.flatMap(\.chunks).filter { $0.finalizationState == .finalized && $0.byteCount > 0 }
                .map { $0.presentationStart.seconds }.min() ?? start
            let zero = min(start, firstSound)
            let mix = AVMutableComposition()
            try await MeetingAudioExporter.compose(audio, from: directory, into: mix, origin: zero,
                                                   useHostClock: nil, staging: nil, copyItem: manager.copyItem(at:to:))
            let sound = staging.appendingPathComponent("sound.m4a")
            guard let encoder = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetAppleM4A) else {
                throw CocoaError(.fileWriteUnknown)
            }
            encoder.audioMix = MeetingAudioExporter.mix(of: mix.tracks)
            try Task.checkCancellation()
            try await encoder.export(to: sound, as: .m4a)
            let encoded = AVURLAsset(url: sound)
            let output = AVMutableComposition()
            guard let input = try await encoded.loadTracks(withMediaType: .audio).first,
                  let audioOut = output.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let videoOut = output.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw CocoaError(.fileReadCorruptFile) }
            let audioRange = try await input.load(.timeRange)
            guard audioRange.duration.isNumeric, audioRange.duration > .zero else { throw CocoaError(.fileReadCorruptFile) }
            try audioOut.insertTimeRange(audioRange, of: input, at: audioRange.start)
            try videoOut.insertTimeRange(range, of: picture, at: CMTime(seconds: start - zero, preferredTimescale: 60_000))
            guard let mux = AVAssetExportSession(asset: output, presetName: AVAssetExportPresetPassthrough) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try Task.checkCancellation()
            try await mux.export(to: ready, as: .mov)
        }
        try Task.checkCancellation()
        guard MeetingWindowMovie.isRegular(ready) else { throw CocoaError(.fileWriteUnknown) }
        // The staging folder and final file share a volume. No replacing a
        // destination that appeared between the preflight and publication.
        guard admitted() else { throw MeetingWindowMovie.Status.profile }
        guard renamex_np(ready.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw CocoaError(errno == EEXIST ? .fileWriteFileExists : .fileWriteUnknown)
        }
        return destination
    }
}
#endif
