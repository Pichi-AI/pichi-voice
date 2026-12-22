@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Browser-tab meeting detection follows upstream: a choice that was never made counts as on, on
/// new and earlier installations alike, and an explicit choice always wins. The default is never
/// written, so no launch decides it again and an opt-out is the only value ever recorded.
@MainActor
final class MeetingBrowserDetectionPreferencesTests: XCTestCase {
    private typealias Launch = (isTrueFirstOpen: Bool, hasLegacyUsageSignals: Bool)

    /// A new installation, an installation that opened before, and one with earlier usage.
    private let launches: [Launch] = [(true, false), (false, false), (true, true)]

    func testFreshInstallationEnablesBrowserDetectionInMeetingSetup() throws {
        try self.withSettings { defaults, settings, _ in
            Self.bootstrap(defaults, isTrueFirstOpen: true, hasLegacyUsageSignals: false)

            XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled)
            XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserEnabled))
            XCTAssertTrue(MeetingTranscriptionSetupDraft(settings: settings).browserDetectionEnabled)
        }
    }

    func testPreviouslyLaunchedInstallationWithoutBrowserChoiceDetectsBrowserMeetings() throws {
        for launch in self.launches.dropFirst() {
            try self.withSettings { defaults, settings, _ in
                Self.bootstrap(defaults, isTrueFirstOpen: launch.isTrueFirstOpen, hasLegacyUsageSignals: launch.hasLegacyUsageSignals)
                XCTAssertEqual(defaults.object(forKey: SettingsStore.Keys.onboardingCompleted) as? Bool, true, "\(launch)")

                XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled, "\(launch)")
                XCTAssertTrue(MeetingTranscriptionSetupDraft(settings: settings).browserDetectionEnabled, "\(launch)")
                XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserEnabled), "\(launch)")
            }
        }
    }

    func testUpdatedInstallationReadsOnWithoutRecordingTheDefaultAtLaunch() throws {
        // An earlier version already ran the first-launch bootstrap, finished or still in onboarding.
        for onboardingCompleted in [true, false] {
            try self.withSettings { defaults, _, suite in
                defaults.set(onboardingCompleted, forKey: SettingsStore.Keys.onboardingCompleted)
                for _ in 0 ..< 2 {
                    Self.bootstrap(defaults, isTrueFirstOpen: true, hasLegacyUsageSignals: false)
                    let relaunched = SettingsStore(defaults: defaults, initializeDesktop: false)
                    XCTAssertTrue(relaunched.meetingAutoDetectBrowserEnabled, "onboarding completed: \(onboardingCompleted)")
                    XCTAssertTrue(MeetingTranscriptionSetupDraft(settings: relaunched).browserDetectionEnabled)
                    XCTAssertEqual(Self.browserKeys(defaults, suite: suite), [], "no launch records or decides the default")
                }
            }
        }
    }

    func testEarlierExplicitOptOutIsNeverFlippedByAnyLaunch() throws {
        for launch in self.launches {
            try self.withSettings { defaults, _, _ in
                // An off saved by an earlier version, before or after its first-launch bootstrap.
                defaults.set(false, forKey: SettingsStore.Keys.meetingAutoDetectBrowserEnabled)
                for _ in 0 ..< 2 {
                    Self.bootstrap(defaults, isTrueFirstOpen: launch.isTrueFirstOpen, hasLegacyUsageSignals: launch.hasLegacyUsageSignals)
                    let relaunched = SettingsStore(defaults: defaults, initializeDesktop: false)
                    XCTAssertFalse(relaunched.meetingAutoDetectBrowserEnabled, "\(launch)")
                    XCTAssertFalse(MeetingTranscriptionSetupDraft(settings: relaunched).browserDetectionEnabled, "\(launch)")
                }
                XCTAssertEqual(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserEnabled) as? Bool, false)
            }
        }
    }

    func testExplicitOptOutSurvivesRelaunchAndOnboardingReplay() throws {
        try self.withSettings { defaults, settings, _ in
            Self.bootstrap(defaults, isTrueFirstOpen: true, hasLegacyUsageSignals: false)
            settings.meetingAutoDetectBrowserEnabled = false
            SettingsStore.resetOnboardingProgress(in: defaults)
            Self.bootstrap(defaults, isTrueFirstOpen: false, hasLegacyUsageSignals: false)
            let reopened = SettingsStore(defaults: defaults, initializeDesktop: false)

            XCTAssertFalse(reopened.meetingAutoDetectBrowserEnabled)
            XCTAssertFalse(MeetingTranscriptionSetupDraft(settings: reopened).browserDetectionEnabled)
        }
    }

    func testOptOutOnEarlierInstallationRecordsOnlyThatChoice() throws {
        try self.withSettings { defaults, settings, suite in
            Self.bootstrap(defaults, isTrueFirstOpen: false, hasLegacyUsageSignals: false)
            XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled)
            let before = Self.storedKeys(defaults, suite: suite)

            settings.meetingAutoDetectBrowserEnabled = false
            Self.bootstrap(defaults, isTrueFirstOpen: false, hasLegacyUsageSignals: false)

            let after = Self.storedKeys(defaults, suite: suite)
            let choice: Set = [SettingsStore.Keys.meetingAutoDetectBrowserEnabled]
            XCTAssertEqual(after.subtracting(before), choice)
            XCTAssertEqual(Self.browserKeys(defaults, suite: suite), choice, "no marker beside the choice itself")
            XCTAssertFalse(SettingsStore(defaults: defaults, initializeDesktop: false).meetingAutoDetectBrowserEnabled)
            settings.meetingAutoDetectBrowserEnabled = true
            XCTAssertTrue(SettingsStore(defaults: defaults, initializeDesktop: false).meetingAutoDetectBrowserEnabled)
        }
    }

    func testLaunchBootstrapLeavesTheBrowserChoiceUnrecorded() throws {
        // The entry point AppDelegate calls, with its own legacy usage detection.
        for earlierProvider in [String?.none, "custom-provider"] {
            try self.withSettings { defaults, settings, _ in
                if let earlierProvider { defaults.set(earlierProvider, forKey: SettingsStore.Keys.selectedProviderID) }
                settings.bootstrapOnboardingState(isTrueFirstOpen: true)

                XCTAssertEqual(defaults.object(forKey: SettingsStore.Keys.onboardingCompleted) as? Bool, earlierProvider != nil)
                XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserEnabled))
                XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled, "earlier provider: \(earlierProvider ?? "none")")
            }
        }
    }

    func testEarlierInstallationSignedInProfileDetectsUntilItsOwnOptOut() throws {
        let originalProfile = PrivateProfileStorage.current
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("MeetingBrowserDetectionPreferences-\(UUID().uuidString)", isDirectory: true)
        let guestSuite = "MeetingBrowserDetectionPreferences.\(UUID().uuidString)"
        let guestDefaults = try XCTUnwrap(UserDefaults(suiteName: guestSuite))
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        let identity = AccountIdentity(
            issuer: "https://identity.invalid/meeting-browser",
            subject: UUID().uuidString,
            internalUserID: "synthetic"
        )
        let context = AccountContext(identity: identity, organizationID: "organization", workspaceID: "workspace", generation: UUID())
        let account = try PrivateProfileStorage.proposed(context: context, generation: UUID(), legacyRootDirectory: root)
        let accountDomain = AppBrand.storageNamespace + ".private-profile." + account.id
        defer {
            PrivateProfileStorage.select(originalProfile)
            guestDefaults.removePersistentDomain(forName: guestSuite)
            UserDefaults(suiteName: accountDomain)?.removePersistentDomain(forName: accountDomain)
            try? FileManager.default.removeItem(at: root)
        }
        // Follows the selected profile like PrivateProfileDefaults.shared, over an isolated guest domain.
        let defaults = PrivateProfileDefaults(guestDefaults: guestDefaults)
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)

        PrivateProfileStorage.select(guest)
        Self.bootstrap(defaults, isTrueFirstOpen: false, hasLegacyUsageSignals: false)
        PrivateProfileStorage.select(account)
        XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled, "a signed-in profile without a choice detects browser meetings")
        settings.meetingAutoDetectBrowserEnabled = false
        XCTAssertFalse(settings.meetingAutoDetectBrowserEnabled)

        PrivateProfileStorage.select(guest)
        XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled, "an account's opt-out stays in that profile")
        XCTAssertNil(guestDefaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserEnabled))

        PrivateProfileStorage.select(account)
        XCTAssertFalse(SettingsStore(defaults: defaults, initializeDesktop: false).meetingAutoDetectBrowserEnabled)
    }

    private static func bootstrap(_ defaults: UserDefaults, isTrueFirstOpen: Bool, hasLegacyUsageSignals: Bool) {
        SettingsStore.bootstrapOnboardingState(
            in: defaults,
            isTrueFirstOpen: isTrueFirstOpen,
            hasLegacyUsageSignals: hasLegacyUsageSignals,
            defaultLanguageID: "ru"
        )
    }

    /// Keys stored in the isolated suite itself, without registered or global values.
    private static func storedKeys(_ defaults: UserDefaults, suite: String) -> Set<String> {
        Set((defaults.persistentDomain(forName: suite) ?? [:]).keys)
    }

    private static func browserKeys(_ defaults: UserDefaults, suite: String) -> Set<String> {
        self.storedKeys(defaults, suite: suite).filter { $0.localizedCaseInsensitiveContains("browser") }
    }

    private func withSettings(_ check: (UserDefaults, SettingsStore, String) -> Void) throws {
        let suite = "MeetingBrowserDetectionPreferences.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        check(defaults, SettingsStore(defaults: defaults, initializeDesktop: false), suite)
    }
}

/// Finding mobile-08: with no saved meeting language, a menu bar start fills the language from
/// MeetingTranscriptionSetupDraft(settings:), as the source prompt does. That call in the menu
/// body is checked by the private_capture_feedback probe, which stubs the draft; this test runs
/// the production draft and the production freezing of the menu configuration.
@MainActor
final class MeetingMenuBarLanguageTests: XCTestCase {
    func testMissingSavedLanguageFollowsTheSelectedModelThroughTheFrozenMenuConfiguration() throws {
        let suite = "MeetingMenuBarLanguage.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        settings.selectedSpeechModel = .gigaam
        var recording = MeetingRecordingDefaults.unconfigured
        recording.mode = .inRoom
        recording.languageCode = nil
        settings.meetingRecordingDefaults = recording
        for (saved, expected) in [(String?.none, "ru"), ("en", "en")] {
            var menuDefaults = settings.meetingRecordingDefaults
            menuDefaults.languageCode = saved
            settings.meetingRecordingDefaults = menuDefaults
            let draftLanguage = MeetingTranscriptionSetupDraft(settings: settings).languageCode
            XCTAssertEqual(draftLanguage, expected, "The Russian-only model's default, never a literal English fallback")
            menuDefaults.languageCode = saved ?? draftLanguage
            let configuration = settings.applyingMeetingRecordingPreferences(to: try AppServices.menuBarMeetingConfiguration(
                defaults: menuDefaults,
                target: nil,
                microphones: MeetingMicrophoneCatalogSnapshot(
                    identities: [MeetingMicrophoneIdentity(captureDeviceID: "system-mic", coreAudioUID: "system-mic", displayName: "Microphone")],
                    defaultCoreAudioUID: "system-mic"),
                applications: [],
                preferredInputUID: nil))
            XCTAssertEqual(configuration.languageCode, expected, "Freezing the recording preferences keeps the language")
        }
    }
}
