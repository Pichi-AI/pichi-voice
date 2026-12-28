import AppKit
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: the settings that the parent's backup format lacks travel in a backup, and a backup without them
/// changes nothing.
@MainActor
final class PichiBackupPreferencesTests: XCTestCase {
    private func withSettings(_ body: (SettingsStore) throws -> Void) throws {
        let suite = "PichiBackupPreferences-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let appearance = NSApplication.shared.appearance
        defer {
            // Choosing a theme changes the running application too.
            NSApplication.shared.appearance = appearance
            defaults.removePersistentDomain(forName: suite)
        }
        try body(SettingsStore(defaults: defaults, initializeDesktop: false))
    }

    private let changed = PichiBackupPreferences(
        themePreference: .dark,
        notchPresentationMode: .minimal,
        fluidMeetEnabled: false,
        meetingAutoDetectEnabled: false,
        meetingAutoDetectBrowserEnabled: false,
        meetingFollowCallMicrophone: false
    )

    func testChangedSettingsReturnFromABackupFile() throws {
        try self.withSettings { settings in
            let initial = settings.pichiBackupPreferences
            settings.restorePichiPreferences(from: self.changed, meetingIsActive: false)
            let file = try JSONEncoder().encode(settings.makeBackupPayload())
            settings.restorePichiPreferences(from: initial, meetingIsActive: false)
            XCTAssertNotEqual(settings.pichiBackupPreferences, self.changed)

            settings.restore(from: try JSONDecoder().decode(SettingsBackupPayload.self, from: file))
            XCTAssertEqual(settings.pichiBackupPreferences, self.changed)
        }
    }

    func testABackupFromAnEarlierVersionLeavesTheSettingsAlone() throws {
        try self.withSettings { settings in
            var values = try XCTUnwrap(JSONSerialization.jsonObject(
                with: JSONEncoder().encode(settings.makeBackupPayload())
            ) as? [String: Any])
            XCTAssertNotNil(values.removeValue(forKey: "pichiPreferences"))
            let earlier = try JSONDecoder().decode(SettingsBackupPayload.self, from: JSONSerialization.data(withJSONObject: values))
            XCTAssertNil(earlier.pichiPreferences)

            settings.restorePichiPreferences(from: self.changed, meetingIsActive: false)
            settings.restore(from: earlier)
            XCTAssertEqual(settings.pichiBackupPreferences, self.changed)
        }
    }

    func testMeetingsAreNotTurnedOffUnderARunningMeeting() throws {
        try self.withSettings { settings in
            settings.restorePichiPreferences(from: self.changed, meetingIsActive: true)
            XCTAssertTrue(settings.fluidMeetEnabled)
            XCTAssertFalse(settings.meetingAutoDetectEnabled, "the other settings are restored")

            settings.fluidMeetEnabled = false
            settings.restorePichiPreferences(from: PichiBackupPreferences(fluidMeetEnabled: true), meetingIsActive: true)
            XCTAssertTrue(settings.fluidMeetEnabled)
        }
    }

    /// Consents and the audio retention period stay with the Mac they were chosen on.
    func testConsentsAndAudioRetentionAreNotInTheBackup() throws {
        try self.withSettings { settings in
            settings.meetingAudioRetentionPolicy = .afterTranscription
            XCTAssertFalse(settings.meetingVideoEnabled)
            settings.meetingVideoEnabled = true
            XCTAssertTrue(settings.meetingVideoEnabled)
            let file = String(decoding: try JSONEncoder().encode(settings.makeBackupPayload()), as: UTF8.self)
            for name in ["RetentionPolicy", "ImageSharing", "CalendarEnabled", "eetingVideo", "localAPI", "launchAtStartup", "interfaceLanguage"] {
                XCTAssertFalse(file.contains(name), name)
            }
        }
    }
}
