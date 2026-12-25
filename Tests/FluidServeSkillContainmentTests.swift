import Darwin
import Foundation

/// Retiring the `pichimeet` skill that earlier builds wrote must touch only a file the app wrote itself,
/// and must never follow a link, wait on a pipe or overwrite what somebody else put there.
@main
struct FluidServeSkillContainmentTests {
    static func main() throws {
        let manager = FileManager.default
        guard let physical = realpath(manager.temporaryDirectory.path, nil) else { fatalError("Missing fixture parent") }
        defer { free(physical) }
        let base = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("pichi-skill-fixture-" + UUID().uuidString)
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        let agent = FluidServeSkillInstaller.Agent.codex
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, reason); checks += 1 }
        func home(_ name: String) throws -> URL {
            let url = base.appendingPathComponent(name)
            try manager.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func ownedDocument(_ body: String) -> Data {
            Data("---\nname: pichimeet\n---\n\(FluidServeSkillInstaller.marker)\n\n\(body)\n".utf8)
        }
        func write(_ data: Data, name: String, in home: URL) throws -> URL {
            let file = FluidServeSkillInstaller.skillFile(for: agent, home: home, name: name)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
            return file
        }
        func refuses(_ home: URL) {
            do { try FluidServeSkillInstaller.remove(for: agent, home: home); preconditionFailure("Remove changed an unsafe target") } catch { checks += 1 }
        }

        // A skill the app wrote is taken away, and its bytes stay recoverable beside it.
        let valid = try home("valid")
        let owned = ownedDocument("Current text.")
        let validFile = try write(owned, name: FluidServeSkillInstaller.skillName, in: valid)
        try FluidServeSkillInstaller.remove(for: agent, home: valid)
        check(!manager.fileExists(atPath: validFile.path), "Removal revokes the discoverable skill")
        let recoveries = try manager.contentsOfDirectory(at: validFile.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        check(recoveries.count == 1, "Removal retains one recoverable entry")
        check(try Data(contentsOf: recoveries[0]) == owned, "Removed document bytes are recoverable")
        try FluidServeSkillInstaller.remove(for: agent, home: valid)
        checks += 1

        // The copy an earlier build left under the old name goes with it.
        let renamed = try home("renamed")
        let oldFile = try write(ownedDocument("Old text."), name: FluidServeSkill.legacyName, in: renamed)
        try FluidServeSkillInstaller.remove(for: agent, home: renamed)
        check(!manager.fileExists(atPath: oldFile.path), "The skill under the old name is retired")

        let foreign = base.appendingPathComponent("foreign")
        try manager.createDirectory(at: foreign, withIntermediateDirectories: true)
        let foreignFile = foreign.appendingPathComponent("SKILL.md")
        let foreignBytes = ownedDocument("Foreign text.")
        try foreignBytes.write(to: foreignFile)
        for (name, destination) in [("dangling-leaf", foreign.appendingPathComponent("missing.md")), ("symlink-leaf", foreignFile)] {
            let root = try home(name)
            let file = FluidServeSkillInstaller.skillFile(for: agent, home: root)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: file, withDestinationURL: destination)
            refuses(root)
            check(try manager.destinationOfSymbolicLink(atPath: file.path) == destination.path, "Foreign symlink is preserved")
            check(try Data(contentsOf: foreignFile) == foreignBytes, "Foreign bytes are untouched")
        }
        for (name, components) in [("agent-dir", [String]()), ("skills-dir", [".codex"]), ("skill-dir", [".codex", "skills"])] {
            let root = try home(name)
            var parent = root
            for component in components { parent.appendPathComponent(component) }
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            let leaf = components.isEmpty ? ".codex" : (components.count == 1 ? "skills" : "pichimeet")
            let link = parent.appendingPathComponent(leaf)
            try manager.createSymbolicLink(at: link, withDestinationURL: foreign)
            refuses(root)
            check(try manager.destinationOfSymbolicLink(atPath: link.path) == foreign.path, "Redirected directory is preserved")
            check(try Data(contentsOf: foreignFile) == foreignBytes, "Redirected foreign directory is never written")
        }
        for name in ["directory-leaf", "fifo-leaf", "hardlink-leaf", "nonutf8-leaf", "oversized-leaf"] {
            let root = try home(name)
            let file = FluidServeSkillInstaller.skillFile(for: agent, home: root)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch name {
            case "directory-leaf": try manager.createDirectory(at: file, withIntermediateDirectories: true)
            case "fifo-leaf": check(mkfifo(file.path, 0o600) == 0, "Synthetic FIFO was created")
            case "hardlink-leaf": try manager.linkItem(at: foreignFile, to: file)
            case "nonutf8-leaf": try Data([0xff, 0xfe]).write(to: file)
            default: try Data(repeating: 0x61, count: 64 * 1024 + 1).write(to: file)
            }
            var before = stat(); check(lstat(file.path, &before) == 0, "Fixture metadata exists")
            refuses(root)
            var after = stat(); check(lstat(file.path, &after) == 0 && before.st_ino == after.st_ino && before.st_mode == after.st_mode && before.st_size == after.st_size, "Nonregular/foreign target identity is preserved")
        }
        check(try Data(contentsOf: foreignFile) == foreignBytes, "All operations preserve the foreign document")
        print("FluidServe skill containment tests: \(checks) checks passed")
    }
}
