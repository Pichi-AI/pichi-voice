import XCTest
@testable import PichiVoiceMobile

final class MobileAudioStorageOverrideTests: XCTestCase {
    func testOnlyEncryptionOrDraftDeliveryForcesRecordingWithoutAudio() {
        XCTAssertNil(MobileAudioStorageOverride(encryptsLocalRecordings: false, deliversDrafts: false))
        XCTAssertEqual(MobileAudioStorageOverride(encryptsLocalRecordings: true, deliversDrafts: false), .encryption)
        XCTAssertEqual(MobileAudioStorageOverride(encryptsLocalRecordings: false, deliversDrafts: true), .drafts)
        // Drafts force encryption as well, so turning encryption off would not help: name the drafts.
        XCTAssertEqual(MobileAudioStorageOverride(encryptsLocalRecordings: true, deliversDrafts: true), .drafts)
        XCTAssertNotEqual(MobileAudioStorageOverride.drafts.explanation, MobileAudioStorageOverride.encryption.explanation)
    }
}
