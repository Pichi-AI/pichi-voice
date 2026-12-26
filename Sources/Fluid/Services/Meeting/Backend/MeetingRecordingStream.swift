@preconcurrency import AVFoundation
import Foundation

/// The writer of a recording's one file. All sound sources of a recording share it; each is encoded as it
/// arrives and reaches the file about once a second. Nothing uncompressed is ever stored.
///
/// Capture stays the authority: a file that cannot be written for a while keeps its compressed sound in
/// memory (`maximumUnwrittenBytes`) and catches up, and the disk is told to keep what it has on a queue of
/// its own, so neither stops the sound.
final nonisolated class MeetingRecordingStream: @unchecked Sendable {
    typealias Container = MeetingRecordingContainer

    /// Room at the start of a track for a source that began before the one that opened the file.
    private static let leadSeconds = 1.0
    /// A source's clock may lag this much behind before silence brings it back. Smaller steps would only
    /// put clicks into a sound that is whole.
    private static let toleratedLag = 0.02
    /// About two minutes of both sources of a call.
    static let maximumUnwrittenBytes = 2 * 1024 * 1024
    private static let syncDelay = 1.0

    struct Source: Hashable, Sendable {
        var number: UInt32
        var name: String
        static let applicationAudio = Source(number: 1, name: "System audio")
        static let microphone = Source(number: 2, name: "Microphone")
        static let all = [applicationAudio, microphone]
    }

    private final class Track {
        var description: Container.Track
        let encoder: Encoder
        var runs: [Container.Run]
        /// The frame that the next captured one gets.
        var position: Int64
        var packets: [UInt16] = []
        var payload = Data()
        var packetCount: Int64
        /// The first frame that holds captured sound.
        var firstSound: Int64?
        var resampler: Resampler?
        /// The encoder gave back everything it had; the next sound starts it anew.
        var isFlushed = false
        /// The last packet, when the one before it was the same.
        var repeatedPacket: [UInt8]?

        init(_ description: Container.Track, encoder: Encoder, runs: [Container.Run] = [], position: Int64) {
            self.description = description; self.encoder = encoder; self.runs = runs; self.position = position
            self.packetCount = runs.last.map { $0.firstPacket + Int64($0.sizes.count) } ?? 0
        }
    }

    let url: URL
    private let lock = NSLock()
    private let syncQueue = DispatchQueue(label: "ai.pichi.meeting.recording-sync", qos: .utility)
    private var file: Int32 = -1
    private var tracks: [UInt32: Track] = [:]
    private var end: Int64 = 0
    private var unwritten = Data()
    private var sequence: UInt32 = 0
    private var headLength = 0
    /// The meeting-clock second of frame 0.
    private var origin: Double?
    private var syncPending = false
    private var owners = 0
    private let writeHook: (@Sendable (Int) -> Int32?)?

    /// - Parameter writeHook: tests only; returns an error number to fail a write.
    init(url: URL, writeHook: (@Sendable (Int) -> Int32?)? = nil) { self.url = url; self.writeHook = writeHook }
    deinit { if self.file >= 0 { close(self.file) } }

    /// Beside the folders of the sources, so everything that deletes or measures a recording's sound finds it.
    static func url(in sessionDirectory: URL) -> URL {
        sessionDirectory.standardizedFileURL.appendingPathComponent("tracks", isDirectory: true).appendingPathComponent(Container.fileName)
    }

    // MARK: Ownership

    private static let registry = NSLock()
    nonisolated(unsafe) private static var open: [String: MeetingRecordingStream] = [:]

    /// The recording's writer, shared by every source of the same recording in this process.
    /// Nothing is created on disk before the first sound. Each call needs one `detach`.
    /// Nil where something that is not a recording has the file's name; it is left alone.
    static func attach(sessionDirectory: URL, writeHook: (@Sendable (Int) -> Int32?)? = nil) -> MeetingRecordingStream? {
        let url = self.url(in: sessionDirectory)
        return self.registry.withLock {
            if self.open[url.path] == nil, FileManager.default.fileExists(atPath: url.path) {
                guard let (file, contents) = try? MeetingRecordingLibrary.open(url) else { return nil }
                close(file)
                guard contents.marks.contains(where: { MeetingRecordingPart.decode($0.json) != nil }) else { return nil }
            }
            let stream = self.open[url.path] ?? MeetingRecordingStream(url: url, writeHook: writeHook)
            self.open[url.path] = stream
            stream.owners += 1
            return stream
        }
    }

    /// The last source finishes the file. A failure leaves it as it was written, which recovery can read.
    func detach() throws {
        let isLast = Self.registry.withLock { () -> Bool in
            self.owners -= 1
            return self.owners <= 0
        }
        guard isLast else { return }
        // Until the file is finished it belongs to this writer: recovery leaves it alone, and whoever records on joins it.
        defer {
            Self.registry.withLock {
                if self.owners <= 0, Self.open[self.url.path] === self { Self.open[self.url.path] = nil }
            }
        }
        try self.finish()
    }

    static func isOpen(in sessionDirectory: URL) -> Bool {
        let path = self.url(in: sessionDirectory).path
        return self.registry.withLock { self.open[path] != nil }
    }

    // MARK: Writing

    struct Appended: Equatable { var firstFrame: Int64; var frameCount: Int64; var sampleRate: Double; var channelCount: Int }

    /// Adds interleaved Float32 sound. `second` is its place on the meeting's clock and only matters where a
    /// part begins: a source that was away gets silence for the time it missed, so the sources stay together.
    func append(_ samples: Data, sampleRate: Double, channelCount: Int, source: Source, startingPartAt second: Double?) throws -> Appended {
        // A microphone with more channels than two gives no picture of a room; they become one.
        if channelCount > 2 {
            return try self.append(Self.mono(samples, channelCount), sampleRate: sampleRate, channelCount: 1, source: source, startingPartAt: second)
        }
        return try self.lock.withLock {
            try self.makeRoom()
            let track = try self.track(source, sampleRate: sampleRate, channelCount: channelCount, second: second)
            // A returning encoder starts after the previous packet's padding and its own priming.
            // Account for both before measuring the gap or assigning the part's first frame.
            if track.isFlushed {
                track.isFlushed = false
                track.position = track.packetCount * Container.framesPerPacket - track.description.leadIn + track.encoder.priming
            }
            if let second, let origin = self.origin { try self.align(track, to: second - origin) }
            let stored: Data
            if sampleRate == track.description.sampleRate, channelCount == track.description.channelCount {
                stored = samples
            } else {
                if track.resampler?.matches(sampleRate, channelCount) != true {
                    track.resampler = try Resampler(from: sampleRate, channelCount, to: track.description.sampleRate, track.description.channelCount)
                }
                stored = try track.resampler?.convert(samples) ?? Data()
            }
            let first = track.position
            try self.encode(stored, track)
            if track.firstSound == nil { track.firstSound = first }
            return .init(firstFrame: first, frameCount: track.position - first, sampleRate: track.description.sampleRate,
                         channelCount: track.description.channelCount)
        }
    }

    private static func mono(_ samples: Data, _ channels: Int) -> Data {
        samples.withUnsafeBytes { bytes in
            let values = bytes.bindMemory(to: Float.self)
            return (0..<(values.count / channels)).map { frame in
                values[(frame * channels)..<((frame + 1) * channels)].reduce(0, +) / Float(channels)
            }.withUnsafeBytes { Data($0) }
        }
    }

    /// The frames a sample-rate conversion still holds at the end of a part.
    func endPart(source: Source) throws -> Int64 {
        try self.lock.withLock {
            guard let track = self.tracks[source.number], let resampler = track.resampler else { return 0 }
            track.resampler = nil
            let first = track.position
            try self.encode(resampler.convert(nil), track)
            return track.position - first
        }
    }

    /// Says something about the sound around it. Never part of the sound's own success.
    func mark(_ json: Data) throws {
        guard json.count <= Container.maximumMarkBytes else { throw Container.Failure.damaged }
        try self.lock.withLock {
            guard self.file >= 0 else { throw Container.Failure.notYetWritten }
            self.write(Container.mark(json))
        }
    }

    /// The end of a source: everything the encoder still holds reaches the disk.
    func finish(source: Source) throws {
        try self.lock.withLock {
            guard let track = self.tracks[source.number] else { return }
            if let resampler = track.resampler { track.resampler = nil; try self.encode(resampler.convert(nil), track) }
            try self.flush(track)
            // The disk may still refuse. Then the end of the sound is only in memory, and the caller has to know.
            try self.writeWaiting()
        }
        self.sync()
    }

    /// The disk did not take what was written last. It waits in memory and is tried again with the next sound.
    var isBehind: Bool { self.waitingBytes > 0 }
    var waitingBytes: Int { self.lock.withLock { self.unwritten.count } }

    private func track(_ source: Source, sampleRate: Double, channelCount: Int, second: Double?) throws -> Track {
        if self.file < 0 { try self.openFile(source, sampleRate: sampleRate, channelCount: channelCount, second: second ?? 0) }
        guard let track = self.tracks[source.number] else { throw Container.Failure.unknownTrack }
        // Until its first sound a track only holds a guess of its format.
        if track.packetCount == 0, track.firstSound == nil,
           track.description.sampleRate != Encoder.rate(for: sampleRate) || track.description.channelCount != min(2, channelCount) {
            let replacement = try Self.newTrack(source, sampleRate: sampleRate, channelCount: channelCount)
            self.tracks[source.number] = replacement
            let head = Container.head(tracks: self.tracks.values.map(\.description).sorted { $0.number < $1.number })
            // Sound may follow already, so the place cannot grow. The guessed format takes a converted sound as well.
            guard head.count == self.headLength else { self.tracks[source.number] = track; return track }
            do { try self.writeFully(head.dropFirst(Int(Container.reservedOffset) + 16), at: Container.reservedOffset + 16) }
            catch { self.tracks[source.number] = track; throw error }
            return replacement
        }
        return track
    }

    private static func newTrack(_ source: Source, sampleRate: Double, channelCount: Int) throws -> Track {
        let encoder = try Encoder(sampleRate: Encoder.rate(for: sampleRate), channelCount: min(2, channelCount))
        let lead = Int64(encoder.sampleRate * Self.leadSeconds)
        return Track(.init(number: source.number, name: source.name, sampleRate: encoder.sampleRate, channelCount: encoder.channelCount,
                           description: encoder.description, leadIn: encoder.priming + lead), encoder: encoder, position: -lead)
    }

    private func openFile(_ source: Source, sampleRate: Double, channelCount: Int, second: Double) throws {
        let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC
        var file = Darwin.open(self.url.path, flags | O_CREAT | O_EXCL, 0o600)
        if file < 0, errno == EEXIST {
            file = Darwin.open(self.url.path, flags)
            guard file >= 0 else { throw Container.Failure.cannotOpen(errno) }
            do { try self.continueFile(file) } catch { close(file); throw error }
            return
        }
        guard file >= 0 else { throw Container.Failure.cannotOpen(errno) }
        self.file = file
        do {
            var tracks: [UInt32: Track] = [:]
            #if os(iOS)
            let sources = [source]
            #else
            let sources = Source.all
            #endif
            for each in sources {
                tracks[each.number] = try each == source ? Self.newTrack(each, sampleRate: sampleRate, channelCount: channelCount)
                    : Self.newTrack(each, sampleRate: 48_000, channelCount: each == .microphone ? 1 : 2)
            }
            let head = Container.head(tracks: tracks.values.map(\.description).sorted { $0.number < $1.number })
            try self.writeFully(head[...], at: 0)
            self.tracks = tracks
            self.end = Int64(head.count); self.headLength = head.count
            self.origin = second
        } catch {
            close(file); self.file = -1
            unlink(self.url.path)
            throw error
        }
        self.scheduleSync()
        let directory = Darwin.open(self.url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if directory >= 0 { fsync(directory); close(directory) }
    }

    /// Goes on with a file that was finished, or left by a killed process.
    private func continueFile(_ file: Int32) throws {
        var contents = MeetingRecordingContents()
        try contents.read(file, checking: true)
        guard !contents.tracks.isEmpty else { throw Container.Failure.notARecording }
        let parts = contents.marks.compactMap { MeetingRecordingPart.decode($0.json) }
        var tracks: [UInt32: Track] = [:]
        for known in contents.tracks {
            let encoder = try Encoder(sampleRate: known.sampleRate, channelCount: known.channelCount)
            let packets = contents.packetCount(of: known.number)
            let lead = known.leadIn - encoder.priming
            let track = Track(known, encoder: encoder, runs: contents.runs[known.number] ?? [], position: packets * Container.framesPerPacket - lead)
            track.firstSound = packets > 0 ? parts.filter { $0.track == known.number }.map(\.firstFrame).min() ?? 0 : nil
            tracks[known.number] = track
        }
        guard let origin = parts.first?.origin else { throw Container.Failure.damaged }
        self.file = file
        do {
            try self.writeFully(Container.openHeader()[...], at: Container.reservedOffset)
            // The disk has to know that the file is open before the index goes, or a power loss leaves neither.
            guard Self.fullSync(file) else { throw Container.Failure.writeFailed(errno) }
            guard ftruncate(file, off_t(contents.end)) == 0 else { throw Container.Failure.writeFailed(errno) }
            MeetingRecordingLibrary.forget(file)
        } catch { self.file = -1; throw error }
        self.headLength = Int(Container.reservedOffset) + 16 + contents.head.count
        self.tracks = tracks; self.end = contents.end; self.sequence = contents.fragmentCount
        self.origin = origin; self.unwritten = Data()
    }

    var originSecond: Double? { self.lock.withLock { self.origin } }

    private func align(_ track: Track, to second: Double) throws {
        let target = Int64((second * track.description.sampleRate).rounded())
        let missing = target - track.position
        let isFirst = track.firstSound == nil
        guard missing > (isFirst ? 0 : Int64(Self.toleratedLag * track.description.sampleRate)) else { return }
        try self.addSilence(missing, track)
    }

    private func addSilence(_ frames: Int64, _ track: Track) throws {
        let packet = Container.framesPerPacket, bytes = 4 * track.description.channelCount
        var left = frames
        // The encoder settles on one packet for silence. A long absence repeats it instead of encoding hours of nothing.
        if left > 64 * packet {
            try self.encode(Data(count: Int(16 * packet) * bytes), track); left -= 16 * packet
            if let silent = track.repeatedPacket {
                let size = UInt16(silent.count)
                let block = Data((0..<4096).flatMap { _ in silent })
                while left >= 16 * packet {
                    try self.makeRoom()
                    let count = min(left / packet - 8, 4096)
                    track.packets.append(contentsOf: repeatElement(size, count: Int(count)))
                    track.payload.append(block.prefix(Int(count) * silent.count))
                    track.packetCount += count; track.position += count * packet; left -= count * packet
                    self.writeFragment(track)
                }
            }
        }
        while left > 0 {
            try self.makeRoom()
            let count = min(left, 32 * packet)
            try self.encode(Data(count: Int(count) * bytes), track)
            left -= count
        }
    }

    private func flush(_ track: Track) throws {
        guard !track.isFlushed, track.firstSound != nil else { return }
        track.isFlushed = true
        defer { self.writeFragment(track) }
        self.take(try track.encoder.finish(), track)
    }

    private func encode(_ samples: Data, _ track: Track) throws {
        guard !samples.isEmpty else { return }
        let packets = try track.encoder.encode(samples)
        track.position += Int64(samples.count / (4 * track.description.channelCount))
        self.take(packets, track)
        if Double(track.packets.count) * Double(Container.framesPerPacket) >= track.description.sampleRate { self.writeFragment(track) }
    }

    private func take(_ packets: Encoder.Packets, _ track: Track) {
        track.packets.append(contentsOf: packets.sizes); track.payload.append(packets.payload)
        if let last = packets.sizes.last {
            let ends = [UInt8](packets.payload.suffix(2 * Int(last)))
            track.repeatedPacket = packets.sizes.count > 1 && ends.count == 2 * Int(last)
                && ends.prefix(Int(last)) == ends.suffix(Int(last)) ? Array(ends.suffix(Int(last))) : nil
        }
        track.packetCount += Int64(packets.sizes.count)
    }

    private func writeFragment(_ track: Track) {
        guard !track.packets.isEmpty else { return }
        self.sequence += 1
        let first = track.packetCount - Int64(track.packets.count)
        let fragment = Container.fragment(track: track.description.number, sequence: self.sequence, firstPacket: first,
                                          sizes: track.packets[...], payload: track.payload)
        track.runs.append(.init(offset: self.end + Int64(self.unwritten.count + fragment.dataOffset), firstPacket: first, sizes: track.packets))
        track.packets.removeAll(keepingCapacity: true); track.payload.removeAll(keepingCapacity: true)
        self.write(fragment.bytes)
    }

    /// Hands bytes to the file in order. What it does not take now stays first in line for the next time;
    /// sound is refused only before it is taken in, when too much is waiting already.
    private func write(_ bytes: Data) {
        self.unwritten.append(bytes)
        try? self.writeWaiting()
    }

    /// Nothing more is taken in while a refusing disk has left too much waiting. Silence for a long absence stops here
    /// too: the track knows how far it came, and the next sound goes on from there.
    private func makeRoom() throws {
        if self.unwritten.count >= Self.maximumUnwrittenBytes { try self.writeWaiting() }
    }

    private func writeWaiting() throws {
        guard !self.unwritten.isEmpty else { return }
        try self.writeFully(self.unwritten[...], at: self.end)
        self.end += Int64(self.unwritten.count)
        self.unwritten = Data()
        self.scheduleSync()
    }

    private func writeFully(_ bytes: Data, at offset: Int64) throws {
        if let error = self.writeHook?(bytes.count) { throw Container.Failure.writeFailed(error) }
        let file = self.file
        try bytes.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let count = pwrite(file, buffer.baseAddress.map { $0 + done }, buffer.count - done, off_t(offset) + off_t(done))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Container.Failure.writeFailed(count < 0 ? errno : ENOSPC) }
                done += count
            }
        }
    }

    // MARK: Durability

    private func scheduleSync() {
        guard !self.syncPending else { return }
        self.syncPending = true
        self.syncQueue.asyncAfter(deadline: .now() + Self.syncDelay) { [weak self] in self?.sync() }
    }

    /// Asks the disk itself to keep what was written. Never under the lock: a slow disk must not hold up the sound.
    private func sync() {
        let file = self.lock.withLock { () -> Int32 in self.syncPending = false; return self.file < 0 ? -1 : dup(self.file) }
        guard file >= 0 else { return }
        defer { close(file) }
        _ = Self.fullSync(file)
    }

    private static func fullSync(_ file: Int32) -> Bool { fcntl(file, F_FULLFSYNC) == 0 || fsync(file) == 0 }

    // MARK: Finishing

    private func finish() throws {
        try self.lock.withLock {
            guard self.file >= 0 else { return }
            defer { close(self.file); self.file = -1; self.unwritten = Data() }
            // One source that cannot end takes nothing from the other one.
            var failure: Error?
            for track in self.tracks.values { do { try self.flush(track) } catch { failure = failure ?? error } }
            try self.writeWaiting()
            try Self.writeIndex(self.file, end: self.end, tracks: self.tracks.values.filter { $0.firstSound != nil && !$0.runs.isEmpty }.map {
                (track: $0.description, runs: $0.runs, start: $0.firstSound ?? 0,
                 length: min($0.position, $0.packetCount * Container.framesPerPacket - $0.description.leadIn))
            })
            if let failure { throw failure }
        }
    }

    /// Turns the fragments into an ordinary MP4. The file is a valid recording before, between and after the two writes.
    private static func writeIndex(_ file: Int32, end: Int64, tracks: [(track: Container.Track, runs: [Container.Run], start: Int64, length: Int64)]) throws {
        guard !tracks.isEmpty else { return }
        let sorted = tracks.sorted { $0.track.number < $1.track.number }
        let start = sorted.map { Double($0.start) / $0.track.sampleRate }.min() ?? 0
        let index = Container.index(tracks: sorted.map { ($0.track, $0.runs, $0.length) }, start: start)
        func put(_ data: Data, at offset: Int64) throws {
            guard data.withUnsafeBytes({ pwrite(file, $0.baseAddress, $0.count, off_t(offset)) }) == data.count else { throw Container.Failure.writeFailed(errno) }
        }
        try put(index, at: end)
        guard ftruncate(file, off_t(end) + off_t(index.count)) == 0, self.fullSync(file) else { throw Container.Failure.writeFailed(errno) }
        try put(Container.closedHeader(end: end), at: Container.reservedOffset)
        guard self.fullSync(file) else { throw Container.Failure.writeFailed(errno) }
    }

    /// Finishes the file of a process that was killed. What was torn at its end is cut off; everything before stays.
    /// Safe to repeat. Must not be called for a recording that is still running in another process.
    static func recover(sessionDirectory: URL) throws {
        let url = self.url(in: sessionDirectory)
        guard !self.isOpen(in: sessionDirectory) else { return }
        let file = Darwin.open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { if errno == ENOENT { return }; throw Container.Failure.cannotOpen(errno) }
        defer { close(file) }
        var contents = MeetingRecordingContents()
        try contents.read(file)
        if contents.isFinished { return }
        contents = MeetingRecordingContents()
        try contents.read(file, checking: true)
        let parts = contents.marks.compactMap { MeetingRecordingPart.decode($0.json) }
        if contents.isClosed {
            // The index is missing. The header says so again before a new one is written, in case the power goes once more.
            let header = Container.openHeader()
            guard header.withUnsafeBytes({ pwrite(file, $0.baseAddress, $0.count, off_t(Container.reservedOffset)) }) == header.count,
                  self.fullSync(file) else { throw Container.Failure.writeFailed(errno) }
        }
        try self.writeIndex(file, end: contents.end, tracks: contents.tracks.compactMap { track in
            guard let runs = contents.runs[track.number], !runs.isEmpty else { return nil }
            let last = contents.packetCount(of: track.number) * Container.framesPerPacket - track.leadIn
            let first = parts.filter { $0.track == track.number }.map(\.firstFrame).min() ?? 0
            return last > first ? (track, runs, first, last) : nil
        })
    }
}

/// The mark at the beginning of each part of a recording: enough to place the part without any other file.
nonisolated struct MeetingRecordingPart: Codable, Equatable {
    var type = "part"
    var track: UInt32
    var firstFrame: Int64
    /// The meeting-clock second of frame 0 of every track.
    var origin: Double
    /// What the recorder knows about the part, as it is kept beside the file too.
    var intent: MeetingAudioChunkLedgerIntent?

    static func decode(_ json: Data) -> Self? {
        guard let value = try? JSONDecoder().decode(Self.self, from: json), value.type == "part" else { return nil }
        return value
    }
}
