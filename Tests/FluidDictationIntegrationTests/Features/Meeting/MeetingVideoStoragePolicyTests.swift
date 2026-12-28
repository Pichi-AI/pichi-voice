@testable import FluidVoice_Debug
import XCTest

final class MeetingVideoStoragePolicyTests: XCTestCase {
    private typealias Policy = MeetingVideoStoragePolicy
    private let sound = MeetingPCMStoragePolicy.requiredFreeBytes(trackCount: 2)

    func testVideoStartsWithAGigabyteMoreThanTheSoundNeeds() {
        let least = self.sound + 1_073_741_824
        XCTAssertEqual([least - 1, least, least + 1].map(Policy.canStart), [false, true, true])
    }

    func testVideoEndsWhenOnlyTheRoomForTheSoundIsLeft() {
        XCTAssertEqual([self.sound - 1, self.sound, self.sound + 1].map(Policy.canContinue), [false, false, true])
    }

    func testFreeRoomIsReadOnlyWhereAFolderIs() throws {
        XCTAssertGreaterThan(try XCTUnwrap(Policy.freeBytes(at: FileManager.default.temporaryDirectory)), 0)
        XCTAssertNil(Policy.freeBytes(at: URL(fileURLWithPath: "/no-such-folder-\(UUID().uuidString)")))
    }
}
