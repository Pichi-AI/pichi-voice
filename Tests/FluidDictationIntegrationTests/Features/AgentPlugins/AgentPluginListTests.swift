import AppKit
import SwiftUI
import XCTest

@testable import FluidVoice_Debug

/// The list of agents: what it says, and what a press on it does to the agent.
@MainActor
final class AgentPluginListTests: XCTestCase {
    private func model(_ fixture: AgentPluginFixture, answer: AgentPluginProbe.Outcome = .answers) -> AgentPluginListModel {
        AgentPluginListModel(installer: { fixture.installer }, probe: { _ in answer })
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<2_000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: - Presses

    /// A page that is left and opened again shows the same change under way.
    func testEveryPageShowsTheSameState() {
        XCTAssertTrue(AgentPluginList().model === AgentPluginList().model)
    }

    func testSecondPressWhileTheAgentIsBusyDoesNothing() async throws {
        let fixture = try AgentPluginFixture(self)
        let model = self.model(fixture)
        await model.refresh()
        model.connect(.claudeCode)
        model.connect(.claudeCode)
        model.disconnect(.claudeCode)
        XCTAssertEqual(model.changes, [.claudeCode: .connecting])
        await model.settle()
        XCTAssertEqual(model.statuses[.claudeCode], .connected)
        XCTAssertEqual(model.notes[.claudeCode], .startNewChat)
        XCTAssertEqual(model.answer, .answers)
        XCTAssertEqual(fixture.changes("claude").filter { $0.hasPrefix("plugin install") }.count, 1)
        XCTAssertEqual(model.changes, [:])
    }

    /// Both agents read one folder, so the second change starts only after the first has ended.
    func testChangesOfTwoAgentsGoOneAfterAnother() async throws {
        let fixture = try AgentPluginFixture(self)
        let model = self.model(fixture)
        await model.refresh()
        model.connect(.claudeCode)
        await model.settle()
        model.disconnect(.claudeCode)
        model.connect(.codex)
        XCTAssertEqual(model.changes, [.claudeCode: .disconnecting, .codex: .connecting])
        await model.settle()
        XCTAssertEqual(model.statuses[.claudeCode], .notConnected)
        XCTAssertEqual(model.statuses[.codex], .connected)
        XCTAssertTrue(fixture.exists("support/AgentPlugins/marketplace"))
    }

    func testCancelReturnsToNotConnectedAndThenConnectsAgain() async throws {
        let fixture = try AgentPluginFixture(self)
        let model = self.model(fixture)
        await model.refresh()
        try fixture.hang("codex", "plugin add")
        model.connect(.codex)
        try await self.wait("the agent is at work") { fixture.exists("home/codex/hanging") }
        model.cancel(.codex)
        await model.settle()
        XCTAssertEqual(model.statuses[.codex], .notConnected)
        XCTAssertNil(model.notes[.codex])
        XCTAssertFalse(fixture.exists("home/codex/market"))
        try fixture.hang("codex", nil)
        model.connect(.codex)
        await model.settle()
        XCTAssertEqual(model.statuses[.codex], .connected)
    }

    func testRefusalIsShownInTheAgentsWordsUntilTheNextPress() async throws {
        let fixture = try AgentPluginFixture(self)
        let model = self.model(fixture)
        await model.refresh()
        try fixture.refuse("codex", "plugin add")
        model.connect(.codex)
        await model.settle()
        let shown = AgentPluginList.line(for: .codex, status: model.statuses[.codex], change: nil, note: model.notes[.codex], answer: model.answer)
        XCTAssertTrue(shown.text.contains("codex: the change is not allowed here"), shown.text)
        XCTAssertEqual(shown.tone, .attention)
        try fixture.refuse("codex", nil)
        model.connect(.codex)
        XCTAssertNil(model.notes[.codex])
        await model.settle()
        XCTAssertEqual(model.notes[.codex], .startNewChat)
    }

    func testAnswerInTheClaudeWindowIsSeenOnReturn() async throws {
        let fixture = try AgentPluginFixture(self)
        let model = self.model(fixture)
        await model.refresh()
        model.connect(.claudeApp)
        await model.settle()
        XCTAssertEqual(model.notes[.claudeApp], .finishInClaude)
        await model.applicationBecameActive()
        XCTAssertEqual(model.notes[.claudeApp], .finishInClaude, "Nothing was installed yet")

        let folder = "home/Library/Application Support/Claude/Claude Extensions/ours"
        let manifest = try XCTUnwrap(fixture.installer.package().extensionFiles["manifest.json"])
        try fixture.write(String(decoding: manifest, as: UTF8.self), to: folder + "/manifest.json")
        await model.applicationBecameActive()
        XCTAssertEqual(model.statuses[.claudeApp], .connected)
        XCTAssertEqual(model.notes[.claudeApp], .startNewChat)

        model.disconnect(.claudeApp)
        await model.settle()
        XCTAssertEqual(model.notes[.claudeApp], .removeInClaude)
        try fixture.delete(folder)
        await model.applicationBecameActive()
        XCTAssertEqual(model.statuses[.claudeApp], .notConnected)
        XCTAssertNil(model.notes[.claudeApp])
    }

    func testHelperIsAskedOnlyWhileSomeAgentIsConnected() async throws {
        let fixture = try AgentPluginFixture(self)
        let model = self.model(fixture, answer: .silent("no server"))
        await model.refresh()
        XCTAssertNil(model.answer)
        model.connect(.claudeCode)
        await model.settle()
        XCTAssertEqual(model.answer, .silent("no server"))
        model.disconnect(.claudeCode)
        await model.settle()
        XCTAssertNil(model.answer)
    }

    // MARK: - Words

    func testEveryStateSaysOneThing() {
        func line(_ status: AgentPluginStatus?, change: AgentPluginListModel.Change? = nil, note: AgentPluginListModel.Note? = nil,
                  answer: AgentPluginProbe.Outcome? = .answers) -> (text: String, tone: AgentPluginList.Tone) {
            AgentPluginList.line(for: .claudeCode, status: status, change: change, note: note, answer: answer)
        }
        let lines = [
            line(nil), line(.absent), line(.notConnected), line(.connected), line(.connected, answer: nil), line(.connected, note: .startNewChat),
            line(.connected, answer: .silent("reason")), line(.connected, note: .keptEditedSkill("/skill")), line(.needsUpdate),
            line(.foreign("/theirs")), line(.unreadable("unread")), line(.notConnected, note: .failed("refused")),
            line(.notConnected, note: .finishInClaude), line(.connected, note: .removeInClaude),
            line(.connected, change: .updating), line(.notConnected, change: .connecting), line(.connected, change: .disconnecting),
            line(.olderSkill),
        ]
        XCTAssertEqual(Set(lines.map(\.text)).count, lines.count)
        XCTAssertFalse(lines.contains { $0.text.isEmpty })
        // Green only when the plugin is there and really answers.
        XCTAssertEqual(lines.indices.filter { lines[$0].tone == .good }, [3, 5])
        XCTAssertEqual(lines.indices.filter { lines[$0].tone == .attention }, [6, 8, 9, 10, 11])
        XCTAssertTrue(lines[6].text.contains("reason"))
        XCTAssertTrue(lines[9].text.contains("/theirs"))
    }

    // MARK: - The page

    /// The real list, the real installer and a stand-in for the agent: a click connects it and a second click takes it away.
    func testSwitchConnectsAndDisconnectsTheAgent() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try AgentPluginFixture(self, agents: [.codex])
        let model = self.model(fixture)
        let view = NSHostingView(rootView: AgentPluginList(model: model).appTheme(.dark).frame(width: 640, height: 320))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        try await self.wait("the agent has answered") { model.statuses.count == AgentPluginHost.allCases.count }
        view.layoutSubtreeIfNeeded()

        func texts() -> [String] { AccessibilityTree.texts(under: view) }
        func shows(_ text: String) async throws { try await self.wait("\(text) in \(texts())") { texts().contains { $0.contains(text) } } }
        try await shows(AgentPluginList.absence([.claudeCode, .claudeApp], nothingElse: false))
        XCTAssertNil(AccessibilityTree.element("agentPlugin.claudeCode", under: view), "An agent that is not here takes no row")

        try XCTUnwrap(self.control(in: view)).performClick(nil)
        try await self.wait("connected") { model.statuses[.codex] == .connected && model.changes.isEmpty }
        try await shows(AgentPluginList.line(for: .codex, status: .connected, change: nil, note: .startNewChat, answer: .answers).text)
        XCTAssertTrue(fixture.exists("home/codex/market"))

        view.layoutSubtreeIfNeeded()
        try XCTUnwrap(self.control(in: view)).performClick(nil)
        try await self.wait("disconnected") { model.statuses[.codex] == .notConnected && model.changes.isEmpty }
        XCTAssertFalse(fixture.exists("home/codex/market"))
    }

    /// The first thing a person with the older skill sees: the agent does read meetings, and both ways on are there.
    func testOlderSkillIsShownAndRemovedWithItsButton() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try AgentPluginFixture(self, agents: [.claudeCode])
        try FluidServeSkillInstaller.install(for: .claudeCode, toolPath: "/tool", home: fixture.environment.home)
        let model = self.model(fixture)
        let view = NSHostingView(rootView: AgentPluginList(model: model).appTheme(.dark).environment(\.locale, AppLocalization.locale)
            .frame(width: 640, height: 320))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        try await self.wait("the skill is found") { model.statuses[.claudeCode] == .olderSkill }
        view.layoutSubtreeIfNeeded()
        let line = AgentPluginList.line(for: .claudeCode, status: .olderSkill, change: nil, note: nil, answer: nil).text
        try await self.wait("the row says so") { AccessibilityTree.texts(under: view).contains { $0.contains(line) } }
        XCTAssertEqual(self.control(in: view)?.state, .off, "The switch still connects the plugin")

        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element("agentPlugin.claudeCode.removeSkill", under: view)))
        try await self.wait("removed") { model.statuses[.claudeCode] == .notConnected && model.changes.isEmpty }
        XCTAssertFalse(fixture.exists("home/.claude/skills/pichimeet/SKILL.md"))
        XCTAssertEqual(fixture.changes("claude"), [], "The agent itself was not changed")
    }

    private func control(in view: NSView) -> NSSwitch? {
        (view as? NSSwitch) ?? view.subviews.lazy.compactMap(self.control).first
    }
}
