import Foundation
import SQLite3

/// What a list shows of one recording. Nothing here comes from a hidden or superseded version.
nonisolated struct PichiAgentRecord: Equatable {
    var kind: PichiAgentRecordKind
    var id: UUID
    var date: Date
    var title: String
    var seconds: TimeInterval?
    var people: [String] = []
    var application: String?
    var hasSummary = false
    var hasNotes = false

    /// Newest first; equal dates keep one order, so a list continues where it stopped.
    static func isBefore(_ lhs: Self, _ rhs: Self) -> Bool {
        (lhs.date, lhs.id.uuidString) > (rhs.date, rhs.id.uuidString)
    }
}

/// A recording's words in reading order, for searching. `start` is nil where there is no time.
nonisolated struct PichiAgentSearchText {
    struct Piece {
        var start: TimeInterval?
        var text: String
        var label: String?
    }

    struct Excerpt: Equatable {
        var start: TimeInterval?
        var label: String?
        var text: String
    }

    private(set) var pieces: [Piece] = []
    private var folded = PichiAgentFoldedText()
    private var offsets: [Int] = []

    mutating func add(_ text: String, start: TimeInterval? = nil, label: String? = nil) {
        guard !text.isEmpty else { return }
        self.offsets.append(self.folded.bytes.count)
        self.folded.append(text)
        self.pieces.append(.init(start: start, text: text, label: label))
    }

    /// Nil unless every term occurs; otherwise the text around the first place of each.
    func excerpts(for terms: [PichiAgentFoldedText], length: Int = 240) -> [Excerpt]? {
        var hits: [Int] = []
        for term in terms {
            guard let offset = self.folded.firstIndex(of: term) else { return nil }
            hits.append((self.offsets.partitioningIndex { $0 > offset }) - 1)
        }
        var covered = IndexSet()
        var excerpts: [Excerpt] = []
        for (term, hit) in zip(terms, hits) where !covered.contains(hit) {
            var range = hit..<(hit + 1)
            var count = self.pieces[hit].text.count
            // A meeting keeps single words as pieces, so take neighbours until there is a readable line.
            while count < length {
                let before = range.lowerBound > 0 && self.joins(range.lowerBound - 1, hit) ? range.lowerBound - 1 : nil
                let after = range.upperBound < self.pieces.count && self.joins(range.upperBound, hit) ? range.upperBound : nil
                if before == nil, after == nil { break }
                if let before { range = before..<range.upperBound; count += self.pieces[before].text.count + 1 }
                if let after { range = range.lowerBound..<(after + 1); count += self.pieces[after].text.count + 1 }
            }
            covered.insert(integersIn: range)
            let text = self.pieces[range].map(\.text).joined(separator: " ")
            excerpts.append(.init(start: self.pieces[range.lowerBound].start, label: self.pieces[hit].label,
                                  text: Self.window(text, around: term, length: length)))
        }
        return excerpts
    }

    private func joins(_ index: Int, _ hit: Int) -> Bool {
        self.pieces[index].label == self.pieces[hit].label && (self.pieces[index].start == nil) == (self.pieces[hit].start == nil)
    }

    /// Cuts a long piece to the part around the term, at spaces.
    private static func window(_ text: String, around term: PichiAgentFoldedText, length: Int) -> String {
        let text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard text.count > length * 2 else { return text }
        let wanted = String(decoding: term.bytes, as: UTF8.self)
        let found = text.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
        let center = found?.lowerBound ?? text.startIndex
        var start = text.index(center, offsetBy: -length / 2, limitedBy: text.startIndex) ?? text.startIndex
        var end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
        if start > text.startIndex, let space = text[start..<center].firstIndex(of: " ") { start = text.index(after: space) }
        if end < text.endIndex, let space = text[center..<end].lastIndex(of: " "), space > center { end = space }
        return (start > text.startIndex ? "..." : "") + text[start..<end] + (end < text.endIndex ? "..." : "")
    }
}

private extension Array {
    /// The first index whose element satisfies the predicate, for an array already divided by it.
    nonisolated func partitioningIndex(_ predicate: (Element) -> Bool) -> Int {
        var low = 0, high = self.count
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

// MARK: - Meetings

/// Reads many saved meetings quickly; see `PichiAgentManifestScan`.
nonisolated enum PichiAgentMeetings {
    private struct Header: Decodable {
        struct Person: Decodable {
            var displayName: String
            var mergedIntoSpeakerID: UUID?
        }

        struct Instant: Decodable {
            var date: Date
            init(from decoder: Decoder) throws {
                guard case let .custom(decode) = MeetingSessionDateCodec.decodingStrategy else { throw CocoaError(.coderReadCorrupt) }
                self.date = try decode(decoder)
            }
        }

        var id: UUID
        var title: String
        var state: String
        var startedAt: Instant
        var endedAt: Instant?
        var speakers: [Person]
        var notes: String?
        var requiresEncryptedPersistence: Bool?
    }

    struct Found {
        var record: PichiAgentRecord
        var excerpts: [PichiAgentSearchText.Excerpt] = []
    }

    /// Finished meetings with a transcript, in no particular order; with `terms`, only those that contain them all.
    /// A damaged or unfinished meeting is left out, as in the application's list.
    static func read(root: URL, since: Date?, terms: [PichiAgentFoldedText] = []) throws -> [Found] {
        guard let (owned, names) = try self.folders(root) else { return [] }
        var results = [Result<Found?, Error>](repeating: .success(nil), count: names.count)
        results.withUnsafeMutableBufferPointer { buffer in
            let slots = UnsafeSlots(base: buffer.baseAddress)
            DispatchQueue.concurrentPerform(iterations: names.count) { index in
                autoreleasepool {
                    slots.base?[index] = Result {
                        // The folder itself is already open and safe. One meeting that is being deleted, or that is
                        // not a plain file, is left out instead of closing every other recording.
                        func read() throws -> Found? { try self.meeting(named: names[index], in: owned, since: since, terms: terms) }
                        do { return try read() }
                        catch FluidServeFileBoundary.Rejection.changed { return try? read() }
                        catch is FluidServeFileBoundary.Rejection { return nil }
                    }
                }
            }
        }
        return try results.compactMap { try $0.get() }
    }

    /// Every saved meeting's id, also of one that turns out to be unfinished.
    static func ids(root: URL) throws -> [UUID] {
        try self.folders(root)?.names.compactMap(UUID.init(uuidString:)) ?? []
    }

    private static func folders(_ root: URL) throws -> (FluidServeFileBoundary.Directory, names: [String])? {
        let owned: FluidServeFileBoundary.Directory
        do { owned = try .open(root) }
        catch FluidServeFileBoundary.Rejection.missing { return nil }
        return try (owned, owned.names(maximumEntries: FluidServeMeetings.maximumDirectoryEntries).filter { UUID(uuidString: $0) != nil })
    }

    /// Each iteration writes only its own slot.
    private struct UnsafeSlots: @unchecked Sendable {
        let base: UnsafeMutablePointer<Result<Found?, Error>>?
    }

    private static func meeting(named name: String, in root: FluidServeFileBoundary.Directory, since: Date?,
                                terms: [PichiAgentFoldedText]) throws -> Found? {
        let directory = try root.child(name)
        let file: FluidServeFileBoundary.File?
        do { file = try directory.read("session.json", maximumBytes: FluidServeMeetings.maximumManifestBytes) }
        catch FluidServeFileBoundary.Rejection.tooLarge { return nil }
        guard let file else { return nil }
        return try file.data.withUnsafeBytes { raw -> Found? in
            let scan = PichiAgentManifestScan(raw.bindMemory(to: UInt8.self))
            guard let (header, segments) = self.header(scan), header.id == UUID(uuidString: name),
                  since.map({ header.startedAt.date >= $0 }) ?? true else { return nil }
            let people = header.speakers.filter { $0.mergedIntoSpeakerID == nil }.map(\.displayName)
            let notes = header.notes.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            var found = Found(record: .init(kind: .meeting, id: header.id, date: header.startedAt.date, title: header.title,
                seconds: header.endedAt.map { max(0, $0.date.timeIntervalSince(header.startedAt.date)) },
                people: people, hasNotes: notes != nil))
            if terms.isEmpty {
                guard self.hasReadableSegment(scan, segments) else { return nil }
            } else {
                var text = PichiAgentSearchText()
                text.add(header.title, label: "title")
                text.add(people.joined(separator: ", "), label: "people")
                if let notes { text.add(notes, label: "notes") }
                guard let spoken = self.segments(scan, segments), !spoken.isEmpty else { return nil }
                for segment in spoken { text.add(segment.text, start: segment.start) }
                guard let excerpts = text.excerpts(for: terms) else { return nil }
                found.excerpts = excerpts
            }
            found.record.hasSummary = try directory.names(maximumEntries: FluidServeMeetings.maximumDirectoryEntries).contains {
                $0 == "pichi-meeting-summary.json" || ($0.hasPrefix("manual-summary-") && $0.hasSuffix(".json"))
            }
            return found
        }
    }

    private static func header(_ scan: PichiAgentManifestScan) -> (Header, Range<Int>)? {
        var small = Data("{".utf8)
        var segments: Range<Int>?
        let isWhole = scan.forEachMember { key, value in
            if scan.matches(key, "transcriptSegments") {
                segments = value
            } else if scan.matches(key, "id") || scan.matches(key, "title") || scan.matches(key, "state")
                || scan.matches(key, "startedAt") || scan.matches(key, "endedAt") || scan.matches(key, "speakers")
                || scan.matches(key, "notes") || scan.matches(key, "requiresEncryptedPersistence")
            {
                if small.count > 1 { small.append(UInt8(ascii: ",")) }
                small.append(UInt8(ascii: "\""))
                small.append(scan.data(key))
                small.append(contentsOf: Array("\":".utf8))
                small.append(scan.data(value))
            }
            return true
        }
        small.append(UInt8(ascii: "}"))
        guard isWhole, let segments, let header = try? JSONDecoder().decode(Header.self, from: small),
              FluidServeMeetings.finishedStates.contains(header.state),
              header.requiresEncryptedPersistence != true else { return nil }
        return (header, segments)
    }

    private static func hasReadableSegment(_ scan: PichiAgentManifestScan, _ segments: Range<Int>) -> Bool {
        var isFound = false
        let isWhole = scan.forEachElement(of: segments.lowerBound) { element in
            var isEcho = false
            _ = scan.forEachMember(of: element.lowerBound) { key, value in
                guard scan.matches(key, "isLikelyEcho") else { return true }
                isEcho = scan.matches(value, "true")
                return false
            }
            isFound = !isEcho
            return isEcho
        }
        return isWhole && isFound
    }

    private static func segments(_ scan: PichiAgentManifestScan, _ segments: Range<Int>) -> [(start: TimeInterval, text: String)]? {
        var result: [(start: TimeInterval, end: TimeInterval, offset: Int, text: String)] = []
        let isWhole = scan.forEachElement(of: segments.lowerBound) { element in
            var text: Range<Int>?, start: Range<Int>?, end: Range<Int>?
            var isEcho = false
            _ = scan.forEachMember(of: element.lowerBound) { key, value in
                if scan.matches(key, "text") { text = value }
                else if scan.matches(key, "start") { start = value }
                else if scan.matches(key, "end") { end = value }
                else if scan.matches(key, "isLikelyEcho") { isEcho = scan.matches(value, "true") }
                return !isEcho
            }
            if !isEcho, let text = text.flatMap(scan.string) {
                result.append((start.map { self.seconds(scan, $0) } ?? 0, end.map { self.seconds(scan, $0) } ?? 0, result.count, UnknownLetters.read(text)))
            }
            return true
        }
        guard isWhole else { return nil }
        // Saved in reading order already, unless an edit added a turn.
        result.sort { ($0.start, $0.end, $0.offset) < ($1.start, $1.end, $1.offset) }
        return result.map { ($0.start, $0.text) }
    }

    private static func seconds(_ scan: PichiAgentManifestScan, _ time: Range<Int>) -> TimeInterval {
        var value = 0, scale = 0
        _ = scan.forEachMember(of: time.lowerBound) { key, number in
            if scan.matches(key, "value") { value = scan.integer(number) ?? 0 }
            else if scan.matches(key, "timescale") { scale = scan.integer(number) ?? 0 }
            return true
        }
        return scale > 0 ? TimeInterval(value) / TimeInterval(scale) : 0
    }
}

// MARK: - File transcriptions

/// The history of transcribed files, as `FileTranscriptionHistoryStore` saves it in the application's settings.
nonisolated struct PichiAgentTranscription: Decodable, Equatable {
    static let preferenceKey = "FileTranscriptionHistoryEntries"

    struct Turn: Decodable, Equatable {
        var speaker: String
        var startSeconds: TimeInterval
        var text: String
    }

    var id: UUID
    var timestamp: Date
    var fileName: String
    var customTitle: String?
    var duration: TimeInterval
    var text: String
    var speakerSegments: [Turn]?
    var speakerNames: [String: String]?

    private struct Lenient: Decodable {
        var entry: PichiAgentTranscription?
        init(from decoder: Decoder) throws { self.entry = try? PichiAgentTranscription(from: decoder) }
    }

    /// One unreadable entry does not hide the others, as in the application.
    static func read(_ stored: Any?) -> [Self] {
        guard let data = stored as? Data else { return [] }
        return (try? JSONDecoder().decode([Lenient].self, from: data))?.compactMap(\.entry) ?? []
    }

    var title: String { self.customTitle ?? self.fileName }
    var turns: [Turn] { self.speakerSegments ?? [] }

    func name(of speaker: String) -> String { self.speakerNames?[speaker] ?? speaker }

    var record: PichiAgentRecord {
        var seen = Set<String>()
        return .init(kind: .transcription, id: self.id, date: self.timestamp, title: self.title, seconds: self.duration,
                     people: self.turns.map(\.speaker).filter { seen.insert($0).inserted }.map(self.name(of:)))
    }

    var searchText: PichiAgentSearchText {
        var text = PichiAgentSearchText()
        text.add(self.title, label: "title")
        text.add(self.record.people.joined(separator: ", "), label: "people")
        if self.turns.isEmpty { text.add(self.text) }
        for turn in self.turns { text.add(turn.text, start: turn.startSeconds) }
        return text
    }
}

// MARK: - Dictations

/// One dictation, as the history page shows it: the final text, never the earlier versions of it,
/// the window it was typed into or its audio file.
nonisolated struct PichiAgentDictation: Equatable {
    private struct Stored: Decodable {
        var id: UUID
        var timestamp: Date
        var rawText: String
        var processedText: String
        var correctedRawText: String?
        var appName: String?
    }

    static let fileName = "TranscriptionHistory.sqlite3"

    var id: UUID
    var date: Date
    var text: String
    var application: String?

    init?(payload: Data) {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: payload) else { return nil }
        self.id = stored.id
        self.date = stored.timestamp
        let isProcessed = !stored.processedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.text = (isProcessed ? stored.processedText : stored.correctedRawText ?? stored.rawText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.text.isEmpty else { return nil }
        self.application = stored.appName.flatMap { $0.isEmpty ? nil : $0 }
    }

    var record: PichiAgentRecord {
        let line = self.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return .init(kind: .dictation, id: self.id, date: self.date, title: line.count > 100 ? line.prefix(100) + "..." : line,
                     application: self.application)
    }

    var searchText: PichiAgentSearchText {
        var text = PichiAgentSearchText()
        text.add(self.text)
        return text
    }

    enum ReadError: LocalizedError {
        case unavailable
        var errorDescription: String? { "The dictation history could not be read. Try again in a moment." }
    }

    /// Reads the application's history database without changing it, also while the application writes to it.
    static func read(in folder: URL) throws -> [Self] {
        let directory: FluidServeFileBoundary.Directory
        do { directory = try .open(folder) }
        catch FluidServeFileBoundary.Rejection.missing { return [] }
        for _ in 0..<3 {
            guard let before = try self.file(self.fileName, in: directory) else { return [] }
            if let dictations = self.read(folder.appendingPathComponent(self.fileName), isAtRest: false) { return dictations }
            // The application removes the write-ahead log when it quits, and SQLite cannot open such a
            // database for reading only without creating the log again. At rest the file alone is complete;
            // should the application open it meanwhile, the log or a newer file tells, and it is read again.
            guard try self.file(self.fileName + "-wal", in: directory) == nil,
                  let dictations = self.read(folder.appendingPathComponent(self.fileName), isAtRest: true),
                  try self.file(self.fileName + "-wal", in: directory) == nil,
                  try self.file(self.fileName, in: directory) == before else {
                usleep(50_000)
                continue
            }
            return dictations
        }
        throw ReadError.unavailable
    }

    private struct FileState: Equatable {
        var inode: ino_t, size: off_t, seconds: Int, nanoseconds: Int
    }

    /// Nil when there is no such file. A link or anything but an ordinary file is refused.
    private static func file(_ name: String, in directory: FluidServeFileBoundary.Directory) throws -> FileState? {
        var metadata = stat()
        guard fstatat(directory.descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw FluidServeFileBoundary.Rejection.unsafe
        }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else { throw FluidServeFileBoundary.Rejection.unsafe }
        return .init(inode: metadata.st_ino, size: metadata.st_size,
                     seconds: metadata.st_mtimespec.tv_sec, nanoseconds: metadata.st_mtimespec.tv_nsec)
    }

    private static func read(_ url: URL, isAtRest: Bool) -> [Self]? {
        guard var address = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        address.queryItems = isAtRest ? [.init(name: "immutable", value: "1")] : nil
        guard let name = address.string else { return nil }
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(name, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_URI | SQLITE_OPEN_FULLMUTEX,
                              nil) == SQLITE_OK, let handle else { return nil }
        sqlite3_busy_timeout(handle, 2000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, "SELECT payload FROM history", -1, &statement, nil) == SQLITE_OK else { return nil }
        var dictations: [Self] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(statement, 0) else { continue }
                if let dictation = Self(payload: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))) {
                    dictations.append(dictation)
                }
            case SQLITE_DONE: return dictations
            default: return nil
            }
        }
    }
}
