@preconcurrency import AVFoundation
import Foundation

/// The MOV carries only pictures. Its zero is the first accepted frame, not the first
/// audio packet or the moment ScreenCaptureKit finished starting.
nonisolated struct MeetingWindowMovie: Codable, Equatable, Sendable {
    enum Status: String, Codable, Error, Sendable {
        case starting, recording, completed, windowChanged, permission, storage, profile, codec, interrupted, paused, unavailable
        case limitReached, storageUnavailable, restricted
        /// Only while recording: the chosen window shows something else. Never saved with a movie.
        case waiting
    }

    var version = 1
    let startSeconds: Double
    let endSeconds: Double?
    let status: Status

    static func url(in directory: URL) -> URL { directory.appendingPathComponent("tracks/window.mov") }
    static func index(in directory: URL) -> URL { directory.appendingPathComponent("tracks/window.json") }

    static func isRegular(_ url: URL, maximumSize: Int64 = .max) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize,
              size > 0, size <= maximumSize else { return false }
        return true
    }

    static func tracksAreLocal(in directory: URL) -> Bool {
        let tracks = directory.appendingPathComponent("tracks", isDirectory: true)
        guard let values = try? tracks.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    static func read(in directory: URL) -> Self? {
        let index = self.index(in: directory)
        guard self.tracksAreLocal(in: directory), self.isRegular(index, maximumSize: 4096),
              let data = try? Data(contentsOf: index),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.version == 1, value.startSeconds.isFinite, value.startSeconds >= 0,
              value.endSeconds.map({ $0.isFinite && $0 > value.startSeconds }) ?? (value.status == .recording)
        else { return nil }
        return value
    }

    static func exists(in directory: URL) async -> Bool {
        self.read(in: directory) != nil && self.isRegular(self.url(in: directory))
    }

    func save(in directory: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.index(in: directory), options: .atomic)
    }

    /// Only consumed from a completed meeting. An open marker after a crash allows
    /// playback of the readable fragments, without finalizing or editing a live file.
    static func attach(in directory: URL, to composition: AVMutableComposition,
                       stretches: [MeetingSegmentPlaybackPlan.Stretch]) async -> Status? {
        guard !Task.isCancelled, let record = self.read(in: directory) else { return nil }
        let url = self.url(in: directory)
        guard self.isRegular(url) else { return .unavailable }
        let asset = AVURLAsset(url: url)
        do {
            let tracks = try await asset.load(.tracks)
            guard tracks.count == 1, let source = tracks.first, source.mediaType == .video,
                  try await source.load(.isPlayable) else { return .unavailable }
            let range = try await source.load(.timeRange)
            let end = min(record.endSeconds ?? .infinity, record.startSeconds + range.duration.seconds)
            guard range.start.isNumeric, range.duration.isNumeric, end.isFinite, end > record.startSeconds,
                  let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { return .unavailable }
            var keep = false
            defer { if !keep { composition.removeTrack(video) } }
            var previous = CMTime.zero
            let limit = composition.duration
            for stretch in stretches {
                try Task.checkCancellation()
                let lower = max(stretch.position, record.startSeconds)
                let upper = min(stretch.position + stretch.duration, end)
                guard upper > lower else { continue }
                let at = max(previous, CMTime(seconds: stretch.elapsed + (lower - stretch.position), preferredTimescale: 60_000))
                let start = range.start + CMTime(seconds: lower - record.startSeconds, preferredTimescale: 60_000)
                let duration = min(CMTime(seconds: upper - lower, preferredTimescale: 60_000), range.end - start, limit - at)
                guard duration > .zero else { continue }
                try video.insertTimeRange(CMTimeRange(start: start, duration: duration), of: source, at: at)
                previous = at + duration
            }
            keep = previous > .zero
            return keep ? (record.status == .recording ? .interrupted : record.status) : nil
        } catch {
            return .unavailable
        }
    }
}

nonisolated struct MeetingVideoEncoding: Equatable, Sendable {
    let width: Int
    let height: Int
    let bitsPerSecond: Int
    let fps: Int32
    var keyFrameSeconds = 3

    init(size: CGSize, quality: MeetingVideoQuality, screenRecording: Bool = false) {
        let box = CGSize(width: quality.height * 16 / 9, height: quality.height)
        let scale = min(box.width / max(1, size.width), box.height / max(1, size.height))
        self.width = max(2, Int(min(box.width, size.width * scale)) / 2 * 2)
        self.height = max(2, Int(min(box.height, size.height * scale)) / 2 * 2)
        self.bitsPerSecond = screenRecording ? (quality == .p720 ? 650_000 : 1_400_000) : quality.bitRate
        self.fps = screenRecording ? (quality == .p720 ? 10 : 15) : Int32(quality.fps)
    }
}

/// Confined to the capture task. The writer never waits for input readiness, and the
/// single retained surface lets a still window produce regular recovery fragments.
final nonisolated class MeetingWindowMovieWriter {
    typealias Status = MeetingWindowMovie.Status
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let directory: URL
    private let origin: CMTime
    private let encoding: MeetingVideoEncoding
    private var first: CMTime?
    private var last: CMTime?
    private var latest: (time: CMTime, pixels: CVPixelBuffer)?
    private var blockedAt: CMTime?
    private(set) var frameCount = 0
    private(set) var longestGap = CMTime.zero

    init(directory: URL, origin: CMTime, encoding: MeetingVideoEncoding) throws {
        self.directory = directory
        self.origin = origin
        self.encoding = encoding
        let url = MeetingWindowMovie.url(in: directory)
        guard origin.isNumeric, MeetingWindowMovie.tracksAreLocal(in: directory),
              !FileManager.default.fileExists(atPath: url.path),
              !FileManager.default.fileExists(atPath: MeetingWindowMovie.index(in: directory).path)
        else { throw Status.storage }
        self.writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        self.writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)
        self.writer.initialMovieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: encoding.width, AVVideoHeightKey: encoding.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: encoding.bitsPerSecond,
                AVVideoExpectedSourceFrameRateKey: encoding.fps,
                // Dense text is expensive at every keyframe. Keep the MOV recovery
                // interval independent from the maximum decoder seek distance.
                AVVideoMaxKeyFrameIntervalDurationKey: encoding.keyFrameSeconds,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        self.input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        self.input.expectsMediaDataInRealTime = true
        self.adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw Status.codec }
        writer.add(input)
    }

    func append(_ image: CVPixelBuffer?, at time: CMTime) throws {
        guard time.isNumeric, time >= origin else { return }
        if let last, time <= last { return }
        if let image {
            if let latest, time <= latest.time { return }
            guard CVPixelBufferGetWidth(image) == encoding.width, CVPixelBufferGetHeight(image) == encoding.height else {
                throw Status.codec
            }
            // A slide change can be the last real frame until the next heartbeat.
            // Keep one surface even when the encoder cannot accept it yet.
            latest = (time, image)
        }
        guard let latest, time >= latest.time else { return }
        if let last {
            let isRepeat = latest.time <= last
            if (time - last).seconds < (isRepeat ? 1 : 1 / Double(encoding.fps) - 0.01) { return }
        }
        if first == nil {
            do {
                try MeetingWindowMovie(startSeconds: (time - origin).seconds, endSeconds: nil, status: .recording).save(in: directory)
            } catch { throw Status.storage }
            guard writer.startWriting() else { throw self.failure }
            writer.startSession(atSourceTime: .zero)
            first = time
        }
        guard writer.status == .writing, let first else { throw self.failure }
        guard input.isReadyForMoreMediaData else {
            blockedAt = blockedAt ?? time
            if let blockedAt, (time - blockedAt).seconds > 3 { throw Status.codec }
            return
        }
        guard adaptor.append(latest.pixels, withPresentationTime: time - first) else { throw self.failure }
        blockedAt = nil
        if let last { longestGap = max(longestGap, time - last) }
        frameCount += 1
        last = time
    }

    private var failure: Status {
        let error = writer.error as NSError?
        return error?.domain == AVFoundationErrorDomain && error?.code == AVError.diskFull.rawValue ? .storage : .codec
    }

    func finish(at time: CMTime, reason: Status) async -> Status {
        guard let first, let last else {
            latest = nil
            if writer.status == .writing { writer.cancelWriting() }
            return reason == .completed ? .unavailable : reason
        }
        // A failed or stalled stream may not stretch a stale picture across the whole meeting.
        let end = max(last + CMTime(value: 1, timescale: 600), min(time, last + CMTime(seconds: 1.25, preferredTimescale: 600)))
        // A clean stop can arrive before the next heartbeat. Make one nonblocking
        // attempt to write an already admitted picture without moving the end.
        var outcome = reason
        if reason == .completed, time.isNumeric, let latest, latest.time > last,
           writer.status == .writing, input.isReadyForMoreMediaData {
            let at = max(latest.time, last + CMTime(value: 1, timescale: encoding.fps))
            if at < end {
                do { try append(nil, at: at) } catch { outcome = self.failure }
            }
        }
        latest = nil
        if writer.status == .writing {
            writer.endSession(atSourceTime: end - first)
            input.markAsFinished()
            await writer.finishWriting()
        }
        let status = writer.status == .completed ? outcome : self.failure
        // A video that closed late may have been deleted in the meantime. It must not come back as an entry without a file.
        guard MeetingWindowMovie.isRegular(MeetingWindowMovie.url(in: directory)) else { return .storage }
        do {
            let movie = MeetingWindowMovie(startSeconds: (first - origin).seconds, endSeconds: (end - origin).seconds, status: status)
            try movie.save(in: directory)
        } catch { return .storage }
        return status
    }
}
