import Darwin
import Foundation

/// Takes away the `pichimeet` skill that earlier builds installed for Claude Code and Codex. The plugin replaced it,
/// and the app no longer writes it. It only ever touches the one file it wrote: a skill of the same name from
/// somewhere else is left alone.
nonisolated enum FluidServeSkillInstaller {
    static let skillName = FluidServeSkill.name
    static var marker: String { FluidServeSkill.marker(ownerBundleIdentifier: AppBrand.bundleIdentifier) }

    enum Agent: String, CaseIterable, Identifiable {
        case claudeCode
        case codex

        var id: String {
            self.rawValue
        }

        var displayName: String {
            switch self {
            case .claudeCode: return "Claude Code"
            case .codex: return "Codex"
            }
        }

        /// Both tools keep personal skills in `<home folder>/skills/<name>/SKILL.md`.
        var homeFolderName: String {
            switch self {
            case .claudeCode: return ".claude"
            case .codex: return ".codex"
            }
        }
    }

    enum InstallError: LocalizedError, Equatable {
        case foreignSkill(String)
        /// Our copy under the old name could not be retired, so an agent would list the meetings twice.
        case legacySkillRemains(String)

        var errorDescription: String? {
            switch self {
            case let .foreignSkill(path):
                return AppBrand.format("A different %@ skill is already at %@. FluidVoice left it untouched.", FluidServeSkillInstaller.skillName, path)
            case let .legacySkillRemains(path):
                return AppLocalization.format("The old skill at %@ could not be removed, so agents still see it. Make sure its folder can be changed, then try again.", path)
            }
        }
    }

    /// The command inside this copy of the app, or nil for a build that does not ship it.
    static func bundledToolURL(bundle: Bundle = .main, fileManager: FileManager = .default) -> URL? {
        let url = bundle.bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
            .appendingPathComponent(FluidServeMeetings.toolName, isDirectory: false)
        return fileManager.isExecutableFile(atPath: url.path) ? url : nil
    }

    static func skillFile(for agent: Agent, home: URL, name: String = skillName) -> URL {
        home.appendingPathComponent(agent.homeFolderName, isDirectory: true)
            .appendingPathComponent("skills", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("SKILL.md", isDirectory: false)
    }

    private static let maximumSkillBytes = 64 * 1024

    private static func directory(for agent: Agent, home: URL, name: String = skillName, create: Bool = false) throws -> FluidServeFileBoundary.Directory {
        let root = try FluidServeFileBoundary.Directory.open(home)
        let agentHome = try root.child(agent.homeFolderName, create: create)
        let skills = try agentHome.child("skills", create: create)
        return try skills.child(name, create: create)
    }

    /// A skill under the name used before the rename that this app wrote. Reported as an update,
    /// so the one button replaces it. Someone else's skill of that name is not ours and is ignored.
    private static func hasLegacySkill(for agent: Agent, home: URL) -> Bool {
        guard let directory = try? self.directory(for: agent, home: home, name: FluidServeSkill.legacyName),
              let file = try? directory.read("SKILL.md", maximumBytes: self.maximumSkillBytes) else { return false }
        return FluidServeSkill.isOurs(String(data: file.data, encoding: .utf8) ?? "", ownerBundleIdentifier: AppBrand.bundleIdentifier)
    }

    /// Removes the skill, and the one an earlier build left under the old name.
    static func remove(for agent: Agent, home: URL, fileManager: FileManager = .default) throws {
        try self.remove(for: agent, home: home, name: self.skillName)
        try self.retireLegacySkill(for: agent, home: home)
    }

    /// The same skill under the old name would list the meetings twice. Someone else's skill of that
    /// name is left alone; a copy of ours that stays behind is reported, never passed over.
    private static func retireLegacySkill(for agent: Agent, home: URL) throws {
        guard self.hasLegacySkill(for: agent, home: home) else { return }
        do { try self.remove(for: agent, home: home, name: FluidServeSkill.legacyName) }
        catch { throw InstallError.legacySkillRemains(self.skillFile(for: agent, home: home, name: FluidServeSkill.legacyName).path) }
    }

    private static func remove(for agent: Agent, home: URL, name: String) throws {
        let file = self.skillFile(for: agent, home: home, name: name)
        do {
            let directory: FluidServeFileBoundary.Directory
            do { directory = try self.directory(for: agent, home: home, name: name) }
            catch FluidServeFileBoundary.Rejection.missing { return }
            guard flock(directory.descriptor, LOCK_EX | LOCK_NB) == 0 else { throw InstallError.foreignSkill(file.path) }
            guard let opened = try directory.read("SKILL.md", maximumBytes: self.maximumSkillBytes) else { return }
            guard FluidServeSkill.isOurs(String(data: opened.data, encoding: .utf8) ?? "", ownerBundleIdentifier: AppBrand.bundleIdentifier),
                  directory.matches("SKILL.md", identity: opened.identity) else { throw InstallError.foreignSkill(file.path) }
            let parked = ".fluidserve-recovery-" + UUID().uuidString
            guard renameatx_np(directory.descriptor, "SKILL.md", directory.descriptor, parked, UInt32(RENAME_EXCL)) == 0 else { throw InstallError.foreignSkill(file.path) }
            let retained = directory.matches(parked, identity: opened.identity)
                ? try? directory.read(parked, maximumBytes: self.maximumSkillBytes) : nil
            guard let retained, retained.identity == opened.identity, retained.data == opened.data else {
                // A raced foreign entry is preserved, never deleted. Restore it
                // only if the original name is still free.
                _ = renameatx_np(directory.descriptor, parked, directory.descriptor, "SKILL.md", UInt32(RENAME_EXCL))
                throw InstallError.foreignSkill(file.path)
            }
            // Removal revokes the agent's discoverable SKILL.md. Keep the
            // parked data and directory for explicit owner-managed recovery.
        } catch { throw InstallError.foreignSkill(file.path) }
    }
}
