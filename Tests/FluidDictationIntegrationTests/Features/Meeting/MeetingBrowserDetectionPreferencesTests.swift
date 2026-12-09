@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Browser-tab meeting detection starts on only for a new installation. Installations that ran
/// before keep it off, and an explicit choice in a profile always wins.
@MainActor
final class MeetingBrowserDetectionPreferencesTests: XCTestCase {
    func testFreshInstallationEnablesBrowserDetectionInMeetingSetup() throws {
        try self.withSettings { defaults, settings in
            SettingsStore.bootstrapOnboardingState(
                in: defaults,
                isTrueFirstOpen: true,
                hasLegacyUsageSignals: false,
                defaultLanguageID: "ru"
            )

            XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled)
            XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserEnabled))
            XCTAssertTrue(MeetingTranscriptionSetupDraft(settings: settings).browserDetectionEnabled)
        }
    }

    func testExplicitOptOutSurvivesRelaunchAndOnboardingReplay() throws {
        try self.withSettings { defaults, settings in
            SettingsStore.bootstrapOnboardingState(
                in: defaults,
                isTrueFirstOpen: true,
                hasLegacyUsageSignals: false,
                defaultLanguageID: "ru"
            )
            settings.meetingAutoDetectBrowserEnabled = false
            SettingsStore.resetOnboardingProgress(in: defaults)
            SettingsStore.bootstrapOnboardingState(
                in: defaults,
                isTrueFirstOpen: false,
                hasLegacyUsageSignals: false,
                defaultLanguageID: "ru"
            )
            let reopened = SettingsStore(defaults: defaults, initializeDesktop: false)

            XCTAssertFalse(reopened.meetingAutoDetectBrowserEnabled)
            XCTAssertFalse(MeetingTranscriptionSetupDraft(settings: reopened).browserDetectionEnabled)
        }
    }

    func testPreviouslyLaunchedInstallationWithoutBrowserChoiceKeepsDetectionOff() throws {
        try self.withSettings { defaults, settings in
            SettingsStore.bootstrapOnboardingState(
                in: defaults,
                isTrueFirstOpen: false,
                hasLegacyUsageSignals: false,
                defaultLanguageID: "ru"
            )

            XCTAssertFalse(settings.meetingAutoDetectBrowserEnabled)
            XCTAssertFalse(MeetingTranscriptionSetupDraft(settings: settings).browserDetectionEnabled)
        }
    }

    func testUpdateDoesNotRecordTheDefaultOnAnInstallationThatAlreadyStarted() throws {
        // An earlier version already ran the first-launch bootstrap, finished or still in onboarding.
        for onboardingCompleted in [true, false] {
            try self.withSettings { defaults, settings in
                defaults.set(onboardingCompleted, forKey: SettingsStore.Keys.onboardingCompleted)
                SettingsStore.bootstrapOnboardingState(
                    in: defaults,
                    isTrueFirstOpen: true,
                    hasLegacyUsageSignals: false,
                    defaultLanguageID: "ru"
                )

                XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserDefaultEnabled))
                XCTAssertFalse(settings.meetingAutoDetectBrowserEnabled, "onboarding completed: \(onboardingCompleted)")
                XCTAssertFalse(MeetingTranscriptionSetupDraft(settings: settings).browserDetectionEnabled)
            }
        }
    }

    func testLegacyUsagePreventsEnablingBrowserInspectionOnFirstRecordedOpen() throws {
        try self.withSettings { defaults, settings in
            SettingsStore.bootstrapOnboardingState(
                in: defaults,
                isTrueFirstOpen: true,
                hasLegacyUsageSignals: true,
                defaultLanguageID: "ru"
            )

            XCTAssertFalse(settings.meetingAutoDetectBrowserEnabled)
        }
    }

    func testLaunchBootstrapDetectsEarlierUsageItself() throws {
        // The entry point AppDelegate calls, with its own legacy usage detection.
        try self.withSettings { defaults, settings in
            settings.bootstrapOnboardingState(isTrueFirstOpen: true)
            XCTAssertEqual(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserDefaultEnabled) as? Bool, true)
            XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled)
        }
        try self.withSettings { defaults, settings in
            defaults.set("custom-provider", forKey: SettingsStore.Keys.selectedProviderID)
            settings.bootstrapOnboardingState(isTrueFirstOpen: true)
            XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserDefaultEnabled))
            XCTAssertFalse(settings.meetingAutoDetectBrowserEnabled)
        }
    }

    func testExplicitChoiceOnEarlierInstallationSurvivesRelaunch() throws {
        try self.withSettings { defaults, settings in
            XCTAssertFalse(settings.meetingAutoDetectBrowserEnabled)
            settings.meetingAutoDetectBrowserEnabled = true
            XCTAssertTrue(SettingsStore(defaults: defaults, initializeDesktop: false).meetingAutoDetectBrowserEnabled)
            settings.meetingAutoDetectBrowserEnabled = false
            XCTAssertFalse(SettingsStore(defaults: defaults, initializeDesktop: false).meetingAutoDetectBrowserEnabled)
            XCTAssertNil(defaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserDefaultEnabled))
        }
    }

    func testNewInstallationDefaultReachesSignedInProfileWhileItsChoiceStaysPrivate() throws {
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
        SettingsStore.bootstrapOnboardingState(
            in: defaults,
            isTrueFirstOpen: true,
            hasLegacyUsageSignals: false,
            defaultLanguageID: "ru"
        )
        PrivateProfileStorage.select(account)
        XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled, "the installation default reaches a signed-in profile")
        settings.meetingAutoDetectBrowserEnabled = false
        XCTAssertFalse(settings.meetingAutoDetectBrowserEnabled)

        PrivateProfileStorage.select(guest)
        XCTAssertTrue(settings.meetingAutoDetectBrowserEnabled, "an account's opt-out stays in that profile")
        XCTAssertNil(guestDefaults.object(forKey: SettingsStore.Keys.meetingAutoDetectBrowserEnabled))

        PrivateProfileStorage.select(account)
        XCTAssertFalse(SettingsStore(defaults: defaults, initializeDesktop: false).meetingAutoDetectBrowserEnabled)
    }

    private func withSettings(_ check: (UserDefaults, SettingsStore) -> Void) throws {
        let suite = "MeetingBrowserDetectionPreferences.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        check(defaults, SettingsStore(defaults: defaults, initializeDesktop: false))
    }
}
