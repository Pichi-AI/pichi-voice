@testable import FluidVoice_Debug
import Foundation
import XCTest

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

    func testOnlyInstallationDefaultIsSharedBetweenProfiles() {
        XCTAssertTrue(PrivateProfileDefaults.sharedDeviceKeys.contains(SettingsStore.Keys.meetingAutoDetectBrowserDefaultEnabled))
        XCTAssertFalse(PrivateProfileDefaults.sharedDeviceKeys.contains(SettingsStore.Keys.meetingAutoDetectBrowserEnabled))
    }

    private func withSettings(_ check: (UserDefaults, SettingsStore) -> Void) throws {
        let suite = "MeetingBrowserDetectionPreferences.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        check(defaults, SettingsStore(defaults: defaults, initializeDesktop: false))
    }
}
