@testable import FluidVoice_Debug
import Foundation
import PichiGigaAM
import XCTest

#if DEBUG
extension PichiDictionaryCorrectionFlowTests {
    /// Reuse the simulated editor, clock, hidden panel and test host dictionary. Each edit is a
    /// separate insertion. A repeat within one delivered text would not prove learning.
    func testPersonalDictionaryReplayAfterRepeatedFieldCorrections() async throws {
        let feedback = DictionaryTextRejectionStore(defaults: try XCTUnwrap(CorrectionMemoryDefaults(suiteName: nil)))
        let spellings = ["пиччи", "пи чи", "питчи"]
        let unseen = ["пичьи", "пичии"]
        let controls = ["пить", "печи", "печь", "пиши", "хпиччи", "пиччи2", "пи чип", "питчи_тест", "Pichi"]
        let label = "Pichi"

        // One probe per utterance. Check the entire result, including case, punctuation and neighbours.
        func phrase(_ word: String) -> String { "🎙 «\(word)» снова." }
        func replay(_ word: String) -> String { ASRService.applyCustomDictionary(phrase(word), rejections: feedback) }
        func measure(_ stage: String, learned: [String]) {
            let expected = phrase(label)
            let seen = learned.flatMap { [$0, $0.uppercased()] }
            let hits = seen.filter { replay($0) == expected }.count
            let seenRate = seen.isEmpty ? "na" : "\(hits)/\(seen.count)"
            // A new spelling may be corrected or left alone. A third output is always wrong.
            let transfer = unseen.filter { word in
                let result = replay(word)
                XCTAssertTrue(result == phrase(word) || result == expected, stage)
                return result == expected
            }.count
            let falseChanges = controls.filter { replay($0) != phrase($0) }.count
            print("PERSONAL_DICTIONARY field=\(stage) seen=\(seenRate) unseen=\(transfer)/\(unseen.count) false=\(falseChanges)/\(controls.count)")
            XCTAssertEqual(hits, seen.count, stage)
            XCTAssertEqual(falseChanges, 0, stage)
        }
        func correct(_ heard: String) async throws -> DictionaryAudioLearningService.SavedCorrection {
            self.panel.dismiss()
            self.insert(heard)
            self.edit(label)
            await self.finish()
            XCTAssertEqual(self.panel.presentedSessions.count, 1)
            let saved = try XCTUnwrap(self.panel.presentedSessions.first?.savedCorrection)
            XCTAssertEqual(saved.heardText, heard)
            XCTAssertEqual(saved.correctedText, label)
            XCTAssertFalse(saved.audioWasSaved)
            return saved
        }

        for word in spellings + unseen { XCTAssertEqual(replay(word), phrase(word)) }
        measure("cold", learned: [])
        var receipts: [DictionaryAudioLearningService.SavedCorrection] = []
        for (index, spelling) in spellings.enumerated() {
            let saved = try await correct(spelling)
            receipts.append(saved)
            let learned = Array(spellings.prefix(index + 1))
            XCTAssertEqual(saved.addedTrigger, spelling)
            XCTAssertEqual(self.entries.map(\.id), [receipts[0].entry.id])
            XCTAssertEqual(self.entries.first?.triggers, learned)
            measure("edit\(index + 1)", learned: learned)
        }

        // Feed the same raw error again, including a change of case. Also correct an ordinary
        // word twice. Neither action should multiply rules or turn ordinary speech into a name.
        let duplicate = try await correct("ПИ ЧИ")
        XCTAssertTrue(duplicate.wasAlreadyPresent)
        for _ in 0..<2 {
            let protected = try await correct("пить")
            XCTAssertTrue(protected.protectedSpelling)
        }
        XCTAssertEqual(self.entries, [receipts[2].entry])
        measure("repeated", learned: spellings)

        let undone = try await self.learning.undoSavedCorrection(receipts[1])
        XCTAssertTrue(undone)
        XCTAssertEqual(replay("ПИ ЧИ"), phrase("ПИ ЧИ"))
        measure("undo", learned: [spellings[0], spellings[2]])
    }
}
#endif

@MainActor
final class PersonalDictionaryAdaptationTests: XCTestCase {
    func testConfidentCorrectionNeedsDistinctRecordingsAndUncommonSpelling() {
        func capture(_ spelling: String, id: UUID? = UUID()) -> PronunciationEnrollmentCapture {
            .init(values: [1], sourceFrameCount: 1, modelKey: "synthetic",
                  observedText: spelling, sourceRecordingID: id)
        }
        let first = capture("орбитикс"), second = capture("ОРБИТИКС.")
        let confirmed = GigaAMEncoderDictionaryStorage.confirmedSpellings
        XCTAssertTrue(confirmed([first, first, second], "OrbiTex").isEmpty)
        XCTAssertTrue(confirmed([first, second, capture("орбитикс", id: nil)], "OrbiTex").isEmpty)
        XCTAssertTrue(confirmed([first, second, capture("орбитикс")], "Other").isEmpty)
        XCTAssertTrue(confirmed([first, second, capture("орбитикс")], "OrbiTex2").isEmpty)
        XCTAssertTrue(confirmed([capture("сегодня"), capture("сегодня"), capture("сегодня")], "Segodnya").isEmpty)
        XCTAssertTrue(confirmed([capture("alpha"), capture("alpha"), capture("alpha")], "Alfa").isEmpty)
        XCTAssertTrue(confirmed([capture("Orbit"), capture("Orbit"), capture("Orbit")], "Orbit").isEmpty)
        let result = confirmed([first, second, capture("орбитикс")], "OrbiTex")
        if DictionaryKnownWords.knows("орбитикс", names: true) == false {
            XCTAssertEqual(result, ["орбитикс"])
        } else {
            XCTAssertTrue(result.isEmpty)
        }
    }

    /// A history edit supplies the acoustic target. The references below stand in for successful
    /// extractions from separate recordings. No audio file, encoder inference or text alias is used.
    func testGigaAMReplaySeparatesObservedSpellingFromTransfer() async throws {
        let observed = "Alfa", unseen = "Alva", label = "Alpha"
        let source = "📌 \(observed)!"
        let range = (source as NSString).range(of: observed)
        let edit = try XCTUnwrap(DictionaryInlineTextEdit(sourceText: source, range: range))
        let correction = try XCTUnwrap(DictionaryInlineCorrection(edit: edit, replacement: label, canonicalTerms: []))
        let candidate = try XCTUnwrap(correction.candidate)
        XCTAssertEqual(correction.plan.text, "📌 Alpha!")
        let history = TranscriptionHistoryEntry(
            rawText: source,
            processedText: source,
            appName: "Fixture",
            windowTitle: "",
            wasAIProcessed: false,
            correctedRawText: correction.plan.text
        )
        let selection = try XCTUnwrap(DictionaryHistoryWordSelection(entryID: history.id, sourceText: source, range: range, isOriginal: true))
        let entry = try XCTUnwrap(HistoryDictionaryAudioLearningService.targetEntry(candidate: candidate, selection: selection, history: history, entries: []))
        XCTAssertEqual(entry.replacement, label)
        XCTAssertTrue(entry.triggers.isEmpty)

        // Six successive encoder axes, like GigaAMDictionaryCacheIdentityXCTests. The seventh
        // component varies across samples so neither test query is an enrolled reference.
        func features(_ variation: Float, offset: Int = 0) throws -> GigaAMEncoderFeatures {
            let width = GigaAMEncoderFeatures.dimension
            var values = [Float](repeating: 0, count: 6 * width)
            for frame in 0..<6 {
                values[frame * width + offset + frame] = 1
                values[frame * width + offset + 6] = variation
            }
            return try GigaAMEncoderFeatures(values: values)
        }
        let model = "synthetic-adaptation"
        let references = try [features(-0.06), features(0), features(0.06)]
        let queries = try [features(-0.03), features(0.03)]
        let unrelated = try features(0, offset: 16)
        let variants = [candidate.heardText]
        XCTAssertEqual(variants, [observed])
        let comparison = try XCTUnwrap(GigaAMDictionaryLexicalEvidence.compare(heard: unseen, canonical: label, observedVariants: variants))
        XCTAssertFalse(comparison.matchesObservedVariant)
        XCTAssertFalse(queries.contains(where: references.contains))

        for count in 0...references.count {
            let term = GigaAMEncoderDictionary.Term(
                entryID: entry.id,
                label: entry.replacement,
                modelKey: model,
                references: Array(references.prefix(count)),
                observedVariants: variants
            )
            let prepared = try GigaAMEncoderDictionary.prepare(terms: count == 0 ? [] : [term], modelKey: model)
            func replay(_ word: String, _ query: GigaAMEncoderFeatures, confidence: Float = 0.2) async throws -> String {
                let duration = Double(query.frameCount) * GigaAMEncoderFeatures.frameDuration
                let transcript = GigaAMTranscript(
                    text: "📌 \(word)!",
                    confidence: confidence,
                    words: [GigaAMWordTiming(text: word, start: 0, end: duration, confidence: confidence)],
                    endOfUtteranceProbability: nil,
                    processingDuration: 0
                )
                let result = try await GigaAMEncoderDictionary.correct(
                    transcript: transcript,
                    features: query,
                    modelKey: model,
                    words: prepared.words,
                    entries: [entry]
                )
                if result.text == transcript.text {
                    XCTAssertTrue(result.accepted.isEmpty)
                } else {
                    XCTAssertEqual(result.text, correction.plan.text)
                    XCTAssertEqual(result.accepted.map(\.entryID), [entry.id])
                    XCTAssertEqual(result.accepted.map(\.wordRange), [0...0])
                }
                return result.text
            }
            // Pair each held-out query with both spellings so only the text differs.
            var seenHits = 0, transferHits = 0
            for query in queries {
                if try await replay(observed, query) == correction.plan.text { seenHits += 1 }
                if try await replay(unseen, query) == correction.plan.text { transferHits += 1 }
            }
            let controls = try await [
                replay(observed, unrelated) == source,
                replay(unseen, unrelated) == "📌 Alva!",
                replay(observed, queries[0], confidence: 0.95) == source,
                replay("Alfa2", queries[1]) == "📌 Alfa2!",
                replay("не", queries[0]) == "📌 не!",
            ]
            let falseChanges = controls.filter { !$0 }.count
            print("PERSONAL_DICTIONARY references=\(count) seen=\(seenHits)/\(queries.count) unseen=\(transferHits)/\(queries.count) false=\(falseChanges)/\(controls.count)")
            XCTAssertEqual(falseChanges, 0, "references=\(count)")
            if count == 0 {
                XCTAssertEqual(seenHits, 0)
                XCTAssertEqual(transferHits, 0)
            } else if count == references.count {
                XCTAssertEqual(seenHits, queries.count)
                XCTAssertEqual(transferHits, queries.count)
            }
        }
    }
}
