@testable import FluidVoice_Debug
import CryptoKit
import Foundation
import XCTest

final class PichiMeetingSummaryTests: XCTestCase {
    private let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private var turns: [PichiMeetingSummaryTurn] {
        [.init(id: self.id, seconds: 0, speaker: "Иван", text: "Иван подготовит отчёт к пятнице. Решили оставить текущую цену.")]
    }

    private func document(quote: String = "Иван подготовит отчёт к пятнице.", owner: String? = "Иван",
                          deadline: String? = "к пятнице", evidenceID: UUID? = nil) -> PichiMeetingSummaryDocument {
        let evidence = PichiMeetingSummaryEvidence(segmentID: evidenceID ?? self.id, quote: quote)
        return .init(summary: [.init(text: "Обсудили отчёт.", evidence: [evidence])],
                     decisions: [], actions: [.init(text: "Подготовить отчёт.", evidence: [evidence], owner: owner, deadline: deadline,
                                                    title: "Подготовить отчёт", status: .agreed, urgency: .unspecified)],
                     openQuestions: [])
    }

    func testAcceptsRussianEvidenceAndVerbatimAttribution() throws {
        let expected = self.document()
        let json = String(decoding: try JSONEncoder().encode(expected), as: UTF8.self)
        XCTAssertEqual(try PichiMeetingSummaryDocument.decode(json, turns: self.turns), expected)
        XCTAssertEqual(try PichiMeetingSummaryDocument.decode("```json\n\(json)\n```", turns: self.turns), expected)
    }

    func testRejectsInventedSourceQuoteOwnerAndDate() {
        XCTAssertThrowsError(try self.document(evidenceID: UUID()).validated(against: self.turns))
        XCTAssertThrowsError(try self.document(quote: "Цена выросла.").validated(against: self.turns))
        XCTAssertThrowsError(try self.document(owner: "Мария").validated(against: self.turns))
        XCTAssertThrowsError(try self.document(deadline: "12 октября").validated(against: self.turns))
        XCTAssertThrowsError(try PichiMeetingSummaryDocument.decode("Сделайте отчёт", turns: self.turns))
    }

    func testOwnerAndDeadlineMustBeSupportedBySelectedExcerptRatherThanWholeTurn() throws {
        let turns = [PichiMeetingSummaryTurn(id: self.id, seconds: 0, speaker: "Мария",
            text: "Обсудили отчёт. Иван займётся другим проектом к пятнице.")]
        let evidence = PichiMeetingSummaryEvidence(segmentID: self.id, quote: "Обсудили отчёт.")
        var document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили отчёт.", evidence: [evidence])],
            decisions: [], actions: [.init(text: "Уточнить отчёт.", evidence: [evidence])], openQuestions: [])
        document.actions[0].owner = "Иван"
        XCTAssertThrowsError(try document.validated(against: turns)) {
            XCTAssertEqual($0 as? PichiMeetingSummaryValidationIssue, .unsupportedOwner)
        }
        document.actions[0].owner = nil
        document.actions[0].deadline = "к пятнице"
        XCTAssertThrowsError(try document.validated(against: turns)) {
            XCTAssertEqual($0 as? PichiMeetingSummaryValidationIssue, .unsupportedDeadline)
        }
        document.actions[0].deadline = nil
        XCTAssertNoThrow(try document.validated(against: turns))
    }

    func testSpeakerMetadataCanSupportOwnerButCannotSupplyDeadline() throws {
        let turns = [PichiMeetingSummaryTurn(id: self.id, seconds: 0, speaker: "Иван, к пятнице",
            text: "Я подготовлю отчёт.")]
        let evidence = PichiMeetingSummaryEvidence(segmentID: self.id, quote: turns[0].text)
        var document = PichiMeetingSummaryDocument(summary: [.init(text: "Участник подготовит отчёт.", evidence: [evidence])],
            decisions: [], actions: [.init(text: "Подготовить отчёт.", evidence: [evidence], owner: "Иван, к пятнице")], openQuestions: [])
        XCTAssertNoThrow(try document.validated(against: turns))
        document.actions[0].deadline = "к пятнице"
        XCTAssertThrowsError(try document.validated(against: turns)) {
            XCTAssertEqual($0 as? PichiMeetingSummaryValidationIssue, .unsupportedDeadline)
        }
    }

    func testDeadlineCannotBeAssembledAcrossIndependentCitationBoundaries() {
        let other = UUID()
        let turns: [PichiMeetingSummaryTurn] = [
            .init(id: self.id, seconds: 0, speaker: "Иван", text: "Подготовлю отчёт завтра"),
            .init(id: other, seconds: 1, speaker: "после", text: "обеда обсудим другую тему"),
        ]
        let evidence = turns.map { PichiMeetingSummaryEvidence(segmentID: $0.id, quote: $0.text) }
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили отчёт.", evidence: [evidence[0]])],
            decisions: [], actions: [.init(text: "Подготовить отчёт.", evidence: evidence, deadline: "завтра после обеда")], openQuestions: [])
        XCTAssertThrowsError(try document.validated(against: turns)) {
            XCTAssertEqual($0 as? PichiMeetingSummaryValidationIssue, .unsupportedDeadline)
        }
    }

    func testStructuredActionsRoundTripWhileLegacyActionsKeepUnknownMetadata() throws {
        var legacy = self.document()
        legacy.actions[0].title = nil
        legacy.actions[0].status = nil
        legacy.actions[0].urgency = nil
        let raw = try self.json(legacy)
        let decoded = try JSONDecoder().decode(PichiMeetingSummaryDocument.self, from: Data(raw.utf8)).validated(against: self.turns)
        XCTAssertNil(decoded.actions[0].title)
        XCTAssertNil(decoded.actions[0].status, "Legacy tasks must never become implicitly agreed")
        XCTAssertNil(decoded.actions[0].urgency)
        XCTAssertThrowsError(try PichiMeetingSummaryDocument.decode(raw, turns: self.turns), "Fresh generation must not bypass typed metadata by posing as a saved legacy artifact")
        var structured = legacy
        structured.actions[0].title = "Подготовить отчёт"
        structured.actions[0].status = .requested
        structured.actions[0].urgency = .unspecified
        XCTAssertEqual(try PichiMeetingSummaryDocument.decode(self.json(structured), turns: self.turns), structured)
        XCTAssertEqual(structured.actions[0].owner, "Иван", "A requested owner does not require agreed status")
        XCTAssertEqual(structured.actions[0].status, .requested)
        XCTAssertEqual(structured.actions[0].deadline, "к пятнице")
    }

    func testStructuredActionMetadataIsCompleteAndLimitedToActions() throws {
        var document = self.document()
        document.actions[0].status = nil
        document.actions[0].urgency = nil
        document.actions[0].title = "Подготовить отчёт"
        XCTAssertThrowsError(try document.validated(against: self.turns))
        document.actions[0].status = .agreed
        XCTAssertThrowsError(try document.validated(against: self.turns))
        document.actions[0].urgency = .normal
        XCTAssertNoThrow(try document.validated(against: self.turns))
        for title in ["  ", String(repeating: "Ё", count: 161), "Подготовить\nотчёт"] {
            document.actions[0].title = title
            XCTAssertThrowsError(try document.validated(against: self.turns))
        }
        document.actions[0].title = "Подготовить отчёт"
        document.summary[0].status = .completed
        XCTAssertThrowsError(try document.validated(against: self.turns))
        document.summary[0].status = nil
        document.openQuestions = [document.actions[0]]
        document.openQuestions[0].owner = nil
        document.openQuestions[0].deadline = nil
        XCTAssertThrowsError(try document.validated(against: self.turns), "Question data cannot carry task metadata")
    }

    func testActionStatusAndUrgencyRejectUnknownValuesAndWrongTypes() throws {
        var document = self.document()
        document.actions[0].title = "Подготовить отчёт"
        document.actions[0].status = .requested
        document.actions[0].urgency = .unspecified
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(self.json(document).utf8)) as? [String: Any])
        for (field, value) in [("status", "pending" as Any), ("urgency", "high" as Any), ("status", 1 as Any), ("title", false as Any)] {
            var fields = original
            var actions = try XCTUnwrap(fields["actions"] as? [[String: Any]])
            actions[0][field] = value
            fields["actions"] = actions
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
            XCTAssertThrowsError(try PichiMeetingSummaryDocument.decode(raw, turns: self.turns))
        }
        var changed = document.actions[0]
        changed.status = .agreed
        XCTAssertEqual(PichiMeetingSummaryDocument.unique([document.actions[0], changed]).count, 2,
                       "Different structured task states must not collapse merely because their prose matches")
    }

    func testActionSchemaRequiresTypedMetadataWithoutAddingFieldsToRecap() throws {
        let schema = PichiMeetingSummaryTransport.schema(sourceIndexes: [0])
        let fields = try XCTUnwrap(schema["properties"] as? [String: Any])
        let action = try XCTUnwrap((fields["actions"] as? [String: Any])?["items"] as? [String: Any])
        let properties = try XCTUnwrap(action["properties"] as? [String: Any])
        XCTAssertEqual((properties["status"] as? [String: Any])?["enum"] as? [String], ["requested", "proposed", "agreed", "completed", "cancelled"])
        XCTAssertEqual((properties["urgency"] as? [String: Any])?["enum"] as? [String], ["urgent", "normal", "unspecified"])
        XCTAssertTrue(Set(action["required"] as? [String] ?? []).isSuperset(of: ["title", "text", "status", "urgency", "evidence", "owner", "deadline"]))
        let recap = try XCTUnwrap((fields["summary"] as? [String: Any])?["items"] as? [String: Any])
        let recapProperties = try XCTUnwrap(recap["properties"] as? [String: Any])
        XCTAssertNil(recapProperties["status"])
        XCTAssertNil(recapProperties["title"])
        XCTAssertNil(recapProperties["urgency"])
    }

    func testStructuredMarkdownPreservesSourcePunctuationAndOriginalTimeWithoutModelIDs() throws {
        var document = self.document()
        document.actions[0] = .init(text: "Проверить *поля* и <данные>.", evidence: document.actions[0].evidence,
                                   owner: "Иван", deadline: "к пятнице", title: "Подготовить [PX-17]", status: .requested, urgency: .unspecified)
        let source = PichiMeetingSummaryTurn(id: self.id, seconds: 65, speaker: "Иван [Speaker]", text: self.turns[0].text)
        let markdown = document.copyMarkdown(language: .english, sources: [source])
        let blocks = CommandMarkdownParser.parse(markdown)
        XCTAssertTrue(blocks.contains {
            if case let .heading(text, level) = $0.content { return level == 3 && String(text.characters) == "Подготовить [PX-17]" }
            return false
        })
        XCTAssertTrue(blocks.contains {
            if case let .paragraph(text) = $0.content { return String(text.characters) == "Проверить *поля* и <данные>." }
            return false
        })
        XCTAssertTrue(blocks.contains {
            if case let .quote(text) = $0.content { return String(text.characters) == "1:05 · Иван [Speaker]" }
            return false
        })
        XCTAssertFalse(markdown.contains(self.id.uuidString))
        XCTAssertEqual(document.actions[0].status, .requested)
        XCTAssertEqual(document.actions[0].text, "Проверить *поля* и <данные>.")
        document.actions[0].superseded = true
        let historical = document.copyMarkdown(language: .english)
        XCTAssertFalse(historical.contains("Status\\: Requested"), "A superseded entry must not advertise an unchanged current state")
        XCTAssertTrue(historical.contains("Superseded"))
    }

    func testCopiedTasksNameOnlyWhatTheMeetingStated() {
        let evidence = [PichiMeetingSummaryEvidence(segmentID: self.id, quote: self.turns[0].text)]
        func copied(_ status: PichiMeetingSummaryActionStatus?, _ urgency: PichiMeetingSummaryActionUrgency?) -> [String] {
            let action = PichiMeetingSummaryItem(text: "Подготовить отчёт.", evidence: evidence, status: status, urgency: urgency)
            return PichiMeetingSummaryDocument(summary: [], decisions: [], actions: [action], openQuestions: [])
                .copyMarkdown(language: .english).components(separatedBy: "\n").filter { $0.hasPrefix("- ") }
        }
        XCTAssertEqual(copied(nil, nil), [], "A task saved before statuses existed has no lines for them")
        XCTAssertEqual(copied(.agreed, .unspecified), ["- Status\\: Agreed"], "An urgency nobody stated is not repeated on every task")
        XCTAssertEqual(copied(nil, .urgent), ["- Urgency\\: Urgent"])
        XCTAssertEqual(copied(.completed, .normal), ["- Status\\: Completed", "- Urgency\\: Not urgent"])
    }

    func testStructuredMarkdownEvidencePreservesLiteralHTMLURLsAndEscapes() {
        for quote in [#"<a href="https://example.org">link</a> [x](https://example.org)"#,
                      #"<https://example.org/a?q=1&b=2> &lt;tag&gt; &amp;"#,
                      #"C:\reports\a.txt \\server\share `code` ``two ` ticks`` \`literal\`"#] {
            let evidence = PichiMeetingSummaryEvidence(segmentID: self.id, quote: quote)
            let document = PichiMeetingSummaryDocument(summary: [.init(text: "Проверить источник.", evidence: [evidence])],
                                                       decisions: [], actions: [], openQuestions: [])
            let source = PichiMeetingSummaryTurn(id: self.id, seconds: 65, speaker: "Иван [Speaker]", text: quote)
            let blocks = CommandMarkdownParser.parse(document.copyMarkdown(language: .english, sources: [source]))
            let sources: [AttributedString] = blocks.compactMap {
                if case let .quote(text) = $0.content { return text }
                return nil
            }
            XCTAssertEqual(sources.map { String($0.characters) }, ["1:05 · Иван [Speaker]", quote])
            XCTAssertTrue(sources.allSatisfy { $0.runs.allSatisfy { $0.link == nil && $0.inlinePresentationIntent == nil } },
                          "Evidence must retain literal punctuation without activating a link or inline formatting")
        }
    }

    func testEmptyDecisionsAndTasksAreValidButEveryClaimNeedsEvidence() throws {
        var doc = self.document()
        doc.actions = []
        XCTAssertNoThrow(try doc.validated(against: self.turns))
        doc.summary = [.init(text: "Необоснованный вывод", evidence: [])]
        XCTAssertThrowsError(try doc.validated(against: self.turns))
    }

    /// The recognizer saves one word per segment. A 93-minute meeting became 239 requests' worth of
    /// parts, because every word carried the cost of a source of its own.
    func testWordsTravelAsExcerptsSoALongMeetingTakesFewParts() throws {
        let words = (0..<10_000).map { index in
            PichiMeetingSummaryTurn(id: UUID(), seconds: Double(index) * 0.5, speaker: "Иван",
                                    text: index % 12 == 11 ? "слово\(index)." : "слово\(index)")
        }
        XCTAssertGreaterThan(PichiMeetingSummaryInput.chunks(words).count, 200)
        let passages = PichiMeetingSummaryInput.passages(words)
        XCTAssertLessThan(PichiMeetingSummaryInput.chunks(passages).count, 30)
        XCTAssertEqual(passages.map(\.text).joined(separator: " "), words.map(\.text).joined(separator: " "), "No word is lost or moved")
        XCTAssertTrue(passages.allSatisfy { $0.text.count <= 400 })
        XCTAssertTrue(passages.dropLast().allSatisfy { $0.text.hasSuffix(".") }, "Quotes end with a sentence")
        XCTAssertEqual(PichiMeetingSummaryInput.evidenceChoices(passages).count, passages.count, "One citation each")
        let first = try XCTUnwrap(passages.dropFirst().first)
        XCTAssertEqual(words.first { $0.id == first.id }?.seconds, first.seconds, "An excerpt keeps the time of its first word")
    }

    func testAnotherSpeakerAPauseOrFullLengthStartsANewExcerpt() {
        func turn(_ seconds: Double, _ speaker: String, _ text: String) -> PichiMeetingSummaryTurn {
            .init(id: UUID(), seconds: seconds, speaker: speaker, text: text)
        }
        let long = String(repeating: "Русская речь. ", count: 40)
        let turns = [turn(0, "А", "Выпускаем"), turn(1, "А", "завтра."), turn(2, "Б", "Хорошо."), turn(3, "А", "Нет,"),
                     turn(30, "А", "отменяем."), turn(31, "А", long)]
        let passages = PichiMeetingSummaryInput.passages(turns)
        XCTAssertEqual(passages.map(\.text), ["Выпускаем завтра.", "Хорошо.", "Нет,", "отменяем.", long])
        XCTAssertEqual(passages.map(\.id), [0, 2, 3, 4, 5].map { turns[$0].id })
    }

    /// What the model cites is an excerpt, and the saved summary must still open; so must one saved before excerpts.
    func testSavedSummariesMayCiteExcerptsOrSingleSegments() throws {
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = ["Отправим", "отчёт", "завтра."].enumerated().map { index, word in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index) * 1000, timescale: 1000)
            segment.end = .init(value: Int64(index) * 1000 + 500, timescale: 1000)
            segment.text = word
            return segment
        }
        let first = session.transcriptSegments[0].id
        for quote in ["Отправим отчёт завтра.", "Отправим"] {
            let document = PichiMeetingSummaryDocument(summary: [.init(text: "Отчёт завтра.", evidence: [.init(segmentID: first, quote: quote)])],
                                                       decisions: [], actions: [], openQuestions: [])
            let artifact = PichiMeetingSummaryArtifact(version: 6, transcriptHash: PichiMeetingSummaryInput.fingerprint(session),
                                                       configurationIdentity: "fixture", generatedAt: Date(), document: document)
            XCTAssertNoThrow(try artifact.validated(for: session), quote)
        }
        let invented = PichiMeetingSummaryDocument(summary: [.init(text: "Отчёт.", evidence: [.init(segmentID: first, quote: "Отправим отчёт сегодня.")])],
                                                   decisions: [], actions: [], openQuestions: [])
        XCTAssertThrowsError(try PichiMeetingSummaryArtifact(version: 6, transcriptHash: PichiMeetingSummaryInput.fingerprint(session),
            configurationIdentity: "fixture", generatedAt: Date(), document: invented).validated(for: session))
    }

    func testLongTurnIsChunkedWithoutDroppingTextOrSourceIdentity() {
        let text = String(repeating: "Русская речь. ", count: 1600)
        let turns = [PichiMeetingSummaryTurn(id: self.id, seconds: 7, speaker: "Иван", text: text)]
        let chunks = PichiMeetingSummaryInput.chunks(turns, maximumCharacters: 1000)
        XCTAssertGreaterThan(chunks.count, 10)
        XCTAssertEqual(chunks.flatMap { $0 }.map(\.text).joined(), text)
        XCTAssertTrue(chunks.flatMap { $0 }.allSatisfy { $0.id == self.id && $0.seconds == 7 })
        XCTAssertTrue(chunks.allSatisfy { $0.reduce(0) { $0 + $1.text.count + $1.speaker.count + 160 } <= 1000 })
    }

    func testLiteralEvidenceChoicesKeepUnicodeSourceCoverageAndBoundSchema() throws {
        let text = (0..<310).map { "Ёж \($0) сказал: \"съешь ещё\".\n" }.joined()
        let turns = [PichiMeetingSummaryTurn(id: self.id, seconds: 3, speaker: "Иван", text: text)]
        for chunk in PichiMeetingSummaryInput.chunks(turns) {
            let choices = PichiMeetingSummaryInput.evidenceChoices(chunk, maximumCharacters: 160)
            XCTAssertLessThanOrEqual(choices.count, 128)
            XCTAssertTrue(choices.allSatisfy { $0.segmentID == self.id && !$0.quote.isEmpty && $0.quote.count <= 160 && text.contains($0.quote) })
            XCTAssertEqual(PichiMeetingSummaryInput.normalized(choices.map(\.quote).joined(separator: " ")),
                           PichiMeetingSummaryInput.normalized(chunk.map(\.text).joined()))
            XCTAssertTrue(choices.contains { $0.quote.contains("Ёж") })
            let indexes = Array(choices.indices)
            let schema = PichiMeetingSummaryTransport.schema(sourceIndexes: indexes)
            XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: schema).count, 64_000)
            let definitions = try XCTUnwrap(schema["$defs"] as? [String: Any])
            let evidence = try XCTUnwrap(definitions["evidence"] as? [String: Any])
            let fields = try XCTUnwrap(evidence["properties"] as? [String: Any])
            XCTAssertEqual((fields["sourceIndex"] as? [String: Any])?["enum"] as? [Int], indexes)
            XCTAssertNil(fields["quote"], "The model selects a source, never rewrites its quote")
            XCTAssertNil(fields["segmentID"])
        }
        let longWord = PichiMeetingSummaryTurn(id: self.id, seconds: 0, speaker: "Иван", text: String(repeating: "Ж", count: 510))
        let pieces = PichiMeetingSummaryInput.evidenceChoices([longWord], maximumCharacters: 160)
        XCTAssertEqual(pieces.map(\.quote.count), [160, 160, 160, 30], "Repeated passages and the final tail must remain in their original order")
    }

    func testDefaultEvidenceWindowPreservesTaskContextWithoutIncreasingRequestText() throws {
        let text = "Обсуждаем подготовку. " + String(repeating: "Подробности. ", count: 11)
            + "Иван, подготовь отчёт к пятнице. Согласен, подготовлю. "
        let turns = [PichiMeetingSummaryTurn(id: self.id, seconds: 0, speaker: "Мария", text: text)]
        let short = PichiMeetingSummaryInput.evidenceChoices(turns, maximumCharacters: 160)
        let choices = PichiMeetingSummaryInput.evidenceChoices(turns)
        XCTAssertGreaterThan(short.count, choices.count)
        XCTAssertEqual(choices.count, 1)
        XCTAssertTrue(choices[0].quote.contains("Иван, подготовь отчёт к пятнице. Согласен, подготовлю."))
        XCTAssertEqual(PichiMeetingSummaryInput.normalized(choices.map(\.quote).joined(separator: " ")),
                       PichiMeetingSummaryInput.normalized(text))
        XCTAssertTrue(choices.allSatisfy { $0.quote.count <= 400 && text.contains($0.quote) })
        let encode: ([PichiMeetingSummaryEvidence]) throws -> Int = { evidence in
            try JSONEncoder().encode(evidence.enumerated().map { index, item in
                PichiMeetingSummarySource(sourceIndex: index, id: self.id, seconds: 0, speaker: "Мария", text: item.quote)
            }).count
        }
        XCTAssertLessThan(try encode(choices), try encode(short), "Same source text with fewer repeated metadata fields")
    }

    func testLedgerSchemaRestrictsSparseCandidateIDsAndRequiresExplicitPerChangeReceipts() throws {
        for candidates in [[4, 11, 27], []] {
            let schema = PichiMeetingSummaryTransport.ledgerSchema(candidateIndexes: candidates,
                candidateSourceIndexes: Dictionary(uniqueKeysWithValues: candidates.map { ($0, [2, 9]) }),
                candidateOriginalSourceIndexes: Dictionary(uniqueKeysWithValues: candidates.map { ($0, [0]) }),
                changeSourceIndexes: [7: [2, 9]], actionStates: false)
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            let resolutions = try XCTUnwrap(properties["resolutions"] as? [String: Any])
            XCTAssertEqual(resolutions["minItems"] as? Int, 1)
            XCTAssertEqual(resolutions["maxItems"] as? Int, 1)
            let event = try XCTUnwrap(((resolutions["items"] as? [String: Any])?["anyOf"] as? [[String: Any]])?.first)
            let fields = try XCTUnwrap(event["properties"] as? [String: Any])
            XCTAssertEqual((fields["changeIndex"] as? [String: Any])?["enum"] as? [Int], [7])
            let matches = try XCTUnwrap(fields["matches"] as? [String: Any])
            XCTAssertEqual(matches["maxItems"] as? Int, candidates.count)
            XCTAssertNil(matches["minItems"], "A required receipt must still allow explicit no-match")
            if !candidates.isEmpty {
                let branches = try XCTUnwrap((matches["items"] as? [String: Any])?["anyOf"] as? [[String: Any]])
                XCTAssertEqual(branches.compactMap { (($0["properties"] as? [String: Any])?["index"] as? [String: Any])?["enum"] as? [Int] }, candidates.map { [$0] })
            }
        }
    }

    func testAbsentDeadlineCannotLeakFromPromptOrModelAndRepairUsesSameSources() async throws {
        var session = self.session()
        session.transcriptSegments[0].text = "Иван подготовит отчёт. Срок пока не назначили."
        let evidence = PichiMeetingSummaryEvidence(segmentID: self.id, quote: session.transcriptSegments[0].text)
        let valid = PichiMeetingSummaryDocument(summary: [.init(text: "Отчёт подготовят, срок не назначен.", evidence: [evidence])],
                                               decisions: [], actions: [.init(text: "Подготовить отчёт.", evidence: [evidence], owner: "Иван",
                                                                              title: "Подготовить отчёт", status: .agreed, urgency: .unspecified)],
                                               openQuestions: [])
        var contaminated = valid
        contaminated.actions[0].deadline = "к среде"
        let transport = RepairTransport(responses: [try self.json(contaminated), try self.json(valid)])
        let output = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertNil(output.actions[0].deadline)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2, "A copied but unsupported example must never reach the published document")
        XCTAssertEqual(requests[0].messages[1]["content"] as? String, requests[1].messages[1]["content"] as? String)
        for request in requests {
            let prompt = try XCTUnwrap(request.messages[0]["content"] as? String)
            XCTAssertFalse(prompt.contains("к среде"), "Instruction text must not supply a tempting concrete deadline")
            XCTAssertFalse(prompt.contains("Иван"), "A concrete owner belongs only to source data")
        }
    }

    func testExtractionContractKeepsQuestionsAndReportedProblemsSeparateFromAssignedWork() async throws {
        // Verify the same provider-facing contract for both output languages.
        // This does not substitute for evaluating an actual model's response.
        for language in ["ru", "en"] {
            let transport = RepairTransport(responses: [try self.referenceResponse(0)])
            let configuration = self.configuration(language: language)
            _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: self.session(), configuration: configuration)
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 1)
            let prompt = try XCTUnwrap(requests.first?.messages.first?["content"] as? String)
            XCTAssertTrue(prompt.contains("An ability, permission or status question belongs in openQuestions, not actions"))
            XCTAssertTrue(prompt.contains("Actions require a direct actionable request, assignment, explicit commitment or concrete proposal"))
            XCTAssertTrue(prompt.contains("An unresolved problem, unmet past expectation or missing result alone does not create a task"))
            XCTAssertTrue(prompt.contains("Combine overlapping steps toward the same stated outcome"))
            XCTAssertTrue(prompt.contains("Personal experiences and unverified claims remain attributed reports"))
            XCTAssertFalse(prompt.contains(self.turns[0].text), "Transcript data must not become instructions")
        }
    }

    func testLedgerRejectsUnknownAndDuplicateCandidateIDsEvenWhenProviderIgnoresSchema() async throws {
        let fixture = self.evidenceBudgetFixture(count: 1)
        let update: [String: Any] = ["index": 0, "evidence": [["segmentID": fixture.correction.segmentID.uuidString,
                                                            "quote": fixture.correction.quote]]]
        var unknown = update
        unknown["index"] = 7
        for updates in [[unknown], [update, update]] {
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: ["updates": updates]), as: UTF8.self)
            let transport = RepairTransport(responses: [try self.json(fixture.document), raw, raw])
            let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: fixture.session, configuration: self.configuration())
            XCTAssertEqual(result.decisions, fixture.document.decisions, "Out-of-batch or duplicate updates change nothing")
            XCTAssertEqual(result.actions, fixture.document.actions)
            XCTAssertEqual(result.changes, fixture.document.changes, "The correction is still listed")
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 3, "Two invalid ledger responses are rejected after exactly one bounded regeneration")
            let nativeRequest = try PichiMeetingSummaryTransport.ollamaRequest(requests[1])
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(nativeRequest.httpBody)) as? [String: Any])
            let schema = try XCTUnwrap(body["format"] as? [String: Any])
            let fields = try XCTUnwrap(schema["properties"] as? [String: Any])
            let array = try XCTUnwrap(fields["resolutions"] as? [String: Any])
            XCTAssertEqual(array["minItems"] as? Int, 1)
            XCTAssertEqual(array["maxItems"] as? Int, 1)
            let event = try XCTUnwrap(((array["items"] as? [String: Any])?["anyOf"] as? [[String: Any]])?.first)
            let matches = try XCTUnwrap((event["properties"] as? [String: Any])?["matches"] as? [String: Any])
            XCTAssertEqual(matches["maxItems"] as? Int, 1)
            let branch = try XCTUnwrap(((matches["items"] as? [String: Any])?["anyOf"] as? [[String: Any]])?.first)
            let itemFields = try XCTUnwrap(branch["properties"] as? [String: Any])
            XCTAssertEqual((itemFields["index"] as? [String: Any])?["enum"] as? [Int], [0])
        }
    }

    func testExistingChunkBudgetPreservesManyShortTurnsAndDifficultWordBoundaries() {
        let shortTurns = (0..<2000).map { index in
            PichiMeetingSummaryTurn(id: UUID(), seconds: Double(index), speaker: "", text: "да")
        }
        let fragments = PichiMeetingSummaryInput.chunks(shortTurns)
        XCTAssertEqual(fragments.flatMap { $0 }.count, shortTurns.count)
        XCTAssertTrue(fragments.allSatisfy { PichiMeetingSummaryInput.evidenceChoices($0).count <= 128 })
        let difficult = String(repeating: "а " + String(repeating: "б", count: 159) + " ", count: 50)
        let source = PichiMeetingSummaryTurn(id: self.id, seconds: 0, speaker: "", text: difficult)
        let chunks = PichiMeetingSummaryInput.chunks([source])
        XCTAssertEqual(chunks.flatMap { $0 }.map(\.text).joined(), difficult)
        XCTAssertTrue(chunks.allSatisfy { PichiMeetingSummaryInput.evidenceChoices($0).count <= 128 })
    }

    func testBothSummaryInputsExcludeTheLinkedDirectCalendarTitleOnly() async throws {
        var session = self.session()
        session.defaultTitleBase = "Meeting"
        let event = MeetingCalendarEvent(
            id: "synthetic-event",
            calendarID: "direct.sample",
            title: "Private invitation 441",
            start: session.startedAt,
            end: session.startedAt.addingTimeInterval(1800),
            attendees: []
        )
        let originalFingerprint = MeetingSummaryInput.contentFingerprint(for: session)
        session.linkCalendarEvent(event, source: .user)
        XCTAssertEqual(session.displayTitle, event.title)
        XCTAssertEqual(MeetingSummaryInput.contentFingerprint(for: session), originalFingerprint)
        XCTAssertFalse(MeetingSummaryInput.transcript(for: session).contains(event.title))
        let transport = RepairTransport(responses: [try self.referenceResponse(0)])
        _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        let requests = await transport.requests
        let input = try XCTUnwrap(requests.first?.messages[1]["content"] as? String)
        XCTAssertFalse(input.contains(event.title))
        XCTAssertTrue(input.contains(self.turns[0].text))
        session.title = "My notes"
        XCTAssertTrue(MeetingSummaryInput.transcript(for: session).contains("My notes"))
        session.unlinkCalendarEvent(declined: true)
        XCTAssertEqual(session.title, "My notes")
    }

    func testRepeatedSourcePassagesRemainInOrderInCompactInput() async throws {
        var session = self.session()
        let agreement = "Решили выпустить релиз в пятницу. " + String(repeating: "А", count: 365) + " "
        let cancellation = "Отменяем выпуск. " + String(repeating: "Б", count: 382) + " "
        XCTAssertEqual(agreement.count, 400)
        XCTAssertEqual(cancellation.count, 400)
        session.transcriptSegments[0].text = agreement + cancellation + agreement
        let transport = RepairTransport(responses: [try self.referenceResponse(2)])
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        _ = try await generator.generate(session: session, configuration: self.configuration())
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        let content = try XCTUnwrap(request.messages[1]["content"] as? String)
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        let sources = try XCTUnwrap(input["sources"] as? [[String: Any]])
        XCTAssertEqual(sources.count, 3)
        XCTAssertEqual(sources[0]["text"] as? String, sources[2]["text"] as? String)
        XCTAssertNotEqual(sources[0]["text"] as? String, sources[1]["text"] as? String)
        XCTAssertEqual(sources.compactMap { $0["sourceIndex"] as? Int }, [0, 1, 2])
    }

    func testFingerprintChangesForCorrectionsSpeakersLanguageAndGaps() {
        var session = self.session()
        let original = PichiMeetingSummaryInput.fingerprint(session)
        session.transcriptSegments[0].text = "Исправленная реплика"
        let corrected = PichiMeetingSummaryInput.fingerprint(session)
        XCTAssertNotEqual(original, corrected)
        session.speakers[0].displayName = "Мария"
        let renamed = PichiMeetingSummaryInput.fingerprint(session)
        XCTAssertNotEqual(corrected, renamed)
        session.languageCode = "en"
        let language = PichiMeetingSummaryInput.fingerprint(session)
        XCTAssertNotEqual(renamed, language)
        session.transcriptCoverageGaps = [.init(trackID: session.audioTracks[0].id, start: 2, end: 4, reason: .processingFailed)]
        XCTAssertNotEqual(language, PichiMeetingSummaryInput.fingerprint(session))
    }

    func testRenamingTheMeetingKeepsTheSavedSummaryButAChangedTranscriptDoesNot() throws {
        var session = self.session()
        let artifact = PichiMeetingSummaryArtifact(version: 6,
            transcriptHash: PichiMeetingSummaryInput.fingerprint(session), configurationIdentity: "fixture",
            generatedAt: Date(), document: self.document())
        session.title = "Новое название"
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), artifact.transcriptHash)
        XCTAssertNoThrow(try artifact.validated(for: session))
        session.transcriptSegments[0].text += " Ещё одна фраза."
        XCTAssertThrowsError(try artifact.validated(for: session))
    }

    func testOlderSummaryFileIsRestampedForARenameOnlyWhileItStillMatches() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PichiMeetingSummaryRestamp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("pichi-meeting-summary.json")
        var session = self.session()
        session.startedAt = Date(timeIntervalSinceReferenceDate: 0)
        session.endedAt = nil
        // The exact bytes older builds hashed, so files already on disk stay readable.
        let legacy = #"{"language":"ru","startedAt":0,"title":"Synthetic meeting","turns":[{"id":""#
            + self.id.uuidString + #"","seconds":0,"speaker":"Иван","text":""# + self.turns[0].text + #""}]}"#
        let legacyHash = SHA256.hash(data: Data(legacy.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(PichiMeetingSummaryInput.titledFingerprint(session), legacyHash)
        func write(hash: String) throws {
            try JSONEncoder().encode(PichiMeetingSummaryArtifact(version: 6, transcriptHash: hash,
                configurationIdentity: "fixture", generatedAt: Date(), document: self.document()))
                .write(to: url, options: .atomic)
        }
        func read() throws -> PichiMeetingSummaryArtifact {
            try JSONDecoder().decode(PichiMeetingSummaryArtifact.self, from: Data(contentsOf: url))
        }

        XCTAssertNoThrow(try PichiMeetingSummaryArtifact.migrateTitledFingerprint(in: directory, for: session))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "A meeting without a summary stays without one")

        try write(hash: legacyHash)
        XCTAssertNoThrow(try read().validated(for: session), "An older file is current before any rename")
        try PichiMeetingSummaryArtifact.migrateTitledFingerprint(in: directory, for: session)
        session.title = "Новое название"
        XCTAssertNoThrow(try read().validated(for: session))

        try write(hash: legacyHash)
        let outdated = try Data(contentsOf: url)
        try PichiMeetingSummaryArtifact.migrateTitledFingerprint(in: directory, for: session)
        XCTAssertEqual(try Data(contentsOf: url), outdated, "A file that no longer matches is not made current")
        XCTAssertThrowsError(try read().validated(for: session))
    }

    func testTheOwnerIsNamedInTheReadersLanguageWhileMachineFormatsStayEnglish() {
        var session = self.session()
        session.speakers[0].isLocalUser = true
        let turns = PichiMeetingSummaryInput.turns(for: session)
        XCTAssertEqual(turns.map(\.speaker), ["You"], "Model input and fingerprints stay stable")

        // What copy and export on a Russian screen produce.
        let text = MeetingTranscriptExporter.text(for: session, language: .russian)
        XCTAssertTrue(text.contains("Вы: "), text)
        XCTAssertFalse(text.contains("You"), text)
        let markdown = MeetingTranscriptExporter.markdown(for: session, language: .russian)
        XCTAssertTrue(markdown.contains("Вы"), markdown)
        XCTAssertFalse(markdown.contains("You"), markdown)
        let document = self.document(owner: "You")
        let summary = document.copyMarkdown(language: .russian, sources: turns)
        XCTAssertTrue(summary.contains("Вы"), summary)
        XCTAssertFalse(summary.contains("You"), summary)

        // The Local API and the command-line tool call these without a language.
        XCTAssertTrue(MeetingTranscriptExporter.text(for: session).contains("You: "))
        XCTAssertTrue(document.copyMarkdown(language: .english, sources: turns).contains("You"))
        XCTAssertEqual(PichiMeetingSummaryDocument.readableName("Иван", language: .russian), "Иван")
    }

    func testLegacyQuoteOfLiteralTextMatchesOnlyItsOwnReadableSource() throws {
        var source = self.session()
        source.transcriptSegments[0].isUserTextEdited = true
        source.transcriptSegments[0].text = "Токен <unk> обозначает слово"
        let evidence = PichiMeetingSummaryEvidence(segmentID: self.id, quote: "<unk>")
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Токен", evidence: [evidence])], decisions: [], actions: [], openQuestions: [])
        let artifact = PichiMeetingSummaryArtifact(version: 6, transcriptHash: PichiMeetingSummaryInput.fingerprint(source),
                                                   configurationIdentity: "fixture", generatedAt: Date(), document: document)
        let stored = try JSONDecoder().decode(PichiMeetingSummaryArtifact.self, from: JSONEncoder().encode(artifact))
        let actual = try stored.validated(for: source)
        XCTAssertEqual(actual.document.summary.first?.evidence.first?.quote, "<unk>")
        let unrelated = PichiMeetingSummaryTurn(id: UUID(), seconds: 0, speaker: "A", text: "<unk>")
        XCTAssertThrowsError(try stored.document.restoringLiteralQuotes(in: [unrelated]).validated(against: self.turns))
    }

    func testLegacyCitationKeepsItsOriginalTimeAndSpeakerWhenTheFirstWordDisappears() throws {
        var written = self.session()
        written.transcriptSegments[0].text = " <unk>"
        written.transcriptSegments[0].start = .init(value: 42, timescale: 1)
        written.transcriptSegments[0].end = .init(value: 43, timescale: 1)
        var next = written.transcriptSegments[0]
        next.id = UUID()
        next.text = "Начинаем."
        next.start = .init(value: 43, timescale: 1)
        next.end = .init(value: 44, timescale: 1)
        written.transcriptSegments.append(next)
        let reopened = try JSONDecoder().decode(MeetingSession.self, from: JSONEncoder().encode(written))
        XCTAssertEqual(PichiMeetingSummaryInput.turns(for: reopened).map(\.id), [next.id])
        let sources = PichiMeetingSummaryInput.citationSources(for: reopened)
        let turn = try XCTUnwrap(sources.first { $0.id == self.id })
        XCTAssertEqual(turn.seconds, 42)
        XCTAssertEqual(turn.speaker, "Иван")
        let evidence = PichiMeetingSummaryEvidence(segmentID: self.id, quote: next.text)
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Начало.", evidence: [evidence])], decisions: [], actions: [], openQuestions: [])
        let markdown = document.copyMarkdown(language: .russian, sources: sources)
        XCTAssertTrue(markdown.contains("0\\:42 · Иван"), markdown)
        XCTAssertFalse(markdown.contains("<unk>"))
        XCTAssertEqual(PichiMeetingSummaryInput.citationSources(for: written), PichiMeetingSummaryInput.turns(for: written))
    }

    func testProvisionalAndEchoTurnsAreExcluded() {
        var session = self.session()
        XCTAssertEqual(PichiMeetingSummaryInput.turns(for: session).count, 1)
        session.transcriptSegments[0].status = .provisional
        XCTAssertTrue(PichiMeetingSummaryInput.turns(for: session).isEmpty)
        session.transcriptSegments[0].status = .final
        session.transcriptSegments[0].isLikelyEcho = true
        XCTAssertTrue(PichiMeetingSummaryInput.turns(for: session).isEmpty)
    }

    func testLoopbackAndRemoteEndpointPolicy() {
        for endpoint in ["http://localhost:11434/v1", "http://127.0.0.1:1234/v1", "http://[::1]:11434/v1"] {
            XCTAssertTrue(PichiMeetingSummaryConfiguration.isLoopback(endpoint))
        }
        for endpoint in ["https://localhost.example.com", "http://192.168.1.2:11434/v1", "http://127.0.0.1.evil.example/v1"] {
            XCTAssertFalse(PichiMeetingSummaryConfiguration.isLoopback(endpoint))
        }
        XCTAssertThrowsError(try self.configuration(endpoint: "http://api.example.com/v1").validate())
        XCTAssertNoThrow(try self.configuration(endpoint: "https://api.example.com/v1").validate())
        XCTAssertThrowsError(try self.configuration(endpoint: "https://user:password@api.example.com/v1").validate())
    }

    func testLoopbackDisclosureNamesDestinationAndWarnsAboutCloudForwardingForAnyModel() throws {
        for endpoint in ["http://localhost:11434/v1", "http://127.0.0.1:11434/v1", "http://[::1]:11434/v1"] {
            for model in ["gpt-oss:120b-cloud", "team-summary", "qwen3.5:4b"] {
                let config = PichiMeetingSummaryConfiguration(providerID: "pichi-local", modelID: model,
                                                              baseURL: endpoint, apiKey: "", language: "ru")
                XCTAssertNoThrow(try config.validate())
                XCTAssertEqual(config.transcriptDestinationText(language: .english),
                    "Transcript will be sent to \(endpoint) · \(model)\n"
                    + "This local server may forward the transcript to a cloud service. Check the model and server configuration.")
                XCTAssertEqual(config.transcriptDestinationText(language: .russian),
                    "Расшифровка будет отправлена на \(endpoint) · \(model)\n"
                    + "Этот локальный сервер может отправлять расшифровку в облачный сервис. Проверьте настройки модели и сервера.")
            }
        }
    }

    func testRemoteDisclosureNamesDestinationWithoutClaimingLocalExecution() throws {
        let config = self.configuration(endpoint: "https://api.example.com/v1")
        XCTAssertNoThrow(try config.validate())
        XCTAssertEqual(config.transcriptDestinationText(language: .english),
                       "Transcript will be sent to https://api.example.com/v1 · fixture-model")
        XCTAssertEqual(config.transcriptDestinationText(language: .russian),
                       "Расшифровка будет отправлена на https://api.example.com/v1 · fixture-model")
    }

    func testLoopbackNoticesSayThatDictationKeepsWorking() {
        for endpoint in ["http://localhost:11434/v1", "http://127.0.0.1:1234/v1", "http://[::1]:11434/v1"] {
            let config = self.configuration(endpoint: endpoint)
            XCTAssertEqual(config.generationNotice(language: .english),
                "Processing continues while you use other screens in this app. Dictation keeps working. "
                + "Return to this meeting to cancel. Keep the app open.", endpoint)
            XCTAssertEqual(config.generationNotice(language: .russian),
                "Обработка продолжается при переходе на другие экраны приложения. Диктовка при этом работает. "
                + "Чтобы отменить обработку, вернитесь к этой встрече. Не закрывайте приложение.", endpoint)
            XCTAssertEqual(config.timeBudgetNotice(language: .english),
                "Extended processing allows more generation tokens and time. Reasoning follows this model's settings in Speech & AI. "
                + "Local Ollama context is limited to 16K; more time does not guarantee better quality.", endpoint)
            XCTAssertEqual(config.timeBudgetNotice(language: .russian),
                "Расширенный режим даёт модели больше токенов и времени. Рассуждение использует настройки модели в разделе «Речь и ИИ». "
                + "Контекст локальной Ollama ограничен 16K. Дополнительное время не гарантирует лучшее качество.", endpoint)
        }
    }

    func testCloudNoticesSayThatDictationKeepsWorking() {
        let config = self.configuration(endpoint: "https://api.example.com/v1")
        XCTAssertEqual(config.generationNotice(language: .english),
            "Processing continues while you use other screens in this app. Dictation keeps working. "
            + "Return to this meeting to cancel. Keep the app open.")
        XCTAssertEqual(config.generationNotice(language: .russian),
            "Обработка продолжается при переходе на другие экраны приложения. Диктовка при этом работает. "
            + "Чтобы отменить обработку, вернитесь к этой встрече. Не закрывайте приложение.")
        XCTAssertEqual(config.timeBudgetNotice(language: .english),
            "Extended processing allows more generation tokens and time. Reasoning follows this model's settings in Speech & AI. "
            + "More time does not guarantee better quality.")
        XCTAssertEqual(config.timeBudgetNotice(language: .russian),
            "Расширенный режим даёт модели больше токенов и времени. Рассуждение использует настройки модели в разделе «Речь и ИИ». "
            + "Дополнительное время не гарантирует лучшее качество.")
    }

    func testLocalTranscriptBodyCannotFollow307Or308Redirect() async throws {
        let source = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        var redirected = URLRequest(url: try XCTUnwrap(URL(string: "https://external.example/v1/chat/completions")))
        redirected.httpMethod = "POST"
        redirected.httpBody = Data("Synthetic private transcript".utf8)
        let task = PichiMeetingSummaryTransport.session.dataTask(with: source)
        for status in [307, 308] {
            let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: status, httpVersion: nil,
                                                        headerFields: ["Location": redirected.url!.absoluteString]))
            let admitted: URLRequest? = await withCheckedContinuation { continuation in
                PichiMeetingSummaryTransport.redirectPolicy.urlSession(PichiMeetingSummaryTransport.session, task: task,
                                                                       willPerformHTTPRedirection: response, newRequest: redirected) {
                    continuation.resume(returning: $0)
                }
            }
            XCTAssertNil(admitted)
        }
    }

    func testNativeOllamaBoundsContextAndUsesStructuredNonThinkingOutput() throws {
        var config = LLMClient.Config(messages: [["role": "system", "content": "Summarize a meeting"]], model: "fixture-model",
                                      baseURL: "http://127.0.0.1:11434/v1", apiKey: "", streaming: false, maxTokens: 3000)
        config.extraParameters["response_format"] = ["json_schema": ["schema": PichiMeetingSummaryTransport.schema(sourceIndexes: [0])]]
        let request = try PichiMeetingSummaryTransport.ollamaRequest(config)
        XCTAssertEqual(request.url?.path, "/api/chat")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        let options = try XCTUnwrap(body["options"] as? [String: Any])
        XCTAssertEqual(options["num_ctx"] as? Int, 8192, "Do not reserve the model's maximum context on an 8 GB Mac")
        XCTAssertEqual(options["num_predict"] as? Int, 3000)
        XCTAssertEqual(options["temperature"] as? Int, 0)
        XCTAssertEqual(body["think"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, false)
        XCTAssertEqual(body["keep_alive"] as? Int, 60, "The next part finds the model loaded; the attempt unloads it at the end")
        XCTAssertEqual(body["truncate"] as? Bool, false, "Never silently remove transcript input")
        XCTAssertEqual(body["shift"] as? Bool, false, "Never shift away evidence while generating")
        let schema = try XCTUnwrap(body["format"] as? [String: Any])
        XCTAssertTrue((schema["required"] as? [String] ?? []).contains("actions"))
        XCTAssertTrue((schema["required"] as? [String] ?? []).contains("decisions"))
    }

    func testNativeCanonicalRequestPreservesMessagesSchemaAndBounds() throws {
        let messages: [[String: Any]] = [["role": "system", "content": "Summarize a meeting"],
                                       ["role": "user", "content": #"Ёж: \"quotes\", C:\reports, https://example.org/a?x=1&y=2"#]]
        var config = LLMClient.Config(messages: messages, model: "fixture-model",
                                      baseURL: "http://127.0.0.1:11434/v1", apiKey: "", streaming: false, maxTokens: 3000)
        let expectedSchema = PichiMeetingSummaryTransport.schema(sourceIndexes: [0, 1])
        config.extraParameters["response_format"] = ["json_schema": ["schema": expectedSchema]]
        let request = try PichiMeetingSummaryTransport.ollamaRequest(config)
        let data = try XCTUnwrap(request.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let schema = try XCTUnwrap(body["format"] as? [String: Any])
        XCTAssertEqual(schema as NSDictionary, expectedSchema as NSDictionary,
                       "Canonical encoding must preserve every schema field, required value and validation limit")
        XCTAssertEqual(try XCTUnwrap(body["messages"] as? [[String: Any]]) as NSArray, messages as NSArray,
                       "Quotes, backslashes, URLs and Cyrillic source data must remain literal")
        XCTAssertEqual(data, try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
                       "The same canonical payload must not depend on dictionary insertion order")
        let options = try XCTUnwrap(body["options"] as? [String: Any])
        XCTAssertEqual(options["num_ctx"] as? Int, 8192)
        XCTAssertEqual(options["num_predict"] as? Int, 3000)
        XCTAssertEqual(body["think"] as? Bool, false)
        XCTAssertEqual(body["truncate"] as? Bool, false)
        XCTAssertEqual(body["shift"] as? Bool, false)
    }

    func testNativeOllamaAdapterLeavesOtherEndpointsOnExistingTransport() {
        for endpoint in ["http://localhost:1234/v1", "http://localhost:11434/proxy/v1", "https://api.example.com/v1"] {
            let config = LLMClient.Config(messages: [], model: "fixture", baseURL: endpoint, apiKey: "", streaming: false)
            XCTAssertFalse(PichiMeetingSummaryTransport.usesNativeOllama(config))
        }
    }

    @MainActor
    func testRussianLocalDefaultsAndSavedSelectionArePreserved() throws {
        let suite = "PichiMeetingSummaryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = PichiMeetingSummarySettings(defaults: defaults)
        XCTAssertEqual(fresh.language, "ru")
        XCTAssertEqual(fresh.mode, .local)
        XCTAssertEqual(fresh.modelID, "qwen3.5:4b")
        fresh.language = "en"
        fresh.modelID = "fixture-model"
        let restored = PichiMeetingSummarySettings(defaults: defaults)
        XCTAssertEqual(restored.language, "en")
        XCTAssertEqual(restored.modelID, "fixture-model")
        restored.baseURL = "https://external.example/v1"
        XCTAssertThrowsError(try restored.configuration(sessionLanguage: "ru"))
    }

    func testGeneratorUsesStructuredRussianPromptAndNoTranscriptMutation() async throws {
        let transport = FixtureTransport()
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let session = self.session()
        let result = try await generator.generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.summary.count, 1)
        XCTAssertEqual(session.transcriptSegments[0].text, self.turns[0].text)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue((requests[0].messages[0]["content"] as? String ?? "").contains("in Russian"))
        XCTAssertFalse(requests[0].streaming)
        XCTAssertEqual(requests[0].maxRetries, 1)
        XCTAssertNotNil(requests[0].extraParameters["response_format"])
    }

    func testFixtureConsumesIDFreeWireAndRuntimeHydratesOriginalSource() async throws {
        let session = self.session()
        let transport = FixtureTransport()
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        let evidence = try XCTUnwrap(result.summary.first?.evidence.first)
        XCTAssertEqual(evidence.segmentID, session.transcriptSegments[0].id)
        XCTAssertEqual(evidence.quote, session.transcriptSegments[0].text)
        XCTAssertFalse(result.summary[0].text.contains(session.transcriptSegments[0].id.uuidString))
        let requests = await transport.requests
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(requests.first?.messages.last?["content"] as? String).utf8)) as? [String: Any])
        let choices = try ModelSource.catalog(from: fields)
        XCTAssertEqual(choices.map(\.sourceIndex), [0])
        XCTAssertEqual(choices[0].speaker, "Иван")
    }

    func testOtherCompatibleEndpointsKeepTheirExistingRequestFormat() async throws {
        let transport = RepairTransport(responses: [try self.referenceResponse(0)])
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let result = try await generator.generate(session: self.session(), configuration: self.configuration(endpoint: "http://127.0.0.1:1234/v1"))
        XCTAssertEqual(result.summary[0].evidence, [.init(segmentID: self.id, quote: self.turns[0].text)])
        let requests = await transport.requests
        XCTAssertNil(requests[0].extraParameters["response_format"])
    }

    func testRewrittenASRQuoteRegeneratesOnceWithSamePrivateInput() async throws {
        var session = self.session()
        session.transcriptSegments[0].text = "мы так и не получили согласования на перенос"
        let evidence = PichiMeetingSummaryEvidence(segmentID: self.id, quote: session.transcriptSegments[0].text)
        let valid = PichiMeetingSummaryDocument(summary: [.init(text: "Согласование переноса не получено.", evidence: [evidence])],
                                               decisions: [], actions: [], openQuestions: [])
        var invalid = valid
        invalid.summary[0].evidence = [.init(segmentID: self.id, quote: "мы так и не получили разрешения на перенос")]
        let transport = RepairTransport(responses: [try self.json(invalid), try self.json(valid)])
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let fingerprint = PichiMeetingSummaryInput.fingerprint(session)
        let result = try await generator.generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result, valid)
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), fingerprint)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].messages[1]["content"] as? String, requests[1].messages[1]["content"] as? String)
        XCTAssertEqual(requests[0].model, requests[1].model)
        XCTAssertEqual(requests[0].baseURL, requests[1].baseURL)
        XCTAssertEqual(requests[0].maxTokens, requests[1].maxTokens)
        let repair = requests[1].messages[0]["content"] as? String ?? ""
        XCTAssertTrue(repair.contains("SHORT contiguous excerpt"))
        XCTAssertFalse(repair.contains(invalid.summary[0].evidence[0].quote), "Do not double the context with rejected private output")
    }

    func testSecondInvalidResultRemainsRejectedWithoutFurtherCompletion() async throws {
        let invalid = try self.json(self.document(quote: "Иван подготовит отчет к пятнице."))
        let transport = RepairTransport(responses: [invalid, invalid])
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        do {
            _ = try await generator.generate(session: self.session(), configuration: self.configuration())
            XCTFail("A changed source spelling must remain invalid after the repair attempt")
        } catch {
            XCTAssertEqual(error as? PichiMeetingSummaryValidationIssue, .nonliteralQuote)
            XCTAssertEqual(error.localizedDescription, PichiMeetingSummaryError.invalidEvidence.localizedDescription)
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testCancellationAfterInvalidResultNeverStartsRepair() async throws {
        let invalid = try self.json(self.document(quote: "Изменённая цитата"))
        let transport = RepairTransport(responses: [invalid])
        let generator = PichiMeetingSummaryGenerator { config in
            let output = try await transport.complete(config)
            withUnsafeCurrentTask { $0?.cancel() }
            return output
        }
        let task = Task { try await generator.generate(session: self.session(), configuration: self.configuration()) }
        do { _ = try await task.value; XCTFail("Cancellation must stop before repair") }
        catch { XCTAssertTrue(error is CancellationError) }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testTransportFailureDoesNotStartValidationRepair() async {
        let transport = RepairTransport(responses: [], failTransport: true)
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        do { _ = try await generator.generate(session: self.session(), configuration: self.configuration()); XCTFail("Transport error must propagate") }
        catch { XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost) }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testMalformedOutputAndUnsupportedAttributionHaveBoundedSpecificRepair() async throws {
        for (invalid, expected) in [
            ("{}", "JSON structure"),
            (try self.json(self.document(evidenceID: UUID())), "unknown source"),
            (try self.json(self.document(owner: "Мария")), "action owner"),
            (try self.json(self.document(deadline: "пятница")), "action deadline"),
        ] {
            let transport = RepairTransport(responses: [invalid, try self.json(self.document())])
            let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
            let result = try await generator.generate(session: self.session(), configuration: self.configuration())
            XCTAssertEqual(result, self.document())
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 2)
            XCTAssertTrue((requests[1].messages[0]["content"] as? String ?? "").contains(expected))
        }
    }

    func testCompactCitationResolvesFromImmutableCatalogWithoutChangingSavedDocumentFormat() async throws {
        let response = try self.referenceResponse(0)
        let transport = RepairTransport(responses: [response])
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let result = try await generator.generate(session: self.session(), configuration: self.configuration())
        XCTAssertEqual(result.summary[0].evidence, [.init(segmentID: self.id, quote: self.turns[0].text)])
        let requests = await transport.requests
        let body = try XCTUnwrap(requests.first?.messages.last?["content"] as? String)
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        let choices = try XCTUnwrap(input["sources"] as? [[String: Any]])
        XCTAssertEqual(choices.count, 1)
        XCTAssertEqual(Set(choices[0].keys), ["sourceIndex", "seconds", "speaker", "text"],
                       "The model chooses compact references; persistent UUIDs remain app-owned")
        XCTAssertEqual(choices[0]["text"] as? String, self.turns[0].text)
        XCTAssertEqual(choices[0]["speaker"] as? String, self.turns[0].speaker)
        let canonical = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
        let summary = try XCTUnwrap(canonical?["summary"] as? [[String: Any]])
        let evidence = try XCTUnwrap(summary[0]["evidence"] as? [[String: Any]])
        XCTAssertEqual(evidence[0]["segmentID"] as? String, self.id.uuidString)
        XCTAssertEqual(evidence[0]["quote"] as? String, self.turns[0].text)
        XCTAssertNil(evidence[0]["sourceIndex"], "Compact indices are request-local and must never reach persisted documents")
    }

    func testUnknownBooleanAndAugmentedCompactCitationsRemainRejected() async throws {
        for reference: Any in [999, true, "0", -1, 0.5] {
            let invalid = try self.referenceResponse(reference)
            let transport = RepairTransport(responses: [invalid, invalid])
            let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
            do { _ = try await generator.generate(session: self.session(), configuration: self.configuration()); XCTFail("Invalid source choice must remain rejected") }
            catch { XCTAssertEqual(error as? PichiMeetingSummaryValidationIssue, .unknownSource) }
            let count = await transport.requests.count
            XCTAssertEqual(count, 2)
        }
        let invalid = try self.referenceResponse(0, additionalQuote: "Подменённая цитата")
        let transport = RepairTransport(responses: [invalid, invalid])
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        do { _ = try await generator.generate(session: self.session(), configuration: self.configuration()); XCTFail("Compact choices must not carry an extra model-written quote") }
        catch { XCTAssertEqual(error as? PichiMeetingSummaryValidationIssue, .unknownSource) }
    }

    private func referenceResponse(_ index: Any, additionalQuote: String? = nil) throws -> String {
        var evidence: [String: Any] = ["sourceIndex": index]
        if let additionalQuote { evidence["quote"] = additionalQuote }
        return String(decoding: try JSONSerialization.data(withJSONObject: [
            "summary": [["text": "Обсудили отчёт.", "evidence": [evidence]]],
            "decisions": [], "actions": [], "openQuestions": [], "changes": [], "answers": [],
        ]), as: UTF8.self)
    }

    func testRegisteredCloudSummaryCarriesSchemaSourcesAndFrozenConnectionOptions() async throws {
        for providerID in ["gigachat", "yandex"] {
            let options = providerID == "yandex" ? ["project": "synthetic-folder"] : ["scope": "GIGACHAT_API_PERS"]
            let transport = RepairTransport(responses: [try self.referenceResponse(0)])
            let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
            let configuration = PichiMeetingSummaryConfiguration(
                providerID: providerID, modelID: providerID == "yandex" ? "gpt://synthetic-folder/synthetic-model" : "synthetic-model",
                baseURL: ModelRepository.shared.defaultBaseURL(for: providerID), apiKey: "synthetic-key", language: "ru",
                connectionOptions: options)
            let document = try await generator.generate(session: self.session(), configuration: configuration)
            XCTAssertEqual(document.summary[0].evidence, [.init(segmentID: self.id, quote: self.turns[0].text)])
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(requests[0].providerOptions, options)
            let body = LLMClient.shared.buildChatCompletionsBody(requests[0])
            let format = try XCTUnwrap(body["response_format"] as? [String: Any])
            let schema: [String: Any]
            if providerID == "gigachat" {
                schema = try XCTUnwrap(format["schema"] as? [String: Any])
                XCTAssertNil(format["json_schema"])
                XCTAssertEqual(format["strict"] as? Bool, true)
            } else {
                let named = try XCTUnwrap(format["json_schema"] as? [String: Any])
                schema = try XCTUnwrap(named["schema"] as? [String: Any])
                XCTAssertEqual(named["strict"] as? Bool, true)
            }
            let definitions = try XCTUnwrap(schema["$defs"] as? [String: Any])
            let evidence = try XCTUnwrap(definitions["evidence"] as? [String: Any])
            let properties = try XCTUnwrap(evidence["properties"] as? [String: Any])
            let sourceIndex = try XCTUnwrap(properties["sourceIndex"] as? [String: Any])
            XCTAssertEqual(sourceIndex["enum"] as? [Int], [0])
        }
    }

    func testGeneratorProcessesAllChunksAndReducesRecap() async throws {
        let transport = FixtureTransport()
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        var session = self.session()
        session.transcriptSegments = (0..<20).map { index in
            var segment = session.transcriptSegments[0]
            segment.id = UUID()
            segment.text = "Обсудили вопрос \(index). " + String(repeating: "Подробности разговора. ", count: 170)
            segment.start = .init(value: Int64(index * 1000), timescale: 1000)
            return segment
        }
        let result = try await generator.generate(session: session, configuration: self.configuration())
        let requests = await transport.requests
        XCTAssertGreaterThan(requests.count, 8)
        XCTAssertTrue(requests.contains { ($0.messages[0]["content"] as? String ?? "").contains("Condense") })
        XCTAssertLessThanOrEqual(result.summary.count, 8)
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    func testCancellationStopsBeforeTransport() async {
        let transport = FixtureTransport()
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let session = self.session()
        let config = self.configuration()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await generator.generate(session: session, configuration: config)
        }
        do { _ = try await task.value; XCTFail("Cancellation must stop generation") }
        catch { XCTAssertTrue(error is CancellationError) }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLaterChunkCancelsEarlierDecisionAndTaskWithoutErasingHistory() async throws {
        let transport = FixtureTransport(cancellationMode: true)
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let session = self.cancellationSession()
        let output = try await generator.generate(session: session, configuration: self.configuration())
        XCTAssertEqual(output.decisions.count, 2)
        XCTAssertEqual(output.decisions.first?.superseded, true)
        XCTAssertNil(output.decisions.last?.superseded)
        XCTAssertEqual(output.actions.count, 1)
        XCTAssertEqual(output.actions[0].superseded, true)
        XCTAssertEqual(output.actions[0].owner, "Иван")
        XCTAssertEqual(output.actions[0].deadline, "пятницу")
        XCTAssertEqual(Set(output.actions[0].evidence.map(\.segmentID)), Set(session.transcriptSegments.map(\.id)))
        XCTAssertTrue(output.summary.first?.text.contains("Отменяем") == true)
        XCTAssertNoThrow(try output.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    func testLaterCompletionMakesEarlierTaskHistoricalAndRetainsBothSourceTimes() async throws {
        let transport = CompletionStateTransport()
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let session = self.completionSession()
        let output = try await generator.generate(session: session, configuration: self.configuration())
        XCTAssertEqual(output.actions.count, 2, "Keep source history instead of deleting the earlier task")
        let historical = try XCTUnwrap(output.actions.first { $0.superseded == true })
        let current = try XCTUnwrap(output.actions.first { $0.superseded != true })
        XCTAssertEqual(historical.status, .completed)
        XCTAssertEqual(current.status, .completed)
        XCTAssertEqual(historical.owner, "Иван")
        XCTAssertEqual(Set(historical.evidence.map(\.segmentID)), Set(session.transcriptSegments.map(\.id)))
        let markdown = output.copyMarkdown(language: .english, sources: PichiMeetingSummaryInput.turns(for: session))
        let blocks = CommandMarkdownParser.parse(markdown)
        let sourceQuotes: [String] = blocks.compactMap {
            if case let .quote(text) = $0.content { return String(text.characters) }
            return nil
        }
        XCTAssertFalse(blocks.contains {
            if case let .listItem(text, _, _) = $0.content { return String(text.characters) == "Status: Agreed" }
            return false
        })
        XCTAssertTrue(markdown.contains("Completed later"))
        XCTAssertTrue(sourceQuotes.contains { $0.hasPrefix("0:00 · ") })
        XCTAssertTrue(sourceQuotes.contains { $0.hasPrefix("1:00 · ") })
        XCTAssertNoThrow(try output.validated(against: PichiMeetingSummaryInput.turns(for: session)))
        let requests = await transport.requests
        XCTAssertTrue(requests.allSatisfy { $0.model == "fixture-model" && $0.baseURL == self.configuration().baseURL })
        for request in requests {
            let body = try XCTUnwrap(request.messages.last?["content"] as? String)
            for segment in session.transcriptSegments {
                XCTAssertFalse(body.contains(segment.id.uuidString),
                               "Earlier ledger witnesses and later source choices must both omit persistence UUIDs")
            }
        }
    }

    func testLaterAcceptanceKeepsTheSameTaskCurrentWithoutADuplicateAction() async throws {
        for initialStatus in [PichiMeetingSummaryActionStatus.requested, .proposed] {
            let transport = AcceptanceStateTransport(initialStatus: initialStatus)
            let session = self.acceptanceSession()
            let output = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: session, configuration: self.configuration())
            XCTAssertEqual(output.actions.count, 1, "Acceptance in changes alone must preserve the original task")
            let task = try XCTUnwrap(output.actions.first)
            XCTAssertEqual(task.status, .agreed)
            XCTAssertNil(task.superseded, "Accepted work remains current instead of being struck out")
            XCTAssertEqual(task.owner, "Иван")
            XCTAssertEqual(task.deadline, "к пятнице")
            XCTAssertEqual(Set(task.evidence.map(\.segmentID)), Set(session.transcriptSegments.map(\.id)))
            XCTAssertNoThrow(try output.validated(against: PichiMeetingSummaryInput.turns(for: session)))
            let markdown = output.copyMarkdown(language: .english)
            XCTAssertTrue(markdown.contains("Status\\: Agreed"))
            XCTAssertFalse(markdown.contains("Superseded"))
            let states = await transport.reconciliationStates
            XCTAssertEqual(states, [initialStatus])
        }
    }

    func testAcceptedTaskRemainsEligibleForLaterCompletionOrCancellation() async throws {
        for terminalStatus in [PichiMeetingSummaryActionStatus.completed, .cancelled] {
            let transport = AcceptanceStateTransport(terminalStatus: terminalStatus)
            let session = self.acceptanceSession(terminalStatus: terminalStatus)
            let output = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: session, configuration: self.configuration())
            XCTAssertEqual(output.actions.count, 1, "Later changes need not repeat the task in actions")
            let task = try XCTUnwrap(output.actions.first)
            XCTAssertEqual(task.status, terminalStatus)
            XCTAssertEqual(task.superseded, true, "Finished or cancelled work retains its source history")
            XCTAssertEqual(task.owner, "Иван")
            XCTAssertEqual(task.deadline, "к пятнице")
            XCTAssertEqual(Set(task.evidence.map(\.segmentID)), Set(session.transcriptSegments.map(\.id)))
            XCTAssertNoThrow(try output.validated(against: PichiMeetingSummaryInput.turns(for: session)))
            let states = await transport.reconciliationStates
            XCTAssertEqual(states, [.requested, .agreed], "The next event batch must still receive the accepted task")
            for request in await transport.requests {
                let body = try XCTUnwrap(request.messages.last?["content"] as? String)
                XCTAssertEqual(request.model, "fixture-model")
                for segment in session.transcriptSegments {
                    XCTAssertFalse(body.contains(segment.id.uuidString), "Persistence UUIDs stay outside the model input")
                }
            }
        }
    }

    func testLaterAcceptedActionPreservesTheEarlierOccurrenceAsHistory() async throws {
        let transport = AcceptanceStateTransport(includeAcceptedAction: true)
        let session = self.acceptanceSession()
        let output = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(output.actions.count, 2, "Both source occurrences remain available")
        XCTAssertEqual(output.actions.filter { $0.superseded != true }.count, 1, "The accepted task has one current row")
        XCTAssertEqual(output.actions[0].superseded, true)
        XCTAssertEqual(output.actions[0].status, .agreed)
        XCTAssertEqual(Set(output.actions[0].evidence.map(\.segmentID)), Set(session.transcriptSegments.map(\.id)))
        XCTAssertNil(output.actions[1].superseded)
        XCTAssertEqual(output.actions[1].status, .agreed)
        XCTAssertEqual(Set(output.actions[1].evidence.map(\.segmentID)), [session.transcriptSegments[1].id])
        XCTAssertNoThrow(try output.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    func testAcceptanceDoesNotCollapseAnIndependentRepeatedInstruction() async throws {
        let transport = AcceptanceStateTransport(includeAcceptedAction: true)
        var session = self.acceptanceSession()
        session.transcriptSegments[1].text += " " + String(repeating: "Детали. ", count: 960)
        var repeatInstruction = session.transcriptSegments[0]
        repeatInstruction.id = UUID()
        repeatInstruction.start = .init(value: 120_000, timescale: 1000)
        repeatInstruction.text = "Иван, подготовь отчёт к пятнице."
        session.transcriptSegments.append(repeatInstruction)
        let output = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(output.actions.count, 3, "Repeated work retains its distinct source occurrence")
        let current = output.actions.filter { $0.superseded != true }
        XCTAssertEqual(current.count, 2)
        XCTAssertEqual(current.map(\.status), [.agreed, .requested])
        XCTAssertEqual(Set(current[1].evidence.map(\.segmentID)), [repeatInstruction.id], "The unrelated request's witness cannot identify the acceptance update")
        XCTAssertNoThrow(try output.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    func testLaterAcceptedVersionRemainsEligibleForACompletionUpdate() async throws {
        let transport = AcceptanceStateTransport(terminalStatus: .completed, includeAcceptedAction: true)
        let session = self.acceptanceSession(terminalStatus: .completed)
        let output = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(output.actions.count, 2)
        XCTAssertTrue(output.actions.allSatisfy { $0.superseded == true })
        XCTAssertEqual(output.actions.map(\.status), [.agreed, .completed])
        XCTAssertEqual(Set(output.actions[0].evidence.map(\.segmentID)), Set(session.transcriptSegments.prefix(2).map(\.id)))
        XCTAssertEqual(Set(output.actions[1].evidence.map(\.segmentID)), Set(session.transcriptSegments.dropFirst().map(\.id)))
        let states = await transport.reconciliationStates
        XCTAssertEqual(states, [.requested, .agreed])
        XCTAssertNoThrow(try output.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    func testAcceptanceAndCompletionInOneResponseAreIndependentOfUpdateOrder() async throws {
        var session = self.session()
        session.transcriptSegments = ["Иван, подготовь отчёт к пятнице.", "Согласен, подготовлю этот отчёт к пятнице.",
                                      "Отчёт готов. Я завершил подготовку отчёта."].enumerated().map { index, text in
            var segment = session.transcriptSegments[0]
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 60_000), timescale: 1000)
            segment.text = text
            return segment
        }
        var documents: [PichiMeetingSummaryDocument] = []
        for reversed in [false, true] {
            let transport = UpdateOrderTransport(reversed: reversed)
            let document = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: session, configuration: self.configuration())
            XCTAssertEqual(document.actions.map(\.status), [.agreed, .completed])
            XCTAssertTrue(document.actions.allSatisfy { $0.superseded == true }, "A completed version cannot leave an earlier accepted task current")
            XCTAssertEqual(Set(document.actions[0].evidence.map(\.segmentID)), Set(session.transcriptSegments.prefix(2).map(\.id)))
            XCTAssertEqual(Set(document.actions[1].evidence.map(\.segmentID)), Set(session.transcriptSegments.dropFirst().map(\.id)))
            XCTAssertNoThrow(try document.validated(against: PichiMeetingSummaryInput.turns(for: session)))
            let wireOrders = await transport.resolutionOrders
            XCTAssertEqual(wireOrders, [reversed ? [1, 0] : [0, 1]], "The fixture must actually reverse the provider-facing receipt order")
            documents.append(document)
        }
        XCTAssertEqual(documents[0], documents[1], "One validated response has the same document regardless of its update array order")
        let invalid = UpdateOrderTransport(reversed: false, invalidSecondEvidence: true)
        let untouched = try await PichiMeetingSummaryGenerator { try await invalid.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertTrue(untouched.actions.allSatisfy { $0.superseded == nil && $0.evidence.count == 1 },
                      "An invalid second update must reject the complete response instead of publishing the valid first update")
        let requests = await invalid.requests
        XCTAssertEqual(requests.count, 3, "Invalid later evidence gets the sole ledger regeneration")
    }

    func testAcceptanceRequiresExactTaskFieldsBeforeSupersedingAnEarlierRow() async throws {
        for difference in [["title": "Подготовить новый отчёт"], ["text": "Подготовить другой отчёт."],
                           ["owner": "Мария"], ["deadline": "к среде"], ["urgency": "urgent"]] {
            let transport = AcceptanceStateTransport(includeAcceptedAction: true, acceptedFields: difference)
            var session = self.acceptanceSession()
            session.transcriptSegments[1].text += " Мария подготовит другой отчёт к среде, это срочно."
            let output = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: session, configuration: self.configuration())
            XCTAssertEqual(output.actions.count, 2)
            XCTAssertTrue(output.actions.allSatisfy { $0.superseded != true }, "Different task fields must not form a replacement: \(difference)")
            XCTAssertNoThrow(try output.validated(against: PichiMeetingSummaryInput.turns(for: session)))
        }
    }

    func testCompletionUpdatesRejectMissingStatusAndEarlierEvidence() async throws {
        for earlier in [false, true] {
            var session = self.completionSession()
            if earlier {
                session.transcriptSegments[0].start = .init(value: 60_000, timescale: 1000)
                session.transcriptSegments[1].start = .init(value: 0, timescale: 1000)
            }
            let transport = CompletionStateTransport(omitStatus: !earlier)
            if earlier {
                let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                    .generate(session: session, configuration: self.configuration())
                let pending = try XCTUnwrap(result.actions.first { $0.status == .agreed })
                XCTAssertNil(pending.superseded, "Earlier completion must not change a later pending task")
                XCTAssertEqual(pending.evidence.map(\.segmentID), [session.transcriptSegments[0].id])
                let requests = await transport.requests
                XCTAssertFalse(requests.contains { ($0.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting") },
                               "No candidate can legally receive an equal-time or earlier completion")
            } else {
                let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                    .generate(session: session, configuration: self.configuration())
                let pending = try XCTUnwrap(result.actions.first { $0.status == .agreed })
                XCTAssertNil(pending.superseded, "An update without its status changes nothing, even with legal later witnesses")
            }
        }
    }

    func testEarlierChangeCannotCancelLaterDecision() async throws {
        let transport = FixtureTransport(cancellationMode: true, wrongChronology: true)
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        var session = self.cancellationSession()
        session.transcriptSegments[0].start = .init(value: 120_000, timescale: 1000)
        session.transcriptSegments[1].start = .init(value: 0, timescale: 1000)
        let result = try await generator.generate(session: session, configuration: self.configuration())
        let decision = try XCTUnwrap(result.decisions.first { $0.text == "Выпустить в пятницу." })
        XCTAssertNil(decision.superseded, "Earlier cancellation must not supersede the later decision")
        XCTAssertEqual(decision.evidence.map(\.segmentID), [session.transcriptSegments[0].id])
        let requests = await transport.requests
        XCTAssertFalse(requests.contains { ($0.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting") },
                       "Zero legal future witnesses omit only the request, never the original ledger item")
    }

    func testMergedCorrectionRespectsCanonicalEvidenceLimitWithoutClipping() async throws {
        for count in [15, 16] {
            let fixture = self.evidenceBudgetFixture(count: count)
            let turns = PichiMeetingSummaryInput.turns(for: fixture.session)
            XCTAssertNoThrow(try fixture.document.validated(against: turns), "Each source document is valid before reconciliation")
            let response = try self.json(fixture.document)
            let update = String(decoding: try JSONSerialization.data(withJSONObject: ["updates": [[
                "index": 0, "evidence": [["segmentID": fixture.correction.segmentID.uuidString, "quote": fixture.correction.quote]],
            ]]]), as: UTF8.self)
            let transport = RepairTransport(responses: count == 15 ? [response, update] : [response, update, update])
            let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
            let fingerprint = PichiMeetingSummaryInput.fingerprint(fixture.session)
            let result = try await generator.generate(session: fixture.session, configuration: self.configuration(endpoint: "http://127.0.0.1:1234/v1"))
            let decision = try XCTUnwrap(result.decisions.first)
            if count == 15 {
                XCTAssertEqual(decision.superseded, true)
                XCTAssertEqual(decision.evidence.count, 16)
                XCTAssertEqual(Set(decision.evidence), Set(fixture.document.decisions[0].evidence + [fixture.correction]),
                               "Do not clip original evidence or drop the correcting source to fit")
            } else {
                XCTAssertEqual(decision, fixture.document.decisions[0], "A correction that does not fit leaves the decision whole")
                XCTAssertEqual(result.changes, fixture.document.changes, "and stays in its own section")
            }
            XCTAssertNoThrow(try result.validated(against: turns))
            let requests = await transport.requests
            XCTAssertEqual(requests.count, count == 15 ? 2 : 3, "Oversized merged evidence gets one bounded regeneration, never clipping or an unbounded retry")
            XCTAssertNil(requests[0].extraParameters["response_format"], "Exercise the compatible API's 16-citation contract")
            XCTAssertEqual(fixture.document.decisions[0].evidence.count, count)
            XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(fixture.session), fingerprint)
        }
    }

    func testIdenticalDecisionAndTaskReinstatementStayActiveAfterEarlierCancellation() async throws {
        let transport = FixtureTransport(cancellationMode: true)
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let session = self.reinstatementSession(includeLaterCancellation: false)
        let result = try await generator.generate(session: session, configuration: self.configuration())
        let releases = result.decisions.filter { $0.text == "Выпустить в пятницу." }
        XCTAssertEqual(releases.count, 2)
        XCTAssertEqual(releases.first?.superseded, true)
        XCTAssertNil(releases.last?.superseded)
        XCTAssertEqual(result.actions.count, 2)
        XCTAssertEqual(result.actions.first?.superseded, true)
        XCTAssertNil(result.actions.last?.superseded)
        XCTAssertEqual(result.actions.last?.evidence.map(\.segmentID), [session.transcriptSegments[2].id])
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    func testRepeatedLaterCancellationAlsoSupersedesReinstatedTask() async throws {
        let transport = FixtureTransport(cancellationMode: true)
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let session = self.reinstatementSession(includeLaterCancellation: true)
        let result = try await generator.generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.actions.count, 2)
        XCTAssertTrue(result.actions.allSatisfy { $0.superseded == true })
        XCTAssertEqual(Set(result.actions[0].evidence.map(\.segmentID)), Set([session.transcriptSegments[0].id, session.transcriptSegments[1].id]))
        XCTAssertEqual(Set(result.actions[1].evidence.map(\.segmentID)), Set([session.transcriptSegments[2].id, session.transcriptSegments[3].id]))
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    @MainActor
    func testControllerCancellationDrainsGenerationBeforeTheNextSummary() async throws {
        let entered = expectation(description: "Summary inference entered after model suspension")
        let drain = SummaryInferenceDrain()
        let transport = FixtureTransport()
        let controller = PichiMeetingSummaryController(generator: .init { config in
            entered.fulfill()
            await drain.wait() // Deliberately non-cooperative inference must drain before restoration.
            return try await transport.complete(config)
        })
        let session = self.session()
        let configuration = self.configuration()
        let task = Task { try await controller.generate(session: session, configuration: configuration) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        XCTAssertTrue(MeetingSummaryActivityCoordinator.shared.isSummarizing, "Inference is still draining")
        drain.release()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(MeetingSummaryActivityCoordinator.shared.isSummarizing)
    }

    func testLaterChunkAnswerResolvesQuestionWithoutRewritingIt() async throws {
        let transport = FixtureTransport(answerMode: true)
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        let session = self.questionSession()
        let result = try await generator.generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.openQuestions.count, 1)
        let question = try XCTUnwrap(result.openQuestions.first)
        XCTAssertEqual(question.text, "Когда будет готов отчёт?")
        XCTAssertEqual(question.resolved, true)
        XCTAssertNil(question.superseded, "Answering a question is distinct from cancelling a task")
        XCTAssertNil(question.owner)
        XCTAssertNil(question.deadline)
        XCTAssertEqual(Set(question.evidence.map(\.segmentID)), Set(session.transcriptSegments.map(\.id)))
        XCTAssertTrue(question.evidence.contains { $0.quote.contains("в пятницу") })
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    func testEarlierAnswerCannotResolveLaterQuestion() async throws {
        let transport = FixtureTransport(wrongChronology: true, answerMode: true)
        let generator = PichiMeetingSummaryGenerator { try await transport.complete($0) }
        var session = self.questionSession()
        session.transcriptSegments[0].start = .init(value: 120_000, timescale: 1000)
        session.transcriptSegments[1].start = .init(value: 0, timescale: 1000)
        let result = try await generator.generate(session: session, configuration: self.configuration())
        let question = try XCTUnwrap(result.openQuestions.first)
        XCTAssertNil(question.resolved, "An earlier answer cannot resolve a question asked later")
        XCTAssertEqual(question.evidence.map(\.segmentID), [session.transcriptSegments[0].id])
        let requests = await transport.requests
        XCTAssertFalse(requests.contains { ($0.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting") })
    }

    func testRepeatedQuestionOccurrencesAreNotMergedAcrossEarlierAnswer() {
        let question = PichiMeetingSummaryItem(text: "Когда будет готов отчёт?", evidence: [.init(segmentID: self.id, quote: "Когда будет готов отчёт?")])
        let repeated = PichiMeetingSummaryItem(text: question.text, evidence: [.init(segmentID: UUID(), quote: "Когда будет готов отчёт?")])
        XCTAssertEqual(PichiMeetingSummaryDocument.unique([question, repeated], preserveOccurrences: true).count, 2)
    }

    func testLiveRussianSummaryWithOllamaWhenEnabled() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PICHI_MEETING_SUMMARY_LIVE"] == "1",
                          "Opt-in local inference check. Requires an installed local model in Ollama.")
        let modelID = ProcessInfo.processInfo.environment["PICHI_MEETING_SUMMARY_LIVE_MODEL_ID"] ?? "qwen3.5:4b"
        let configuration = PichiMeetingSummaryConfiguration(providerID: "pichi-local", modelID: modelID,
                                                             baseURL: "http://127.0.0.1:11434/v1", apiKey: "", language: "ru")
        let session = self.session()
        let result = try await self.generateLiveSyntheticSummary(session: session, configuration: configuration)
        XCTAssertFalse(result.summary.isEmpty)
        XCTAssertFalse(result.decisions.isEmpty, "An explicitly stated pricing decision should be retained")
        XCTAssertTrue(result.decisions.allSatisfy { !$0.text.contains("Иван") },
                      "The collective pricing decision must not invent an individual decision maker")
        XCTAssertFalse(result.actions.isEmpty, "An explicitly assigned report should be retained")
        XCTAssertTrue(result.actions.contains { $0.owner == "Иван" })
        XCTAssertTrue(result.actions.contains { $0.deadline == "к пятнице" }, "Dates must retain their exact source wording")
        XCTAssertFalse(result.summary.contains { $0.text.contains("Иван согласовал") || $0.text.contains("Иван решил") || $0.text.contains("Иван поддержал") },
                       "The recap must not infer individual approval from an assigned task")
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
    }

    func testLiveUnansweredQuestionCannotBeResolvedByUnrelatedLaterStatusWhenEnabled() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PICHI_MEETING_SUMMARY_LIVE"] == "1",
                          "Opt-in semantic regression using synthetic speech, never a private recording.")
        let modelID = ProcessInfo.processInfo.environment["PICHI_MEETING_SUMMARY_LIVE_MODEL_ID"] ?? "qwen3.5:4b"
        let configuration = PichiMeetingSummaryConfiguration(providerID: "pichi-local", modelID: modelID,
                                                             baseURL: "http://127.0.0.1:11434/v1", apiKey: "", language: "ru")
        var session = self.session()
        session.transcriptSegments[0].text = "Оборудование установлено. Можно ли уже отправить итоговые материалы клиенту?"
        var closing = session.transcriptSegments[0]
        closing.id = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        closing.start = .init(value: 60_000, timescale: 1000)
        closing.end = .init(value: 61_000, timescale: 1000)
        closing.text = "Какие вопросы ещё остались? Нужно выяснить, можно ли вернуть платёж. Решения о возврате пока нет."
        session.transcriptSegments.append(closing)
        let fingerprint = PichiMeetingSummaryInput.fingerprint(session)
        let result = try await self.generateLiveSyntheticSummary(session: session, configuration: configuration)
        let opening = try XCTUnwrap(result.openQuestions.first { item in
            item.text.localizedCaseInsensitiveContains("отправ") && item.text.localizedCaseInsensitiveContains("материал")
                && item.evidence.contains { $0.segmentID == self.id }
        }, "Retain the explicitly unanswered opening question, not only a recap of its topic")
        XCTAssertNotEqual(opening.resolved, true, "The later refund status does not answer whether materials can be sent")
        XCTAssertTrue(result.openQuestions.contains { item in
            (item.text.localizedCaseInsensitiveContains("верн") || item.text.localizedCaseInsensitiveContains("возврат"))
                && (item.text.localizedCaseInsensitiveContains("плат") || item.text.localizedCaseInsensitiveContains("средств"))
                && item.evidence.contains { $0.segmentID == closing.id } && item.resolved != true
        }, "The closing requested check must also remain unanswered")
        XCTAssertTrue(result.decisions.isEmpty, "No agreed choice was spoken")
        XCTAssertTrue(result.actions.allSatisfy { $0.owner == nil && $0.deadline == nil },
                      "Requested work may be retained, but no owner or deadline was assigned")
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), fingerprint)
    }

    func testLiveSeparateCommitmentsKeepLiteralDeadlinesAndRelevantCitationsWhenEnabled() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PICHI_MEETING_SUMMARY_LIVE"] == "1",
                          "Opt-in semantic regression. Uses invented text and an already installed local Ollama model.")
        let modelID = environment["PICHI_MEETING_SUMMARY_LIVE_MODEL_ID"] ?? "qwen3.5:4b"
        var configuration = PichiMeetingSummaryConfiguration(providerID: "pichi-local", modelID: modelID,
            baseURL: "http://127.0.0.1:11434/v1", apiKey: "", language: "ru")
        configuration.execution = .extended
        configuration.execution.reasoningParameter = "enable_thinking"
        configuration.execution.reasoningValue = "false"
        let session = self.separateCommitmentsSession()
        let fingerprint = PichiMeetingSummaryInput.fingerprint(session)
        let result = try await self.generateLiveSyntheticSummary(session: session, configuration: configuration)
        let issues = self.separateCommitmentIssues(result, session: session)
        XCTAssertTrue(issues.isEmpty, issues.joined(separator: "\n"))
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), fingerprint)
    }

    func testLiveConditionalProposalAbilityQuestionAndPredictionStayUnacceptedWhenEnabled() async throws {
        try await self.checkLiveMatrix(.unaccepted)
    }

    func testLiveTrueCancellationRetainsEveryOriginalDecisionAndTaskAsHistoryWhenEnabled() async throws {
        try await self.checkLiveMatrix(.cancelled)
    }

    func testLivePronominalAcceptanceAndCompletionPreserveOriginalTaskAcrossChunksWhenEnabled() async throws {
        // Two distinct predefined inputs, not a retry: first prove acceptance,
        // then check the same request followed by acceptance and completion.
        try await self.checkLiveMatrix(.accepted)
        try await self.checkLiveMatrix(.completed)
    }

    func testLiveExplicitAnswerResolvesOnlyItsMatchingQuestionAndRemainsAvailableWhenEnabled() async throws {
        try await self.checkLiveMatrix(.answered)
    }

    private func checkLiveMatrix(_ fixture: LiveMatrixFixture) async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["PICHI_MEETING_SUMMARY_LIVE"] == "1",
                          "Opt-in semantic regression using public synthetic text and an installed local model.")
        var configuration = PichiMeetingSummaryConfiguration(providerID: "pichi-local",
            modelID: environment["PICHI_MEETING_SUMMARY_LIVE_MODEL_ID"] ?? "qwen3.5:4b",
            baseURL: "http://127.0.0.1:11434/v1", apiKey: "", language: "ru")
        configuration.execution = .extended
        configuration.execution.reasoningParameter = "enable_thinking"
        configuration.execution.reasoningValue = "false"
        let session = self.liveMatrixSession(fixture)
        if fixture != .unaccepted {
            XCTAssertGreaterThanOrEqual(PichiMeetingSummaryInput.chunks(PichiMeetingSummaryInput.turns(for: session)).count, 2)
        }
        let fingerprint = PichiMeetingSummaryInput.fingerprint(session)
        let result = try await self.generateLiveSyntheticSummary(session: session, configuration: configuration)
        let issues = self.liveMatrixIssues(result, fixture: fixture, session: session)
        XCTAssertTrue(issues.isEmpty, issues.joined(separator: "\n"))
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), fingerprint)
    }

    func testLiveMatrixOraclesAcceptParaphrasesAndRejectWrongStateAttributionAndSource() throws {
        for fixture in LiveMatrixFixture.allCases {
            let session = self.liveMatrixSession(fixture)
            if fixture != .unaccepted {
                let chunks = PichiMeetingSummaryInput.chunks(PichiMeetingSummaryInput.turns(for: session))
                XCTAssertEqual(chunks.count, 2)
                XCTAssertEqual(Set(chunks[0].map(\.id)), Set([session.transcriptSegments[0].id]))
                XCTAssertEqual(Set(chunks[1].map(\.id)), Set(session.transcriptSegments.dropFirst().map(\.id)))
            }
            let expected = self.liveMatrixDocument(fixture, session: session)
            XCTAssertNoThrow(try expected.validated(against: PichiMeetingSummaryInput.turns(for: session)))
            XCTAssertTrue(self.liveMatrixIssues(expected, fixture: fixture, session: session).isEmpty)
            var faults: [PichiMeetingSummaryDocument] = []
            var changed = expected
            switch fixture {
            case .unaccepted:
                changed.actions[0].status = .agreed; faults.append(changed)
                changed = expected; changed.actions[0].owner = "Иван"; faults.append(changed)
                changed = expected; changed.actions[0].deadline = "завтра"; faults.append(changed)
                changed = expected; changed.actions[0].evidence = expected.openQuestions[0].evidence; faults.append(changed)
                changed = expected; changed.openQuestions = []; faults.append(changed)
            case .cancelled:
                changed.actions[0].superseded = nil; faults.append(changed)
                changed = expected; changed.actions[0].status = .agreed; faults.append(changed)
                changed = expected; changed.actions[0].deadline = "пятницу"; faults.append(changed)
                changed = expected; changed.decisions[0].superseded = nil; faults.append(changed)
                changed = expected; changed.actions[0].evidence.removeLast(); faults.append(changed)
                changed = expected; changed.actions.append(self.liveMatrixItem(session, text: "Подготовить выпуск.", indexes: [0]))
                changed.actions[1].title = "Подготовить выпуск"; changed.actions[1].status = .requested
                changed.actions[1].urgency = .unspecified; faults.append(changed)
            case .accepted:
                changed.actions[0].status = .requested; faults.append(changed)
                changed = expected; changed.actions[0].superseded = true; faults.append(changed)
                changed = expected; changed.actions[0].deadline = nil; faults.append(changed)
                changed = expected; changed.actions[0].evidence.removeLast(); faults.append(changed)
                changed = expected; changed.actions.append(expected.actions[0]); faults.append(changed)
            case .completed:
                let starts = session.transcriptSegments.map { $0.start.seconds }
                XCTAssertEqual(starts, starts.sorted()); XCTAssertEqual(Set(starts).count, 3)
                changed.actions[0].status = .agreed; faults.append(changed)
                changed = expected; changed.actions[0].owner = nil; faults.append(changed)
                changed = expected; changed.actions[0].deadline = nil; faults.append(changed)
                changed = expected; changed.actions[0].evidence.removeLast(); faults.append(changed)
                changed = expected; changed.changes = nil; faults.append(changed)
                changed = expected; changed.actions = []; faults.append(changed)
            case .answered:
                changed.openQuestions[1].resolved = true; faults.append(changed)
                changed = expected; changed.openQuestions[0].resolved = nil; faults.append(changed)
                changed = expected; changed.openQuestions[0].evidence.removeLast(); faults.append(changed)
                changed = expected; changed.answers = nil; faults.append(changed)
                changed = expected; changed.answers?[0].evidence = expected.openQuestions[1].evidence; faults.append(changed)
                changed = expected; changed.openQuestions[1].evidence = expected.openQuestions[0].evidence; faults.append(changed)
            }
            for fault in faults {
                XCTAssertFalse(self.liveMatrixIssues(fault, fixture: fixture, session: session).isEmpty,
                               "\(fixture) must reject the changed typed state or evidence, independently of prose.")
            }
        }
    }

    private enum LiveMatrixFixture: CaseIterable { case unaccepted, cancelled, accepted, completed, answered }

    private func liveMatrixSession(_ fixture: LiveMatrixFixture) -> MeetingSession {
        if fixture == .accepted || fixture == .completed {
            // Reuse the established request fixture's neutral padding. It forces
            // actual production chunking, rather than mocking a part boundary.
            var session = self.acceptanceSession()
            session.transcriptSegments[1].text = "Согласен, сделаю это."
            session.transcriptSegments[1].end = .init(value: 61_000, timescale: 1000)
            if fixture == .completed {
                var completion = session.transcriptSegments[1]
                completion.id = UUID()
                completion.start = .init(value: 120_000, timescale: 1000)
                completion.end = .init(value: 121_000, timescale: 1000)
                completion.text = "Это сделано: отчёт готов."
                session.transcriptSegments.append(completion)
            }
            return session
        }
        let texts: [String]
        switch fixture {
        case .unaccepted:
            texts = ["Если согласуют бюджет, предлагаю обновить дизайн.",
                     "Сможет ли Иван подключиться к видеозвонку?",
                     "Вероятно, Мария завтра доставит материалы, но мы ей ничего не поручали."]
        case .cancelled:
            // Public russian-v1 cancellation speech with neutral padding to
            // place the original work before a genuinely later extraction part.
            texts = ["Решили выпустить релиз в пятницу. Иван подготовит релиз в пятницу. " + String(repeating: "Детали. ", count: 965),
                     "Отменяем выпуск релиза. Иван, подготовка релиза тоже отменена. Новую дату не назначаем."]
        case .answered:
            // Public explicit-answer speech, a separate question, and neutral
            // padding so only a later answer can resolve the original question.
            texts = ["Можно ли отправить итоговые материалы клиенту? " + String(repeating: "Детали. ", count: 965),
                     "Можно ли вернуть платёж? Решения о возврате пока нет.",
                     "Да, итоговые материалы можно отправить клиенту: согласование получено."]
        case .accepted, .completed: preconditionFailure("Handled above")
        }
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = texts.enumerated().map { index, text in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 60_000), timescale: 1000)
            segment.end = .init(value: Int64(index * 60_000 + 1_000), timescale: 1000)
            segment.text = text
            return segment
        }
        return session
    }

    private func liveMatrixItem(_ session: MeetingSession, text: String, indexes: [Int]) -> PichiMeetingSummaryItem {
        .init(text: text, evidence: indexes.map {
            .init(segmentID: session.transcriptSegments[$0].id, quote: String(session.transcriptSegments[$0].text.prefix(200)))
        })
    }

    private func liveMatrixDocument(_ fixture: LiveMatrixFixture, session: MeetingSession) -> PichiMeetingSummaryDocument {
        func item(_ text: String, _ indexes: [Int]) -> PichiMeetingSummaryItem {
            self.liveMatrixItem(session, text: text, indexes: indexes)
        }
        var document = PichiMeetingSummaryDocument(summary: [item("Обсудили отдельные вопросы.", [0])],
                                                   decisions: [], actions: [], openQuestions: [])
        switch fixture {
        case .unaccepted:
            document.actions = [item("Обновление дизайна предложено только при согласовании бюджета.", [0])]
            document.actions[0].title = "Обновить дизайн"; document.actions[0].status = .proposed
            document.actions[0].urgency = .unspecified
            document.openQuestions = [item("Неизвестно, сможет ли Иван участвовать в звонке.", [1])]
            document.summary.append(item("Ожидается доставка Марией, без поручения.", [2]))
        case .cancelled:
            document.decisions = [item("Пятничный выпуск был согласован, затем отменён.", [0, 1])]
            document.decisions[0].superseded = true
            document.actions = [item("Подготовить выпуск.", [0, 1])]
            document.actions[0].title = "Подготовить выпуск"; document.actions[0].status = .cancelled
            document.actions[0].superseded = true; document.actions[0].urgency = .unspecified
            document.actions[0].owner = "Иван"; document.actions[0].deadline = "в пятницу"
        case .accepted, .completed:
            document.actions = [item("Подготовить отчёт.", fixture == .accepted ? [0, 1] : [0, 2])]
            document.actions[0].title = "Подготовить отчёт"
            document.actions[0].status = fixture == .accepted ? .agreed : .completed
            document.actions[0].superseded = fixture == .accepted ? nil : true
            document.actions[0].urgency = .unspecified
            document.actions[0].owner = "Иван"; document.actions[0].deadline = "к пятнице"
            if fixture == .completed { document.changes = [item("Участник явно принял порученную задачу.", [1])] }
        case .answered:
            document.openQuestions = [item("Разрешена ли передача итоговых материалов?", [0, 2]),
                                      item("Возможен ли возврат платежа?", [1])]
            document.openQuestions[0].resolved = true
            document.answers = [item("Согласование получено, материалы разрешено отправить.", [2])]
        }
        return document
    }

    /// These fixture-specific oracles inspect typed relationships and exact source
    /// identity, not model wording. They never enter a production/model prompt.
    private func liveMatrixIssues(_ document: PichiMeetingSummaryDocument, fixture: LiveMatrixFixture,
                                  session: MeetingSession) -> [String] {
        var issues: [String] = []
        func check(_ condition: Bool, _ message: String) { if !condition { issues.append(message) } }
        func ids(_ item: PichiMeetingSummaryItem) -> Set<UUID> { Set(item.evidence.map(\.segmentID)) }
        let sourceIDs = session.transcriptSegments.map(\.id)
        check((try? document.validated(against: PichiMeetingSummaryInput.turns(for: session))) != nil,
              "All quotes and attribution must pass the unchanged canonical validator")
        switch fixture {
        case .unaccepted:
            check(document.decisions.isEmpty, "No proposal, ability question or prediction is an agreed decision")
            check(document.actions.count == 1 && document.actions.allSatisfy {
                ids($0) == Set([sourceIDs[0]]) && $0.status == .proposed && $0.owner == nil
                    && $0.deadline == nil && $0.urgency == .unspecified && $0.superseded != true
            }, "Retain only the conditional proposal, without acceptance or invented assignment")
            check(document.openQuestions.count == 1 && document.openQuestions.allSatisfy {
                ids($0) == Set([sourceIDs[1]]) && $0.resolved != true
            }, "The independent ability question remains unanswered")
            check(document.summary.contains { ids($0) == Set([sourceIDs[2]]) }, "Keep the prediction as a report, not a commitment")
        case .cancelled, .accepted, .completed:
            let original = document.actions.filter { ids($0).contains(sourceIDs[0]) }
            let required = Set(sourceIDs)
            let status: PichiMeetingSummaryActionStatus = fixture == .cancelled ? .cancelled : fixture == .accepted ? .agreed : .completed
            let witnesses = fixture == .completed ? Set([sourceIDs[0], sourceIDs[2]]) : required
            check(!original.isEmpty && original.allSatisfy {
                $0.status == status && ($0.superseded == true) == (fixture != .accepted) && $0.owner == "Иван"
                    && $0.deadline == (fixture == .cancelled ? "в пятницу" : "к пятнице")
                    && $0.urgency == .unspecified && ids($0).isSuperset(of: witnesses) && ids($0).isSubset(of: required)
            }, "Every original task retains literal owner/deadline, correct state and original/later witnesses")
            check(document.actions.allSatisfy { $0.status == status && ids($0).isSubset(of: required) },
                  "No inconsistent duplicate or unrelated replacement task survives the state update")
            if fixture == .accepted {
                check(document.actions.count == 1, "Acceptance keeps one current task rather than duplicating assigned work")
            } else if fixture == .completed {
                check(document.allItems.contains { ids($0).contains(sourceIDs[1]) },
                      "Preserve acceptance evidence separately or with the original task; never drop its history")
            }
            if fixture == .cancelled {
                let decisions = document.decisions.filter { ids($0).contains(sourceIDs[0]) }
                check(!decisions.isEmpty && decisions.allSatisfy { $0.superseded == true && ids($0) == required },
                      "Every original release decision is historical and cites its cancellation")
            }
        case .answered:
            let answered = document.openQuestions.filter { ids($0).contains(sourceIDs[0]) }
            let independent = document.openQuestions.filter { ids($0).contains(sourceIDs[1]) }
            check(answered.count == 1 && answered.allSatisfy { $0.resolved == true && ids($0) == Set([sourceIDs[0], sourceIDs[2]]) },
                  "Only the matching question resolves with both original and later evidence")
            check(independent.count == 1 && independent.allSatisfy { $0.resolved != true && ids($0) == Set([sourceIDs[1]]) },
                  "The unrelated refund question remains open with its own evidence")
            check(document.openQuestions.count == 2 && document.actions.isEmpty, "Retain both questions without inventing assigned work")
            check((document.answers ?? []).contains { ids($0).contains(sourceIDs[2]) && ids($0).isSubset(of: Set([sourceIDs[0], sourceIDs[2]])) },
                  "Preserve the explicit matching answer in the existing answers section")
        }
        return issues
    }

    // Only public synthetic opt-in fixtures use this trace helper. Never
    // attach a saved session's speech or dump API credentials/provider options.
    private func generateLiveSyntheticSummary(session: MeetingSession, configuration: PichiMeetingSummaryConfiguration) async throws -> PichiMeetingSummaryDocument {
        let trace = LiveSyntheticSummaryTrace()
        let generator = PichiMeetingSummaryGenerator(
            complete: { try await trace.complete($0) },
            prepare: { try await PichiMeetingSummaryTransport.snapshot($0) },
            resolveArtifact: { try await PichiMeetingSummaryTransport.artifactID($0) }
        )
        do {
            let generation = try await generator.generateWithProvenance(session: session, configuration: configuration)
            let result = generation.document
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let document = String(decoding: try encoder.encode(result), as: UTF8.self)
            let provenance = "ENDPOINT: \(generation.configuration.baseURL)\n"
                + "EXECUTION: \(generation.configuration.execution.identity)\n"
                + "ARTIFACT ID: \(generation.configuration.modelArtifactID ?? "unavailable")\n"
                + "INFERENCE ALIAS: \(generation.configuration.inferenceModelID ?? generation.configuration.modelID)\n"
                + "INPUT FINGERPRINT: \(PichiMeetingSummaryInput.fingerprint(session))\n"
            self.attachLiveSyntheticSummaryTrace(provenance + (await trace.report()) + "\nFINAL DOCUMENT:\n" + document,
                                                 modelID: configuration.modelID)
            return result
        } catch {
            self.attachLiveSyntheticSummaryTrace(await trace.report() + "\nERROR:\n" + error.localizedDescription, modelID: configuration.modelID)
            throw error
        }
    }

    private func attachLiveSyntheticSummaryTrace(_ report: String, modelID: String) {
        let attachment = XCTAttachment(string: "SELECTED MODEL: \(modelID)\n" + report)
        attachment.name = "Synthetic meeting summary stages"
        attachment.lifetime = .keepAlways
        self.add(attachment)
    }

    private actor LiveSyntheticSummaryTrace {
        private var entries: [String] = []

        func complete(_ config: LLMClient.Config) async throws -> String {
            let stage = (config.messages.first?["content"] as? String ?? "").split(separator: "\n").first.map(String.init) ?? ""
            let input = config.messages.last?["content"] as? String ?? ""
            let response = try await PichiMeetingSummaryTransport.complete(config)
            self.entries.append("STAGE: \(stage)\nINFERENCE MODEL: \(config.model)\nSYNTHETIC INPUT:\n\(input)\nRAW OUTPUT:\n\(response)")
            return response
        }

        func report() -> String { self.entries.joined(separator: "\n\n") }
    }

    func testLiveSavedSessionSummaryWhenExplicitlyEnabled() async throws {
        let path = ProcessInfo.processInfo.environment["PICHI_MEETING_SUMMARY_LIVE_SESSION_PATH"] ?? ""
        try XCTSkipIf(path.isEmpty, "Opt-in local verification of an explicitly authorized private saved session.")
        let modelID = ProcessInfo.processInfo.environment["PICHI_MEETING_SUMMARY_LIVE_MODEL_ID"] ?? "qwen3.5:4b"
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = MeetingSessionDateCodec.decodingStrategy
        let session = try decoder.decode(MeetingSession.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let fingerprint = PichiMeetingSummaryInput.fingerprint(session)
        let result = try await PichiMeetingSummaryGenerator().generate(session: session, configuration: .init(
            providerID: "pichi-local", modelID: modelID, baseURL: "http://127.0.0.1:11434/v1", apiKey: "", language: "ru"
        ))
        XCTAssertFalse(result.summary.isEmpty)
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), fingerprint)
    }

    func testCompatibleProviderIncompleteResponseIsRejectedBeforeGroundedParsing() throws {
        let complete = LLMClient.Response(thinking: nil, content: "Synthetic summary", toolCalls: [])
        XCTAssertEqual(try PichiMeetingSummaryTransport.content(from: complete), "Synthetic summary")
        var partial = complete
        partial.isIncomplete = true
        XCTAssertThrowsError(try PichiMeetingSummaryTransport.content(from: partial)) {
            guard case PichiMeetingSummaryError.invalidOutput = $0 else { return XCTFail("Unexpected error") }
        }
    }

    func testNativeOutputLimitClassificationExcludesIncompleteAndEmptyResponses() throws {
        func response(done: Bool, reason: String?, content: String) throws -> Data {
            var fields: [String: Any] = ["done": done, "message": ["content": content]]
            if let reason { fields["done_reason"] = reason }
            return try JSONSerialization.data(withJSONObject: fields)
        }
        for content in ["", "partial"] {
            XCTAssertThrowsError(try PichiMeetingSummaryTransport.ollamaContent(response(done: true, reason: "length", content: content))) {
                guard case PichiMeetingSummaryError.outputLimit = $0 else { return XCTFail("Only explicit length must classify as output-limit") }
            }
        }
        for (done, reason, content) in [(false, "length", "partial"), (true, "stop", ""), (false, "stop", "partial")] {
            XCTAssertThrowsError(try PichiMeetingSummaryTransport.ollamaContent(response(done: done, reason: reason, content: content))) {
                guard case LLMError.invalidResponse = $0 else { return XCTFail("Incomplete or empty output is not a budget exhaustion") }
            }
        }
        XCTAssertEqual(try PichiMeetingSummaryTransport.ollamaContent(response(done: true, reason: nil, content: "{}")), "{}")
    }

    func testOutputLimitRecoveryVisitsEverySourceInChronologicalOrderAndKeepsConfiguration() async throws {
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = (0..<12).map { index in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 1000), timescale: 1000)
            // Twelve intact sources still require multiple extraction recoveries.
            // Their four 400-character recap witnesses also fit the same 1800-
            // character input cap; no different citation or raised cap is needed.
            segment.text = "Пункт \(index). " + String(repeating: "Русская речь с Ё и ё. ", count: 20)
            return segment
        }
        let transport = OutputBudgetTransport(maximumSourceCharacters: 1800, originalTurns: PichiMeetingSummaryInput.turns(for: session))
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        let successful = await transport.successfulExtractionSources
        let sources = PichiMeetingSummaryInput.turns(for: session)
        for source in sources {
            let excerpts = successful.filter { $0.id == source.id }
            XCTAssertEqual(PichiMeetingSummaryInput.normalized(excerpts.map(\.text).joined(separator: " ")),
                           PichiMeetingSummaryInput.normalized(source.text))
            XCTAssertTrue(excerpts.allSatisfy { $0.seconds == source.seconds && $0.speaker == source.speaker })
        }
        XCTAssertEqual(successful.map(\.seconds), successful.map(\.seconds).sorted())
        let truncations = await transport.truncations
        XCTAssertGreaterThan(truncations, 1, "Exercise multiple extraction retries")
        let requests = await transport.requests
        XCTAssertTrue(requests.allSatisfy { $0.model == "fixture-model" && $0.baseURL == self.configuration().baseURL })
        for request in requests {
            let native = try PichiMeetingSummaryTransport.ollamaRequest(request)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(native.httpBody)) as? [String: Any])
            XCTAssertEqual((body["options"] as? [String: Int])?["num_ctx"], 8192)
            XCTAssertEqual((body["options"] as? [String: Int])?["num_predict"], 3000)
        }
        XCTAssertNoThrow(try result.validated(against: sources))
    }

    func testRecoveryCannotSeparateCommitmentAndCancellationWithinOneSourceOrTiedTime() async throws {
        let text = "Решили выпустить релиз. " + String(repeating: "Подробности. ", count: 90) + " Отменяем выпуск релиза."
        for tiedTurns in [false, true] {
            var session = self.session()
            session.transcriptSegments[0].text = text
            if tiedTurns {
                var second = session.transcriptSegments[0]
                second.id = UUID()
                second.text = "Отменяем выпуск релиза. " + String(repeating: "Другие подробности. ", count: 70)
                session.transcriptSegments.append(second) // Different ID, same original time.
            }
            let transport = OutputBudgetTransport(maximumSourceCharacters: 0, originalTurns: PichiMeetingSummaryInput.turns(for: session))
            do {
                _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                    .generate(session: session, configuration: self.configuration())
                XCTFail("Unsafe source partition must stay rejected")
            } catch { guard case PichiMeetingSummaryError.outputLimit = error else { return XCTFail("Expected typed exhaustion") } }
            let count = await transport.requests.count
            XCTAssertEqual(count, 1, "An atomic source or tied-time group must not create children")
        }
    }

    func testRecoveryKeepsTiedTimeAndRepeatedIDGroupsOnOneSideOfEveryCut() throws {
        let repeated = UUID()
        let turns: [PichiMeetingSummaryTurn] = [
            .init(id: UUID(), seconds: 0, speaker: "Иван", text: String(repeating: "А", count: 800)),
            .init(id: repeated, seconds: 1, speaker: "Иван", text: String(repeating: "Б", count: 800)),
            .init(id: UUID(), seconds: 1, speaker: "Иван", text: String(repeating: "В", count: 800)),
            .init(id: repeated, seconds: 2, speaker: "Иван", text: String(repeating: "Г", count: 800)),
        ]
        let parts = try XCTUnwrap(PichiMeetingSummaryInput.recoveryParts(turns))
        XCTAssertEqual(parts.flatMap { $0 }, turns)
        XCTAssertEqual(parts.map(\.count), [1, 3], "Only the boundary before the entire tied-time/repeated-ID group is safe")
        XCTAssertNil(PichiMeetingSummaryInput.recoveryParts(Array(turns.dropFirst())))
    }

    func testTwoDistinctChronologicalSourcesRecoverWithoutNewTurnFragments() async throws {
        var session = self.session()
        session.transcriptSegments[0].text = String(repeating: "Первый пункт. ", count: 110)
        var second = session.transcriptSegments[0]
        second.id = UUID()
        second.start = .init(value: 1000, timescale: 1000)
        second.text = String(repeating: "Второй пункт. ", count: 110)
        session.transcriptSegments.append(second)
        let transport = OutputBudgetTransport(maximumSourceCharacters: 2000, originalTurns: PichiMeetingSummaryInput.turns(for: session))
        _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        let visited = await transport.successfulExtractionSources
        for turn in PichiMeetingSummaryInput.turns(for: session) {
            XCTAssertEqual(PichiMeetingSummaryInput.normalized(visited.filter { $0.id == turn.id }.map(\.text).joined(separator: " ")),
                           PichiMeetingSummaryInput.normalized(turn.text))
        }
        let requests = await transport.requests
        let extractionInputs = try requests.compactMap { config -> [String: Any]? in
            let input = try XCTUnwrap(config.messages.last?["content"] as? String)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            return fields["context"] != nil ? fields : nil
        }
        XCTAssertEqual(extractionInputs.count, 3, "One exhausted parent followed by two chronological intact children")
    }

    func testRecapOutputLimitFailsClosedInsteadOfIsolatingEarlierCommitmentFromCancellation() async throws {
        // The two original extraction documents are independently valid. A recap
        // must see both together; splitting would repeat a stale earlier commitment.
        let source = self.cancellationSession()
        let transport = FixtureTransport(cancellationMode: true)
        let calls = OutputBudgetTransport(maximumSourceCharacters: Int.max, originalTurns: PichiMeetingSummaryInput.turns(for: source))
        let generator = PichiMeetingSummaryGenerator { config in
            let input = config.messages.last?["content"] as? String ?? ""
            let fields = try JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any]
            if fields?["recap"] != nil {
                _ = try await calls.complete(config)
                throw PichiMeetingSummaryError.outputLimit
            }
            return try await transport.complete(config)
        }
        do {
            _ = try await generator.generate(session: source, configuration: self.configuration())
            XCTFail("A recap cannot split away the later correction")
        } catch { guard case PichiMeetingSummaryError.outputLimit = error else { return XCTFail("Expected typed reduction rejection") } }
        let reductionRequests = await calls.requests.count
        XCTAssertEqual(reductionRequests, 1, "No independent child recaps can be published after combined reduction exhaustion")
    }

    func testOutputLimitRecoveryStopsAtFloorAndDepth() async throws {
        for count in [10, 20000] {
            var session = self.session()
            session.transcriptSegments[0].text = String(repeating: "Ж", count: count)
            let transport = OutputBudgetTransport(maximumSourceCharacters: 0, originalTurns: PichiMeetingSummaryInput.turns(for: session))
            do {
                _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                    .generate(session: session, configuration: self.configuration())
                XCTFail("A model that always exhausts output must remain rejected")
            } catch { guard case PichiMeetingSummaryError.outputLimit = error else { return XCTFail("Expected typed exhaustion") } }
            let count = await transport.requests.count
            XCTAssertLessThanOrEqual(count, 4)
        }
    }

    func testRecoveryDepthRemainsBoundedAcrossManyDistinctSources() async throws {
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = (0..<16).map { index in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 1000), timescale: 1000)
            segment.text = String(repeating: "Ж", count: 300)
            return segment
        }
        let transport = OutputBudgetTransport(maximumSourceCharacters: 0, originalTurns: PichiMeetingSummaryInput.turns(for: session))
        do {
            _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: session, configuration: self.configuration())
            XCTFail("Repeated subdivision remains bounded")
        } catch { guard case PichiMeetingSummaryError.outputLimit = error else { return XCTFail("Expected typed exhaustion") } }
        let count = await transport.requests.count
        XCTAssertEqual(count, 4, "Only the original request and three subdivision levels may run before rejection")
    }

    func testOutputLimitOnValidationRegenerationDoesNotSplitRejectedEvidence() async throws {
        let session = self.session()
        let transport = OutputBudgetTransport(maximumSourceCharacters: 0, originalTurns: PichiMeetingSummaryInput.turns(for: session), invalidFirst: true)
        do {
            _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: session, configuration: self.configuration())
            XCTFail("Regeneration exhaustion must reject rather than hide an evidence/schema rejection")
        } catch { guard case PichiMeetingSummaryError.outputLimit = error else { return XCTFail("Expected typed exhaustion") } }
        let count = await transport.requests.count
        XCTAssertEqual(count, 2)
    }

    func testAllCompletionStagesShareTheAttemptRequestBudget() async throws {
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = (0..<129).map { index in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 1000), timescale: 1000)
            segment.text = String(repeating: "Ж", count: 7000)
            return segment
        }
        let transport = OutputBudgetTransport(maximumSourceCharacters: Int.max, originalTurns: PichiMeetingSummaryInput.turns(for: session), invalidFirst: true, alternateInvalid: true)
        do {
            _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: session, configuration: self.configuration())
            XCTFail("Repairs must also consume the 256-call operation budget")
        } catch { guard case PichiMeetingSummaryError.tooManyChunks = error else { return XCTFail("Expected operation budget rejection") } }
        let count = await transport.recordedRequests.count
        let extractionCount = await transport.requests.count
        XCTAssertEqual(count, 256, "Map, structural repair and support review share the same global admission budget")
        XCTAssertLessThan(extractionCount, count, "Support reviews must consume budget rather than bypass admission")
    }

    @MainActor
    func testOutputLimitCancellationJoinsInferenceAndStartsNoChildren() async throws {
        let entered = expectation(description: "Budget-limited inference entered")
        let drain = SummaryInferenceDrain()
        var session = self.session()
        session.transcriptSegments[0].text = String(repeating: "Русская речь. ", count: 500)
        let transport = OutputBudgetTransport(maximumSourceCharacters: 0, originalTurns: PichiMeetingSummaryInput.turns(for: session))
        let controller = PichiMeetingSummaryController(generator: .init { config in
            entered.fulfill()
            await drain.wait()
            return try await transport.complete(config)
        })
        let task = Task { try await controller.generate(session: session, configuration: self.configuration()) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        XCTAssertTrue(MeetingSummaryActivityCoordinator.shared.isSummarizing, "Inference is still draining")
        drain.release()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(MeetingSummaryActivityCoordinator.shared.isSummarizing)
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
        XCTAssertNil(controller.document, "Rejected recovery must never publish a partial document")
    }

    @MainActor
    func testExhaustedRecoveryRetainsThePriorSavedSummaryAndRestoresResources() async throws {
        // The controller owns publication/storage. A unique synthetic session exercises
        // its existing shared-store contract without replacing any personal recording.
        let session = self.session()
        let configuration = self.configuration()
        let store = MeetingSessionStore.shared
        try await store.create(session)
        do {
            let existingDirectory = try await store.existingSessionDirectory(for: session.id)
            let directory = try XCTUnwrap(existingDirectory)
            let artifactURL = directory.appendingPathComponent("pichi-meeting-summary.json")
            let prior = self.document()
            let bytes = try JSONEncoder().encode(PichiMeetingSummaryArtifact(version: 6,
                transcriptHash: PichiMeetingSummaryInput.fingerprint(session), configurationIdentity: configuration.cacheIdentity,
                generatedAt: Date(), document: prior, baseConfigurationIdentity: configuration.baseCacheIdentity))
            try bytes.write(to: artifactURL, options: .atomic)
            let transport = OutputBudgetTransport(maximumSourceCharacters: 0, originalTurns: PichiMeetingSummaryInput.turns(for: session))
            let controller = PichiMeetingSummaryController(generator: .init { try await transport.complete($0) })
            await controller.refresh(session: session, configuration: configuration)
            XCTAssertEqual(controller.document, prior)
            controller.summarize(session: session, configuration: configuration)
            for _ in 0..<100 {
                if !controller.generating { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertFalse(controller.generating, "Exhausted operation must settle within the bounded fixture wait")
            XCTAssertNotNil(controller.error)
            XCTAssertEqual(controller.document, prior)
            XCTAssertEqual(try Data(contentsOf: artifactURL), bytes)
            XCTAssertFalse(MeetingSummaryActivityCoordinator.shared.isSummarizing)
        } catch {
            try await store.delete(id: session.id)
            throw error
        }
        try await store.delete(id: session.id)
    }

    func testRecapOnlySchemaForcesEmptyLedgersAndLeavesExtractionSchemaUnchanged() throws {
        let regular = PichiMeetingSummaryTransport.schema(sourceIndexes: [0, 1])
        let explicitRegular = PichiMeetingSummaryTransport.schema(sourceIndexes: [0, 1], recapOnly: false)
        XCTAssertEqual(try Self.wireJSON(regular), try Self.wireJSON(explicitRegular))
        let recap = PichiMeetingSummaryTransport.schema(sourceIndexes: [0, 1], recapOnly: true)
        let fields = try XCTUnwrap(recap["properties"] as? [String: Any])
        let summary = try XCTUnwrap(fields["summary"] as? [String: Any])
        XCTAssertEqual(summary["minItems"] as? Int, 1)
        XCTAssertEqual(summary["maxItems"] as? Int, 8)
        var restoredFields = fields
        for key in ["decisions", "actions", "openQuestions", "changes", "answers"] {
            var array = try XCTUnwrap(fields[key] as? [String: Any])
            XCTAssertEqual(array["maxItems"] as? Int, 0, "Recap schema cannot permit fresh ledger items")
            XCTAssertEqual(array["minItems"] as? Int, 0)
            array["maxItems"] = 30
            restoredFields[key] = array
        }
        var restored = recap
        restored["properties"] = restoredFields
        XCTAssertEqual(try Self.wireJSON(restored), try Self.wireJSON(regular),
                       "Only unused-array cardinality changes; all extraction item/evidence types and fields stay identical")
    }

    func testRecapOnlyDecoderRejectsUnusedKindsBeforeInventedOwnerAndKeepsEvidenceChecks() throws {
        let original = self.document()
        var recap = original
        recap.decisions = []; recap.actions = []; recap.openQuestions = []; recap.changes = []; recap.answers = []
        XCTAssertNoThrow(try PichiMeetingSummaryDocument.decode(self.json(recap), turns: self.turns, recapOnly: true))
        for key in ["decisions", "actions", "openQuestions", "changes", "answers"] {
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(self.json(recap).utf8)) as? [String: Any])
            fields[key] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(key == "actions" ? original.actions : original.summary))
            XCTAssertThrowsError(try PichiMeetingSummaryDocument.decode(Self.wireJSON(fields), turns: self.turns, recapOnly: true)) {
                guard case PichiMeetingSummaryError.invalidOutput = $0 else { return XCTFail("Unused stage data must be rejected as a whole document") }
            }
        }
        var invented = original
        invented.actions[0].owner = "Неподтверждённый исполнитель"
        XCTAssertThrowsError(try PichiMeetingSummaryDocument.decode(self.json(invented), turns: self.turns, recapOnly: true)) {
            guard case PichiMeetingSummaryError.invalidOutput = $0 else { return XCTFail("Reject the forbidden action before general owner validation") }
        }
        XCTAssertThrowsError(try PichiMeetingSummaryDocument.decode(self.json(invented), turns: self.turns)) {
            XCTAssertEqual($0 as? PichiMeetingSummaryValidationIssue, .unsupportedOwner, "Normal extraction retains its original validation")
        }
        var long = recap
        long.summary = Array(repeating: recap.summary[0], count: 9)
        XCTAssertThrowsError(try PichiMeetingSummaryDocument.decode(self.json(long), turns: self.turns, recapOnly: true))
        var invalidSource = recap
        invalidSource.summary[0].evidence = [.init(segmentID: UUID(), quote: self.turns[0].text)]
        XCTAssertThrowsError(try PichiMeetingSummaryDocument.decode(self.json(invalidSource), turns: self.turns, recapOnly: true)) {
            XCTAssertEqual($0 as? PichiMeetingSummaryValidationIssue, .unknownSource)
        }
    }

    func testRecapStageRegeneratesOnceAndPreservesValidatedTaskDecisionAndQuestionLedgers() async throws {
        let session = self.recapStageSession()
        let clean = RecapStageTransport(invalidRecaps: 0)
        let expected = try await PichiMeetingSummaryGenerator { try await clean.complete($0) }
            .generate(session: session, configuration: self.configuration())
        let transport = RecapStageTransport(invalidRecaps: 1)
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.decisions.count, 2)
        XCTAssertEqual(result.actions.count, 2)
        XCTAssertEqual(result.openQuestions.count, 2)
        XCTAssertEqual(result.decisions, expected.decisions)
        XCTAssertEqual(result.actions, expected.actions)
        XCTAssertEqual(result.openQuestions, expected.openQuestions)
        XCTAssertEqual(result.summary, expected.summary)
        let requests = await transport.recapRequests
        XCTAssertEqual(requests.count, 2, "One invalid recap stage result permits exactly one bounded regeneration")
        XCTAssertEqual(requests[0].messages.last?["content"] as? String, requests[1].messages.last?["content"] as? String)
        XCTAssertEqual(requests[0].model, requests[1].model)
        XCTAssertEqual(requests[0].maxTokens, requests[1].maxTokens)
        let feedback = try XCTUnwrap(requests[1].messages.first?["content"] as? String)
        XCTAssertTrue(feedback.contains("This is recap reduction"))
        XCTAssertTrue(feedback.contains("EMPTY decisions, actions, openQuestions, changes and answers"))
        for request in requests {
            let format = try XCTUnwrap(request.extraParameters["response_format"] as? [String: Any])
            let fields = try XCTUnwrap(((format["json_schema"] as? [String: Any])?["schema"] as? [String: Any])?["properties"] as? [String: Any])
            XCTAssertEqual((fields["actions"] as? [String: Any])?["maxItems"] as? Int, 0)
        }
    }

    @MainActor
    func testTwoInvalidRecapStageResultsPublishNothingAndRestoreResources() async throws {
        let transport = RecapStageTransport(invalidRecaps: 2)
        let controller = PichiMeetingSummaryController(generator: .init { try await transport.complete($0) })
        do {
            _ = try await controller.generate(session: self.recapStageSession(), configuration: self.configuration())
            XCTFail("Never publish valid recap claims after two forbidden-stage outputs")
        } catch PichiMeetingSummaryError.invalidOutput {}
        XCTAssertNil(controller.document)
        XCTAssertFalse(MeetingSummaryActivityCoordinator.shared.isSummarizing)
        let count = await transport.recapRequests.count
        XCTAssertEqual(count, 2, "No third request, stripping actions or publishing an extraction fallback")
    }

    private func recapStageSession() -> MeetingSession {
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = (0..<2).map { index in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 60_000), timescale: 1000)
            segment.text = "Решили сохранить план. Подготовь отчёт. Какой срок? " + String(repeating: "Подробности. ", count: 500)
            return segment
        }
        return session
    }

    private actor RecapStageTransport {
        let invalidRecaps: Int
        var recapRequests: [LLMClient.Config] = []
        init(invalidRecaps: Int) { self.invalidRecaps = invalidRecaps }
        func complete(_ config: LLMClient.Config) throws -> String {
            if let review = try PichiMeetingSummaryTests.identityReview(config) { return review }
            let input = try XCTUnwrap(config.messages.last?["content"] as? String)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: fields)
            if let items = fields["recap"] as? [[String: Any]] {
                self.recapRequests.append(config)
                let summary = [try XCTUnwrap(items.first)]
                var result: [String: Any] = ["summary": summary, "decisions": [], "actions": [], "openQuestions": [], "changes": [], "answers": []]
                if self.recapRequests.count <= self.invalidRecaps {
                    // Even an unresolvable quote in a forbidden array must fail
                    // the stage before citation hydration/general attribution.
                    result["actions"] = [["title": "Выдуманное поручение", "text": "Выдуманное поручение.", "status": "requested", "urgency": "unspecified",
                                          "owner": "Неподтверждённый исполнитель", "deadline": NSNull(), "evidence": [["sourceIndex": 999]]]]
                }
                return try PichiMeetingSummaryTests.wireJSON(result)
            }
            let source = try XCTUnwrap(sources.first)
            let evidence = [["sourceIndex": source.sourceIndex]]
            let suffix = String(Int(source.seconds))
            return try PichiMeetingSummaryTests.wireJSON([
                "summary": [["text": "Обсудили план " + suffix + ".", "evidence": evidence]],
                "decisions": [["text": "Сохранить план " + suffix + ".", "evidence": evidence]],
                "actions": [["title": "Подготовить отчёт " + suffix, "text": "Подготовить отчёт.", "status": "requested", "urgency": "unspecified",
                              "owner": NSNull(), "deadline": NSNull(), "evidence": evidence]],
                "openQuestions": [["text": "Какой срок " + suffix + "?", "evidence": evidence]], "changes": [], "answers": [],
            ])
        }
    }

    func testLedgerScopedSchemaBindsEventCandidateAndBothWitnessRolesWithTaskState() throws {
        for actionStates in [false, true] {
            let schema = PichiMeetingSummaryTransport.ledgerSchema(
                candidateIndexes: [4, 11, 27], candidateSourceIndexes: [4: [2, 3], 11: [3, 999], 27: []],
                candidateOriginalSourceIndexes: [4: [0], 11: [1], 27: [3]], changeSourceIndexes: [7: [2], 12: [3]], actionStates: actionStates)
            XCTAssertEqual(schema["type"] as? String, "object")
            XCTAssertNil(schema["anyOf"])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            let resolutions = try XCTUnwrap(properties["resolutions"] as? [String: Any])
            XCTAssertEqual(resolutions["minItems"] as? Int, 2)
            XCTAssertEqual(resolutions["maxItems"] as? Int, 2)
            let events = try XCTUnwrap((resolutions["items"] as? [String: Any])?["anyOf"] as? [[String: Any]])
            for (event, ids, later) in [(7, [4], [2]), (12, [4, 11], [3])] {
                let branch = try XCTUnwrap(events.first { (($0["properties"] as? [String: Any])?["changeIndex"] as? [String: Any])?["enum"] as? [Int] == [event] })
                let matches = try XCTUnwrap((branch["properties"] as? [String: Any])?["matches"] as? [String: Any])
                let choices = try XCTUnwrap((matches["items"] as? [String: Any])?["anyOf"] as? [[String: Any]])
                XCTAssertEqual(matches["maxItems"] as? Int, ids.count)
                for (choice, id) in zip(choices, ids) {
                    let fields = try XCTUnwrap(choice["properties"] as? [String: Any])
                    XCTAssertEqual((fields["index"] as? [String: Any])?["enum"] as? [Int], [id])
                    XCTAssertEqual(Set(choice["required"] as? [String] ?? []), Set(actionStates ? ["index", "originalEvidence", "laterEvidence", "status"] : ["index", "originalEvidence", "laterEvidence"]))
                    for (role, expected) in [("originalEvidence", id == 4 ? [0] : [1]), ("laterEvidence", later)] {
                        let citations = try XCTUnwrap(fields[role] as? [String: Any])
                        XCTAssertEqual(citations["minItems"] as? Int, 1)
                        XCTAssertEqual(citations["maxItems"] as? Int, 8)
                        let item = try XCTUnwrap(citations["items"] as? [String: Any])
                        XCTAssertEqual(((item["properties"] as? [String: Any])?["sourceIndex"] as? [String: Any])?["enum"] as? [Int], expected)
                    }
                    XCTAssertEqual(fields["status"] != nil, actionStates)
                }
            }
            XCTAssertLessThanOrEqual(Self.schemaEnumCount(schema), PichiMeetingSummaryTransport.maximumLedgerSchemaEnumValues)
        }
    }

    func testUnrelatedChangeAndAnswerPreserveGroundedFactsAndCurrentCommitments() async throws {
        var session = self.separateCommitmentsSession()
        var answer = session.transcriptSegments[6]
        answer.id = UUID()
        answer.start = .init(value: 105_000, timescale: 1000)
        answer.end = .init(value: 106_000, timescale: 1000)
        answer.text = "Проверка каталога завершена: доступно семь записей."
        session.transcriptSegments.append(answer)
        var reviewed = self.separateCommitmentsDocument(session)
        let cancellation = session.transcriptSegments[4]
        reviewed.summary.removeAll { $0.evidence.contains { $0.segmentID == cancellation.id } }
        reviewed.changes = [.init(text: cancellation.text,
                                 evidence: [.init(segmentID: cancellation.id, quote: cancellation.text)])]
        reviewed.answers = [.init(text: answer.text, evidence: [.init(segmentID: answer.id, quote: answer.text)])]
        let transport = SupportReviewTransport(responses: [try self.json(reviewed), try self.json(reviewed),
                                                         #"{"updates":[]}"#, #"{"updates":[]}"#, #"{"updates":[]}"#])
        let fingerprint = PichiMeetingSummaryInput.fingerprint(session)
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.decisions, reviewed.decisions, "A different proposal's cancellation must not supersede the release decision")
        XCTAssertEqual(result.actions, reviewed.actions, "Unrelated later evidence must not change either commitment or its own citations")
        XCTAssertEqual(result.openQuestions, reviewed.openQuestions)
        XCTAssertEqual(result.changes, reviewed.changes, "A change stated only in its source ledger must survive publication")
        XCTAssertEqual(result.answers, reviewed.answers, "A definite unrelated answer must remain visible without resolving the launch question")
        XCTAssertTrue(self.separateCommitmentIssues(result, session: session).isEmpty)
        XCTAssertEqual(try JSONDecoder().decode(PichiMeetingSummaryDocument.self, from: JSONEncoder().encode(result)), result)
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), fingerprint)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 5, "The existing extraction, review and three ledgers suffice without a new pass or repair")
        for request in requests.suffix(3) {
            let input = try XCTUnwrap(request.messages.last?["content"] as? String)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: fields)
            let isQuestion = (request.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting open questions")
            let laterText = isQuestion ? answer.text : cancellation.text
            let laterIndex = try XCTUnwrap(sources.first { $0.text == laterText }?.sourceIndex)
            let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
            XCTAssertTrue(candidates.allSatisfy { $0["laterSourceIndexes"] as? [Int] == [laterIndex] },
                          "The later citation is structurally legal while remaining unrelated to all supplied work")
            for candidate in candidates {
                let originals = try XCTUnwrap(candidate["originalSourceIndexes"] as? [Int])
                XCTAssertFalse(originals.isEmpty)
                XCTAssertFalse(originals.contains(laterIndex), "Original-work proof and unrelated later event have separate roles")
            }
            let format = try XCTUnwrap(request.extraParameters["response_format"] as? [String: Any])
            let schema = try XCTUnwrap((format["json_schema"] as? [String: Any])?["schema"] as? [String: Any])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            let receipts = try XCTUnwrap(properties["resolutions"] as? [String: Any])
            XCTAssertEqual(receipts["minItems"] as? Int, 1, "Every event has an explicit result, including no-match")
            let event = try XCTUnwrap(((receipts["items"] as? [String: Any])?["anyOf"] as? [[String: Any]])?.first)
            let matches = try XCTUnwrap((event["properties"] as? [String: Any])?["matches"] as? [String: Any])
            XCTAssertNil(matches["minItems"], "Eligible witnesses must not force a semantic match")
        }
    }

    func testLedgerScopeMetadataUsesStrictLaterSourcesForEachCandidateAndRetainsZeroEligibleItem() async throws {
        var fixture = self.ledgerRepairFixture()
        let last = fixture.session.transcriptSegments[3]
        fixture.document.openQuestions.append(.init(text: "Нужно ли уточнить срок?", evidence: [.init(segmentID: last.id, quote: last.text)]))
        let valid = "{\"updates\":[{\"index\":0,\"evidence\":[{\"sourceIndex\":2}]},{\"index\":1,\"evidence\":[{\"sourceIndex\":3}]}]}"
        let transport = LedgerRepairTransport(document: try self.json(fixture.document), responses: [valid])
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: fixture.session, configuration: self.configuration())
        XCTAssertEqual(result.openQuestions.count, 3)
        XCTAssertEqual(result.openQuestions[2], fixture.document.openQuestions[2], "An ineligible candidate is preserved, not dropped or resolved")
        let requests = await transport.ledgerRequests
        XCTAssertEqual(requests.count, 1)
        let input = try XCTUnwrap(requests[0].messages.last?["content"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        _ = try ModelSource.catalog(from: fields)
        let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
        XCTAssertEqual(candidates.compactMap { $0["index"] as? Int }, [0, 1])
        XCTAssertEqual(candidates[0]["laterSourceIndexes"] as? [Int], [1, 2, 3])
        XCTAssertEqual(candidates[1]["laterSourceIndexes"] as? [Int], [2, 3], "An equal-time witness legal for another candidate remains forbidden here")
        let format = try XCTUnwrap(requests[0].extraParameters["response_format"] as? [String: Any])
        let schema = try XCTUnwrap((format["json_schema"] as? [String: Any])?["schema"] as? [String: Any])
        let schemaProperties = try XCTUnwrap(schema["properties"] as? [String: Any])
        let resolutions = try XCTUnwrap(schemaProperties["resolutions"] as? [String: Any])
        let branches = try XCTUnwrap((resolutions["items"] as? [String: Any])?["anyOf"] as? [[String: Any]])
        XCTAssertEqual(branches.count, 4, "Each supplied event needs a receipt, even if temporally ineligible for every candidate")
        XCTAssertEqual(resolutions["minItems"] as? Int, 4)
        XCTAssertTrue((requests[0].messages.first?["content"] as? String ?? "").contains("originalEvidence"))
        XCTAssertTrue((requests[0].messages.first?["content"] as? String ?? "").contains("that candidate's laterSourceIndexes"))
    }

    func testLedgerCitationIndexesRejectBooleanStringAndFractionTokensInBothRoles() async throws {
        let fixture = self.ledgerIndexTypeFixture()
        // false->0 and true->1 would be valid witnesses if Foundation bridge
        // coercion bypassed the existing JSONDecoder integer boundary.
        for (original, later) in [("false", "1"), ("0", "true"), ("false", "true"),
                                  ("\"0\"", "1"), ("0", "\"1\""), ("0.25", "1"), ("0", "1.25")] {
            for repair in [false, true] {
                let transport = CitationScalarTransport(document: try self.json(fixture.document), original: original, later: later, repair: repair)
                let generator = PichiMeetingSummaryGenerator(complete: { try await transport.complete($0) }, prepare: { configuration in
                    .init(configuration: configuration, release: { await transport.release() })
                })
                let result = try await generator.generate(session: fixture.session, configuration: self.configuration(endpoint: "http://127.0.0.1:1234/v1"))
                if repair {
                    XCTAssertEqual(result.openQuestions.first?.resolved, true)
                    XCTAssertEqual(result.openQuestions.first?.evidence, fixture.document.openQuestions[0].evidence + fixture.document.answers![0].evidence)
                } else {
                    XCTAssertEqual(result.openQuestions, fixture.document.openQuestions,
                                   "Non-integer references must never hydrate a witness: \(original), \(later)")
                }
                let requests = await transport.ledgerRequests
                XCTAssertEqual(requests.count, 2, "Exactly one regeneration, with no accepted prefix or third attempt")
                if requests.count == 2 {
                    XCTAssertEqual(requests[0].messages.last?["content"] as? String, requests[1].messages.last?["content"] as? String)
                }
                XCTAssertNil(requests.first?.extraParameters["response_format"], "An API ignoring structured output still obeys the same integer codec")
                let releases = await transport.releases
                XCTAssertEqual(releases, 1, "Repair success and final rejection both join the attempt's sole release")
            }
        }
    }

    func testLedgerCitationIndexesAcceptJSONSchemaIntegralNumbersInBothRoles() async throws {
        let fixture = self.ledgerIndexTypeFixture()
        for (original, later) in [("0", "1"), ("0.0", "1e0"), ("0e0", "1.0")] {
            let transport = CitationScalarTransport(document: try self.json(fixture.document), original: original, later: later, repair: false)
            let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: fixture.session, configuration: self.configuration())
            XCTAssertEqual(result.openQuestions.first?.resolved, true, "JSON Schema integer includes mathematically integral JSON numbers")
            XCTAssertEqual(result.openQuestions.first?.evidence, fixture.document.openQuestions[0].evidence + fixture.document.answers![0].evidence)
            let requests = await transport.ledgerRequests
            XCTAssertEqual(requests.count, 1, "Valid integral tokens must not require regeneration")
        }
    }

    private func ledgerIndexTypeFixture() -> (session: MeetingSession, document: PichiMeetingSummaryDocument) {
        var session = self.session()
        session.transcriptSegments[0].text = "Когда будет готов отчёт?"
        var answer = session.transcriptSegments[0]
        answer.id = UUID()
        answer.start = .init(value: 60_000, timescale: 1000)
        answer.text = "Отчёт будет готов в пятницу."
        session.transcriptSegments.append(answer)
        let original = PichiMeetingSummaryEvidence(segmentID: session.transcriptSegments[0].id, quote: session.transcriptSegments[0].text)
        let later = PichiMeetingSummaryEvidence(segmentID: answer.id, quote: answer.text)
        return (session, .init(summary: [.init(text: "Обсудили срок отчёта.", evidence: [original])], decisions: [], actions: [],
            openQuestions: [.init(text: "Когда будет готов отчёт?", evidence: [original])],
            answers: [.init(text: "Отчёт будет готов в пятницу.", evidence: [later])]))
    }

    private actor CitationScalarTransport {
        let document: String
        let original: String
        let later: String
        let repair: Bool
        var ledgerRequests: [LLMClient.Config] = []
        var releases = 0
        init(document: String, original: String, later: String, repair: Bool) {
            self.document = document; self.original = original; self.later = later; self.repair = repair
        }
        func complete(_ config: LLMClient.Config) throws -> String {
            if let review = try PichiMeetingSummaryTests.identityReview(config) { return review }
            guard (config.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting") else { return self.document }
            self.ledgerRequests.append(config)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(config.messages.last?["content"] as? String).utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: fields)
            XCTAssertEqual(sources.map(\.sourceIndex), [0, 1], "Both boolean bridge targets must actually be valid source indexes")
            let candidate = try XCTUnwrap((fields["candidates"] as? [[String: Any]])?.first)
            XCTAssertEqual(candidate["originalSourceIndexes"] as? [Int], [0])
            XCTAssertEqual(candidate["laterSourceIndexes"] as? [Int], [1])
            let original = self.repair && self.ledgerRequests.count == 2 ? "0" : self.original
            let later = self.repair && self.ledgerRequests.count == 2 ? "1" : self.later
            // Raw JSON tokens survive intact inside the nested role arrays; no
            // scripted legacy adapter or NSNumber-to-Int fixture conversion.
            return "{\"resolutions\":[{\"changeIndex\":0,\"matches\":[{\"index\":0,\"originalEvidence\":[{\"sourceIndex\":\(original)}],\"laterEvidence\":[{\"sourceIndex\":\(later)}]}]}]}"
        }
        func release() { self.releases += 1 }
    }

    func testResolutionReceiptsRejectIncompleteDuplicateAndWrongRoleEvidenceWithoutPublishingPrefix() async throws {
        let fixture = self.ledgerRepairFixture()
        for mutation in ["missing", "duplicate-change", "unknown-change", "duplicate-candidate", "unknown-candidate",
                         "wrong-original", "wrong-event", "equal-earlier", "unknown-source", "missing-role", "extra-field", "status", "too-many-citations", "legacy"] {
            let transport = ResolutionFixtureTransport(document: try self.json(fixture.document), mutation: mutation)
            let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: fixture.session, configuration: self.configuration(endpoint: "http://127.0.0.1:1234/v1"))
            XCTAssertEqual(result.openQuestions, fixture.document.openQuestions, "A malformed receipt must not publish a valid prefix: \(mutation)")
            XCTAssertEqual(result.answers, fixture.document.answers, "The answers stay beside the questions: \(mutation)")
            let requests = await transport.ledgerRequests
            XCTAssertEqual(requests.count, 2, "Exactly one bounded regeneration for \(mutation)")
            XCTAssertEqual(requests[0].messages.last?["content"] as? String, requests[1].messages.last?["content"] as? String)
            XCTAssertNil(requests[0].extraParameters["response_format"], "Compatible providers must obey the same runtime contract")
        }
    }

    func testMalformedLedgerJSONRegeneratesOnceThenAcceptsAFullReceiptOrChangesNothing() async throws {
        let fixture = self.ledgerRepairFixture()
        for mutation in ["malformed-first", "malformed-both"] {
            let transport = ResolutionFixtureTransport(document: try self.json(fixture.document), mutation: mutation)
            let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: fixture.session, configuration: self.configuration())
            XCTAssertTrue(result.openQuestions.allSatisfy { $0.resolved == (mutation == "malformed-first" ? true : nil) }, mutation)
            let requests = await transport.ledgerRequests
            XCTAssertEqual(requests.count, 2, "A syntactically invalid response gets exactly one bounded regeneration")
            XCTAssertEqual(requests[0].messages.last?["content"] as? String, requests[1].messages.last?["content"] as? String)
        }
    }

    func testResolutionReceiptsResolveOnlyTheMatchingQuestionAndRetainUnmatchedFacts() async throws {
        let fixture = self.ledgerRepairFixture()
        let transport = ResolutionFixtureTransport(document: try self.json(fixture.document), mutation: "one-answer")
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: fixture.session, configuration: self.configuration())
        XCTAssertEqual(result.openQuestions[0].resolved, true)
        XCTAssertNil(result.openQuestions[1].resolved, "An explicit unmatched answer must not resolve the other issue")
        XCTAssertEqual(result.openQuestions[1], fixture.document.openQuestions[1])
        XCTAssertEqual(result.answers, fixture.document.answers)
        XCTAssertEqual(Set(result.openQuestions[0].evidence.map(\.segmentID)), Set([fixture.session.transcriptSegments[0].id, fixture.session.transcriptSegments[2].id]))
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: fixture.session)))
    }

    func testSameCandidateCanAcceptThenCompleteAcrossChronologicalReceiptsWithPronounContext() async throws {
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = ["Иван, подготовь отчёт к пятнице.", "Согласен, сделаю это.", "Это готово, работу завершил."].enumerated().map { index, text in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 60_000), timescale: 1000)
            segment.text = text
            return segment
        }
        let evidence = session.transcriptSegments.map { PichiMeetingSummaryEvidence(segmentID: $0.id, quote: $0.text) }
        let original = PichiMeetingSummaryItem(text: "Подготовить отчёт.", evidence: [evidence[0]], owner: "Иван", deadline: "к пятнице",
                                              title: "Подготовить отчёт", status: .requested, urgency: .unspecified)
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили подготовку отчёта.", evidence: [evidence[0]])],
            decisions: [], actions: [original], openQuestions: [], changes: [
                .init(text: "Участник принял поручение.", evidence: [evidence[1]]),
                .init(text: "Участник сообщил о завершении этой работы.", evidence: [evidence[2]])])
        var outputs: [PichiMeetingSummaryDocument] = []
        for reverse in [false, true] {
            let transport = SequentialResolutionTransport(document: try self.json(document), reverse: reverse)
            let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: session, configuration: self.configuration())
            var expected = original
            expected.status = .completed
            expected.superseded = true
            expected.evidence = evidence
            XCTAssertEqual(result.actions, [expected], "Two events for one candidate are applied by source chronology, preserving immutable fields")
            XCTAssertEqual(result.changes, document.changes)
            let requests = await transport.ledgerRequests
            XCTAssertEqual(requests.count, 1, "No extra matching pass or inference call")
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(requests[0].messages.last?["content"] as? String).utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: fields)
            XCTAssertEqual(sources.map(\.seconds), [0, 60, 120])
            XCTAssertEqual(sources.map(\.speaker), ["Иван", "Иван", "Иван"])
            XCTAssertEqual(sources.map(\.text), session.transcriptSegments.map(\.text), "Original work plus ordered pronoun context reaches the same request")
            outputs.append(result)
        }
        XCTAssertEqual(outputs[0], outputs[1])
    }

    private actor ResolutionFixtureTransport {
        let document: String
        let mutation: String
        var ledgerRequests: [LLMClient.Config] = []
        init(document: String, mutation: String) { self.document = document; self.mutation = mutation }
        func complete(_ config: LLMClient.Config) throws -> String {
            if let review = try PichiMeetingSummaryTests.identityReview(config) { return review }
            guard (config.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting") else { return self.document }
            self.ledgerRequests.append(config)
            if self.mutation == "malformed-both" || (self.mutation == "malformed-first" && self.ledgerRequests.count == 1) {
                return "{\"resolutions\":["
            }
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(config.messages.last?["content"] as? String).utf8)) as? [String: Any])
            let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
            let events = try XCTUnwrap(fields["changes"] as? [[String: Any]])
            var receipts = try events.map { event -> [String: Any] in
                let time = try XCTUnwrap(event["sourceSeconds"] as? Double)
                var matches: [[String: Any]] = []
                if time == 120 || (time == 180 && self.mutation != "one-answer") {
                    let candidate = try XCTUnwrap(candidates.first { $0["lastSourceSeconds"] as? Double == time - 120 })
                    let original = try XCTUnwrap((candidate["item"] as? [String: Any])?["evidence"] as? [[String: Any]])
                    let later = try XCTUnwrap((event["item"] as? [String: Any])?["evidence"] as? [[String: Any]])
                    matches = [["index": try XCTUnwrap(candidate["index"] as? Int), "originalEvidence": original, "laterEvidence": later]]
                }
                return ["changeIndex": try XCTUnwrap(event["changeIndex"] as? Int), "matches": matches]
            }
            if self.mutation == "missing" { receipts.removeFirst() }
            else if self.mutation == "duplicate-change" { receipts[3]["changeIndex"] = receipts[0]["changeIndex"] }
            else if self.mutation == "unknown-change" { receipts[3]["changeIndex"] = 99 }
            else if self.mutation == "legacy" { return "{\"updates\":[]}" }
            else if self.mutation != "one-answer" {
                var matches = try XCTUnwrap(receipts[3]["matches"] as? [[String: Any]])
                var match = try XCTUnwrap(matches.first)
                switch self.mutation {
                case "duplicate-candidate": matches.append(match)
                case "unknown-candidate": match["index"] = 99
                case "wrong-original": match["originalEvidence"] = [["sourceIndex": 0]]
                case "wrong-event": match["laterEvidence"] = [["sourceIndex": 2]]
                case "equal-earlier": match["laterEvidence"] = [["sourceIndex": 1]]
                case "unknown-source": match["laterEvidence"] = [["sourceIndex": 999]]
                case "missing-role": match.removeValue(forKey: "originalEvidence")
                case "extra-field": match["text"] = "A rewritten candidate is forbidden."
                case "status": match["status"] = NSNull()
                case "too-many-citations": match["laterEvidence"] = Array(repeating: ["sourceIndex": 3], count: 9)
                default: break
                }
                matches[0] = match
                receipts[3]["matches"] = matches
            }
            return try PichiMeetingSummaryTests.wireJSON(["resolutions": receipts])
        }
    }

    private actor SequentialResolutionTransport {
        let document: String
        let reverse: Bool
        var ledgerRequests: [LLMClient.Config] = []
        init(document: String, reverse: Bool) { self.document = document; self.reverse = reverse }
        func complete(_ config: LLMClient.Config) throws -> String {
            if let review = try PichiMeetingSummaryTests.identityReview(config) { return review }
            guard (config.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting") else { return self.document }
            self.ledgerRequests.append(config)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(config.messages.last?["content"] as? String).utf8)) as? [String: Any])
            let candidate = try XCTUnwrap((fields["candidates"] as? [[String: Any]])?.first)
            let original = try XCTUnwrap((candidate["item"] as? [String: Any])?["evidence"] as? [[String: Any]])
            let events = try XCTUnwrap(fields["changes"] as? [[String: Any]])
            let receipts = try events.map { event -> [String: Any] in
                let later = try XCTUnwrap((event["item"] as? [String: Any])?["evidence"] as? [[String: Any]])
                let status = event["sourceSeconds"] as? Double == 60 ? "agreed" : "completed"
                return ["changeIndex": try XCTUnwrap(event["changeIndex"] as? Int), "matches": [[
                    "index": try XCTUnwrap(candidate["index"] as? Int), "originalEvidence": original, "laterEvidence": later, "status": status]]]
            }
            return try PichiMeetingSummaryTests.wireJSON(["resolutions": self.reverse ? Array(receipts.reversed()) : receipts])
        }
    }

    func testNoEligibleFutureWitnessMakesNoLedgerRequestAndPreservesOriginalQuestions() async throws {
        var fixture = self.ledgerRepairFixture()
        fixture.document.answers = Array(fixture.document.answers!.prefix(1)) // Equal for first question, earlier for second.
        let transport = LedgerRepairTransport(document: try self.json(fixture.document), responses: [])
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: fixture.session, configuration: self.configuration())
        XCTAssertEqual(result.openQuestions, fixture.document.openQuestions)
        let count = await transport.ledgerRequests.count
        XCTAssertEqual(count, 0, "Deterministic absence of legal witnesses skips the request, without manufacturing an empty model response")
    }

    func testALiteralLaterQuoteWithoutAMatchingLedgerEventResolvesNothing() async throws {
        var fixture = self.ledgerRepairFixture()
        var unrelated = fixture.session.transcriptSegments[3]
        unrelated.id = UUID()
        unrelated.start = .init(value: 240_000, timescale: 1000)
        unrelated.text = "Обсудили другую тему."
        fixture.session.transcriptSegments.append(unrelated)
        let invalid = try Self.wireJSON(["updates": [["index": 0,
            "evidence": [["segmentID": unrelated.id.uuidString, "quote": unrelated.text]]]]])
        let transport = LedgerRepairTransport(document: try self.json(fixture.document), responses: [invalid, invalid])
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: fixture.session, configuration: self.configuration(endpoint: "http://127.0.0.1:1234/v1"))
        XCTAssertEqual(result.openQuestions, fixture.document.openQuestions,
                       "A later literal quote without a matching change/answer event cannot resolve a candidate")
        let count = await transport.ledgerRequests.count
        XCTAssertEqual(count, 2, "An API ignoring schema still receives at most one regeneration")
    }

    func testScopedLedgerBatchesStayWithinTotalSchemaEnumBudgetWithoutLosingCandidates() async throws {
        var session = self.session()
        session.transcriptSegments[0].text = "Вопрос."
        var later = session.transcriptSegments[0]
        later.id = UUID()
        later.start = .init(value: 60_000, timescale: 1000)
        let quotes = (0..<64).map { "П\($0)." }
        later.text = quotes.joined(separator: " ")
        session.transcriptSegments.append(later)
        let original = PichiMeetingSummaryEvidence(segmentID: self.id, quote: "Вопрос.")
        let questions = (0..<30).map { PichiMeetingSummaryItem(text: "Вопрос \($0)?", evidence: [original]) }
        let answers = stride(from: 0, to: 64, by: 8).map { start in
            PichiMeetingSummaryItem(text: "Уточнили ответ \(start).", evidence: quotes[start..<(start + 8)].map { .init(segmentID: later.id, quote: $0) })
        }
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили вопросы.", evidence: [original])],
            decisions: [], actions: [], openQuestions: questions, answers: answers)
        let transport = LedgerRepairTransport(document: try self.json(document), responses: Array(repeating: "{\"updates\":[]}", count: 30))
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.openQuestions, questions)
        let requests = await transport.ledgerRequests
        XCTAssertGreaterThan(requests.count, 1)
        var indexes: [Int] = []
        for config in requests {
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(config.messages.last?["content"] as? String).utf8)) as? [String: Any])
            let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
            indexes += candidates.compactMap { $0["index"] as? Int }
            let format = try XCTUnwrap(config.extraParameters["response_format"] as? [String: Any])
            let schema = try XCTUnwrap((format["json_schema"] as? [String: Any])?["schema"] as? [String: Any])
            XCTAssertLessThanOrEqual(Self.schemaEnumCount(schema), PichiMeetingSummaryTransport.maximumLedgerSchemaEnumValues)
        }
        XCTAssertEqual(indexes.sorted(), Array(0..<30), "Every eligible candidate survives the bounded schema batches exactly once")
    }

    func testNoMatchInEarlierCandidateBatchDoesNotDropTrueMatchInLaterBatch() async throws {
        var session = self.session()
        session.transcriptSegments[0].text = "Вопрос."
        var later = session.transcriptSegments[0]
        later.id = UUID()
        later.start = .init(value: 60_000, timescale: 1000)
        let quotes = (0..<64).map { "П\($0)." }
        later.text = quotes.joined(separator: " ")
        session.transcriptSegments.append(later)
        let original = PichiMeetingSummaryEvidence(segmentID: self.id, quote: "Вопрос.")
        let questions = (0..<30).map { PichiMeetingSummaryItem(text: "Вопрос \($0)?", evidence: [original]) }
        let answers = stride(from: 0, to: 64, by: 8).map { start in
            PichiMeetingSummaryItem(text: "Уточнили ответ \(start).", evidence: quotes[start..<(start + 8)].map { .init(segmentID: later.id, quote: $0) })
        }
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили вопросы.", evidence: [original])],
            decisions: [], actions: [], openQuestions: questions, answers: answers)
        let transport = LedgerRepairTransport(document: try self.json(document), responses: [], targetIndex: 29)
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.openQuestions[29].resolved, true)
        XCTAssertEqual(Array(result.openQuestions.prefix(29)), Array(questions.prefix(29)))
        XCTAssertEqual(result.openQuestions[29].text, questions[29].text)
        XCTAssertTrue(Set(questions[29].evidence).isSubset(of: Set(result.openQuestions[29].evidence)))
        let requests = await transport.ledgerRequests
        XCTAssertGreaterThan(requests.count, 1)
        var indexes: [Int] = []
        for config in requests {
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(config.messages.last?["content"] as? String).utf8)) as? [String: Any])
            let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
            indexes += candidates.compactMap { $0["index"] as? Int }
            let sources = try ModelSource.catalog(from: fields)
            XCTAssertLessThanOrEqual(sources.count, 128, "Both witness roles share the total catalog cap")
            let input = try XCTUnwrap(config.messages.last?["content"] as? String)
            XCTAssertLessThanOrEqual(input.utf8.count, 64_000)
            let format = try XCTUnwrap(config.extraParameters["response_format"] as? [String: Any])
            let schema = try XCTUnwrap((format["json_schema"] as? [String: Any])?["schema"] as? [String: Any])
            XCTAssertLessThanOrEqual(Self.schemaEnumCount(schema), PichiMeetingSummaryTransport.maximumLedgerSchemaEnumValues)
        }
        XCTAssertEqual(indexes.sorted(), Array(0..<30), "Every eligible candidate survives the bounded schema batches exactly once")
    }

    private nonisolated static func schemaEnumCount(_ value: Any) -> Int {
        if let fields = value as? [String: Any] {
            return ((fields["enum"] as? [Any])?.count ?? 0)
                + fields.filter { $0.key != "enum" }.reduce(0) { $0 + Self.schemaEnumCount($1.value) }
        }
        if let values = value as? [Any] { return values.reduce(0) { $0 + Self.schemaEnumCount($1) } }
        return 0
    }

    func testLedgerRegeneratesTemporalRejectionWithSameSourcesStateAndConfiguration() async throws {
        let fixture = self.ledgerRepairFixture()
        let valid = "{\"updates\":[{\"index\":0,\"evidence\":[{\"sourceIndex\":2}]},{\"index\":1,\"evidence\":[{\"sourceIndex\":3}]}]}"
        // A valid prefix followed by an equal-time witness must not enter the
        // second input or resolve the first question before full validation.
        let invalid = "{\"updates\":[{\"index\":0,\"evidence\":[{\"sourceIndex\":2}]},{\"index\":1,\"evidence\":[{\"sourceIndex\":1}]}]}"
        let transport = LedgerRepairTransport(document: try self.json(fixture.document), responses: [invalid, valid])
        var configuration = self.configuration()
        configuration.execution = .extended
        configuration.execution.reasoningParameter = "think"
        configuration.execution.reasoningValue = "false"
        configuration.inferenceModelID = "owned-synthetic-alias"
        configuration.modelArtifactID = "synthetic-digest"
        let fingerprint = PichiMeetingSummaryInput.fingerprint(fixture.session)
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: fixture.session, configuration: configuration)
        XCTAssertEqual(result.openQuestions.count, 2)
        XCTAssertTrue(result.openQuestions.allSatisfy { $0.resolved == true })
        XCTAssertEqual(Set(result.openQuestions[0].evidence.map(\.segmentID)), Set([fixture.session.transcriptSegments[0].id, fixture.session.transcriptSegments[2].id]))
        XCTAssertEqual(Set(result.openQuestions[1].evidence.map(\.segmentID)), Set([fixture.session.transcriptSegments[1].id, fixture.session.transcriptSegments[3].id]))
        let requests = await transport.ledgerRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].apiKey, requests[1].apiKey)
        XCTAssertEqual(requests[0].providerOptions, requests[1].providerOptions)
        XCTAssertEqual(requests[0].streaming, requests[1].streaming)
        XCTAssertEqual(requests[0].maxRetries, requests[1].maxRetries)
        XCTAssertEqual(requests[0].retryDelayMs, requests[1].retryDelayMs)
        XCTAssertEqual(try Self.wireJSON(requests[0].extraParameters), try Self.wireJSON(requests[1].extraParameters),
                       "Repair must retain the exact schema, immutable artifact and provider execution options")
        XCTAssertEqual(requests[0].messages.last?["content"] as? String, requests[1].messages.last?["content"] as? String,
                       "Rejected response cannot mutate the snapshot, source catalog or candidate index batch")
        for config in requests {
            XCTAssertEqual(config.model, "owned-synthetic-alias")
            XCTAssertEqual(config.baseURL, configuration.baseURL)
            XCTAssertEqual(config.extraParameters["summary_artifact_id"] as? String, "synthetic-digest")
            XCTAssertEqual(config.extraParameters["think"] as? Bool, false)
            XCTAssertEqual(config.maxTokens, 8192)
            XCTAssertEqual(config.timeoutSeconds, 900)
            XCTAssertEqual((config.extraParameters["options"] as? [String: Int])?["num_ctx"], 16384)
        }
        let input = try XCTUnwrap(requests[1].messages.last?["content"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        _ = try ModelSource.catalog(from: fields)
        let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
        XCTAssertTrue(candidates.allSatisfy { ($0["item"] as? [String: Any])?["resolved"] == nil })
        let feedback = try XCTUnwrap(requests[1].messages.first?["content"] as? String)
        XCTAssertTrue(feedback.contains("strictly GREATER"))
        XCTAssertTrue(feedback.contains("equal-time and earlier witnesses are invalid"))
        XCTAssertTrue(feedback.contains("COMPLETE resolutions array"))
        XCTAssertTrue(feedback.contains("Never return only a valid prefix of the rejected response"))
        XCTAssertTrue(feedback.contains("Never drop a known supported update merely to hide a structure or citation-limit error"))
        XCTAssertFalse(feedback.contains(fixture.session.transcriptSegments[0].text), "No private speech or expected answer in validation feedback")
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(fixture.session), fingerprint)
    }

    func testLedgerRegeneratesStructureAndUnknownSourceOnceAndAcceptsExplicitEmptyUpdates() async throws {
        let fixture = self.ledgerRepairFixture()
        for invalid in ["{}", "{\"updates\":[{\"index\":0,\"evidence\":[{\"sourceIndex\":999}]}]}"] {
            let transport = LedgerRepairTransport(document: try self.json(fixture.document), responses: [invalid, "{\"updates\":[]}"])
            let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: fixture.session, configuration: self.configuration())
            XCTAssertEqual(result.openQuestions, fixture.document.openQuestions, "The model may explicitly leave uncertain questions open, without deleting original items")
            let count = await transport.ledgerRequests.count
            XCTAssertEqual(count, 2)
        }
    }

    func testTwoInvalidLedgerResponsesChangeNothingAndPublishNoValidPrefix() async throws {
        let fixture = self.ledgerRepairFixture()
        let invalid = "{\"updates\":[{\"index\":0,\"evidence\":[{\"sourceIndex\":2}]},{\"index\":1,\"evidence\":[{\"sourceIndex\":1}]}]}"
        let transport = LedgerRepairTransport(document: try self.json(fixture.document), responses: [invalid, invalid])
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: fixture.session, configuration: self.configuration())
        XCTAssertEqual(result.openQuestions, fixture.document.openQuestions, "A valid first update must never survive an invalid second one")
        XCTAssertEqual(result.answers, fixture.document.answers)
        let requests = await transport.ledgerRequests
        XCTAssertEqual(requests.count, 2, "No third ledger completion or fallback to extraction")
        XCTAssertEqual(requests[0].messages.last?["content"] as? String, requests[1].messages.last?["content"] as? String)
    }

    func testLedgerTransportFailureAndOutputExhaustionNeverStartValidationRegeneration() async throws {
        let fixture = self.ledgerRepairFixture()
        for exhaustion in [false, true] {
            let transport = LedgerRepairTransport(document: try self.json(fixture.document), responses: [],
                                                   failure: exhaustion ? .outputLimit : .transport)
            do {
                _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                    .generate(session: fixture.session, configuration: self.configuration())
                XCTFail("Transport failure cannot become an empty successful ledger")
            } catch PichiMeetingSummaryError.outputLimit { XCTAssertTrue(exhaustion) }
            catch let error as URLError { XCTAssertFalse(exhaustion); XCTAssertEqual(error.code, .cannotConnectToHost) }
            let count = await transport.ledgerRequests.count
            XCTAssertEqual(count, 1)
        }
    }

    func testCancelledFirstLedgerResponseJoinsBeforeReleaseAndStartsNoRegeneration() async throws {
        let fixture = self.ledgerRepairFixture()
        let entered = expectation(description: "First ledger inference entered")
        let transport = LedgerRepairTransport(document: try self.json(fixture.document), responses: ["{}"], entered: entered)
        let generator = PichiMeetingSummaryGenerator(complete: { try await transport.complete($0) }, prepare: { configuration in
            .init(configuration: configuration, release: { await transport.release() })
        })
        let task = Task { try await generator.generate(session: fixture.session, configuration: self.configuration()) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled ledger cannot publish prior map results") }
        catch { XCTAssertTrue(error is CancellationError) }
        let count = await transport.ledgerRequests.count
        XCTAssertEqual(count, 1)
        let events = await transport.events
        XCTAssertEqual(events, ["ledger-entered", "ledger-joined", "release"])
    }

    func testOutputLimitHasDistinctActionableDiagnosisFromInvalidStructuredOutput() {
        XCTAssertNotEqual(PichiMeetingSummaryError.outputLimit.localizedDescription, PichiMeetingSummaryError.invalidOutput.localizedDescription)
        XCTAssertEqual(PichiMeetingSummaryError.outputLimit.localizedDescription,
            AppLocalization.text("The model reached the output limit before completing the structured summary. Try turning off thinking or choosing the extended processing budget. The transcript and previous summary are safe."))
    }

    private func ledgerRepairFixture() -> (session: MeetingSession, document: PichiMeetingSummaryDocument) {
        var session = self.session()
        let template = session.transcriptSegments[0]
        let texts = ["Когда будет готов документ?", "Когда будет готов макет?", "Документ будет готов в понедельник.", "Макет будет готов во вторник."]
        session.transcriptSegments = texts.enumerated().map { index, text in
            var turn = template
            turn.id = UUID()
            turn.start = .init(value: Int64(index * 60_000), timescale: 1000)
            turn.text = text
            return turn
        }
        let evidence = session.transcriptSegments.map { PichiMeetingSummaryEvidence(segmentID: $0.id, quote: $0.text) }
        let summary = PichiMeetingSummaryItem(text: "Обсудили готовность документа и макета.", evidence: [evidence[0], evidence[1]])
        let questions = Array(session.transcriptSegments.prefix(2)).enumerated().map { index, turn in
            PichiMeetingSummaryItem(text: turn.text, evidence: [evidence[index]])
        }
        // Include an equal-time source catalog witness, matching the real failure
        // class without embedding the private hour recording or its expected answer.
        let answers = session.transcriptSegments.enumerated().map { index, turn in
            PichiMeetingSummaryItem(text: turn.text, evidence: [evidence[index]])
        }
        return (session, .init(summary: [summary], decisions: [], actions: [], openQuestions: questions, answers: answers))
    }

    private actor LedgerRepairTransport {
        enum Failure: Sendable { case transport, outputLimit }
        let document: String
        let responses: [String]
        let failure: Failure?
        let entered: XCTestExpectation?
        let targetIndex: Int?
        var ledgerRequests: [LLMClient.Config] = []
        var events: [String] = []
        init(document: String, responses: [String], failure: Failure? = nil, entered: XCTestExpectation? = nil, targetIndex: Int? = nil) {
            self.document = document
            self.responses = responses
            self.failure = failure
            self.entered = entered
            self.targetIndex = targetIndex
        }
        func complete(_ config: LLMClient.Config) async throws -> String {
            if let review = try PichiMeetingSummaryTests.identityReview(config) { return review }
            guard (config.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting") else { return self.document }
            self.ledgerRequests.append(config)
            if let entered {
                self.events.append("ledger-entered")
                entered.fulfill()
                defer { self.events.append("ledger-joined") }
                try await Task.sleep(for: .seconds(30))
            }
            switch self.failure {
            case .transport: throw URLError(.cannotConnectToHost)
            case .outputLimit: throw PichiMeetingSummaryError.outputLimit
            case nil: break
            }
            if let targetIndex {
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(config.messages.last?["content"] as? String).utf8)) as? [String: Any])
                let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
                let events = try XCTUnwrap(fields["changes"] as? [[String: Any]])
                let target = candidates.first { $0["index"] as? Int == targetIndex }
                let receipts = try events.enumerated().map { offset, event -> [String: Any] in
                    var matches: [[String: Any]] = []
                    if offset == 0, let target {
                        let original = try XCTUnwrap((target["item"] as? [String: Any])?["evidence"] as? [[String: Any]])
                        let later = try XCTUnwrap((event["item"] as? [String: Any])?["evidence"] as? [[String: Any]])
                        matches = [["index": targetIndex, "originalEvidence": original, "laterEvidence": later]]
                    }
                    return ["changeIndex": try XCTUnwrap(event["changeIndex"] as? Int), "matches": matches]
                }
                return try PichiMeetingSummaryTests.wireJSON(["resolutions": receipts])
            }
            guard self.responses.indices.contains(self.ledgerRequests.count - 1) else { throw URLError(.badServerResponse) }
            return try PichiMeetingSummaryTests.scriptedLedgerReceipts(self.responses[self.ledgerRequests.count - 1], config: config)
        }
        func release() { self.events.append("release") }
    }

    func testSupportReviewRepairsWrongExcerptQuestionTasksAndMissingDistinctRequests() async throws {
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = [
            "Можем ли мы уже объявить релиз? Остались ли нерешённые вопросы?",
            "Пожалуйста, найди сохранённую спецификацию. Проверь, проходит ли сборка сейчас.",
            "Мы так и не получили согласование. Я считаю, что обещанные условия не выполнили.",
        ].enumerated().map { index, text in
            var turn = template
            turn.id = UUID()
            // Pauses keep the three remarks three sources.
            turn.start = .init(value: Int64(index * 10_000), timescale: 1000)
            turn.text = text
            return turn
        }
        func item(_ text: String, index: Int, task: Bool = false) -> [String: Any] {
            var result: [String: Any] = ["text": text, "evidence": [["sourceIndex": index]]]
            if task {
                result.merge(["title": text, "status": "requested", "urgency": "unspecified",
                              "owner": NSNull(), "deadline": NSNull()]) { _, new in new }
            }
            return result
        }
        let candidate: [String: Any] = [
            "summary": [item("Попросили проверить сборку.", index: 2)], // Literal but unrelated complaint.
            "actions": [item("Объявить релиз", index: 0, task: true), item("Получить согласование", index: 2, task: true)],
            "decisions": [], "openQuestions": [], "changes": [], "answers": [],
        ]
        let corrected: [String: Any] = [
            "summary": [item("Обсудили готовность релиза и попросили найти спецификацию и проверить сборку.", index: 0)],
            "actions": [item("Найти сохранённую спецификацию", index: 1, task: true), item("Проверить текущую сборку", index: 1, task: true)],
            "decisions": [], "openQuestions": [item("Готов ли релиз к объявлению?", index: 0)], "changes": [], "answers": [],
        ]
        // Correct the recap's support too: both source excerpts must be selected.
        var supported = corrected
        supported["summary"] = [["text": "Обсудили готовность релиза и попросили найти спецификацию и проверить сборку.",
                                 "evidence": [["sourceIndex": 0], ["sourceIndex": 1]]]]
        let transport = SupportReviewTransport(responses: [try Self.wireJSON(candidate), try Self.wireJSON(supported)])
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.actions.map(\.text), ["Найти сохранённую спецификацию", "Проверить текущую сборку"])
        XCTAssertEqual(result.openQuestions.first?.text, "Готов ли релиз к объявлению?")
        XCTAssertEqual(result.actions[0].evidence.first?.segmentID, session.transcriptSegments[1].id)
        XCTAssertEqual(Set(result.summary[0].evidence.map(\.segmentID)), Set(session.transcriptSegments.prefix(2).map(\.id)))
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2, "One extraction plus one bounded complete-document review")
        let input = try XCTUnwrap(requests[1].messages.last?["content"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        let sources = try ModelSource.catalog(from: fields)
        XCTAssertEqual(sources.map(\.text), session.transcriptSegments.map(\.text), "Omission repair must see every original excerpt, including the end")
        XCTAssertNotNil(fields["candidate"], "Reviewer must see the fallible candidate rather than perform an unrelated extraction")
        let prompt = try XCTUnwrap(requests[1].messages.first?["content"] as? String)
        XCTAssertTrue(prompt.contains("Work source-first"))
        XCTAssertTrue(prompt.contains("polite requests phrased as questions"))
        XCTAssertTrue(prompt.contains("EXACT selected excerpt"))
        XCTAssertFalse(prompt.contains(session.transcriptSegments[0].text), "No fixture gold or private source in system instructions")
        XCTAssertEqual(requests[0].model, requests[1].model)
        XCTAssertEqual(requests[0].baseURL, requests[1].baseURL)
        XCTAssertEqual(requests[0].maxTokens, requests[1].maxTokens)
        XCTAssertEqual(requests[0].timeoutSeconds, requests[1].timeoutSeconds)
        XCTAssertEqual(requests[0].providerOptions, requests[1].providerOptions)
        XCTAssertEqual(PichiMeetingSummaryInput.turns(for: session).count, 3)
    }

    func testSupportReviewRepairsSeparateCommitmentStatusDeadlineAndCrossTaskEvidence() async throws {
        // Reproduces the three semantic defects observed in the synthetic native
        // qwen3.5:4b result. Scripted correction proves pipeline wiring, not model quality.
        let session = self.separateCommitmentsSession()
        let corrected = self.separateCommitmentsDocument(session)
        var candidate = corrected
        candidate.actions[0].status = .requested
        candidate.actions[0].deadline = nil
        candidate.actions[1].evidence.append(corrected.actions[0].evidence[0])
        XCTAssertNoThrow(try candidate.validated(against: PichiMeetingSummaryInput.turns(for: session)),
                         "Literal quote membership does not establish speech act, completeness or citation relevance")
        XCTAssertEqual(self.separateCommitmentIssues(candidate, session: session),
                       ["A commitment must be agreed", "A deadline must be literal сегодня", "B evidence must support only B's report task"])
        let transport = SupportReviewTransport(responses: [try self.json(candidate), try self.json(corrected)])
        let fingerprint = PichiMeetingSummaryInput.fingerprint(session)
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.actions, corrected.actions)
        XCTAssertTrue(self.separateCommitmentIssues(result, session: session).isEmpty)
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), fingerprint)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2, "Repair uses the existing extraction and one support review")
        let input = try XCTUnwrap(requests.last?.messages.last?["content"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        let sources = try ModelSource.catalog(from: fields)
        XCTAssertEqual(sources.map(\.text), session.transcriptSegments.map(\.text))
        XCTAssertEqual(sources.map(\.speaker), ["Тестовый участник А", "Тестовый участник А", "Тестовый участник Б",
                                               "Тестовый участник А", "Тестовый участник Б", "Тестовый участник А", "Тестовый участник Б"])
        let reviewedCandidate = try XCTUnwrap(fields["candidate"] as? [String: Any])
        let actions = try XCTUnwrap(reviewedCandidate["actions"] as? [[String: Any]])
        XCTAssertEqual(actions.first?["status"] as? String, "requested")
        XCTAssertNil(actions.first?["deadline"], "The uncorrected candidate omitted A's stated deadline")
        XCTAssertEqual((actions.last?["evidence"] as? [[String: Any]])?.count, 2,
                       "The reviewer receives the actual faulty candidate, including its irrelevant citation")
    }

    func testSeparateCommitmentOracleAcceptsParaphrasedProseButRejectsReactivatedProposalAndFalseAnswer() {
        let session = self.separateCommitmentsSession()
        var document = self.separateCommitmentsDocument(session)
        // Only owners/deadlines must be verbatim. Prose may paraphrase the same
        // facts; lexical checks cannot establish semantic entailment.
        func replacingText(_ item: PichiMeetingSummaryItem, _ text: String) -> PichiMeetingSummaryItem {
            .init(text: text, evidence: item.evidence, owner: item.owner, deadline: item.deadline,
                  title: item.title, status: item.status, urgency: item.urgency)
        }
        document.summary[1] = replacingText(document.summary[1], "От замены API endpoint отказались; старый адрес сохранён.")
        document.decisions[0] = replacingText(document.decisions[0], "Отчёт можно выпустить после проверки.")
        document.actions[0] = replacingText(document.actions[0], "Проверить локализацию и English API labels.")
        document.actions[1] = replacingText(document.actions[1], "Подготовить результаты встречи в документе.")
        document.openQuestions[0] = replacingText(document.openQuestions[0], "Когда запустим тестовый выпуск?")
        XCTAssertNoThrow(try document.validated(against: PichiMeetingSummaryInput.turns(for: session)))
        XCTAssertTrue(self.separateCommitmentIssues(document, session: session).isEmpty)
        var activeReplacement = document.summary[1]
        activeReplacement.title = "Заменить API endpoint"
        activeReplacement.status = .proposed
        activeReplacement.urgency = .unspecified
        document.actions.append(activeReplacement)
        document.openQuestions[0].resolved = true
        XCTAssertEqual(self.separateCommitmentIssues(document, session: session),
                       ["Source for the cancelled proposal must not support current unrelated work", "The launch-date question must remain unanswered"])
    }

    func testSeparateCommitmentOracleRejectsSupersededReleaseAndUnrelatedReleaseCitation() {
        let session = self.separateCommitmentsSession()
        let expected = self.separateCommitmentsDocument(session)
        var historical = expected
        historical.decisions[0].superseded = true
        XCTAssertEqual(self.separateCommitmentIssues(historical, session: session), ["Retain the report-release decision"])
        var unrelated = expected
        unrelated.decisions[0].evidence.append(.init(segmentID: session.transcriptSegments[4].id,
                                                   quote: session.transcriptSegments[4].text))
        XCTAssertEqual(self.separateCommitmentIssues(unrelated, session: session), ["Retain the report-release decision"])
    }

    func testSupportReviewRecoversSeparateDecisionAndAssignedTaskFromRecapOnlyCandidate() async throws {
        let evidence: [[String: Any]] = [["sourceIndex": 0]]
        let recap: [[String: Any]] = [["text": "Иван подготовит отчёт к пятнице. Решили оставить текущую цену.", "evidence": evidence]]
        let candidate: [String: Any] = ["summary": recap, "decisions": [], "actions": [], "openQuestions": [], "changes": [], "answers": []]
        let corrected: [String: Any] = [
            "summary": recap,
            "decisions": [["text": "Решили оставить текущую цену.", "evidence": evidence]],
            "actions": [["title": "Подготовить отчёт", "text": "Подготовить отчёт.", "status": "requested", "urgency": "unspecified",
                         "owner": "Иван", "deadline": "к пятнице", "evidence": evidence]],
            "openQuestions": [], "changes": [], "answers": [],
        ]
        let transport = SupportReviewTransport(responses: [try Self.wireJSON(candidate), try Self.wireJSON(corrected)])
        let session = self.session()
        let fingerprint = PichiMeetingSummaryInput.fingerprint(session)
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.decisions.map(\.text), ["Решили оставить текущую цену."])
        let action = try XCTUnwrap(result.actions.first)
        XCTAssertEqual(action.owner, "Иван")
        XCTAssertEqual(action.deadline, "к пятнице")
        XCTAssertEqual(action.status, .requested)
        XCTAssertEqual(action.evidence.map(\.segmentID), [self.id])
        XCTAssertEqual(PichiMeetingSummaryInput.fingerprint(session), fingerprint)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2, "Coverage recovery shares the existing single review, with no extra inference pass")
        let input = try XCTUnwrap(requests[1].messages.last?["content"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        let sources = try ModelSource.catalog(from: fields)
        XCTAssertEqual(sources.map(\.text), session.transcriptSegments.map(\.text),
                       "Omission recovery must retain every original excerpt regardless of JSON key order")
        XCTAssertEqual(sources.map(\.sourceIndex), Array(sources.indices))
        XCTAssertEqual(try Self.wireJSON(try XCTUnwrap(fields["candidate"] as? [String: Any])), try Self.wireJSON(candidate),
                       "The reviewer must receive the entire fallible candidate, including its omitted tasks")
        XCTAssertEqual(input, try Self.wireJSON(fields), "Review input must use the canonical complete JSON payload")
    }

    func testSupportReviewReplacesPendingChoiceWithUnresolvedQuestionAndKeepsUnknownAssignment() async throws {
        var session = self.session()
        session.transcriptSegments[0].text = "Equipment is installed. Can the final materials be sent to the customer?"
        var closing = session.transcriptSegments[0]
        closing.id = UUID()
        closing.start = .init(value: 60_000, timescale: 1000)
        closing.text = "Please find out whether a refund is possible. No refund decision has been made yet."
        session.transcriptSegments.append(closing)
        func item(_ text: String, index: Int) -> [String: Any] {
            ["text": text, "evidence": [["sourceIndex": index]]]
        }
        let recap = [item("Equipment is installed; refund eligibility is unresolved.", index: 1)]
        let candidate: [String: Any] = ["summary": recap, "decisions": [item("No refund decision has been made.", index: 1)],
                                        "actions": [], "openQuestions": [], "changes": [], "answers": []]
        let corrected: [String: Any] = [
            "summary": [item("Equipment is installed.", index: 0), item("Refund eligibility is unresolved.", index: 1)],
            "decisions": [],
            "actions": [["title": "Check refund eligibility", "text": "Find out whether a refund is possible.",
                         "status": "requested", "urgency": "unspecified", "owner": NSNull(), "deadline": NSNull(),
                         "evidence": [["sourceIndex": 1]]]],
            "openQuestions": [item("Can the final materials be sent?", index: 0), item("Is a refund possible?", index: 1)],
            "changes": [], "answers": [],
        ]
        let transport = SupportReviewTransport(responses: [try Self.wireJSON(candidate), try Self.wireJSON(corrected)])
        let original = self.configuration()
        let configuration = PichiMeetingSummaryConfiguration(providerID: original.providerID, modelID: original.modelID,
                                                              baseURL: original.baseURL, apiKey: original.apiKey, language: "en")
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: configuration)
        XCTAssertTrue(result.decisions.isEmpty, "A pending or absent decision is a status, not a chosen option")
        XCTAssertEqual(result.openQuestions.count, 2)
        XCTAssertTrue(result.openQuestions.allSatisfy { $0.resolved == nil })
        XCTAssertEqual(result.openQuestions.last?.evidence.map(\.segmentID), [closing.id])
        XCTAssertEqual(result.actions.first?.status, .requested)
        XCTAssertNil(result.actions.first?.owner)
        XCTAssertNil(result.actions.first?.deadline)
        XCTAssertNoThrow(try result.validated(against: PichiMeetingSummaryInput.turns(for: session)))
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2, "An unrelated later status must not create an answer-ledger update")
    }

    func testSupportReviewPreservesValidShortQuotesFromCompatibleAPI() async throws {
        // An OpenAI-compatible endpoint need not select a catalog index. Its
        // valid short quote must retain the exact evidence, owner and deadline
        // after revision, rather than becoming unresolvable quote-only context.
        let valid = self.document()
        let transport = RepairTransport(responses: [try self.json(valid)])
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: self.session(), configuration: self.configuration(endpoint: "http://127.0.0.1:1234/v1"))
        XCTAssertEqual(result, valid)
        let recorded = await transport.recordedRequests
        XCTAssertEqual(recorded.count, 2)
        let input = try XCTUnwrap(recorded[1].messages.last?["content"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        let sources = try ModelSource.catalog(from: fields)
        XCTAssertEqual(sources.map(\.text), [self.turns[0].text, valid.actions[0].evidence[0].quote],
                       "Keep the full original window plus exact validated candidate excerpt")
        let projected = try XCTUnwrap(fields["candidate"] as? [String: Any])
        let action = try XCTUnwrap((projected["actions"] as? [[String: Any]])?.first)
        let evidence = try XCTUnwrap(action["evidence"] as? [[String: Any]])
        XCTAssertEqual(evidence.first?["sourceIndex"] as? Int, 1)
        XCTAssertNil(evidence.first?["quote"])
        XCTAssertNil(evidence.first?["segmentID"])
        XCTAssertEqual(result.actions[0].owner, "Иван")
        XCTAssertEqual(result.actions[0].deadline, "к пятнице")
    }

    func testASupportReviewThatStaysInvalidRejectsWithoutAnExtractionOnlyFallback() async throws {
        for reviewed in ["{}", try self.referenceResponse(999)] {
            let transport = SupportReviewTransport(responses: [try self.referenceResponse(0), reviewed, reviewed])
            do {
                _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                    .generate(session: self.session(), configuration: self.configuration())
                XCTFail("A valid extraction cannot mask an invalid support review")
            } catch PichiMeetingSummaryError.invalidOutput {
            } catch is PichiMeetingSummaryValidationIssue {
            }
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 3, "One regeneration of a rejected review and no extraction-only fallback")
        }
    }

    /// A 93-minute meeting lost its whole summary in part 14 of 15, because the review of one part was wrong once.
    func testOneWrongReviewDoesNotCostTheMeetingItsSummary() async throws {
        let valid = try self.json(self.document())
        for wrong in ["{}", try self.referenceResponse(999), try self.json(self.document(owner: "Неизвестный"))] {
            let transport = SupportReviewTransport(responses: [try self.referenceResponse(0), wrong, valid])
            let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: self.session(), configuration: self.configuration())
            XCTAssertEqual(result, self.document())
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 3)
            XCTAssertEqual(requests[1].messages.last?["content"] as? String, requests[2].messages.last?["content"] as? String,
                           "The second try reads the same input, never the rejected answer")
        }
    }

    func testATaskKeepsNoOwnerOrDeadlineThatItsSourceDoesNotState() async throws {
        let wrong = try self.json(self.document(owner: "Неизвестный", deadline: "к среде"))
        var expected = self.document()
        expected.actions[0].owner = nil
        expected.actions[0].deadline = nil
        let extracted = RepairTransport(responses: [wrong, wrong])
        let fromExtraction = try await PichiMeetingSummaryGenerator { try await extracted.complete($0) }
            .generate(session: self.session(), configuration: self.configuration())
        XCTAssertEqual(fromExtraction, expected)
        let reviewed = SupportReviewTransport(responses: [try self.referenceResponse(0), wrong, wrong])
        let fromReview = try await PichiMeetingSummaryGenerator { try await reviewed.complete($0) }
            .generate(session: self.session(), configuration: self.configuration())
        XCTAssertEqual(fromReview, expected)
        // A stated owner stays when only the deadline is invented.
        var partly = self.document(deadline: "к среде")
        partly = try PichiMeetingSummaryDocument.decode(self.json(partly), turns: self.turns, clearingUnstatedAttribution: true)
        XCTAssertEqual(partly.actions[0].owner, self.document().actions[0].owner)
        XCTAssertNil(partly.actions[0].deadline)
    }

    /// A long part whose review does not fit is divided, as one whose extraction does not fit.
    func testACutOffReviewDividesALongPart() async throws {
        var session = self.session()
        let template = session.transcriptSegments[0]
        session.transcriptSegments = (0..<4).map { index in
            var turn = template
            turn.id = UUID()
            turn.start = .init(value: Int64(index * 60_000), timescale: 1000)
            turn.text = "Мысль \(index). " + String(repeating: "Русская речь. ", count: 25)
            return turn
        }
        let extraction = try self.referenceResponse(0)
        let transport = SupportReviewTransport(responses: Array(repeating: extraction, count: 7), exhaustReview: true)
        let result = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: session, configuration: self.configuration())
        XCTAssertEqual(result.summary.flatMap(\.evidence).map(\.segmentID).first, session.transcriptSegments[0].id)
        let requests = await transport.requests
        XCTAssertGreaterThanOrEqual(requests.count, 6, "Both halves are written and reviewed again")
    }

    func testSupportReviewOutputLimitDoesNotPublishExtractionOnlyResult() async throws {
        let transport = SupportReviewTransport(responses: [try self.referenceResponse(0)], exhaustReview: true)
        do {
            _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
                .generate(session: self.session(), configuration: self.configuration())
            XCTFail("Truncated review must fail closed")
        } catch PichiMeetingSummaryError.outputLimit {}
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testSupportReviewCancellationJoinsCompletionThenReleasesSnapshot() async throws {
        let entered = expectation(description: "Support review entered")
        let transport = SupportReviewTransport(responses: [try self.referenceResponse(0)], reviewEntered: entered)
        let generator = PichiMeetingSummaryGenerator(complete: { try await transport.complete($0) }, prepare: { configuration in
            .init(configuration: configuration, release: { await transport.release() })
        })
        let task = Task { try await generator.generate(session: self.session(), configuration: self.configuration()) }
        await fulfillment(of: [entered], timeout: 5)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled review cannot publish candidate") }
        catch { XCTAssertTrue(error is CancellationError) }
        let events = await transport.events
        XCTAssertEqual(events, ["review-entered", "review-joined", "release"], "Model restoration follows joined inference cancellation")
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
    }

    func testSupportReviewUsesArtifactReasoningAndOriginalStructuredSchema() async throws {
        var configuration = self.configuration()
        configuration.modelArtifactID = "synthetic-artifact"
        configuration.inferenceModelID = "owned-fixture-alias"
        configuration.execution = .extended
        configuration.execution.reasoningParameter = "think"
        configuration.execution.reasoningValue = "true"
        let transport = SupportReviewTransport(responses: [try self.referenceResponse(0), try self.referenceResponse(0)])
        _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: self.session(), configuration: configuration)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        for config in requests {
            XCTAssertEqual(config.model, "owned-fixture-alias")
            XCTAssertEqual(config.extraParameters["summary_artifact_id"] as? String, "synthetic-artifact")
            XCTAssertEqual(config.extraParameters["think"] as? Bool, true)
            XCTAssertEqual(config.timeoutSeconds, 900)
            XCTAssertEqual(config.maxTokens, 8192)
            XCTAssertEqual((config.extraParameters["options"] as? [String: Int])?["num_ctx"], 16384)
            let format = try XCTUnwrap(config.extraParameters["response_format"] as? [String: Any])
            let schema = try XCTUnwrap((format["json_schema"] as? [String: Any])?["schema"] as? [String: Any])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            XCTAssertNotNil(properties["actions"])
            XCTAssertNil(properties["resolutions"], "Revision returns the existing complete document, not a new ledger/patch schema")
        }
    }

    private nonisolated static func wireJSON(_ fields: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
    }

    private actor SupportReviewTransport {
        var requests: [LLMClient.Config] = []
        var events: [String] = []
        let responses: [String]
        let exhaustReview: Bool
        let reviewEntered: XCTestExpectation?
        init(responses: [String], exhaustReview: Bool = false, reviewEntered: XCTestExpectation? = nil) {
            self.responses = responses
            self.exhaustReview = exhaustReview
            self.reviewEntered = reviewEntered
        }
        func complete(_ config: LLMClient.Config) async throws -> String {
            self.requests.append(config)
            if self.requests.count == 2 {
                if self.exhaustReview { throw PichiMeetingSummaryError.outputLimit }
                if let entered = self.reviewEntered {
                    self.events.append("review-entered")
                    entered.fulfill()
                    defer { self.events.append("review-joined") }
                    try await Task.sleep(for: .seconds(30))
                }
            }
            guard self.responses.indices.contains(self.requests.count - 1) else { throw URLError(.badServerResponse) }
            return try PichiMeetingSummaryTests.scriptedLedgerReceipts(self.responses[self.requests.count - 1], config: config)
        }
        func release() { self.events.append("release") }
    }

    /// Migrate existing scripted lifecycle fixtures to explicit event receipts.
    /// This is test data assembly, not provider compatibility or semantic judgment.
    /// Deliberately bad indexes, citations, status and duplicates stay bad.
    private nonisolated static func scriptedLedgerReceipts(_ response: String, config: LLMClient.Config) throws -> String {
        guard (config.messages.first?["content"] as? String ?? "").hasPrefix("Reconcile meeting"),
              let raw = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any],
              let updates = raw["updates"] as? [[String: Any]] else { return response }
        let input = try XCTUnwrap(config.messages.last?["content"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
        let events = try XCTUnwrap(fields["changes"] as? [[String: Any]])
        let sources = try ModelSource.catalog(from: fields)
        var receipts = try events.map { ["changeIndex": try XCTUnwrap($0["changeIndex"] as? Int), "matches": []] as [String: Any] }
        for update in updates {
            let candidate = candidates.first { $0["index"] as? Int == update["index"] as? Int }
            let evidence = (update["evidence"] as? [[String: Any]] ?? []).map { citation -> [String: Any] in
                if citation["sourceIndex"] != nil { return citation }
                let source = sources.first { $0.text == citation["quote"] as? String }
                return ["sourceIndex": source?.sourceIndex ?? 999]
            }
            let eventIndex = events.firstIndex { event in
                let item = event["item"] as? [String: Any]
                let choices = item?["evidence"] as? [[String: Any]] ?? []
                return evidence.contains { citation in choices.contains { $0["sourceIndex"] as? Int == citation["sourceIndex"] as? Int } }
            } ?? 0
            let item = (candidate ?? candidates.first)?["item"] as? [String: Any]
            let original = (item?["evidence"] as? [[String: Any]])?.prefix(1).map { $0 } ?? [["sourceIndex": 999]]
            var match: [String: Any] = ["index": update["index"] ?? NSNull(), "originalEvidence": original, "laterEvidence": evidence]
            if let status = update["status"] { match["status"] = status }
            var matches = receipts[eventIndex]["matches"] as? [[String: Any]] ?? []
            matches.append(match)
            receipts[eventIndex]["matches"] = matches
        }
        return try self.wireJSON(["resolutions": receipts])
    }

    /// Existing extraction/ledger fixtures are not semantic model judges. Their
    /// explicit identity reviewer returns the projected candidate and records the
    /// extra call, while preserving each original stage's assertions/script index.
    /// Review-specific contrast/failure tests below use fully scripted reviewers.
    private nonisolated static func identityReview(_ config: LLMClient.Config) throws -> String? {
        guard (config.messages.first?["content"] as? String ?? "").hasPrefix("Review meeting support and omissions") else { return nil }
        let input = try XCTUnwrap(config.messages.last?["content"] as? String)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
        _ = try ModelSource.catalog(from: fields)
        let candidate = try XCTUnwrap(fields["candidate"] as? [String: Any])
        return String(decoding: try JSONSerialization.data(withJSONObject: candidate), as: UTF8.self)
    }

    /// The model sees this projection only. Persistence IDs belong to the runtime,
    /// and private fixture catalogs must never be serialized into a request.
    private nonisolated struct ModelSource: Decodable, Sendable {
        let sourceIndex: Int
        let seconds: TimeInterval
        let speaker: String
        let text: String

        static func catalog(from fields: [String: Any]) throws -> [Self] {
            func checkIdentityFields(_ value: Any) throws {
                if let object = value as? [String: Any] {
                    guard object["id"] == nil, object["segmentID"] == nil else {
                        XCTFail("A persistence identity leaked into model-facing input")
                        throw PichiMeetingSummaryError.invalidOutput
                    }
                    for child in object.values { try checkIdentityFields(child) }
                } else if let array = value as? [Any] {
                    for child in array { try checkIdentityFields(child) }
                }
            }
            try checkIdentityFields(fields)
            let choices = try XCTUnwrap(fields["sources"] as? [[String: Any]])
            guard choices.allSatisfy({ Set($0.keys) == Set(["sourceIndex", "seconds", "speaker", "text"]) }) else {
                XCTFail("Fake completions must consume the actual compact source projection")
                throw PichiMeetingSummaryError.invalidOutput
            }
            return try JSONDecoder().decode([Self].self, from: JSONSerialization.data(withJSONObject: choices))
        }
    }

    private actor OutputBudgetTransport {
        var recordedRequests: [LLMClient.Config] = []
        var requests: [LLMClient.Config] { recordedRequests.filter { !Self.isReview($0) } }
        private static func isReview(_ config: LLMClient.Config) -> Bool {
            (config.messages.first?["content"] as? String ?? "").hasPrefix("Review meeting support and omissions")
        }
        var successfulExtractionSources: [PichiMeetingSummarySource] = []
        var truncations = 0
        let maximumSourceCharacters: Int
        let originalTurns: [PichiMeetingSummaryTurn]
        var truncateFirstReduction: Bool
        let invalidFirst: Bool
        let alternateInvalid: Bool

        init(maximumSourceCharacters: Int, originalTurns: [PichiMeetingSummaryTurn], truncateFirstReduction: Bool = false,
             invalidFirst: Bool = false, alternateInvalid: Bool = false) {
            self.maximumSourceCharacters = maximumSourceCharacters
            self.originalTurns = originalTurns
            self.truncateFirstReduction = truncateFirstReduction
            self.invalidFirst = invalidFirst
            self.alternateInvalid = alternateInvalid
        }

        func complete(_ config: LLMClient.Config) throws -> String {
            self.recordedRequests.append(config)
            if let reviewed = try PichiMeetingSummaryTests.identityReview(config) { return reviewed }
            if self.invalidFirst, self.requests.count == 1 || (self.alternateInvalid && self.requests.count % 2 == 1) { return "{}" }
            let input = try XCTUnwrap(config.messages.last?["content"] as? String)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: fields)
            let reducing = fields["recap"] != nil
            if sources.reduce(0, { $0 + $1.text.count }) > self.maximumSourceCharacters || (reducing && self.truncateFirstReduction) {
                self.truncations += 1
                self.truncateFirstReduction = false
                throw PichiMeetingSummaryError.outputLimit
            }
            if !reducing {
                self.successfulExtractionSources += try sources.map { source in
                    let matches = self.originalTurns.filter {
                        $0.seconds == source.seconds && $0.speaker == source.speaker && $0.text.contains(source.text)
                    }
                    guard Set(matches.map(\.id)).count == 1, let original = matches.first else {
                        XCTFail("Synthetic observations need an unambiguous original source; never fabricate a UUID")
                        throw PichiMeetingSummaryError.invalidOutput
                    }
                    return .init(sourceIndex: source.sourceIndex, id: original.id, seconds: source.seconds, speaker: source.speaker, text: source.text)
                }
            }
            let response: [String: Any] = ["summary": [["text": "Обсудили пункт.", "evidence": [["sourceIndex": 0]]]],
                                           "decisions": [], "actions": [], "openQuestions": [], "changes": [], "answers": []]
            return String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
        }
    }

    private func json(_ document: PichiMeetingSummaryDocument) throws -> String {
        String(decoding: try JSONEncoder().encode(document), as: UTF8.self)
    }

    private actor RepairTransport {
        var recordedRequests: [LLMClient.Config] = []
        var requests: [LLMClient.Config] { recordedRequests.filter { !Self.isReview($0) } }
        private static func isReview(_ config: LLMClient.Config) -> Bool {
            (config.messages.first?["content"] as? String ?? "").hasPrefix("Review meeting support and omissions")
        }
        let responses: [String]
        let failTransport: Bool

        init(responses: [String], failTransport: Bool = false) {
            self.responses = responses
            self.failTransport = failTransport
        }

        func complete(_ config: LLMClient.Config) throws -> String {
            self.recordedRequests.append(config)
            if let reviewed = try PichiMeetingSummaryTests.identityReview(config) { return reviewed }
            if self.failTransport { throw URLError(.cannotConnectToHost) }
            let index = self.requests.count - 1
            guard self.responses.indices.contains(index) else { throw URLError(.badServerResponse) }
            return try PichiMeetingSummaryTests.scriptedLedgerReceipts(self.responses[index], config: config)
        }
    }

    func testSummaryExecutionIdentityAndBounds() throws {
        var configuration = self.configuration()
        let standard = configuration.cacheIdentity
        configuration.execution = .extended
        XCTAssertNotEqual(standard, configuration.cacheIdentity)
        let extended = configuration.cacheIdentity
        configuration.execution.reasoningParameter = "enable_thinking"
        configuration.execution.reasoningValue = "true"
        XCTAssertNotEqual(extended, configuration.cacheIdentity)
        XCTAssertNoThrow(try configuration.validate())
        for invalid in [
            PichiMeetingSummaryExecution(contextTokens: 65536, outputTokens: 8192, requestSeconds: 900, attemptSeconds: 3600),
            .init(contextTokens: 8192, outputTokens: 8192, requestSeconds: 180, attemptSeconds: 600),
            .init(contextTokens: 8192, outputTokens: 3000, requestSeconds: 180, attemptSeconds: 3601),
            .init(contextTokens: 8192, outputTokens: 3000, requestSeconds: .nan, attemptSeconds: 600),
        ] {
            configuration.execution = invalid
            XCTAssertThrowsError(try configuration.validate())
        }
    }

    @MainActor
    func testSummarySnapshotsCanonicalProviderReasoningAndBudget() throws {
        let suite = "SummaryExecutionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let preferences = PichiMeetingSummarySettings(defaults: defaults)
        let model = "fixture-\(UUID().uuidString)"
        let settings = SettingsStore.shared
        defer {
            defaults.removePersistentDomain(forName: suite)
            settings.setReasoningConfig(nil, forModel: model, provider: "ollama")
        }
        preferences.modelID = model
        preferences.timeBudget = .extended
        settings.setReasoningConfig(.init(parameterName: "enable_thinking", parameterValue: "true"), forModel: model, provider: "ollama")
        XCTAssertEqual(preferences.localReasoningSelection(settings: settings), "enabled")
        let snapshot = try preferences.configuration(sessionLanguage: "ru", settings: settings)
        XCTAssertEqual(snapshot.execution.reasoningParameter, "enable_thinking")
        XCTAssertEqual(snapshot.execution.reasoningValue, "true")
        XCTAssertEqual(snapshot.execution.contextTokens, 16384)
        settings.setReasoningConfig(.disabled, forModel: model, provider: "ollama")
        preferences.timeBudget = .standard
        let changed = try preferences.configuration(sessionLanguage: "ru", settings: settings)
        XCTAssertNil(changed.execution.reasoningParameter)
        XCTAssertEqual(changed.execution.contextTokens, 8192)
        XCTAssertEqual(snapshot.execution.reasoningValue, "true", "An active attempt must not reread mutable settings")
        preferences.setLocalReasoningSelection("enabled", settings: settings)
        XCTAssertEqual(preferences.localReasoningSelection(settings: settings), "enabled")
        preferences.setLocalReasoningSelection("disabled", settings: settings)
        XCTAssertEqual(preferences.localReasoningSelection(settings: settings), "disabled")
        preferences.setLocalReasoningSelection("default", settings: settings)
        XCTAssertEqual(preferences.localReasoningSelection(settings: settings), "default")
        XCTAssertNotEqual(snapshot.cacheIdentity, changed.cacheIdentity)
    }

    func testNativeThinkingPreservesSupportedProtocolValuesAndRejectsUnknownOnes() throws {
        XCTAssertEqual(try PichiMeetingSummaryTransport.ollamaThinking([:]) as? Bool, false)
        for name in ["think", "thinking", "enable_thinking"] {
            XCTAssertEqual(try PichiMeetingSummaryTransport.ollamaThinking([name: true]) as? Bool, true)
            XCTAssertEqual(try PichiMeetingSummaryTransport.ollamaThinking([name: "false"]) as? Bool, false)
            XCTAssertThrowsError(try PichiMeetingSummaryTransport.ollamaThinking([name: "maximum"]))
        }
        for level in ["low", "medium", "high"] {
            XCTAssertEqual(try PichiMeetingSummaryTransport.ollamaThinking(["reasoning_effort": level]) as? String, level)
        }
        XCTAssertEqual(try PichiMeetingSummaryTransport.ollamaThinking(["reasoning_effort": "none"]) as? Bool, false)
        XCTAssertThrowsError(try PichiMeetingSummaryTransport.ollamaThinking(["reasoning_effort": "ultra"]))
    }

    func testExtendedExecutionSurvivesStructuredRepairOnEveryRequest() async throws {
        let transport = RepairTransport(responses: ["invalid JSON", try self.referenceResponse(0)])
        var configuration = self.configuration()
        configuration.execution = .extended
        configuration.execution.reasoningParameter = "enable_thinking"
        configuration.execution.reasoningValue = "true"
        _ = try await PichiMeetingSummaryGenerator { try await transport.complete($0) }
            .generate(session: self.session(), configuration: configuration)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        for config in requests {
            XCTAssertEqual(config.timeoutSeconds, 900)
            XCTAssertEqual(config.maxTokens, 8192)
            let request = try PichiMeetingSummaryTransport.ollamaRequest(config)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["think"] as? Bool, true)
            XCTAssertNil((body["options"] as? [String: Any])?["temperature"], "Thinking keeps the artifact sampling defaults instead of forcing greedy decoding")
            XCTAssertEqual((body["options"] as? [String: Int])?["num_ctx"], 16384)
            XCTAssertEqual((body["options"] as? [String: Int])?["num_predict"], 8192)
        }
    }

    private actor DeadlineTransport {
        var calls = 0
        var joined = false
        func complete() async throws -> String {
            self.calls += 1
            defer { self.joined = true }
            try await Task.sleep(for: .seconds(30))
            return "unreachable"
        }
    }

    func testWholeAttemptDeadlineCancelsAndJoinsActiveCompletion() async throws {
        let transport = DeadlineTransport()
        var configuration = self.configuration()
        configuration.execution = .init(contextTokens: 8192, outputTokens: 3000, requestSeconds: 0.1, attemptSeconds: 0.1)
        do {
            _ = try await PichiMeetingSummaryGenerator { _ in try await transport.complete() }
                .generate(session: self.session(), configuration: configuration)
            XCTFail("Expected the complete attempt budget to expire")
        } catch PichiMeetingSummaryError.timeLimit {} catch { XCTFail("Unexpected error: \(error)") }
        let joined = await transport.joined
        let calls = await transport.calls
        XCTAssertTrue(joined, "Inference cancellation must finish before model restoration or another attempt")
        XCTAssertEqual(calls, 1, "A deadline must not start a repair or the next chunk")
    }

    func testArtifactSnapshotFreezesCopiedDigestAndDeletesOnlyOwnedAlias() async throws {
        let server = ArtifactServer()
        let configuration = self.configuration()
        let snapshot = try await PichiMeetingSummaryTransport.snapshot(configuration, load: { try await server.load($0) })
        let alias = try XCTUnwrap(snapshot.configuration.inferenceModelID)
        XCTAssertNotEqual(alias, configuration.modelID)
        XCTAssertEqual(snapshot.configuration.modelID, configuration.modelID)
        XCTAssertEqual(snapshot.configuration.modelArtifactID, ArtifactServer.digest)
        await server.retagSource()
        try await PichiMeetingSummaryTransport.verifyArtifact(ArtifactServer.digest, model: alias,
            baseURL: configuration.baseURL, apiKey: "", load: { try await server.load($0) })
        try await snapshot.release()
        try await snapshot.release()
        let models = await server.models
        let deletes = await server.deletes
        let unloads = await server.unloads
        XCTAssertEqual(unloads, [alias], "The model leaves memory once, by this attempt's own name")
        XCTAssertEqual(deletes, [alias])
        XCTAssertEqual(models.count, 2)
        XCTAssertEqual(models["unrelated:latest"], ArtifactServer.digest)
        XCTAssertEqual(models["fixture-model:latest"], ArtifactServer.changedDigest)
    }

    func testCopySourceRetagRaceRejectsAndCleansAlias() async throws {
        let server = ArtifactServer(changeDuringCopy: true)
        do {
            _ = try await PichiMeetingSummaryTransport.snapshot(self.configuration(), load: { try await server.load($0) })
            XCTFail("Changed source cannot be admitted")
        } catch { XCTAssertFalse(error is CancellationError) }
        let count = await server.models.count
        let deletes = await server.deletes
        XCTAssertEqual(count, 2)
        XCTAssertEqual(deletes.count, 1)
    }

    func testCopyUnknownOutcomeStillDeletesOnlyAttemptAlias() async throws {
        let server = ArtifactServer(failCopyAcknowledgement: true)
        do {
            _ = try await PichiMeetingSummaryTransport.snapshot(self.configuration(), load: { try await server.load($0) })
            XCTFail("Lost acknowledgement must reject")
        } catch { XCTAssertTrue(error is URLError) }
        let count = await server.models.count
        let deletes = await server.deletes
        XCTAssertEqual(count, 2)
        XCTAssertEqual(deletes.count, 1)
    }

    func testCancellationJoinsCopyAcknowledgementAndCleanup() async throws {
        let entered = expectation(description: "copy started")
        let gate = ArtifactCopyGate()
        let server = ArtifactServer(copyStarted: { entered.fulfill() }, gate: gate)
        let configuration = self.configuration()
        let task = Task { try await PichiMeetingSummaryTransport.snapshot(configuration, load: { try await server.load($0) }) }
        await fulfillment(of: [entered], timeout: 3)
        task.cancel()
        let before = await server.deletes
        XCTAssertTrue(before.isEmpty)
        await gate.release()
        do { _ = try await task.value; XCTFail("Must cancel after joining copy") }
        catch { XCTAssertTrue(error is CancellationError) }
        let deletes = await server.deletes
        let count = await server.models.count
        XCTAssertEqual(deletes.count, 1)
        XCTAssertEqual(count, 2)
    }

    func testCopyFailurePreservesCleanupFailureDiagnosis() async throws {
        let server = ArtifactServer(failCopyAcknowledgement: true, failDelete: true)
        do {
            _ = try await PichiMeetingSummaryTransport.snapshot(self.configuration(), load: { try await server.load($0) })
            XCTFail("Release failure must be surfaced")
        } catch let error as PichiMeetingSummaryCleanupError {
            XCTAssertEqual((error.underlying as? URLError)?.code, .cannotConnectToHost)
            XCTAssertEqual(error.localizedDescription, AppLocalization.format("Could not release temporary summary resources: %@", URLError(.cannotConnectToHost).localizedDescription))
        } catch { XCTFail("Cleanup diagnosis must survive the original copy failure: \(error)") }
        let deletes = await server.deletes
        XCTAssertEqual(deletes.count, 1)
    }

    func testNativeArtifactDriftFailsVerification() async throws {
        let server = ArtifactServer()
        let configuration = self.configuration()
        let snapshot = try await PichiMeetingSummaryTransport.snapshot(configuration, load: { try await server.load($0) })
        let alias = try XCTUnwrap(snapshot.configuration.inferenceModelID)
        await server.retag(alias)
        do {
            try await PichiMeetingSummaryTransport.verifyArtifact(ArtifactServer.digest, model: alias,
                baseURL: configuration.baseURL, apiKey: "", load: { try await server.load($0) })
            XCTFail("Mutated alias must fail closed")
        } catch { XCTAssertFalse(error is CancellationError) }
        try await snapshot.release()
    }

    func testOpaqueEndpointDoesNotPerformArtifactManagement() async throws {
        let configuration = self.configuration(endpoint: "http://127.0.0.1:1234/v1")
        let snapshot = try await PichiMeetingSummaryTransport.snapshot(configuration, load: { _ in
            XCTFail("Other providers retain the opaque model contract")
            throw URLError(.unsupportedURL)
        })
        XCTAssertNil(snapshot.configuration.modelArtifactID)
        XCTAssertNil(snapshot.configuration.inferenceModelID)
        try await snapshot.release()
    }

    func testArtifactIdentityExcludesAliasAndCredentials() {
        var first = self.configuration()
        first.modelArtifactID = ArtifactServer.digest
        first.inferenceModelID = "owned-first:snapshot"
        var second = first
        second.inferenceModelID = "owned-second:snapshot"
        XCTAssertEqual(first.cacheIdentity, second.cacheIdentity)
        second.modelArtifactID = ArtifactServer.changedDigest
        XCTAssertNotEqual(first.cacheIdentity, second.cacheIdentity)
        XCTAssertEqual(first.baseCacheIdentity, second.baseCacheIdentity)
        XCTAssertEqual(first.cacheIdentity.count, 64)
    }

    func testRelationReceiptRevisionInvalidatesPriorPromptCacheIdentity() throws {
        let configuration = self.configuration()
        for version in [19, 20, 21] {
            let priorPayload: [String: Any] = ["version": version, "provider": configuration.providerID,
                "model": configuration.modelID, "endpoint": configuration.baseURL, "language": configuration.language,
                "execution": configuration.execution.identity, "connection": configuration.connectionOptions]
            let priorData = try JSONSerialization.data(withJSONObject: priorPayload, options: [.sortedKeys])
            let priorIdentity = SHA256.hash(data: priorData).map { String(format: "%02x", $0) }.joined()
            XCTAssertNotEqual(configuration.baseCacheIdentity, priorIdentity,
                              "A summary from a prior generation contract cannot be treated as current without regeneration")
        }
    }

    @MainActor
    func testCachedArtifactResolvesDigestAndOfflineCacheIsHistorical() async throws {
        let session = self.session()
        var configuration = self.configuration()
        configuration.modelArtifactID = ArtifactServer.digest
        let store = MeetingSessionStore.shared
        try await store.create(session)
        do {
            let existing = try await store.existingSessionDirectory(for: session.id)
            let directory = try XCTUnwrap(existing)
            let artifact = PichiMeetingSummaryArtifact(version: 6,
                transcriptHash: PichiMeetingSummaryInput.fingerprint(session), configurationIdentity: configuration.cacheIdentity,
                generatedAt: Date(), document: self.document(), baseConfigurationIdentity: configuration.baseCacheIdentity,
                modelArtifactID: ArtifactServer.digest)
            try JSONEncoder().encode(artifact).write(to: directory.appendingPathComponent("pichi-meeting-summary.json"))
            let current = self.configuration()
            let changed = PichiMeetingSummaryController(generator: .init(complete: { _ in "" }, prepare: { .init(configuration: $0, release: {}) }, resolveArtifact: { _ in ArtifactServer.changedDigest }))
            await changed.refresh(session: session, configuration: current)
            XCTAssertNil(changed.document, "Online retag must invalidate cache")
            XCTAssertEqual(changed.savedMismatch, .settings, "The page says why the saved summary is gone")
            let offline = PichiMeetingSummaryController(generator: .init(complete: { _ in "" }, prepare: { .init(configuration: $0, release: {}) }, resolveArtifact: { _ in throw URLError(.cannotConnectToHost) }))
            await offline.refresh(session: session, configuration: current)
            XCTAssertEqual(offline.document, self.document())
            XCTAssertTrue(offline.documentIsHistorical)
            XCTAssertEqual(offline.documentConfiguration?.modelArtifactID, ArtifactServer.digest)
            let matching = PichiMeetingSummaryController(generator: .init(complete: { _ in "" }, prepare: { .init(configuration: $0, release: {}) }, resolveArtifact: { _ in ArtifactServer.digest }))
            await matching.refresh(session: session, configuration: current)
            XCTAssertEqual(matching.document, self.document())
            XCTAssertFalse(matching.documentIsHistorical)
            XCTAssertNil(matching.savedMismatch)
            var edited = session
            edited.transcriptSegments[0].text += " Edited."
            await matching.refresh(session: edited, configuration: current)
            XCTAssertNil(matching.document, "Edited words no longer support the saved conclusions")
            XCTAssertEqual(matching.savedMismatch, .meeting)
        } catch { try await store.delete(id: session.id); throw error }
        try await store.delete(id: session.id)
    }

    func testGeneratorPublishesPinnedProvenanceAfterExactlyOneRelease() async throws {
        let server = ArtifactServer()
        let expected = self.document()
        let raw = try self.json(expected)
        let generator = PichiMeetingSummaryGenerator(complete: { config in
            XCTAssertTrue(config.model.hasPrefix("summary-attempt-"))
            XCTAssertEqual(config.extraParameters["summary_artifact_id"] as? String, ArtifactServer.digest)
            return raw
        }, prepare: { try await PichiMeetingSummaryTransport.snapshot($0, load: { try await server.load($0) }) })
        let result = try await generator.generateWithProvenance(session: self.session(), configuration: self.configuration())
        XCTAssertEqual(result.document, expected)
        XCTAssertEqual(result.configuration.modelID, "fixture-model")
        XCTAssertEqual(result.configuration.modelArtifactID, ArtifactServer.digest)
        let deletes = await server.deletes
        XCTAssertEqual(deletes.count, 1)
    }

    @MainActor
    func testLegacySavedActionShapeLoadsWithMatchingProvenanceWithoutImplicitAgreement() async throws {
        let session = self.session()
        let configuration = self.configuration()
        var legacy = self.document()
        legacy.actions[0].title = nil
        legacy.actions[0].status = nil
        legacy.actions[0].urgency = nil
        let store = MeetingSessionStore.shared
        try await store.create(session)
        do {
            let savedDirectory = try await store.existingSessionDirectory(for: session.id)
            let directory = try XCTUnwrap(savedDirectory)
            let artifact = PichiMeetingSummaryArtifact(version: 6,
                transcriptHash: PichiMeetingSummaryInput.fingerprint(session), configurationIdentity: configuration.cacheIdentity,
                generatedAt: Date(), document: legacy, baseConfigurationIdentity: configuration.baseCacheIdentity)
            try JSONEncoder().encode(artifact).write(to: directory.appendingPathComponent("pichi-meeting-summary.json"), options: .atomic)
            let controller = PichiMeetingSummaryController(generator: .init(complete: { _ in
                XCTFail("Viewing a saved legacy shape must not call inference")
                throw LLMError.invalidResponse
            }))
            await controller.refresh(session: session, configuration: configuration)
            XCTAssertEqual(controller.document, legacy)
            XCTAssertNil(controller.document?.actions[0].status)
            XCTAssertNil(controller.document?.actions[0].urgency)
            XCTAssertFalse(controller.documentIsHistorical, "This fixture's current provenance matches; it is not a cache migration test")
        } catch { try await store.delete(id: session.id); throw error }
        try await store.delete(id: session.id)
    }

    func testGeneratorFailureJoinsOwnedAliasRelease() async throws {
        let server = ArtifactServer()
        let generator = PichiMeetingSummaryGenerator(complete: { _ in throw URLError(.cannotConnectToHost) },
            prepare: { try await PichiMeetingSummaryTransport.snapshot($0, load: { try await server.load($0) }) })
        do {
            _ = try await generator.generate(session: self.session(), configuration: self.configuration())
            XCTFail("Inference failure must remain rejected")
        } catch { XCTAssertTrue(error is URLError) }
        let deletes = await server.deletes
        let count = await server.models.count
        XCTAssertEqual(deletes.count, 1)
        XCTAssertEqual(count, 2)
    }

    private actor ArtifactCopyGate {
        var continuation: CheckedContinuation<Void, Never>?
        var released = false
        func wait() async { if !self.released { await withCheckedContinuation { self.continuation = $0 } } }
        func release() { self.released = true; self.continuation?.resume(); self.continuation = nil }
    }

    private actor ArtifactServer {
        static let digest = String(repeating: "a", count: 64)
        static let changedDigest = String(repeating: "b", count: 64)
        var models = ["fixture-model:latest": digest, "unrelated:latest": digest]
        var deletes: [String] = []
        var unloads: [String] = []
        let changeDuringCopy: Bool
        let failCopyAcknowledgement: Bool
        let failDelete: Bool
        let copyStarted: @Sendable () -> Void
        let gate: ArtifactCopyGate?
        init(changeDuringCopy: Bool = false, failCopyAcknowledgement: Bool = false, failDelete: Bool = false,
             copyStarted: @escaping @Sendable () -> Void = {}, gate: ArtifactCopyGate? = nil) {
            self.changeDuringCopy = changeDuringCopy
            self.failCopyAcknowledgement = failCopyAcknowledgement
            self.failDelete = failDelete
            self.copyStarted = copyStarted
            self.gate = gate
        }
        func retagSource() { self.models["fixture-model:latest"] = Self.changedDigest }
        func retag(_ model: String) { self.models[model] = Self.changedDigest }
        func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url.path == "/api/tags" {
                let data = try JSONSerialization.data(withJSONObject: ["models": self.models.map { ["name": $0.key, "digest": $0.value] }])
                return (data, response)
            }
            let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            let body = fields.compactMapValues { $0 as? String }
            if url.path == "/api/generate" {
                let model = try XCTUnwrap(body["model"])
                XCTAssertNotNil(self.models[model], "The unload comes before the name is deleted")
                XCTAssertEqual(fields["keep_alive"] as? Int, 0)
                XCTAssertNil(body["prompt"])
                self.unloads.append(model)
                // Freeing memory early is a courtesy; a server that refuses it cannot fail the summary.
                throw URLError(.badServerResponse)
            } else if url.path == "/api/copy" {
                self.copyStarted()
                if let gate { await gate.wait() }
                let destination = try XCTUnwrap(body["destination"])
                XCTAssertNil(self.models[destination])
                self.models[destination] = self.changeDuringCopy ? Self.changedDigest : Self.digest
                if self.failCopyAcknowledgement { throw URLError(.networkConnectionLost) }
            } else if url.path == "/api/delete" {
                let model = try XCTUnwrap(body["model"])
                XCTAssertTrue(model.hasPrefix("summary-attempt-"))
                self.deletes.append(model)
                if self.failDelete { throw URLError(.cannotConnectToHost) }
                self.models.removeValue(forKey: model)
            } else { XCTFail("Unexpected management request") }
            return (Data(), response)
        }
    }

    private func configuration(endpoint: String = "http://127.0.0.1:11434/v1", language: String = "ru") -> PichiMeetingSummaryConfiguration {
        .init(providerID: "fixture", modelID: "fixture-model", baseURL: endpoint, apiKey: "", language: language)
    }

    private func session() -> MeetingSession {
        let microphone = MeetingMicrophoneIdentity(captureDeviceID: "fixture-microphone", displayName: "Mic")
        var session = MeetingSession(configuration: .init(mode: .inRoom, title: "Synthetic meeting", languageCode: "ru", microphone: microphone),
                                     timebase: .init(startedHostTime: 1, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                                     firstPresentationTime: .init(value: 0, timescale: 1000)))
        let trackID = UUID()
        let speakerID = UUID()
        session.audioTracks = [.init(id: trackID, kind: .microphone, sourceIdentifier: "fixture", sourceDisplayName: "Mic",
                                     format: nil, timebase: session.timebase, health: .waiting, chunks: [])]
        session.speakers = [.init(id: speakerID, displayName: "Иван", diarizationClusterID: "fixture",
                                  trackKind: .microphone, isLocalUser: false, identityCandidates: [])]
        session.transcriptSegments = [.init(id: self.id, start: .init(value: 0, timescale: 1000), end: .init(value: 1000, timescale: 1000),
                                            sourceTrackID: trackID, speakerID: speakerID, text: self.turns[0].text,
                                            revision: 0, status: .final, overlap: .none, completeness: .complete)]
        return session
    }

    /// Exact invented speech from the native E2E fixture, without app history,
    /// persistence IDs, audio or a golden answer in any model-facing prompt.
    private func separateCommitmentsSession() -> MeetingSession {
        var session = self.session()
        let template = session.transcriptSegments[0]
        let speakerA = UUID()
        let speakerB = UUID()
        session.speakers = [(speakerA, "Тестовый участник А"), (speakerB, "Тестовый участник Б")].map { id, name in
            .init(id: id, displayName: name, diarizationClusterID: "synthetic-\(name)",
                  trackKind: .microphone, isLocalUser: false, identityCandidates: [])
        }
        let texts = [
            "Это полностью синтетическая встреча для E2E. Обсуждаем тестовый выпуск Ёж и работу API.",
            "Решили выпустить тестовый отчёт после проверки, без изменения пользовательских данных.",
            "Я, Тестовый участник Б, подготовлю тестовый отчёт к пятнице. Это согласованная задача обычной срочности.",
            "Я, Тестовый участник А, сегодня проверю русский текст, буквы Ё и ё, а также English API labels.",
            "Предложение заменить API endpoint отменили. Остаётся прежний адрес, новые credentials не нужны.",
            "Срок запуска тестового выпуска пока не определён. Кто подтвердит дату запуска? Это открытый вопрос.",
            "После проверки сравним решения, задачи и открытые вопросы. На этом синтетическая встреча завершена.",
        ]
        session.transcriptSegments = texts.enumerated().map { index, text in
            var segment = template
            segment.id = UUID()
            segment.start = .init(value: Int64(index * 15_000), timescale: 1000)
            segment.end = .init(value: Int64(index * 15_000 + 10_000), timescale: 1000)
            segment.speakerID = [speakerA, speakerA, speakerB, speakerA, speakerB, speakerA, speakerB][index]
            segment.text = text
            return segment
        }
        return session
    }

    private func separateCommitmentsDocument(_ session: MeetingSession) -> PichiMeetingSummaryDocument {
        func item(_ text: String, _ index: Int) -> PichiMeetingSummaryItem {
            let segment = session.transcriptSegments[index]
            return .init(text: text, evidence: [.init(segmentID: segment.id, quote: segment.text)])
        }
        var a = item("Проверить русский текст, Ё и ё и English API labels.", 3)
        a.title = "Проверить текст"
        a.owner = "Тестовый участник А"
        a.deadline = "сегодня"
        a.status = .agreed
        a.urgency = .unspecified
        var b = item("Подготовить тестовый отчёт.", 2)
        b.title = "Подготовить отчёт"
        b.owner = "Тестовый участник Б"
        b.deadline = "к пятнице"
        b.status = .agreed
        b.urgency = .normal
        return .init(summary: [item("Синтетический выпуск Ёж и API.", 0), item("Замену API endpoint отменили; прежний адрес остаётся.", 4)],
                     decisions: [item("Выпустить тестовый отчёт после проверки без изменения пользовательских данных.", 1)],
                     actions: [a, b], openQuestions: [item("Кто подтвердит дату запуска?", 5)])
    }

    /// Fixture-specific semantic oracle. It deliberately adds no heuristic to the
    /// production validator and never gives expected answers to real inference.
    private func separateCommitmentIssues(_ document: PichiMeetingSummaryDocument, session: MeetingSession) -> [String] {
        var issues: [String] = []
        func check(_ condition: Bool, _ message: String) { if !condition { issues.append(message) } }
        let aTasks = document.actions.filter { $0.owner == "Тестовый участник А" }
        let bTasks = document.actions.filter { $0.owner == "Тестовый участник Б" }
        check(aTasks.count == 1, "Retain exactly one A text-check commitment")
        check(bTasks.count == 1, "Retain exactly one B report commitment")
        if let a = aTasks.first {
            check(a.status == .agreed, "A commitment must be agreed")
            check(a.deadline == "сегодня", "A deadline must be literal сегодня")
            check(a.urgency == .unspecified, "A's today deadline does not imply urgency")
            check(a.superseded != true, "A's uncompleted commitment remains current")
            check(Set(a.evidence.map(\.segmentID)) == Set([session.transcriptSegments[3].id]), "A evidence must support only A's text-check task")
        }
        if let b = bTasks.first {
            check(b.status == .agreed, "B commitment must be agreed")
            check(b.deadline == "к пятнице", "B deadline must be literal к пятнице")
            check(b.urgency == .normal, "B explicitly stated normal urgency")
            check(b.superseded != true, "B's uncompleted commitment remains current")
            check(Set(b.evidence.map(\.segmentID)) == Set([session.transcriptSegments[2].id]), "B evidence must support only B's report task")
        }
        let release = document.decisions.filter { $0.evidence.contains { $0.segmentID == session.transcriptSegments[1].id }
            && $0.superseded != true }
        check(release.count == 1 && release.allSatisfy {
            Set($0.evidence.map(\.segmentID)) == Set([session.transcriptSegments[1].id])
        }, "Retain the report-release decision")
        let cancellation = document.allItems.filter { $0.evidence.contains { $0.segmentID == session.transcriptSegments[4].id } }
        check(!cancellation.isEmpty,
              "Retain the explicit endpoint-proposal cancellation")
        check(document.actions.filter { $0.evidence.contains { $0.segmentID == session.transcriptSegments[4].id } }.allSatisfy {
            $0.status == .cancelled || $0.superseded == true
        }, "Source for the cancelled proposal must not support current unrelated work")
        check(document.openQuestions.contains { $0.evidence.contains { $0.segmentID == session.transcriptSegments[5].id }
            && $0.resolved != true }, "The launch-date question must remain unanswered")
        return issues
    }

    private func completionSession() -> MeetingSession {
        var session = self.session()
        session.transcriptSegments[0].text = "Я подготовлю отчёт к пятнице. " + String(repeating: "Детали. ", count: 965)
        var later = session.transcriptSegments[0]
        later.id = UUID()
        later.start = .init(value: 60_000, timescale: 1000)
        later.text = "Отчёт готов. Я завершил подготовку отчёта."
        session.transcriptSegments.append(later)
        return session
    }

    private func acceptanceSession(terminalStatus: PichiMeetingSummaryActionStatus? = nil) -> MeetingSession {
        var session = self.completionSession()
        session.transcriptSegments[0].text = "Иван, подготовь отчёт к пятнице. " + String(repeating: "Детали. ", count: 965)
        session.transcriptSegments[1].text = "Согласен, подготовлю этот отчёт к пятнице."
        if let terminalStatus {
            // A long, valid acceptance event fills the first ledger batch so the
            // later terminal update observes the state produced by that batch.
            session.transcriptSegments[1].text += " " + String(repeating: "Детали. ", count: 960)
            var terminal = session.transcriptSegments[1]
            terminal.id = UUID()
            terminal.start = .init(value: 120_000, timescale: 1000)
            terminal.text = terminalStatus == .completed ? "Отчёт готов. Я завершил подготовку отчёта." : "Отчёт отменён. Я больше не должен готовить этот отчёт."
            session.transcriptSegments.append(terminal)
        }
        return session
    }

    private func cancellationSession() -> MeetingSession {
        var session = self.session()
        var first = session.transcriptSegments[0]
        first.text = "Решили выпустить в пятницу. Иван подготовит релиз в пятницу. " + String(repeating: "Подробности разговора. ", count: 300)
        var second = first
        second.id = UUID()
        second.start = .init(value: 60_000, timescale: 1000)
        second.end = .init(value: 90_000, timescale: 1000)
        second.text = "Отменяем выпуск в пятницу. Иван не должен готовить релиз. " + String(repeating: "Другие подробности. ", count: 300)
        session.transcriptSegments = [first, second]
        return session
    }

    private func evidenceBudgetFixture(count: Int) -> (session: MeetingSession, document: PichiMeetingSummaryDocument, correction: PichiMeetingSummaryEvidence) {
        var session = self.session()
        let quotes = (0..<count).map { "Согласовали пункт \($0)." }
        session.transcriptSegments[0].text = quotes.joined(separator: " ")
        var later = session.transcriptSegments[0]
        later.id = UUID()
        later.start = .init(value: 60_000, timescale: 1000)
        later.end = .init(value: 61_000, timescale: 1000)
        later.text = "Отменяем согласованные пункты."
        session.transcriptSegments.append(later)
        let evidence = quotes.map { PichiMeetingSummaryEvidence(segmentID: self.id, quote: $0) }
        let correction = PichiMeetingSummaryEvidence(segmentID: later.id, quote: later.text)
        let document = PichiMeetingSummaryDocument(summary: [.init(text: "Обсудили согласованные пункты.", evidence: [evidence[0]])],
                                                  decisions: [.init(text: "Согласованные пункты.", evidence: evidence)], actions: [], openQuestions: [],
                                                  changes: [.init(text: later.text, evidence: [correction])])
        return (session, document, correction)
    }

    private func questionSession() -> MeetingSession {
        var session = self.cancellationSession()
        session.transcriptSegments[0].text = "Когда будет готов отчёт? " + String(repeating: "Подробности разговора. ", count: 300)
        session.transcriptSegments[1].text = "Ответ: отчёт будет готов в пятницу. " + String(repeating: "Другие подробности. ", count: 300)
        return session
    }

    private func reinstatementSession(includeLaterCancellation: Bool) -> MeetingSession {
        var session = self.cancellationSession()
        var reinstated = session.transcriptSegments[0]
        reinstated.id = UUID()
        reinstated.start = .init(value: 120_000, timescale: 1000)
        session.transcriptSegments.append(reinstated)
        if includeLaterCancellation {
            var cancelledAgain = session.transcriptSegments[1]
            cancelledAgain.id = UUID()
            cancelledAgain.start = .init(value: 180_000, timescale: 1000)
            session.transcriptSegments.append(cancelledAgain)
        }
        return session
    }

    @MainActor
    private final class SummaryInferenceDrain {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if self.open { return }
            await withCheckedContinuation { self.waiters.append($0) }
        }
        func release() {
            self.open = true
            for waiter in self.waiters { waiter.resume() }
            self.waiters.removeAll()
        }
    }

    private actor AcceptanceStateTransport {
        let initialStatus: PichiMeetingSummaryActionStatus
        let terminalStatus: PichiMeetingSummaryActionStatus?
        let includeAcceptedAction: Bool
        let acceptedFields: [String: String]
        var reconciliationStates: [PichiMeetingSummaryActionStatus] = []
        var recordedRequests: [LLMClient.Config] = []
        var requests: [LLMClient.Config] { recordedRequests.filter { !Self.isReview($0) } }
        private static func isReview(_ config: LLMClient.Config) -> Bool {
            (config.messages.first?["content"] as? String ?? "").hasPrefix("Review meeting support and omissions")
        }

        init(initialStatus: PichiMeetingSummaryActionStatus = .requested, terminalStatus: PichiMeetingSummaryActionStatus? = nil,
             includeAcceptedAction: Bool = false, acceptedFields: [String: String] = [:]) {
            self.initialStatus = initialStatus
            self.terminalStatus = terminalStatus
            self.includeAcceptedAction = includeAcceptedAction
            self.acceptedFields = acceptedFields
        }

        func complete(_ config: LLMClient.Config) throws -> String {
            self.recordedRequests.append(config)
            if let reviewed = try PichiMeetingSummaryTests.identityReview(config) { return reviewed }
            let prompt = config.messages[0]["content"] as? String ?? ""
            let input = try XCTUnwrap(config.messages.last?["content"] as? String)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: fields)
            if prompt.contains("Reconcile meeting tasks") {
                let candidate = try XCTUnwrap((fields["candidates"] as? [[String: Any]])?.first)
                let item = try XCTUnwrap(candidate["item"] as? [String: Any])
                let status = try XCTUnwrap(PichiMeetingSummaryActionStatus(rawValue: try XCTUnwrap(item["status"] as? String)))
                self.reconciliationStates.append(status)
                let events = try XCTUnwrap(fields["changes"] as? [[String: Any]])
                let event = try XCTUnwrap(events.compactMap { $0["item"] as? [String: Any] }.first {
                    let text = $0["text"] as? String ?? ""
                    return text.hasPrefix("Иван согласился") || text.hasPrefix("Отчёт")
                })
                let accepting = (event["text"] as? String ?? "").hasPrefix("Иван согласился")
                let next = accepting ? PichiMeetingSummaryActionStatus.agreed : try XCTUnwrap(self.terminalStatus)
                let update: [String: Any] = ["index": try XCTUnwrap(candidate["index"] as? Int), "status": next.rawValue,
                                             "evidence": try XCTUnwrap(event["evidence"] as? [[String: Any]])]
                return try PichiMeetingSummaryTests.scriptedLedgerReceipts(PichiMeetingSummaryTests.wireJSON(["updates": [update]]), config: config)
            }
            let source = try XCTUnwrap(sources.first)
            let evidence: [[String: Any]] = [["sourceIndex": source.sourceIndex]]
            var result: [String: Any] = ["summary": [["text": "Обсудили подготовку отчёта.", "evidence": evidence]],
                                        "decisions": [], "actions": [], "openQuestions": [], "changes": [], "answers": []]
            if !prompt.contains("Condense") {
                if source.text.hasPrefix("Иван,") {
                    result["actions"] = [["title": "Подготовить отчёт", "text": "Подготовить отчёт.", "evidence": evidence,
                                           "owner": "Иван", "deadline": "к пятнице", "status": self.initialStatus.rawValue, "urgency": "unspecified"]]
                } else if source.text.hasPrefix("Согласен") {
                    let changeEvidence = self.terminalStatus == nil ? evidence : sources.prefix(8).map { ["sourceIndex": $0.sourceIndex] }
                    let text = "Иван согласился подготовить отчёт." + (self.terminalStatus == nil ? "" : String(repeating: " Детали.", count: 245))
                    var changes: [[String: Any]] = [["text": text, "evidence": changeEvidence]]
                    if self.terminalStatus != nil {
                        changes.append(["text": "Обсудили дополнительные детали отчёта.",
                                        "evidence": [["sourceIndex": try XCTUnwrap(sources.dropFirst(8).first?.sourceIndex)]]])
                    }
                    result["changes"] = changes
                    if self.includeAcceptedAction {
                        var action: [String: Any] = ["title": "Подготовить отчёт", "text": "Подготовить отчёт.", "evidence": changeEvidence,
                                                     "owner": "Иван", "deadline": "к пятнице", "status": "agreed", "urgency": "unspecified"]
                        for (key, value) in self.acceptedFields { action[key] = value }
                        result["actions"] = [action]
                    }
                } else {
                    result["changes"] = [["text": source.text, "evidence": evidence]]
                }
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
        }
    }

    private actor UpdateOrderTransport {
        let reversed: Bool
        let invalidSecondEvidence: Bool
        var recordedRequests: [LLMClient.Config] = []
        var resolutionOrders: [[Int]] = []
        var requests: [LLMClient.Config] { recordedRequests.filter { !Self.isReview($0) } }
        private static func isReview(_ config: LLMClient.Config) -> Bool {
            (config.messages.first?["content"] as? String ?? "").hasPrefix("Review meeting support and omissions")
        }
        init(reversed: Bool, invalidSecondEvidence: Bool = false) {
            self.reversed = reversed
            self.invalidSecondEvidence = invalidSecondEvidence
        }

        func complete(_ config: LLMClient.Config) throws -> String {
            self.recordedRequests.append(config)
            if let reviewed = try PichiMeetingSummaryTests.identityReview(config) { return reviewed }
            let prompt = try XCTUnwrap(config.messages.first?["content"] as? String)
            let input = try XCTUnwrap(config.messages.last?["content"] as? String)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: fields)
            let result: [String: Any]
            if prompt.contains("Reconcile meeting tasks") {
                let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
                let events = try XCTUnwrap(fields["changes"] as? [[String: Any]])
                let earlier = try XCTUnwrap(candidates.first { $0["lastSourceSeconds"] as? Double == 0 })
                let accepted = try XCTUnwrap(candidates.first { $0["lastSourceSeconds"] as? Double == 60 })
                let acceptance = try XCTUnwrap(events.first { $0["sourceSeconds"] as? Double == 60 }?["item"] as? [String: Any])
                let completion = try XCTUnwrap(events.first { $0["sourceSeconds"] as? Double == 120 }?["item"] as? [String: Any])
                let first: [String: Any] = ["index": try XCTUnwrap(earlier["index"] as? Int), "status": "agreed",
                                          "evidence": try XCTUnwrap(acceptance["evidence"] as? [[String: Any]])]
                let second: [String: Any] = ["index": try XCTUnwrap(accepted["index"] as? Int), "status": "completed",
                                           "evidence": try XCTUnwrap((self.invalidSecondEvidence ? acceptance : completion)["evidence"] as? [[String: Any]])]
                result = ["updates": [first, second]]
            } else {
                func evidence(_ seconds: Double) throws -> [[String: Any]] {
                    [["sourceIndex": try XCTUnwrap(sources.first { $0.seconds == seconds }?.sourceIndex)]]
                }
                func action(_ seconds: Double, status: String) throws -> [String: Any] {
                    ["title": "Подготовить отчёт", "text": "Подготовить отчёт.", "owner": "Иван", "deadline": "к пятнице",
                     "urgency": "unspecified", "status": status, "evidence": try evidence(seconds)]
                }
                result = ["summary": [["text": "Обсудили подготовку отчёта.", "evidence": try evidence(0)]], "decisions": [],
                          "actions": [try action(0, status: "requested"), try action(60, status: "agreed")], "openQuestions": [], "answers": [],
                          "changes": [["text": "Иван согласился подготовить отчёт.", "evidence": try evidence(60)],
                                      ["text": "Подготовка отчёта завершена.", "evidence": try evidence(120)]]]
            }
            let response = try PichiMeetingSummaryTests.scriptedLedgerReceipts(PichiMeetingSummaryTests.wireJSON(result), config: config)
            guard prompt.contains("Reconcile meeting") else { return response }
            var receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
            let resolutions = try XCTUnwrap(receipt["resolutions"] as? [[String: Any]])
            let ordered = self.reversed ? Array(resolutions.reversed()) : resolutions
            self.resolutionOrders.append(ordered.compactMap { $0["changeIndex"] as? Int })
            receipt["resolutions"] = ordered
            return try PichiMeetingSummaryTests.wireJSON(receipt)
        }
    }

    private actor CompletionStateTransport {
        let omitStatus: Bool
        var recordedRequests: [LLMClient.Config] = []
        var requests: [LLMClient.Config] { recordedRequests.filter { !Self.isReview($0) } }
        private static func isReview(_ config: LLMClient.Config) -> Bool {
            (config.messages.first?["content"] as? String ?? "").hasPrefix("Review meeting support and omissions")
        }
        init(omitStatus: Bool = false) { self.omitStatus = omitStatus }

        func complete(_ config: LLMClient.Config) throws -> String {
            self.recordedRequests.append(config)
            if let reviewed = try PichiMeetingSummaryTests.identityReview(config) { return reviewed }
            let prompt = config.messages[0]["content"] as? String ?? ""
            let input = try XCTUnwrap(config.messages.last?["content"] as? String)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: fields)
            if prompt.contains("Reconcile meeting tasks") {
                let candidates = try XCTUnwrap(fields["candidates"] as? [[String: Any]])
                let candidate = try XCTUnwrap(candidates.first { ($0["item"] as? [String: Any])?["status"] as? String == "agreed" })
                var update: [String: Any] = ["index": try XCTUnwrap(candidate["index"] as? Int),
                                            "evidence": try XCTUnwrap(((fields["changes"] as? [[String: Any]])?.first?["item"] as? [String: Any])?["evidence"] as? [[String: Any]])]
                if !self.omitStatus { update["status"] = "completed" }
                return try PichiMeetingSummaryTests.scriptedLedgerReceipts(PichiMeetingSummaryTests.wireJSON(["updates": [update]]), config: config)
            }
            let source = try XCTUnwrap(sources.first)
            let evidence: [[String: Any]] = [["sourceIndex": source.sourceIndex]]
            var result: [String: Any] = ["summary": [["text": "Обсудили подготовку отчёта.", "evidence": evidence]],
                                        "decisions": [], "actions": [], "openQuestions": [], "changes": [], "answers": []]
            if !prompt.contains("Condense") {
                let completed = source.text.hasPrefix("Отчёт готов.")
                result["actions"] = [["title": "Подготовить отчёт", "text": "Подготовить отчёт.", "evidence": evidence,
                                      "owner": "Иван", "deadline": completed ? NSNull() as Any : "к пятнице" as Any, "status": completed ? "completed" : "agreed",
                                      "urgency": "unspecified"]]
                if completed { result["changes"] = [["text": "Подготовка отчёта завершена.", "evidence": evidence]] }
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
        }
    }

    private actor FixtureTransport {
        var recordedRequests: [LLMClient.Config] = []
        var requests: [LLMClient.Config] { recordedRequests.filter { !Self.isReview($0) } }
        private static func isReview(_ config: LLMClient.Config) -> Bool {
            (config.messages.first?["content"] as? String ?? "").hasPrefix("Review meeting support and omissions")
        }
        let cancellationMode: Bool
        let wrongChronology: Bool
        let answerMode: Bool

        init(cancellationMode: Bool = false, wrongChronology: Bool = false, answerMode: Bool = false) {
            self.cancellationMode = cancellationMode
            self.wrongChronology = wrongChronology
            self.answerMode = answerMode
        }

        func complete(_ config: LLMClient.Config) throws -> String {
            self.recordedRequests.append(config)
            if let reviewed = try PichiMeetingSummaryTests.identityReview(config) { return reviewed }
            let text = config.messages.last?["content"] as? String ?? ""
            let prompt = config.messages[0]["content"] as? String ?? ""
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let sources = try ModelSource.catalog(from: request)
            if prompt.contains("Reconcile meeting") {
                let candidates = try XCTUnwrap(request["candidates"] as? [[String: Any]])
                let events = try XCTUnwrap(request["changes"] as? [[String: Any]])
                let updates = candidates.compactMap { candidate -> [String: Any]? in
                    guard let index = candidate["index"] as? Int,
                          let time = candidate["lastSourceSeconds"] as? Double,
                          let event = events.first(where: { self.wrongChronology || ($0["sourceSeconds"] as? Double ?? 0) > time }),
                          let eventItem = event["item"] as? [String: Any],
                          let evidence = eventItem["evidence"] as? [[String: Any]] else { return nil }
                    var update: [String: Any] = ["index": index, "evidence": evidence]
                    if prompt.contains("Reconcile meeting tasks") { update["status"] = NSNull() }
                    return update
                }
                return try PichiMeetingSummaryTests.scriptedLedgerReceipts(PichiMeetingSummaryTests.wireJSON(["updates": updates]), config: config)
            }
            let item: [String: Any]
            if prompt.contains("Condense") {
                let wireItems = try XCTUnwrap(request["recap"] as? [[String: Any]])
                item = try XCTUnwrap(self.cancellationMode || self.answerMode ? wireItems.last : wireItems.first)
            } else {
                let source = try XCTUnwrap(sources.first)
                let evidence: [[String: Any]] = [["sourceIndex": source.sourceIndex]]
                item = ["text": "Резюме \(source.seconds)", "evidence": evidence]
                if self.answerMode {
                    let questioning = source.text.hasPrefix("Когда")
                    let fact: [String: Any] = ["text": questioning ? "Когда будет готов отчёт?" : "Отчёт будет готов в пятницу.", "evidence": evidence]
                    let document: [String: Any] = ["summary": [fact], "decisions": [], "actions": [], "changes": [],
                                                  "openQuestions": questioning ? [fact] : [], "answers": questioning ? [] : [fact]]
                    return String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
                }
                if self.cancellationMode {
                    let cancelling = source.text.hasPrefix("Отменяем")
                    let fact: [String: Any] = ["text": cancelling ? "Отменяем выпуск." : "Выпустить в пятницу.", "evidence": evidence]
                    let action: [String: Any] = ["text": "Подготовить релиз.", "evidence": evidence, "owner": "Иван", "deadline": "пятницу",
                                                "title": "Подготовить релиз", "status": "agreed", "urgency": "unspecified"]
                    let document: [String: Any] = ["summary": [fact], "decisions": [fact], "actions": cancelling ? [] : [action],
                                                  "openQuestions": [], "changes": cancelling ? [fact] : [], "answers": []]
                    return String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
                }
            }
            return String(decoding: try JSONSerialization.data(withJSONObject: ["summary": [item], "decisions": [], "actions": [],
                                                                               "openQuestions": [], "changes": [], "answers": []]), as: UTF8.self)
        }
    }
}
