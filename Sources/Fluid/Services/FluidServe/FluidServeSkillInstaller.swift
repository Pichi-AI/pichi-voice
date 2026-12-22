import Darwin
import Foundation

/// Adds or removes the `pichimeet` skill that tells Claude Code and Codex how to call `pichivoice`.
/// It only ever touches the one file it wrote: a skill of the same name from somewhere else is left alone.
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

    enum Status: Equatable {
        /// The tool has never been set up on this Mac.
        case agentNotFound
        case notInstalled
        case installed
        /// Ours, but written by an older build or for an app that has since moved.
        case needsUpdate
        /// A `pichimeet` skill that Pichi Voice did not write.
        case foreign
    }

    enum InstallError: LocalizedError, Equatable {
        case foreignSkill(String)
        case toolMissing
        case recoveryLimit
        /// Our copy under the old name could not be retired, so an agent would list the meetings twice.
        case legacySkillRemains(String)

        var errorDescription: String? {
            switch self {
            case let .foreignSkill(path):
                return AppBrand.format("A different %@ skill is already at %@. FluidVoice left it untouched.", FluidServeSkillInstaller.skillName, path)
            case .toolMissing:
                return AppBrand.format("This build of FluidVoice does not include %@.", FluidServeMeetings.toolName)
            case .recoveryLimit:
                return AppLocalization.text("The skill folder contains too many saved entries. Review and clean up its recovery files before updating the skill.")
            case let .legacySkillRemains(path):
                return AppLocalization.format("The old skill at %@ could not be removed, so agents still see it. Make sure its folder can be changed, then try again.", path)
            }
        }
    }

    /// What a new chat is started with: enough for the agent to pick the skill, and nothing is sent until the user does.
    static let starterPrompt = "Use the \(skillName) skill to list my recent meetings."

    /// A link that opens a new Codex chat with `prompt` typed in but not sent.
    /// The Codex app handles `codex://threads/new`; `mode=codex` picks the agent that reads local skills.
    static func codexNewChatURL(prompt: String = starterPrompt) -> URL? {
        var components = URLComponents()
        components.scheme = "codex"
        components.host = "threads"
        components.path = "/new"
        components.queryItems = [URLQueryItem(name: "prompt", value: prompt), URLQueryItem(name: "mode", value: "codex")]
        return components.url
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
    static let maximumSkillEntries = 128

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

    static func status(for agent: Agent, toolPath: String, home: URL, fileManager: FileManager = .default) -> Status {
        do {
            let root = try FluidServeFileBoundary.Directory.open(home)
            do { _ = try root.child(agent.homeFolderName) }
            catch FluidServeFileBoundary.Rejection.missing { return .agentNotFound }
            let directory: FluidServeFileBoundary.Directory
            do { directory = try self.directory(for: agent, home: home) }
            catch FluidServeFileBoundary.Rejection.missing { return self.hasLegacySkill(for: agent, home: home) ? .needsUpdate : .notInstalled }
            guard let file = try directory.read("SKILL.md", maximumBytes: self.maximumSkillBytes) else {
                return self.hasLegacySkill(for: agent, home: home) ? .needsUpdate : .notInstalled
            }
            let existing = String(data: file.data, encoding: .utf8) ?? ""
            guard FluidServeSkill.isOurs(existing, ownerBundleIdentifier: AppBrand.bundleIdentifier) else { return .foreign }
            guard existing == self.skillDocument(toolPath: toolPath) else { return .needsUpdate }
            // Both copies answer to meetings until the old one is retired, so the update stays on offer.
            return self.hasLegacySkill(for: agent, home: home) ? .needsUpdate : .installed
        } catch FluidServeFileBoundary.Rejection.missing { return .agentNotFound }
        catch { return .foreign }
    }

    static func install(for agent: Agent, toolPath: String, home: URL, fileManager: FileManager = .default) throws {
        let file = self.skillFile(for: agent, home: home)
        do {
            let directory = try self.directory(for: agent, home: home, create: true)
            guard flock(directory.descriptor, LOCK_EX | LOCK_NB) == 0 else { throw InstallError.foreignSkill(file.path) }
            // Reserve one directory entry for atomic preparation. Recoveries are
            // never deleted automatically, so disk growth remains bounded.
            _ = try directory.names(maximumEntries: self.maximumSkillEntries - 1)
            let opened = try directory.read("SKILL.md", maximumBytes: self.maximumSkillBytes)
            if let opened, !FluidServeSkill.isOurs(String(data: opened.data, encoding: .utf8) ?? "", ownerBundleIdentifier: AppBrand.bundleIdentifier) {
                throw InstallError.foreignSkill(file.path)
            }
            let bytes = Data(self.skillDocument(toolPath: toolPath).utf8)
            guard bytes.count <= self.maximumSkillBytes else { throw InstallError.foreignSkill(file.path) }
            try directory.publish(bytes, name: "SKILL.md", replacing: opened)
        } catch FluidServeFileBoundary.Rejection.limitExceeded { throw InstallError.recoveryLimit }
        catch { throw InstallError.foreignSkill(file.path) }
        try self.retireLegacySkill(for: agent, home: home)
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

    /// The command's name before it was renamed. The app still ships it as a symlink so old skills keep working.
    static let legacyToolName = "fv-serve"

    /// Rewrites skills that call this same app's command by its old name. A skill for another copy
    /// of the app (a Dev build, a test host) is left for that copy or the user to update.
    @discardableResult
    static func migrateLegacySkills(toolPath: String, home: URL, fileManager: FileManager = .default) -> [Agent] {
        let legacyPath = URL(fileURLWithPath: toolPath).deletingLastPathComponent()
            .appendingPathComponent(self.legacyToolName, isDirectory: false).path
        let legacyCall = FluidServeSkill.shellQuoted(legacyPath)
        return Agent.allCases.filter { agent in
            // Pichi: a skill an earlier build wrote under the old skill name also calls the old command.
            guard self.status(for: agent, toolPath: toolPath, home: home, fileManager: fileManager) == .needsUpdate,
                  let existing = self.installedText(for: agent, home: home)
                  ?? self.installedText(for: agent, home: home, name: FluidServeSkill.legacyName),
                  existing.contains(legacyCall)
            else { return false }
            return (try? self.install(for: agent, toolPath: toolPath, home: home, fileManager: fileManager)) != nil
        }
    }

    /// Pichi: the installed skill's text through the same bounded no-follow reader as `status`,
    /// in place of the parent's `text(at:)`. Nil when there is none or it cannot be read safely.
    private static func installedText(for agent: Agent, home: URL, name: String = skillName) -> String? {
        guard let directory = try? self.directory(for: agent, home: home, name: name),
              let file = try? directory.read("SKILL.md", maximumBytes: self.maximumSkillBytes) else { return nil }
        return String(data: file.data, encoding: .utf8)
    }

    static func skillDocument(toolPath: String, ownerBundleIdentifier: String = AppBrand.bundleIdentifier, appName: String = AppBrand.appName) -> String {
        FluidServeSkill.document(toolPath: toolPath, ownerBundleIdentifier: ownerBundleIdentifier, appName: appName)
    }
}
