@testable import FluidVoice_Debug
import XCTest

/// Pichi: the rollback picker names a release by its product version, adds the build only for historical
/// releases that share a marketing version, and falls back to the raw tag for anything else.
@MainActor
final class PichiReleaseBuildOptionDisplayTests: XCTestCase {
    private func label(_ tag: String) -> String {
        SimpleUpdater.ReleaseBuildOption(version: tag, url: URL(string: "https://example.invalid/\(tag)")!).displayVersion
    }

    func testProductTagShowsItsVersionWithoutThePrefix() {
        XCTAssertEqual(self.label("v1.2.3"), "1.2.3")
        XCTAssertEqual(self.label("v1.2.3-beta.4"), "1.2.3-beta.4", "A prerelease keeps its label")
    }

    func testHistoricalTagShowsItsBuild() {
        XCTAssertEqual(self.label("v0.9.0+57-public.1"), "0.9.0 (57)")
    }

    func testUnrecognizedTagIsShownAsIs() {
        XCTAssertEqual(self.label("nightly"), "nightly")
    }
}
