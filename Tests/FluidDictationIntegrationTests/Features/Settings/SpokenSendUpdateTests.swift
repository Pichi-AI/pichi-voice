@testable import FluidVoice_Debug
import Foundation
import XCTest

/// "Send Immediately" of 0.5.3 is gone, and Spoken Send always sends by itself now.
/// Whoever switched it off must not have messages sent for them after the update.
@MainActor
final class SpokenSendUpdateTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "pichi-test-spoken-send-update-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    /// Opens the settings the way the app does at launch.
    private func settings(_ defaults: UserDefaults) -> SettingsStore {
        SettingsStore(defaults: defaults)
    }

    func testSwitchedOffSendImmediatelyTurnsSpokenSendOffOnce() throws {
        try self.withDefaults { defaults in
            defaults.set(true, forKey: "SpokenSendEnabled")
            defaults.set(false, forKey: "SpokenSendImmediatelyEnabled")
            XCTAssertFalse(self.settings(defaults).spokenSendEnabled)

            self.settings(defaults).spokenSendEnabled = true
            XCTAssertTrue(self.settings(defaults).spokenSendEnabled, "The next launch keeps a choice made after the update")
        }
    }

    func testOtherSpokenSendChoicesSurviveTheUpdate() throws {
        for (enabled, immediately) in [(true, true), (true, nil), (false, false)] as [(Bool, Bool?)] {
            try self.withDefaults { defaults in
                defaults.set(enabled, forKey: "SpokenSendEnabled")
                defaults.set(immediately, forKey: "SpokenSendImmediatelyEnabled")
                XCTAssertEqual(self.settings(defaults).spokenSendEnabled, enabled)
            }
        }
    }

    func testOldBackupWithSendImmediatelyOffRestoresSpokenSendOff() throws {
        for (immediately, expected) in [(false, false), (true, true), (nil, true)] as [(Bool?, Bool)] {
            try self.withDefaults { defaults in
                let settings = self.settings(defaults)
                settings.spokenSendEnabled = true
                let current = try JSONEncoder().encode(settings.makeBackupPayload())
                var old = try XCTUnwrap(JSONSerialization.jsonObject(with: current) as? [String: Any])
                XCTAssertNil(old["spokenSendImmediatelyEnabled"], "A new backup does not carry the old switch")
                old["spokenSendImmediatelyEnabled"] = immediately
                let payload = try JSONDecoder().decode(
                    SettingsBackupPayload.self,
                    from: JSONSerialization.data(withJSONObject: old)
                )
                settings.restore(from: payload)
                XCTAssertEqual(settings.spokenSendEnabled, expected)
            }
        }
    }
}
