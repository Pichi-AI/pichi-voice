@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: an open meetings page follows what happens away from it: a title written from the transcript, a recording
/// setup saved in Settings and a restored backup. Capture, processing and the model that writes titles are doubles.
@MainActor
final class MeetingPageEventsTests: XCTestCase {
    private actor TitleModel {
        private var reply: String?
        func answer(with reply: String?) { self.reply = reply }
        func title() throws -> String {
            guard let reply else { throw MeetingTitleGeneration.Failure.unavailable }
            return reply
        }
    }

    private static let spoken = """
    We went through the launch budget for the next quarter and agreed to move two engineers onto the keyboard work, \
    then reviewed the hiring plan, the open bugs from the beta, and who owns the release notes before the ship date on Friday.
    """

    private let titles = TitleModel()
    private var profile: PichiMeetingGuestProfile?
    private var settings: PichiKeptSettings?
    private var previousNotes: MeetingNotesModel?
    private var directory: URL?
    private var hosts: [PichiMeetingUIHost] = []

    override func setUp() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        self.profile = try PichiMeetingGuestProfile(composingAccount: true)
        self.settings = PichiKeptSettings(\.meetingCalendarEnabled, \.meetingCalendarPromptDismissed, \.meetingRecordingDefaults, \.meetingRecentApplication)
        SettingsStore.shared.meetingCalendarEnabled = false
        SettingsStore.shared.meetingCalendarPromptDismissed = true
        SettingsStore.shared.meetingRecentApplication = nil
        self.previousNotes = AppServices.shared.meetingNotes
        AppServices.shared.meetingNotes = nil
    }

    override func tearDown() async throws {
        self.hosts.forEach { $0.close() }
        self.hosts = []
        AppServices.shared.meetingNotes = self.previousNotes
        self.settings?.restore()
        self.profile?.restore()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    /// The page with one finished meeting named "Planning", and what it works with.
    private func open(route: MeetingRoute? = nil, isSettingsEditor: Bool = false) async throws
        -> (host: PichiMeetingUIHost, coordinator: MeetingSessionCoordinator, meeting: MeetingSession)
    {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("MeetingPageEventsTests")
        self.directory = directory
        let store = MeetingSessionStore(rootDirectory: directory)
        var meeting = PichiMeetingUIFixtures.withTranscript(
            PichiMeetingUIFixtures.withFinalizedAudio(PichiMeetingUIFixtures.session("Planning", state: .completed)), texts: [Self.spoken]
        )
        meeting.profileOwnership = .guest
        try await store.create(meeting)
        let titles = self.titles
        let coordinator = try PichiMeetingUICoordinators.make(store: store, titleGenerator: { _ in try await titles.title() })
        let page = MeetingTranscriptionView(
            coordinator: coordinator, asrService: AppServices.shared.asr, historySnapshot: MeetingHistorySnapshot { try await store.loadHistory() },
            requestedRoute: .constant(route), onOpenVoiceEngine: {}, onOpenSettings: { _ in }, isSettingsEditor: isSettingsEditor
        )
        // The editor stands in the scrolling Settings page, so it needs the room for all its groups here.
        let size = NSSize(width: 900, height: isSettingsEditor ? 2400 : 900)
        let host = PichiMeetingUIHost(page.transaction { $0.disablesAnimations = true; $0.animation = nil }, size: size)
        self.hosts.append(host)
        return (host, coordinator, meeting)
    }

    private func says(_ words: String, in host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.texts(under: host.view).contains { $0.contains(words) }
    }

    private func expect(_ words: String, in host: PichiMeetingUIHost, file: StaticString = #filePath, line: UInt = #line) async {
        let isSaid = await host.settle(timeout: 8) { self.says(words, in: host) }
        XCTAssertTrue(isSaid, "The page does not say \(words): \(AccessibilityTree.texts(under: host.view).sorted())", file: file, line: line)
    }

    /// Picks an item of the context menu that the only row of the list has.
    private func pick(_ item: String, inRowMenuOf host: PichiMeetingUIHost) throws {
        for y in stride(from: CGFloat(20), to: host.view.bounds.height - 100, by: 12) {
            guard let menu = host.contextMenu(at: NSPoint(x: host.view.bounds.width * 0.3, y: y)),
                  let index = menu.items.firstIndex(where: { $0.title == item && $0.isEnabled }) else { continue }
            return menu.performActionForItem(at: index)
        }
        XCTFail("No row menu offers \(item)")
    }

    func testATitleAskedForInTheListIsShownThereOrTheReasonWhyNot() async throws {
        try XCTSkipUnless(AppleIntelligenceMeetingTitler.isSupported, "This macOS has no model for titles")
        let page = try await self.open()
        await self.expect("Planning", in: page.host)
        let reason = "Turn on Apple Intelligence in System Settings to name meetings."
        try self.pick("Auto-generate title", inRowMenuOf: page.host)
        // A new page looks for microphones and clears what it said before. On a busy Mac that comes after this reason.
        if await !page.host.settle(timeout: 4, until: { self.says(reason, in: page.host) }) {
            try self.pick("Auto-generate title", inRowMenuOf: page.host)
        }
        await self.expect(reason, in: page.host)
        XCTAssertTrue(self.says("Planning", in: page.host), "The meeting keeps its name")

        await self.titles.answer(with: "Launch budget review")
        await page.host.settle(timeout: 5) { page.coordinator.titlesBeingGenerated.isEmpty }
        try self.pick("Auto-generate title", inRowMenuOf: page.host)
        await self.expect("Launch budget review", in: page.host)
        XCTAssertFalse(self.says("Turn on Apple Intelligence", in: page.host), "The reason goes with the next attempt")
    }

    func testATitleSavedInTheBackgroundReachesTheOpenList() async throws {
        let page = try await self.open()
        await self.expect("Planning", in: page.host)
        var named = page.meeting
        named.title = "Launch budget review"
        named.updatedAt = Date()
        page.coordinator.generatedTitleSaved.send(named)
        await self.expect("Launch budget review", in: page.host)
    }

    func testANewRecordingFollowsTheSetupSavedInSettings() async throws {
        var saved = MeetingRecordingDefaults.unconfigured
        SettingsStore.shared.meetingRecordingDefaults = saved
        let page = try await self.open(route: .newRecording)
        await self.expect("New recording", in: page.host)
        XCTAssertFalse(self.says("Be in the conversation.", in: page.host))
        XCTAssertTrue(AccessibilityTree.values(ofElementsWhoseNameEndsWith: "Computer audio", under: page.host.view).contains("All system audio"))

        saved.isConfigured = true
        saved.mode = .inRoom
        SettingsStore.shared.meetingRecordingDefaults = saved
        // The page and the editor in Settings share this name inside their file.
        NotificationCenter.default.post(name: Notification.Name("MeetingRecordingSetupDidSave"), object: nil)
        let off = await page.host.settle(timeout: 8) {
            AccessibilityTree.values(ofElementsWhoseNameEndsWith: "Computer audio", under: page.host.view).contains("Off")
        }
        XCTAssertTrue(off, page.host.dump())
    }

    func testSavingOnlyRetentionLeavesAnUnconfiguredMeetingUnconfigured() async throws {
        let kept = PichiKeptSettings(\.meetingAudioRetentionPolicy, \.selectedSpeechModel, \.fluidMeetEnabled)
        defer { kept.restore() }
        let settings = SettingsStore.shared
        settings.fluidMeetEnabled = true
        settings.selectedSpeechModel = .gigaam
        settings.meetingAudioRetentionPolicy = .days7
        settings.meetingRecordingDefaults = .unconfigured
        let page = try await self.open(isSettingsEditor: true)
        let host = page.host
        let name = AppLocalization.text("Audio retention")
        func retentionMenu() -> NSObject? { AccessibilityTree.menus(under: host.view).first { $0.name == name }?.menu }
        await host.settle(timeout: 15) { retentionMenu() != nil }
        let menu = try XCTUnwrap(retentionMenu())
        let frame = host.window.convertFromScreen(AccessibilityTree.frame(of: menu))
        let label = AppLocalization.text(MeetingAudioRetentionPolicy.never.displayName)
        let titles = host.chooseFromMenu(at: NSPoint(x: frame.midX, y: frame.midY)) { items in
            items.firstIndex { $0.title == label }
        }
        XCTAssertTrue(try XCTUnwrap(titles).contains(label))
        await self.expect(AppLocalization.text("Cancel"), in: host)
        XCTAssertEqual(settings.meetingAudioRetentionPolicy, .days7, "The menu changes only the draft")
        let save = try XCTUnwrap(AccessibilityTree.element("meeting.settings.save", under: host.view))
        AccessibilityTree.press(save)
        let saved = await host.settle(timeout: 3) { settings.meetingAudioRetentionPolicy == .never }
        XCTAssertTrue(saved)
        XCTAssertEqual(settings.meetingRecordingDefaults, .unconfigured)
        XCTAssertNil(settings.meetingRecentApplication)
        XCTAssertFalse(page.coordinator.isRecording)
        XCTAssertNil(host.window.attachedSheet)
    }

    /// Unsaved choices of the editor must not overwrite what a backup has just brought back.
    func testARestoredBackupWinsOverUnsavedChoicesInTheEditor() async throws {
        var saved = MeetingRecordingDefaults.unconfigured
        saved.isConfigured = true
        saved.mode = .onlineCall
        SettingsStore.shared.meetingRecordingDefaults = saved
        let host = try await self.open(isSettingsEditor: true).host
        func type() -> (name: String, menu: NSObject)? { AccessibilityTree.menus(under: host.view).first { $0.name == "Default meeting type" } }
        await host.settle(timeout: 15) { type() != nil }
        let menu = try XCTUnwrap(type(), "\(AccessibilityTree.texts(under: host.view).sorted())").menu
        XCTAssertFalse(self.says("Cancel", in: host), "Nothing is changed yet")
        let frame = host.window.convertFromScreen(AccessibilityTree.frame(of: menu))
        host.chooseFromMenu(at: NSPoint(x: frame.midX, y: frame.midY)) { items in items.firstIndex { $0.title == "In-room" } }
        await self.expect("Microphone only.", in: host)

        NotificationCenter.default.post(name: .settingsBackupDidRestore, object: nil)
        await host.press("Cancel")
        await self.expect("Settings were restored from a backup. Review them before saving.", in: host)
        await self.expect("Meeting app and microphone.", in: host)
        XCTAssertEqual(SettingsStore.shared.meetingRecordingDefaults, saved)
    }
}
