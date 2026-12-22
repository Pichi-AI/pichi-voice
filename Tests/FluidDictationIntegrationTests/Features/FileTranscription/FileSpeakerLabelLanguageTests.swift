@testable import FluidVoice_Debug
import XCTest

/// Pichi: the names and notices a file transcript stores follow the interface language, like a meeting.
final class FileSpeakerLabelLanguageTests: XCTestCase {
    func testAVoiceIsNamedInTheInterfaceLanguage() {
        XCTAssertEqual(SpeakerLabeledTranscriptionPolicy.speakerName("Speaker 2", language: .russian), "Участник 2")
        XCTAssertEqual(SpeakerLabeledTranscriptionPolicy.speakerName("Speaker 2", language: .english), "Speaker 2")
        XCTAssertEqual(SpeakerLabeledTranscriptionPolicy.speakerName("Unknown", language: .russian), "Unknown",
                       "A label without a number stays as it is")
    }

    func testTheNoticesHaveARussianText() {
        let one = "Speaker labels were kept, but 1 short audio section totaling %.1f seconds produced no text."
        XCTAssertEqual(AppLocalization.format(one, language: .russian, bundle: .main, arguments: [0.4]),
                       "Метки говорящих сохранены, но один короткий фрагмент (0,4 с) не дал текста.")
        let many = "Speaker labels were kept, but %lld short audio sections totaling %.1f seconds produced no text."
        XCTAssertEqual(AppLocalization.format(many, language: .russian, bundle: .main, arguments: [2, 1.4]),
                       "Метки говорящих сохранены, но часть коротких фрагментов не дала текста (фрагментов: 2, всего 1,4 с).")
        let unavailable = "Speaker labeling was unavailable for this file. The transcript was completed without speaker labels."
        XCTAssertEqual(AppLocalization.text(unavailable, language: .russian, bundle: .main),
                       "Определить говорящих в этом файле не удалось. Расшифровка готова без меток говорящих.")
    }

    func testOneSkippedSectionHasItsOwnSentence() {
        XCTAssertEqual(
            SpeakerLabeledTranscriptionPolicy.limitationNotice(for: [SpeakerTranscriptGap(startSeconds: 10, endSeconds: 10.5)]),
            AppLocalization.format("Speaker labels were kept, but 1 short audio section totaling %.1f seconds produced no text.", 0.5)
        )
        XCTAssertNil(SpeakerLabeledTranscriptionPolicy.limitationNotice(for: []))
    }
}
