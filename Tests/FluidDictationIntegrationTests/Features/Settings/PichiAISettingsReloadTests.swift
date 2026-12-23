@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Returning to the cached AI Settings page reloads it only after settings changed elsewhere.
@MainActor
final class PichiAISettingsReloadTests: XCTestCase {
    func testReturningToAISettingsReloadsOnlyAfterAChange() throws {
        let suite = "PichiAISettingsReload.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        let model = AIEnhancementSettingsViewModel(settings: settings, menuBarManager: MenuBarManager(),
                                                   promptTest: DictationPromptTestCoordinator())
        // Unscoped defaults belong to no private profile, so the page stays current.
        XCTAssertTrue(model.profileIsCurrent)

        XCTAssertTrue(model.onAppear(), "The first visit loads settings")
        XCTAssertFalse(model.onAppear(), "Returning without a change keeps the built page")

        let wasOff = model.isDictationPromptOff
        settings.isDictationPromptOff = !wasOff
        XCTAssertEqual(model.isDictationPromptOff, wasOff, "A change elsewhere waits for the next visit")
        XCTAssertTrue(model.onAppear(), "A change made elsewhere reloads the page")
        XCTAssertEqual(model.isDictationPromptOff, !wasOff)
        XCTAssertFalse(model.onAppear(), "Loading's own normalization does not schedule another reload")
        withExtendedLifetime(model) {}
    }
}
