import Foundation

#if arch(arm64)
/// The FluidAudio library compiles Nemotron models into one folder for every app of the user, with one entry per
/// model package. A retry may clear only the entries of this app: an installed FluidVoice keeps its own there.
@available(macOS 14.0, *)
extension NemotronProvider {
    /// Without a model folder the whole cache is one entry, as in FluidVoice.
    nonisolated static func compiledCacheEntries(in cache: URL?, of modelDirectory: URL?) -> [URL] {
        guard let cache else { return [] }
        guard let modelDirectory else { return [cache] }
        return self.requiredFiles.filter { $0.hasSuffix(".mlpackage") }.map {
            cache.appendingPathComponent(self.compiledEntryName(of: modelDirectory.appendingPathComponent($0)), isDirectory: true)
        }
    }

    /// The library keeps this name private (`NemotronStreamingAsrManager.stableCompiledDirectoryName`),
    /// so `NemotronCompiledCacheTests` compares the two.
    private nonisolated static func compiledEntryName(of package: URL) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in package.standardizedFileURL.path.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }
        let name = package.deletingPathExtension().lastPathComponent.replacingOccurrences(of: " ", with: "_")
        return "\(name)-\(String(hash, radix: 16))"
    }
}
#endif
