@preconcurrency import AVFoundation
import CryptoKit
import Foundation

/// Reads one source of a recording's file by frames, as `AVAudioFile` reads a file of its own. Frame 0 is the
/// first frame of the asked range. It works on a finished file and on one that is still being written.
final nonisolated class MeetingRecordingReader {
    typealias Container = MeetingRecordingContainer

    let processingFormat: AVAudioFormat
    let length: Int64
    /// Setting it is cheap; the next read decodes from the packets around the new place.
    var framePosition: Int64 = 0 { didSet { if self.framePosition != oldValue, !self.isAdvancing { self.decoder = nil } } }

    private let file: Int32
    private let track: Container.Track
    private let runs: [Container.Run]
    private let firstDecodedFrame: Int64
    private var isAdvancing = false
    private var decoder: AVAudioConverter?
    private var nextPacket: Int64 = 0
    private var ready: AVAudioPCMBuffer?
    private var readyOffset = 0
    /// Decoded frames to throw away before the next wanted one.
    private var surplus: Int64 = 0

    /// - Parameter frames: nil for everything the source has.
    init(url: URL, track number: UInt32, frames: Range<Int64>? = nil) throws {
        let (file, contents) = try MeetingRecordingLibrary.open(url)
        var adopted = false
        defer { if !adopted { close(file) } }
        guard let track = contents.tracks.first(where: { $0.number == number }), let runs = contents.runs[number], !runs.isEmpty
        else { throw Container.Failure.unknownTrack }
        let available = contents.packetCount(of: number) * Container.framesPerPacket - track.leadIn
        let range = frames ?? 0..<max(0, available)
        guard range.upperBound <= available, range.lowerBound >= -track.leadIn else { throw Container.Failure.notYetWritten }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: track.sampleRate,
                                         channels: AVAudioChannelCount(track.channelCount), interleaved: false)
        else { throw Container.Failure.decodingFailed("format") }
        self.processingFormat = format; self.length = Int64(range.count)
        self.file = file; self.track = track; self.runs = runs
        self.firstDecodedFrame = range.lowerBound + track.leadIn
        adopted = true
    }

    deinit { close(self.file) }

    /// Fills the buffer, or less at the end. A buffer of no frames means the end was reached.
    func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount? = nil) throws {
        buffer.frameLength = 0
        let wanted = min(Int64(min(frameCount ?? buffer.frameCapacity, buffer.frameCapacity)), self.length - self.framePosition)
        guard wanted > 0, let target = buffer.floatChannelData else { return }
        let interleaved = buffer.format.isInterleaved, channels = self.track.channelCount
        guard Int(buffer.format.channelCount) == channels, buffer.format.sampleRate == self.track.sampleRate else { throw Container.Failure.decodingFailed("buffer format") }
        if self.decoder == nil { try self.seek(to: self.firstDecodedFrame + self.framePosition) }
        var done = 0
        while done < Int(wanted) {
            if self.ready.map({ self.readyOffset >= Int($0.frameLength) }) ?? true { try self.decodeMore() }
            guard let ready = self.ready, let source = ready.floatChannelData else { throw Container.Failure.decodingFailed("no sound") }
            let left = Int64(ready.frameLength) - Int64(self.readyOffset)
            let skipped = min(self.surplus, left)
            self.surplus -= skipped; self.readyOffset += Int(skipped)
            let count = min(Int(wanted) - done, Int(ready.frameLength) - self.readyOffset)
            guard count > 0 else { continue }
            for channel in 0..<channels {
                if interleaved {
                    for frame in 0..<count { target[0][(done + frame) * channels + channel] = source[channel][self.readyOffset + frame] }
                } else {
                    target[channel].advanced(by: done).update(from: source[channel].advanced(by: self.readyOffset), count: count)
                }
            }
            self.readyOffset += count; done += count
        }
        buffer.frameLength = AVAudioFrameCount(done)
        self.isAdvancing = true
        self.framePosition += Int64(done)
        self.isAdvancing = false
    }

    private func seek(to frame: Int64) throws {
        var asbd = AudioStreamBasicDescription(mSampleRate: self.track.sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Container.framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(self.track.channelCount), mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &asbd), let decoder = AVAudioConverter(from: input, to: self.processingFormat)
        else { throw Container.Failure.decodingFailed("decoder") }
        decoder.magicCookie = self.track.description
        decoder.primeMethod = .none
        // The packets before the wanted one bring the decoder to the state it had when it came by.
        self.nextPacket = max(0, frame / Container.framesPerPacket - 2)
        self.surplus = frame - self.nextPacket * Container.framesPerPacket
        self.decoder = decoder; self.ready = nil; self.readyOffset = 0
    }

    private func decodeMore() throws {
        guard let decoder = self.decoder, let room = AVAudioPCMBuffer(pcmFormat: self.processingFormat, frameCapacity: 32 * 1024)
        else { throw Container.Failure.decodingFailed("decoder") }
        // The converter must not be asked for anything while it asks for sound.
        let input = decoder.inputFormat
        var failure: Error?, error: NSError?
        let status = decoder.convert(to: room, error: &error) { _, state in
            do {
                guard let packets = try self.packets(upTo: 32, format: input) else { state.pointee = .endOfStream; return nil }
                state.pointee = .haveData
                return packets
            } catch { failure = error; state.pointee = .endOfStream; return nil }
        }
        if let failure { throw failure }
        guard status != .error, room.frameLength > 0 else { throw Container.Failure.decodingFailed(error?.localizedDescription ?? "the sound ended early") }
        self.ready = room; self.readyOffset = 0
    }

    private func packets(upTo count: Int, format: AVAudioFormat) throws -> AVAudioCompressedBuffer? {
        guard let index = Self.run(holding: self.nextPacket, in: self.runs) else { return nil }
        let run = self.runs[index], first = Int(self.nextPacket - run.firstPacket)
        let sizes = run.sizes[first..<min(first + count, run.sizes.count)]
        let offset = run.offset + run.sizes[..<first].reduce(Int64(0)) { $0 + Int64($1) }
        let total = sizes.reduce(0) { $0 + Int($1) }
        guard let data = MeetingRecordingContents.bytes(self.file, offset, total) else { throw Container.Failure.damaged }
        let buffer = AVAudioCompressedBuffer(format: format, packetCapacity: AVAudioPacketCount(sizes.count), maximumPacketSize: Int(sizes.max() ?? 1))
        data.withUnsafeBytes { if let base = $0.baseAddress { buffer.data.copyMemory(from: base, byteCount: total) } }
        var position: Int64 = 0
        for (index, size) in sizes.enumerated() {
            buffer.packetDescriptions?[index] = .init(mStartOffset: position, mVariableFramesInPacket: 0, mDataByteSize: UInt32(size))
            position += Int64(size)
        }
        buffer.packetCount = AVAudioPacketCount(sizes.count); buffer.byteLength = UInt32(total)
        self.nextPacket += Int64(sizes.count)
        return buffer
    }

    fileprivate static func run(holding packet: Int64, in runs: [Container.Run]) -> Int? {
        var low = 0, high = runs.count
        while low < high { let middle = (low + high) / 2; if runs[middle].firstPacket <= packet { low = middle + 1 } else { high = middle } }
        guard low > 0, packet < runs[low - 1].firstPacket + Int64(runs[low - 1].sizes.count) else { return nil }
        return low - 1
    }
}

/// Knows what is in the files that were read last, so that sixty parts of an hour do not read its index sixty times.
nonisolated enum MeetingRecordingLibrary {
    typealias Container = MeetingRecordingContainer
    struct Extent: Equatable { var byteCount: Int64; var sha256: String; var sampleRate: Double; var channelCount: Int }

    private struct Known { var device: dev_t; var number: ino_t; var birth: Int; var contents: MeetingRecordingContents }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [Known] = []

    /// The caller closes the file.
    static func open(_ url: URL) throws -> (file: Int32, contents: MeetingRecordingContents) {
        var folder = stat()
        guard lstat(url.deletingLastPathComponent().path, &folder) == 0, (folder.st_mode & S_IFMT) == S_IFDIR else { throw Container.Failure.notARecording }
        let file = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw Container.Failure.cannotOpen(errno) }
        do {
            var info = stat()
            guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw Container.Failure.notARecording }
            let birth = info.st_birthtimespec.tv_sec &* 1_000_000_000 &+ info.st_birthtimespec.tv_nsec
            func isSame(_ entry: Known) -> Bool { entry.device == info.st_dev && entry.number == info.st_ino && entry.birth == birth }
            let before = self.lock.withLock { self.known.first(where: isSame)?.contents }
            var contents = before ?? .init()
            if contents.end > Int64(info.st_size) { contents = .init() }
            try contents.read(file)
            // Recovery cuts off a torn end before it finishes a file, so nothing known of that end counts any more. Where
            // the new index is longer than what was cut off, reading on from the old end finds no box at all.
            if let before, before.isFinished != contents.isFinished || contents.isClosed && !contents.isFinished { contents = .init(); try contents.read(file) }
            self.lock.withLock {
                self.known.removeAll(where: isSame)
                self.known.insert(.init(device: info.st_dev, number: info.st_ino, birth: birth, contents: contents), at: 0)
                self.known = Array(self.known.prefix(4))
            }
            return (file, contents)
        } catch { close(file); throw error }
    }

    /// What was read of a file is no longer true: its end was cut off, and other sound follows there.
    static func forget(_ file: Int32) {
        var info = stat()
        guard fstat(file, &info) == 0 else { return }
        self.lock.withLock { self.known.removeAll { $0.device == info.st_dev && $0.number == info.st_ino } }
    }

    /// Reads the compressed sound behind a range of frames from the disk and measures it. The same range gives
    /// the same answer while the recording grows and after it is finished.
    static func extent(of url: URL, track number: UInt32, frames: Range<Int64>, syncing: Bool = false) throws -> Extent {
        let (file, contents) = try self.open(url)
        defer { close(file) }
        guard let track = contents.tracks.first(where: { $0.number == number }) else { throw Container.Failure.unknownTrack }
        // Check both ends before adding the lead-in or subtracting one from an empty range.
        guard !frames.isEmpty, frames.lowerBound >= -track.leadIn else { throw Container.Failure.damaged }
        guard frames.upperBound <= contents.lastFrame(of: number) else { throw Container.Failure.notYetWritten }
        let runs = contents.runs[number] ?? []
        let first = (frames.lowerBound + track.leadIn) / Container.framesPerPacket
        let last = (frames.upperBound - 1 + track.leadIn) / Container.framesPerPacket
        if syncing, fcntl(file, F_FULLFSYNC) != 0, fsync(file) != 0 { throw Container.Failure.writeFailed(errno) }
        var hash = SHA256(), bytes: Int64 = 0, packet = first
        while packet <= last {
            if Task.isCancelled { throw CancellationError() }
            guard let index = MeetingRecordingReader.run(holding: packet, in: runs) else { throw Container.Failure.damaged }
            let run = runs[index], from = Int(packet - run.firstPacket)
            let to = Int(min(last - run.firstPacket, Int64(run.sizes.count - 1)))
            let offset = run.offset + run.sizes[..<from].reduce(Int64(0)) { $0 + Int64($1) }
            let count = run.sizes[from...to].reduce(0) { $0 + Int($1) }
            guard let data = MeetingRecordingContents.bytes(file, offset, count) else { throw Container.Failure.damaged }
            hash.update(data: data); bytes += Int64(count)
            packet = run.firstPacket + Int64(to) + 1
        }
        return .init(byteCount: bytes, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(),
                     sampleRate: track.sampleRate, channelCount: track.channelCount)
    }
}
