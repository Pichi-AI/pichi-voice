@testable import FluidVoice_Debug
import XCTest

final class DictionaryAudioSpanClaimTests: XCTestCase {
    func testRepeatedAndOverlappingPhrasesAlsoProtectTheSavedSpelling() {
        let entries = [SettingsStore.CustomDictionaryEntry(triggers: ["ёлка ёлка", "ёлка - у дома"], replacement: "Fir Tree")]
        let words = ["Ёлка!", "ёлка", "ЁЛКА", "у", "дома.", "fir", "tree?", "ёлка", "у"]
        XCTAssertEqual(DictionaryAudioSpan.textClaimed(words: words, entries: entries), Set(0...6))
    }

    func testEmptyTokensInTheTranscriptDoNotJoinTwoWords() {
        let entries = [SettingsStore.CustomDictionaryEntry(triggers: ["one two", "..."], replacement: "three")]
        let words = ["one", "!", "two", "one", "two", "three", "one"]
        XCTAssertEqual(DictionaryAudioSpan.textClaimed(words: words, entries: entries), [3, 4, 5])
        XCTAssertTrue(DictionaryAudioSpan.textClaimed(words: [], entries: entries).isEmpty)
        XCTAssertTrue(DictionaryAudioSpan.textClaimed(words: words, entries: []).isEmpty)
    }
}
