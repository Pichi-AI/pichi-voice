import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingVideoSwitchTests: XCTestCase {
    private let videoSwitch = "meeting.setup.video"
    private let allowScreen = "meeting.setup.video.allow-screen"
    private let allowAccessibility = "meeting.setup.video.allow-accessibility"
    private let hints: [MeetingVideoHint] = [.protected, .screenAccess, .accessibility, .source, .retention, .reminder]
    private let zoom = MeetingApplicationIdentity(bundleIdentifier: "us.zoom.xos", processID: 1, displayName: "Zoom")
    private let chrome = MeetingApplicationIdentity(bundleIdentifier: "com.google.Chrome", processID: 2, displayName: "Google Chrome")

    override func setUp() async throws {
        try await super.setUp()
        PichiHostedAccessibility.turnOn(for: self)
    }

    func testSwitchedOffNoAccessIsCheckedAndNothingIsSaid() async throws {
        let access = VideoAccess(), settings = try self.makeSettings(isOn: false, .afterTranscription)
        let host = self.show(access, settings, self.draft(self.chrome))
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await host.settle(timeout: 0.3)
        XCTAssertEqual(access.checks, 0)
        XCTAssertEqual(access.requests, 0)
        XCTAssertEqual(self.shownHints(in: host), [])
    }

    func testOneLineIsShownAndTheMostImportantFirst() async throws {
        let access = VideoAccess(), settings = try self.makeSettings(isOn: true, .afterTranscription)
        let page = SwitchPage(self.draft(self.chrome))
        let host = self.show(access, settings, page)
        defer { host.close() }
        await self.wait(for: .screenAccess, in: host)

        access.allow(screen: true, accessibility: false)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await self.wait(for: .accessibility, in: host)

        access.allow(screen: true, accessibility: true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await self.wait(for: .source, in: host)
        XCTAssertFalse(self.isShown(self.allowScreen, in: host))
        XCTAssertFalse(self.isShown(self.allowAccessibility, in: host))

        page.draft = self.draft(self.zoom)
        await self.wait(for: .retention, in: host)

        settings.meetingAudioRetentionPolicy = .days7
        await self.wait(for: .reminder, in: host)

        settings.meetingVideoEnabled = false
        await host.settle { self.shownHints(in: host).isEmpty }
        XCTAssertEqual(self.shownHints(in: host), [])
        XCTAssertEqual(access.requests, 0)
    }

    func testMissingAccessIsNamedOneAtATimeAndItsButtonLeadsToIt() async throws {
        let access = VideoAccess(), settings = try self.makeSettings(isOn: false)
        let host = self.show(access, settings, self.draft(self.zoom))
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        try self.press(self.videoSwitch, in: host)
        await self.wait(for: self.allowScreen, in: host)
        XCTAssertTrue(settings.meetingVideoEnabled)
        XCTAssertFalse(self.isShown(self.allowAccessibility, in: host))
        XCTAssertEqual(access.requests, 0, "The switch itself asks for nothing")

        try self.press(self.allowScreen, in: host)
        await host.settle { access.requests == 1 && access.controller.requiresSettings }
        XCTAssertEqual(access.requests, 1)
        XCTAssertEqual(access.guide.panes, [])
        await host.settle(timeout: 0.2)
        try self.press(self.allowScreen, in: host)
        await host.settle { !access.guide.panes.isEmpty }
        XCTAssertEqual(access.requests, 1, "After a refusal macOS does not ask again")
        XCTAssertEqual(access.guide.panes.map(\.query), ["Privacy_ScreenCapture"])

        access.allow(screen: true, accessibility: false)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await self.wait(for: self.allowAccessibility, in: host)
        XCTAssertFalse(self.isShown(self.allowScreen, in: host))
        try self.press(self.allowAccessibility, in: host)
        await host.settle { access.accessibilityOpened == 1 }
        XCTAssertEqual(access.accessibilityOpened, 1)
    }

    func testScreenAccessIsLeftToThePageThatOffersIt() async throws {
        let access = VideoAccess(), page = SwitchPage(self.draft(self.zoom))
        page.offersScreenAccess = true
        let host = self.show(access, try self.makeSettings(isOn: true), page)
        defer { host.close() }
        await self.wait(for: .accessibility, in: host)
        XCTAssertFalse(self.isShown(self.allowScreen, in: host))

        page.offersScreenAccess = false
        await self.wait(for: .screenAccess, in: host)
        XCTAssertTrue(self.isShown(self.allowScreen, in: host))
    }

    func testProtectedMeetingsAreSaidToHaveNoVideo() async throws {
        let protections: [(name: String, turn: (SettingsStore, Bool) -> Void)] = [
            ("data cleanup", { $0.meetingPIIRedactionEnabled = $1 }),
            ("no saved audio", { $0.meetingSaveAudio = !$1 }),
        ]
        for (name, turn) in protections {
            let access = VideoAccess(), settings = try self.makeSettings(isOn: true)
            XCTAssertFalse(settings.nextMeetingIsProtected, name)
            let host = self.show(access, settings, self.draft(self.zoom))
            defer { host.close() }
            await self.wait(for: .screenAccess, in: host)
            turn(settings, true)
            await self.wait(for: .protected, in: host)
            XCTAssertFalse(self.isShown(self.allowScreen, in: host), "An access that changes nothing is not asked for")
            turn(settings, false)
            await self.wait(for: .screenAccess, in: host)
        }
    }

    func testAccessIsCheckedAgainOnlyOnReturnToTheApp() async throws {
        let access = VideoAccess()
        let host = self.show(access, try self.makeSettings(isOn: true), self.draft(self.zoom))
        defer { host.close() }
        await self.wait(for: .screenAccess, in: host)
        let checks = access.checks
        await host.settle(timeout: 0.5)
        XCTAssertEqual(access.checks, checks, "Nothing asks again by itself")

        access.allow(screen: true, accessibility: true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await self.wait(for: .reminder, in: host)
        XCTAssertEqual(access.requests, 0)
    }

    func testOnlySourcesWithVideoAreFit() {
        XCTAssertTrue(self.draft(self.zoom).canRecordVideo(of: self.zoom))
        XCTAssertFalse(self.draft(self.chrome).canRecordVideo(of: self.chrome))
        XCTAssertFalse(self.draft(self.chrome).canRecordVideo(of: nil), "The chosen program is closed")

        var systemAudio = self.draft(self.chrome)
        systemAudio.chooseSystemAudio()
        XCTAssertTrue(systemAudio.canRecordVideo(of: nil))

        let automatic = self.draft(nil)
        XCTAssertTrue(automatic.canRecordVideo(of: nil))
        XCTAssertTrue(automatic.canRecordVideo(of: self.zoom))
        XCTAssertFalse(automatic.canRecordVideo(of: self.chrome), "A detected call in the browser gets no video")
    }

    func testEveryLineIsTranslated() {
        for hint in self.hints {
            let russian = AppBrand.text(hint.text, locale: PichiInterfaceLanguage.russian.locale)
            XCTAssertNotEqual(russian, hint.text, hint.rawValue)
        }
    }

    func testPageOfTheNextRecordingOffersTheSwitch() async throws {
        self.keepSharedSetting()
        let profile = try PichiMeetingGuestProfile(composingAccount: true)
        defer { profile.restore() }
        let page = SwitchPage(self.draft(nil))
        let host = PichiMeetingUIHost(SetupPage(page: page), size: NSSize(width: 520, height: 820))
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        let frame = host.window.convertFromScreen(
            AccessibilityTree.frame(of: try XCTUnwrap(AccessibilityTree.element(self.videoSwitch, under: host.view)))
        )
        XCTAssertFalse(frame.isEmpty)
        XCTAssertTrue(host.view.bounds.contains(frame), "\(frame)")
        try self.press(self.videoSwitch, in: host)
        await host.settle { SettingsStore.shared.meetingVideoEnabled }
        XCTAssertTrue(SettingsStore.shared.meetingVideoEnabled)
        XCTAssertEqual(page.starts, 0)

        page.isStarting = true
        await host.settle { self.isSwitchEnabled(in: host) == false }
        XCTAssertEqual(self.isSwitchEnabled(in: host), false)
        page.isStarting = false
        await host.settle { self.isSwitchEnabled(in: host) == true }
        XCTAssertEqual(self.isSwitchEnabled(in: host), true)

        page.draft.mode = .inRoom
        await host.settle { !self.isShown(self.videoSwitch, in: host) }
        XCTAssertFalse(self.isShown(self.videoSwitch, in: host))
        XCTAssertEqual(self.shownHints(in: host), [])
        page.draft.mode = .onlineCall
        await self.wait(for: self.videoSwitch, in: host)
        XCTAssertTrue(SettingsStore.shared.meetingVideoEnabled, "A meeting in person does not change the choice")
    }

    func testEveryAbsenceHasItsOwnReason() {
        let absences: [MeetingVideoAbsence] = [
            .protectedMeeting, .noComputerAudio, .screenAccessDenied, .accessibilityDenied, .windowNotFound,
            .notEnoughSpace, .failed, .stoppedInSystem, .turnedOff,
        ]
        let reasons = [PichiInterfaceLanguage.english, .russian].flatMap { language in absences.map { $0.reason(locale: language.locale) } }
        XCTAssertEqual(Set(reasons).count, 2 * absences.count)
    }

    // MARK: - Page

    private final class SwitchPage: ObservableObject {
        @Published var draft: MeetingTranscriptionSetupDraft
        @Published var isStarting = false
        @Published var offersScreenAccess = false
        var starts = 0
        init(_ draft: MeetingTranscriptionSetupDraft) { self.draft = draft }
    }

    private struct HostedSwitch: View {
        @ObservedObject var page: SwitchPage
        let access: VideoAccess
        let settings: SettingsStore

        var body: some View {
            MeetingVideoSwitch(
                draft: self.page.draft,
                application: nil,
                isStarting: self.page.isStarting,
                pageOffersScreenAccess: self.page.offersScreenAccess,
                settings: self.settings,
                screenAccess: self.access.controller,
                checkAccessibility: { self.access.checkAccessibility() },
                openAccessibilitySettings: { self.access.accessibilityOpened += 1 }
            )
        }
    }

    private struct SetupPage: View {
        @ObservedObject var page: SwitchPage
        let notes = MeetingNotesModel { _, _ in throw CancellationError() }

        var body: some View {
            MeetingTranscriptionCanvas(
                setupDraft: self.$page.draft,
                state: .setup(isStarting: self.page.isStarting, recentSession: nil),
                applications: [],
                microphones: [],
                readiness: .checking,
                errorMessage: nil,
                notes: self.notes,
                onStart: { self.page.starts += 1 },
                onStop: {},
                onRetrySession: { _ in },
                onRevealAudio: { _ in },
                onRecordAgain: { _ in },
                onCopyTranscript: { _, _ in true },
                onExportTranscript: { _, _, _ in },
                onReassignSegments: { _, _, _ in },
                onNameUnknownSegment: { _, _, _ in },
                onUndoCorrection: { _ in false },
                onRenameSession: { _, _ in },
                onAssignSpeakers: { _, _ in nil },
                canUndoCorrection: { _ in false },
                isQuiescent: true,
                onRepairSetup: {},
                isRetrying: false,
                onCloseSelection: nil
            )
        }
    }

    private func draft(_ application: MeetingApplicationIdentity?) -> MeetingTranscriptionSetupDraft {
        var draft = MeetingTranscriptionSetupDraft(
            defaults: .unconfigured,
            autoDetectEnabled: false,
            browserDetectionEnabled: false,
            fallbackLanguageCode: "ru"
        )
        draft.chooseApplication(application)
        return draft
    }

    private func show(_ access: VideoAccess, _ settings: SettingsStore, _ draft: MeetingTranscriptionSetupDraft) -> PichiMeetingUIHost {
        self.show(access, settings, SwitchPage(draft))
    }

    private func show(_ access: VideoAccess, _ settings: SettingsStore, _ page: SwitchPage) -> PichiMeetingUIHost {
        PichiMeetingUIHost(HostedSwitch(page: page, access: access, settings: settings), size: NSSize(width: 420, height: 300))
    }

    private func shownHints(in host: PichiMeetingUIHost) -> [MeetingVideoHint] {
        self.hints.filter { self.isShown("meeting.setup.video.\($0.rawValue)", in: host) }
    }

    private func wait(for hint: MeetingVideoHint, in host: PichiMeetingUIHost, line: UInt = #line) async {
        await host.settle { self.shownHints(in: host) == [hint] }
        XCTAssertEqual(self.shownHints(in: host), [hint], line: line)
    }

    private func isSwitchEnabled(in host: PichiMeetingUIHost) -> Bool? {
        AccessibilityTree.element(self.videoSwitch, under: host.view).flatMap(AccessibilityTree.isEnabled)
    }

    private func isShown(_ identifier: String, in host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.element(identifier, under: host.view) != nil
    }

    private func wait(for identifier: String, in host: PichiMeetingUIHost, line: UInt = #line) async {
        let isShown = await host.settle { self.isShown(identifier, in: host) }
        XCTAssertTrue(isShown, identifier, line: line)
    }

    private func press(_ identifier: String, in host: PichiMeetingUIHost) throws {
        AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(identifier, under: host.view), identifier))
    }

    private func makeSettings(isOn: Bool, _ policy: MeetingAudioRetentionPolicy = .days7) throws -> SettingsStore {
        let name = "MeetingVideoSwitchTests-\(UUID().uuidString)"
        self.addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.set(isOn, forKey: SettingsStore.Keys.meetingVideoEnabled)
        defaults.set(policy.rawValue, forKey: SettingsStore.Keys.meetingAudioRetentionPolicy)
        return SettingsStore(defaults: defaults, initializeDesktop: false)
    }

    private func keepSharedSetting() {
        let defaults = SettingsStore.shared.defaults, key = SettingsStore.Keys.meetingVideoEnabled
        let saved = defaults.object(forKey: key)
        defaults.removeObject(forKey: key)
        self.addTeardownBlock { @MainActor in
            if let saved { defaults.set(saved, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }
}

/// Stands in for macOS, which is never asked here.
@MainActor
private final class VideoAccess {
    private final nonisolated class Screen: @unchecked Sendable {
        private let lock = NSLock()
        private var allowed = false
        private var count = 0
        var checks: Int { self.lock.withLock { self.count } }
        func allow(_ allowed: Bool) { self.lock.withLock { self.allowed = allowed } }
        func check() -> Bool {
            self.lock.withLock {
                self.count += 1
                return self.allowed
            }
        }
    }

    final class Guide: PermissionDragGuidePresenting {
        private(set) var panes: [URL] = []
        func present(
            instruction: String,
            settingsPaneURL: URL,
            isGranted: @escaping @Sendable () -> Bool,
            onGranted: @escaping @MainActor () -> Void
        ) -> UUID {
            self.panes.append(settingsPaneURL)
            return UUID()
        }

        func dismiss(requestID: UUID) {}
    }

    let guide = Guide()
    var accessibilityOpened = 0
    private(set) var requests = 0
    private(set) lazy var controller = DictationScreenPermissionController(
        check: { [screen] in screen.check() },
        request: { [weak self] in
            self?.requests += 1
            return false
        },
        guide: self.guide
    )
    private let screen = Screen()
    private var isAccessibilityAllowed = false
    private var accessibilityChecks = 0

    var checks: Int { self.screen.checks + self.accessibilityChecks }

    func allow(screen: Bool, accessibility: Bool) {
        self.screen.allow(screen)
        self.isAccessibilityAllowed = accessibility
    }

    func checkAccessibility() -> Bool {
        self.accessibilityChecks += 1
        return self.isAccessibilityAllowed
    }
}
