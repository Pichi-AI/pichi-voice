import Foundation
import XCTest

@testable import FluidVoice_Debug

/// A home folder of its own with small stand-ins for `claude` and `codex` that keep their state in files.
/// They answer with the same JSON and the same exit codes as Claude Code 2.1.354 and Codex 0.145.0.
final class AgentPluginFixture: @unchecked Sendable {
    let root: URL
    var environment: AgentPluginEnvironment
    /// What was handed to the Claude app: a file, or nil when only the app was opened.
    private let lock = NSLock()
    private var openedFiles: [Data?] = []

    var opened: [Data?] { self.lock.withLock { self.openedFiles } }

    init(_ test: XCTestCase, agents: [AgentPluginHost] = AgentPluginHost.allCases) throws {
        // Without the link /var, which the file boundary of the older skill refuses to follow.
        let temporary = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(temporary) }
        let root = URL(fileURLWithPath: String(cString: temporary)).appendingPathComponent("agent plugins \(UUID().uuidString)", isDirectory: true)
        self.root = root
        let repository = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        self.environment = AgentPluginEnvironment(
            home: root.appendingPathComponent("home", isDirectory: true),
            folder: root.appendingPathComponent("support/AgentPlugins", isDirectory: true),
            package: repository.appendingPathComponent("Integrations/AgentPlugins/PichiAgentPlugins", isDirectory: true),
            helper: root.appendingPathComponent("Pichi Voice.app/Contents/Helpers/pichivoice"),
            claudeApp: agents.contains(.claudeApp) ? root.appendingPathComponent("Claude.app") : nil,
            chatGPTApp: nil,
            sharedProgramFolders: [],
            variables: ["CODEX_HOME": root.appendingPathComponent("codex home").path]
        )
        try FileManager.default.createDirectory(at: self.environment.home, withIntermediateDirectories: true)
        if agents.contains(.claudeCode) { try self.write(Self.claude, to: "home/.local/bin/claude", executable: true) }
        if agents.contains(.codex) { try self.write(Self.codex, to: "home/.local/bin/codex", executable: true) }
        test.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    }

    var installer: AgentPluginInstaller {
        AgentPluginInstaller(environment: self.environment, open: { file, _ in
            let contents = try file.map { try Data(contentsOf: $0) }
            self.lock.withLock { self.openedFiles.append(contents) }
        }, timeout: 20)
    }

    func write(_ text: String, to path: String, executable: Bool = false) throws {
        let file = self.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
    }

    func read(_ path: String) -> String? { try? String(contentsOf: self.root.appendingPathComponent(path), encoding: .utf8) }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: self.root.appendingPathComponent(path).path) }
    func delete(_ path: String) throws { try FileManager.default.removeItem(at: self.root.appendingPathComponent(path)) }

    /// Makes the stand-in fail, or hang, when its arguments contain `words`. Nil makes it behave again.
    func refuse(_ agent: String, _ words: String?) throws { try self.set("refuse", agent, words) }
    func hang(_ agent: String, _ words: String?) throws { try self.set("hang", agent, words) }

    private func set(_ name: String, _ agent: String, _ words: String?) throws {
        if let words { try self.write(words, to: "home/\(agent)/\(name)") } else { try self.delete("home/\(agent)/\(name)") }
    }

    /// The changes asked of an agent, without its questions.
    func changes(_ agent: String) -> [String] {
        (self.read("home/\(agent)/log") ?? "").split(separator: "\n").map(String.init).filter { !$0.contains(" list ") }
    }

    /// The path of the helper that the agent would start.
    func command(_ path: String) throws -> String? {
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: self.root.appendingPathComponent(path))) as? [String: Any])
        let servers = try XCTUnwrap(document["mcpServers"] as? [String: [String: Any]])
        return servers["pichi-records"]?["command"] as? String
    }

    private static func common(_ agent: String) -> String {
        """
        #!/bin/sh
        S="$HOME/\(agent)"; mkdir -p "$S"; echo "$*" >> "$S/log"
        [ -f "$S/refuse" ] && case "$*" in *"$(cat "$S/refuse")"*) echo "working" >&2; echo "\(agent): the change is not allowed here" >&2; exit 1;; esac
        [ -f "$S/hang" ] && case "$*" in *"$(cat "$S/hang")"*) touch "$S/hanging"; exec /bin/sleep 60;; esac

        """
    }

    /// Reads a plugin in place. With a file `copies` it behaves as older versions did and keeps a copy by version.
    /// With a file `flaky` the first installation after a removal fails, and with a file `slow` a removal takes a while.
    private static let claude = AgentPluginFixture.common("claude") + """
        COPY="$S/cache"
        case "$*" in
        "plugin marketplace list --json") if [ -f "$S/market" ]; then printf '[{"name":"pichi-voice","source":"directory","path":"%s"}]' "$(cat "$S/market")"; else echo '[]'; fi;;
        "plugin marketplace add "*) printf %s "$4" > "$S/market";;
        "plugin marketplace remove pichi-voice") rm "$S/market";;
        "plugin list --json") printf '[{"id":"other@builtin","scope":"user","enabled":true}'
          if [ -f "$S/plugin" ]; then
            if [ -f "$S/copies" ]; then F="\\"installPath\\":\\"$COPY\\""; else F="\\"installPath\\":\\"$COPY\\",\\"readFromFolder\\":\\"$(cat "$S/market")/plugins/pichi-voice\\""; fi
            printf ',{"id":"%s","scope":"user","enabled":%s,%s}' "$(cat "$S/plugin")" "$([ -f "$S/off" ] && echo false || echo true)" "$F"
          fi; echo ']';;
        "plugin install pichi-voice@pichi-voice --scope user") [ -f "$S/market" ] || exit 1; [ -f "$S/broken" ] && { rm "$S/broken"; exit 1; }; rm -f "$S/off"
          printf %s "$3" > "$S/plugin"; [ -d "$COPY" ] || cp -R "$(cat "$S/market")/plugins/pichi-voice" "$COPY";;
        "plugin uninstall pichi-voice@pichi-voice --scope user") rm "$S/plugin" && rm -rf "$COPY"; [ -f "$S/flaky" ] && mv "$S/flaky" "$S/broken"
          [ -f "$S/slow" ] && { touch "$S/removed"; /bin/sleep 1; }; true;;
        *) echo "unknown command" >&2; exit 2;;
        esac
        """

    /// Copies a plugin into `CODEX_HOME` on every `plugin add`, and refuses a second marketplace of the same name.
    private static let codex = AgentPluginFixture.common("codex") + """
        COPY="$CODEX_HOME/plugins/cache/pichi-voice/pichi-voice"
        case "$*" in
        "plugin marketplace list --json") printf '{"marketplaces":[{"name":"personal","root":"%s"}' "$HOME"
          [ -f "$S/market" ] && printf ',{"name":"pichi-voice","root":"%s"}' "$(cat "$S/market")"; echo ']}';;
        "plugin marketplace add "*) [ -f "$S/market" ] && { echo "marketplace already exists" >&2; exit 1; }; printf %s "$4" > "$S/market";;
        "plugin marketplace remove pichi-voice") rm -f "$S/market";;
        "plugin list --json") printf '{"installed":['
          [ -d "$COPY/1.0.0" ] && printf '{"pluginId":"pichi-voice@pichi-voice","version":"1.0.0","enabled":true}'; echo '],"available":[]}';;
        "plugin add pichi-voice@pichi-voice") rm -rf "$COPY"; mkdir -p "$COPY"; cp -R "$(cat "$S/market")/plugins/pichi-voice" "$COPY/1.0.0";;
        "plugin remove pichi-voice@pichi-voice") rm -rf "$COPY";;
        *) echo "unknown command" >&2; exit 2;;
        esac
        """
}
