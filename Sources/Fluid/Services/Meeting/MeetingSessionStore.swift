import CryptoKit
import Darwin
import Foundation
#if canImport(yyjson)
import yyjson
#endif

#if canImport(yyjson)
/// The history scan needs the recovery fields, never individual words. Validate
/// a prefix of the array in bounded space. Leave every other byte to JSONDecoder.
/// A full read (including recovery of a recording) always uses the original manifest.
nonisolated enum MeetingRecoveryManifest {
    private static let marker = Data(#""transcriptSegments":["#.utf8)
    private struct Root: Decodable { let transcriptSegments: [Int] }

    private static func prefixThroughArray(in data: Data) -> Data? {
        let prefixLimit = 64 * 1024
        guard data.count >= prefixLimit, data.count <= 16 * 1024 * 1024, data.first == UInt8(ascii: "{"),
              let match = data.range(of: self.marker, in: data.startIndex..<(data.startIndex + prefixLimit)) else { return nil }

        // Only the compact app encoding. Closing just the array and the root must
        // yield a complete object, so a match inside another object cannot qualify.
        guard match.lowerBound > data.startIndex else { return nil }
        let separator = data[match.lowerBound - 1]
        guard separator == UInt8(ascii: "{") || separator == UInt8(ascii: ",") else { return nil }
        let begin = match.upperBound
        var compact = Data(data[..<begin])
        compact.append(contentsOf: "]}".utf8)
        guard (try? JSONDecoder().decode(Root.self, from: compact)) != nil else { return nil }
        compact.removeLast(2)
        return compact
    }

    static func removingScannedSegments(_ data: Data) throws -> Data? {
        try self.scan(data)?.compact
    }

    static func scan(_ data: Data) throws -> (compact: Data, scanned: Range<Int>)? {
        guard var compact = self.prefixThroughArray(in: data) else { return nil }
        let start = compact.count
        let end = try data.withUnsafeBytes { try self.endOfScannedPrefix(in: $0, from: start) }
        guard let end, end - start >= 32 * 1024, data.count - end <= 128 * 1024 else { return nil }
        compact.append(contentsOf: data[(data.startIndex + end)...])
        return (compact, start..<end)
    }

    /// A visitor only borrows the current object. Offsets are relative to the supplied bytes.
    static func endOfScannedPrefix(
        in bytes: UnsafeRawBufferPointer, from start: Int,
        visit: (UnsafeMutablePointer<yyjson_val>, Range<Int>) throws -> Void = { _, _ in }
    ) throws -> Int? {
        guard let base = bytes.bindMemory(to: CChar.self).baseAddress else { return nil }
        var index = start
        var nextCheck = index
        while index < bytes.count {
            if index >= nextCheck {
                try Task.checkCancellation()
                nextCheck = index + 64 * 1024
            }
            // If an unusual object follows thousands of normal ones, leave it
            // and the rest of the array intact for JSONDecoder. Never splice at
            // a closing bracket after a comma, which could hide a trailing comma.
            guard bytes[index] == UInt8(ascii: "{") else { return nil }
            let remaining = bytes.count - index
            let flags = YYJSON_READ_STOP_WHEN_DONE | YYJSON_READ_NUMBER_AS_RAW
            guard let doc = yyjson_read(base.advanced(by: index), min(4096, remaining), flags) else {
                return remaining > 4096 ? index : nil
            }
            defer { yyjson_doc_free(doc) }
            let length = yyjson_doc_get_read_size(doc)
            guard length > 0, length < remaining, let root = yyjson_doc_get_root(doc) else { return nil }
            guard yyjson_doc_get_val_count(doc) < 384 else { return index }
            try visit(root, index..<(index + length))
            index += length
            if bytes[index] == UInt8(ascii: "]") { return index }
            guard bytes[index] == UInt8(ascii: ",") else { return nil }
            index += 1
        }
        return nil
    }
}
#endif

/// A failed recovery save must not pin an entire transcript or reopen another meeting.
/// Apply it only to the same unfinished attempt, keeping edits made since the first scan.
nonisolated struct MeetingRetainedResultRetry: Sendable {
    let id: MeetingSessionID
    let owner: MeetingProfileOwnership
    private let startedAt: Date
    private let attemptID: UUID?

    init(_ session: MeetingSession) {
        self.id = session.id
        self.owner = session.profileOwnership ?? .guest
        self.startedAt = session.startedAt
        self.attemptID = session.processingAttempts.last?.id
    }

    func applying(to current: MeetingSession?) -> MeetingSession? {
        guard let current, current.id == self.id, self.owner.matchesPersistedOwner(current.profileOwnership),
              current.startedAt == self.startedAt, current.processingAttempts.last?.id == self.attemptID,
              current.recoveryResolvedAt == nil, current.retention.audioDeletedAt == nil,
              current.retention.meetingDeletedAt == nil else { return nil }
        return current.restoringCompletedResult()
    }
}

nonisolated protocol MeetingSessionStoring: Sendable {
    /// Freeze local ownership under the existing capture admission, before the first manifest.
    func prepareAutomaticCapture() async throws -> Bool
    func prepareCapturePersistencePolicy() async throws -> MeetingCapturePersistencePolicy
    func captureOwnership(for id: MeetingSessionID) async throws -> MeetingProfileOwnership?
    func captureOwnership(for id: MeetingSessionID, configuration: MeetingCaptureConfiguration) async throws -> MeetingProfileOwnership?
    func cancelCaptureAdmission(for id: MeetingSessionID) async
    func create(_ session: MeetingSession) async throws
    func save(_ session: MeetingSession) async throws
    func load(id: MeetingSessionID) async throws -> MeetingSession?
    /// One owner-bound read returns metadata and its existing directory from the same source.
    func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> (session: MeetingSession, directory: URL)?
    /// The owner-bound directory alone. Housekeeping and renames never read saved audio.
    func existingSessionDirectory(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> URL?
    func loadAll() async throws -> [MeetingSession]
    func loadHistory() async throws -> [MeetingSession]
    /// The same meetings for a list, each as its `listed` value: whoever keeps them keeps no transcript.
    func loadHistoryList() async throws -> [MeetingSession]
    /// Optional initial rows for the window, never a complete catalog or a maintenance source.
    func loadRecentHistory(limit: Int) async throws -> [MeetingSession]
    /// Automatic cleanup uses only records governed by the selected profile's settings. They may be `listed` ones.
    func loadHistoryForMaintenance() async throws -> [MeetingSession]
    func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession?
    func loadRecoverable() async throws -> [MeetingSession]
    func retryRetainedResult(_ retry: MeetingRetainedResultRetry) async throws
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL?
    func delete(id: MeetingSessionID) async throws
    func delete(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws
    func delete(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership, validating: @Sendable (MeetingSession) throws -> Void) async throws
    /// Removes the audio and any processing checkpoint, leaving optional window video, the manifest and
    /// transcript untouched. Idempotent — missing paths are not an error.
    func deleteAudioFiles(for id: MeetingSessionID) async throws
    func deleteAudioFiles(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws
    /// Adds an address found after the recording and changes nothing else, not even `updatedAt`.
    /// Returns the saved recording, or nil when it takes no address.
    func addLocationAddress(_ address: String, language: PichiInterfaceLanguage, to id: MeetingSessionID,
                            expectedOwnership: MeetingProfileOwnership?) async throws -> MeetingSession?
    /// Names the compact copies that take the place of captured files and changes nothing else, not even
    /// `updatedAt`. Returns the saved recording, or nil when it has no sound to keep any more.
    func keepCompactAudio(_ copies: [MeetingAudioChunkID: MeetingAudioAsset], for id: MeetingSessionID,
                          expectedOwnership: MeetingProfileOwnership?) async throws -> MeetingSession?
}

/// Test/custom stores retain their existing behavior unless they provide the lighter reads.
nonisolated extension MeetingSessionStoring {
    func prepareAutomaticCapture() async throws -> Bool { false }
    func prepareCapturePersistencePolicy() async throws -> MeetingCapturePersistencePolicy {
        let protectedPublication = try await self.prepareAutomaticCapture()
        return .init(requiresEncryptedPersistence: protectedPublication, requiresPIIRedaction: protectedPublication)
    }

    func retryRetainedResult(_ retry: MeetingRetainedResultRetry) async throws {
        if let updated = retry.applying(to: try await self.loadTranscript(id: retry.id)) { try await self.save(updated) }
    }

    func loadHistory() async throws -> [MeetingSession] {
        try await self.loadAll()
    }

    func loadRecentHistory(limit: Int) async throws -> [MeetingSession] { [] }

    func loadHistoryList() async throws -> [MeetingSession] {
        try await self.loadHistory().map(\.listed)
    }

    func loadHistoryForMaintenance() async throws -> [MeetingSession] {
        try await self.loadHistory()
    }

    func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession? {
        try await self.load(id: id)
    }

    func addLocationAddress(_ address: String, language: PichiInterfaceLanguage, to id: MeetingSessionID,
                            expectedOwnership: MeetingProfileOwnership?) async throws -> MeetingSession? {
        guard var session = try await self.loadTranscript(id: id),
              expectedOwnership.map({ $0.matchesPersistedOwner(session.profileOwnership) }) ?? true,
              session.location?.addLaterAddress(address, for: language) == true else { return nil }
        try await self.save(session)
        return session
    }

    func keepCompactAudio(_ copies: [MeetingAudioChunkID: MeetingAudioAsset], for id: MeetingSessionID,
                          expectedOwnership: MeetingProfileOwnership?) async throws -> MeetingSession? {
        guard var session = try await self.loadTranscript(id: id), session.retention.audioDeletedAt == nil,
              expectedOwnership.map({ $0.matchesPersistedOwner(session.profileOwnership) }) ?? true else { return nil }
        if session.keepCompactAudio(copies) { try await self.save(session) }
        return session
    }

    func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> (session: MeetingSession, directory: URL)? {
        // A custom facade must promise source identity, rather than split unrelated lookups.
        throw CocoaError(.featureUnsupported)
    }
    func existingSessionDirectory(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> URL? {
        try await self.loadExistingSource(id: id, expectedOwnership: expectedOwnership)?.directory
    }
    func captureOwnership(for id: MeetingSessionID) async throws -> MeetingProfileOwnership? { nil }
    func cancelCaptureAdmission(for id: MeetingSessionID) async {}
    func captureOwnership(for id: MeetingSessionID, configuration: MeetingCaptureConfiguration) async throws -> MeetingProfileOwnership? {
        guard configuration.requiresEncryptedPersistence != true else { throw CocoaError(.featureUnsupported) }
        return try await self.captureOwnership(for: id)
    }
    func delete(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws {
        guard let session = try await self.load(id: id) else { return }
        guard session.profileOwnership == expectedOwnership else { throw CocoaError(.fileWriteNoPermission) }
        try await self.delete(id: id)
    }
    func delete(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership, validating: @Sendable (MeetingSession) throws -> Void) async throws {
        // A custom store must provide an atomic implementation, not a load/await/delete approximation.
        throw CocoaError(.featureUnsupported)
    }

    func deleteAudioFiles(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws {
        throw CocoaError(.featureUnsupported)
    }
}

private final nonisolated class MeetingSessionFileSystem: @unchecked Sendable {
    let manager: FileManager

    init(manager: FileManager) {
        self.manager = manager
    }
}

actor MeetingSessionStore: MeetingSessionStoring {
    private struct SessionIndex: Codable {
        static let currentSchemaVersion = 1

        var schemaVersion: Int
        var sessionIDs: [MeetingSessionID]
        // UUID membership only. No transcript, title, account or speaker metadata.
        var encryptedSessionIDs: [MeetingSessionID]? = nil
        var updatedAt: Date
    }

    private let fileSystem: MeetingSessionFileSystem
    private let rootDirectory: URL
    private let automaticTitleOwnership: MeetingProfileOwnership
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var tombstonedIDs: Set<MeetingSessionID> = []
    private var encryptedSessionIDs: Set<MeetingSessionID> = []
    private var encryptionCipher: MeetingRecordingCipher?
    /// Startup recovery, the retention sweep and the history page read the same library one after
    /// another. A file is parsed again only when it is another file on disk; the values share their
    /// storage with the history a window already holds. Decrypted sessions are never kept.
    private var parsedSessions: [MeetingSessionID: (file: FileSignature, session: MeetingSession)] = [:]
    /// Pichi: transcripts are most of a long library. Without them all, `parsedSessions` has only the meeting read
    /// last, so one action does not parse it twice, and the lists read these.
    private var listedSessions: [MeetingSessionID: (file: FileSignature, session: MeetingSession)] = [:]
    /// Reuse only the dates already checked by recovery. Nothing extra is persisted.
    private var recoveredStarts: [MeetingSessionID: (file: FileSignature, start: Date)] = [:]
    private var filledList = false
    private let keepsTranscripts: Bool
    private var parsedIndex: (file: FileSignature, index: SessionIndex)?

    private struct FileSignature: Equatable {
        let inode: UInt64, size: Int64
        let modifiedSeconds: Int, modifiedNanoseconds: Int
        let changedSeconds: Int, changedNanoseconds: Int

        init?(of url: URL) {
            var status = stat()
            guard lstat(url.path, &status) == 0 else { return nil }
            self.inode = status.st_ino
            self.size = status.st_size
            self.modifiedSeconds = status.st_mtimespec.tv_sec
            self.modifiedNanoseconds = status.st_mtimespec.tv_nsec
            self.changedSeconds = status.st_ctimespec.tv_sec
            self.changedNanoseconds = status.st_ctimespec.tv_nsec
        }
    }

    #if DEBUG
    private(set) var parsedFilesForTesting: [String] = []
    var keptSegmentsForTesting: Int {
        [self.parsedSessions, self.listedSessions].flatMap(\.values).reduce(0) { $0 + $1.session.transcriptSegments.count }
    }

    /// XCTest launches the real app host as well as the fixture coordinators. Its startup
    /// maintenance must never see recordings belonging to the person running the tests.
    private static let testHostRoot: URL? = {
        let environment = ProcessInfo.processInfo.environment
        guard environment.keys.contains(where: { $0.hasPrefix("XCTest") })
            || NSClassFromString("XCTestCase") != nil
        else { return nil }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("FluidVoice-XCTest-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("Meetings", isDirectory: true)
    }()
    #endif

    init(rootDirectory: URL? = nil, fileManager: FileManager = .default,
         encryptionCipher: MeetingRecordingCipher? = nil,
         automaticTitleOwnership: MeetingProfileOwnership = .guest, keepsTranscripts: Bool = false) {
        self.automaticTitleOwnership = automaticTitleOwnership
        self.keepsTranscripts = keepsTranscripts
        self.encryptionCipher = encryptionCipher
        self.fileSystem = MeetingSessionFileSystem(manager: fileManager)
        #if DEBUG
        let rootDirectory = rootDirectory ?? Self.testHostRoot
        #endif
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let applicationSupport = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
            self.rootDirectory = applicationSupport
                .appendingPathComponent(AppBrand.storageNamespace, isDirectory: true)
                .appendingPathComponent("Meetings", isDirectory: true)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = MeetingSessionDateCodec.encodingStrategy
        // This canonical manifest is also the strict capture checkpoint. Formatting every
        // growing transcript adds sorting, whitespace and temporary allocations to each audio
        // window's critical path; readers only depend on its schema, never JSON key order.
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = MeetingSessionDateCodec.decodingStrategy
        self.decoder = decoder
    }

    /// Existing profile composition preflights the key before capture admission. Replacing a
    /// live key would make pending records unreadable, so a different key is rejected.
    func installEncryptionCipher(_ cipher: MeetingRecordingCipher) throws {
        if let existing = self.encryptionCipher {
            guard existing.hasSameKey(as: cipher) else { throw MeetingRecordingCipher.Failure.invalidConfiguration }
        } else { self.encryptionCipher = cipher }
    }

    /// A missing Keychain item must not become a new key while recoverable ciphertext
    /// remains. Probe only bounded metadata and eight-byte headers in confined session roots.
    func hasEncryptedPersistenceData() throws -> Bool {
        if !self.encryptedSessionIDs.isEmpty { return true }
        guard self.fileSystem.manager.fileExists(atPath: self.rootDirectory.path) else { return false }
        let indexURL = self.rootDirectory.appendingPathComponent("index.json")
        if self.fileSystem.manager.fileExists(atPath: indexURL.path) {
            let indexBytes = try self.readEncryptionProbeFile(indexURL, maximumBytes: 8 * 1024 * 1024)
            let index = try self.decoder.decode(SessionIndex.self, from: indexBytes)
            if index.encryptedSessionIDs?.isEmpty == false { return true }
        }
        let entries = try self.boundedEncryptionProbeEntries(in: self.rootDirectory, maximumCount: 20_000)
        var inspected = entries.count
        for name in entries where UUID(uuidString: name) != nil {
            let directory = self.rootDirectory.appendingPathComponent(name, isDirectory: true)
            let attributes = try self.fileSystem.manager.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw MeetingRecordingCipher.Failure.invalidEnvelope
            }
            let files = try self.boundedEncryptionProbeEntries(in: directory, maximumCount: 20_000 - inspected)
            inspected += files.count
            for file in files {
                let url = directory.appendingPathComponent(file)
                let properties = try self.fileSystem.manager.attributesOfItem(atPath: url.path)
                if properties[.type] as? FileAttributeType == .typeDirectory { continue }
                let prefix = try self.readEncryptionProbeFile(url,
                    maximumBytes: MeetingRecordingCipher.envelopePrefixBytes, prefixOnly: true)
                if MeetingRecordingCipher.isEncryptedEnvelope(prefix) { return true }
            }
        }
        return false
    }

    private func boundedEncryptionProbeEntries(in directory: URL, maximumCount: Int) throws -> [String] {
        let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw MeetingRecordingCipher.Failure.invalidEnvelope }
        guard let stream = fdopendir(descriptor) else {
            Darwin.close(descriptor)
            throw MeetingRecordingCipher.Failure.invalidEnvelope
        }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw MeetingRecordingCipher.Failure.invalidEnvelope }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            guard names.count < maximumCount else { throw MeetingRecordingCipher.Failure.limitExceeded }
            names.append(name)
        }
    }

    private func readEncryptionProbeFile(_ url: URL, maximumBytes: Int, prefixOnly: Bool = false) throws -> Data {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw MeetingRecordingCipher.Failure.invalidEnvelope }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_size >= 0,
              prefixOnly || info.st_size <= maximumBytes else { throw MeetingRecordingCipher.Failure.invalidEnvelope }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var data = Data()
        while data.count < maximumBytes {
            let next = try handle.read(upToCount: min(64 * 1024, maximumBytes - data.count)) ?? Data()
            if next.isEmpty { break }
            data.append(next)
        }
        return data
    }

    func create(_ session: MeetingSession) throws {
        guard !self.tombstonedIDs.contains(session.id) else {
            throw MeetingSessionStoreError.sessionDeleted
        }
        try session.validateForPersistence()
        try self.validateEncryptionSelection(session)
        try self.prepareRootDirectory()
        let directory = self.sessionDirectoryURL(for: session.id)
        guard !self.fileSystem.manager.fileExists(atPath: directory.path) else {
            throw MeetingSessionStoreError.sessionAlreadyExists
        }
        try self.createPrivateDirectory(directory)
        try self.createPrivateDirectory(directory.appendingPathComponent("tracks", isDirectory: true))
        try self.writeSession(session)
        try self.addToIndex(session.id, encrypted: session.requiresEncryptedPersistence == true)
    }

    #if os(macOS)
    /// Publish the movie and its ordinary history manifest as one directory. The source
    /// remains recoverable on cancellation, a changed profile or an interrupted copy.
    func createScreenRecording(_ session: MeetingSession, movie: URL, isCurrent: @Sendable () -> Bool) throws {
        guard session.isScreenRecording == true, movie.isFileURL, isCurrent(),
              !self.tombstonedIDs.contains(session.id) else { throw CocoaError(.fileWriteNoPermission) }
        try session.validateForPersistence()
        try self.validateEncryptionSelection(session)
        try self.prepareRootDirectory()
        let manager = self.fileSystem.manager
        let destination = self.sessionDirectoryURL(for: session.id)
        guard !manager.fileExists(atPath: destination.path) else { throw MeetingSessionStoreError.sessionAlreadyExists }
        let staging = self.rootDirectory.appendingPathComponent(".screen-" + UUID().uuidString, isDirectory: true)
        let tracks = staging.appendingPathComponent("tracks", isDirectory: true)
        try self.createPrivateDirectory(staging)
        defer { try? manager.removeItem(at: staging) }
        try self.createPrivateDirectory(tracks)
        let target = tracks.appendingPathComponent("window.mov")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let before = try movie.resourceValues(forKeys: keys)
        guard before.isRegularFile == true, before.isSymbolicLink != true, let size = before.fileSize, size > 0
        else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        try manager.copyItem(at: movie, to: target)
        let copy = try target.resourceValues(forKeys: keys)
        guard copy.isRegularFile == true, copy.isSymbolicLink != true, copy.fileSize == size else { throw CocoaError(.fileReadCorruptFile) }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try self.atomicPrivateWrite(self.encoder.encode(session), to: staging.appendingPathComponent("session.json"))
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        try manager.moveItem(at: staging, to: destination)
        // Directory discovery is authoritative even if the optional index is unavailable.
        do { try self.addToIndex(session.id) } catch {
            DebugLogger.shared.warning("Screen recording saved without a catalog index update.", source: "MeetingSessionStore")
        }
    }
    #endif

    func save(_ unchecked: MeetingSession) throws {
        guard !self.tombstonedIDs.contains(unchecked.id) else {
            throw MeetingSessionStoreError.sessionDeleted
        }
        try unchecked.validateForPersistence()
        try self.validateEncryptionSelection(unchecked)
        let session = try self.keepingStoredAudio(unchecked)
        try self.prepareRootDirectory()
        let directory = self.sessionDirectoryURL(for: session.id)
        if !self.fileSystem.manager.fileExists(atPath: directory.path) {
            guard !Self.checksSavedAudio(session) || Self.isEmptyInterruptedCheckpoint(session) else {
                throw MeetingSessionStoreError.sessionDeleted
            }
            try self.createPrivateDirectory(directory)
            try self.createPrivateDirectory(directory.appendingPathComponent("tracks", isDirectory: true))
        }
        try self.writeSession(session)
        try self.addToIndex(session.id, encrypted: session.requiresEncryptedPersistence == true)
    }

    func load(id: MeetingSessionID) throws -> MeetingSession? {
        try self.load(id: id, takesOpenCaptures: false)
    }

    private func load(id: MeetingSessionID, takesOpenCaptures: Bool) throws -> MeetingSession? {
        guard !self.tombstonedIDs.contains(id) else { return nil }
        let url = self.sessionManifestURL(for: id)
        guard self.fileSystem.manager.fileExists(atPath: url.path) else { return nil }
        let session = try self.decodeSession(at: url)
        try Task.checkCancellation()
        let reconciled = try self.reconcileTrackManifests(in: session, takesOpenCaptures: takesOpenCaptures)
        try Task.checkCancellation()
        let timeline = self.migrateCanonicalTranscriptTimelineIfNeeded(reconciled)
        if timeline != session {
            try self.writeSession(timeline)
        }
        return self.migrateAutomaticTitle(in: timeline)
    }

    func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> (session: MeetingSession, directory: URL)? {
        guard let session = try self.load(id: id) else { return nil }
        guard expectedOwnership.matchesPersistedOwner(session.profileOwnership) else {
            throw CocoaError(.fileReadNoPermission)
        }
        // This actor owns one immutable root. No suspension can pair this metadata with
        // another profile's same-UUID directory, including a legacy ownerless guest.
        guard let directory = try self.existingSessionDirectory(for: id) else { return nil }
        return (session, directory)
    }

    func existingSessionDirectory(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws -> URL? {
        guard let session = try self.readListed(id: id) else { return nil }
        guard expectedOwnership.matchesPersistedOwner(session.profileOwnership) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try self.existingSessionDirectory(for: id)
    }

    /// Reading transcript/history never opens or hashes audio. Recovery and audio consumers
    /// keep using load(id:), which still reconciles and validates the requested recording.
    func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession? {
        try self.readTranscript(id: id)
    }

    /// No suspension between validating the latest manifest and updating its recovery state.
    func retryRetainedResult(_ retry: MeetingRetainedResultRetry) throws {
        if let updated = retry.applying(to: try self.readTranscript(id: retry.id)) { try self.save(updated) }
    }

    /// Reads and writes without a suspension, so no other save comes between them.
    func addLocationAddress(_ address: String, language: PichiInterfaceLanguage, to id: MeetingSessionID,
                            expectedOwnership: MeetingProfileOwnership?) throws -> MeetingSession? {
        guard var session = try self.readTranscript(id: id),
              expectedOwnership.map({ $0.matchesPersistedOwner(session.profileOwnership) }) ?? true,
              session.location?.addLaterAddress(address, for: language) == true else { return nil }
        try self.save(session)
        return session
    }

    func keepCompactAudio(_ copies: [MeetingAudioChunkID: MeetingAudioAsset], for id: MeetingSessionID,
                          expectedOwnership: MeetingProfileOwnership?) throws -> MeetingSession? {
        guard var session = try self.readTranscript(id: id), session.retention.audioDeletedAt == nil,
              expectedOwnership.map({ $0.matchesPersistedOwner(session.profileOwnership) }) ?? true else { return nil }
        if session.keepCompactAudio(copies) { try self.save(session) }
        return session
    }

    /// An edit can predate dismissal, so check even an offer which still looks unresolved.
    /// Live capture and processing checkpoints must stay independent of previous manifests.
    private static func checksSavedAudio(_ session: MeetingSession) -> Bool {
        guard session.savesAudio else { return false }
        switch session.state {
        case .completed, .interrupted, .failed: return true
        case .preparing, .recording, .recordingDegraded, .stopping, .processing: return false
        }
    }

    /// Capture can be interrupted before its first chunk. Only a missing manifest gets this exception.
    private static func isEmptyInterruptedCheckpoint(_ session: MeetingSession) -> Bool {
        session.state == .interrupted && session.recoveryResolvedAt == nil
            && session.retention.audioDeletedAt == nil && session.retention.meetingDeletedAt == nil
            && session.processingAttempts.isEmpty && session.transcriptSegments.isEmpty
            && session.audioTracks.allSatisfy { $0.chunks.isEmpty }
    }

    /// Check deletion even when the snapshot has no chunks or all its sound is AAC.
    private func keepingStoredAudio(_ session: MeetingSession) throws -> MeetingSession {
        guard Self.checksSavedAudio(session) else { return session }
        let url = self.sessionManifestURL(for: session.id)
        let directory = url.deletingLastPathComponent()
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
            // The first manifest can follow a finished writer. An old snapshot alone
            // cannot recreate a deleted session after the in-memory tombstone has gone.
            guard Self.isEmptyInterruptedCheckpoint(session) || self.hasStoredSound(session, in: directory) else {
                throw MeetingSessionStoreError.sessionDeleted
            }
            return session
        }
        guard self.confinedRegularAssetURL(relativePath: "session.json", sessionDirectory: directory) != nil else {
            throw CocoaError(.fileReadNoPermission)
        }
        let needsCopies = session.audioTracks.contains { track in
            track.chunks.contains { $0.captureAnalysisAsset?.encoding == .linearPCMFloat32CAFV1 && $0.captureAnalysisAsset?.presence == .ready }
        }
        let current = needsCopies ? try self.cachedMetadata(id: session.id, at: url) ?? self.decodeSession(at: url) : nil
        guard let fields = try current.map(RecoveryFields.init) ?? self.readRecoveryFields(id: session.id, forHistory: false),
              (session.profileOwnership ?? .guest).matchesPersistedOwner(fields.profileOwnership) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        var kept = session
        if session.state == .failed || session.state == .interrupted {
            // Retry appends an attempt. An edit from before it cannot dismiss or reopen the new offer.
            let previous = fields.processingAttempts.last?.id
            if previous == session.processingAttempts.last?.id {
                kept.recoveryResolvedAt = fields.recoveryResolvedAt ?? session.recoveryResolvedAt
            } else if let previous, !session.processingAttempts.contains(where: { $0.id == previous }) {
                throw POSIXError(.ESTALE)
            }
        }
        if let deleted = fields.retention.audioDeletedAt ?? session.retention.audioDeletedAt {
            kept.retention.audioDeletedAt = deleted
            for index in kept.audioTracks.indices { kept.audioTracks[index].chunks = [] }
            return kept
        }
        guard let current else { return kept }
        for index in kept.audioTracks.indices {
            let track = kept.audioTracks[index]
            guard track.chunks.contains(where: { $0.captureAnalysisAsset?.presence == .ready }),
                  let saved = current.audioTracks.first(where: { $0.id == track.id && $0.kind == track.kind }) else { continue }
            let copies = Dictionary(uniqueKeysWithValues: saved.chunks.compactMap { chunk in
                chunk.compactAudio.map { (chunk.id, $0) }
            })
            guard !copies.isEmpty else { continue }
            for (position, chunk) in track.chunks.enumerated() {
                guard chunk.captureAnalysisAsset?.encoding == .linearPCMFloat32CAFV1, let copy = copies[chunk.id],
                      let replacement = chunk.replacingCapture(with: copy),
                      let file = self.confinedRegularAssetURL(relativePath: copy.relativeFilePath, sessionDirectory: directory),
                      FileSignature(of: file)?.size == copy.byteCount else { continue }
                kept.audioTracks[index].chunks[position] = replacement
            }
        }
        return kept
    }

    /// A save without a preceding create must be backed by the files it names. Only this
    /// first write verifies bytes. Later edits use the persisted recording identity.
    private func hasStoredSound(_ session: MeetingSession, in directory: URL) -> Bool {
        guard session.retention.audioDeletedAt == nil, session.hasFinalizedAudio else { return false }
        for track in session.audioTracks {
            for chunk in track.chunks where chunk.finalizationState == .finalized {
                guard chunk.storedRelativeFilePath.hasPrefix("tracks/") else { return false }
                if let copy = chunk.compactAudio {
                    guard self.assetMatchesDisk(copy, sessionDirectory: directory) else { return false }
                } else if let capture = chunk.captureAnalysisAsset {
                    guard capture.role == .captureAnalysis, capture.presence == .ready,
                          capture.encoding.isCapture, capture.validationIssues().isEmpty,
                          capture.relativeFilePath == chunk.relativeFilePath, capture.byteCount == chunk.byteCount,
                          capture.sha256 == chunk.sha256 else { return false }
                    if capture.encoding == .aacLCRecordingV1 {
                        guard capture.relativeFilePath == MeetingRecordingStreamSink.relativePath,
                              capture.recordingTrack == MeetingRecordingStream.Source(track.kind).number,
                              let start = capture.startFrame, let count = capture.frameCount,
                              count > 0, start <= Int64.max - count else { return false }
                    }
                    guard self.assetMatchesDisk(capture, sessionDirectory: directory) else { return false }
                } else {
                    guard let file = self.confinedRegularAssetURL(relativePath: chunk.relativeFilePath, sessionDirectory: directory),
                          FileSignature(of: file)?.size == chunk.byteCount,
                          self.sha256(of: file) == chunk.sha256 else { return false }
                }
            }
        }
        return true
    }

    private func readTranscript(id: MeetingSessionID, forListing: Bool = false) throws -> MeetingSession? {
        guard !self.tombstonedIDs.contains(id) else { return nil }
        let url = self.sessionManifestURL(for: id)
        guard self.fileSystem.manager.fileExists(atPath: url.path) else { return nil }
        let session = try self.decodeSession(at: url, forListing: forListing)
        try Task.checkCancellation()
        if session.needsTranscript { return session }
        let timeline = self.migrateCanonicalTranscriptTimelineIfNeeded(session)
        if timeline != session {
            try Task.checkCancellation()
            try self.writeSession(timeline)
        }
        return self.migrateAutomaticTitle(in: timeline)
    }

    /// A list row retains the tracks and recovery fields. Never pass it off as a transcript or write it back.
    private func cachedMetadata(id: MeetingSessionID, at url: URL) -> MeetingSession? {
        guard !self.tombstonedIDs.contains(id), self.parsedSessions[id] != nil || self.listedSessions[id] != nil,
              let file = FileSignature(of: url), !self.requiresEncryption(for: id) else { return nil }
        if let parsed = self.parsedSessions[id], parsed.file == file { return parsed.session }
        if let listed = self.listedSessions[id], listed.file == file { return listed.session }
        return nil
    }

    /// The same read for a list or an owner check, which need no transcript. Whole where they are all kept.
    private func readListed(id: MeetingSessionID) throws -> MeetingSession? {
        guard !self.keepsTranscripts else { return try self.readTranscript(id: id) }
        guard !self.tombstonedIDs.contains(id) else { return nil }
        let url = self.sessionManifestURL(for: id)
        // Taken before reading, as in `decodeSession`.
        let signature = FileSignature(of: url)
        if let signature, let listed = self.listedSessions[id], listed.file == signature, !self.requiresEncryption(for: id) {
            return listed.session
        }
        self.listedSessions[id] = nil
        // A different row must not evict the open transcript before its own
        // turn in the catalog. Release this row's segments as soon as possible.
        let open = self.parsedSessions
        defer { self.parsedSessions = open }
        guard let session = try self.readTranscript(id: id, forListing: true)?.listed else { return nil }
        // A migration may have written the file just now; then it is parsed once more.
        if session.requiresEncryptedPersistence != true, let signature, signature == FileSignature(of: url) {
            self.listedSessions[id] = (signature, session)
        }
        return session
    }

    /// The actor serializes this one-record migration with renames and other manifest writes.
    /// Read paths retain their existing no-audio contract and use the same encrypted writer.
    private func migrateAutomaticTitle(in session: MeetingSession) -> MeetingSession {
        // A raw read may precede the facade's ownership filter. Never rename another
        // profile's shadowed manifest merely because it exists in this physical root.
        guard self.automaticTitleOwnership.matchesPersistedOwner(session.profileOwnership) else { return session }
        if session.automaticTitle != nil {
            let validated = MeetingAutomaticNaming.validatingMetadata(in: session)
            guard validated.automaticTitle == session.automaticTitle else { return validated }
            // A supported old artifact can still need its content-language backfill.
            // Existing frozen languages and future versions are no-ops in the helper.
        }
        let named = MeetingAutomaticNaming.applying(to: session)
        guard named.automaticTitle != session.automaticTitle, !Task.isCancelled else { return session }
        do {
            try MeetingSavedSummary.migrateLegacySummaries(in: self.sessionDirectoryURL(for: session.id), for: session)
            try self.writeSession(named)
            return named
        } catch {
            // A cosmetic title upgrade must not remove otherwise readable history.
            DebugLogger.shared.warning("Could not update automatic meeting title: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                source: "MeetingSessionStore")
            return session
        }
    }

    /// For an owner check. The transcript is there only where they are all kept.
    func loadListed(id: MeetingSessionID) async throws -> MeetingSession? {
        try self.readListed(id: id)
    }

    func loadHistory() async throws -> [MeetingSession] {
        try self.loadCatalog { try self.readTranscript(id: $0) }
    }

    func loadRecentHistory(limit: Int) async throws -> [MeetingSession] {
        try self.recentHistory(limit: limit, excluding: [], onlyLargeCatalogs: true)
    }

    func existingCatalogDirectories() throws -> Set<MeetingSessionID> {
        try self.prepareRootDirectory()
        return Set(try self.discoverSessionIDs())
    }

    /// Like the full list, use the union of the index and the directories. The index is
    /// in insertion order. File dates change on rename, so only a recording's own time counts.
    func recentHistory(limit: Int, excluding hidden: Set<MeetingSessionID>, onlyLargeCatalogs: Bool = false) throws -> [MeetingSession] {
        guard limit > 0 else { return [] }
        let ids = try self.catalogIDs()
        defer { self.recoveredStarts.removeAll() }
        guard !onlyLargeCatalogs || ids.count > limit else { return [] }
        var order: [(id: MeetingSessionID, start: Date)] = []
        order.reserveCapacity(ids.count)
        for id in ids where !hidden.contains(id) && !self.tombstonedIDs.contains(id) {
            try Task.checkCancellation()
            let start: Date?
            let cached = self.listedSessions[id].map { (file: $0.file, start: $0.session.startedAt) } ?? self.recoveredStarts[id]
            if let cached, cached.file == FileSignature(of: self.sessionManifestURL(for: id)), !self.requiresEncryption(for: id) {
                start = cached.start
            } else {
                // A failure only suppresses this preview row. The full catalog still owns errors.
                start = try? self.readRecoveryFields(id: id, forHistory: true)?.startedAt
            }
            if let start { order.append((id, start)) }
        }
        order.sort {
            $0.start == $1.start ? $0.id.uuidString < $1.id.uuidString : $0.start > $1.start
        }

        // No suspension between checking order and reading the first screen. If a file
        // changed in another process, leave the result to the authoritative full read.
        var rows: [MeetingSession] = []
        for item in order {
            try Task.checkCancellation()
            guard let row = try? autoreleasepool(invoking: { try self.readListed(id: item.id)?.listed }),
                  self.automaticTitleOwnership.matchesPersistedOwner(row.profileOwnership) else { continue }
            guard row.startedAt == item.start else { return [] }
            rows.append(row)
            if rows.count == limit { break }
        }
        try Task.checkCancellation()
        return rows
    }

    func loadHistoryList() async throws -> [MeetingSession] {
        try await self.prepareListedSessions()
        return try self.loadCatalog { try self.readListed(id: $0)?.listed }
    }

    func loadHistoryForMaintenance() async throws -> [MeetingSession] {
        try await self.prepareListedSessions()
        return try self.loadCatalog { try self.readListed(id: $0) }
    }

    /// Maintenance can be first on a cold launch. Yield between small groups instead
    /// of keeping a tap, a capture write or the visible first page behind every transcript.
    /// Recheck membership, signatures and encryption in the ordinary final catalog pass.
    private func prepareListedSessions() async throws {
        guard !self.keepsTranscripts, !self.filledList else { return }
        let ids = try self.catalogIDs()
        guard ids.count > 16 else {
            self.filledList = true
            self.recoveredStarts.removeAll()
            return
        }
        for offset in stride(from: 0, to: ids.count, by: 4) {
            try Task.checkCancellation()
            await Task.yield()
            try Task.checkCancellation()
            for id in ids[offset..<min(offset + 4, ids.count)] where self.listedSessions[id] == nil {
                try Task.checkCancellation()
                guard !self.requiresEncryption(for: id) else { continue }
                _ = try? autoreleasepool(invoking: { try self.readListed(id: id) })
            }
        }
        self.filledList = true
        self.recoveredStarts.removeAll()
    }

    func loadAll() throws -> [MeetingSession] {
        try self.loadCatalog { try self.load(id: $0) }
    }

    private func loadCatalog(_ read: (MeetingSessionID) throws -> MeetingSession?) throws -> [MeetingSession] {
        let allIDs = try self.catalogIDs()

        var sessions: [MeetingSession] = []
        var hadReadFailure = false
        sessions.reserveCapacity(allIDs.count)
        // Reading them all must not leave the last one here instead of the meeting somebody has open.
        let readLast = self.parsedSessions
        defer { if !self.keepsTranscripts { self.parsedSessions = readLast } }
        for id in allIDs {
            try Task.checkCancellation()
            do {
                if let session = try autoreleasepool(invoking: { try read(id) }) { sessions.append(session) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                hadReadFailure = true
                DebugLogger.shared.error(
                    "Failed to load meeting session \(id): errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                    source: "MeetingSessionStore"
                )
            }
        }
        try Task.checkCancellation()
        // Missing indexed files are ordinary stale membership, but unreadable manifests
        // must not replace the window's last snapshot with a successful empty history.
        guard !sessions.isEmpty || !hadReadFailure else {
            throw MeetingSessionStoreError.historyUnavailable
        }
        return sessions.sorted(by: MeetingSession.historyPrecedes)
    }

    private func catalogIDs() throws -> [MeetingSessionID] {
        try Task.checkCancellation()
        try self.prepareRootDirectory()
        let indexedIDs = (try? self.readIndex().sessionIDs) ?? []
        let discoveredIDs = try self.discoverSessionIDs()
        return Array(Set(indexedIDs).union(discoveredIDs))
    }

    func loadRecoverable() throws -> [MeetingSession] {
        // Completed history must not make startup hash the whole audio library, or even parse its
        // transcripts. Only the recordings that may actually be resumed are loaded and reconciled.
        var recovered: [MeetingSession] = []
        for id in try self.recoveryCandidateIDs() {
            try Task.checkCancellation()
            do {
                // Recovery runs before anything records, so a file still open belongs to a process that was killed.
                if let session = try self.load(id: id, takesOpenCaptures: true), Self.isRecoverable(session) {
                    recovered.append(session)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                DebugLogger.shared.warning(
                    "Could not inspect interrupted meeting \(id): errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                    source: "MeetingSessionStore"
                )
            }
        }
        try Task.checkCancellation()
        return recovered.sorted { $0.startedAt > $1.startedAt }
    }

    /// The same files, key and ownership checks as a full read, decoding only what decides recovery.
    private func recoveryCandidateIDs() throws -> [MeetingSessionID] {
        var candidates: [MeetingSessionID] = []
        var hadRecord = false
        var hadReadFailure = false
        self.recoveredStarts.removeAll(keepingCapacity: true)
        for id in try self.catalogIDs() {
            try Task.checkCancellation()
            do {
                let file = FileSignature(of: self.sessionManifestURL(for: id))
                guard let fields = try self.readRecoveryFields(id: id, forHistory: true) else { continue }
                if let file, fields.requiresEncryptedPersistence != true {
                    self.recoveredStarts[id] = (file, fields.startedAt)
                }
                hadRecord = true
                if Self.needsRecoveryInspection(fields) { candidates.append(id) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                hadReadFailure = true
                DebugLogger.shared.error(
                    "Failed to load meeting session \(id): errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                    source: "MeetingSessionStore"
                )
            }
        }
        try Task.checkCancellation()
        guard hadRecord || !hadReadFailure else { throw MeetingSessionStoreError.historyUnavailable }
        return candidates
    }

    private func readRecoveryFields(id: MeetingSessionID, forHistory: Bool) throws -> RecoveryFields? {
        guard !self.tombstonedIDs.contains(id) else { return nil }
        let url = self.sessionManifestURL(for: id)
        guard self.fileSystem.manager.fileExists(atPath: url.path) else { return nil }
        if let cached = self.cachedMetadata(id: id, at: url) { return RecoveryFields(cached) }
        let manifest = try self.manifestData(at: url, id: id)
        var data = manifest.data
        #if canImport(yyjson)
        if forHistory, !manifest.isEnvelope, let compact = try MeetingRecoveryManifest.removingScannedSegments(data) {
            data = compact
        }
        #endif
        let fields = try self.decoder.decode(RecoveryFields.self, from: data)
        guard fields.schemaVersion > 0, fields.schemaVersion <= MeetingSession.currentSchemaVersion else {
            throw MeetingModelValidationError.unsupportedSchema(fields.schemaVersion)
        }
        try self.checkRecord(fields, at: id, isEnvelope: manifest.isEnvelope)
        return fields
    }

    /// What a record says about itself that recovery and the ownership checks look at.
    private nonisolated struct RecoveryFields: Decodable {
        nonisolated struct Failure: Decodable { var recoverable: Bool }
        nonisolated struct Attempt: Decodable { var id: UUID }

        var schemaVersion: Int
        var id: MeetingSessionID
        var profileOwnership: MeetingProfileOwnership?
        var audioStorageMode: MeetingAudioStorageMode?
        var requiresEncryptedPersistence: Bool?
        var state: MeetingSessionState
        var startedAt: Date
        var endedAt: Date?
        var recoveryResolvedAt: Date?
        var retention: MeetingRetentionState
        var failures: [Failure]
        var processingAttempts: [Attempt]

        init(_ session: MeetingSession) {
            self.schemaVersion = session.schemaVersion
            self.id = session.id
            self.profileOwnership = session.profileOwnership
            self.audioStorageMode = session.audioStorageMode
            self.requiresEncryptedPersistence = session.requiresEncryptedPersistence
            self.state = session.state
            self.startedAt = session.startedAt
            self.endedAt = session.endedAt
            self.recoveryResolvedAt = session.recoveryResolvedAt
            self.retention = session.retention
            self.failures = session.failures.map { Failure(recoverable: $0.recoverable) }
            self.processingAttempts = session.processingAttempts.map { Attempt(id: $0.id) }
        }
    }

    private static func needsRecoveryInspection(_ record: RecoveryFields) -> Bool {
        guard record.recoveryResolvedAt == nil, record.retention.audioDeletedAt == nil else { return false }
        switch record.state {
        case .preparing, .recording, .recordingDegraded, .stopping, .processing, .interrupted:
            return true
        case .failed:
            // A track manifest can contain finalized audio missing from session.json after a crash.
            return record.failures.last?.recoverable == true && record.endedAt != nil
        case .completed:
            return false
        }
    }

    private static func isRecoverable(_ session: MeetingSession) -> Bool {
        guard self.needsRecoveryInspection(RecoveryFields(session)) else { return false }
        guard session.state == .failed else { return true }
        return session.audioTracks.contains { track in
            track.chunks.contains { $0.finalizationState == .finalized && $0.byteCount > 0 }
        }
    }

    func sessionDirectory(for id: MeetingSessionID) throws -> URL {
        guard !self.tombstonedIDs.contains(id) else {
            throw MeetingSessionStoreError.sessionDeleted
        }
        try self.prepareRootDirectory()
        let directory = self.sessionDirectoryURL(for: id)
        if !self.fileSystem.manager.fileExists(atPath: directory.path) {
            try self.createPrivateDirectory(directory)
            try self.createPrivateDirectory(directory.appendingPathComponent("tracks", isDirectory: true))
        }
        return directory
    }

    func existingSessionDirectory(for id: MeetingSessionID) throws -> URL? {
        let directory = self.sessionDirectoryURL(for: id)
        return self.fileSystem.manager.fileExists(atPath: directory.path) ? directory : nil
    }

    func delete(id: MeetingSessionID) throws {
        self.tombstonedIDs.insert(id)
        self.recoveredStarts[id] = nil
        self.parsedSessions[id] = nil
        self.listedSessions[id] = nil
        let directory = self.sessionDirectoryURL(for: id)
        if self.fileSystem.manager.fileExists(atPath: directory.path) {
            try self.fileSystem.manager.removeItem(at: directory)
        }
        try self.removeFromIndex(id)
    }

    /// Validation and removal execute in one actor turn with no suspension, so an
    /// admitted save cannot overwrite the source between comparison and deletion.
    func delete(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership,
                validating: @Sendable (MeetingSession) throws -> Void) async throws {
        try Task.checkCancellation()
        if let session = try self.load(id: id) {
            guard expectedOwnership.matchesPersistedOwner(session.profileOwnership) else { throw CocoaError(.fileWriteNoPermission) }
            try validating(session)
        }
        try self.delete(id: id)
    }

    func deleteAudioFiles(for id: MeetingSessionID) throws {
        let directory = self.sessionDirectoryURL(for: id)
        let tracksURL = directory.appendingPathComponent("tracks", isDirectory: true)
        let manager = self.fileSystem.manager
        if manager.fileExists(atPath: tracksURL.path) {
            // Audio retention runs automatically. An independently retained window recording needs
            // its own explicit confirmation, including when a crash left just one of the two files.
            guard try manager.attributesOfItem(atPath: tracksURL.path)[.type] as? FileAttributeType == .typeDirectory
            else { throw CocoaError(.fileWriteNoPermission) }
            let entries = try manager.contentsOfDirectory(atPath: tracksURL.path)
            let audio = entries.filter { $0 != "window.mov" && $0 != "window.json" }
            if audio.count == entries.count {
                try manager.removeItem(at: tracksURL)
            } else {
                for name in audio { try manager.removeItem(at: tracksURL.appendingPathComponent(name)) }
            }
        }
        let checkpointURL = directory.appendingPathComponent("checkpoint.json", isDirectory: false)
        if self.fileSystem.manager.fileExists(atPath: checkpointURL.path) {
            try self.fileSystem.manager.removeItem(at: checkpointURL)
        }
        try MeetingRetainedProcessingCheckpoint.remove(in: directory)
    }

    func deleteAudioFiles(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws {
        if let session = try self.readTranscript(id: id) {
            guard expectedOwnership.matchesPersistedOwner(session.profileOwnership) else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        try self.deleteAudioFiles(for: id)
    }

    private func requiresEncryption(for id: MeetingSessionID) -> Bool {
        if self.encryptedSessionIDs.contains(id) { return true }
        if let index = try? self.readIndex(), index.encryptedSessionIDs?.contains(id) == true {
            self.encryptedSessionIDs.insert(id)
            return true
        }
        return false
    }

    private func validateEncryptionSelection(_ session: MeetingSession) throws {
        let encrypted = session.requiresEncryptedPersistence == true
        guard encrypted || !self.requiresEncryption(for: session.id) else {
            throw MeetingRecordingCipher.Failure.invalidConfiguration
        }
        if encrypted {
            guard let cipher = self.encryptionCipher else { throw MeetingRecordingCipher.Failure.unavailableKey }
            guard session.audioStorageMode == .memoryOnly,
                  session.profileOwnership?.profileID == cipher.profileID else {
                throw MeetingRecordingCipher.Failure.invalidConfiguration
            }
        }
    }

    private func writeSession(_ session: MeetingSession) throws {
        try self.validateEncryptionSelection(session)
        let encrypted = session.requiresEncryptedPersistence == true
        var data = try self.encoder.encode(session)
        if encrypted {
            guard let cipher = self.encryptionCipher else { throw MeetingRecordingCipher.Failure.unavailableKey }
            data = try cipher.seal(data, sessionID: session.id, artifactKind: .sessionManifest,
                maximumPlaintextBytes: MeetingRecordingCipher.maximumManifestBytes)
        }
        // Ciphertext is complete before Foundation can create an atomic temporary file.
        self.parsedSessions[session.id] = nil
        self.recoveredStarts[session.id] = nil
        self.listedSessions[session.id] = nil
        try self.atomicPrivateWrite(data, to: self.sessionManifestURL(for: session.id))
        if encrypted { self.encryptedSessionIDs.insert(session.id) }
    }

    private func decodeSession(at url: URL, forListing: Bool = false) throws -> MeetingSession {
        guard let id = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent) else {
            throw MeetingRecordingCipher.Failure.invalidConfiguration
        }
        // Taken before reading, so a file replaced meanwhile is parsed again next time.
        let signature = FileSignature(of: url)
        let knownEncrypted = self.requiresEncryption(for: id)
        if !knownEncrypted, let signature, let parsed = self.parsedSessions[id], parsed.file == signature {
            return parsed.session
        }
        self.parsedSessions[id] = nil
        #if DEBUG
        self.parsedFilesForTesting.append(id.uuidString)
        #endif
        let (data, isEnvelope) = try self.manifestData(at: url, id: id)
        var listing: MeetingSession?
        #if canImport(yyjson)
        if forListing, !isEnvelope, !knownEncrypted {
            listing = try MeetingHistoryManifest.decode(data, with: self.decoder)
            try Task.checkCancellation()
        }
        #endif
        let session = try listing ?? self.decoder.decode(MeetingSession.self, from: data)
        try session.validateForPersistence()
        try self.checkRecord(RecoveryFields(session), at: id, isEnvelope: isEnvelope)
        // Only a fully validated digest leaves this path. Neither cache a second
        // open transcript nor let a listing feed a migration or manifest write.
        if listing != nil {
            try Task.checkCancellation()
            guard self.automaticTitleOwnership.matchesPersistedOwner(session.profileOwnership) else { return session.listed }
            return MeetingAutomaticNaming.validatingMetadata(in: session).listed
        }
        if !self.keepsTranscripts { self.parsedSessions = [:] }
        if !isEnvelope, let signature { self.parsedSessions[id] = (signature, session) }
        return session
    }

    /// The bytes of one record, opened with the profile key when it is encrypted.
    private func manifestData(at url: URL, id: MeetingSessionID) throws -> (data: Data, isEnvelope: Bool) {
        let knownEncrypted = self.requiresEncryption(for: id)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let prefix = try file.read(upToCount: MeetingRecordingCipher.envelopePrefixBytes) ?? Data()
        let isEnvelope = MeetingRecordingCipher.isEncryptedEnvelope(prefix)
        let data: Data
        if isEnvelope || knownEncrypted {
            guard isEnvelope else { throw MeetingRecordingCipher.Failure.invalidEnvelope }
            guard let cipher = self.encryptionCipher else { throw MeetingRecordingCipher.Failure.unavailableKey }
            let maximum = MeetingRecordingCipher.maximumManifestBytes + MeetingRecordingCipher.envelopeOverhead
            var envelope = prefix
            while envelope.count <= maximum {
                let next = try file.read(upToCount: min(64 * 1024, maximum + 1 - envelope.count)) ?? Data()
                if next.isEmpty { break }
                envelope.append(next)
            }
            guard envelope.count <= maximum else { throw MeetingRecordingCipher.Failure.limitExceeded }
            data = try cipher.open(envelope, sessionID: id, artifactKind: .sessionManifest,
                maximumPlaintextBytes: MeetingRecordingCipher.maximumManifestBytes)
        } else {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        }
        return (data, isEnvelope)
    }

    private func checkRecord(_ record: RecoveryFields, at id: MeetingSessionID, isEnvelope: Bool) throws {
        guard record.id == id else { throw MeetingRecordingCipher.Failure.invalidConfiguration }
        if isEnvelope {
            guard record.requiresEncryptedPersistence == true,
                  record.audioStorageMode == .memoryOnly,
                  record.profileOwnership?.profileID == self.encryptionCipher?.profileID else {
                throw MeetingRecordingCipher.Failure.invalidConfiguration
            }
            self.encryptedSessionIDs.insert(id)
        } else if record.requiresEncryptedPersistence == true {
            throw MeetingRecordingCipher.Failure.invalidEnvelope
        }
    }

    /// Canonical sessions published before the explicit timeline-domain marker stored product
    /// segment/gap times in absolute host presentation seconds. The immutable sidecar remains in
    /// analysis time and carries the verified presentation origin, so migrate only `session.json`
    /// once and never rewrite the sidecar it references.
    private func migrateCanonicalTranscriptTimelineIfNeeded(
        _ inputSession: MeetingSession
    ) -> MeetingSession {
        guard inputSession.transcriptTimeDomain == nil,
              let reference = inputSession.resultSidecarReference,
              let attempt = inputSession.processingAttempts.last(where: {
                  $0.backendID != nil
                      && MeetingResultSidecarStore.fileName(for: $0.id) == reference.fileName
              }),
              let backendID = attempt.backendID.map({ MeetingBackendID(rawValue: $0) })
        else { return inputSession }

        let directory = self.sessionDirectoryURL(for: inputSession.id)
        let verifiedOrigin: TimeInterval?
        do {
            let sidecar = try MeetingResultSidecarStore(sessionDirectory: directory).read(
                expectedAttemptID: attempt.id,
                expectedBackendID: backendID,
                reference: reference
            )
            verifiedOrigin = sidecar.analysisManifest.presentationOriginSeconds
        } catch {
            verifiedOrigin = nil
            DebugLogger.shared.warning(
                "Could not verify canonical transcript sidecar while migrating timeline for "
                    + "\(inputSession.id): errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                source: "MeetingSessionStore"
            )
        }

        let origin = verifiedOrigin ?? inputSession.timebase.firstPresentationTime?.seconds
        guard let origin,
              let migrated = Self.migratingCanonicalTimelineToMeetingRelative(
                  inputSession,
                  presentationOriginSeconds: origin
              )
        else {
            DebugLogger.shared.warning(
                "Canonical transcript timeline for \(inputSession.id) could not be migrated safely.",
                source: "MeetingSessionStore"
            )
            return inputSession
        }
        DebugLogger.shared.info(
            "Migrated canonical transcript timeline to meeting-relative seconds for \(inputSession.id).",
            source: "MeetingSessionStore"
        )
        return migrated
    }

    /// Pure migration seam used by load-time recovery and tests. A negative result beyond the
    /// rounding tolerance means the supplied origin does not describe this transcript, so refuse
    /// the whole migration instead of partially shifting or guessing.
    nonisolated static func migratingCanonicalTimelineToMeetingRelative(
        _ inputSession: MeetingSession,
        presentationOriginSeconds origin: TimeInterval
    ) -> MeetingSession? {
        guard inputSession.transcriptTimeDomain == nil, origin.isFinite, origin >= 0 else {
            return nil
        }
        let tolerance = MeetingAnalysisManifestSchema.mappingToleranceSeconds
        var migrated = inputSession

        for index in migrated.transcriptSegments.indices {
            let start = migrated.transcriptSegments[index].start.seconds - origin
            let end = migrated.transcriptSegments[index].end.seconds - origin
            guard start.isFinite, end.isFinite,
                  start >= -tolerance,
                  end + tolerance >= start,
                  let shiftedStart = Self.mediaTime(
                      seconds: max(0, start),
                      timescale: migrated.transcriptSegments[index].start.timescale
                  ),
                  let shiftedEnd = Self.mediaTime(
                      seconds: max(max(0, start), end),
                      timescale: migrated.transcriptSegments[index].end.timescale
                  )
            else { return nil }
            migrated.transcriptSegments[index].start = shiftedStart
            migrated.transcriptSegments[index].end = shiftedEnd
        }

        if var gaps = migrated.transcriptCoverageGaps {
            for index in gaps.indices {
                let start = gaps[index].start - origin
                let end = gaps[index].end - origin
                guard start.isFinite, end.isFinite,
                      start >= -tolerance,
                      end + tolerance >= start
                else { return nil }
                gaps[index].start = max(0, start)
                gaps[index].end = max(gaps[index].start, end)
            }
            migrated.transcriptCoverageGaps = gaps
        }

        migrated.transcriptTimeDomain = .meetingRelative
        return migrated
    }

    private nonisolated static func mediaTime(
        seconds: TimeInterval,
        timescale: Int32
    ) -> MeetingMediaTime? {
        guard seconds.isFinite, seconds >= 0, timescale > 0 else { return nil }
        let scaled = seconds * Double(timescale)
        guard scaled.isFinite,
              scaled >= Double(Int64.min),
              scaled <= Double(Int64.max)
        else { return nil }
        return MeetingMediaTime(value: Int64(scaled.rounded()), timescale: timescale)
    }

    private func reconcileTrackManifests(in inputSession: MeetingSession, takesOpenCaptures: Bool) throws -> MeetingSession {
        var session = inputSession
        if session.isScreenRecording == true { return session }

        // Audio was already deleted: never re-import a leftover tracks/ manifest from the crash
        // window between the cleared save and file removal — audioDeletedAt is authoritative.
        guard session.retention.audioDeletedAt == nil else {
            for index in session.audioTracks.indices where !session.audioTracks[index].chunks.isEmpty {
                session.audioTracks[index].chunks = []
            }
            try session.validateForPersistence()
            return session
        }

        let expectedKinds: Set<MeetingAudioTrackKind> = session.mode.capturesComputerAudio
            ? [.applicationAudio, .microphone]
            : [.microphone]
        let sessionDirectory = self.sessionDirectoryURL(for: session.id)
        if takesOpenCaptures {
            MeetingSoundFile.removeLeftovers(in: sessionDirectory)
            do { try MeetingRecordingStream.recover(sessionDirectory: sessionDirectory) }
            catch {
                DebugLogger.shared.warning("An interrupted recording file was left as it is: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))", source: "MeetingSessionStore")
            }
        }

        // A cached playback index can see packets beyond a failed checksum. Verify once per
        // load, only when a mark or a partial capture needs a new digest.
        lazy var verifiedRecording = Result {
            try MeetingRecordingReader.verifiedPrefix(of: MeetingRecordingStream.url(in: sessionDirectory))
        }
        for kind in expectedKinds {
            let manifestURL = sessionDirectory
                .appendingPathComponent("tracks", isDirectory: true)
                .appendingPathComponent(kind.rawValue, isDirectory: true)
                .appendingPathComponent("track.json", isDirectory: false)
            let header = (try? Data(contentsOf: manifestURL, options: .mappedIfSafe)).flatMap {
                try? self.decoder.decode(MeetingAudioTrack.self, from: $0)
            }
            var recoveredTrack: MeetingAudioTrack?
            if header == nil, !session.audioTracks.contains(where: { $0.kind == kind }) {
                let capsules = self.recoveryCapsules(in: sessionDirectory, trackID: nil, kind: kind)
                let identities = Set(capsules.map(\.trackID))
                if identities.count == 1, let capsule = capsules.first {
                    recoveredTrack = .init(id: capsule.trackID, kind: kind, sourceIdentifier: "recovered-capture",
                        sourceDisplayName: kind == .microphone ? AppLocalization.text("Microphone") : AppLocalization.text("System audio"),
                        format: nil, timebase: session.timebase, health: .waiting, chunks: [])
                }
            }
            guard var track = header ?? session.audioTracks.first(where: { $0.kind == kind }) ?? recoveredTrack, track.kind == kind else { continue }
            if let original = session.audioTracks.first(where: { $0.kind == kind }), original.id != track.id { continue }
            let ledger = MeetingAudioChunkLedgerStore(sessionDirectory: sessionDirectory)
            var byID = Dictionary(track.chunks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for chunk in session.audioTracks.first(where: { $0.id == track.id })?.chunks ?? [] where byID[chunk.id] == nil {
                byID[chunk.id] = chunk
            }
            // The per-chunk journal survives a missing or stale index. Capture partials remain
            // owned recovery inputs until independently verified, never deleted as index debris.
            for chunk in (try? ledger.readCaptures(trackID: track.id, kind: kind)) ?? [] { byID[chunk.id] = chunk }
            for capsule in self.recoveryCapsules(in: sessionDirectory, trackID: track.id, kind: kind) {
                let chunk = capsule.chunk
                if byID[chunk.id]?.finalizationState != .finalized { byID[chunk.id] = chunk }
                var eras = track.captureEras ?? []
                for era in capsule.captureEras ?? [] where !eras.contains(where: { $0.startSeconds == era.startSeconds }) { eras.append(era) }
                if !eras.isEmpty { track.captureEras = eras.sorted { $0.startSeconds < $1.startSeconds } }
            }
            track.health.droppedSampleCount = max(track.health.droppedSampleCount,
                                                  session.audioTracks.first { $0.id == track.id }?.health.droppedSampleCount ?? 0)
            // Sound that was captured and never reached the disk before the process ended.
            var lacksSound = false
            func noteLoss() {
                guard takesOpenCaptures, !lacksSound else { return }
                lacksSound = true
                // Saved before the shorter chunk replaces the only record of what was captured.
                guard var header, header.health.droppedSampleCount == 0 else { return }
                header.health.droppedSampleCount = 1
                do {
                    try self.encoder.encode(header).write(to: manifestURL, options: .atomic)
                    try self.fileSystem.manager.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: manifestURL.path)
                } catch {
                    DebugLogger.shared.warning("Lost sound was noted only in the recording's list entry: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))", source: "MeetingSessionStore")
                }
            }
            if takesOpenCaptures {
                var sequences = Set(byID.values.map(\.sequence))
                let usesHostClock = session.timebase.recordingTimePolicy == .hostMonotonicV1
                let open = ((try? MeetingRecordingReader.openParts(in: sessionDirectory, kind: kind, except: Set(byID.keys), usesHostClock: usesHostClock, noteLoss: noteLoss)) ?? [])
                    + ((try? MeetingAudioFilePCMChunkSink.readOpenCaptures(in: sessionDirectory, kind: kind, except: Set(byID.keys), usesHostClock: usesHostClock)) ?? [])
                for chunk in open where sequences.insert(chunk.sequence).inserted {
                    byID[chunk.id] = chunk
                }
            }
            track.chunks = try byID.values.map { input -> MeetingAudioChunk in
                try Task.checkCancellation()
                var chunk = input
                if chunk.finalizationState == .writing, chunk.captureAnalysisAsset?.presence == .partial {
                    do {
                        chunk = try chunk.recovered(in: sessionDirectory, isRecovering: takesOpenCaptures) {
                            try verifiedRecording.get()
                        }
                        if chunk.lacksSound(of: input) { noteLoss() }
                        try? ledger.writeCapture(.init(trackID: track.id, kind: kind, chunk: chunk))
                    } catch let error as MeetingPCMSinkError where error.isPermanentRecoveryRejection {
                        // Metadata that can never be recovered must not leave the chunk writing
                        // forever: the shared reconciliation fails it and keeps the partial file.
                        if chunk.lacksSound(of: input) { noteLoss() }
                        return self.reconcileChunkFile(chunk, sessionDirectory: sessionDirectory)
                    } catch { return chunk }
                }
                let reconciled = self.reconcileChunkFile(chunk, sessionDirectory: sessionDirectory)
                // Hashing may have stopped because the player was closed. That is not missing audio.
                try Task.checkCancellation()
                // A previously recorded digest can reject one range without invalidating its neighbours.
                if reconciled.finalizationState == .failed, chunk.captureAnalysisAsset?.encoding == .aacLCRecordingV1 { noteLoss() }
                return reconciled
            }.sorted { $0.sequence < $1.sequence }

            var candidate = session
            // A missing number, or a chunk shorter than what was captured, is sound that is not in this
            // recording. Count it as lost, so the transcript is never presented as complete.
            if lacksSound || (track.chunks.last.map { $0.sequence >= track.chunks.count } ?? false) {
                track.health.droppedSampleCount = max(1, track.health.droppedSampleCount)
                candidate.transcriptIsComplete = false
            }
            if let index = candidate.audioTracks.firstIndex(where: { $0.kind == kind }) {
                guard candidate.audioTracks[index].id == track.id else { continue }
                candidate.audioTracks[index] = track
            } else {
                candidate.audioTracks.append(track)
            }
            candidate.audioTracks.sort { $0.kind.rawValue < $1.kind.rawValue }
            // A track without chunks (audio deleted after transcription, or not yet captured)
            // says nothing about the first presentation time; keep the stored value.
            if let first = candidate.audioTracks.flatMap(\.chunks).map(\.presentationStart).min() {
                candidate.timebase.firstPresentationTime = first
            }
            do {
                try candidate.validateForPersistence()
                session = candidate
            } catch {
                // A crash-window track manifest is subordinate to the last valid session snapshot.
                // Never let one malformed track make its sibling audio and recovery state unloadable.
                DebugLogger.shared.warning(
                    "Ignored invalid \(kind.rawValue) track recovery manifest: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                    source: "MeetingSessionStore"
                )
            }
        }

        session.audioTracks.sort { $0.kind.rawValue < $1.kind.rawValue }
        let firstPresentationTime = session.audioTracks
            .flatMap(\.chunks)
            .map(\.presentationStart)
            .min()
        if let firstPresentationTime {
            session.timebase.firstPresentationTime = firstPresentationTime
        }
        try session.validateForPersistence()
        return session
    }

    private func reconcileChunkFile(
        _ inputChunk: MeetingAudioChunk,
        sessionDirectory: URL
    ) -> MeetingAudioChunk {
        // New asset metadata is an explicit one-way boundary. Never apply the legacy
        // size-repair rule to it: a staged/foreign file must not become trusted merely because it
        // exists. Sessions with no new metadata retain the exact historical AAC behavior below.
        if inputChunk.audioSchemaVersion != nil || inputChunk.captureAnalysisAsset != nil || inputChunk.playbackArchiveAsset != nil {
            return self.reconcileNewAssetChunk(inputChunk, sessionDirectory: sessionDirectory)
        }
        guard inputChunk.finalizationState == .finalized else { return inputChunk }
        let fileURL = inputChunk.fileURL(relativeTo: sessionDirectory).standardizedFileURL
        let rootPath = sessionDirectory.standardizedFileURL.path + "/"
        guard fileURL.path.hasPrefix(rootPath),
              self.fileSystem.manager.fileExists(atPath: fileURL.path),
              let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize,
              fileSize > 0
        else {
            var failedChunk = inputChunk
            failedChunk.sha256 = ""
            failedChunk.byteCount = 0
            failedChunk.finalizationState = .failed
            return failedChunk
        }
        var reconciled = inputChunk
        reconciled.byteCount = Int64(fileSize)
        return reconciled
    }

    private func reconcileNewAssetChunk(
        _ inputChunk: MeetingAudioChunk,
        sessionDirectory: URL
    ) -> MeetingAudioChunk {
        var failed = inputChunk
        func failCapture(_ chunk: inout MeetingAudioChunk) {
            chunk.sha256 = ""
            chunk.byteCount = 0
            chunk.finalizationState = .failed
            if var asset = chunk.captureAnalysisAsset, asset.presence == .ready { asset.presence = .failed; chunk.captureAnalysisAsset = asset }
        }
        if let compact = inputChunk.compactAudio {
            // The capture was replaced by its verified compact copy, which is now the only sound.
            // The chunk keeps the capture's own identity, so saved results still belong to it.
            guard self.assetMatchesDisk(compact, sessionDirectory: sessionDirectory) else {
                // The captured file is removed last, so it may still be there.
                if var capture = inputChunk.captureAnalysisAsset, self.assetMatchesDisk(capture, sessionDirectory: sessionDirectory) {
                    capture.presence = .ready
                    var restored = inputChunk
                    restored.captureAnalysisAsset = capture
                    restored.playbackArchiveAsset = nil
                    return restored
                }
                failed.playbackArchiveAsset?.presence = .failed
                failCapture(&failed)
                return failed
            }
            return inputChunk
        }
        guard let capture = inputChunk.captureAnalysisAsset,
              capture.role == .captureAnalysis,
              capture.presence == .ready,
              capture.validationIssues().isEmpty,
              self.assetMatchesDisk(capture, sessionDirectory: sessionDirectory)
        else {
            failCapture(&failed)
            return failed
        }
        var reconciled = inputChunk
        if var archive = reconciled.playbackArchiveAsset,
           archive.presence == .ready,
           !archive.validationIssues().isEmpty || !self.assetMatchesDisk(archive, sessionDirectory: sessionDirectory)
        {
            // The archive is derived and optional. Quarantine only it; authoritative PCM remains
            // finalized and retryable for a later archive job.
            archive.presence = .failed
            reconciled.playbackArchiveAsset = archive
        }
        reconciled.byteCount = capture.byteCount
        reconciled.sha256 = capture.sha256 ?? ""
        reconciled.finalizationState = .finalized
        return reconciled
    }

    /// Both ways a capture describes itself: in a file of its own, and in the recording's one file.
    private func recoveryCapsules(in directory: URL, trackID: MeetingAudioTrackID?, kind: MeetingAudioTrackKind) -> [MeetingAudioRecoveryCapsule] {
        ((try? MeetingAudioFilePCMChunkSink.readRecoveryCapsules(in: directory, trackID: trackID, kind: kind)) ?? [])
            + ((try? MeetingRecordingReader.capsules(in: directory, trackID: trackID, kind: kind)) ?? [])
    }

    private func assetMatchesDisk(_ asset: MeetingAudioAsset, sessionDirectory: URL) -> Bool {
        guard let url = self.confinedRegularAssetURL(
            relativePath: asset.relativeFilePath,
            sessionDirectory: sessionDirectory
        ) else { return false }
        if let place = asset.recordingPlace {
            let found = try? MeetingRecordingLibrary.extent(of: url, track: place.track, frames: place.frames)
            return found?.byteCount == asset.byteCount && found?.sha256 == asset.sha256
        }
        guard let attributes = try? self.fileSystem.manager.attributesOfItem(atPath: url.path),
        let size = (attributes[.size] as? NSNumber)?.int64Value,
        size == asset.byteCount,
        size > 0,
        let expectedHash = asset.sha256,
        let hash = self.sha256(of: url),
        hash == expectedHash
        else { return false }
        return true
    }

    /// Lexical confinement plus an lstat walk. A descriptor-relative walk is intentionally outside
    /// this additive foundation; concurrent path replacement remains a documented TOCTOU limit.
    private func confinedRegularAssetURL(relativePath: String, sessionDirectory: URL) -> URL? {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        var current = sessionDirectory.standardizedFileURL
        var rootStat = stat()
        guard lstat(current.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) != S_IFLNK else { return nil }
        for part in parts {
            current.appendPathComponent(part, isDirectory: false)
            var info = stat()
            guard lstat(current.path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK else { return nil }
        }
        var final = stat()
        guard lstat(current.path, &final) == 0, (final.st_mode & S_IFMT) == S_IFREG else { return nil }
        return current
    }

    private func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var digest = SHA256()
        while true {
            let data: Data
            do { data = try handle.read(upToCount: 1 << 20) ?? Data() } catch { return nil }
            guard !data.isEmpty else { break }
            digest.update(data: data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func prepareRootDirectory() throws {
        if !self.fileSystem.manager.fileExists(atPath: self.rootDirectory.path) {
            try self.createPrivateDirectory(self.rootDirectory)
        }
    }

    private func createPrivateDirectory(_ url: URL) throws {
        try self.fileSystem.manager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try self.fileSystem.manager.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: url.path
        )
        #if os(iOS)
        try self.fileSystem.manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        var protectedURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try protectedURL.setResourceValues(values)
        #endif
    }

    private func atomicPrivateWrite(_ data: Data, to destination: URL) throws {
        #if os(iOS)
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: destination, options: .atomic)
        #endif
        try self.fileSystem.manager.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: destination.path
        )
        if MeetingRecordingCipher.isEncryptedEnvelope(data)
            || (self.encryptionCipher != nil && destination.lastPathComponent == "index.json") {
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            try file.synchronize()
            let directory = Darwin.open(destination.deletingLastPathComponent().path,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { Darwin.close(directory) }
            guard fsync(directory) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    private func readIndex() throws -> SessionIndex {
        let url = self.rootDirectory.appendingPathComponent("index.json", isDirectory: false)
        guard self.fileSystem.manager.fileExists(atPath: url.path) else {
            return SessionIndex(
                schemaVersion: SessionIndex.currentSchemaVersion,
                sessionIDs: [],
                updatedAt: Date()
            )
        }
        let signature = FileSignature(of: url)
        if let signature, let parsed = self.parsedIndex, parsed.file == signature { return parsed.index }
        self.parsedIndex = nil
        #if DEBUG
        self.parsedFilesForTesting.append("index")
        #endif
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let index = try self.decoder.decode(SessionIndex.self, from: data)
        if let signature { self.parsedIndex = (signature, index) }
        return index
    }

    private func addToIndex(_ id: MeetingSessionID, encrypted: Bool = false) throws {
        var index = (try? self.readIndex()) ?? SessionIndex(
            schemaVersion: SessionIndex.currentSchemaVersion,
            sessionIDs: [],
            updatedAt: Date()
        )
        // Membership does not change during a recording. Keep the on-disk read so a removed or
        // damaged index is repaired, without another atomic replacement on every checkpoint.
        let needsMembership = !index.sessionIDs.contains(id)
        let needsEncryptionMarker = encrypted && index.encryptedSessionIDs?.contains(id) != true
        guard needsMembership || needsEncryptionMarker else { return }
        if needsMembership { index.sessionIDs.append(id) }
        if needsEncryptionMarker {
            index.encryptedSessionIDs = Array(Set((index.encryptedSessionIDs ?? []) + [id]))
                .sorted { $0.uuidString < $1.uuidString }
        }
        index.updatedAt = Date()
        let data = try self.encoder.encode(index)
        try self.atomicPrivateWrite(
            data,
            to: self.rootDirectory.appendingPathComponent("index.json", isDirectory: false)
        )
    }

    private func removeFromIndex(_ id: MeetingSessionID) throws {
        var index = (try? self.readIndex()) ?? SessionIndex(
            schemaVersion: SessionIndex.currentSchemaVersion,
            sessionIDs: [],
            updatedAt: Date()
        )
        index.sessionIDs.removeAll { $0 == id }
        index.encryptedSessionIDs?.removeAll { $0 == id }
        if index.encryptedSessionIDs?.isEmpty == true { index.encryptedSessionIDs = nil }
        self.encryptedSessionIDs.remove(id)
        index.updatedAt = Date()
        let data = try self.encoder.encode(index)
        try self.atomicPrivateWrite(
            data,
            to: self.rootDirectory.appendingPathComponent("index.json", isDirectory: false)
        )
    }

    private func discoverSessionIDs() throws -> [MeetingSessionID] {
        let urls = try self.fileSystem.manager.contentsOfDirectory(
            at: self.rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        return urls.compactMap { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                return nil
            }
            return UUID(uuidString: url.lastPathComponent)
        }
    }

    private func sessionDirectoryURL(for id: MeetingSessionID) -> URL {
        self.rootDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func sessionManifestURL(for id: MeetingSessionID) -> URL {
        self.sessionDirectoryURL(for: id)
            .appendingPathComponent("session.json", isDirectory: false)
    }
}

enum MeetingSessionStoreError: LocalizedError {
    case sessionAlreadyExists
    case unsupportedSchema(Int)
    case sessionDeleted
    case historyUnavailable

    var errorDescription: String? {
        switch self {
        case .sessionAlreadyExists:
            return AppLocalization.text("A meeting session with this identifier already exists.")
        case let .unsupportedSchema(version):
            return AppLocalization.format("This meeting was created with unsupported schema version %@.", String(describing: version))
        case .sessionDeleted:
            return AppLocalization.text("This meeting has been deleted.")
        case .historyUnavailable:
            return AppLocalization.text("Meeting history could not be loaded.")
        }
    }
}
