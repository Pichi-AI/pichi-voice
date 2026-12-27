@preconcurrency import AVFoundation
import Foundation

/// The part of `AVAudioFile` that the analysis reads with, so that a part of a recording's one file and a
/// file of its own look the same to it.
nonisolated protocol MeetingSoundReading: AnyObject {
    var processingFormat: AVAudioFormat { get }
    var length: Int64 { get }
    var framePosition: Int64 { get set }
    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws
}

nonisolated extension MeetingSoundReading {
    func read(into buffer: AVAudioPCMBuffer) throws { try self.read(into: buffer, frameCount: buffer.frameCapacity) }
}

nonisolated extension AVAudioFile: MeetingSoundReading {}

nonisolated extension MeetingRecordingReader: MeetingSoundReading {
    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws {
        let wanted: AVAudioFrameCount? = frameCount
        try self.read(into: buffer, frameCount: wanted)
    }
}

/// Where the sound of one chunk lies, with the size and digest it had when it was captured: a file of its
/// own (recordings before 0.9.3) or a range of frames in the recording's file.
nonisolated struct MeetingStoredSound: Equatable, Sendable {
    struct Place: Equatable, Sendable { var track: UInt32; var frames: Range<Int64> }

    var path: String
    var byteCount: Int64
    var sha256: String
    var place: Place?

    init(path: String, byteCount: Int64, sha256: String, place: Place? = nil) {
        self.path = path; self.byteCount = byteCount; self.sha256 = sha256; self.place = place
    }

    init(_ asset: MeetingAudioAsset) {
        self.init(path: asset.relativeFilePath, byteCount: asset.byteCount, sha256: asset.sha256 ?? "", place: asset.recordingPlace)
    }

    /// The track and the second at which the sound begins for a player of the file.
    func place(at url: URL) throws -> (track: UInt32?, second: Double) {
        guard let place else { return (nil, 0) }
        let (file, contents) = try MeetingRecordingLibrary.open(url)
        close(file)
        guard let track = contents.tracks.first(where: { $0.number == place.track }) else { throw MeetingRecordingContainer.Failure.unknownTrack }
        return (track.number, Double(place.frames.lowerBound) / track.sampleRate - contents.playbackStart)
    }

    func open(at url: URL) throws -> any MeetingSoundReading {
        guard let place else { return try AVAudioFile(forReading: url) }
        return try MeetingRecordingReader(url: url, track: place.track, frames: place.frames)
    }
}

nonisolated extension MeetingAudioEncoding {
    /// The sound as it was captured, rather than a copy made from it.
    var isCapture: Bool { self == .linearPCMFloat32CAFV1 || self == .aacLCRecordingV1 }
}

nonisolated extension MeetingAudioAsset {
    /// Nil for a file of its own.
    var recordingPlace: MeetingStoredSound.Place? {
        guard self.encoding == .aacLCRecordingV1, let track = self.recordingTrack, let first = self.startFrame,
              let count = self.frameCount, count > 0 else { return nil }
        return .init(track: track, frames: first..<(first + count))
    }
}

nonisolated extension MeetingAudioChunk {
    /// The sound to read, whichever way this recording keeps it.
    var storedSound: MeetingStoredSound {
        if let compact = self.compactAudio { return .init(compact) }
        if let capture = self.captureAnalysisAsset, capture.encoding == .aacLCRecordingV1 { return .init(capture) }
        return .init(path: self.relativeFilePath, byteCount: self.byteCount, sha256: self.sha256)
    }

    /// The chunk's sound as a file, for work that can only take a file.
    func soundFile(in sessionDirectory: URL) async throws -> MeetingSoundFile {
        let sound = self.storedSound, url = sessionDirectory.appendingPathComponent(sound.path, isDirectory: false)
        guard sound.place != nil else { return MeetingSoundFile(url: url, isTemporary: false) }
        let copy = MeetingSoundFile(url: sessionDirectory.appendingPathComponent("\(MeetingSoundFile.prefix)\(UUID().uuidString).caf"), isTemporary: true)
        let writer = Task.detached(priority: .userInitiated) { try Self.write(sound.open(at: url), to: copy.url) }
        try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
        return copy
    }

    private static func write(_ source: any MeetingSoundReading, to url: URL) throws {
        let target = try AVAudioFile(forWriting: url, settings: source.processingFormat.settings,
                                     commonFormat: .pcmFormatFloat32, interleaved: source.processingFormat.isInterleaved)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 32_768) else { throw MeetingRecordingContainer.Failure.decodingFailed("no buffer") }
        while source.framePosition < source.length {
            try Task.checkCancellation()
            try source.read(into: buffer, frameCount: buffer.frameCapacity)
            guard buffer.frameLength > 0 else { throw MeetingRecordingContainer.Failure.decodingFailed("the sound ended early") }
            try target.write(from: buffer)
        }
    }

    /// The chunk once its sound was found on the disk, measured and synced. Nothing is guessed: a chunk whose
    /// last packets have not been written yet throws `notYetWritten` and can be asked again.
    /// - Parameter isRecovering: the process that wrote it is gone, so what is missing at the end never comes.
    /// - Parameter verifiedPrefix: when loading saved metadata, only the checked prefix can acquire a new digest.
    func recovered(in sessionDirectory: URL, isRecovering: Bool = false, verifiedPrefix: () throws -> MeetingRecordingContents? = { nil }) throws -> MeetingAudioChunk {
        var chunk = self
        guard var asset = self.captureAnalysisAsset, asset.encoding == .aacLCRecordingV1 else {
            let file = try MeetingAudioFilePCMChunkSink.recoverClosedCapture(self, in: sessionDirectory)
            chunk.relativeFilePath = file.relativeFilePath
            chunk.byteCount = file.byteCount; chunk.sha256 = file.sha256
            chunk.finalizationState = .finalized
            chunk.captureAnalysisAsset = .init(role: .captureAnalysis, encoding: .linearPCMFloat32CAFV1,
                presence: .ready, relativeFilePath: file.relativeFilePath, byteCount: file.byteCount,
                sha256: file.sha256, sampleRate: file.sampleRate, channelCount: file.channelCount, frameCount: file.frameCount)
            return chunk
        }
        guard asset.relativeFilePath == MeetingRecordingStreamSink.relativePath, let place = asset.recordingPlace else {
            throw MeetingPCMSinkError.invalidRecoveryMetadata("invalid recovery extent")
        }
        let url = MeetingRecordingStream.url(in: sessionDirectory)
        let verifiedRecording = try verifiedPrefix()
        if isRecovering {
            let last = try verifiedRecording?.lastFrame(of: place.track) ?? MeetingRecordingReader.lastFrame(of: url, track: place.track)
            guard last > place.frames.lowerBound else { throw MeetingPCMSinkError.invalidRecoveryMetadata("the sound was never written") }
            if last < place.frames.upperBound { chunk.shorten(to: last - place.frames.lowerBound); asset = chunk.captureAnalysisAsset ?? asset }
        } else if let verifiedRecording, verifiedRecording.lastFrame(of: place.track) < place.frames.upperBound {
            // A normal read may be observing a live writer. Leave the partial for recovery at launch.
            throw MeetingRecordingContainer.Failure.notYetWritten
        }
        guard let known = asset.recordingPlace else { throw MeetingPCMSinkError.invalidRecoveryMetadata("invalid recovery extent") }
        let extent = try MeetingRecordingLibrary.extent(of: url, track: known.track, frames: known.frames, syncing: true)
        guard extent.sampleRate == asset.sampleRate, extent.channelCount == asset.channelCount else {
            throw MeetingPCMSinkError.invalidRecoveryMetadata("capture format does not match its recovery extent")
        }
        asset.presence = .ready; asset.byteCount = extent.byteCount; asset.sha256 = extent.sha256
        chunk.captureAnalysisAsset = asset
        chunk.byteCount = extent.byteCount; chunk.sha256 = extent.sha256
        chunk.finalizationState = .finalized
        return chunk
    }

    /// Whether a part of the recording's file holds less than the recorder gave it.
    func lacksSound(of captured: MeetingAudioChunk) -> Bool {
        guard let given = captured.captureAnalysisAsset, given.encoding == .aacLCRecordingV1, let frames = given.frameCount else { return false }
        return self.finalizationState != .finalized || (self.captureAnalysisAsset?.frameCount ?? 0) < frames
    }

    private mutating func shorten(to frames: Int64) {
        guard let rate = self.captureAnalysisAsset?.sampleRate, let count = self.captureAnalysisAsset?.frameCount, frames < count else { return }
        self.captureAnalysisAsset?.frameCount = frames
        if let mapping = try? self.clockMapping?.sliced(frames: 0..<Double(frames)), let end = mapping.spans.last?.hostEnd {
            self.clockMapping = mapping
            self.presentationEnd = end
        } else {
            self.clockMapping = nil
            let start = CMTime(value: self.presentationStart.value, timescale: self.presentationStart.timescale)
            let end = start + CMTime(seconds: Double(frames) / rate, preferredTimescale: 1_000_000_000)
            self.presentationEnd = .init(value: end.value, timescale: end.timescale)
        }
    }
}

/// A file of a chunk's sound. One that was made only for this is gone when nobody holds it any more.
final nonisolated class MeetingSoundFile: Sendable {
    static let prefix = ".analysis-part-"
    let url: URL
    private let isTemporary: Bool
    init(url: URL, isTemporary: Bool) { self.url = url; self.isTemporary = isTemporary }

    /// What a killed process left of its temporary files.
    static func removeLeftovers(in sessionDirectory: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: sessionDirectory.path)) ?? [] where name.hasPrefix(self.prefix) {
            try? FileManager.default.removeItem(at: sessionDirectory.appendingPathComponent(name))
        }
    }

    deinit { if self.isTemporary { try? FileManager.default.removeItem(at: self.url) } }
}

// MARK: - Recovery from the file alone

nonisolated extension MeetingRecordingReader {
    /// Start from byte zero even if playback already indexed this file. The checked scan only
    /// appends a run after its checksum matches, so earlier runs survive damage further on.
    static func verifiedPrefix(of url: URL) throws -> MeetingRecordingContents {
        let (file, _) = try MeetingRecordingLibrary.open(url)
        defer { close(file) }
        var prefix = MeetingRecordingContents()
        do {
            try prefix.read(file, checking: true)
        } catch MeetingRecordingContainer.Failure.damaged {
            return prefix
        }
        return prefix
    }

    /// The end of what can be decoded of a source, in frames.
    static func lastFrame(of url: URL, track number: UInt32) throws -> Int64 {
        let (file, contents) = try MeetingRecordingLibrary.open(url)
        close(file)
        return contents.lastFrame(of: number)
    }

    /// What the recorder wrote into the file about each finished part of a source.
    static func capsules(in sessionDirectory: URL, trackID: MeetingAudioTrackID?, kind: MeetingAudioTrackKind) throws -> [MeetingAudioRecoveryCapsule] {
        guard let contents = try self.contents(in: sessionDirectory) else { return [] }
        let decoder = JSONDecoder()
        return contents.marks.compactMap { mark in
            guard let capsule = try? decoder.decode(MeetingAudioRecoveryCapsule.self, from: mark.json),
                  capsule.kind == kind, trackID == nil || capsule.trackID == trackID,
                  capsule.sessionID == UUID(uuidString: sessionDirectory.lastPathComponent),
                  let asset = capsule.chunk.captureAnalysisAsset, asset.encoding == .aacLCRecordingV1,
                  asset.recordingPlace?.track == MeetingRecordingStream.Source(kind).number,
                  capsule.chunk.clockMapping.map({ (try? $0.validated(expectedFrameCount: asset.frameCount)) != nil }) ?? true
            else { return nil }
            return capsule
        }
    }

    /// The parts a killed process had begun and not finished. Where a part belongs on the recording's clock was
    /// written at its beginning, how far it goes is what the file holds.
    static func openParts(in sessionDirectory: URL, kind: MeetingAudioTrackKind, except known: Set<MeetingAudioChunkID>,
                          usesHostClock: Bool, noteLoss: () -> Void) throws -> [MeetingAudioChunk] {
        guard let contents = try self.contents(in: sessionDirectory) else { return [] }
        let number = MeetingRecordingStream.Source(kind).number
        guard let track = contents.tracks.first(where: { $0.number == number }) else { return [] }
        let ledger = MeetingAudioChunkLedgerStore(sessionDirectory: sessionDirectory)
        let parts = contents.marks.compactMap { MeetingRecordingPart.decode($0.json) }.filter { $0.track == number }
        return parts.enumerated().compactMap { index, part in
            guard let intent = part.intent, !known.contains(intent.chunkID), intent.sequence >= 0, intent.canonicalStart.timescale > 0 else { return nil }
            let next = parts.dropFirst(index + 1).first?.firstFrame ?? .max
            let frames = min(next, contents.lastFrame(of: number)) - part.firstFrame
            // A part mark follows the first accepted buffer. A mark alone proves lost input.
            guard frames > 0 else { noteLoss(); return nil }
            var (time, counted) = (intent.canonicalStart, 0.0)
            // Frames are counted as they were captured; a source whose rate was converted has its own count.
            if let checkpoint = try? ledger.readCheckpoint(for: intent.chunkID), checkpoint.chunkID == intent.chunkID,
               checkpoint.writtenFrames >= 0, intent.sourceFormat.sampleRate > 0 {
                let written = Double(checkpoint.writtenFrames) / intent.sourceFormat.sampleRate * track.sampleRate
                // The journal can reach disk before the last AAC fragment. Keep only the sound on disk.
                if written.rounded(.down) > Double(frames) { noteLoss() }
                if written <= Double(frames), let last = checkpoint.lastCanonicalPTS, last > time { (time, counted) = (last, written) }
            }
            let end = CMTime(value: time.value, timescale: time.timescale)
                + CMTime(seconds: (Double(frames) - counted) / track.sampleRate, preferredTimescale: 1_000_000_000)
            let presentationEnd = MeetingMediaTime(value: end.value, timescale: end.timescale)
            return MeetingAudioChunk(id: intent.chunkID, sequence: intent.sequence, relativeFilePath: MeetingRecordingStreamSink.relativePath,
                presentationStart: intent.canonicalStart, presentationEnd: presentationEnd, discontinuities: [], sha256: "", byteCount: 0,
                finalizationState: .writing, audioSchemaVersion: 2,
                captureAnalysisAsset: .init(role: .captureAnalysis, encoding: .aacLCRecordingV1, presence: .partial,
                    relativeFilePath: MeetingRecordingStreamSink.relativePath, byteCount: 0, sampleRate: track.sampleRate,
                    channelCount: track.channelCount, frameCount: frames, recordingTrack: number, startFrame: part.firstFrame),
                clockMapping: usesHostClock ? .init(frameCount: frames, spans: [.init(frameStart: 0, frameEnd: Double(frames),
                    hostStart: intent.canonicalStart, hostEnd: presentationEnd)]) : nil)
        }
    }

    private static func contents(in sessionDirectory: URL) throws -> MeetingRecordingContents? {
        let url = MeetingRecordingStream.url(in: sessionDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let (file, contents) = try MeetingRecordingLibrary.open(url)
        close(file)
        return contents
    }
}
