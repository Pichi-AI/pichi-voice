import AppKit
import Foundation

nonisolated enum AgentPluginStatus: Equatable, Sendable {
    /// The agent is not on this Mac.
    case absent
    case notConnected
    /// No plugin, but the older `pichimeet` skill is there as the app wrote it, and the agent reads meetings through it.
    case olderSkill
    case connected
    /// Connected, but by an older plugin or for an app that has since moved.
    case needsUpdate
    /// The name is taken by a plugin from this place. It is left alone.
    case foreign(String)
    /// The agent could not say what it has installed.
    case unreadable(String)

    /// Whether the agent has our plugin, whatever its age.
    var isInstalled: Bool { self == .connected || self == .needsUpdate }
}

nonisolated enum AgentPluginError: LocalizedError, Equatable {
    case notInThisBuild
    case agentMissing(String)
    case foreign(String)
    case refused(agent: String, message: String)
    case timedOut(String)
    case unreadable(String)
    case notConfirmed(String)

    var errorDescription: String? {
        switch self {
        case .notInThisBuild: AppBrand.text("This build of FluidVoice does not include the plugin for AI agents.")
        case let .agentMissing(agent): AppLocalization.format("%@ is no longer on this Mac.", agent)
        case let .foreign(place): AppBrand.format("Another FluidVoice plugin is already connected from %@. It was left untouched.", place)
        case let .refused(agent, message): message.isEmpty
            ? AppLocalization.format("%@ refused the change and gave no reason.", agent)
            : AppLocalization.format("%1$@ refused the change: %2$@", agent, message)
        case let .timedOut(agent): AppLocalization.format("%@ did not answer in time. Try again.", agent)
        case let .unreadable(agent): AppLocalization.format("%@ gave an answer that could not be read. Update it and try again.", agent)
        case let .notConfirmed(agent): AppLocalization.format("%@ did not keep the change. Nothing was confirmed.", agent)
        }
    }
}

/// Connects Pichi Voice to an AI agent through the agent's own commands, and never by editing the agent's settings.
/// Every change is read back from the agent before it counts as done.
nonisolated struct AgentPluginInstaller: Sendable {
    /// The names inside the agents: the plugin and the marketplace it comes from.
    static let name = "pichi-voice"
    static let pluginID = "\(name)@\(name)"

    /// What a finished change left for the person to do or know.
    enum Outcome: Equatable, Sendable {
        case done
        /// The Claude app shows its own window and the person answers there.
        case continueInClaude
        /// Connected, and the older `pichimeet` skill stays because the person changed it.
        case keptEditedSkill(String)
    }

    var environment: AgentPluginEnvironment
    /// Opens a file with an app, or only the app when there is no file.
    var open: @Sendable (_ file: URL?, _ app: URL) async throws -> Void = Self.openWithWorkspace
    var timeout: TimeInterval = 60

    // MARK: - State

    func status(of host: AgentPluginHost) async -> AgentPluginStatus {
        do {
            let status = try await self.readStatus(of: host)
            guard status == .notConnected, let agent = host.legacySkillAgent,
                  AgentPluginLegacySkill.isUntouched(for: agent, home: self.environment.home) else { return status }
            return .olderSkill
        } catch let error as AgentPluginError { return .unreadable(error.localizedDescription) }
        catch { return .unreadable(error.localizedDescription) }
    }

    private func readStatus(of host: AgentPluginHost) async throws -> AgentPluginStatus {
        guard host != .claudeApp else { return self.claudeAppStatus() }
        guard let program = self.environment.program(for: host) else { return .absent }
        if let place = try await self.marketplace(of: host, program), !self.isOurs(place), Self.exists(place) { return .foreign(place) }
        let plugins = try await self.plugins(of: host, program)
        guard let plugin = plugins.first(where: { $0.id == Self.pluginID }) else {
            if let other = plugins.first(where: { $0.id.hasPrefix(Self.name + "@") }) { return .foreign(other.id) }
            return .notConnected
        }
        guard plugin.isEnabled else { return .notConnected }
        guard let folder = plugin.folder, let package = try? self.package() else { return .needsUpdate }
        return AgentPluginPackage.matches(package.plugin, in: folder) ? .connected : .needsUpdate
    }

    private struct Plugin {
        var id: String
        var isEnabled: Bool
        /// Where the agent reads the plugin from.
        var folder: URL?
    }

    private func plugins(of host: AgentPluginHost, _ program: URL) async throws -> [Plugin] {
        let answer = try await self.ask(host, program, ["plugin", "list", "--json"])
        if host == .claudeCode {
            guard let list = answer as? [[String: Any]] else { throw AgentPluginError.unreadable(host.displayName) }
            return list.compactMap { entry in
                // Installed for the person, not for one project.
                guard let id = entry["id"] as? String, entry["scope"] as? String == "user" else { return nil }
                let folder = entry["readFromFolder"] as? String ?? entry["installPath"] as? String
                return Plugin(id: id, isEnabled: entry["enabled"] as? Bool ?? true, folder: folder.map { URL(fileURLWithPath: $0) })
            }
        }
        guard let list = (answer as? [String: Any])?["installed"] as? [[String: Any]] else { throw AgentPluginError.unreadable(host.displayName) }
        return list.compactMap { entry in
            guard let id = entry["pluginId"] as? String else { return nil }
            let folder = (entry["version"] as? String).map {
                self.environment.codexHome.appendingPathComponent("plugins/cache/\(Self.name)/\(Self.name)/\($0)", isDirectory: true)
            }
            return Plugin(id: id, isEnabled: entry["enabled"] as? Bool ?? true, folder: id == Self.pluginID ? folder : nil)
        }
    }

    /// Where the agent's marketplace `pichi-voice` comes from, or nil when it has none.
    private func marketplace(of host: AgentPluginHost, _ program: URL) async throws -> String? {
        let answer = try await self.ask(host, program, ["plugin", "marketplace", "list", "--json"])
        let list = host == .claudeCode ? answer : (answer as? [String: Any])?["marketplaces"] as Any
        guard let list = list as? [[String: Any]] else { throw AgentPluginError.unreadable(host.displayName) }
        guard let entry = list.first(where: { $0["name"] as? String == Self.name }) else { return nil }
        for key in ["path", "root", "repo", "url", "installLocation"] {
            if let place = entry[key] as? String { return place }
        }
        return Self.name
    }

    private func isOurs(_ place: String) -> Bool {
        URL(fileURLWithPath: place).resolvingSymlinksInPath().path == self.environment.marketplace.resolvingSymlinksInPath().path
    }

    /// A folder that is gone holds nobody's plugin, so its name can be taken over. Anything else counts as there:
    /// a repository, or a folder on a disk that is not connected now.
    private static func exists(_ place: String) -> Bool {
        guard place.hasPrefix("/"), !FileManager.default.fileExists(atPath: place) else { return true }
        let parts = URL(fileURLWithPath: place).pathComponents
        return parts.count > 2 && parts[1] == "Volumes" && !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2])
    }

    // MARK: - Changes

    /// Connects the agent, or brings its plugin up to date.
    func connect(_ host: AgentPluginHost) async throws -> Outcome {
        let package = try self.package()
        if host == .claudeApp { return try await self.offerExtension(package) }
        guard let program = self.environment.program(for: host) else { throw AgentPluginError.agentMissing(host.displayName) }
        let before = try await self.readStatus(of: host)
        if case let .foreign(place) = before { throw AgentPluginError.foreign(place) }
        // A plugin that the person turned off is theirs to keep as well.
        let hadPlugin = try await self.plugins(of: host, program).contains { $0.id == Self.pluginID }
        do {
            if !AgentPluginPackage.matches(package.marketplace, in: self.environment.marketplace) {
                try AgentPluginPackage.write(package.marketplace, to: self.environment.marketplace)
            }
            try await self.install(host, program)
        } catch {
            // Half a connection is worse than none. An update that failed leaves the plugin that was there.
            if !hadPlugin { await self.withoutCancellation { await self.takeBack(host, program) } }
            throw error
        }
        self.remember(host, connected: true)
        guard let agent = host.legacySkillAgent, let edited = AgentPluginLegacySkill.retire(for: agent, home: self.environment.home) else { return .done }
        return .keptEditedSkill(edited)
    }

    private func install(_ host: AgentPluginHost, _ program: URL) async throws {
        let place = try await self.marketplace(of: host, program)
        if place.map(self.isOurs) != true {
            try await self.withoutCancellation {
                if place != nil { try await self.tell(host, program, ["plugin", "marketplace", "remove", Self.name]) }
                try await self.tell(host, program, ["plugin", "marketplace", "add", self.environment.marketplace.path])
            }
        }
        try await self.tell(host, program, self.installArguments(host))
        if try await self.readStatus(of: host) == .connected { return }
        // An agent that keeps a copy by version number takes changed files only after a removal.
        // Between the two there is no plugin at all, so a press on Cancel waits and a refusal is not taken at once.
        try await self.withoutCancellation {
            try await self.tell(host, program, self.removeArguments(host))
            do { try await self.tell(host, program, self.installArguments(host)) }
            catch { try await self.tell(host, program, self.installArguments(host)) }
        }
        guard try await self.readStatus(of: host) == .connected else { throw AgentPluginError.notConfirmed(host.displayName) }
    }

    func disconnect(_ host: AgentPluginHost) async throws -> Outcome {
        if host == .claudeApp {
            // Claude lets only the person remove an extension.
            guard let app = self.environment.claudeApp else { throw AgentPluginError.agentMissing(host.displayName) }
            try await self.open(nil, app)
            return .continueInClaude
        }
        guard let program = self.environment.program(for: host) else { throw AgentPluginError.agentMissing(host.displayName) }
        if case let .foreign(place) = try await self.readStatus(of: host) { throw AgentPluginError.foreign(place) }
        // Once started, a removal runs to its end: stopping between its two steps would leave a plugin without its source.
        return try await self.withoutCancellation {
            if try await self.plugins(of: host, program).contains(where: { $0.id == Self.pluginID }) {
                try await self.tell(host, program, self.removeArguments(host))
            }
            if try await self.marketplace(of: host, program) != nil {
                try await self.tell(host, program, ["plugin", "marketplace", "remove", Self.name])
            }
            guard try await self.readStatus(of: host) == .notConnected else { throw AgentPluginError.notConfirmed(host.displayName) }
            self.remember(host, connected: false)
            await self.removeUnusedFiles()
            return .done
        }
    }

    /// Takes away the older skill without connecting the plugin. One that a person changed stays, as everywhere.
    func removeOlderSkill(_ host: AgentPluginHost) throws -> Outcome {
        guard let agent = host.legacySkillAgent, AgentPluginLegacySkill.isUntouched(for: agent, home: self.environment.home) else { return .done }
        try FluidServeSkillInstaller.remove(for: agent, home: self.environment.home)
        return .done
    }

    private func takeBack(_ host: AgentPluginHost, _ program: URL) async {
        _ = try? await self.tell(host, program, self.removeArguments(host))
        _ = try? await self.tell(host, program, ["plugin", "marketplace", "remove", Self.name])
        await self.removeUnusedFiles()
    }

    /// Both agents read the same folder, so it goes only when neither knows it. An agent that does not answer keeps it.
    private func removeUnusedFiles() async {
        for host in [AgentPluginHost.claudeCode, .codex] {
            guard let program = self.environment.program(for: host) else {
                // Connected earlier and not found now: perhaps only its program moved.
                if FileManager.default.fileExists(atPath: self.mark(host).path) { return }
                continue
            }
            do {
                if try await self.marketplace(of: host, program).map(self.isOurs) == true { return }
            } catch { return }
        }
        try? FileManager.default.removeItem(at: self.environment.marketplace)
    }

    /// The app's own mark that it connected this agent, for the time when the agent cannot be asked.
    private func mark(_ host: AgentPluginHost) -> URL {
        self.environment.folder.appendingPathComponent("connected-" + host.rawValue)
    }

    private func remember(_ host: AgentPluginHost, connected: Bool) {
        if connected { try? Data().write(to: self.mark(host)) } else { try? FileManager.default.removeItem(at: self.mark(host)) }
    }

    private func installArguments(_ host: AgentPluginHost) -> [String] {
        host == .claudeCode ? ["plugin", "install", Self.pluginID, "--scope", "user"] : ["plugin", "add", Self.pluginID]
    }

    private func removeArguments(_ host: AgentPluginHost) -> [String] {
        host == .claudeCode ? ["plugin", "uninstall", Self.pluginID, "--scope", "user"] : ["plugin", "remove", Self.pluginID]
    }

    private func withoutCancellation<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async rethrows -> T {
        // The new task does not inherit the cancellation of the one that waits for it.
        let task = Task { () -> Result<T, any Error> in
            do { return try await .success(work()) } catch { return .failure(error) }
        }
        return try await { try await task.value.get() }()
    }

    // MARK: - The Claude app

    /// Claude keeps extensions in its own folder, each with the manifest it was installed from.
    private func claudeAppStatus() -> AgentPluginStatus {
        guard self.environment.claudeApp != nil else { return .absent }
        let extensions = self.environment.claudeAppData.appendingPathComponent("Claude Extensions", isDirectory: true)
        var foreign: AgentPluginStatus?
        for id in (try? FileManager.default.contentsOfDirectory(atPath: extensions.path)) ?? [] {
            let folder = extensions.appendingPathComponent(id)
            guard let manifest = Self.object(at: folder.appendingPathComponent("manifest.json")), manifest["name"] as? String == Self.name else { continue }
            let command = Self.command(in: manifest)
            guard command?.hasSuffix("/Contents/Helpers/" + FluidServeMeetings.toolName) == true else {
                foreign = .foreign(folder.path)
                continue
            }
            let settings = Self.object(at: self.environment.claudeAppData.appendingPathComponent("Claude Extensions Settings/\(id).json"))
            if settings?["isEnabled"] as? Bool == false { return .notConnected }
            let expected = (try? self.package())?.extensionFiles["manifest.json"].flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let isCurrent = command == expected.flatMap(Self.command) && manifest["version"] as? String == expected?["version"] as? String
            return isCurrent ? .connected : .needsUpdate
        }
        return foreign ?? .notConnected
    }

    private static func command(in manifest: [String: Any]) -> String? {
        ((manifest["server"] as? [String: Any])?["mcp_config"] as? [String: Any])?["command"] as? String
    }

    private static func object(at file: URL) -> [String: Any]? {
        (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Packs the extension and hands it to Claude, which asks the person before it installs anything.
    private func offerExtension(_ package: AgentPluginPackage) async throws -> Outcome {
        guard let app = self.environment.claudeApp else { throw AgentPluginError.agentMissing(AgentPluginHost.claudeApp.displayName) }
        if case let .foreign(place) = self.claudeAppStatus() { throw AgentPluginError.foreign(place) }
        let folder = self.environment.folder.appendingPathComponent("claude-app", isDirectory: true)
        try AgentPluginPackage.write(package.extensionFiles, to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = self.environment.folder.appendingPathComponent(AppBrand.appName.replacingOccurrences(of: "/", with: "-") + ".mcpb")
        try? FileManager.default.removeItem(at: file)
        let packed = try await AgentCommand.run(
            URL(fileURLWithPath: "/usr/bin/ditto"), ["-c", "-k", "--norsrc", folder.path, file.path], environment: [:], timeout: self.timeout
        )
        guard packed.status == 0 else { throw AgentPluginError.refused(agent: "ditto", message: packed.message) }
        try await self.open(file, app)
        return .continueInClaude
    }

    private static func openWithWorkspace(_ file: URL?, _ app: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        if let file {
            _ = try await NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration)
        } else {
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        }
    }

    // MARK: - Commands

    func package() throws -> AgentPluginPackage {
        guard let package = self.environment.package, let helper = self.environment.helper,
              FileManager.default.fileExists(atPath: package.path) else { throw AgentPluginError.notInThisBuild }
        return try AgentPluginPackage(package: package, helper: helper)
    }

    @discardableResult
    private func tell(_ host: AgentPluginHost, _ program: URL, _ arguments: [String]) async throws -> AgentCommand.Result {
        let result: AgentCommand.Result
        do {
            result = try await AgentCommand.run(program, arguments, environment: self.environment.variables(for: program), timeout: self.timeout)
        } catch AgentCommand.Failure.timedOut { throw AgentPluginError.timedOut(host.displayName) }
        catch let AgentCommand.Failure.couldNotStart(message) { throw AgentPluginError.refused(agent: host.displayName, message: message) }
        guard result.status == 0 else { throw AgentPluginError.refused(agent: host.displayName, message: result.message) }
        return result
    }

    private func ask(_ host: AgentPluginHost, _ program: URL, _ arguments: [String]) async throws -> Any {
        let result = try await self.tell(host, program, arguments)
        guard let answer = try? JSONSerialization.jsonObject(with: result.output) else { throw AgentPluginError.unreadable(host.displayName) }
        return answer
    }
}
