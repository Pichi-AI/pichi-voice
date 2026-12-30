import Darwin
import Foundation

/// Inspect only the window recording in each meeting. No recursive traversal, media decoding or index writes.
nonisolated enum MeetingVideoFiles {
    struct Candidate: Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
        let endedAt: Date
        let generation: UUID
        let movie: Stamp
        let metadata: Stamp
        let manifest: Stamp
        var bytes: Int64 { self.movie.size }
    }

    struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let changed: [Int]

        init?(_ directory: Int32, _ name: String) {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size > 0,
                  info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0,
                  info.st_mode & S_IWUSR != 0 else { return nil }
            self.device = info.st_dev
            self.inode = info.st_ino
            self.size = info.st_size
            self.changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
    }

    /// Only the closed v1 format is eligible. Missing, partial or unfamiliar files stay on disk.
    private struct Metadata: Decodable {
        let version: Int
        let startSeconds: Double
        let endSeconds: Double
        let status: String
        let isProtected: Bool?

        static func isComplete(in tracks: Int32, stamp: Stamp) -> Bool {
            // The player refuses a larger index. Never offer a file whose timeline it cannot read.
            guard stamp.size <= 4096 else { return false }
            let fd = openat(tracks, "window.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount: Int(stamp.size) + 1), data.count == stamp.size,
                  let metadata = try? JSONDecoder().decode(Self.self, from: data)
            else { return false }
            return metadata.version == 1 && metadata.status == "completed" && metadata.isProtected != true
                && metadata.startSeconds >= 0 && metadata.endSeconds > metadata.startSeconds
        }
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    /// Count even interrupted or orphaned movies. A missing manifest must not buy more space on restart.
    @concurrent
    static func budget(root: URL, available: @Sendable (URL) throws -> Int64?) async throws -> MeetingVideoBudget {
        let fd = open(root.path, self.directoryFlags)
        guard fd >= 0 else {
            guard errno == ENOENT else { throw CocoaError(.fileReadNoPermission) }
            return MeetingVideoBudget(used: 0, free: try? available(root.deletingLastPathComponent()))
        }
        defer { close(fd) }
        var used: Int64 = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) where UUID(uuidString: name) != nil {
            try Task.checkCancellation()
            let tracks = openat(fd, name + "/tracks", self.directoryFlags)
            guard tracks >= 0 else {
                if errno == ENOENT { continue }
                throw CocoaError(.fileReadNoPermission)
            }
            defer { close(tracks) }
            var info = stat()
            guard fstatat(tracks, "window.mov", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw CocoaError(.fileReadUnknown)
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, info.st_size <= Int64.max - used
            else { throw CocoaError(.fileReadCorruptFile) }
            used += info.st_size
        }
        return MeetingVideoBudget(used: used, free: try? available(root))
    }

    @concurrent
    static func candidates(sessions: [MeetingSession], profile: PrivateProfileSnapshot) async throws -> [Candidate] {
        let owner = MeetingProfileOwnership(profile: profile)
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        let root = profile.directory("Meetings")
        var result: [Candidate] = []
        for session in sessions {
            try Task.checkCancellation()
            guard session.profileOwnership == owner, session.state == .completed,
                  let end = session.endedAt, end <= cutoff, session.transcriptIsComplete == true,
                  session.audioStorageMode == .retainedFiles, session.requiresEncryptedPersistence != true,
                  session.maskSavedVoices != true, session.piiRedactionEnabled != true else { continue }
            let directory = open(root.appendingPathComponent(session.id.uuidString).path, self.directoryFlags)
            guard directory >= 0 else { continue }
            defer { close(directory) }
            let tracks = openat(directory, "tracks", self.directoryFlags)
            guard tracks >= 0 else { continue }
            defer { close(tracks) }
            guard let movie = Stamp(tracks, "window.mov"), let metadata = Stamp(tracks, "window.json"),
                  let manifest = Stamp(directory, "session.json"), Metadata.isComplete(in: tracks, stamp: metadata)
            else { continue }
            result.append(Candidate(
                id: session.id,
                title: session.title,
                endedAt: end,
                generation: profile.generation,
                movie: movie,
                metadata: metadata,
                manifest: manifest
            ))
        }
        return result.sorted { $0.endedAt < $1.endedAt }
    }

    /// Hold the directory descriptors through both unlinks. Never follow a replacement path or remove a directory.
    static func remove(_ candidate: Candidate, root: URL) throws {
        let directory = open(root.appendingPathComponent(candidate.id.uuidString).path, self.directoryFlags)
        guard directory >= 0 else { throw CocoaError(.fileNoSuchFile) }
        defer { close(directory) }
        let tracks = openat(directory, "tracks", self.directoryFlags)
        guard tracks >= 0 else { throw CocoaError(.fileNoSuchFile) }
        defer { close(tracks) }
        guard Stamp(directory, "session.json") == candidate.manifest,
              Stamp(tracks, "window.json") == candidate.metadata,
              Stamp(tracks, "window.mov") == candidate.movie,
              unlinkat(tracks, "window.mov", 0) == 0,
              Stamp(tracks, "window.json") == candidate.metadata,
              unlinkat(tracks, "window.json", 0) == 0
        else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A movie in any state, or the index left behind by a removal that stopped halfway.
    @concurrent
    static func exists(in meeting: URL) async -> Bool {
        let tracks = open(meeting.appendingPathComponent("tracks").path, self.directoryFlags)
        guard tracks >= 0 else { return false }
        defer { close(tracks) }
        var info = stat()
        return fstatat(tracks, "window.mov", &info, AT_SYMLINK_NOFOLLOW) == 0
            || fstatat(tracks, "window.json", &info, AT_SYMLINK_NOFOLLOW) == 0
    }

    /// The movie goes first, so a failure leaves an index without a movie, and the removal can be repeated.
    static func removeVideo(from meeting: URL) throws {
        let tracks = open(meeting.appendingPathComponent("tracks").path, self.directoryFlags)
        guard tracks >= 0 else {
            if errno == ENOENT { return }
            throw CocoaError(.fileWriteUnknown)
        }
        defer { close(tracks) }
        for name in ["window.mov", "window.json"] {
            guard unlinkat(tracks, name, 0) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
