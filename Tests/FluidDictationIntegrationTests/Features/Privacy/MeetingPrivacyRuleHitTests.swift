import Foundation
@testable import FluidVoice_Debug
import XCTest

/// Synthetic NER: masks fixed phrases with fixed labels and records every input it sees.
private final nonisolated class SyntheticPhraseRedactor: TranscriptTextRedacting, @unchecked Sendable {
    private let phrases: [(phrase: String, label: String)]
    private let lock = NSLock()
    private var seen: [String] = []
    private let speechBoundaries: Bool
    init(_ phrases: [(String, String)], speechBoundaries: Bool = false) {
        self.phrases = phrases.map { (phrase: $0.0, label: $0.1) }
        self.speechBoundaries = speechBoundaries
    }
    var inputs: [String] { self.lock.withLock { self.seen } }
    var supportsSpeechBoundaryAdmission: Bool { self.speechBoundaries }

    func redactSpeechBoundaryWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
        try await self.redactWithSpans(text)
    }

    func redactWithSpans(_ text: String) async throws -> TranscriptTextRedaction {
        self.lock.withLock { self.seen.append(text) }
        let source = text as NSString
        var spans: [TranscriptRedactedSpan] = []
        for (phrase, label) in self.phrases {
            var search = NSRange(location: 0, length: source.length)
            while true {
                let found = source.range(of: phrase, options: [], range: search)
                guard found.location != NSNotFound else { break }
                if !spans.contains(where: { NSIntersectionRange($0.range, found).length > 0 }) {
                    spans.append(.init(range: found, replacement: label))
                }
                let next = NSMaxRange(found)
                search = NSRange(location: next, length: source.length - next)
            }
        }
        spans.sort { $0.range.location < $1.range.location }
        let output = NSMutableString(string: text)
        for span in spans.reversed() { output.replaceCharacters(in: span.range, with: span.replacement) }
        return .init(text: output as String, spans: spans)
    }
}

@MainActor
final class MeetingPrivacyRuleHitTests: XCTestCase {
    private static let person = "[ИМЯ]"
    private let track = UUID()
    private let rule = SettingsStore.CustomDictionaryEntry(triggers: ["Иван Тестов"], replacement: "Synthetic participant")

    private func words(_ texts: [String], track: UUID? = nil, from first: Int = 0) -> [MeetingTranscriptSegment] {
        texts.enumerated().map { index, text in
            MeetingTranscriptSegment(id: UUID(), start: .init(value: Int64(first + index), timescale: 1),
                end: .init(value: Int64(first + index + 1), timescale: 1), sourceTrackID: track ?? self.track,
                speakerID: nil, text: text, originalText: nil, revision: 0, status: .final,
                overlap: .none, completeness: .complete)
        }
    }

    private func session() -> MeetingSession {
        MeetingSession(configuration: .init(mode: .inRoom, title: "Synthetic rule hits",
            microphone: .init(captureDeviceID: "synthetic-mic", displayName: "Fixture"),
            audioStorageMode: .memoryOnly, speakerLabelsEnabled: false, piiRedactionEnabled: true),
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
    }

    private func ledger(_ entries: [SettingsStore.CustomDictionaryEntry]) throws -> MeetingPrivacyRuleHitLedger {
        try XCTUnwrap(MeetingPrivacyRuleHitLedger(snapshot: .init(entries: entries)))
    }

    /// The live path: the privacy context publishes the held words on finish and records hits.
    private func capture(_ raw: [MeetingTranscriptSegment], redactor: any TranscriptTextRedacting,
                         ledger: MeetingPrivacyRuleHitLedger) async throws -> [MeetingTranscriptSegment] {
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        var published = try await context.redact(.init(segments: raw, isComplete: true)).segments
        published += try await context.finish()?.segments ?? []
        let tail = await context.earliestHeldWordStart
        XCTAssertNil(tail, "Finish publishes every held raw word")
        return published
    }

    private func stop(_ protected: [MeetingTranscriptSegment], entries: [SettingsStore.CustomDictionaryEntry],
                      redactor: any TranscriptTextRedacting, hits: [MeetingPrivacyRuleHit]) async throws -> String {
        let result = try await MeetingProcessingPipeline.normalizedPublicationSegments(protected, speakers: [],
            session: self.session(), coverageGaps: [],
            configuration: .init(customDictionaryRewritingEnabled: !entries.isEmpty, customDictionaryEntries: entries),
            redactor: redactor, privacyIdentity: nil, privacyRuleHits: hits)
        return MeetingTranscriptExporter.DisplayParagraph(segments: result).text
    }

    /// Canonical saved processing: rules over raw text, then privacy.
    private func canonical(_ raw: [MeetingTranscriptSegment], entries: [SettingsStore.CustomDictionaryEntry],
                           redactor: any TranscriptTextRedacting) async throws -> String {
        try await self.stop(raw, entries: entries, redactor: redactor, hits: [])
    }

    func testRefusedHiddenPhraseAndShorterTriggerLeaveThePlaceholderOnBothPaths() async throws {
        let rule = SettingsStore.CustomDictionaryEntry(triggers: ["обсудим Иван Тестов", "участник"], replacement: "Synthetic")
        let prefix = SettingsStore.CustomDictionaryEntry(triggers: ["обсудим"], replacement: "Discuss")
        let earlier = SettingsStore.CustomDictionaryEntry(triggers: ["Олег"], replacement: "Other person")
        let entries = [rule, self.rule, prefix, earlier]
        let rejected: MeetingDictionaryRuleSnapshot.RejectionCheck = { id, label, heard in
            id == rule.id && label == rule.replacement && heard == "обсудим Иван Тестов"
        }
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person), ("Олег", Self.person)])
        // The earlier hidden replacement and the visible alias both shift the refused compound.
        let raw = self.words(["Олег участник,", "обсудим", "Иван Тестов", "обсудим"])
        let snapshot = MeetingDictionaryRuleSnapshot(entries: entries, isRejected: rejected)
        let ledger = try XCTUnwrap(MeetingPrivacyRuleHitLedger(snapshot: snapshot))
        let protected = try await self.capture(raw, redactor: redactor, ledger: ledger)
        let hits = ledger.recordedHits()
        XCTAssertEqual(hits.compactMap(\.entryID), [earlier.id])
        let protection = try XCTUnwrap(hits.first { $0.entryID == nil })
        XCTAssertEqual(protection.pieces.map(\.segmentID), [raw[1].id, raw[2].id])
        XCTAssertFalse(String(reflecting: protection).contains("Иван"))
        for rows in [raw, protected] {
            let result = try await MeetingProcessingPipeline.normalizedPublicationSegments(
                rows,
                speakers: [],
                session: self.session(),
                coverageGaps: [],
                configuration: .init(customDictionaryRewritingEnabled: true, customDictionaryEntries: entries),
                redactor: redactor,
                privacyIdentity: nil,
                privacyRuleHits: hits,
                isRejected: rejected
            )
            let text = MeetingTranscriptExporter.DisplayParagraph(segments: result).text
            XCTAssertEqual(text, "Other person Synthetic, обсудим [ИМЯ] Discuss")
            XCTAssertFalse(text.contains("Иван") || text.contains("Тестов"))
        }
    }

    func testProtectedExtentDoesNotFollowAnEditedSegmentOfTheSameLength() async throws {
        let compound = self.entry("обсудим Иван Тестов", "Synthetic")
        let entries = [compound, self.entry("обсудим", "Discuss")]
        let snapshot = MeetingDictionaryRuleSnapshot(entries: entries) { id, _, _ in id == compound.id }
        let ledger = try XCTUnwrap(MeetingPrivacyRuleHitLedger(snapshot: snapshot))
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let raw = self.words(["сегодня обсудим Иван Тестов, обсудим"])
        var masked = try await self.capture(raw, redactor: redactor, ledger: ledger)
        let hits = ledger.recordedHits()
        XCTAssertEqual(hits.count, 1)
        let original = try await self.stop(masked, entries: entries, redactor: redactor, hits: hits)
        XCTAssertEqual(original, "сегодня обсудим [ИМЯ], Discuss")
        masked[0].text = "завтра! обсудим [ИМЯ], обсудим"
        XCTAssertEqual(masked[0].text.utf16.count, hits.first?.pieces.first?.protectedUTF16)
        let changed = try await self.stop(masked, entries: entries, redactor: redactor, hits: hits)
        XCTAssertEqual(changed, "завтра! Discuss [ИМЯ], Discuss")
    }

    func testARefusalDoesNotVetoAnotherRuleForTheEntireHiddenSpelling() async throws {
        let other = self.entry("Иван Тестов", "Alternative")
        let refused = self.rule.id
        let entries = [self.rule, other]
        let snapshot = MeetingDictionaryRuleSnapshot(entries: entries) { id, _, _ in id == refused }
        let ledger = try XCTUnwrap(MeetingPrivacyRuleHitLedger(snapshot: snapshot))
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let raw = self.words(["обсудим Иван Тестов завтра"])
        let masked = try await self.capture(raw, redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.recordedHits().map(\.entryID), [other.id])
        let text = try await self.stop(masked, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        XCTAssertEqual(text, "обсудим Alternative завтра")
    }

    func testOneHiddenPhraseReceivesSavedReplacementAtStop() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        let raw = self.words(["обсудим Иван Тестов завтра"])
        let protected = try await self.capture(raw, redactor: redactor, ledger: ledger)
        XCTAssertEqual(protected.map(\.text), ["обсудим [ИМЯ] завтра"])
        let hits = ledger.recordedHits()
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.entryID, self.rule.id)
        XCTAssertEqual(hits.first?.placeholders.map(\.label), [Self.person])
        XCTAssertEqual(hits.first?.placeholders.first?.range, NSRange(location: 8, length: 5))
        XCTAssertEqual(hits.first?.start, 8)
        XCTAssertEqual(hits.first?.end, 13)
        let stopped = try await self.stop(protected, entries: [self.rule], redactor: redactor, hits: hits)
        XCTAssertEqual(stopped, "обсудим Synthetic participant завтра")
        let expected = try await self.canonical(raw, entries: [self.rule], redactor: redactor)
        XCTAssertEqual(stopped, expected)
        let unchanged = try await self.stop(protected, entries: [self.rule], redactor: redactor, hits: [])
        XCTAssertEqual(unchanged, "обсудим [ИМЯ] завтра", "Without the ledger the rule cannot see the trigger")
    }

    func testPhraseAcrossWordSegmentsReplacesEveryPlaceholder() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        let raw = self.words(["обсудим", "Иван", "Тестов", "завтра"])
        let protected = try await self.capture(raw, redactor: redactor, ledger: ledger)
        XCTAssertEqual(protected.map(\.text), ["обсудим", "[ИМЯ]", "[ИМЯ]", "завтра"])
        let hit = try XCTUnwrap(ledger.recordedHits().first)
        XCTAssertEqual(ledger.count, 1)
        XCTAssertEqual(hit.pieces.map(\.segmentID), [raw[1].id, raw[2].id])
        XCTAssertEqual(hit.placeholders.map(\.segmentID), [raw[1].id, raw[2].id])
        let stopped = try await self.stop(protected, entries: [self.rule], redactor: redactor, hits: [hit])
        XCTAssertEqual(stopped, "обсудим Synthetic participant завтра")
        let expected = try await self.canonical(raw, entries: [self.rule], redactor: redactor)
        XCTAssertEqual(stopped, expected)
    }

    func testRuleBoundaryInsideHiddenSpanKeepsPlaceholder() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let partial = SettingsStore.CustomDictionaryEntry(triggers: ["Иван"], replacement: "Synthetic")
        let ledger = try self.ledger([partial])
        let protected = try await self.capture(self.words(["обсудим Иван Тестов завтра"]), redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.count, 0, "A rule covering only part of a hidden phrase is a documented residual")
        let stopped = try await self.stop(protected, entries: [partial], redactor: redactor, hits: ledger.recordedHits())
        XCTAssertEqual(stopped, "обсудим [ИМЯ] завтра")
    }

    func testOverlappingRulesKeepCanonicalLongestMatch() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let short = SettingsStore.CustomDictionaryEntry(triggers: ["Тестов"], replacement: "Short")
        let entries = [short, self.rule]
        let ledger = try self.ledger(entries)
        let raw = self.words(["обсудим Иван Тестов завтра"])
        let protected = try await self.capture(raw, redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.recordedHits().map(\.entryID), [self.rule.id])
        let stopped = try await self.stop(protected, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        XCTAssertEqual(stopped, "обсудим Synthetic participant завтра")
        let expected = try await self.canonical(raw, entries: entries, redactor: redactor)
        XCTAssertEqual(stopped, expected)
    }

    func testRuleOnVisibleTextOnlyRecordsNothingAndStillApplies() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let visible = SettingsStore.CustomDictionaryEntry(triggers: ["завтра"], replacement: "tomorrow")
        let ledger = try self.ledger([visible])
        let protected = try await self.capture(self.words(["обсудим Иван Тестов завтра"]), redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.count, 0)
        let stopped = try await self.stop(protected, entries: [visible], redactor: redactor, hits: [])
        XCTAssertEqual(stopped, "обсудим [ИМЯ] tomorrow")
    }

    func testSensitiveDictionaryPlaceholderIsNeverRewritten() async throws {
        let hidden = TranscriptSensitiveDictionarySnapshot.replacement
        let redactor = SyntheticPhraseRedactor([("проект Синица", hidden)])
        let codename = SettingsStore.CustomDictionaryEntry(triggers: ["проект Синица"], replacement: "Synthetic codename")
        let ledger = try self.ledger([codename])
        let protected = try await self.capture(self.words(["обсудим проект Синица завтра"]), redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.count, 0, "The user's own sensitive dictionary keeps its phrase hidden")
        let stopped = try await self.stop(protected, entries: [codename], redactor: redactor, hits: ledger.recordedHits())
        XCTAssertEqual(stopped, "обсудим \(hidden) завтра")
    }

    func testReplacementFlaggedByRedactorIsMaskedAgain() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person), ("Анна Тестова", Self.person)])
        let named = SettingsStore.CustomDictionaryEntry(triggers: ["Иван Тестов"], replacement: "Анна Тестова")
        let ledger = try self.ledger([named])
        let protected = try await self.capture(self.words(["обсудим Иван Тестов завтра"]), redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.count, 1)
        let stopped = try await self.stop(protected, entries: [named], redactor: redactor, hits: ledger.recordedHits())
        XCTAssertEqual(stopped, "обсудим [ИМЯ] завтра")
        XCTAssertTrue(redactor.inputs.contains { $0.contains("Анна Тестова") },
            "The unchanged final privacy pass judges the spliced replacement")
    }

    func testChangedProtectedTextSkipsHit() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        var protected = try await self.capture(self.words(["обсудим Иван Тестов завтра"]), redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.count, 1)
        protected[0].text = "обсудим [ИМЯ] послезавтра"
        let stopped = try await self.stop(protected, entries: [self.rule], redactor: redactor, hits: ledger.recordedHits())
        XCTAssertEqual(stopped, "обсудим [ИМЯ] послезавтра", "A revised segment no longer matches its recorded protected text")
    }

    func testLedgerOverflowDropsLaterHitsAndKeepsTheirPlaceholders() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        let filler = MeetingPrivacyRuleHit(entryID: self.rule.id,
            pieces: [.init(segmentID: UUID(), protectedUTF16: 5, protectedFingerprint: 0)], start: 0, end: 5,
            placeholders: [.init(segmentID: UUID(), range: NSRange(location: 0, length: 5), label: Self.person)])
        ledger.commit(Array(repeating: filler, count: MeetingPrivacyRuleHitLedger.maximumHits), replacingWithin: [])
        XCTAssertFalse(ledger.overflowed)
        let protected = try await self.capture(self.words(["обсудим Иван Тестов завтра"]), redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.count, MeetingPrivacyRuleHitLedger.maximumHits)
        XCTAssertTrue(ledger.overflowed)
        let stopped = try await self.stop(protected, entries: [self.rule], redactor: redactor, hits: ledger.recordedHits())
        XCTAssertEqual(stopped, "обсудим [ИМЯ] завтра", "On overflow the rule is not applied")
        ledger.reset()
        XCTAssertEqual(ledger.count, 0)
        XCTAssertFalse(ledger.overflowed)
    }

    func testLedgerAndHitDescriptionsContainNoTranscriptWords() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        _ = try await self.capture(self.words(["обсудим", "Иван", "Тестов", "завтра"]), redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.count, 1)
        var dumped = ""
        dump(ledger, to: &dumped)
        var dumpedHits = ""
        dump(ledger.recordedHits(), to: &dumpedHits)
        let renderings = [String(describing: ledger), String(reflecting: ledger), dumped,
                          String(describing: ledger.recordedHits()), String(reflecting: ledger.recordedHits()), dumpedHits]
        for rendering in renderings {
            for word in ["обсудим", "Иван", "иван", "Тестов", "тестов", "завтра", "Synthetic participant"] {
                XCTAssertFalse(rendering.contains(word), "A ledger rendering exposed \(word)")
            }
        }
        XCTAssertTrue(String(describing: ledger).contains("hits: 1"))
    }

    func testFinishLeavesNoHeldStateAndLedgerResets() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        let held = try await context.redact(.init(segments: self.words(["обсудим Иван Тестов завтра"]), isComplete: true))
        XCTAssertTrue(held.segments.isEmpty, "A short tail stays held for context")
        XCTAssertEqual(ledger.count, 0, "Held raw words record nothing until they are published")
        let flushed = try await context.finish()
        XCTAssertNotNil(flushed)
        XCTAssertEqual(ledger.count, 1)
        let tail = await context.earliestHeldWordStart
        let preview = await context.pendingPreview
        XCTAssertNil(tail)
        XCTAssertNil(preview)
        let again = try await context.finish()
        XCTAssertNil(again, "Nothing raw remains to publish")
        ledger.reset()
        XCTAssertEqual(ledger.count, 0)
        XCTAssertTrue(ledger.recordedHits().isEmpty)
    }

    func testTwoTracksShareLedgerWithoutCrossTrackHits() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person), ("Иван", Self.person), ("Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        let microphone = UUID(), computer = UUID()
        // Each track hides its own words. The phrase split across tracks is not one canonical turn.
        let mic = try await self.capture(self.words(["обсудим Иван Тестов", "потом Иван"], track: microphone),
                                         redactor: redactor, ledger: ledger)
        let other = try await self.capture(self.words(["Тестов отвечает"], track: computer, from: 1),
                                           redactor: redactor, ledger: ledger)
        let hits = ledger.recordedHits()
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.pieces.map(\.segmentID), [mic[0].id])
        let result = try await MeetingProcessingPipeline.normalizedPublicationSegments(mic + other, speakers: [],
            session: self.session(), coverageGaps: [],
            configuration: .init(customDictionaryRewritingEnabled: true, customDictionaryEntries: [self.rule]),
            redactor: redactor, privacyIdentity: nil, privacyRuleHits: hits)
        // A projected member keeps the separator after its edit; compare the words only.
        let texts = Dictionary(result.map { ($0.id, $0.text.trimmingCharacters(in: .whitespaces)) },
                               uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(texts[mic[0].id], "обсудим Synthetic participant")
        XCTAssertEqual(texts[mic[1].id], "потом [ИМЯ]")
        XCTAssertEqual(texts[other[0].id], "[ИМЯ] отвечает")
    }

    /// Step 2: "Иван" is published in the first window while "Тестов" waits in the held tail.
    /// The second window re-reads the first word from the bounded raw prefix via the piece map.
    func testRuleCrossingPublicationWindowIsRecordedOnce() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        var texts = (0..<48).map { "слово\($0)" }
        texts[7] = "Иван"
        texts[8] = "Тестов"
        let raw = self.words(texts)
        let first = try await context.redact(.init(segments: Array(raw[0..<40]), isComplete: true))
        XCTAssertEqual(first.segments.map(\.id), raw[0..<8].map(\.id), "Only words before the 32-token tail are published")
        XCTAssertEqual(first.segments.last?.text, Self.person)
        XCTAssertEqual(ledger.count, 0, "The rule cannot match before its second word is published")
        let retainedAfterFirst = await context.retainedRuleHitPieceCount
        XCTAssertEqual(retainedAfterFirst, 8)
        let second = try await context.redact(.init(segments: Array(raw[40..<48]), isComplete: true))
        XCTAssertEqual(second.segments.first?.id, raw[8].id)
        XCTAssertEqual(second.segments.first?.text, Self.person)
        XCTAssertEqual(ledger.recordedHits().map { $0.pieces.map(\.segmentID) }, [[raw[7].id, raw[8].id]])
        let tail = try await context.finish()
        XCTAssertEqual(ledger.count, 1, "A later window recomputes the same hit instead of adding a copy")
        let retainedAfterFinish = await context.retainedRuleHitPieceCount
        XCTAssertEqual(retainedAfterFinish, 0, "Finish clears the piece map with the raw prefix")
        let protected = first.segments + second.segments + (tail?.segments ?? [])
        XCTAssertEqual(protected.count, raw.count)
        let stopped = try await self.stop(protected, entries: [self.rule], redactor: redactor, hits: ledger.recordedHits())
        XCTAssertTrue(stopped.contains("Synthetic participant"))
        XCTAssertFalse(stopped.contains(Self.person))
        let expected = try await self.canonical(raw, entries: [self.rule], redactor: redactor)
        XCTAssertEqual(stopped, expected)
    }

    private func entry(_ trigger: String, _ replacement: String) -> SettingsStore.CustomDictionaryEntry {
        SettingsStore.CustomDictionaryEntry(triggers: [trigger], replacement: replacement)
    }

    /// The redactor hides one name across two word segments and the projection clips its span to
    /// each of them. A rule covering only one of the words must leave both placeholders.
    func testRuleMatchingPartOfPhraseAcrossSegmentsKeepsBothPlaceholders() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let entries = [self.entry("Иван", "Synthetic"), self.entry("Тестов", "Other")]
        let ledger = try self.ledger(entries)
        let raw = self.words(["обсудим", "Иван", "Тестов", "завтра"])
        let protected = try await self.capture(raw, redactor: redactor, ledger: ledger)
        XCTAssertEqual(protected.map(\.text), ["обсудим", "[ИМЯ]", "[ИМЯ]", "завтра"])
        XCTAssertEqual(ledger.count, 0)
        let stopped = try await self.stop(protected, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        XCTAssertFalse(stopped.contains("Synthetic"))
        XCTAssertFalse(stopped.contains("Other"))
        XCTAssertTrue(stopped.contains(Self.person))
    }

    /// The same split across the publication window: the first word is published while the
    /// redactor already saw the second one in the held tail.
    func testRuleMatchingPartOfPhraseAcrossHeldTailRecordsNothing() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let entries = [self.entry("Иван", "Synthetic")]
        let ledger = try self.ledger(entries)
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        var texts = (0..<48).map { "слово\($0)" }
        texts[7] = "Иван"
        texts[8] = "Тестов"
        let raw = self.words(texts)
        let first = try await context.redact(.init(segments: Array(raw[0..<40]), isComplete: true))
        XCTAssertEqual(first.segments.last?.id, raw[7].id)
        XCTAssertEqual(ledger.count, 0, "The hidden phrase may continue in the held tail")
        let second = try await context.redact(.init(segments: Array(raw[40..<48]), isComplete: true))
        let tail = try await context.finish()
        XCTAssertEqual(ledger.count, 0)
        let protected = first.segments + second.segments + (tail?.segments ?? [])
        let stopped = try await self.stop(protected, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        XCTAssertFalse(stopped.contains("Synthetic"))
        XCTAssertTrue(stopped.contains(Self.person))
    }

    /// The edge is stored with the piece, so the phrase stays open after its first word leaves
    /// the piece map and a later window does not take the second word for a phrase of its own.
    func testPartialRuleStaysRejectedAfterFirstWordLeavesPieceMap() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let entries = [self.entry("Тестов", "Other")]
        let ledger = try self.ledger(entries)
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        var texts = Array(repeating: "а", count: 300)
        texts[7] = "Иван"
        texts[8] = "Тестов"
        let raw = self.words(texts)
        let first = try await context.redact(.init(segments: Array(raw[0..<296]), isComplete: true))
        XCTAssertEqual(first.segments.count, 264, "Only words before the 32-token tail are published")
        let retained = await context.retainedRuleHitPieceCount
        XCTAssertEqual(retained, 256, "The piece map keeps the newest 256 pieces, the second word is the oldest")
        XCTAssertEqual(ledger.count, 0)
        let second = try await context.redact(.init(segments: Array(raw[296..<300]), isComplete: true))
        XCTAssertEqual(second.segments.first?.id, raw[264].id)
        XCTAssertEqual(ledger.count, 0, "The window now starts with the second word, still inside the phrase")
        let tail = try await context.finish()
        XCTAssertEqual(ledger.count, 0)
        let protected = first.segments + second.segments + (tail?.segments ?? [])
        XCTAssertEqual(protected.count, raw.count)
        let stopped = try await self.stop(protected, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        XCTAssertFalse(stopped.contains("Other"))
    }

    /// Clipped parts of one redactor span keep its label, so hidden words with different labels
    /// at a segment seam are two phrases and a rule covering one of them applies.
    func testDifferentLabelsAtSegmentSeamStaySeparatePhrases() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван", Self.person), ("+79991234567", "[ТЕЛЕФОН]")])
        let entries = [self.entry("Иван", "Synthetic")]
        let ledger = try self.ledger(entries)
        let raw = self.words(["обсудим", "Иван", "+79991234567", "завтра"])
        let protected = try await self.capture(raw, redactor: redactor, ledger: ledger)
        XCTAssertEqual(protected.map(\.text), ["обсудим", "[ИМЯ]", "[ТЕЛЕФОН]", "завтра"])
        XCTAssertEqual(ledger.count, 1)
        let hit = try XCTUnwrap(ledger.recordedHits().first)
        XCTAssertEqual(hit.placeholders.map(\.segmentID), [raw[1].id])
        let stopped = try await self.stop(protected, entries: entries, redactor: redactor, hits: [hit])
        XCTAssertEqual(stopped, "обсудим Synthetic [ТЕЛЕФОН] завтра")
        let expected = try await self.canonical(raw, entries: entries, redactor: redactor)
        XCTAssertEqual(stopped, expected)
    }

    /// Two names with the same label at a segment seam look like one clipped span, so they stay
    /// one phrase and a rule for either of them records nothing (documented residual).
    func testSameLabelNamesAtSegmentSeamStayOnePhrase() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван", Self.person), ("Мария", Self.person)])
        let entries = [self.entry("Иван", "Synthetic")]
        let ledger = try self.ledger(entries)
        let raw = self.words(["обсудим", "Иван", "Мария", "завтра"])
        let protected = try await self.capture(raw, redactor: redactor, ledger: ledger)
        XCTAssertEqual(protected.map(\.text), ["обсудим", "[ИМЯ]", "[ИМЯ]", "завтра"])
        XCTAssertEqual(ledger.count, 0)
        let stopped = try await self.stop(protected, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        XCTAssertEqual(stopped, "обсудим [ИМЯ] [ИМЯ] завтра")
    }

    /// The label travels with the piece as well: once the name has left the piece map, the
    /// place after it keeps its decided hit instead of looking like the rest of the name.
    func testHitAfterOtherLabelSurvivesWhenNameLeavesPieceMap() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван", Self.person), ("Москве", "[МЕСТО]")])
        let entries = [self.entry("Москве", "Synthetic city")]
        let ledger = try self.ledger(entries)
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        var texts = Array(repeating: "а", count: 300)
        texts[7] = "Иван"
        texts[8] = "Москве"
        let raw = self.words(texts)
        let first = try await context.redact(.init(segments: Array(raw[0..<296]), isComplete: true))
        XCTAssertEqual(first.segments.count, 264)
        let retained = await context.retainedRuleHitPieceCount
        XCTAssertEqual(retained, 256, "The place is now the oldest piece, the name has left the map")
        XCTAssertEqual(ledger.count, 1, "Another label at the seam is another phrase")
        let second = try await context.redact(.init(segments: Array(raw[296..<300]), isComplete: true))
        XCTAssertEqual(second.segments.first?.id, raw[264].id)
        XCTAssertEqual(ledger.count, 1, "The stored label keeps the place a phrase of its own")
        let tail = try await context.finish()
        XCTAssertEqual(ledger.count, 1)
        let protected = first.segments + second.segments + (tail?.segments ?? [])
        XCTAssertEqual(protected.count, raw.count)
        let stopped = try await self.stop(protected, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        XCTAssertTrue(stopped.contains("[ИМЯ] Synthetic city"))
        let expected = try await self.canonical(raw, entries: entries, redactor: redactor)
        XCTAssertEqual(stopped, expected)
    }

    /// A hidden word ending the published text may continue in the held tail. Its hit is
    /// recorded once the next window shows a visible word after it.
    func testHiddenWordEndingPublishedTextWaitsForFollowingWord() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван", Self.person)])
        let entries = [self.entry("Иван", "Synthetic")]
        let ledger = try self.ledger(entries)
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        var texts = (0..<48).map { "слово\($0)" }
        texts[7] = "Иван"
        texts[8] = "сказал"
        let raw = self.words(texts)
        let first = try await context.redact(.init(segments: Array(raw[0..<40]), isComplete: true))
        XCTAssertEqual(first.segments.last?.text, Self.person)
        XCTAssertEqual(ledger.count, 0, "The hidden word ends the published text, so it is not decided yet")
        let second = try await context.redact(.init(segments: Array(raw[40..<48]), isComplete: true))
        XCTAssertEqual(ledger.recordedHits().map { $0.pieces.map(\.segmentID) }, [[raw[7].id]])
        let tail = try await context.finish()
        XCTAssertEqual(ledger.count, 1)
        let protected = first.segments + second.segments + (tail?.segments ?? [])
        let stopped = try await self.stop(protected, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        XCTAssertTrue(stopped.contains("Synthetic сказал"))
        let expected = try await self.canonical(raw, entries: entries, redactor: redactor)
        XCTAssertEqual(stopped, expected)
    }

    /// After a speech boundary the raw prefix stays for a continued name, so a hidden word at
    /// the end waits. Finish with nothing held decides it with a closed end.
    func testSpeechBoundaryEndIsDecidedWhenFinishHasNothingHeld() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван", Self.person)], speechBoundaries: true)
        let entries = [self.entry("Иван", "Synthetic")]
        let ledger = try self.ledger(entries)
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        let raw = self.words(["встреча", "с", "Иван"])
        let held = try await context.redact(.init(segments: raw, isComplete: true))
        XCTAssertTrue(held.segments.isEmpty)
        let boundary = try await context.admitSpeechBoundary()
        let published = try XCTUnwrap(boundary).segments
        XCTAssertEqual(published.map(\.text), ["встреча", "с", Self.person])
        XCTAssertEqual(ledger.count, 0, "A later segment may still continue the hidden word")
        let finished = try await context.finish()
        XCTAssertNil(finished)
        XCTAssertEqual(ledger.recordedHits().map { $0.pieces.map(\.segmentID) }, [[raw[2].id]])
        let stopped = try await self.stop(published, entries: entries, redactor: redactor, hits: ledger.recordedHits())
        let expected = try await self.canonical(raw, entries: entries, redactor: redactor)
        XCTAssertEqual(stopped, expected)
        XCTAssertTrue(stopped.contains("Synthetic"))
    }

    /// Another track never continues the previous one, so its first batch decides the hidden
    /// word left open at the end of the previous track, before anything of its own is published.
    func testTrackChangeDecidesHiddenWordEndingPreviousTrack() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван", Self.person)], speechBoundaries: true)
        let ledger = try self.ledger([self.entry("Иван", "Synthetic")])
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        let raw = self.words(["встреча", "с", "Иван"])
        _ = try await context.redact(.init(segments: raw, isComplete: true))
        _ = try await context.admitSpeechBoundary()
        XCTAssertEqual(ledger.count, 0)
        _ = try await context.redact(.init(segments: self.words(["привет"], track: UUID(), from: 3), isComplete: true))
        XCTAssertEqual(ledger.recordedHits().map { $0.pieces.map(\.segmentID) }, [[raw[2].id]])
        _ = try await context.finish()
        XCTAssertEqual(ledger.count, 1)
    }

    /// A piece longer than the bounded raw prefix is dropped from the piece map. A rule whose
    /// first word lies there is a documented residual: it records nothing and nothing crashes.
    func testMatchBeyondBoundedPrefixRecordsNothing() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person), ("Иван", Self.person), ("Тестов", Self.person)])
        let ledger = try self.ledger([self.rule])
        let context = MeetingTranscriptPrivacyContext(redactor: redactor, ruleHits: ledger)
        let long = (Array(repeating: "слово", count: 190) + ["Иван"]).joined(separator: " ")
        let held = (["Тестов"] + (0..<40).map { "слово\($0)" }).joined(separator: " ")
        XCTAssertGreaterThan(long.utf16.count, MeetingTranscriptPrivacyContext.maximumContextUTF16)
        let raw = self.words([long, held])
        let first = try await context.redact(.init(segments: raw, isComplete: true))
        XCTAssertEqual(first.segments.map(\.id), [raw[0].id])
        let retained = await context.retainedRuleHitPieceCount
        XCTAssertEqual(retained, 0, "A piece cut by the 1,024 UTF-16 prefix cannot be re-read")
        let tail = try await context.finish()
        XCTAssertEqual(ledger.count, 0)
        let protected = first.segments + (tail?.segments ?? [])
        let stopped = try await self.stop(protected, entries: [self.rule], redactor: redactor, hits: ledger.recordedHits())
        XCTAssertFalse(stopped.contains("Synthetic participant"))
        XCTAssertFalse(stopped.contains("Иван") || stopped.contains("Тестов"))
    }

    /// Probe of what Stop normalization reads on each path. Canonical rules read raw text, so a
    /// rule whose trigger is a placeholder label never fires; PCM rules read protected text, so it
    /// does. This divergence is a documented residual of issue #182, not covered by the ledger.
    func testPlaceholderTriggerProbeShowsNormalizationInputOnEachPath() async throws {
        let redactor = SyntheticPhraseRedactor([("Иван Тестов", Self.person)])
        let placeholderRule = SettingsStore.CustomDictionaryEntry(triggers: [Self.person], replacement: "Someone")
        let ledger = try self.ledger([placeholderRule])
        let raw = self.words(["обсудим Иван Тестов завтра"])
        let protected = try await self.capture(raw, redactor: redactor, ledger: ledger)
        XCTAssertEqual(ledger.count, 0, "Raw speech never contains the placeholder label")
        let pcm = try await self.stop(protected, entries: [placeholderRule], redactor: redactor, hits: ledger.recordedHits())
        let canonical = try await self.canonical(raw, entries: [placeholderRule], redactor: redactor)
        XCTAssertEqual(pcm, "обсудим Someone завтра", "PCM normalization input contains the placeholder")
        XCTAssertEqual(canonical, "обсудим [ИМЯ] завтра", "Canonical normalization input contains raw words")
    }
}
