@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Settings > AI Agents, and the application's own history formats as the agent server reads them.
@MainActor
final class PichiAgentAccessTests: XCTestCase {
    private var base: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: SettingsStore!

    override func setUpWithError() throws {
        let physical = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(physical) }
        self.base = URL(fileURLWithPath: String(cString: physical)).appendingPathComponent("PichiAgentAccessTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: self.base, withIntermediateDirectories: true)
        self.suite = "PichiAgentAccessTests-\(UUID().uuidString)"
        self.defaults = try XCTUnwrap(UserDefaults(suiteName: self.suite))
        self.settings = SettingsStore(defaults: self.defaults, initializeDesktop: false)
    }

    override func tearDownWithError() throws {
        self.defaults.removePersistentDomain(forName: self.suite)
        try FileManager.default.removeItem(at: self.base)
    }

    func testEverySwitchStartsOffAndWritesOnlyTheKeyTheServerReads() {
        for kind in PichiAgentRecordKind.allCases {
            XCTAssertFalse(self.settings.isOpenToAgents(kind))
            XCTAssertNil(self.defaults.object(forKey: PichiAgentAccess.key(for: kind)))
            XCTAssertFalse(PrivateProfileDefaults.sharedDeviceKeys.contains(PichiAgentAccess.key(for: kind)), "A consent belongs to one profile")
        }
        for kind in PichiAgentRecordKind.allCases {
            self.settings.setOpenToAgents(kind, true)
            XCTAssertEqual(PichiAgentAccess.openKinds { self.defaults.object(forKey: $0) }, [kind])
            self.settings.setOpenToAgents(kind, false)
            XCTAssertEqual(PichiAgentAccess.openKinds { self.defaults.object(forKey: $0) }, [])
        }
    }

    func testMeetingsSharedBeforeStayTheOnlyOpenKind() {
        self.defaults.set(true, forKey: "FluidServeMeetingAccessEnabled")
        XCTAssertEqual(PichiAgentRecordKind.allCases.filter(self.settings.isOpenToAgents), [.meeting])
    }

    /// The list of agents stands on the same page; what an agent may read is decided only by the switches above it.
    func testConnectingAnAgentOnThePageChangesNoSwitch() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let agents = try self.agents()
        let page = self.host(AgentAccessSettings(settings: self.settings, agents: agents, isPrivateProfile: false))
        await self.settle(page) { agents.statuses[.codex] == .notConnected && AccessibilityTree.element("agentPlugin.codex", under: page) != nil }
        XCTAssertNotNil(AccessibilityTree.element("agentPlugin.codex", under: page))
        self.settings.setOpenToAgents(.dictation, true)
        agents.connect(.codex)
        await agents.settle()
        XCTAssertEqual(agents.statuses[.codex], .connected)
        XCTAssertEqual(PichiAgentRecordKind.allCases.filter(self.settings.isOpenToAgents), [.dictation])
        agents.disconnect(.codex)
        await agents.settle()
        XCTAssertEqual(agents.statuses[.codex], .notConnected)
        XCTAssertEqual(PichiAgentRecordKind.allCases.filter(self.settings.isOpenToAgents), [.dictation])
    }

    func testPressingASwitchOnThePageOpensThatKindAlone() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let page = self.host(AgentAccessSettings(settings: self.settings, agents: try self.agents(), isPrivateProfile: false))
        // Where the text goes is said while everything is still closed, so that a person knows it before deciding.
        let notice = AppLocalization.text("Nothing is open yet: agents you connect can read only what you turn on here. What an agent reads is sent to its developer.")
        await self.settle(page) { AccessibilityTree.texts(under: page).contains(notice) }
        XCTAssertTrue(AccessibilityTree.texts(under: page).contains(notice))
        for kind in PichiAgentRecordKind.allCases {
            let control = try await self.toggle(kind, in: page)
            AccessibilityTree.press(control)
            await self.settle(page) { self.settings.isOpenToAgents(kind) }
            XCTAssertEqual(PichiAgentRecordKind.allCases.filter(self.settings.isOpenToAgents), [kind])
            AccessibilityTree.press(try await self.toggle(kind, in: page))
            await self.settle(page) { !self.settings.isOpenToAgents(kind) }
            XCTAssertFalse(self.settings.isOpenToAgents(kind))
        }
    }

    // MARK: - Turning on the local API for file transcriptions

    private func pressTurnOn(started: inout Int, open: Bool, kind: PichiAgentRecordKind = .transcription, privateProfile: Bool,
                             apiOn: Bool) async throws -> (shown: Bool, texts: Set<String>) {
        self.settings.setOpenToAgents(kind, open)
        self.settings.localAPIEnabled = apiOn
        var count = 0
        let page = self.host(AgentAccessSettings(settings: self.settings, agents: try self.agents(), isPrivateProfile: privateProfile,
                                                 startLocalAPI: { count += 1 }))
        await self.settle(page) { !AccessibilityTree.switches(under: page).isEmpty }
        let button = AccessibilityTree.element("agent-access-local-api", under: page)
        let texts = AccessibilityTree.texts(under: page)
        if let button { AccessibilityTree.press(button) }
        await self.settle(page, attempts: 20) { false }
        started = count
        return (button != nil, texts)
    }

    func testTheLocalAPIIsOfferedOnlyWhenFileTranscriptionsOrMeetingsAreOpenAndItIsOff() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        var started = 0
        let offered = try await self.pressTurnOn(started: &started, open: true, privateProfile: false, apiOn: false)
        XCTAssertTrue(offered.shown)
        XCTAssertEqual(started, 1, "Pressing the button starts the server once")
        XCTAssertTrue(self.settings.localAPIEnabled, "and remembers the choice")
        XCTAssertTrue(offered.texts.contains { $0.contains("opens the whole local API") },
                      "The row says what it opens")
        self.settings.localAPIEnabled = false

        // Meetings alone ask for it too: an agent reads the call that is recording through the same API.
        self.defaults.removePersistentDomain(forName: self.suite)
        var forMeetings = 0
        let live = try await self.pressTurnOn(started: &forMeetings, open: true, kind: .meeting, privateProfile: false, apiOn: false)
        XCTAssertTrue(live.shown, "Meetings open and the API off")
        XCTAssertEqual(forMeetings, 1)
        XCTAssertTrue(live.texts.contains { $0.contains("read a call that is recording") }, "The row names what it is for: \(live.texts)")
        self.settings.localAPIEnabled = false
        // Dictations alone never need it.
        self.defaults.removePersistentDomain(forName: self.suite)
        var forDictations = 0
        let none = try await self.pressTurnOn(started: &forDictations, open: true, kind: .dictation, privateProfile: false, apiOn: false)
        XCTAssertFalse(none.shown, "Dictations need no local API")
        self.settings.setOpenToAgents(.dictation, false)

        for (open, privateProfile, apiOn, why) in [(false, false, false, "file transcriptions closed"),
                                                   (true, true, false, "an account profile"),
                                                   (true, false, true, "the API is already on")] {
            self.defaults.removePersistentDomain(forName: self.suite)
            var count = 0
            let page = try await self.pressTurnOn(started: &count, open: open, privateProfile: privateProfile, apiOn: apiOn)
            XCTAssertFalse(page.shown, why)
            XCTAssertEqual(count, 0, why)
            XCTAssertEqual(self.settings.localAPIEnabled, apiOn, why)
        }
    }

    func testAnAccountProfileCannotBeOpened() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.settings.setOpenToAgents(.dictation, true)
        let page = self.host(AgentAccessSettings(settings: self.settings, agents: try self.agents(), isPrivateProfile: true))
        AccessibilityTree.press(try await self.toggle(.meeting, in: page))
        await self.settle(page, attempts: 40) { false }
        XCTAssertFalse(self.settings.isOpenToAgents(.meeting))
        XCTAssertTrue(AccessibilityTree.texts(under: page).contains(AppLocalization.text("Recordings of an account profile are never open to agents.")))
    }

    /// Every switch says its own name: the three kinds first, then the agents that are on this Mac.
    func testEachSwitchOnThePageHasAName() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try AgentPluginFixture(self, agents: [.claudeCode, .codex])
        let agents = AgentPluginListModel(installer: { fixture.installer }, probe: { _ in .answers })
        let names = PichiAgentRecordKind.allCases.map { AppLocalization.text(AgentAccessSettings.text(for: $0).title) }
            + AgentPluginAgent.allCases.map(AgentPluginList.title)
        self.settings.setOpenToAgents(.meeting, true)
        for (theme, look) in [(AppTheme.light, "light"), (.dark, "dark")] {
            let page = self.host(AgentAccessSettings(settings: self.settings, agents: agents, isPrivateProfile: false)
                .environment(\.locale, AppLocalization.locale).environment(\.colorScheme, look == "dark" ? .dark : .light), theme: theme)
            await self.settle(page) { AccessibilityTree.switches(under: page).count == names.count }
            if look == "light" {
                agents.connect(.claudeCode)
                try fixture.refuse("codex", "plugin add")
                agents.connect(.codex)
                await agents.settle()
            }
            await self.settle(page) { AccessibilityTree.switches(under: page).count == names.count }
            XCTAssertEqual(AccessibilityTree.switches(under: page).map { ($0 as AnyObject).accessibilityLabel?() ?? "" }, names)
            XCTAssertEqual(AccessibilityTree.switches(under: page).map(AccessibilityTree.isOn), [true, false, false, true, false])
            try self.keepPicture(of: page, named: "agents-\(look)")
        }
    }

    private func keepPicture(of view: NSView, named name: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let picture = XCTAttachment(
            data: try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])),
            uniformTypeIdentifier: "public.jpeg"
        )
        picture.name = name
        picture.lifetime = .keepAlways
        self.add(picture)
    }

    /// The server reads the saved formats with its own small types; these are the ones the application writes.
    func testHistoriesWrittenByTheAppAreReadAsItShowsThem() throws {
        let dictation = TranscriptionHistoryEntry(
            rawText: "сырой текст", processedText: "Готовый текст", appName: "Заметки", windowTitle: "Тайное окно", wasAIProcessed: true,
            originalProcessedText: "Прежний текст", correctedRawText: "правленый сырой"
        )
        let plain = TranscriptionHistoryEntry(rawText: "ослышка", processedText: "", appName: "", windowTitle: "", wasAIProcessed: false,
                                              correctedRawText: "Исправлено вручную")
        do {
            let database = try TranscriptionHistoryDatabase(url: self.base.appendingPathComponent(PichiAgentDictation.fileName))
            try database.write(upserts: [dictation, plain].map { .init(id: $0.id, payload: try JSONEncoder().encode($0)) }, deletes: [], replacing: false)
        }
        let read = try PichiAgentDictation.read(in: self.base)
        XCTAssertEqual(Set(read.map(\.id)), [dictation.id, plain.id])
        let final = try XCTUnwrap(read.first { $0.id == dictation.id })
        XCTAssertEqual(final.text, "Готовый текст")
        XCTAssertEqual(final.application, "Заметки")
        XCTAssertEqual(final.date.timeIntervalSince(dictation.timestamp), 0, accuracy: 0.001)
        XCTAssertEqual(read.first { $0.id == plain.id }?.text, "Исправлено вручную")

        var file = FileTranscriptionEntry(
            fileName: "лекция.m4a", duration: 65, processingTime: 1, confidence: 1, text: "Первая. Вторая.",
            speakerSegments: [.init(speaker: "Speaker 1", startSeconds: 0, endSeconds: 5, text: "Первая."),
                              .init(speaker: "Speaker 2", startSeconds: 61, endSeconds: 65, text: "Вторая.")]
        )
        file.customTitle = "Лекция о почвах"
        let transcription = try XCTUnwrap(PichiAgentTranscription.read(JSONEncoder().encode([file])).first)
        XCTAssertEqual(transcription.title, "Лекция о почвах")
        XCTAssertEqual(transcription.record.people, ["Speaker 1", "Speaker 2"])
        XCTAssertEqual(transcription.turns.map(\.startSeconds), [0, 61])
        XCTAssertEqual(transcription.record.seconds, 65)
    }

    // MARK: - Fixtures

    /// Stand-ins for the agents in folders of their own, so that the page never asks the ones on this Mac.
    private func agents() throws -> AgentPluginListModel {
        let fixture = try AgentPluginFixture(self, agents: [.codex])
        return AgentPluginListModel(installer: { fixture.installer }, probe: { _ in .answers })
    }

    private func host(_ page: some View, theme: AppTheme = .dark) -> NSView {
        let host = NSHostingView(rootView: page.padding(20).frame(width: 640, height: 720, alignment: .top).background(theme.look.canvas).appTheme(theme))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        self.addTeardownBlock { @MainActor in window.close() }
        host.layoutSubtreeIfNeeded()
        return host
    }

    private func toggle(_ kind: PichiAgentRecordKind, in page: NSView) async throws -> NSObject {
        let name = "agent-access-\(kind.rawValue)"
        await self.settle(page) { AccessibilityTree.element(name, under: page) != nil }
        return try XCTUnwrap(AccessibilityTree.element(name, under: page), name)
    }

    private func settle(_ page: NSView, attempts: Int = 200, until isDone: () -> Bool) async {
        for _ in 0..<attempts where !isDone() {
            try? await Task.sleep(for: .milliseconds(25))
            page.layoutSubtreeIfNeeded()
        }
    }
}
