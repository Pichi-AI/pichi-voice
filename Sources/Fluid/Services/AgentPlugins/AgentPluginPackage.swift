import Darwin
import Foundation

/// The plugin as it is installed: the files inside the app, with the path of this copy's helper written in.
nonisolated struct AgentPluginPackage: Sendable {
    static let pluginPath = "plugins/pichi-voice"

    /// Relative path to contents, for the marketplace of Claude Code and Codex and for the extension of the Claude app.
    let marketplace: [String: Data]
    let extensionFiles: [String: Data]

    var plugin: [String: Data] {
        let prefix = Self.pluginPath + "/"
        return Dictionary(uniqueKeysWithValues: self.marketplace.compactMap { path, data in
            path.hasPrefix(prefix) ? (String(path.dropFirst(prefix.count)), data) : nil
        })
    }

    init(package: URL, helper: URL) throws {
        var marketplace = try Self.files(in: package.appendingPathComponent("marketplace"))
        var extensionFiles = try Self.files(in: package.appendingPathComponent("claude-app"))
        try Self.edit(&marketplace, Self.pluginPath + "/.mcp.json") { document in
            guard let servers = document["mcpServers"] as? [String: [String: Any]], !servers.isEmpty else { throw CocoaError(.propertyListReadCorrupt) }
            document["mcpServers"] = servers.mapValues { $0.merging(["command": helper.path]) { _, new in new } }
        }
        try Self.edit(&extensionFiles, "manifest.json") { document in
            guard var server = document["server"] as? [String: Any], var launch = server["mcp_config"] as? [String: Any] else {
                throw CocoaError(.propertyListReadCorrupt)
            }
            launch["command"] = helper.path
            server["mcp_config"] = launch
            document["server"] = server
        }
        self.marketplace = marketplace
        self.extensionFiles = extensionFiles
    }

    private static func edit(_ files: inout [String: Data], _ path: String, _ change: (inout [String: Any]) throws -> Void) throws {
        guard let data = files[path], var document = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try change(&document)
        files[path] = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private static func files(in folder: URL) throws -> [String: Data] {
        let names = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        var result: [String: Data] = [:]
        for name in names where !name.hasSuffix(".DS_Store") {
            let file = folder.appendingPathComponent(name)
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { result[name] = try Data(contentsOf: file) }
        }
        return result
    }

    /// Whether `folder` holds these files. An agent may keep its own notes beside them.
    static func matches(_ files: [String: Data], in folder: URL) -> Bool {
        files.allSatisfy { path, data in (try? Data(contentsOf: folder.appendingPathComponent(path))) == data }
    }

    /// Puts the files at `destination` in one step, so an agent never reads half of them.
    static func write(_ files: [String: Data], to destination: URL) throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let prepared = parent.appendingPathComponent(".preparing-" + UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: prepared) }
        for (path, data) in files {
            let file = prepared.appendingPathComponent(path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        // After a swap the old copy is what `defer` removes.
        let flags = UInt32(manager.fileExists(atPath: destination.path) ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(prepared.path, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
