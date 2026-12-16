@testable import FluidVoice_Debug
import XCTest

/// Pichi: the shared correction archive is the archive scoped to the current private profile, so the
/// training examples of one profile never land in another profile's folder.
@MainActor
final class PichiDictionaryCorrectionArchiveScopeTests: XCTestCase {
    func testSharedArchiveFollowsTheCurrentProfileAcrossASwitchAndBack() throws {
        let original = PrivateProfileStorage.current
        let originalAdmitted = PrivateProfileStorage.acceptsNewWork
        defer {
            PrivateProfileStorage.select(original)
            if !originalAdmitted { PrivateProfileStorage.closeAdmission() }
        }

        let firstArchive = DictionaryCorrectionArchive.shared
        XCTAssertTrue(firstArchive === DictionaryCorrectionArchive.scoped(to: original),
                      "The shared archive is the current profile's scoped archive")
        XCTAssertTrue(DictionaryCorrectionArchive.scoped(to: original) === firstArchive, "One profile has one archive")

        // A second synthetic profile: the shared archive must resolve it on the next use, not stay captured.
        let second = try PrivateProfileStorage.proposed(context: nil, generation: UUID())
        PrivateProfileStorage.select(second)
        let secondArchive = DictionaryCorrectionArchive.shared
        XCTAssertFalse(secondArchive === firstArchive, "Another profile gets its own archive")
        XCTAssertTrue(secondArchive === DictionaryCorrectionArchive.scoped(to: PrivateProfileStorage.current))
        XCTAssertTrue(DictionaryCorrectionArchive.shared === secondArchive, "The second profile keeps one archive")

        // Back on the first profile the shared archive follows again.
        PrivateProfileStorage.select(original)
        XCTAssertTrue(DictionaryCorrectionArchive.shared === DictionaryCorrectionArchive.scoped(to: original))
        XCTAssertFalse(DictionaryCorrectionArchive.shared === secondArchive)
    }
}
