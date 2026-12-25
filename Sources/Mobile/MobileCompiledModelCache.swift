import Foundation

/// iOS keeps the device's own form of every Core ML model in the app's cache and makes a new one for
/// each installed version of the app. It never removes those of earlier versions: 45 of them took
/// 10 GB on one iPad. The first launch of a version starts with an empty cache instead; the models
/// that are used are prepared for a new version anyway.
nonisolated enum MobileCompiledModelCache {
    static let folderName = "com.apple.e5rt.e5bundlecache"
    static let versionFileName = "compiled-models-version"
    private static let retiredPrefix = "retired-compiled-models-"

    static var installedVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "", build = info?["CFBundleVersion"] as? String ?? ""
        return "\(version) (\(build))"
    }

    /// Call it before the first model is opened. It only renames, so a launch does not wait for gigabytes
    /// to be removed. Returns what is left to remove, also from a launch that ended early.
    static func retireEarlierVersions(in caches: URL = AppBrand.cachesDirectory, version: String = installedVersion) -> [URL] {
        let manager = FileManager.default
        let mark = caches.appendingPathComponent(self.versionFileName)
        if (try? String(contentsOf: mark, encoding: .utf8)) != version {
            let folder = caches.appendingPathComponent(self.folderName, isDirectory: true)
            var isRetired = true
            if manager.fileExists(atPath: folder.path) {
                let retired = caches.appendingPathComponent(self.retiredPrefix + UUID().uuidString, isDirectory: true)
                isRetired = (try? manager.moveItem(at: folder, to: retired)) != nil
            }
            // Without the mark the next launch tries again.
            if isRetired {
                try? manager.createDirectory(at: caches, withIntermediateDirectories: true)
                try? version.write(to: mark, atomically: true, encoding: .utf8)
            }
        }
        let names = (try? manager.contentsOfDirectory(atPath: caches.path)) ?? []
        return names.filter { $0.hasPrefix(self.retiredPrefix) }.sorted().map { caches.appendingPathComponent($0, isDirectory: true) }
    }

    @discardableResult
    static func remove(_ folders: [URL]) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            for folder in folders { try? FileManager.default.removeItem(at: folder) }
        }
    }
}
