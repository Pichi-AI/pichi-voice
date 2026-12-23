@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
/// Asking macOS about the login item takes tens of milliseconds, so the launch never waits for it.
@MainActor
final class LaunchAtStartupStatusTests: XCTestCase {
    private var savedPreference: Any?

    override func setUp() async throws {
        try await super.setUp()
        self.savedPreference = UserDefaults.standard.object(forKey: "LaunchAtStartup")
    }

    override func tearDown() async throws {
        if let savedPreference { UserDefaults.standard.set(savedPreference, forKey: "LaunchAtStartup") }
        else { UserDefaults.standard.removeObject(forKey: "LaunchAtStartup") }
        try await super.tearDown()
    }

    func testCreatingSettingsShowsTheLastAnswerWithoutAskingMacOS() throws {
        let suite = "LaunchAtStartupStatusTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        UserDefaults.standard.set(true, forKey: "LaunchAtStartup")
        SettingsStore.launchAtStartupReadsForTesting.withLock { $0.removeAll() }

        let settings = SettingsStore(defaults: defaults)

        XCTAssertTrue(settings.launchAtStartup)
        XCTAssertEqual(SettingsStore.launchAtStartupReadsForTesting.withLock { $0 }, [])
    }

    func testRefreshAsksMacOSOnceAwayFromTheMainThread() async throws {
        let suite = "LaunchAtStartupStatusTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        UserDefaults.standard.set(true, forKey: "LaunchAtStartup")
        let settings = SettingsStore(defaults: defaults)
        SettingsStore.launchAtStartupReadsForTesting.withLock { $0.removeAll() }

        await settings.refreshLaunchAtStartupStatusInBackground()

        XCTAssertEqual(SettingsStore.launchAtStartupReadsForTesting.withLock { $0 }, [false])
        XCTAssertFalse(settings.launchAtStartup, "The test host is not a login item, so macOS corrects the saved answer")
    }

    func testAnAnswerOlderThanTheChoiceIsDropped() async throws {
        let suite = "LaunchAtStartupStatusTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        SettingsStore.launchAtStartupReadsForTesting.withLock { $0.removeAll() }
        let answer = DispatchSemaphore(value: 0)
        SettingsStore.launchAtStartupAnswerGateForTesting.withLock { $0 = { answer.wait() } }
        defer { SettingsStore.launchAtStartupAnswerGateForTesting.withLock { $0 = nil } }

        let refresh = Task { await settings.refreshLaunchAtStartupStatusInBackground() }
        let deadline = Date().addingTimeInterval(10)
        while SettingsStore.launchAtStartupReadsForTesting.withLock({ $0.isEmpty }), Date() < deadline {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        // The test host is not a login item, so choosing Off changes nothing in macOS.
        settings.setLaunchAtStartup(false)
        // Stands for the saved choice; any later answer would write over it.
        UserDefaults.standard.set(true, forKey: "LaunchAtStartup")
        answer.signal()
        await refresh.value

        XCTAssertEqual(SettingsStore.launchAtStartupReadsForTesting.withLock { $0.first }, false, "macOS was asked in the background")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "LaunchAtStartup"), "The late answer writes nothing")
    }
}
#endif
