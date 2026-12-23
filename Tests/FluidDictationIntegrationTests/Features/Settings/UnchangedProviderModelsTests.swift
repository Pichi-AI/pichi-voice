import Combine
@testable import FluidVoice_Debug
import Foundation
import XCTest

/// `ContentView` writes the normalized provider models on every launch. The same value must not
/// redraw every view that observes the settings.
@MainActor
final class UnchangedProviderModelsTests: XCTestCase {
    func testWritingTheSameModelsAnnouncesNothing() throws {
        let suite = "UnchangedProviderModelsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults, initializeDesktop: false)
        var changes = 0
        let observation = settings.objectWillChange.sink { _ in changes += 1 }
        defer { observation.cancel() }

        settings.availableModelsByProvider = [:]
        settings.selectedModelByProvider = [:]
        XCTAssertEqual(changes, 0, "An empty profile has nothing to write")

        settings.availableModelsByProvider = ["openai": ["synthetic-model"]]
        settings.selectedModelByProvider = ["openai": "synthetic-model"]
        XCTAssertEqual(changes, 2)

        settings.availableModelsByProvider = settings.availableModelsByProvider
        settings.selectedModelByProvider = settings.selectedModelByProvider
        XCTAssertEqual(changes, 2, "The launch writes back what it has just read")

        settings.selectedModelByProvider = [:]
        XCTAssertEqual(changes, 3)
        XCTAssertEqual(settings.selectedModelByProvider, [:])
        XCTAssertEqual(settings.availableModelsByProvider, ["openai": ["synthetic-model"]])
    }
}
