@testable import FluidVoice_Debug
import Foundation
import XCTest

/// The text privacy model store stages each download in its own folder. A later install
/// removes what an exited process left there and never another entry.
final class TranscriptPrivacyModelStoreStagingTests: XCTestCase {
    private struct SyntheticFailure: Error {}

    func testInstallRemovesStaleStagesOfExitedProcessesAndItsOwnStageOnFailure() async throws {
        let root = try PichiStagedModelDirectoryTests.temporaryRoot()
        let outside = try PichiStagedModelDirectoryTests.temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        let leftovers = try StagedLeftovers(in: root, stagePrefix: ".download-", backupPrefix: ".backup-", outside: outside)
        let store = PichiTranscriptPrivacyModelStore(directory: root) { _, _, _ in throw SyntheticFailure() }
        do {
            _ = try await store.ensureInstalled()
            XCTFail("A failed download must not install the model")
        } catch is SyntheticFailure {}
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), Set(leftovers.kept))
        leftovers.assertOutsideUntouched()
    }
}
