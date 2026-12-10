import Darwin
import Foundation

/// Stage folders of the Pichi model stores (GigaAM, S1-mini, text privacy). A verified
/// stage replaces its target in one rename, as ParakeetArchiveDownloader publishes, so
/// an interrupted update never leaves the installed model missing. Stage names carry
/// the owning process, so a later install removes only what an exited process left.
nonisolated enum PichiStagedModelDirectory {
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
        var status = stat()
        guard lstat(target.path, &status) != 0, errno == ENOENT,
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return false }
        let complete = names.filter { $0.hasPrefix(prefix) && UUID(uuidString: String($0.dropFirst(prefix.count))) != nil }
            .map { root.appendingPathComponent($0, isDirectory: true) }
            .filter { lstat($0.path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR && isComplete($0) }
        guard complete.count == 1 else { return false }
        let result = complete[0].withUnsafeFileSystemRepresentation { source in
            target.withUnsafeFileSystemRepresentation { destination in
                renameatx_np(AT_FDCWD, source, AT_FDCWD, destination, UInt32(RENAME_EXCL))
            }
        }
        return result == 0
    }
}
