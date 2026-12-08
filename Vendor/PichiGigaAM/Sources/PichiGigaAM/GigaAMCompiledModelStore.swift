import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Names and cleans up the temporary packages and compiled graphs this package creates.
/// Every entry carries its owner process id (`pichi-gigaam-<pid>-<UUID>.mlpackage` or
/// `.mlmodelc`), so a later run can remove what a finished process left behind without
/// touching files of a running one.
struct GigaAMCompiledModelStore {
    static let prefix = "pichi-gigaam-"
    static let packageExtension = "mlpackage"
    static let compiledExtension = "mlmodelc"

    var directory: URL
    var pid: Int32
    var isProcessAlive: (Int32) -> Bool

    /// The process temporary directory and the real process table.
    static var process: GigaAMCompiledModelStore {
        GigaAMCompiledModelStore(
            directory: FileManager.default.temporaryDirectory,
            pid: ProcessInfo.processInfo.processIdentifier,
            isProcessAlive: GigaAMCompiledModelStore.systemProcessIsAlive
        )
    }

    /// A process is gone only when `kill(pid, 0)` reports ESRCH. Success and EPERM
    /// (alive, owned by another user) both mean it exists.
    static func systemProcessIsAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return true }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    /// The owner process id of a `pichi-gigaam-<pid>-<UUID>.<ext>` name. Legacy names
    /// without a pid and foreign names return nil.
    static func ownerPID(ofEntryNamed name: String) -> Int32? {
        guard name.hasPrefix(self.prefix) else { return nil }
        let rest = name.dropFirst(self.prefix.count)
        let stem: Substring
        if rest.hasSuffix("." + self.packageExtension) {
            stem = rest.dropLast(self.packageExtension.count + 1)
        } else if rest.hasSuffix("." + self.compiledExtension) {
            stem = rest.dropLast(self.compiledExtension.count + 1)
        } else {
            return nil
        }
        guard let dash = stem.firstIndex(of: "-") else { return nil }
        let digits = stem[stem.startIndex..<dash]
        guard !digits.isEmpty, digits.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let pid = Int32(digits), pid > 0,
              UUID(uuidString: String(stem[stem.index(after: dash)...])) != nil else { return nil }
        return pid
    }

    func newURL(extension pathExtension: String) -> URL {
        self.directory.appendingPathComponent(
            "\(Self.prefix)\(self.pid)-\(UUID().uuidString).\(pathExtension)"
        )
    }

    /// Removes entries of processes that no longer exist. Best effort: failures are
    /// ignored so a cleanup problem never blocks model loading.
    func sweepAbandonedEntries() {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: self.directory.path) else { return }
        for name in names {
            guard let owner = Self.ownerPID(ofEntryNamed: name),
                  owner != self.pid, !self.isProcessAlive(owner) else { continue }
            try? manager.removeItem(at: self.directory.appendingPathComponent(name))
        }
    }

    /// Moves the compiler's result to an owner-tagged path, so its name never depends
    /// on Core ML's temporary naming. The compiler's output is removed if the move fails.
    func adoptCompiled(_ compiled: URL) throws -> URL {
        let target = self.newURL(extension: Self.compiledExtension)
        do {
            try FileManager.default.moveItem(at: compiled, to: target)
        } catch {
            try? FileManager.default.removeItem(at: compiled)
            throw error
        }
        return target
    }
}
