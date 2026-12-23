import AppKit
import Foundation

/// An AI agent that Pichi Voice can connect itself to.
nonisolated enum AgentPluginHost: String, CaseIterable, Identifiable, Sendable {
    /// Claude Code in the terminal and the Code tab of the Claude app: one set of plugins.
    case claudeCode
    /// Ordinary chats in the Claude app, which take a desktop extension instead of a plugin.
    case claudeApp
    /// Codex in the terminal and in the ChatGPT app: one set of plugins.
    case codex

    var id: String { self.rawValue }

    /// Product names, never translated.
    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .claudeApp: "Claude"
        case .codex: "Codex"
        }
    }

    /// Where the same agent kept the older `pichimeet` skill.
    var legacySkillAgent: FluidServeSkillInstaller.Agent? {
        switch self {
        case .claudeCode: .claudeCode
        case .codex: .codex
        case .claudeApp: nil
        }
    }
}

/// Everything outside this app that connecting an agent touches, so a test can point all of it at its own folders.
nonisolated struct AgentPluginEnvironment: Sendable {
    /// The person's home folder, where agents and their settings live.
    var home: URL
    /// The app's own folder for the installed copy of the plugin. Agents read it from here.
    var folder: URL
    /// The plugin inside this copy of the app.
    var package: URL?
    /// The helper inside this copy of the app that answers the agents.
    var helper: URL?
    /// The Claude and ChatGPT apps, when they are on this Mac.
    var claudeApp: URL?
    var chatGPTApp: URL?
    /// Folders outside the home folder where a terminal finds its programs.
    var sharedProgramFolders = ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    /// Passed to the agents' programs. `CLAUDE_CONFIG_DIR` and `CODEX_HOME` choose other settings folders.
    var variables: [String: String]

    static func current() -> AgentPluginEnvironment {
        let workspace = NSWorkspace.shared
        return AgentPluginEnvironment(
            home: FileManager.default.homeDirectoryForCurrentUser,
            folder: AppBrand.applicationSupportDirectory.appendingPathComponent("AgentPlugins", isDirectory: true),
            package: Bundle.main.resourceURL?.appendingPathComponent("PichiAgentPlugins", isDirectory: true),
            helper: FluidServeSkillInstaller.bundledToolURL(),
            claudeApp: workspace.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop"),
            chatGPTApp: workspace.urlForApplication(withBundleIdentifier: "com.openai.codex"),
            variables: ProcessInfo.processInfo.environment
        )
    }

    /// The agent's program, or nil when the agent is not on this Mac. An app started from the Dock does not get the
    /// terminal's PATH, so the usual places are checked, then the copy that the agent's own app brings.
    func program(for host: AgentPluginHost) -> URL? {
        let name: String
        var last: [URL]
        switch host {
        case .claudeApp:
            return nil
        case .claudeCode:
            name = "claude"
            last = [self.home.appendingPathComponent(".claude/local/claude")] + self.claudeAppPrograms()
        case .codex:
            name = "codex"
            last = [self.codexHome.appendingPathComponent("packages/standalone/current/bin/codex")]
            if let app = self.chatGPTApp { last.append(app.appendingPathComponent("Contents/Resources/codex-cli/bin/codex")) }
        }
        let folders = [".local/bin", ".npm-global/bin", ".bun/bin", ".volta/bin"].map { self.home.appendingPathComponent($0) }
            + self.sharedProgramFolders
            + Self.newestFirst(in: self.home.appendingPathComponent(".nvm/versions/node")).map { $0.appendingPathComponent("bin") }
        return (folders.map { $0.appendingPathComponent(name) } + last).first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// The Claude app downloads Claude Code to `claude-code/<version>/[<build>/]claude.app`.
    private func claudeAppPrograms() -> [URL] {
        let inside = "claude.app/Contents/MacOS/claude"
        return Self.newestFirst(in: self.claudeAppData.appendingPathComponent("claude-code")).flatMap { version in
            [version.appendingPathComponent(inside)] + Self.newestFirst(in: version).map { $0.appendingPathComponent(inside) }
        }
    }

    private static func newestFirst(in folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { folder.appendingPathComponent($0, isDirectory: true) }
    }

    /// Variables for the agent's program: a script installed through npm also needs `node` from the same folder.
    func variables(for program: URL) -> [String: String] {
        var result = self.variables
        let folders = [program.deletingLastPathComponent().path] + self.sharedProgramFolders.map(\.path) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        result["PATH"] = folders.joined(separator: ":")
        result["HOME"] = self.home.path
        return result
    }

    var codexHome: URL {
        if let path = self.variables["CODEX_HOME"], path.hasPrefix("/") { return URL(fileURLWithPath: path, isDirectory: true) }
        return self.home.appendingPathComponent(".codex", isDirectory: true)
    }

    var claudeAppData: URL { self.home.appendingPathComponent("Library/Application Support/Claude", isDirectory: true) }
    /// The folder that Claude Code and Codex know as the marketplace `pichi-voice`.
    var marketplace: URL { self.folder.appendingPathComponent("marketplace", isDirectory: true) }
}
