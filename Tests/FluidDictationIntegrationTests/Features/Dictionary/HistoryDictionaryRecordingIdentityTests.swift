@testable import FluidVoice_Debug
import Foundation
import XCTest

final class HistoryDictionaryRecordingIdentityTests: XCTestCase {
    /// Learned pronunciations keep this ID as their recording. A different digest would orphan them.
    func testARecordingKeepsItsIdentityBetweenReleases() throws {
        let entry = try XCTUnwrap(UUID(uuidString: "6F9619FF-8B86-4011-B42D-00C04FC964FF"))
        XCTAssertEqual(HistoryDictionaryAudioLearningService.recordingID(entryID: entry, fileName: "dictation-1.wav").uuidString,
                       "139FD832-BC2A-8508-9AAB-BD7F783D100B")
    }
}
