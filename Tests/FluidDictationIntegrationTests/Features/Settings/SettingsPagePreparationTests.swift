@testable import FluidVoice_Debug
import XCTest

final class SettingsPagePreparationTests: XCTestCase {
    func testOnlyAudioUsesItsOwnStartupGateInsteadOfAnExtraDelay() {
        XCTAssertNil(SettingsSection.audio.preparationDelay(reduceMotion: false))
        XCTAssertNil(SettingsSection.audio.preparationDelay(reduceMotion: true))
        for section in SettingsSection.allCases where section != .audio {
            XCTAssertEqual(section.preparationDelay(reduceMotion: false), 240_000_000)
            XCTAssertEqual(section.preparationDelay(reduceMotion: true), 120_000_000)
        }
    }
}
