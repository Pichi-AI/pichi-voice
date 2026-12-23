import Foundation
import XCTest

@testable import FluidVoice_Debug

/// Connecting, updating and disconnecting an agent through its own commands.
final class AgentPluginInstallerTests: XCTestCase {
    private let agents: [AgentPluginHost] = [.claudeCode, .codex]
    private let marketplace = "support/AgentPlugins/marketplace"

    private func failure(_ work: () async throws -> AgentPluginInstaller.Outcome) async -> AgentPluginError? {
        do {
            let outcome = try await work()
            XCTFail("Unexpected success: \(outcome)")
            return nil
        } catch { return error as? AgentPluginError }
    }

    // MARK: - The whole way

    func testAgentIsConnectedUpdatedAfterTheAppMovedAndDisconnected() async throws {
        for host in self.agents {
            let fixture = try AgentPluginFixture(self)
            let before = await fixture.installer.status(of: host)
            XCTAssertEqual(before, .notConnected)

            let connected = try await fixture.installer.connect(host)
            XCTAssertEqual(connected, .done)
            let after = await fixture.installer.status(of: host)
            XCTAssertEqual(after, .connected)
            let read = host == .codex ? "codex home/plugins/cache/pichi-voice/pichi-voice/1.0.0/.mcp.json" : self.marketplace + "/plugins/pichi-voice/.mcp.json"
            XCTAssertEqual(try fixture.command(read), fixture.environment.helper?.path)

            fixture.environment.helper = fixture.root.appendingPathComponent("Applications/Pichi Voice.app/Contents/Helpers/pichivoice")
            let moved = await fixture.installer.status(of: host)
            XCTAssertEqual(moved, .needsUpdate)
            _ = try await fixture.installer.connect(host)
            let updated = await fixture.installer.status(of: host)
            XCTAssertEqual(updated, .connected)
            XCTAssertEqual(try fixture.command(read), fixture.environment.helper?.path)

            _ = try await fixture.installer.disconnect(host)
            let gone = await fixture.installer.status(of: host)
            XCTAssertEqual(gone, .notConnected)
            XCTAssertFalse(fixture.exists(self.marketplace))
            XCTAssertFalse(fixture.exists("home/\(host == .codex ? "codex" : "claude")/market"))
        }
    }

    /// Older versions of Claude Code keep a copy by version number and do not notice changed files.
    func testAgentThatKeepsACopyGetsTheChangedFiles() async throws {
        let fixture = try AgentPluginFixture(self)
        try fixture.write("", to: "home/claude/copies")
        _ = try await fixture.installer.connect(.claudeCode)
        fixture.environment.helper = fixture.root.appendingPathComponent("moved/pichivoice")
        _ = try await fixture.installer.connect(.claudeCode)
        let status = await fixture.installer.status(of: .claudeCode)
        XCTAssertEqual(status, .connected)
        XCTAssertEqual(try fixture.command("home/claude/cache/.mcp.json"), fixture.environment.helper?.path)
    }

    func testFilesStayWhileTheOtherAgentReadsThem() async throws {
        let fixture = try AgentPluginFixture(self)
        for host in self.agents { _ = try await fixture.installer.connect(host) }
        _ = try await fixture.installer.disconnect(.claudeCode)
        let codex = await fixture.installer.status(of: .codex)
        XCTAssertEqual(codex, .connected)
        XCTAssertTrue(fixture.exists(self.marketplace))
        _ = try await fixture.installer.disconnect(.codex)
        XCTAssertFalse(fixture.exists(self.marketplace))
    }

    /// An agent that cannot say what it reads may still need the files.
    func testFilesStayWhenTheOtherAgentDoesNotAnswer() async throws {
        let fixture = try AgentPluginFixture(self)
        for host in self.agents { _ = try await fixture.installer.connect(host) }
        try fixture.refuse("codex", "marketplace list")
        _ = try await fixture.installer.disconnect(.claudeCode)
        XCTAssertTrue(fixture.exists(self.marketplace))
    }

    /// The agent's program moved to a place the app does not know, and its plugin still reads the files.
    func testFilesStayWhenTheOtherAgentIsNoLongerFound() async throws {
        let fixture = try AgentPluginFixture(self)
        for host in self.agents { _ = try await fixture.installer.connect(host) }
        try fixture.delete("home/.local/bin/claude")
        _ = try await fixture.installer.disconnect(.codex)
        XCTAssertTrue(fixture.exists(self.marketplace))
    }

    // MARK: - States

    func testPluginTurnedOffInTheAgentCountsAsNotConnectedAndIsTurnedOnAgain() async throws {
        let fixture = try AgentPluginFixture(self)
        _ = try await fixture.installer.connect(.claudeCode)
        try fixture.write("", to: "home/claude/off")
        let off = await fixture.installer.status(of: .claudeCode)
        XCTAssertEqual(off, .notConnected)
        _ = try await fixture.installer.connect(.claudeCode)
        let on = await fixture.installer.status(of: .claudeCode)
        XCTAssertEqual(on, .connected)
    }

    func testAgentThatIsNotOnThisMac() async throws {
        let fixture = try AgentPluginFixture(self, agents: [])
        for host in AgentPluginHost.allCases {
            let status = await fixture.installer.status(of: host)
            XCTAssertEqual(status, .absent)
            let connecting = await self.failure { try await fixture.installer.connect(host) }
            XCTAssertEqual(connecting, .agentMissing(host.displayName))
            let disconnecting = await self.failure { try await fixture.installer.disconnect(host) }
            XCTAssertEqual(disconnecting, .agentMissing(host.displayName))
        }
        XCTAssertFalse(fixture.exists("support"))
    }

    func testAgentsAreFoundWhereTheirInstallersPutThem() throws {
        let fixture = try AgentPluginFixture(self, agents: [])
        let app = "home/Library/Application Support/Claude/claude-code"
        for version in ["2.1.9", "2.1.354"] { try fixture.write("", to: "\(app)/\(version)/build/claude.app/Contents/MacOS/claude", executable: true) }
        XCTAssertEqual(fixture.environment.program(for: .claudeCode)?.path.contains("/2.1.354/"), true)
        try fixture.write("", to: "home/.nvm/versions/node/v24.1.0/bin/claude", executable: true)
        XCTAssertEqual(fixture.environment.program(for: .claudeCode)?.path.contains("/v24.1.0/"), true)

        fixture.environment.chatGPTApp = fixture.root.appendingPathComponent("ChatGPT.app")
        XCTAssertNil(fixture.environment.program(for: .codex))
        try fixture.write("", to: "ChatGPT.app/Contents/Resources/codex-cli/bin/codex", executable: true)
        XCTAssertEqual(fixture.environment.program(for: .codex)?.path.contains("/ChatGPT.app/"), true)
        try fixture.write("not a program", to: "home/.local/bin/codex")
        XCTAssertEqual(fixture.environment.program(for: .codex)?.path.contains("/ChatGPT.app/"), true)
    }

    func testBuildWithoutThePluginSaysSoAndChangesNothing() async throws {
        let fixture = try AgentPluginFixture(self)
        fixture.environment.package = nil
        let error = await self.failure { try await fixture.installer.connect(.claudeCode) }
        XCTAssertEqual(error, .notInThisBuild)
        XCTAssertEqual(fixture.changes("claude"), [])
    }

    func testAnswerThatIsNotUnderstoodIsNotTakenForAnEmptyList() async throws {
        for host in self.agents {
            let fixture = try AgentPluginFixture(self)
            try fixture.write("#!/bin/sh\necho 'A new version is available'\n", to: "home/.local/bin/\(host == .codex ? "codex" : "claude")", executable: true)
            let status = await fixture.installer.status(of: host)
            XCTAssertEqual(status, .unreadable(AgentPluginError.unreadable(host.displayName).localizedDescription))
            let error = await self.failure { try await fixture.installer.connect(host) }
            XCTAssertEqual(error, .unreadable(host.displayName))
        }
    }

    // MARK: - Refusals

    func testRefusedInstallationLeavesNothingBehind() async throws {
        for (host, agent, words) in [(AgentPluginHost.claudeCode, "claude", "plugin install"), (.codex, "codex", "plugin add")] {
            let fixture = try AgentPluginFixture(self)
            try fixture.refuse(agent, words)
            let error = await self.failure { try await fixture.installer.connect(host) }
            XCTAssertEqual(error, .refused(agent: host.displayName, message: "\(agent): the change is not allowed here"))
            XCTAssertFalse(fixture.exists("home/\(agent)/market"))
            XCTAssertFalse(fixture.exists(self.marketplace))
        }
    }

    /// The person had a working plugin; a failed update must not take it away.
    func testRefusedUpdateKeepsThePluginThatWasThere() async throws {
        let fixture = try AgentPluginFixture(self)
        _ = try await fixture.installer.connect(.codex)
        fixture.environment.helper = fixture.root.appendingPathComponent("moved/pichivoice")
        try fixture.refuse("codex", "plugin add")
        _ = await self.failure { try await fixture.installer.connect(.codex) }
        let status = await fixture.installer.status(of: .codex)
        XCTAssertEqual(status, .needsUpdate)
    }

    func testRefusedConnectionKeepsAPluginThatWasTurnedOff() async throws {
        let fixture = try AgentPluginFixture(self)
        _ = try await fixture.installer.connect(.claudeCode)
        try fixture.write("", to: "home/claude/off")
        try fixture.refuse("claude", "plugin install")
        _ = await self.failure { try await fixture.installer.connect(.claudeCode) }
        XCTAssertTrue(fixture.exists("home/claude/plugin"))
        XCTAssertTrue(fixture.exists("home/claude/off"))
        XCTAssertTrue(fixture.exists(self.marketplace))
    }

    /// An agent that keeps a copy has no plugin between the removal and the installation.
    func testUpdateIsTriedAgainAfterTheOldCopyIsGone() async throws {
        let fixture = try AgentPluginFixture(self)
        try fixture.write("", to: "home/claude/copies")
        _ = try await fixture.installer.connect(.claudeCode)
        fixture.environment.helper = fixture.root.appendingPathComponent("moved/pichivoice")
        try fixture.write("", to: "home/claude/flaky")
        _ = try await fixture.installer.connect(.claudeCode)
        let status = await fixture.installer.status(of: .claudeCode)
        XCTAssertEqual(status, .connected)
    }

    func testRefusedRemovalIsReported() async throws {
        let fixture = try AgentPluginFixture(self)
        _ = try await fixture.installer.connect(.claudeCode)
        try fixture.refuse("claude", "plugin uninstall")
        let error = await self.failure { try await fixture.installer.disconnect(.claudeCode) }
        XCTAssertEqual(error, .refused(agent: "Claude Code", message: "claude: the change is not allowed here"))
        let status = await fixture.installer.status(of: .claudeCode)
        XCTAssertEqual(status, .connected)
    }

    func testAgentThatHangsIsStoppedInTime() async throws {
        let fixture = try AgentPluginFixture(self)
        try fixture.hang("codex", "marketplace list")
        var installer = fixture.installer
        installer.timeout = 0.5
        let started = Date()
        let status = await installer.status(of: .codex)
        XCTAssertEqual(status, .unreadable(AgentPluginError.timedOut("Codex").localizedDescription))
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
    }

    // MARK: - Cancellation

    func testCancelledConnectionIsTakenBack() async throws {
        for (host, agent, words) in [(AgentPluginHost.claudeCode, "claude", "plugin install"), (.codex, "codex", "plugin add")] {
            let fixture = try AgentPluginFixture(self)
            try fixture.hang(agent, words)
            let installer = fixture.installer
            let task = Task { try await installer.connect(host) }
            try await self.wait { fixture.exists("home/\(agent)/hanging") }
            task.cancel()
            let result = await task.result
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
            XCTAssertFalse(fixture.exists("home/\(agent)/market"))
            XCTAssertFalse(fixture.exists(self.marketplace))
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    // MARK: - What belongs to others

    func testPluginOfTheSameNameFromElsewhereIsLeftAlone() async throws {
        for (host, agent) in [(AgentPluginHost.claudeCode, "claude"), (.codex, "codex")] {
            let fixture = try AgentPluginFixture(self)
            try fixture.write("mine", to: "someone/note.txt")
            let theirs = fixture.root.appendingPathComponent("someone").path
            try fixture.write(theirs, to: "home/\(agent)/market")
            let status = await fixture.installer.status(of: host)
            XCTAssertEqual(status, .foreign(theirs))
            let connecting = await self.failure { try await fixture.installer.connect(host) }
            XCTAssertEqual(connecting, .foreign(theirs))
            let disconnecting = await self.failure { try await fixture.installer.disconnect(host) }
            XCTAssertEqual(disconnecting, .foreign(theirs))
            XCTAssertEqual(fixture.changes(agent), [])
            XCTAssertEqual(fixture.read("home/\(agent)/market"), theirs)
        }
    }

    /// Another copy of the app was deleted together with its folder, and only its name is left in the agent.
    func testNameLeftByADeletedFolderIsTakenOver() async throws {
        for (host, agent) in [(AgentPluginHost.claudeCode, "claude"), (.codex, "codex")] {
            let fixture = try AgentPluginFixture(self)
            try fixture.write(fixture.root.appendingPathComponent("deleted").path, to: "home/\(agent)/market")
            _ = try await fixture.installer.connect(host)
            let status = await fixture.installer.status(of: host)
            XCTAssertEqual(status, .connected)
        }
    }

    func testPluginOnADiskThatIsNotConnectedIsLeftAlone() async throws {
        for (host, agent) in [(AgentPluginHost.claudeCode, "claude"), (.codex, "codex")] {
            let fixture = try AgentPluginFixture(self)
            let theirs = "/Volumes/No disk \(UUID().uuidString)/plugins"
            try fixture.write(theirs, to: "home/\(agent)/market")
            let error = await self.failure { try await fixture.installer.connect(host) }
            XCTAssertEqual(error, .foreign(theirs))
            XCTAssertEqual(fixture.changes(agent), [])
        }
    }

    // MARK: - The older skill

    private func skill(_ agent: FluidServeSkillInstaller.Agent, _ fixture: AgentPluginFixture) -> URL {
        FluidServeSkillInstaller.skillFile(for: agent, home: fixture.environment.home)
    }

    func testConnectingReplacesTheOlderSkill() async throws {
        for (host, agent) in [(AgentPluginHost.claudeCode, FluidServeSkillInstaller.Agent.claudeCode), (.codex, .codex)] {
            let fixture = try AgentPluginFixture(self)
            try FluidServeSkillInstaller.install(for: agent, toolPath: "/Old/It's here.app/Contents/Helpers/pichivoice", home: fixture.environment.home)
            let outcome = try await fixture.installer.connect(host)
            XCTAssertEqual(outcome, .done)
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.skill(agent, fixture).path))
        }
    }

    func testRefusedConnectionKeepsTheOlderSkill() async throws {
        let fixture = try AgentPluginFixture(self)
        try FluidServeSkillInstaller.install(for: .codex, toolPath: "/tool", home: fixture.environment.home)
        try fixture.refuse("codex", "plugin add")
        _ = await self.failure { try await fixture.installer.connect(.codex) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: self.skill(.codex, fixture).path))
    }

    func testSkillThatAPersonEditedOrWroteStays() async throws {
        let fixture = try AgentPluginFixture(self)
        try FluidServeSkillInstaller.install(for: .claudeCode, toolPath: "/tool", home: fixture.environment.home)
        let file = self.skill(.claudeCode, fixture)
        let edited = try String(contentsOf: file, encoding: .utf8) + "Always answer in verse.\n"
        try Data(edited.utf8).write(to: file)
        let outcome = try await fixture.installer.connect(.claudeCode)
        XCTAssertEqual(outcome, .keptEditedSkill(file.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), edited)

        try fixture.write("someone else's", to: "home/.codex/skills/pichimeet/SKILL.md")
        let codex = try await fixture.installer.connect(.codex)
        XCTAssertEqual(codex, .done)
        XCTAssertEqual(fixture.read("home/.codex/skills/pichimeet/SKILL.md"), "someone else's")
    }

    /// After an update of the app the skill still reads the meetings, although no plugin is there.
    func testUntouchedOlderSkillIsReportedAndCanBeRemoved() async throws {
        for (host, agent) in [(AgentPluginHost.claudeCode, FluidServeSkillInstaller.Agent.claudeCode), (.codex, .codex)] {
            let fixture = try AgentPluginFixture(self)
            try FluidServeSkillInstaller.install(for: agent, toolPath: "/tool", home: fixture.environment.home)
            var status = await fixture.installer.status(of: host)
            XCTAssertEqual(status, .olderSkill)
            XCTAssertEqual(try fixture.installer.removeOlderSkill(host), .done)
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.skill(agent, fixture).path))
            status = await fixture.installer.status(of: host)
            XCTAssertEqual(status, .notConnected)
        }
    }

    func testEditedSkillIsNeitherReportedNorRemoved() async throws {
        let fixture = try AgentPluginFixture(self)
        try FluidServeSkillInstaller.install(for: .claudeCode, toolPath: "/tool", home: fixture.environment.home)
        let file = self.skill(.claudeCode, fixture)
        let edited = try String(contentsOf: file, encoding: .utf8) + "Always answer in verse.\n"
        try Data(edited.utf8).write(to: file)
        let status = await fixture.installer.status(of: .claudeCode)
        XCTAssertEqual(status, .notConnected)
        XCTAssertEqual(try fixture.installer.removeOlderSkill(.claudeCode), .done)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), edited)
    }

    /// A new text of the skill needs its fingerprint in the list, or updating people keep the old skill beside the plugin.
    func testTheSkillThisVersionWritesIsKnown() {
        let text = FluidServeSkill.document(toolPath: "/Any where/pichivoice", ownerBundleIdentifier: AppBrand.bundleIdentifier, appName: "Pichi Voice")
        XCTAssertTrue(AgentPluginLegacySkill.knownTexts.contains(AgentPluginLegacySkill.fingerprint(text) ?? ""))
        XCTAssertNil(AgentPluginLegacySkill.fingerprint("no skill at all"))
    }

    // MARK: - The Claude app

    func testClaudeAppGetsAnExtensionAndThePersonFinishesThere() async throws {
        let fixture = try AgentPluginFixture(self)
        let outcome = try await fixture.installer.connect(.claudeApp)
        XCTAssertEqual(outcome, .continueInClaude)
        let waiting = await fixture.installer.status(of: .claudeApp)
        XCTAssertEqual(waiting, .notConnected)

        // What Claude does after the person agrees: it unpacks the file into its own folder.
        let archive = fixture.root.appendingPathComponent("received.mcpb")
        try XCTUnwrap(XCTUnwrap(fixture.opened.first)).write(to: archive)
        let installed = "home/Library/Application Support/Claude/Claude Extensions/local.mcpb.pichi-ai.pichi-voice"
        let unpacked = try await AgentCommand.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", archive.path, fixture.root.appendingPathComponent(installed).path], environment: [:])
        XCTAssertEqual(unpacked.status, 0)
        XCTAssertTrue(fixture.exists(installed + "/icon.png"))
        let connected = await fixture.installer.status(of: .claudeApp)
        XCTAssertEqual(connected, .connected)

        let settings = "home/Library/Application Support/Claude/Claude Extensions Settings/local.mcpb.pichi-ai.pichi-voice.json"
        try fixture.write(#"{"isEnabled":false}"#, to: settings)
        let off = await fixture.installer.status(of: .claudeApp)
        XCTAssertEqual(off, .notConnected)
        try fixture.write(#"{"isEnabled":true}"#, to: settings)

        fixture.environment.helper = URL(fileURLWithPath: "/Moved/Pichi Voice.app/Contents/Helpers/pichivoice")
        let moved = await fixture.installer.status(of: .claudeApp)
        XCTAssertEqual(moved, .needsUpdate)

        let removal = try await fixture.installer.disconnect(.claudeApp)
        XCTAssertEqual(removal, .continueInClaude)
        XCTAssertEqual(fixture.opened.count, 2)
        XCTAssertNil(try XCTUnwrap(fixture.opened.last))
        XCTAssertTrue(fixture.exists(installed), "Only Claude removes its extensions")
    }

    func testSomeoneElsesClaudeExtensionIsLeftAlone() async throws {
        let fixture = try AgentPluginFixture(self)
        let folder = "home/Library/Application Support/Claude/Claude Extensions/theirs"
        try fixture.write(#"{"name":"pichi-voice","server":{"mcp_config":{"command":"node"}}}"#, to: folder + "/manifest.json")
        let place = fixture.root.appendingPathComponent(folder).path
        let status = await fixture.installer.status(of: .claudeApp)
        XCTAssertEqual(status, .foreign(place))
        let error = await self.failure { try await fixture.installer.connect(.claudeApp) }
        XCTAssertEqual(error, .foreign(place))
        XCTAssertEqual(fixture.opened, [])
    }

    func testOurClaudeExtensionIsFoundBesideOthersOfTheSameName() async throws {
        let fixture = try AgentPluginFixture(self)
        let folder = "home/Library/Application Support/Claude/Claude Extensions/"
        for id in ["a", "b", "c", "x", "y", "z"] {
            try fixture.write(#"{"name":"pichi-voice","server":{"mcp_config":{"command":"node"}}}"#, to: folder + id + "/manifest.json")
        }
        let ours = try XCTUnwrap(fixture.installer.package().extensionFiles["manifest.json"])
        try fixture.write(XCTUnwrap(String(bytes: ours, encoding: .utf8)), to: folder + "ours/manifest.json")
        let status = await fixture.installer.status(of: .claudeApp)
        XCTAssertEqual(status, .connected)
    }

    // MARK: - Does it answer

    func testHelperIsAskedTheWayAnAgentDoes() async throws {
        let fixture = try AgentPluginFixture(self)
        func ask(_ script: String, timeout: TimeInterval = 10) async throws -> AgentPluginProbe.Outcome {
            try fixture.write("#!/bin/sh\n" + script, to: "helper", executable: true)
            return await AgentPluginProbe.run(helper: fixture.root.appendingPathComponent("helper"), variables: [:], timeout: timeout)
        }
        let answers = try await ask("""
        [ "$1" = mcp ] || exit 3
        while read -r line; do case "$line" in
        *'"initialize"'*) echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}';;
        *'"tools'*'list"'*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"list_records"}]}}';;
        esac; done
        """)
        XCTAssertEqual(answers, .answers)
        let refuses = try await ask("echo 'Unknown command: mcp' >&2; exit 64")
        XCTAssertEqual(refuses, .silent("Unknown command: mcp"))
        let empty = try await ask(#"echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}'"#)
        XCTAssertNotEqual(empty, .answers)
        let slow = try await ask("trap '' TERM; while :; do /bin/sleep 0.2; done", timeout: 0.3)
        XCTAssertEqual(slow, .silent(AppBrand.text("FluidVoice did not answer the agents in time.")))
        let missing = await AgentPluginProbe.run(helper: fixture.root.appendingPathComponent("nothing"), variables: [:])
        XCTAssertNotEqual(missing, .answers)
    }
}
