@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// Pichi: the window that remembers a corrected word. The common states stand on the pictures of the app's windows;
/// here are the ones that only a person with saved audio, a wrong match or a failed save gets to see.
extension PichiRussianPagesTests {
    private typealias Session = AutomaticDictionaryTrainingSession

    /// A card of the window. In the window several cards stand in one list, alone a card has its own title.
    private func card(_ session: Session, inList: Bool = true) -> some View {
        AutomaticDictionaryCorrectionOverlayView(
            session: session, displayDuration: 10, onDismiss: {}, onConfirm: {}, onIgnore: {}, onFrequencyChange: { _ in },
            onDisableSuggestions: {}, grouped: inList
        )
    }

    private func session(_ candidate: AutomaticDictionaryCorrectionCandidate, learning: DictionaryAudioLearningService? = nil,
                         isSaved: Bool = false) -> Session {
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [candidate.heardText], replacement: candidate.correctedText)
        let receipt = DictionaryAudioLearningService.SavedCorrection(
            id: candidate.id, entry: entry, heardText: candidate.heardText, correctedText: candidate.correctedText,
            profile: PrivateProfileStorage.current, createdEntry: true
        )
        return Session(candidate: candidate, asr: AppServices.shared.asr, audioLearning: learning, savedCorrection: isSaved ? receipt : nil)
    }

    func testACorrectionThatIsNotSavedYetHasNoEnglishText() async throws {
        let kept = PichiDefaultsSnapshot(PrivateProfileDefaults.shared, keys: ["DictionarySharedFeatureMatcherEnabled", "DictionaryPronunciationGeneration"])
        let archive = PichiKeptSettings(\.dictionaryCorrectionArchiveEnabled)
        defer {
            kept.restore()
            archive.restore()
        }
        DictionaryMatcherExperiment.setEnabled(true)

        // The person lets the app keep the audio of corrected dictations.
        SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
        var withAudio = AutomaticDictionaryCorrectionCandidate(heardText: "Елкина", correctedText: "Ёлкина")
        let recording = try XCTUnwrap(DictionaryCorrectionRecording(
            model: "Test", rawTranscript: "Елкина", samples: [0.1],
            archiveAdmission: XCTUnwrap(DictionaryCorrectionArchiveAdmission.capture(filePersistenceAllowed: true))
        ))
        withAudio.trainingExample = DictionaryCorrectionExample.make(
            id: withAudio.id, recording: recording, before: "Елкина", after: "Ёлкина", insertedRange: NSRange(location: 0, length: 6),
            heardWord: "Елкина", correctedWord: "Ёлкина"
        )
        let audio = self.session(withAudio)
        try await self.checkPage("Correction with its audio", contains: "Сохраняет это исправление и полное аудио диктовки на этом Mac.", width: 460) {
            self.card(audio)
        }

        // The dictionary put a word in the place of another one. The word is gone by now, so nothing can be learned.
        var wrong = AutomaticDictionaryCorrectionCandidate(heardText: "Ёлкина", correctedText: "Палкина")
        wrong.negativeCorrection = DictionaryNegativeCorrection(
            evidence: DictionaryAcousticEvidence(
                id: UUID(), entryID: UUID(), label: "Ёлкина", profileKey: "test", modelKey: "test", sourceWordRange: 0..<1,
                frames: DictionaryMatchFrames(hiddenSize: 1, values: [1])
            ),
            correctedText: "Палкина", expiresAt: Date().addingTimeInterval(60)
        )
        let match = self.session(wrong)
        try await self.checkPage("Correction of a wrong match", contains: "Не удалось сохранить пример.", width: 460,
                                 pressing: "Это было неверное сопоставление") { self.card(match) }
        XCTAssertEqual(match.screen, .choice, "A match that was not saved stays open")

        // Teaching a word by voice. With the feature off again the window loads no model and the microphone stays shut.
        let training = self.session(.init(heardText: "Елкина", correctedText: "Ёлкина"))
        training.beginTraining()
        DictionaryMatcherExperiment.setEnabled(false)
        XCTAssertEqual(training.variants, ["елкина"])
        try await self.checkPage("Correction, teaching by voice", contains: "Записано", width: 460) { self.card(training) }
        try await self.checkPage("Correction, teaching by voice again", contains: "Запишите для проверки", width: 460,
                                 pressing: "Удалить елкина") { self.card(training) }
        XCTAssertEqual(training.variants, [], "The heard spelling is taken off the list")
    }

    func testASavedCorrectionThatCannotBeUndoneHasNoEnglishText() async throws {
        // A service of a profile that was left takes nothing back any more.
        let learning = DictionaryAudioLearningService()
        await learning.prepareForPrivateProfileTransition()
        let failure = "Не удалось отменить сохранение. Попробуйте ещё раз."
        for (inList, button) in [(false, "Отменить"), (true, "Отменить сохранение")] {
            let saved = self.session(.init(heardText: "Елкина", correctedText: "Ёлкина"), learning: learning, isSaved: true)
            if inList {
                saved.setArchiveWarning(PichiInterfaceLanguageOverride.run(.russian) {
                    AppLocalization.text("The correction is saved, but its audio example could not be stored.")
                })
            }
            try await self.checkPage("Saved correction\(inList ? " in the list" : "")", contains: failure, width: 460, pressing: button) {
                self.card(saved, inList: inList)
            }
            XCTAssertTrue(saved.hasError)
            XCTAssertFalse(saved.didUndoSavedCorrection, "The word is still in the dictionary, and the window says so")
        }
    }
}
