import Foundation

/// The one file of a recording, `recording.mp4`: an ordinary MP4 with one AAC track per sound source.
///
/// While recording, the file grows by self-contained fragments (`moof` + `mdat`, about a second of one
/// track each), so whatever has been written stays readable when the process or the power goes away. When
/// the recording ends an ordinary index (`moov`) is appended and the first 16 bytes, reserved for this,
/// turn everything before it into the media data of that index. Nothing is encoded or copied again.
///
/// ```
/// recording:  ftyp | free (16 bytes) | moov (fragmented) | mark | moof mdat | moof mdat | mark | ...
/// finished:   ftyp | mdat ----------------- the same bytes ---------------------------- | moov (index)
/// ```
///
/// Marks are `uuid` boxes with JSON. They say where each part of the recording begins and ends, on which
/// clock, and which track it belongs to, so the file explains itself without the files beside it.
/// See `docs/development/recording-format.md`.
nonisolated enum MeetingRecordingContainer {
    static let fileName = "recording.mp4"
    static let framesPerPacket: Int64 = 1024
    static let movieTimescale: UInt32 = 48_000
    static let markType = UUID(uuid: (0x70, 0x69, 0x63, 0x68, 0x69, 0x2D, 0x76, 0x6F, 0x69, 0x63, 0x65, 0x2D, 0x6D, 0x61, 0x72, 0x6B))
    static let maximumMarkBytes = 2 * 1024 * 1024
    /// The reserved box, directly after `ftyp`.
    static let reservedOffset: Int64 = 28

    struct Track: Equatable {
        var number: UInt32
        var name: String
        var sampleRate: Double
        var channelCount: Int
        /// The encoder's own description of the stream, the payload of the `esds` box.
        var description: Data
        /// Decoded frames before frame 0 of the recording: the encoder's delay, and room for a source
        /// whose first sound turns out to be a little older than the one that opened the file.
        var leadIn: Int64
    }

    /// Consecutive packets of one track at one place in the file.
    struct Run: Equatable {
        var offset: Int64
        var firstPacket: Int64
        var sizes: [UInt16]
    }

    enum Failure: Error, Equatable {
        case notARecording
        case cannotOpen(Int32)
        case writeFailed(Int32)
        case encoderUnavailable(String)
        case encodingFailed(String)
        case decodingFailed(String)
        case unknownTrack
        /// The encoder or the file has not reached this place yet; a later attempt can succeed.
        case notYetWritten
        case damaged

        /// Trying again changes nothing. A disk that is full can have room again.
        var isLasting: Bool {
            switch self {
            case .writeFailed, .notYetWritten: false
            default: true
            }
        }
    }
}

// MARK: - Writing

nonisolated extension MeetingRecordingContainer {
    struct Bytes {
        var data = Data()
        mutating func u8(_ value: UInt8) { self.data.append(value) }
        mutating func u16(_ value: UInt16) { withUnsafeBytes(of: value.bigEndian) { self.data.append(contentsOf: $0) } }
        mutating func u32(_ value: UInt32) { withUnsafeBytes(of: value.bigEndian) { self.data.append(contentsOf: $0) } }
        mutating func u64(_ value: UInt64) { withUnsafeBytes(of: value.bigEndian) { self.data.append(contentsOf: $0) } }
        mutating func text(_ value: String) { self.data.append(contentsOf: value.utf8) }
        mutating func zeros(_ count: Int) { self.data.append(Data(count: count)) }

        mutating func box(_ type: String, _ body: (inout Bytes) -> Void) {
            let start = self.data.count
            self.u32(0); self.text(type)
            body(&self)
            let size = UInt32(self.data.count - start).bigEndian
            withUnsafeBytes(of: size) { self.data.replaceSubrange((self.data.startIndex + start)..<(self.data.startIndex + start + 4), with: $0) }
        }

        mutating func fullBox(_ type: String, version: UInt8 = 0, flags: UInt32 = 0, _ body: (inout Bytes) -> Void) {
            self.box(type) { $0.u32(UInt32(version) << 24 | flags); body(&$0) }
        }

        mutating func matrix() {
            for value: UInt32 in [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000] { self.u32(value) }
        }
    }

    /// Everything before the first sound.
    static func head(tracks: [Track]) -> Data {
        var out = Bytes()
        out.box("ftyp") { $0.text("mp42"); $0.u32(1); $0.text("isom"); $0.text("iso6"); $0.text("mp42") }
        assert(Int64(out.data.count) == self.reservedOffset)
        out.box("free") { $0.zeros(8) }
        out.box("moov") { moov in
            self.movieHeader(&moov, duration: 0, tracks: tracks)
            for track in tracks {
                self.track(&moov, track, runs: [], duration: 0, mediaTime: track.leadIn, mediaDuration: 0)
            }
            moov.box("mvex") { mvex in
                for track in tracks {
                    mvex.fullBox("trex") {
                        $0.u32(track.number); $0.u32(1); $0.u32(UInt32(self.framesPerPacket)); $0.u32(0); $0.u32(0)
                    }
                }
            }
        }
        return out.data
    }

    /// One fragment. The packets start `dataOffset` bytes into it.
    static func fragment(track: UInt32, sequence: UInt32, firstPacket: Int64, sizes: ArraySlice<UInt16>, payload: Data) -> (bytes: Data, dataOffset: Int) {
        let header = 8 + 16 + 8 + 16 + 20 + 20 + 4 * sizes.count + 12
        var out = Bytes()
        out.data.reserveCapacity(header + 8 + payload.count)
        out.box("moof") { moof in
            moof.fullBox("mfhd") { $0.u32(sequence) }
            moof.box("traf") { traf in
                // Offsets count from this box, so a fragment is valid wherever it lands in the file.
                traf.fullBox("tfhd", flags: 0x020000) { $0.u32(track) }
                traf.fullBox("tfdt", version: 1) { $0.u64(UInt64(firstPacket * self.framesPerPacket)) }
                traf.fullBox("trun", flags: 0x000201) { trun in
                    trun.u32(UInt32(sizes.count)); trun.u32(UInt32(header + 8))
                    for size in sizes { trun.u32(UInt32(size)) }
                }
            }
            // A file can come back from a power failure with its full length and zeros in it.
            moof.box("free") { $0.u32(self.checksum(payload)) }
        }
        assert(out.data.count == header)
        out.box("mdat") { $0.data.append(payload) }
        return (out.data, header + 8)
    }

    static func mark(_ json: Data) -> Data {
        var out = Bytes()
        out.box("uuid") { box in
            withUnsafeBytes(of: self.markType.uuid) { box.data.append(contentsOf: $0) }
            box.data.append(json)
        }
        return out.data
    }

    /// The bytes that turn the reserved box into the header of everything up to `end`.
    static func closedHeader(end: Int64) -> Data {
        var out = Bytes()
        out.u32(1); out.text("mdat"); out.u64(UInt64(end - self.reservedOffset))
        return out.data
    }

    static func openHeader() -> Data {
        var out = Bytes()
        out.box("free") { $0.zeros(8) }
        return out.data
    }

    /// The ordinary index. `length` is the last frame of a track, `start` the second where the recording begins.
    static func index(tracks: [(track: Track, runs: [Run], length: Int64)], start: Double) -> Data {
        var out = Bytes()
        let shown = tracks.map { entry -> (media: Int64, movie: UInt64) in
            let first = Int64((start * entry.track.sampleRate).rounded())
            let frames = max(0, entry.length - first)
            return (max(0, entry.track.leadIn + first), UInt64((Double(frames) / entry.track.sampleRate * Double(self.movieTimescale)).rounded()))
        }
        out.box("moov") { moov in
            self.movieHeader(&moov, duration: shown.map(\.movie).max() ?? 0, tracks: tracks.map(\.track))
            for (entry, shown) in zip(tracks, shown) {
                let packets = entry.runs.reduce(Int64(0)) { $0 + Int64($1.sizes.count) }
                self.track(&moov, entry.track, runs: entry.runs, duration: shown.movie, mediaTime: shown.media,
                           mediaDuration: packets * self.framesPerPacket)
            }
        }
        return out.data
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc = UInt32.max
        data.withUnsafeBytes { bytes in
            for byte in bytes { crc = self.checksumTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        }
        return ~crc
    }

    private static let checksumTable: [UInt32] = (0..<256).map { value in
        (0..<8).reduce(UInt32(value)) { crc, _ in crc & 1 == 1 ? 0xEDB8_8320 ^ (crc >> 1) : crc >> 1 }
    }

    private static func movieHeader(_ out: inout Bytes, duration: UInt64, tracks: [Track]) {
        out.fullBox("mvhd", version: 1) {
            $0.u64(0); $0.u64(0); $0.u32(self.movieTimescale); $0.u64(duration)
            $0.u32(0x10000); $0.u16(0x100); $0.zeros(10); $0.matrix(); $0.zeros(24)
            $0.u32((tracks.map(\.number).max() ?? 0) + 1)
        }
    }

    private static func track(_ out: inout Bytes, _ track: Track, runs: [Run], duration: UInt64, mediaTime: Int64, mediaDuration: Int64) {
        let rate = UInt32(track.sampleRate)
        out.box("trak") { trak in
            trak.fullBox("tkhd", version: 1, flags: 3) {
                $0.u64(0); $0.u64(0); $0.u32(track.number); $0.u32(0); $0.u64(duration)
                $0.zeros(8); $0.u16(0); $0.u16(0); $0.u16(0x100); $0.u16(0); $0.matrix(); $0.u32(0); $0.u32(0)
            }
            trak.box("edts") { edts in
                edts.fullBox("elst", version: 1) { $0.u32(1); $0.u64(duration); $0.u64(UInt64(mediaTime)); $0.u16(1); $0.u16(0) }
            }
            trak.box("mdia") { mdia in
                mdia.fullBox("mdhd", version: 1) { $0.u64(0); $0.u64(0); $0.u32(rate); $0.u64(UInt64(mediaDuration)); $0.u16(0x55C4); $0.u16(0) }
                mdia.fullBox("hdlr") { $0.u32(0); $0.text("soun"); $0.zeros(12); $0.text(track.name); $0.u8(0) }
                mdia.box("minf") { minf in
                    minf.fullBox("smhd") { $0.u32(0) }
                    minf.box("dinf") { $0.fullBox("dref") { $0.u32(1); $0.fullBox("url ", flags: 1) { _ in } } }
                    minf.box("stbl") { self.samples(&$0, track, runs) }
                }
            }
        }
    }

    private static func samples(_ out: inout Bytes, _ track: Track, _ runs: [Run]) {
        let packets = runs.reduce(0) { $0 + $1.sizes.count }
        out.fullBox("stsd") { stsd in
            stsd.u32(1)
            stsd.box("mp4a") {
                $0.zeros(6); $0.u16(1); $0.zeros(8); $0.u16(UInt16(track.channelCount)); $0.u16(16); $0.zeros(4)
                $0.u32(UInt32(track.sampleRate) << 16)
                $0.fullBox("esds") { $0.data.append(track.description) }
            }
        }
        out.fullBox("stts") {
            $0.u32(packets > 0 ? 1 : 0)
            if packets > 0 { $0.u32(UInt32(packets)); $0.u32(UInt32(self.framesPerPacket)) }
        }
        out.fullBox("stsc") { stsc in
            var entries: [(UInt32, UInt32)] = []
            for (index, run) in runs.enumerated() where entries.last?.1 != UInt32(run.sizes.count) {
                entries.append((UInt32(index + 1), UInt32(run.sizes.count)))
            }
            stsc.u32(UInt32(entries.count))
            for entry in entries { stsc.u32(entry.0); stsc.u32(entry.1); stsc.u32(1) }
        }
        out.fullBox("stsz") { stsz in
            stsz.u32(0); stsz.u32(UInt32(packets))
            for run in runs { for size in run.sizes { stsz.u32(UInt32(size)) } }
        }
        // The narrow table where it is enough: Apple's players refuse an unfinished file with an empty wide one.
        let isWide = (runs.last?.offset ?? 0) > Int64(UInt32.max)
        out.fullBox(isWide ? "co64" : "stco") { places in
            places.u32(UInt32(runs.count))
            for run in runs { if isWide { places.u64(UInt64(run.offset)) } else { places.u32(UInt32(run.offset)) } }
        }
        guard packets > 0 else { return }
        // A decoder that starts in the middle needs the packet before it.
        out.fullBox("sgpd", version: 1) { $0.text("roll"); $0.u32(2); $0.u32(1); $0.u16(UInt16(bitPattern: -1)) }
        out.fullBox("sbgp") { $0.text("roll"); $0.u32(1); $0.u32(UInt32(packets)); $0.u32(1) }
    }
}

// MARK: - Reading

/// What a recording's file holds. Read from the fragments and marks themselves, so it is the same for a
/// finished file, one that is still being written, and one whose writer was killed.
nonisolated struct MeetingRecordingContents {
    struct Mark { var offset: Int64; var json: Data }
    var tracks: [MeetingRecordingContainer.Track] = []
    var runs: [UInt32: [MeetingRecordingContainer.Run]] = [:]
    var marks: [Mark] = []
    var fragmentCount: UInt32 = 0
    /// The end of the last complete box; the index of a finished file starts here.
    var end: Int64 = 0
    var isFinished = false
    /// The header says finished. Without a whole index behind the sound that is not true yet.
    private(set) var isClosed = false
    /// The second of frame 0's clock at which a player begins: that of the earliest sound once the file has its index.
    var playbackStart: Double { self.indexStart ?? 0 }
    private var indexStart: Double?
    /// The description of the tracks as it was read.
    private(set) var head = Data()

    func packetCount(of track: UInt32) -> Int64 {
        self.runs[track]?.last.map { $0.firstPacket + Int64($0.sizes.count) } ?? 0
    }

    /// The end of what a decoder can return of a source.
    func lastFrame(of track: UInt32) -> Int64 {
        guard let known = self.tracks.first(where: { $0.number == track }) else { return 0 }
        return self.packetCount(of: track) * MeetingRecordingContainer.framesPerPacket - known.leadIn
    }

    /// Reads on from what is already known: a recording only grows.
    /// - Parameter checking: writers verify the sound and require a safe place for replacing the tail.
    ///   Ordinary readers can still use the prefix of a damaged file.
    mutating func read(_ file: Int32, checking: Bool = false) throws {
        typealias Container = MeetingRecordingContainer
        var info = stat()
        guard fstat(file, &info) == 0 else { throw Container.Failure.cannotOpen(errno) }
        let size = Int64(info.st_size)
        if self.end == 0 {
            guard let head = Self.bytes(file, 0, Int(Container.reservedOffset) + 16), Self.type(head, 0) == "ftyp",
                  Self.u32(head, 0) == UInt32(Container.reservedOffset) else { throw Container.Failure.notARecording }
            self.end = Container.reservedOffset + 16
        }
        guard let reserved = Self.bytes(file, Container.reservedOffset, 16) else { throw Container.Failure.notARecording }
        // The header alone does not finish a file: the power can go while its index is taken off again.
        self.isClosed = Self.type(reserved, 0) == "mdat"
        self.isFinished = false
        guard self.isClosed || Self.type(reserved, 0) == "free" else { throw Container.Failure.notARecording }
        // A finished recording can go on and get another index.
        self.indexStart = nil
        // A source that begins later brings its own format, and its track is described anew in the same place.
        if !self.head.isEmpty, let now = Self.bytes(file, Container.reservedOffset + 16, self.head.count), now != self.head {
            let tracks = Self.tracks(in: now)
            guard !tracks.isEmpty else { throw Container.Failure.notARecording }
            self.tracks = tracks; self.head = now
        }
        // One read covers the headers of a fragment and usually its sound too.
        var window = Data(), windowStart: Int64 = 0
        func piece(_ offset: Int64, _ count: Int) -> Data? {
            guard count >= 0, offset + Int64(count) <= size else { return nil }
            if offset < windowStart || offset + Int64(count) > windowStart + Int64(window.count) {
                guard let next = Self.bytes(file, offset, Int(min(Int64(max(count, 1 << 18)), size - offset))) else { return nil }
                window = next; windowStart = offset
            }
            let start = window.startIndex + Int(offset - windowStart)
            return Data(window[start..<(start + count)])
        }
        scan: while let header = self.isClosed && !self.tracks.isEmpty ? Self.bytes(file, self.end, 8) : piece(self.end, 8) {
            let length = Int64(Self.u32(header, 0)), type = Self.type(header, 0)
            guard length >= 8, self.end + length <= size else { break }
            switch type {
            case "moov":
                // The second one is the index of a finished file, or of one that was about to be finished.
                guard self.tracks.isEmpty else {
                    if checking {
                        // A damaged fragment may have the type and length of a terminal movie box.
                        guard self.end + length == size, length >= 16,
                              let movie = piece(self.end + 8, 8), Self.type(movie, 0) == "mvhd"
                        else { throw Container.Failure.damaged }
                    }
                    if self.isClosed { self.isFinished = true; self.indexStart = Self.bytes(file, self.end, 280).flatMap(self.start(inIndex:)) }
                    return
                }
                guard length < 1 << 20, let body = piece(self.end, Int(length)) else { break scan }
                self.tracks = Self.tracks(in: body); self.head = body
                guard !self.tracks.isEmpty else { throw Container.Failure.notARecording }
            case "uuid":
                guard length <= Int64(Container.maximumMarkBytes) + 24, let body = piece(self.end, Int(length)) else { break scan }
                let isMark = withUnsafeBytes(of: Container.markType.uuid) { body.dropFirst(8).prefix(16).elementsEqual($0) }
                if isMark { self.marks.append(.init(offset: self.end, json: Data(body.dropFirst(24)))) }
            case "moof":
                guard length < 1 << 24, let body = piece(self.end, Int(length)), let next = piece(self.end + length, 8),
                      Self.type(next, 0) == "mdat", let fragment = Self.fragment(in: body) else { break scan }
                let data = self.end + length + 8, dataLength = Int64(Self.u32(next, 0)) - 8
                let expected = fragment.sizes.reduce(Int64(0)) { $0 + Int64($1) }
                // A complete payload with a damaged length is not a torn write. Leave it intact.
                if checking, dataLength != expected, data + expected <= size { throw Container.Failure.damaged }
                guard dataLength == expected, data + dataLength <= size,
                      fragment.firstPacket == self.packetCount(of: fragment.track) else { break scan }
                if checking {
                    guard let payload = piece(data, Int(dataLength)) else { throw Container.Failure.damaged }
                    if Container.checksum(payload) != fragment.checksum {
                        try Self.checkTail(file, from: data + dataLength, size: size, zerosOnly: true)
                        return
                    }
                }
                self.runs[fragment.track, default: []].append(.init(offset: data, firstPacket: fragment.firstPacket, sizes: fragment.sizes))
                self.fragmentCount += 1
                self.end = data + dataLength
                continue
            default: break scan
            }
            self.end += length
        }
        if checking, size - self.end >= 8 { try Self.checkTornEnd(file, from: self.end, size: size) }
    }

    /// A short write leaves a partial box or zeros. A bad length can look like a partial box too:
    /// if another fragment follows, neither a new index nor a resumed recording may overwrite it.
    private static func checkTornEnd(_ file: Int32, from start: Int64, size: Int64) throws {
        let damaged = MeetingRecordingContainer.Failure.damaged
        guard let header = self.bytes(file, start, 8) else { throw damaged }
        let length = Int64(self.u32(header, 0)), type = self.type(header, 0)
        let zeros = header.allSatisfy { $0 == 0 }
        if !zeros {
            guard length >= 8, ["moof", "uuid", "moov"].contains(type) else { throw damaged }
            if start + length <= size {
                guard type == "moof" else { throw damaged }
                let next = start + length
                if next + 8 <= size {
                    guard let media = self.bytes(file, next, 8), self.type(media, 0) == "mdat",
                          next + Int64(self.u32(media, 0)) > size else { throw damaged }
                }
            }
        }
        try Self.checkTail(file, from: start + 8, size: size, zerosOnly: zeros)
    }

    /// A disk can put zeros past its last incomplete write. Check in bounded, overlapping windows
    /// so even a fragment header split across two reads prevents truncation.
    private static func checkTail(_ file: Int32, from start: Int64, size: Int64, zerosOnly: Bool) throws {
        let damaged = MeetingRecordingContainer.Failure.damaged
        let marker = Data("moof".utf8)
        var offset = start
        while offset < size {
            let count = Int(min(size - offset, 1 << 16))
            guard let bytes = self.bytes(file, offset, count) else { throw damaged }
            if zerosOnly ? bytes.contains(where: { $0 != 0 }) : bytes.range(of: marker) != nil { throw damaged }
            if offset + Int64(count) == size { break }
            offset += Int64(count - marker.count + 1)
        }
    }

    /// The edit of the first track says from which of its frames on a player shows the recording. The index is ours,
    /// so its beginning always has the same shape, and hours of tables behind it need not be read.
    private func start(inIndex head: Data) -> Double? {
        guard Self.type(head, 248) == "elst", let track = self.tracks.first(where: { $0.number == Self.u32(head, 164) }) else { return nil }
        return Double(Int64(bitPattern: Self.u64(head, 272)) - track.leadIn) / track.sampleRate
    }

    static func bytes(_ file: Int32, _ offset: Int64, _ count: Int) -> Data? {
        guard count > 0 else { return count == 0 ? Data() : nil }
        var data = Data(count: count), done = 0
        while done < count {
            let read = data.withUnsafeMutableBytes { pread(file, $0.baseAddress.map { $0 + done }, count - done, off_t(offset) + off_t(done)) }
            if read < 0, errno == EINTR { continue }
            guard read > 0 else { return nil }
            done += read
        }
        return data
    }

    // MARK: Boxes

    private static func u32(_ data: Data, _ offset: Int) -> UInt32 {
        data.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func u64(_ data: Data, _ offset: Int) -> UInt64 {
        data.dropFirst(offset).prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func type(_ data: Data, _ offset: Int) -> String {
        String(bytes: data.dropFirst(offset + 4).prefix(4), encoding: .isoLatin1) ?? ""
    }

    private static func children(_ data: Data, skipping: Int) -> [(type: String, box: Data)] {
        var result: [(String, Data)] = [], offset = skipping
        while offset + 8 <= data.count {
            let length = Int(Self.u32(data, offset))
            guard length >= 8, offset + length <= data.count else { break }
            result.append((Self.type(data, offset), Data(data.dropFirst(offset).prefix(length))))
            offset += length
        }
        return result
    }

    private static func child(_ data: Data?, _ path: String..., skipping: Int = 8) -> Data? {
        path.reduce(data) { box, type in box.flatMap { Self.children($0, skipping: skipping).first { $0.type == type }?.box } }
    }

    private static func tracks(in moov: Data) -> [MeetingRecordingContainer.Track] {
        Self.children(moov, skipping: 8).filter { $0.type == "trak" }.compactMap { _, trak in
            guard let header = Self.child(trak, "tkhd"), let edit = Self.child(trak, "edts", "elst"),
                  let media = Self.child(trak, "mdia"), let handler = Self.child(media, "hdlr"),
                  let samples = Self.child(media, "minf", "stbl", "stsd"),
                  let entry = Self.children(samples, skipping: 16).first(where: { $0.type == "mp4a" })?.box,
                  let description = Self.children(entry, skipping: 36).first(where: { $0.type == "esds" })?.box,
                  header.count >= 32, edit.count >= 32, entry.count > 36, handler.count > 32 else { return nil }
            let rate = Double(Self.u32(entry, 32) >> 16), channels = Int(Self.u32(entry, 24) >> 16)
            guard rate >= 8000, (1...8).contains(channels) else { return nil }
            return .init(number: Self.u32(header, 28), name: String(bytes: handler.dropFirst(32).dropLast(), encoding: .utf8) ?? "",
                         sampleRate: rate, channelCount: channels, description: Data(description.dropFirst(12)),
                         leadIn: Int64(Self.u64(edit, 24)))
        }
    }

    private static func fragment(in moof: Data) -> (track: UInt32, firstPacket: Int64, sizes: [UInt16], checksum: UInt32)? {
        guard let traf = Self.child(moof, "traf"), let header = Self.child(traf, "tfhd"), let time = Self.child(traf, "tfdt"),
              let run = Self.child(traf, "trun"), let sum = Self.child(moof, "free"),
              header.count >= 16, time.count >= 20, run.count >= 20, sum.count >= 12 else { return nil }
        let count = Int(Self.u32(run, 12)), start = Int64(bitPattern: Self.u64(time, 12))
        guard count > 0, run.count == 20 + 4 * count, start >= 0, start % MeetingRecordingContainer.framesPerPacket == 0 else { return nil }
        let sizes = run.withUnsafeBytes { bytes in
            (0..<count).map { UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 20 + 4 * $0, as: UInt32.self)) }
        }
        guard sizes.allSatisfy({ $0 > 0 && $0 <= UInt32(UInt16.max) }) else { return nil }
        return (Self.u32(header, 12), start / MeetingRecordingContainer.framesPerPacket, sizes.map(UInt16.init), Self.u32(sum, 8))
    }
}
