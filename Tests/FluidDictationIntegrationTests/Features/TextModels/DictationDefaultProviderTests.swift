@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: which provider processes a dictation of the main shortcut, and what is still missing before it can. Kept from
/// the standalone script that the parent dropped.
final class DictationDefaultProviderTests: XCTestCase {
    private func provider(_ selection: SettingsStore.DictationPromptSelection, selected: String, own: String = "", model: String = "") -> String {
        DictationDefaultProvider.providerID(
            selection: selection,
            configuration: .init(providerID: own, modelName: model),
            selectedProviderID: selected,
            privateProviderID: "fluid-1"
        )
    }

    func testTheProviderComesFromTheStyleOnlyWhenItIsComplete() {
        XCTAssertEqual(self.provider(.off, selected: "openai", own: "openrouter", model: "model"), "")
        XCTAssertEqual(self.provider(.privateAI, selected: "openai"), "fluid-1")
        XCTAssertEqual(self.provider(.default, selected: "openai"), "openai")
        XCTAssertEqual(self.provider(.default, selected: "openai", own: " openrouter ", model: " model "), "openrouter")
        XCTAssertEqual(self.provider(.profile("style"), selected: "openai", own: "custom-provider", model: "model"), "custom-provider")
        XCTAssertEqual(self.provider(.default, selected: "fluid-1"), "fluid-1")
        XCTAssertEqual(self.provider(.profile("style"), selected: "fluid-1"), "")
        XCTAssertEqual(self.provider(.default, selected: "fluid-1", own: "openai"), "")
        XCTAssertEqual(self.provider(.default, selected: "openai", own: "openrouter"), "openai")
        XCTAssertEqual(self.provider(.default, selected: "openai", model: "model"), "openai")
    }

    func testOnlyMissingSetupBlocksAProvider() {
        func issue(key: Bool, needsKey: Bool = true, model: Bool = true, verified: Bool = false, failed: Bool = false) -> Bool {
            DictationDefaultProvider.setupIssue(
                requiresAPIKey: needsKey,
                hasAPIKey: key,
                hasModel: model,
                isVerified: verified,
                verificationFailed: failed
            ) != nil
        }
        XCTAssertTrue(issue(key: false, verified: true), "A missing key")
        XCTAssertFalse(issue(key: false, needsKey: false, verified: true), "A provider that needs no key")
        XCTAssertTrue(issue(key: true, model: false), "A missing model")
        XCTAssertFalse(issue(key: true), "The optional check must not block a configured provider")
        XCTAssertTrue(issue(key: true, failed: true), "A failed check")
    }
}
