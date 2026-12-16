@testable import FluidVoice_Debug
import XCTest

/// Pichi: the shared correction archive is the archive scoped to the current private profile, so the
/// training examples of one profile never land in another profile's folder.
@MainActor
final class PichiDictionaryCorrectionArchiveScopeTests: XCTestCase {
    func testSharedArchiveIsTheCurrentProfilesScopedArchive() {
        let profile = PrivateProfileStorage.current
        XCTAssertTrue(DictionaryCorrectionArchive.shared === DictionaryCorrectionArchive.scoped(to: profile),
                      "The shared archive resolves the current profile on each use")
        XCTAssertTrue(DictionaryCorrectionArchive.scoped(to: profile) === DictionaryCorrectionArchive.scoped(to: profile),
                      "One profile has one archive")
    }
}
