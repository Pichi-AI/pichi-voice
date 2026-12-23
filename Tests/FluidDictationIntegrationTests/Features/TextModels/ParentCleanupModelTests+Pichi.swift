@testable import FluidVoice_Debug
import XCTest

// Two parent tests are about the parent's own Fluid Intelligence models. They skip themselves when no provider is
// registered, as in the parent's public build. Pichi registers S1 Mini at that boundary, which has none of those models.
// So while one of these tests runs, the registry is empty like in that build and the parent's own condition decides.
// The parent's files stay as they are; the skip registry lists both tests.

extension ModelPickerTests {
    override func setUpWithError() throws {
        try super.setUpWithError()
        self.leaveRegistryEmpty(for: "testOnlySplash12CarriesTheNewLabelInTheCleanupCatalog")
    }
}

extension CleanupModesTests {
    override func setUpWithError() throws {
        try super.setUpWithError()
        self.leaveRegistryEmpty(for: "testEmailComesWithTheLatestSplashAndRippleReleases")
    }
}

private extension XCTestCase {
    func leaveRegistryEmpty(for test: String) {
        guard self.name.contains(test), PrivateAIProviderFeature.shared.providerID == S1MiniProviderFeature.shared.providerID else { return }
        let registered = PrivateAIProviderRegistry.feature
        PrivateAIProviderRegistry.feature = NoTextModelProvider()
        self.addTeardownBlock { PrivateAIProviderRegistry.feature = registered }
    }
}

private struct NoTextModelProvider: PrivateAIProviderFeatureProviding {
    let isAvailable = false
    let providerID = "none"
    let providerName = ""
    let promptSelectionID = ""
    let defaultModelID = ""
    let selectedModelDefaultsKey = "NoTextModelProviderModel"
    let localModelPathDefaultsKey = "NoTextModelProviderPath"
    let prefixCacheDefaultsKey = "NoTextModelProviderPrefixCache"
    let boostDefaultsKey = "NoTextModelProviderBoost"
    let modelDirectoryName = "NoTextModelProvider"

    func modelIDs() -> [String] { [] }
    func model(id _: String) -> PrivateAIRegisteredModel? { nil }
    func canonicalModelID(for _: String) -> String? { nil }
    func isKnownModelID(_: String) -> Bool { false }
}

final class ParentCleanupModelTests: XCTestCase {
    /// The reason for the two skips. When this fails, Pichi has models of the parent and the skips above must go.
    func testPichiRegistersAProviderWithoutTheParentsModels() {
        XCTAssertTrue(PrivateAIProviderFeature.shared.isAvailable)
        XCTAssertEqual(PrivateAIProviderFeature.shared.providerID, S1MiniProviderFeature.shared.providerID)
        for id in ["fluid-1.2-splash", "fluid-1.1-ripple", "fluid-1.1-splash", "fluid-1-pico-96k-dflash", "fluid-1-mini-96k-dflash"] {
            XCTAssertNil(PrivateAIModelRegistry.model(id: id), id)
        }
    }
}
