import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class MeetingVideoSettingsTests: XCTestCase {
    private let screenRow = "meeting.settings.video.screen-access"
    private let accessibilityRow = "meeting.settings.video.accessibility"
    private let retentionRow = "meeting.settings.video.retention"
    private let videoSwitch = "meeting.settings.video"

    override func setUp() async throws {
        try await super.setUp()
        PichiHostedAccessibility.turnOn(for: self)
    }

    func testSwitchedOffNoAccessIsCheckedAndNothingIsAsked() async throws {
        let access = VideoAccess(), settings = try self.makeSettings(isOn: false)
        let host = self.show(access, settings, .afterTranscription)
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await host.settle(timeout: 0.3)
        XCTAssertEqual(access.checks, 0)
        XCTAssertEqual(access.requests, 0)
        for row in [self.screenRow, self.accessibilityRow, self.retentionRow] { XCTAssertFalse(self.isShown(row, in: host), row) }
    }

    func testMissingAccessIsNamedAndItsButtonLeadsToIt() async throws {
        let access = VideoAccess(), settings = try self.makeSettings(isOn: false)
        let host = self.show(access, settings)
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        try self.press(self.videoSwitch, in: host)
        await self.wait(for: self.screenRow, in: host)
        XCTAssertTrue(self.isShown(self.accessibilityRow, in: host))
        XCTAssertEqual(access.requests, 0, "The switch itself asks for nothing")

        try self.press(self.accessibilityRow, in: host)
        await host.settle { access.accessibilityOpened == 1 }
        XCTAssertEqual(access.accessibilityOpened, 1)

        try self.press(self.screenRow, in: host)
        await host.settle { access.requests == 1 && access.controller.requiresSettings }
        XCTAssertEqual(access.requests, 1)
        XCTAssertEqual(access.guide.panes, [])
        await host.settle(timeout: 0.2)
        try self.press(self.screenRow, in: host)
        await host.settle { !access.guide.panes.isEmpty }
        XCTAssertEqual(access.requests, 1, "After a refusal macOS does not ask again")
        XCTAssertEqual(access.guide.panes.map(\.query), ["Privacy_ScreenCapture"])
    }

    func testReturningToTheAppUpdatesTheAccess() async throws {
        let access = VideoAccess()
        let host = self.show(access, try self.makeSettings(isOn: true))
        defer { host.close() }
        await self.wait(for: self.screenRow, in: host)
        XCTAssertTrue(self.isShown(self.accessibilityRow, in: host))
        let checks = access.checks
        await host.settle(timeout: 0.5)
        XCTAssertEqual(access.checks, checks, "Nothing asks again by itself")

        access.allow(screen: true, accessibility: true)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await host.settle { !self.isShown(self.screenRow, in: host) && !self.isShown(self.accessibilityRow, in: host) }
        XCTAssertFalse(self.isShown(self.screenRow, in: host))
        XCTAssertFalse(self.isShown(self.accessibilityRow, in: host))

        access.allow(screen: true, accessibility: false)
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await self.wait(for: self.accessibilityRow, in: host)
        XCTAssertFalse(self.isShown(self.screenRow, in: host))
        XCTAssertEqual(access.requests, 0)
    }

    func testOnlyRetentionUntilTranscriptionWarnsAboutTheVideo() async throws {
        let access = VideoAccess()
        access.allow(screen: true, accessibility: true)
        for policy in MeetingAudioRetentionPolicy.allCases {
            let host = self.show(access, try self.makeSettings(isOn: true), policy)
            defer { host.close() }
            await self.wait(for: self.videoSwitch, in: host)
            await host.settle(timeout: 0.2)
            XCTAssertEqual(self.isShown(self.retentionRow, in: host), policy == .afterTranscription, policy.rawValue)
        }
    }

    func testMeetingSettingsOfferTheSwitchAndWarnBeforeSaving() async throws {
        self.keepSharedSetting()
        var saves = 0, retention = MeetingAudioRetentionPolicy.afterTranscription
        let page = MeetingRecordingSettings(
            draft: .constant(MeetingTranscriptionSetupDraft()),
            retentionPolicy: Binding(get: { retention }, set: { retention = $0 }),
            applications: [],
            microphones: [],
            readiness: .checking,
            isFirstSetup: false,
            onRefreshSources: {},
            onOpenMicrophoneSettings: {},
            onOpenScreenRecordingSettings: {},
            onOpenVoiceEngine: {},
            onCancel: {},
            onSave: { saves += 1; return true }
        )
        let host = PichiMeetingUIHost(page, size: NSSize(width: 664, height: 1800))
        defer { host.close() }
        await self.wait(for: self.videoSwitch, in: host)
        try self.press(self.videoSwitch, in: host)
        await self.wait(for: self.retentionRow, in: host)
        XCTAssertTrue(SettingsStore.shared.meetingVideoEnabled)
        XCTAssertEqual(saves, 0)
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

    private func show(_ access: VideoAccess, _ settings: SettingsStore, _ policy: MeetingAudioRetentionPolicy = .days7) -> PichiMeetingUIHost {
        PichiMeetingUIHost(
            MeetingVideoSettings(
                retentionPolicy: policy,
                settings: settings,
                screenAccess: access.controller,
                checkAccessibility: { access.checkAccessibility() },
                openAccessibilitySettings: { access.accessibilityOpened += 1 }
            ),
            size: NSSize(width: 664, height: 500)
        )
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

    private func makeSettings(isOn: Bool) throws -> SettingsStore {
        let name = "MeetingVideoSettingsTests-\(UUID().uuidString)"
        self.addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.set(isOn, forKey: SettingsStore.Keys.meetingVideoEnabled)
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
