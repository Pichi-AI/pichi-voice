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
        try FileManager.default.createDirectory(at: self.base.appendingPathComponent(".claude"), withIntermediateDirectories: true)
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

    func testAddingOrRemovingAnAgentChangesNoSwitch() async {
        let model = self.model()
        for isOpen in [false, true] {
            self.settings.setOpenToAgents(.meeting, isOpen)
            await model.refresh()
            await model.install(.claudeCode)
            XCTAssertEqual(model.statuses[.claudeCode], .installed)
            XCTAssertEqual(self.settings.isOpenToAgents(.meeting), isOpen)
            await model.remove(.claudeCode)
            XCTAssertEqual(model.statuses[.claudeCode], .notInstalled)
            XCTAssertEqual(self.settings.isOpenToAgents(.meeting), isOpen)
        }
        XCTAssertFalse(model.sharedOnlyWithOtherAgents)
    }

    func testPressingASwitchOnThePageOpensThatKindAlone() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let page = self.host(AgentAccessSettings(settings: self.settings, agents: self.model(), isPrivateProfile: false))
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

    func testAnAccountProfileCannotBeOpened() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.settings.setOpenToAgents(.dictation, true)
        let page = self.host(AgentAccessSettings(settings: self.settings, agents: self.model(), isPrivateProfile: true))
        AccessibilityTree.press(try await self.toggle(.meeting, in: page))
        await self.settle(page) { false }
        XCTAssertFalse(self.settings.isOpenToAgents(.meeting))
        XCTAssertTrue(AccessibilityTree.texts(under: page).contains(AppLocalization.text("Recordings of an account profile are never open to agents.")))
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

    private func model() -> FluidServeSettingsModel {
        .followingSwitches(in: self.settings, home: self.base, toolURL: { URL(fileURLWithPath: "/fixture/pichivoice") },
                           selfCheck: { _ in .working(meetings: 0) })
    }

    private func host(_ page: some View) -> NSView {
        let host = NSHostingView(rootView: page.frame(width: 640, height: 720).appTheme(.dark))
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

    private func settle(_ page: NSView, until isDone: () -> Bool) async {
        for _ in 0..<40 where !isDone() {
            try? await Task.sleep(for: .milliseconds(25))
            page.layoutSubtreeIfNeeded()
        }
    }
}
