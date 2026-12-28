import CoreMedia
import Foundation

/// The picture of a call, `tracks/video.mp4`, with its times on the system's host clock in `tracks/video.json`.
///
/// It grows by self-contained fragments like the sound's file and gets an ordinary index when it is closed.
/// All work happens inside the calls, on the caller's thread, and may wait for the disk: never call it from
/// the main thread or from the sound's queues.
final nonisolated class MeetingVideoFile: @unchecked Sendable {
    struct Frame {
        /// One HEVC access unit as VideoToolbox returns it.
        var data: Data
        /// Host clock.
        var time: CMTime
        var isKey: Bool
        var format: CMFormatDescription
    }

    struct Status: Equatable {
        /// Compressed bytes in memory: the open fragment and what the disk has not taken.
        var waitingBytes: Int
        /// Frames are refused until a key frame arrives.
        var needsKeyFrame: Bool
        /// The errno of the last refused write. Nil once the disk has everything it was given.
        var diskError: Int32?
    }

    enum Interruption: String, Codable {
        case paused, sourceUnavailable, captureFailed, encodingFailed, diskBehind
    }

    struct Timeline: Codable, Equatable {
        struct Event: Codable, Equatable {
            enum Kind: String, Codable { case fragment, gap, end }
            var kind: Kind
            var at: Int64
            var frames: Int?
            var reason: Interruption?
        }

        var version: Int
        var timescale: Int32
        /// The host time of the file's second 0. Like `at`, in units of `timescale`.
        var origin: Int64
        var events: [Event]
    }

    enum Failure: Error, Equatable {
        case cannotOpen(Int32)
        case writeFailed(Int32)
        case unsupportedFormat
        case formatChanged
        case removed
        case closed
        case notAVideo
        case damaged
    }

    typealias Write = @Sendable (Int32, UnsafeRawBufferPointer, off_t) -> Int
    typealias Container = MeetingRecordingContainer

    static let fileName = "video.mp4"
    static let timelineName = "video.json"
    static let maximumWaitingBytes = 8 * 1024 * 1024
    static let timescale: Int32 = 90_000
    private static let fragmentTicks = 2 * Int64(timescale)
    /// Room under the limit for the few bytes of a time entry.
    private static let waitingReserve = 1024
    private static let timelineTail = Data("\n]}".utf8)

    private struct Output {
        var file: Int32 = -1
        var end: Int64 = 0
        /// Each entry reaches the disk whole or is written again from its beginning.
        var waiting: [[Data]] = []
        var waitingBytes = 0

        mutating func add(_ parts: [Data]) { self.waiting.append(parts); self.waitingBytes += parts.reduce(0) { $0 + $1.count } }
    }

    private let directory: URL
    private let write: Write
    private let lock = NSLock()
    private var video = Output()
    private var timeline = Output()
    private var pending: [(time: Int64, isKey: Bool, data: Data)] = []
    private var pendingBytes = 0
    private var description = Data()
    private var origin: Int64 = 0
    private var lastTime = Int64.min
    private var sequence: UInt32 = 0
    private var needsKeyFrame = true
    private var diskError: Int32?
    private var hasEvents = false
    private var lastGap: Interruption?
    private var ended: Failure?

    /// Creates nothing. The file appears with the first key frame, only in a `tracks` folder that is already there.
    init(sessionDirectory: URL, write: @escaping Write = { pwrite($0, $1.baseAddress, $1.count, $2) }) {
        self.directory = Self.directory(in: sessionDirectory)
        self.write = write
    }

    deinit { self.closeFiles() }

    static func url(in sessionDirectory: URL) -> URL { self.directory(in: sessionDirectory).appendingPathComponent(self.fileName) }
    static func timelineURL(in sessionDirectory: URL) -> URL { self.directory(in: sessionDirectory).appendingPathComponent(self.timelineName) }
    private static func directory(in sessionDirectory: URL) -> URL {
        sessionDirectory.standardizedFileURL.appendingPathComponent("tracks", isDirectory: true)
    }

    // MARK: - Writing

    /// A refusing disk is not an error: frames wait in memory, and each new one tries the disk again.
    @discardableResult
    func append(_ frame: Frame) throws -> Status {
        try self.lock.withLock {
            if let ended = self.ended { throw ended }
            let time = Self.ticks(frame.time)
            if let time, let first = self.pending.first, time - first.time >= Self.fragmentTicks {
                self.closeFragment(until: time)
                try self.drain()
            } else if self.diskError != nil {
                try self.drain()
            }
            guard frame.isKey || !self.needsKeyFrame else { return self.status }
            guard let time, time > self.lastTime, !frame.data.isEmpty else {
                self.needsKeyFrame = true
                return self.status
            }
            let description = try Self.sampleEntry(frame.format)
            if self.video.file < 0 {
                try self.open(description, origin: time)
            } else if description != self.description {
                self.needsKeyFrame = true
                throw Failure.formatChanged
            }
            let needed = self.waitingBytes + frame.data.count + Self.headerLength(self.pending.count + 1) - Self.headerLength(self.pending.count)
            guard needed <= Self.maximumWaitingBytes - Self.waitingReserve else {
                self.needsKeyFrame = true
                self.closeFragment(until: time)
                self.noteGap(.diskBehind, at: time)
                return self.status
            }
            self.pending.append((time, frame.isKey, frame.data))
            self.pendingBytes += frame.data.count
            self.lastTime = time
            self.needsKeyFrame = false
            self.lastGap = nil
            return self.status
        }
    }

    /// Hands the open fragment to the disk. No frames arrive while the picture stands still, so nothing else does it then.
    /// The last picture lasts until `time`; the next frame must not be earlier.
    @discardableResult
    func flush(at time: CMTime) throws -> Status {
        try self.lock.withLock {
            if let ended = self.ended { throw ended }
            guard self.video.file >= 0 else { return self.status }
            self.closeFragment(until: Self.ticks(time) ?? self.lastTime)
            try self.drain()
            return self.status
        }
    }

    /// Says why no frames follow, and flushes. The last picture stays until the next one.
    @discardableResult
    func interrupt(_ reason: Interruption, at time: CMTime) throws -> Status {
        try self.lock.withLock {
            if let ended = self.ended { throw ended }
            guard self.video.file >= 0 else { return self.status }
            let end = Self.ticks(time) ?? self.lastTime
            self.closeFragment(until: end)
            self.noteGap(reason, at: end)
            try self.drain()
            return self.status
        }
    }

    /// Writes what waits and the index. After a refusal the file stays readable as it is, and closing can be tried again.
    func close(at time: CMTime) throws {
        try self.lock.withLock {
            guard self.video.file >= 0 else { self.ended = self.ended ?? .closed; return }
            let end = max(Self.ticks(time) ?? 0, self.lastTime + 1)
            if self.ended == nil {
                self.ended = .closed
                self.closeFragment(until: end)
                self.note(.init(kind: .end, at: end))
            }
            do { try self.drain() } catch Failure.removed { return }
            if let error = self.diskError { throw Failure.writeFailed(error) }
            let contents = try Contents(self.video.file)
            guard contents.end == self.video.end else { throw Failure.damaged }
            try Self.writeIndex(contents, shownUntil: end - self.origin, to: self.video.file, self.write)
            self.closeFiles()
        }
    }

    private var waitingBytes: Int {
        self.video.waitingBytes + self.timeline.waitingBytes + self.pendingBytes + (self.pending.isEmpty ? 0 : Self.headerLength(self.pending.count))
    }

    private var status: Status {
        .init(waitingBytes: self.waitingBytes, needsKeyFrame: self.needsKeyFrame, diskError: self.diskError)
    }

    private static func ticks(_ time: CMTime) -> Int64? {
        guard time.isNumeric else { return nil }
        return CMTimeConvertScale(time, timescale: self.timescale, method: .roundHalfAwayFromZero).value
    }

    private func open(_ description: Data, origin: Int64) throws {
        let flags = O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC
        let url = self.directory.appendingPathComponent(Self.fileName)
        let video = Darwin.open(url.path, flags | O_EXCL, 0o600)
        guard video >= 0 else { throw Failure.cannotOpen(errno) }
        // Held until the file is closed or the process ends: recovery leaves a locked file alone.
        flock(video, LOCK_EX | LOCK_NB)
        let timeline = Darwin.open(self.directory.appendingPathComponent(Self.timelineName).path, flags | O_TRUNC, 0o600)
        guard timeline >= 0 else {
            let error = errno
            Darwin.close(video)
            unlink(url.path)
            throw Failure.cannotOpen(error)
        }
        self.video.file = video
        self.timeline.file = timeline
        self.description = description
        self.origin = origin
        self.video.add([Self.head(description)])
        self.timeline.add([Data(#"{"version":1,"timescale":\#(Self.timescale),"origin":\#(origin),"events":["#.utf8)])
        try self.drain()
    }

    private func closeFragment(until end: Int64) {
        guard let first = self.pending.first else { return }
        self.sequence += 1
        self.video.add([self.fragmentHeader(until: end)] + self.pending.map(\.data))
        self.note(.init(kind: .fragment, at: first.time, frames: self.pending.count))
        self.pending.removeAll(keepingCapacity: true)
        self.pendingBytes = 0
    }

    private func noteGap(_ reason: Interruption, at time: Int64) {
        guard self.lastGap != reason else { return }
        self.lastGap = reason
        self.note(.init(kind: .gap, at: time, reason: reason))
    }

    private func note(_ event: Timeline.Event) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let json = try? encoder.encode(event) else { return }
        self.timeline.add([Data((self.hasEvents ? ",\n" : "\n").utf8) + json])
        self.hasEvents = true
    }

    private func drain() throws {
        var info = stat()
        guard fstat(self.video.file, &info) == 0, info.st_nlink > 0 else {
            self.closeFiles()
            self.ended = .removed
            throw Failure.removed
        }
        self.diskError = nil
        let hadWaiting = !self.video.waiting.isEmpty
        var written = 0
        for parts in self.video.waiting {
            self.diskError = self.putFragment(parts)
            guard self.diskError == nil else { break }
            let count = parts.reduce(0) { $0 + $1.count }
            self.video.end += Int64(count)
            self.video.waitingBytes -= count
            written += 1
        }
        self.video.waiting.removeFirst(written)
        guard self.diskError == nil else { return }
        if hadWaiting { fsync(self.video.file) }
        guard !self.timeline.waiting.isEmpty else { return }
        // The end of the list is written again behind each entry, so the file is whole JSON and is never rewritten.
        let entries = self.timeline.waiting.joined().reduce(into: Data()) { $0.append($1) }
        self.diskError = Self.put(entries + Self.timelineTail, at: self.timeline.end, in: self.timeline.file, self.write)
        guard self.diskError == nil else { return }
        self.timeline.end += Int64(entries.count)
        self.timeline.waiting = []
        self.timeline.waitingBytes = 0
    }

    /// The header goes last: players trust it, and a process killed in between must not leave it without its frames.
    private func putFragment(_ parts: [Data]) -> Int32? {
        var offset = self.video.end + parts.reduce(0) { $0 + Int64($1.count) }
        for part in parts.reversed() {
            offset -= Int64(part.count)
            if let error = Self.put(part, at: offset, in: self.video.file, self.write) {
                ftruncate(self.video.file, off_t(self.video.end))
                return error
            }
        }
        return nil
    }

    private static func put(_ data: Data, at offset: Int64, in file: Int32, _ write: Write) -> Int32? {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let count = write(file, UnsafeRawBufferPointer(rebasing: bytes[done...]), off_t(offset) + off_t(done))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return count < 0 ? errno : ENOSPC }
                done += count
            }
            return nil
        }
    }

    private func closeFiles() {
        for file in [self.video.file, self.timeline.file] where file >= 0 { Darwin.close(file) }
        self.video = Output()
        self.timeline = Output()
        self.pending = []
        self.pendingBytes = 0
    }

    // MARK: - Finishing

    /// Gives an index to the file of a process that ended without closing it. What was torn at its end is cut off.
    /// Safe to repeat; a file that is still being written is left alone.
    static func recover(sessionDirectory: URL) throws {
        let file = Darwin.open(self.url(in: sessionDirectory).path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return }
            throw Failure.cannotOpen(errno)
        }
        defer { Darwin.close(file) }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else { return }
        guard try !Contents.isFinished(file) else { return }
        let contents = try Contents(file, checkingTail: true)
        if !contents.sizes.isEmpty {
            try self.writeIndex(contents, shownUntil: 0, to: file) { pwrite($0, $1.baseAddress, $1.count, $2) }
        }
        self.repairTimeline(self.timelineURL(in: sessionDirectory))
    }

    private static func repairTimeline(_ url: URL) {
        let file = Darwin.open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { return }
        defer { Darwin.close(file) }
        guard var text = try? Data(contentsOf: url) else { return }
        func isWhole(_ json: Data) -> Bool { (try? JSONDecoder().decode(Timeline.self, from: json)) != nil }
        guard !isWhole(text) else { return }
        // Only the last write can be torn, and its entries are few.
        for _ in 0..<8 {
            guard isWhole(text + self.timelineTail) else {
                guard let line = text.lastIndex(of: UInt8(ascii: "\n")) else { return }
                text = Data(text[..<line])
                if text.last == UInt8(ascii: ",") { text.removeLast() }
                continue
            }
            let write: Write = { pwrite($0, $1.baseAddress, $1.count, $2) }
            if self.put(self.timelineTail, at: Int64(text.count), in: file, write) == nil {
                ftruncate(file, off_t(text.count + self.timelineTail.count))
            }
            return
        }
    }

    /// The file is a valid video before, between and after the two writes.
    private static func writeIndex(_ contents: Contents, shownUntil: Int64, to file: Int32, _ write: Write) throws {
        let index = self.movie(contents.description, contents, shownUntil: shownUntil)
        func fail(_ error: Int32) -> Failure {
            ftruncate(file, off_t(contents.end))
            return .writeFailed(error)
        }
        if let error = self.put(index, at: contents.end, in: file, write) { throw fail(error) }
        guard ftruncate(file, off_t(contents.end) + off_t(index.count)) == 0, self.fullSync(file) else { throw fail(errno) }
        if let error = self.put(Container.closedHeader(end: contents.end), at: Container.reservedOffset, in: file, write) {
            throw Failure.writeFailed(error)
        }
        guard self.fullSync(file) else { throw Failure.writeFailed(errno) }
    }

    private static func fullSync(_ file: Int32) -> Bool { fcntl(file, F_FULLFSYNC) == 0 || fsync(file) == 0 }
}

// MARK: - Bytes

private nonisolated extension MeetingVideoFile {
    static func headerLength(_ frames: Int) -> Int { 88 + 12 * frames + 8 + 4 * frames + 8 }

    /// `moof` and the first 8 bytes of `mdat`; the frames follow as they are.
    func fragmentHeader(until end: Int64) -> Data {
        var out = Container.Bytes()
        let length = Self.headerLength(self.pending.count)
        out.data.reserveCapacity(length)
        out.box("moof") { moof in
            moof.fullBox("mfhd") { $0.u32(self.sequence) }
            moof.box("traf") { traf in
                traf.fullBox("tfhd", flags: 0x020000) { $0.u32(1) }
                traf.fullBox("tfdt", version: 1) { $0.u64(UInt64((self.pending.first?.time ?? self.origin) - self.origin)) }
                traf.fullBox("trun", flags: 0x000701) { trun in
                    trun.u32(UInt32(self.pending.count))
                    trun.u32(UInt32(length))
                    for (index, frame) in self.pending.enumerated() {
                        let next = index + 1 < self.pending.count ? self.pending[index + 1].time : end
                        trun.u32(UInt32(clamping: max(1, next - frame.time)))
                        trun.u32(UInt32(frame.data.count))
                        trun.u32(frame.isKey ? 0x0200_0000 : 0x0101_0000)
                    }
                }
            }
            moof.box("free") { free in
                for frame in self.pending { free.u32(Container.checksum(frame.data)) }
            }
        }
        out.u32(UInt32(8 + self.pendingBytes))
        out.text("mdat")
        assert(out.data.count == length)
        return out.data
    }

    static func head(_ description: Data) -> Data {
        var out = Container.Bytes()
        out.box("ftyp") { $0.text("mp42"); $0.u32(1); $0.text("isom"); $0.text("iso6"); $0.text("mp42") }
        assert(Int64(out.data.count) == Container.reservedOffset)
        out.box("free") { $0.zeros(8) }
        out.data.append(self.movie(description, nil, shownUntil: 0))
        return out.data
    }

    static func sampleEntry(_ format: CMFormatDescription) throws -> Data {
        let size = CMVideoFormatDescriptionGetDimensions(format)
        let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        guard CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC, let configuration = atoms?["hvcC"] as? Data,
              let width = UInt16(exactly: size.width), let height = UInt16(exactly: size.height) else { throw Failure.unsupportedFormat }
        func text(_ key: CFString) -> CFString? {
            (CMFormatDescriptionGetExtension(format, extensionKey: key) as? String).map { $0 as CFString }
        }
        let primaries = text(kCMFormatDescriptionExtension_ColorPrimaries)
        let transfer = text(kCMFormatDescriptionExtension_TransferFunction)
        let matrix = text(kCMFormatDescriptionExtension_YCbCrMatrix)
        let isFullRange = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo) as? Bool ?? false
        var out = Container.Bytes()
        out.box("hvc1") { entry in
            entry.zeros(6); entry.u16(1); entry.zeros(16)
            entry.u16(width); entry.u16(height)
            entry.u32(0x48_0000); entry.u32(0x48_0000); entry.u32(0); entry.u16(1); entry.zeros(32); entry.u16(24); entry.u16(0xFFFF)
            entry.box("hvcC") { $0.data.append(configuration) }
            guard primaries != nil || transfer != nil || matrix != nil else { return }
            entry.box("colr") { color in
                color.text("nclx")
                color.u16(UInt16(clamping: CVColorPrimariesGetIntegerCodePointForString(primaries)))
                color.u16(UInt16(clamping: CVTransferFunctionGetIntegerCodePointForString(transfer)))
                color.u16(UInt16(clamping: CVYCbCrMatrixGetIntegerCodePointForString(matrix)))
                color.u8(isFullRange ? 0x80 : 0)
            }
        }
        return out.data
    }

    /// Without contents this is the opening `moov` of a fragmented file, with them the index of a finished one.
    static func movie(_ description: Data, _ contents: Contents?, shownUntil: Int64) -> Data {
        let lastDuration = contents.map { UInt32(clamping: max(Int64($0.lastDuration), shownUntil - $0.lastTime)) } ?? 0
        let duration = contents.map { UInt64($0.lastTime) + UInt64(lastDuration) } ?? 0
        let width = description.bigEndian(at: 32, as: UInt16.self), height = description.bigEndian(at: 34, as: UInt16.self)
        var out = Container.Bytes()
        out.box("moov") { moov in
            moov.fullBox("mvhd", version: 1) {
                $0.zeros(16); $0.u32(UInt32(self.timescale)); $0.u64(duration)
                $0.u32(0x10000); $0.u16(0x100); $0.zeros(10); $0.matrix(); $0.zeros(24); $0.u32(2)
            }
            moov.box("trak") { trak in
                trak.fullBox("tkhd", version: 1, flags: 3) {
                    $0.zeros(16); $0.u32(1); $0.u32(0); $0.u64(duration); $0.zeros(16); $0.matrix()
                    $0.u32(UInt32(width) << 16); $0.u32(UInt32(height) << 16)
                }
                trak.box("mdia") { mdia in
                    mdia.fullBox("mdhd", version: 1) { $0.zeros(16); $0.u32(UInt32(self.timescale)); $0.u64(duration); $0.u16(0x55C4); $0.u16(0) }
                    mdia.fullBox("hdlr") { $0.u32(0); $0.text("vide"); $0.zeros(12); $0.text("Video"); $0.u8(0) }
                    mdia.box("minf") { minf in
                        minf.fullBox("vmhd", flags: 1) { $0.zeros(8) }
                        minf.box("dinf") { $0.fullBox("dref") { $0.u32(1); $0.fullBox("url ", flags: 1) { _ in } } }
                        minf.box("stbl") { self.samples(&$0, description, contents, lastDuration: lastDuration) }
                    }
                }
            }
            guard contents == nil else { return }
            moov.box("mvex") { $0.fullBox("trex") { $0.u32(1); $0.u32(1); $0.zeros(12) } }
        }
        return out.data
    }

    static func samples(_ out: inout Container.Bytes, _ description: Data, _ contents: Contents?, lastDuration: UInt32) {
        out.fullBox("stsd") { $0.u32(1); $0.data.append(description) }
        out.fullBox("stts") { times in
            var runs = contents?.durations ?? []
            if contents != nil { runs.append((1, lastDuration)) }
            times.u32(UInt32(runs.count))
            for run in runs { times.u32(run.count); times.u32(run.ticks) }
        }
        if let contents {
            out.fullBox("stss") { keys in
                keys.u32(UInt32(contents.keys.count))
                for key in contents.keys { keys.u32(key) }
            }
        }
        out.fullBox("stsc") { groups in
            let fragments = contents?.fragments ?? []
            groups.u32(UInt32(fragments.count))
            for (index, fragment) in fragments.enumerated() { groups.u32(UInt32(index + 1)); groups.u32(fragment.frames); groups.u32(1) }
        }
        out.fullBox("stsz") { sizes in
            sizes.u32(0)
            sizes.u32(UInt32(contents?.sizes.count ?? 0))
            for size in contents?.sizes ?? [] { sizes.u32(size) }
        }
        out.fullBox(contents == nil ? "stco" : "co64") { places in
            places.u32(UInt32(contents?.fragments.count ?? 0))
            for fragment in contents?.fragments ?? [] { places.u64(UInt64(fragment.offset)) }
        }
    }
}

/// What the fragments of a file say. Read back only when the index is written, so a long recording keeps nothing in memory.
private nonisolated struct Contents {
    private typealias Container = MeetingRecordingContainer
    typealias Failure = MeetingVideoFile.Failure

    var description = Data()
    var fragments: [(offset: Int64, frames: UInt32)] = []
    var sizes: [UInt32] = []
    /// Of all frames but the last, each until the next one.
    var durations: [(count: UInt32, ticks: UInt32)] = []
    var keys: [UInt32] = []
    var lastTime: Int64 = 0
    var lastDuration: UInt32 = 0
    /// The end of the last whole fragment.
    var end: Int64 = 0

    init(_ file: Int32, checkingTail: Bool = false) throws {
        let size = try Self.size(file)
        let start = Container.reservedOffset + 16
        guard let brand = Self.bytes(file, 0, 8), brand.type == "ftyp", brand.bigEndian(at: 0, as: UInt32.self) == UInt32(Container.reservedOffset),
              let header = Self.bytes(file, start, 8), header.type == "moov",
              let movie = Self.bytes(file, start, Int(min(header.bigEndian(at: 0, as: UInt32.self), 1 << 20))),
              let entry = movie.range(of: Data("stsd".utf8)).map({ $0.upperBound + 8 }), entry + 36 <= movie.count,
              case let length = Int(movie.bigEndian(at: entry, as: UInt32.self)), length > 36, entry + length <= movie.count
        else { throw Failure.notAVideo }
        self.description = Data(movie[entry..<(entry + length)])
        self.end = start + Int64(movie.count)
        while let next = self.fragment(file, size) {
            // A power failure can leave the full length of the last writes with zeros in it.
            if checkingTail, self.end >= size - 2 * Int64(MeetingVideoFile.maximumWaitingBytes), !next.isIntact(file) { break }
            self.add(next)
        }
        if checkingTail { try self.checkTornEnd(file, size) }
    }

    static func isFinished(_ file: Int32) throws -> Bool {
        let size = try self.size(file)
        guard let reserved = self.bytes(file, Container.reservedOffset, 16), reserved.type == "mdat" else { return false }
        let index = Container.reservedOffset + Int64(clamping: reserved.bigEndian(at: 8, as: UInt64.self))
        guard index < size, let header = self.bytes(file, index, 8) else { return false }
        return header.type == "moov" && index + Int64(header.bigEndian(at: 0, as: UInt32.self)) == size
    }

    private struct Fragment {
        var data: Int64
        var time: Int64
        var frames: [(duration: UInt32, size: UInt32, isKey: Bool, checksum: UInt32)]
        var end: Int64 { self.frames.reduce(self.data) { $0 + Int64($1.size) } }

        func isIntact(_ file: Int32) -> Bool {
            var offset = self.data
            return self.frames.allSatisfy { frame in
                defer { offset += Int64(frame.size) }
                return Contents.bytes(file, offset, Int(frame.size)).map(Container.checksum) == frame.checksum
            }
        }
    }

    private func fragment(_ file: Int32, _ size: Int64) -> Fragment? {
        guard let header = Self.bytes(file, self.end, 8), header.type == "moof" else { return nil }
        let length = Int(header.bigEndian(at: 0, as: UInt32.self)), count = (length - 96) / 16
        guard length < 1 << 24, count > 0, length + 8 == MeetingVideoFile.headerLength(count),
              let bytes = Self.bytes(file, self.end, length + 8), bytes.bigEndian(at: 80, as: UInt32.self) == UInt32(count) else { return nil }
        let frames = (0..<count).map { index in
            let entry = 88 + 12 * index
            return (duration: bytes.bigEndian(at: entry, as: UInt32.self), size: bytes.bigEndian(at: entry + 4, as: UInt32.self),
                    isKey: bytes.bigEndian(at: entry + 8, as: UInt32.self) == 0x0200_0000,
                    checksum: bytes.bigEndian(at: 88 + 12 * count + 8 + 4 * index, as: UInt32.self))
        }
        let fragment = Fragment(data: self.end + Int64(length) + 8, time: Int64(clamping: bytes.bigEndian(at: 60, as: UInt64.self)), frames: frames)
        guard fragment.end <= size, self.sizes.isEmpty || fragment.time > self.lastTime else { return nil }
        return fragment
    }

    private mutating func add(_ fragment: Fragment) {
        var time = fragment.time
        for frame in fragment.frames {
            if !self.sizes.isEmpty {
                let ticks = UInt32(clamping: time - self.lastTime)
                if self.durations.last?.ticks == ticks { self.durations[self.durations.count - 1].count += 1 } else { self.durations.append((1, ticks)) }
            }
            self.sizes.append(frame.size)
            if frame.isKey { self.keys.append(UInt32(self.sizes.count)) }
            self.lastTime = time
            self.lastDuration = frame.duration
            time += Int64(frame.duration)
        }
        self.fragments.append((fragment.data, UInt32(fragment.frames.count)))
        self.end = fragment.end
    }

    /// Damage with more video after it is not a torn end: the index would overwrite what can still be saved.
    private func checkTornEnd(_ file: Int32, _ size: Int64) throws {
        let rest = size - self.end - 8
        guard rest > 0 else { return }
        guard rest <= 2 * Int64(MeetingVideoFile.maximumWaitingBytes), let bytes = Self.bytes(file, self.end + 8, Int(rest)),
              bytes.range(of: Data("moof".utf8)) == nil else { throw Failure.damaged }
    }

    private static func size(_ file: Int32) throws -> Int64 {
        var info = stat()
        guard fstat(file, &info) == 0 else { throw Failure.cannotOpen(errno) }
        return Int64(info.st_size)
    }

    private static func bytes(_ file: Int32, _ offset: Int64, _ count: Int) -> Data? {
        MeetingRecordingContents.bytes(file, offset, count)
    }
}

private nonisolated extension Data {
    var type: String { String(bytes: self.dropFirst(4).prefix(4), encoding: .isoLatin1) ?? "" }

    func bigEndian<Value: FixedWidthInteger>(at offset: Int, as _: Value.Type) -> Value {
        self.withUnsafeBytes { Value(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: Value.self)) }
    }
}
