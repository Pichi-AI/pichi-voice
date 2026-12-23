import Darwin
import Foundation

/// A symbolic link below the app's own folder. The app neither writes nor deletes model files
/// through it: what it points to may not be the app's.
nonisolated struct PichiModelFolderLink: LocalizedError, Equatable {
    let link: URL

    var errorDescription: String? {
        AppBrand.format("%@ is a link to another place. FluidVoice does not write or delete model files through links. Remove the link, leaving what it points to in place, and try again.",
                        (self.link.path as NSString).abbreviatingWithTildeInPath)
    }
}

/// Stage folders of the Pichi model stores (GigaAM, S1-mini, text privacy). A verified
/// stage replaces its target in one rename, as ParakeetArchiveDownloader publishes, so
/// an interrupted update never leaves the installed model missing. Stage names carry
/// the owning process, so a later install removes only what an exited process left.
nonisolated enum PichiStagedModelDirectory {
    /// Without cookies or a shared cache. A download cannot be resumed, so a slow connection gets an
    /// hour, and a stalled one ends after a minute without data.
    static func downloadConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        return configuration
    }

    /// Downloads one pinned artifact to a temporary file.
    static func download(_ source: URL, maximumBytes: Int64,
                         progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (URL, URLResponse) {
        try await ProgressiveFileDownloader.download(from: source, configuration: self.downloadConfiguration(),
                                                     maximumBytes: maximumBytes, onProgress: progress)
    }

    /// Throws when reaching `url`, the store's `root` or an entry in it, would pass through a
    /// symbolic link of the app's own. Only entries below `appFolder` count: a link above it (a home
    /// or Application Support folder kept on another disk) and the letter case of a written path are
    /// the user's disk, so nothing here compares resolved with written paths. A `root` outside
    /// `appFolder` (a developer override) is checked from itself down.
    static func refuseLinks(to url: URL, in root: URL, appFolder: URL) throws {
        let parts = url.standardizedFileURL.pathComponents
        let app = appFolder.standardizedFileURL.pathComponents
        let top = root.standardizedFileURL.pathComponents
        let first = top.count > app.count && top.starts(with: app) ? app.count : top.count - 1
        var path = NSString.path(withComponents: Array(parts.prefix(first)))
        for part in parts.dropFirst(first) {
            path = (path as NSString).appendingPathComponent(part)
            var status = stat()
            // Nothing is there, so nothing is below it either.
            guard lstat(path, &status) == 0 else { return }
            guard status.st_mode & S_IFMT != S_IFLNK else { throw PichiModelFolderLink(link: URL(fileURLWithPath: path)) }
        }
    }

    /// Creates `<root>/<prefix><pid>-<UUID>` for one install attempt.
    static func create(in root: URL, prefix: String) throws -> URL {
        let stage = root.appendingPathComponent("\(prefix)\(getpid())-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        return stage
    }

    /// Moves the stage to the target with RENAME_EXCL, or exchanges both with RENAME_SWAP
    /// when a target exists. After a swap the stage path holds the previous version, which
    /// the caller's stage cleanup deletes.
    static func publish(_ stage: URL, to target: URL) throws {
        var status = stat()
        let replacing = lstat(target.path, &status) == 0
        let result = stage.withUnsafeFileSystemRepresentation { source in
            target.withUnsafeFileSystemRepresentation { destination in
                renameatx_np(AT_FDCWD, source, AT_FDCWD, destination, UInt32(replacing ? RENAME_SWAP : RENAME_EXCL))
            }
        }
        guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    /// Removes this store's own stage folders whose process has exited, and `<prefix><UUID>`
    /// folders that builds before this one left. Only these two exact name forms match; a
    /// symbolic link, another name and a stage of a live process (this one too) stay.
    /// Pass stage prefixes only: a legacy backup may be the only copy of a model, see
    /// `restoreLegacyBackup`.
    static func removeStale(in root: URL, prefixes: [String]) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            guard let prefix = prefixes.first(where: { name.hasPrefix($0) }) else { continue }
            let suffix = String(name.dropFirst(prefix.count))
            if UUID(uuidString: suffix) == nil {
                let parts = suffix.split(separator: "-", maxSplits: 1).map(String.init)
                guard parts.count == 2, UUID(uuidString: parts[1]) != nil, let owner = pid_t(parts[0]), owner > 0 else { continue }
                if owner == getpid() || kill(owner, 0) == 0 || errno != ESRCH { continue }
            }
            let entry = root.appendingPathComponent(name, isDirectory: true)
            var status = stat()
            guard lstat(entry.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { continue }
            try? manager.removeItem(at: entry)
        }
    }

    /// Builds before atomic publication moved the installed folder to `<prefix><UUID>` before
    /// moving the stage in, so a process that died between both moves left the only copy
    /// there. When the target is missing and exactly one such folder (not a symbolic link)
    /// passes `isComplete`, it moves back with RENAME_EXCL. Returns true when it did. Every
    /// other legacy backup stays where it is.
    static func restoreLegacyBackup(in root: URL, prefix: String, to target: URL, isComplete: (URL) -> Bool) -> Bool {
        let complete = Self.legacyBackups(in: root, prefix: prefix, missingTarget: target).filter { isComplete($0) }
        guard complete.count == 1 else { return false }
        let result = complete[0].withUnsafeFileSystemRepresentation { source in
            target.withUnsafeFileSystemRepresentation { destination in
                renameatx_np(AT_FDCWD, source, AT_FDCWD, destination, UInt32(RENAME_EXCL))
            }
        }
        return result == 0
    }

    /// What `restoreLegacyBackup` weighs, so a caller can skip hashing backups it already
    /// failed to restore: each candidate folder's name, and the inode, size, modification
    /// and change time of each of `files` in it, or that it is missing. An added, removed,
    /// replaced or rewritten candidate changes the value. Nil when the target exists or no
    /// candidate is there: then the restore hashes nothing.
    static func legacyBackupState(in root: URL, prefix: String, to target: URL, files: [String]) -> String? {
        let candidates = Self.legacyBackups(in: root, prefix: prefix, missingTarget: target)
        guard !candidates.isEmpty else { return nil }
        var status = stat()
        return candidates.map { folder in
            ([folder.lastPathComponent] + files.map { file in
                guard stat(folder.appendingPathComponent(file).path, &status) == 0 else { return "\(file) missing" }
                let modified = status.st_mtimespec, changed = status.st_ctimespec
                return "\(file) \(status.st_ino) \(status.st_size) \(modified.tv_sec).\(modified.tv_nsec) \(changed.tv_sec).\(changed.tv_nsec)"
            }).joined(separator: "\t")
        }.joined(separator: "\n")
    }

    /// The `<prefix><UUID>` folders (not symbolic links) under `root`, by name, while `target`
    /// is missing. None when the target exists or the root cannot be read.
    private static func legacyBackups(in root: URL, prefix: String, missingTarget target: URL) -> [URL] {
        var status = stat()
        guard lstat(target.path, &status) != 0, errno == ENOENT,
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.filter { $0.hasPrefix(prefix) && UUID(uuidString: String($0.dropFirst(prefix.count))) != nil }.sorted()
            .map { root.appendingPathComponent($0, isDirectory: true) }
            .filter { lstat($0.path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR }
    }
}
