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
        let shown = AgentPluginList.line(for: model.row(.codex), answer: model.answer)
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

        try self.installExtension(in: fixture)
        await model.applicationBecameActive()
        XCTAssertEqual(model.statuses[.claudeApp], .connected)
        XCTAssertEqual(model.notes[.claudeApp], .startNewChat)

        model.disconnect(.claudeApp)
        await model.settle()
        XCTAssertEqual(model.notes[.claudeApp], .removeInClaude)
        try fixture.delete(Self.extensionFolder)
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

    // MARK: - One Claude

    /// Claude Code and the chats of the Claude app are one row with one switch, and a press on it reaches both.
    func testOneSwitchConnectsAndDisconnectsAllOfClaude() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try AgentPluginFixture(self, agents: [.claudeCode, .claudeApp])
        let model = self.model(fixture)
        let view = try self.host(model)
        try await self.wait("the agent has answered") { model.statuses.count == AgentPluginHost.allCases.count }
        func texts() -> Set<String> { AccessibilityTree.texts(under: view) }
        func shows(_ text: String) async throws {
            try await self.wait("\(text) in \(texts())") { view.layoutSubtreeIfNeeded(); return texts().contains(AppLocalization.text(text)) }
        }
        func press() throws { AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.switches(under: view).first)) }
        try await shows("Chats in the Claude app and Claude Code")
        XCTAssertEqual(AccessibilityTree.switches(under: view).count, 1)

        try press()
        XCTAssertEqual(model.changes, [.claudeCode: .connecting, .claudeApp: .connecting])
        await model.settle()
        XCTAssertEqual(model.statuses[.claudeCode], .connected)
        XCTAssertEqual(fixture.opened.count, 1, "The extension is handed to the Claude app")
        try await shows("Confirm the installation in the Claude window.")

        try self.installExtension(in: fixture)
        await model.applicationBecameActive()
        try await shows("Connected and working. Start a new chat with the agent to use it.")
        XCTAssertEqual(model.row(.claude).offers, [])

        try press()
        XCTAssertEqual(model.changes, [.claudeCode: .disconnecting, .claudeApp: .disconnecting])
        await model.settle()
        XCTAssertEqual(model.statuses[.claudeCode], .notConnected)
        XCTAssertTrue(model.row(.claude).isOn, "The Claude app still has the extension, so the switch does not say off")
        XCTAssertEqual(model.notes[.claudeApp], .removeInClaude)
        XCTAssertEqual(model.row(.claude).offers, [.connectRest([.claudeCode])], "The way back for a person who changes their mind")
        model.connect(.claudeCode)
        XCTAssertNil(model.notes[.claudeApp], "Nothing has to be removed any more")
        await model.settle()
        try await shows("Connected and working. Start a new chat with the agent to use it.")

        try press()
        await model.settle()
        try fixture.delete(Self.extensionFolder)
        await model.applicationBecameActive()
        try await shows("Chats in the Claude app and Claude Code")
        XCTAssertFalse(model.row(.claude).isOn)
    }

    /// Connected in the Claude app by an earlier version of the list: the row says what is missing, and its button adds only that.
    func testAButtonConnectsTheMissingPartOfClaude() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try AgentPluginFixture(self, agents: [.claudeCode, .claudeApp])
        try self.installExtension(in: fixture)
        let model = self.model(fixture)
        let view = try self.host(model)
        try await self.wait("the row with its button") {
            view.layoutSubtreeIfNeeded()
            return AccessibilityTree.texts(under: view).contains(AppLocalization.text("Connected in chats. Claude Code is not connected yet."))
                && AccessibilityTree.element(labeled: AppLocalization.text("Connect"), under: view) != nil
        }
        XCTAssertEqual(AccessibilityTree.switches(under: view).map(AccessibilityTree.isOn), [true])
        XCTAssertEqual(model.row(.claude).offers, [.connectRest([.claudeCode])])

        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(labeled: AppLocalization.text("Connect"), under: view)))
        await model.settle()
        XCTAssertEqual(model.statuses[.claudeCode], .connected)
        XCTAssertEqual(fixture.opened.count, 0, "The Claude app is not asked again")
        XCTAssertEqual(model.row(.claude).offers, [])
    }

    func testARowOffersOneThingAndExplainsIt() {
        func row(_ code: AgentPluginStatus?, _ app: AgentPluginStatus?, note: AgentPluginListModel.Note? = nil) -> AgentPluginRow {
            AgentPluginRow(agent: .claude, parts: [.init(host: .claudeCode, status: code), .init(host: .claudeApp, status: app, note: note)])
        }
        func text(_ row: AgentPluginRow) -> String { AgentPluginList.line(for: row, answer: .answers).text }
        XCTAssertEqual(row(nil, .connected).offers, [])
        XCTAssertFalse(row(nil, .connected).hasSwitch)
        XCTAssertEqual(text(row(nil, .connected)), AppLocalization.text("Checking…"))
        XCTAssertEqual(row(.notConnected, .notConnected).offers, [])
        XCTAssertEqual(row(.connected, .notConnected).offers, [.connectRest([.claudeApp])])
        XCTAssertEqual(text(row(.connected, .notConnected)),
                       AppLocalization.text("Connected in Claude Code. Chats in the Claude app are not connected yet."))
        XCTAssertEqual(row(.unreadable("unread"), .needsUpdate).offers, [.update([.claudeApp])])
        XCTAssertEqual(text(row(.unreadable("unread"), .needsUpdate)), text(row(.needsUpdate, .connected)))
        XCTAssertEqual(row(.unreadable("unread"), .notConnected).offers, [.checkAgain([.claudeCode]), .connectRest([.claudeApp])])
        XCTAssertEqual(row(.unreadable("unread"), .connected).offers, [.checkAgain([.claudeCode])])
        XCTAssertEqual(text(row(.unreadable("unread"), .connected)), "unread")
        XCTAssertFalse(row(.unreadable("unread"), .notConnected).hasSwitch, "Nobody knows that it is off")
        XCTAssertTrue(row(.unreadable("unread"), .connected).hasSwitch)
        XCTAssertFalse(row(.unreadable("unread"), .foreign("/theirs")).hasSwitch)
        XCTAssertTrue(text(row(.connected, .foreign("/theirs"))).contains("/theirs"))
        XCTAssertEqual(row(.connected, .foreign("/theirs")).offers, [])
        XCTAssertEqual(text(AgentPluginRow(agent: .claude, parts: [
            .init(host: .claudeCode, status: .connected, note: .keptEditedSkill("/skill")), .init(host: .claudeApp, status: .notConnected),
        ])), text(row(.connected, .notConnected)), "The line explains the button beside it")
    }

    /// The window of Claude was closed without an answer, and then the person turned the agent off.
    func testANewPressTakesBackWhatTheRowSaidAboutTheLastOne() async throws {
        let fixture = try AgentPluginFixture(self, agents: [.claudeCode, .claudeApp])
        let model = self.model(fixture)
        await model.refresh()
        model.turn(.claude, on: true)
        await model.settle()
        XCTAssertEqual(model.notes[.claudeApp], .finishInClaude)
        model.turn(.claude, on: false)
        await model.settle()
        XCTAssertEqual(model.notes, [:])
        XCTAssertEqual(AgentPluginList.line(for: model.row(.claude), answer: model.answer).text,
                       AppLocalization.text("Chats in the Claude app and Claude Code"))
    }

    /// The Claude app would ask the person something while this app is already closing.
    func testAQuitDoesNotBringUpTheClaudeApp() async throws {
        let fixture = try AgentPluginFixture(self, agents: [.claudeCode, .claudeApp])
        let model = self.model(fixture)
        await model.refresh()
        model.turn(.claude, on: true)
        await model.finishBeforeQuit()
        XCTAssertTrue(fixture.exists("home/claude/plugin"), "The part that needs no answer is finished")
        XCTAssertEqual(fixture.opened.count, 0)
    }

    private static let extensionFolder = "home/Library/Application Support/Claude/Claude Extensions/ours"

    private func installExtension(in fixture: AgentPluginFixture) throws {
        let manifest = try XCTUnwrap(fixture.installer.package().extensionFiles["manifest.json"])
        try fixture.write(String(decoding: manifest, as: UTF8.self), to: Self.extensionFolder + "/manifest.json")
    }

    // MARK: - Words

    func testEveryStateSaysOneThing() {
        func line(_ status: AgentPluginStatus?, change: AgentPluginListModel.Change? = nil, note: AgentPluginListModel.Note? = nil,
                  answer: AgentPluginProbe.Outcome? = .answers) -> (text: String, tone: AgentPluginList.Tone) {
            AgentPluginList.line(for: AgentPluginRow(agent: .claude, parts: [.init(host: .claudeCode, status: status, change: change, note: note)]), answer: answer)
        }
        let lines = [
            line(nil), line(.notConnected), line(.connected), line(.connected, answer: nil), line(.connected, note: .startNewChat),
            line(.connected, answer: .silent("reason")), line(.connected, note: .keptEditedSkill("/skill")), line(.needsUpdate),
            line(.foreign("/theirs")), line(.unreadable("unread")), line(.notConnected, note: .failed("refused")),
            line(.notConnected, note: .finishInClaude), line(.connected, note: .removeInClaude),
            line(.connected, change: .updating), line(.notConnected, change: .connecting), line(.connected, change: .disconnecting),
        ]
        XCTAssertEqual(Set(lines.map(\.text)).count, lines.count)
        XCTAssertFalse(lines.contains { $0.text.isEmpty })
        // Green only when the plugin is there and really answers.
        XCTAssertEqual(lines.indices.filter { lines[$0].tone == .good }, [2, 4])
        XCTAssertEqual(lines.indices.filter { lines[$0].tone == .attention }, [5, 7, 8, 9, 10])
        XCTAssertTrue(lines[5].text.contains("reason"))
        XCTAssertTrue(lines[8].text.contains("/theirs"))
    }

    // MARK: - The page

    /// The real list, the real installer and a stand-in for the agent: a click connects it and a second click takes it away.
    func testSwitchConnectsAndDisconnectsTheAgent() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try AgentPluginFixture(self, agents: [.codex])
        let model = self.model(fixture)
        let view = try self.host(model)
        try await self.wait("the agent has answered") { model.statuses.count == AgentPluginHost.allCases.count }
        view.layoutSubtreeIfNeeded()

        func texts() -> Set<String> { AccessibilityTree.texts(under: view) }
        func shows(_ text: String) async throws { try await self.wait("\(text) in \(texts())") { texts().contains { $0.contains(text) } } }
        try await shows(AgentPluginList.absence([.claude], nothingElse: false))
        XCTAssertNil(AccessibilityTree.element("agentPlugin.claude", under: view), "An agent that is not here takes no row")

        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.switches(under: view).first))
        try await self.wait("connected") { model.statuses[.codex] == .connected && model.changes.isEmpty }
        try await shows(AppLocalization.text("Connected and working. Start a new chat with the agent to use it."))
        XCTAssertTrue(fixture.exists("home/codex/market"))

        view.layoutSubtreeIfNeeded()
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.switches(under: view).first))
        try await self.wait("disconnected") { model.statuses[.codex] == .notConnected && model.changes.isEmpty }
        XCTAssertFalse(fixture.exists("home/codex/market"))
    }

    private func host(_ model: AgentPluginListModel) throws -> NSView {
        let view = NSHostingView(rootView: AgentPluginList(model: model).appTheme(.dark).frame(width: 640, height: 320))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        self.addTeardownBlock { @MainActor in window.close() }
        return view
    }

    private func control(in view: NSView) -> NSSwitch? {
        (view as? NSSwitch) ?? view.subviews.lazy.compactMap(self.control).first
    }
}
