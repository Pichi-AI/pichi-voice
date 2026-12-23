import Foundation
import XCTest

@testable import FluidVoice_Debug

/// The plugin travels inside the app, hidden files included, so connecting an agent needs no download.
final class AgentPluginBundleTests: XCTestCase {
    func testTheAppCarriesThePluginFromTheRepository() throws {
        let fixture = try AgentPluginFixture(self)
        let environment = AgentPluginEnvironment.current()
        let shipped = try AgentPluginPackage(package: XCTUnwrap(environment.package), helper: URL(fileURLWithPath: "/helper"))
        let repository = try AgentPluginPackage(package: XCTUnwrap(fixture.environment.package), helper: URL(fileURLWithPath: "/helper"))
        XCTAssertEqual(shipped.marketplace, repository.marketplace)
        XCTAssertEqual(shipped.extensionFiles, repository.extensionFiles)
        XCTAssertNotNil(shipped.plugin[".mcp.json"])
        XCTAssertNotNil(shipped.plugin["skills/recordings/SKILL.md"])
    }
}
