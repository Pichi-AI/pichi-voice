@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Pichi: "What's new" shows the notes bundled for the installed version. Without them the launch stays quiet and Help
/// opens the history once, also when a recording or another window makes the request wait.
@MainActor
final class PichiReleaseHighlightsPolicyTests: XCTestCase {
    func testWithoutBundledNotesOnlyHelpOpensTheHistoryOnce() throws {
        let owner = UUID()
        var policy = ReleaseHighlightsPolicy()
        XCTAssertNil(policy.presentation(owner: owner, version: "0.5.0", build: "83", eligible: true, hasNotes: false))
        policy.requestManual(owner: owner)
        XCTAssertNil(policy.presentation(owner: owner, version: "0.5.0", build: "83", eligible: false, hasNotes: false))
        XCTAssertNil(policy.presentation(owner: UUID(), version: "0.5.0", build: "83", eligible: true, hasNotes: false))
        XCTAssertEqual(policy.presentation(owner: owner, version: "0.5.0", build: "83", eligible: true, hasNotes: false), .history)
        XCTAssertNil(policy.presentation(owner: owner, version: "0.5.0", build: "83", eligible: true, hasNotes: false))
        XCTAssertTrue(policy.seenVersions.isEmpty)
        XCTAssertNil(policy.session)

        guard case let .notes(shipped)? = policy.presentation(owner: owner, version: "0.5.0", build: "83", eligible: true, hasNotes: true)
        else { return XCTFail("Bundled notes must open on their own") }
        XCTAssertFalse(shipped.manual)
        XCTAssertEqual(policy.finishDismiss(id: shipped.id, eligible: true), true)
        policy.requestManual(owner: owner)
        guard case let .notes(reopened)? = policy.presentation(owner: owner, version: "0.5.0", build: "83", eligible: true, hasNotes: true)
        else { return XCTFail("Help must open the notes again") }
        XCTAssertTrue(reopened.manual)
        XCTAssertEqual(policy.finishDismiss(id: reopened.id, eligible: true), true)
    }
}
