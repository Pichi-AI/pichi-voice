@testable import FluidVoice_Debug
import XCTest

#if arch(arm64)
import FluidAudio

/// The same original word times must survive corrections, learning and meeting alignment.
final class ParakeetDictionaryTimingTests: XCTestCase {
    private func finalInput() -> ASRResult {
        let pieces = ["▁Це", "на", "▁", "−", "10", "!", "<blank>"]
        return ASRResult(
            text: "Цена −10!", confidence: 0.82, duration: 1, processingTime: 0.1256,
            tokenTimings: pieces.enumerated().map { index, piece in
                TokenTiming(token: piece, tokenId: index, startTime: Double(index) / 8,
                            endTime: Double(index + 1) / 8, confidence: 0.9)
            }
        )
    }

    func testFinalPreservesOriginalTimingsForLearningAndMeeting() throws {
        let result = FluidAudioProvider.finalResult(for: self.finalInput(), learningModelKey: "fixture")
        let alignment = try XCTUnwrap(result.dictionaryLearningAlignment)
        XCTAssertEqual(result.text, "Цена −10!")
        XCTAssertEqual(result.parakeetProcessingDurationMilliseconds, 126)
        XCTAssertEqual(result.confidence, 0.82)
        XCTAssertEqual(alignment.modelKey, "fixture")
        XCTAssertEqual(alignment.originalText, result.text)
        XCTAssertNil(alignment.acousticOutput)
        XCTAssertEqual(result.wordTimings.map(\.text), ["Цена", "−10!"])
        XCTAssertEqual(alignment.words.map(\.start), [0, 0.375])
        XCTAssertEqual(alignment.words.map(\.end), [0.25, 0.625])
        let words = FluidAudioProvider.meetingWords(for: result, textMayBeCorrected: false, sampleCount: 10_000)
        XCTAssertEqual(words.map(\.text), alignment.words.map(\.text))
        XCTAssertEqual(words.map(\.start), result.wordTimings.map(\.start))
        XCTAssertEqual(words.map(\.end), result.wordTimings.map(\.end))
    }

    func testCorrectionRetainsSpellingAndEvidenceWithoutRevertingMeetingText() throws {
        let spelling = DictionaryVoiceSpelling(entryID: UUID(), label: "Стена", spelling: "Цена")
        let evidence = DictionaryAcousticEvidence(
            id: UUID(), entryID: spelling.entryID, label: spelling.label, profileKey: "reference",
            modelKey: "fixture", sourceWordRange: 0..<1, frames: .init(hiddenSize: 2, values: [1, 0]), matchFrameRange: 0..<1
        )
        let result = FluidAudioProvider.finalResult(
            for: self.finalInput(), learningModelKey: "fixture", acousticOutput: "Стена −10!",
            acousticEvidence: [evidence], voiceSpellings: [spelling]
        )
        let alignment = try XCTUnwrap(result.dictionaryLearningAlignment)
        XCTAssertEqual(result.text, "Стена −10!")
        XCTAssertEqual(alignment.originalText, "Цена −10!")
        XCTAssertEqual(alignment.acousticOutput, result.text)
        XCTAssertEqual(alignment.voiceSpellings, [spelling])
        XCTAssertEqual(alignment.acousticEvidence, [evidence])
        XCTAssertEqual(result.wordTimings.first?.text, "Цена")
        XCTAssertEqual(alignment.words.first?.text, "Цена")
        XCTAssertTrue(FluidAudioProvider.meetingWords(for: result, textMayBeCorrected: true, sampleCount: 16_000).isEmpty)
    }

    func testMissingTimingsAndDisabledLearningStaySeparate() {
        let result = FluidAudioProvider.finalResult(for: self.finalInput(), learningModelKey: nil)
        XCTAssertNil(result.dictionaryLearningAlignment)
        XCTAssertEqual(result.wordTimings.count, 2)
        XCTAssertTrue(FluidAudioProvider.meetingWords(for: result, textMayBeCorrected: true, sampleCount: 16_000).isEmpty)
        for times: [TokenTiming]? in [nil, []] {
            let input = ASRResult(text: "Слово", confidence: 1, duration: 1, processingTime: 0, tokenTimings: times)
            let untimed = FluidAudioProvider.finalResult(for: input, learningModelKey: "fixture")
            XCTAssertNil(untimed.dictionaryLearningAlignment)
            XCTAssertTrue(untimed.wordTimings.isEmpty)
            XCTAssertEqual(untimed.text, "Слово")
        }
    }

    func testOneInvalidTimeDiscardsAllMeetingTimesAndKeepsTranscript() {
        let result = FluidAudioProvider.finalResult(for: self.finalInput(), learningModelKey: nil)
        XCTAssertTrue(FluidAudioProvider.meetingWords(for: result, textMayBeCorrected: false, sampleCount: 9_999).isEmpty)
        for (start, end) in [(Double.nan, 0.7), (0.5, Double.infinity), (-0.1, 0.7), (0.5, 0.5)] {
            var words = result.wordTimings
            words[1] = ASRWordTiming(text: words[1].text, start: start, end: end)
            let invalid = ASRTranscriptionResult(text: result.text, wordTimings: words)
            XCTAssertTrue(FluidAudioProvider.meetingWords(for: invalid, textMayBeCorrected: false, sampleCount: 16_000).isEmpty)
            XCTAssertEqual(invalid.text, "Цена −10!")
        }
    }

    @MainActor
    func testRecognitionAttachesOnlyAcceptedVoiceCorrectionsToOriginalWords() async throws {
        let guest = try PichiMeetingGuestProfile()
        defer { guest.restore() }
        let defaults = PrivateProfileDefaults.shared
        let key = "DictionarySharedFeatureMatcherEnabled"
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        defaults.set(true, forKey: key)
        let root = PrivateProfileStorage.current.rootDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = SettingsStore.CustomDictionaryEntry(triggers: [], replacement: "Target")
        let store = PronunciationDictionaryStore(fileURL: root.appendingPathComponent("words.json"), profile: PrivateProfileStorage.current)
        let provider = FluidAudioProvider(
            modelOverride: .parakeetTDTv2, configureWordBoosting: false,
            enhancementOptions: .init(experimentalUnifiedFinalEnabled: false, pronunciationMatchingEnabled: true, customDictionaryEntries: [entry]),
            pronunciationStore: store
        )
        let capture = PronunciationEnrollmentCapture(values: [1, 0], sourceFrameCount: 6, modelKey: "parakeet-v2")
        _ = try await provider.refreshPronunciationRoutingForTesting(modelKey: capture.modelKey)
        var profile = PronunciationDictionaryProfile(
            dictionaryEntryID: entry.id, label: entry.replacement, modelKey: capture.modelKey,
            hiddenSize: 2, enrollments: [capture, capture, capture]
        )
        profile.matchThreshold = 0.45
        let input = ASRResult(
            text: "misheard", confidence: 0.8, duration: 0.48, processingTime: 0.1,
            tokenTimings: [TokenTiming(token: "misheard", tokenId: 1, startTime: 0, endTime: 0.48, confidence: 0.8)]
        )
        let match = PronunciationWindowMatch(prototypeIndex: 0, score: 0.49, frameRange: 0..<6)
        func evidence(_ id: UUID, _ range: Range<Int>) -> DictionaryAcousticEvidence {
            DictionaryAcousticEvidence(
                id: UUID(), entryID: id, label: "Old", profileKey: "reference", modelKey: capture.modelKey,
                sourceWordRange: 1..<2, frames: .init(hiddenSize: 2, values: [1, 0]), matchFrameRange: range
            )
        }
        let accepted = evidence(entry.id, match.frameRange)
        let candidates = [evidence(entry.id, 1..<7), accepted, evidence(UUID(), match.frameRange)]
        for ids: Set<UUID>? in [nil, [entry.id]] {
            let final = provider.finalizingPronunciation(
                for: input, matches: [match], profiles: [profile], eligibleIDs: ids, acousticEvidence: candidates
            )
            let alignment = try XCTUnwrap(final.dictionaryLearningAlignment)
            XCTAssertEqual(final.text, entry.replacement)
            XCTAssertEqual(alignment.modelKey, capture.modelKey)
            XCTAssertEqual(alignment.originalText, input.text)
            XCTAssertEqual(alignment.acousticOutput, final.text)
            XCTAssertEqual(alignment.words.map(\.text), [input.text])
            XCTAssertEqual(final.wordTimings.map(\.text), [input.text])
            XCTAssertEqual(alignment.voiceSpellings, [.init(entryID: entry.id, label: entry.replacement, spelling: input.text)])
            XCTAssertEqual(alignment.acousticEvidence, [accepted.aligned(to: 0..<1, label: entry.replacement)])
            XCTAssertTrue(FluidAudioProvider.meetingWords(for: final, textMayBeCorrected: true, sampleCount: 7680).isEmpty)
        }
        for matches in [[match], []] {
            let unchanged = provider.finalizingPronunciation(
                for: input, matches: matches, profiles: [profile], eligibleIDs: [], acousticEvidence: candidates
            )
            let alignment = try XCTUnwrap(unchanged.dictionaryLearningAlignment)
            XCTAssertEqual(unchanged.text, input.text)
            XCTAssertEqual(alignment.acousticOutput, input.text)
            XCTAssertTrue(alignment.acousticEvidence.isEmpty)
            XCTAssertTrue(alignment.voiceSpellings.isEmpty)
        }
        defaults.set(false, forKey: key)
        XCTAssertNil(provider.finalizingPronunciation(for: input, matches: [], profiles: []).dictionaryLearningAlignment)
        defaults.set(true, forKey: key)
        provider.setWordBoostingActiveForTesting(true)
        XCTAssertNil(provider.finalizingPronunciation(for: input, matches: [], profiles: []).dictionaryLearningAlignment)
        await provider.releaseResidency()
    }
}
#endif
