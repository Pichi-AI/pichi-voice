@testable import FluidVoice_Debug
import XCTest

/// Pichi: a successful model check is remembered per provider, endpoint, key and model, survives a
/// relaunch, forgets one model at a time and keeps only a bounded set of hashed entries.
@MainActor
final class PichiProviderModelVerificationStoreTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        self.suiteName = "pichi.model-verification-tests.\(UUID().uuidString)"
        self.defaults = UserDefaults(suiteName: self.suiteName)
    }

    override func tearDown() {
        self.defaults.removePersistentDomain(forName: self.suiteName)
        self.defaults = nil
        super.tearDown()
    }

    private func identity(_ model: String, key: String = "secret", endpoint: String = "https://example.com/v1",
                          provider: String = "openrouter") -> String {
        ProviderModelVerificationStore.identity(providerID: provider, baseURL: endpoint, apiKey: key, model: model)
    }

    func testSuccessIsRememberedPerIdentityAndSurvivesRelaunch() {
        let store = ProviderModelVerificationStore(defaults: self.defaults)
        let first = self.identity("model-a"), second = self.identity("model-b")
        XCTAssertFalse(store.contains(first))
        store.recordSuccess(first)
        XCTAssertTrue(store.contains(first))
        XCTAssertFalse(store.contains(second), "Another model never reuses this check")
        store.recordSuccess(second)

        let reloaded = ProviderModelVerificationStore(defaults: self.defaults)
        XCTAssertTrue(reloaded.contains(first) && reloaded.contains(second))
        XCTAssertFalse(reloaded.contains(self.identity("model-a", key: "changed")))
        XCTAssertFalse(reloaded.contains(self.identity("model-a", endpoint: "https://other.example/v1")))
        XCTAssertFalse(reloaded.contains(self.identity("model-a", provider: "other-provider")))
        XCTAssertEqual(self.identity(" model-a "), first, "Surrounding whitespace is not part of the identity")

        reloaded.remove(first)
        XCTAssertFalse(reloaded.contains(first))
        XCTAssertTrue(reloaded.contains(second), "A failed recheck forgets only its own model")
        reloaded.clearInMemory()
        XCTAssertFalse(reloaded.contains(second))
        XCTAssertTrue(ProviderModelVerificationStore(defaults: self.defaults).contains(second),
                      "Clearing memory leaves the stored checks for the profile")
    }

    /// A signed-in profile keeps its own settings, so guest preferences must not decide its model checks.
    func testLocalModelChecksReadTheSettingsOfTheActiveProfile() {
        let settings = SettingsStore(defaults: self.defaults, initializeDesktop: false)
        let feature = PrivateAIProviderFeature.shared
        self.defaults.set("synthetic-backend", forKey: SettingsStore.privateAIBackendPreferenceDefaultsKey)
        self.defaults.set("synthetic-model", forKey: feature.selectedModelDefaultsKey)
        self.defaults.set("/synthetic/path", forKey: feature.localModelPathDefaultsKey)

        let input = PrivateAIProviderPromptFormat.VerificationInput(settings: settings)
        XCTAssertEqual(input.backendPreference, "synthetic-backend")
        XCTAssertEqual(input.configuredModelSelection, "synthetic-model")
        XCTAssertEqual(input.configuredLocalModelPath, "/synthetic/path")
        XCTAssertNil(input.selectedModelID)
        XCTAssertEqual(DashboardRecommendationsController.Selection(settings: settings).cleanupID, "synthetic-model")
    }

    func testStoreKeepsTheNewestBoundedHashesOnly() throws {
        let store = ProviderModelVerificationStore(defaults: self.defaults)
        for index in 0..<(ProviderModelVerificationStore.maximumEntries + 44) {
            store.recordSuccess(self.identity("model-\(index)"), now: Date(timeIntervalSince1970: Double(index)))
        }
        let saved = try XCTUnwrap(self.defaults.dictionary(forKey: ProviderModelVerificationStore.defaultsKey))
        XCTAssertEqual(saved.count, ProviderModelVerificationStore.maximumEntries)
        XCTAssertTrue(saved.keys.allSatisfy { $0.count == 64 && !$0.contains("secret") }, "Only hashes are stored")
        XCTAssertFalse(store.contains(self.identity("model-0")), "The oldest check is evicted first")
        XCTAssertTrue(store.contains(self.identity("model-\(ProviderModelVerificationStore.maximumEntries + 43)")))
    }

    func testMalformedStoredEntriesAreIgnored() {
        self.defaults.set(["bad": Double.nan, String(repeating: "a", count: 64): Double.infinity],
                          forKey: ProviderModelVerificationStore.defaultsKey)
        let store = ProviderModelVerificationStore(defaults: self.defaults)
        XCTAssertFalse(store.contains("bad"))
        XCTAssertFalse(store.contains(String(repeating: "a", count: 64)))
    }
}
