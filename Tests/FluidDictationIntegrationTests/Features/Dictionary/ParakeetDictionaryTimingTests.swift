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

    private func chunkEvidence(entryID: UUID, range: Range<Int>?) -> DictionaryAcousticEvidence {
        DictionaryAcousticEvidence(
            id: UUID(), entryID: entryID, label: "Target", profileKey: "reference", modelKey: "parakeet-v2",
            sourceWordRange: 0..<1, frames: .init(hiddenSize: 1, values: [0.4, 0.6]), matchFrameRange: range
        )
    }

    func testProvisionalAudioIsReplacedBoundedAndClearedBetweenRecordings() {
        let id = UUID()
        var cache = FluidAudioProvider.IncrementalPronunciationEvidence()
        let item = self.chunkEvidence(entryID: id, range: 2..<4)
        let stride = ASRConstants.samplesPerEncoderFrame * 10
        for index in 0..<9 {
            cache.replace(sampleOffset: index * stride, frameCount: 10, evidence: [item])
        }
        XCTAssertEqual(cache.candidates.map(\.matchFrameRange), (1...8).map { (10 * $0 + 2)..<(10 * $0 + 4) })
        XCTAssertEqual(item.matchFrameRange, 2..<4)
        let replacement = self.chunkEvidence(entryID: id, range: 4..<6)
        cache.replace(sampleOffset: 8 * stride, frameCount: 10, evidence: [replacement])
        XCTAssertEqual(cache.candidates.count, 8)
        XCTAssertEqual(cache.candidates.last?.id, replacement.id)
        XCTAssertEqual(cache.candidates.last?.matchFrameRange, 84..<86)
        cache.replace(sampleOffset: 8 * stride, frameCount: 10, evidence: [])
        XCTAssertEqual(cache.candidates.count, 7)
        XCTAssertFalse(cache.candidates.contains { $0.id == replacement.id })
        cache.removeAll()
        XCTAssertTrue(cache.candidates.isEmpty)
    }

    func testInvalidWindowsNeverAttachAudioOrKeepTheOldTail() {
        var cache = FluidAudioProvider.IncrementalPronunciationEvidence()
        let id = UUID()
        let valid = self.chunkEvidence(entryID: id, range: 1..<3)
        cache.replace(sampleOffset: -1, frameCount: 4, evidence: [valid])
        XCTAssertTrue(cache.candidates.isEmpty)
        let invalid: [Range<Int>?] = [nil, 2..<2, -1..<1, 3..<5, 1..<4, (Int.max - 2)..<Int.max]
        for range in invalid {
            let sampleOffset = ASRConstants.samplesPerEncoderFrame
            cache.replace(sampleOffset: sampleOffset, frameCount: 4, evidence: [valid])
            XCTAssertEqual(cache.candidates.first?.id, valid.id)
            let count = range?.upperBound == Int.max ? Int.max : 4
            cache.replace(sampleOffset: sampleOffset, frameCount: count, evidence: [self.chunkEvidence(entryID: id, range: range)])
            XCTAssertTrue(cache.candidates.isEmpty)
        }
    }

    func testAmbiguousEvidenceInOverlappingChunksIsNotUsedForLearning() {
        let id = UUID()
        var cache = FluidAudioProvider.IncrementalPronunciationEvidence()
        let first = self.chunkEvidence(entryID: id, range: 12..<14)
        let next = self.chunkEvidence(entryID: id, range: 2..<4)
        cache.replace(sampleOffset: 0, frameCount: 16, evidence: [first])
        cache.replace(sampleOffset: 12_800, frameCount: 16, evidence: [next])
        XCTAssertEqual(cache.candidates.map(\.matchFrameRange), [12..<14, 12..<14])
        for order in [cache.candidates, Array(cache.candidates.reversed())] {
            let chosen = FluidAudioProvider.acceptedAcousticEvidence(
                order, entryID: id, label: "Target", wordRange: 1..<2, frameRange: 12..<14
            )
            XCTAssertTrue(chosen.isEmpty)
        }
        cache.replace(sampleOffset: 12_800, frameCount: 16, evidence: [])
        let chosen = FluidAudioProvider.acceptedAcousticEvidence(
            cache.candidates, entryID: id, label: "Target", wordRange: 1..<2, frameRange: 12..<14
        )
        XCTAssertEqual(chosen.map(\.id), [first.id])
    }

    func testEvictionCannotTurnTwoMatchingWindowsIntoOneLearningSample() {
        let id = UUID()
        let profiles = [id, UUID()].map { entry in
            PronunciationDictionaryProfile(
                dictionaryEntryID: entry, label: "Target", modelKey: "fixture", hiddenSize: 1, enrollments: []
            )
        }
        let first = self.chunkEvidence(entryID: id, range: 12..<14)
        let next = self.chunkEvidence(entryID: id, range: 2..<4)
        var cache = FluidAudioProvider.IncrementalPronunciationEvidence()
        let stride = ASRConstants.samplesPerEncoderFrame * 10
        let hit = PronunciationWindowMatch(prototypeIndex: 0, score: 0.91, frameRange: 12..<14)
        let duplicate = PronunciationWindowMatch(prototypeIndex: 0, score: 0.99, frameRange: 12..<14)
        let other = PronunciationWindowMatch(prototypeIndex: 1, score: 0.95, frameRange: 12..<14)
        XCTAssertTrue(cache.candidates(for: [hit], profiles: profiles).isEmpty)
        cache.replace(sampleOffset: 0, frameCount: 16, evidence: [first])
        cache.replace(sampleOffset: stride, frameCount: 16, evidence: [next])
        XCTAssertTrue(cache.candidates(for: [hit, duplicate], profiles: profiles).isEmpty)
        for index in 2...8 {
            cache.replace(sampleOffset: index * stride, frameCount: 16, evidence: [])
        }
        XCTAssertEqual(cache.candidates.map(\.id), [next.id])
        XCTAssertTrue(cache.candidates(for: [duplicate, hit], profiles: profiles).isEmpty)
        XCTAssertTrue(cache.candidates(for: [other], profiles: profiles).isEmpty)
        XCTAssertTrue(cache.candidates(for: [], profiles: profiles).isEmpty)
        XCTAssertTrue(cache.candidates(for: [hit], profiles: []).isEmpty)
        XCTAssertEqual(cache.candidates(for: [hit, other], profiles: profiles).map(\.id), [next.id])
        cache.replace(sampleOffset: 9 * stride, frameCount: 16, evidence: [])
        XCTAssertTrue(cache.candidates(for: [duplicate, hit], profiles: profiles).isEmpty)
    }

    @MainActor
    func testOnlyAnInferenceFailureMayUseAnotherFinalManager() async throws {
        let provider = FluidAudioProvider(configureWordBoosting: false)
        let primary = AsrManager()
        let fallback = AsrManager()
        let expected = FluidAudioProvider.finalResult(for: self.finalInput(), learningModelKey: nil)
        var attempts: [ObjectIdentifier] = []
        let delivered = try await provider.runFinalRecognition([], manager: primary, fallback: fallback, source: "meeting") { manager in
            attempts.append(ObjectIdentifier(manager))
            if manager === primary { throw CocoaError(.fileReadUnknown) }
            return (expected, true)
        }
        XCTAssertEqual(attempts, [ObjectIdentifier(primary), ObjectIdentifier(fallback)])
        XCTAssertEqual(delivered.result.text, expected.text)
        XCTAssertTrue(delivered.textMayBeCorrected)
        for alternate in [nil, primary] {
            attempts.removeAll()
            do {
                _ = try await provider.runFinalRecognition([], manager: primary, fallback: alternate, source: "full") { manager in
                    attempts.append(ObjectIdentifier(manager))
                    throw CocoaError(.fileReadUnknown)
                }
                XCTFail("An absent or identical manager cannot retry")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadUnknown)
            }
            XCTAssertEqual(attempts, [ObjectIdentifier(primary)])
        }
    }

    @MainActor
    func testCancellationOrRecordingChangeCannotRestartOrPublishRecognition() async throws {
        let provider = FluidAudioProvider(configureWordBoosting: false)
        let primary = AsrManager()
        let fallback = AsrManager()
        let expected = FluidAudioProvider.finalResult(for: self.finalInput(), learningModelKey: nil)
        var calls = 0
        for source in ["full", "meeting"] {
            calls = 0
            do {
                _ = try await provider.runFinalRecognition([], manager: primary, fallback: fallback, source: source) { _ in
                    calls += 1
                    throw CancellationError()
                }
                XCTFail("Cancellation must propagate")
            } catch is CancellationError {}
            XCTAssertEqual(calls, 1)
        }
        for replacementDuringFallback in [false, true] {
            calls = 0
            do {
                _ = try await provider.runFinalRecognition([], manager: primary, fallback: fallback, source: "meeting") { manager in
                    calls += 1
                    if replacementDuringFallback, manager === primary { throw CocoaError(.fileReadUnknown) }
                    provider.resetStreamingPreviewCache()
                    if !replacementDuringFallback { throw CocoaError(.fileReadUnknown) }
                    return (expected, false)
                }
                XCTFail("Must not return a previous recording")
            } catch is CancellationError {}
            XCTAssertEqual(calls, replacementDuringFallback ? 2 : 1)
        }
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await provider.runFinalRecognition([], manager: primary, fallback: fallback, source: "full") { _ in
                XCTFail("An already cancelled request cannot start")
                return (expected, false)
            }
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancellation must propagate before inference")
        } catch is CancellationError {}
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
        try self.verifyStreamingCorrection(provider: provider, entry: entry, profile: profile)
        defaults.set(false, forKey: key)
        XCTAssertNil(provider.finalizingPronunciation(for: input, matches: [], profiles: []).dictionaryLearningAlignment)
        defaults.set(true, forKey: key)
        provider.setWordBoostingActiveForTesting(true)
        XCTAssertNil(provider.finalizingPronunciation(for: input, matches: [], profiles: []).dictionaryLearningAlignment)
        await provider.releaseResidency()
    }

    /// The hit covers only the middle of the second word. A second hit for
    /// the very same dictionary entry must not inherit the accepted audio.
    @MainActor
    private func verifyStreamingCorrection(
        provider: FluidAudioProvider, entry: SettingsStore.CustomDictionaryEntry, profile: PronunciationDictionaryProfile
    ) throws {
        let input = ASRResult(
            text: "say Targit", confidence: 0.8, duration: 1.28, processingTime: 0.1, tokenTimings: [
                TokenTiming(token: "▁say", tokenId: 1, startTime: 0, endTime: 0.56, confidence: 0.8),
                TokenTiming(token: "▁Targit", tokenId: 2, startTime: 0.8, endTime: 1.28, confidence: 0.8),
            ]
        )
        var cache = FluidAudioProvider.IncrementalPronunciationEvidence()
        let accepted = self.chunkEvidence(entryID: entry.id, range: 2..<4)
        let other = self.chunkEvidence(entryID: entry.id, range: 4..<6)
        cache.replace(sampleOffset: 12_800, frameCount: 6, evidence: [other, accepted])
        let hit = PronunciationWindowMatch(prototypeIndex: 0, score: 0.99, frameRange: 12..<14)
        let output = provider.finalizingPronunciation(
            for: input, matches: [hit], profiles: [profile], eligibleIDs: [entry.id],
            temporalMatches: [.init(prototypeIndex: 0, frameRange: hit.frameRange)],
            acousticEvidence: cache.candidates(for: [hit], profiles: [profile])
        )
        let alignment = try XCTUnwrap(output.dictionaryLearningAlignment)
        XCTAssertEqual(output.text, "say Target")
        XCTAssertEqual(alignment.words.map(\.text), ["say", "Targit"])
        XCTAssertEqual(alignment.acousticEvidence.map(\.id), [accepted.id])
        XCTAssertEqual(alignment.acousticEvidence.first?.matchFrameRange, 12..<14)
        XCTAssertEqual(alignment.acousticEvidence.first?.sourceWordRange, 1..<2)
        let trace = DictionaryReplacementTrace.acoustic(output: output.text, alignment: alignment)
        let rejected = DictionaryReplacementTrace.rejection(
            in: trace.replacements, originalRange: NSRange(location: 4, length: 6), replacement: "Targit"
        )
        XCTAssertEqual(rejected?.heard, "Targit")
        XCTAssertEqual(rejected?.evidenceID, accepted.id)
        XCTAssertEqual(rejected?.evidence?.frames, accepted.frames)
    }
}
#endif
