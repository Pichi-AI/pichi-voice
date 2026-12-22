@testable import FluidVoice_Debug
import Foundation
import XCTest

/// "Send Immediately" of 0.5.3 is gone. Whoever switched it off must not get the shorter default countdown.
@MainActor
final class SpokenSendUpdateTests: XCTestCase {
    private func withSettings(_ body: (SettingsStore, UserDefaults) throws -> Void) throws {
        let suite = "pichi-test-spoken-send-update-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(SettingsStore(defaults: defaults, initializeDesktop: false), defaults)
    }

    func testSwitchedOffSendImmediatelyBecomesTheLongestWait() throws {
        try self.withSettings { settings, defaults in
            XCTAssertEqual(settings.spokenSendWait, .normal, "A new installation keeps the usual wait")
            defaults.set(true, forKey: "SpokenSendImmediatelyEnabled")
            XCTAssertEqual(settings.spokenSendWait, .normal)
            defaults.set(false, forKey: "SpokenSendImmediatelyEnabled")
            XCTAssertEqual(settings.spokenSendWait, .long)
            XCTAssertEqual(settings.makeBackupPayload().spokenSendWait, .long, "A new backup carries the kept choice")

            settings.spokenSendWait = .short
            XCTAssertEqual(settings.spokenSendWait, .short, "A choice made after the update wins")
        }
    }

    func testOldBackupKeepsSwitchedOffSendImmediately() throws {
        for (oldValue, expected) in [(false, SettingsStore.SpokenSendWait.long), (true, .short)] {
            try self.withSettings { settings, _ in
                let current = try JSONEncoder().encode(settings.makeBackupPayload())
                var old = try XCTUnwrap(JSONSerialization.jsonObject(with: current) as? [String: Any])
                old["spokenSendWait"] = nil
                old["spokenSendImmediatelyEnabled"] = oldValue
                let payload = try JSONDecoder().decode(
                    SettingsBackupPayload.self,
                    from: JSONSerialization.data(withJSONObject: old)
                )
                settings.spokenSendWait = .short
                settings.restore(from: payload)
                XCTAssertEqual(settings.spokenSendWait, expected)
            }
        }
    }
}
