import CoreML
import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Names and cleans up the temporary packages and compiled graphs this package creates.
/// Every entry carries its owner process id (`pichi-gigaam-<pid>-<UUID>.mlpackage` or
/// `.mlmodelc`), so a later run can remove what a finished process left behind without
/// touching files of a running one.
///
/// With a `cacheDirectory`, derived graphs are also kept there under a stable name, as
/// FluidAudio does for its Cohere and LS-EEND packages, so later loads and launches reuse
/// the compiled graph and Core ML's device specialization instead of compiling again.
struct GigaAMCompiledModelStore: Sendable {
    static let prefix = "pichi-gigaam-"
    static let packageExtension = "mlpackage"
    static let compiledExtension = "mlmodelc"

    var directory: URL
    var pid: Int32
    var isProcessAlive: @Sendable (Int32) -> Bool
    /// Persistent compiled graphs. Nil keeps every compiled graph private to one load.
    var cacheDirectory: URL?
    /// Core ML compilation; the substitution boundary for tests.
    var compile: @Sendable (URL) throws -> URL = { try MLModel.compileModel(at: $0) }

    /// The process temporary directory and the real process table.
    static var process: GigaAMCompiledModelStore {
        GigaAMCompiledModelStore(
            directory: FileManager.default.temporaryDirectory,
            pid: ProcessInfo.processInfo.processIdentifier,
            isProcessAlive: { GigaAMCompiledModelStore.systemProcessIsAlive($0) }
        )
    }

    /// The same store with its persistent graphs under `cacheDirectory`.
    static func process(cacheDirectory: URL?) -> GigaAMCompiledModelStore {
        var store = Self.process
        store.cacheDirectory = cacheDirectory
        return store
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
        try self.adopt(compiled, to: self.newURL(extension: Self.compiledExtension))
    }

    private func adopt(_ compiled: URL, to target: URL) throws -> URL {
        do {
            try FileManager.default.moveItem(at: compiled, to: target)
        } catch {
            try? FileManager.default.removeItem(at: compiled)
            throw error
        }
        return target
    }
}

// MARK: - Persistent compiled graphs

extension GigaAMCompiledModelStore {
    /// Bump when the entry layout or naming changes; older entries are then evicted.
    static let cacheFormatVersion = 1
    static let cacheEntryPrefix = "gigaam-v"
    /// Written into an entry before it is published; a published entry without the
    /// expected key is partial or foreign and is rebuilt.
    static let cacheKeyFile = "pichi-gigaam-cache-key"

    /// Identity of one compiled graph. An entry is reused only for the same verified
    /// source fingerprint, the same derived graph recipes and the same graph shape.
    struct CacheKey: Equatable {
        /// `GigaAMModelDescriptor.fingerprint` of the verified source package.
        var fingerprint: String
        /// Identity of the graph rewriting recipes of this build.
        var derivation: String
        /// The graph shape, for example its feature frame count.
        var graph: String

        /// Entries of one source and derivation; publishing evicts every other group.
        var group: String {
            let digest = SHA256.hash(data: Data("\(self.fingerprint)\n\(self.derivation)".utf8))
                .prefix(16).map { String(format: "%02x", $0) }.joined()
            return "\(GigaAMCompiledModelStore.cacheEntryPrefix)\(GigaAMCompiledModelStore.cacheFormatVersion)-\(digest)"
        }

        var entryName: String { "\(self.group)-\(self.graph).\(GigaAMCompiledModelStore.compiledExtension)" }

        var marker: Data {
            Data("format=\(GigaAMCompiledModelStore.cacheFormatVersion)\nfingerprint=\(self.fingerprint)\nderivation=\(self.derivation)\ngraph=\(self.graph)\n".utf8)
        }
    }

    struct CompiledGraph: Equatable {
        var url: URL
        /// An existing entry was reused without compiling.
        var reused: Bool
        /// The graph could not be published and belongs to this load alone.
        var isPrivate: Bool
        /// The entry directory as it was handed out, so a later discard can tell it from
        /// an entry another loader has published under the same name since.
        var fileNumber: UInt64?
    }

    /// Returns the compiled graph for `key`, compiling it only when no complete entry
    /// exists. `stage` writes the source package into the directory it is given.
    /// Two processes may compile at once: each publishes by an atomic rename and the
    /// loser uses the winner's entry. A missing, partial or foreign entry is replaced.
    /// A cache directory that cannot hold the graph never fails the load: the graph is
    /// then compiled privately, as without a cache.
    func compiledGraph(for key: CacheKey, stage: (URL) throws -> Void) throws -> CompiledGraph {
        guard let cacheDirectory else { throw GigaAMError.incompatibleModel }
        let manager = FileManager.default
        // Leftovers of finished processes: temporary graphs of older builds and staging here.
        self.sweepAbandonedEntries()
        guard Self.isUsableDirectory(cacheDirectory) else { return try self.privateGraph(stage: stage) }
        var cache = self
        cache.directory = cacheDirectory
        cache.sweepAbandonedEntries()

        let entry = cacheDirectory.appendingPathComponent(key.entryName, isDirectory: true)
        let found = Self.fileNumber(of: entry)
        if Self.isComplete(entry, for: key) {
            return CompiledGraph(url: entry, reused: true, isPrivate: false, fileNumber: found)
        }
        try Task.checkCancellation()

        let package = cache.newURL(extension: Self.packageExtension)
        defer { try? manager.removeItem(at: package) }
        try stage(package)
        try Task.checkCancellation()
        // From here the compile is paid for: a cancellation arriving now still publishes
        // the graph, and the caller's next cancellation check ends the load.
        let compiled = try self.compile(package)
        let staged = cache.newURL(extension: Self.compiledExtension)
        do {
            try manager.moveItem(at: compiled, to: staged)
        } catch {
            return CompiledGraph(url: try self.adoptCompiled(compiled), reused: false, isPrivate: true)
        }
        Self.shareWeightBlocks(of: staged, withPackage: package)
        guard (try? key.marker.write(to: staged.appendingPathComponent(Self.cacheKeyFile), options: .atomic)) != nil else {
            return CompiledGraph(url: staged, reused: false, isPrivate: true)
        }
        for attempt in 0..<2 {
            do {
                try manager.moveItem(at: staged, to: entry)
                cache.evictEntries(except: key)
                return CompiledGraph(url: entry, reused: false, isPrivate: false, fileNumber: Self.fileNumber(of: entry))
            } catch {
                // Another process published first, or a broken entry occupies the name.
                let occupant = Self.fileNumber(of: entry)
                if Self.isComplete(entry, for: key) {
                    try? manager.removeItem(at: staged)
                    return CompiledGraph(url: entry, reused: true, isPrivate: false, fileNumber: occupant)
                }
                if attempt == 0 { self.discard(entry, ifFileNumber: occupant) }
            }
        }
        // The name stays occupied by something this process cannot remove. The fresh
        // graph still loads; it is removed with its load or swept after this process.
        return CompiledGraph(url: staged, reused: false, isPrivate: true)
    }

    /// Stages and compiles into the temporary directory; the graph belongs to one load.
    private func privateGraph(stage: (URL) throws -> Void) throws -> CompiledGraph {
        let package = self.newURL(extension: Self.packageExtension)
        defer { try? FileManager.default.removeItem(at: package) }
        try stage(package)
        try Task.checkCancellation()
        return CompiledGraph(url: try self.adoptCompiled(try self.compile(package)), reused: false, isPrivate: true)
    }

    private static func isUsableDirectory(_ directory: URL) -> Bool {
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var isDirectory: ObjCBool = false
        return manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue
            && manager.isWritableFile(atPath: directory.path)
    }

    static func fileNumber(of url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// Removes an entry that failed to load, so the next lookup compiles it again, but only
    /// while it is still the directory `fileNumber` names: an entry another loader has
    /// published since stays. It is first renamed to an owner-tagged name, which frees the
    /// published name at once.
    func discard(_ entry: URL, ifFileNumber fileNumber: UInt64?) {
        guard let fileNumber, Self.fileNumber(of: entry) == fileNumber else { return }
        let manager = FileManager.default
        let aside = entry.deletingLastPathComponent()
            .appendingPathComponent(self.newURL(extension: Self.compiledExtension).lastPathComponent)
        if (try? manager.moveItem(at: entry, to: aside)) != nil {
            try? manager.removeItem(at: aside)
        } else {
            try? manager.removeItem(at: entry)
        }
    }

    static func isComplete(_ entry: URL, for key: CacheKey) -> Bool {
        guard FileManager.default.fileExists(atPath: entry.appendingPathComponent("coremldata.bin").path),
              let marker = try? Data(contentsOf: entry.appendingPathComponent(Self.cacheKeyFile)) else { return false }
        return marker == key.marker
    }

    /// Bounded disk use: one source and derivation at a time. Other files are left alone.
    private func evictEntries(except key: CacheKey) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: self.directory.path) else { return }
        for name in names where name.hasPrefix(Self.cacheEntryPrefix) && !name.hasPrefix(key.group + "-") {
            try? FileManager.default.removeItem(at: self.directory.appendingPathComponent(name))
        }
    }

    /// The long and the six-second graph are compiled from the same weight file. When the
    /// compiler copied it unchanged, replace the copy with a clone of the staged weights,
    /// which are themselves a clone of the installed package on the same APFS volume,
    /// so the cached graphs share blocks with the model instead of duplicating 442 MB each.
    /// Returns whether the weights were shared; any failure keeps the compiler's copy.
    @discardableResult
    static func shareWeightBlocks(of compiled: URL, withPackage package: URL) -> Bool {
        let manager = FileManager.default
        let target = compiled.appendingPathComponent("weights/weight.bin")
        let source = package.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        guard (try? Self.filesAreEqual(target, source)) == true else { return false }
        let replacement = compiled.appendingPathComponent("weights/.weight.bin.shared")
        do {
            try manager.copyItem(at: source, to: replacement)
            _ = try manager.replaceItemAt(target, withItemAt: replacement)
            return true
        } catch {
            try? manager.removeItem(at: replacement)
            return false
        }
    }

    static func filesAreEqual(_ first: URL, _ second: URL) throws -> Bool {
        let firstSize = try first.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard firstSize != nil, firstSize == (try second.resourceValues(forKeys: [.fileSizeKey]).fileSize) else { return false }
        let left = try FileHandle(forReadingFrom: first)
        defer { try? left.close() }
        let right = try FileHandle(forReadingFrom: second)
        defer { try? right.close() }
        while true {
            let same = try autoreleasepool { () throws -> Bool? in
                try Task.checkCancellation()
                let a = try left.read(upToCount: 1_048_576) ?? Data()
                let b = try right.read(upToCount: 1_048_576) ?? Data()
                guard a == b else { return false }
                return a.isEmpty ? true : nil
            }
            if let same { return same }
        }
    }
}
