import Combine
import Network
import XCTest
@testable import PichiVoiceMobile

/// The iPhone and iPad Local API: link parsing, access tokens, the per-recording event log,
/// routes, Server-Sent Events framing, and the HTTP server on a real loopback listener.
/// Synthetic recordings and in-memory access only; no microphone, model or Keychain.
@MainActor
final class MobileLocalAPITests: XCTestCase {
    private let returnURL = "myapp://pichi/callback"

    // MARK: Links

    func testStartLinkTakesOnlyWhatARecordingHasAndIgnoresTheRest() throws {
        func start(_ query: String) throws -> MobileLocalAPI.Start? {
            let url = try XCTUnwrap(URL(string: "pichivoice://v1/session/start?\(query)&return_url=myapp%3A%2F%2Fpichi%2Fcallback%3Fstep%3Dstart"))
            guard case let .success(.start(request)) = MobileLocalAPI.parse(url) else { return nil }
            return request
        }
        let back = try XCTUnwrap(URL(string: "myapp://pichi/callback?step=start"))
        XCTAssertEqual(try start("external_id=42%2F7&title=%20%D0%92%D1%81%D1%82%D1%80%D0%B5%D1%87%D0%B0%20&location=%D0%9E%D1%84%D0%B8%D1%81%2C%20%D1%8D%D1%82%D0%B0%D0%B6%203"),
            .init(token: nil, details: .init(title: "Встреча", location: "Офис, этаж 3", externalID: "42/7"), keepAliveSeconds: nil, returnURL: back))
        // Only the return URL is required; blank values and unknown parameters count as not sent.
        XCTAssertEqual(try start("title=%20&location=&external_id=&keepalive_s=&client_id=x&client_name=X&foo=1"),
            .init(token: nil, details: .init(), keepAliveSeconds: nil, returnURL: back))
        for seconds in [10, 300, 3600] { XCTAssertEqual(try start("keepalive_s=\(seconds)")?.keepAliveSeconds, seconds) }
        // Joiners belong to the text: an emoji of a doctor, a Persian word.
        XCTAssertEqual(try start("title=%F0%9F%91%A9%E2%80%8D%E2%9A%95%EF%B8%8F")?.details.title, "\u{1F469}\u{200D}\u{2695}\u{FE0F}")
        XCTAssertEqual(try start("location=%D9%85%DB%8C%E2%80%8C%D8%B4%D9%88%D8%AF")?.details.location, "\u{645}\u{6CC}\u{200C}\u{634}\u{648}\u{62F}")
    }

    func testLinksRefuseWebReturnURLsAndReportOtherErrorsToTheCaller() throws {
        for scheme in ["https://example.com/cb", "http://127.0.0.1/cb", "javascript:alert(1)", "pichivoice://v1/session/start",
                       "x-safari-https://example.com/cb", "googlechromes://example.com/cb", "firefox://open-url?url=https://example.com",
                       "microsoft-edge-https://example.com/cb", "opera-http://example.com/cb", "itms-apps://example.com/cb",
                       "SHORTCUTS://run-shortcut?name=a", "webcal://example.com/cb"] {
            let encoded = try XCTUnwrap(scheme.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
            let url = try XCTUnwrap(URL(string: "pichivoice://v1/session/start?return_url=\(encoded)"))
            XCTAssertEqual(MobileLocalAPI.parse(url), .failure(.init(reason: "invalid_return_url", returnURL: nil)), scheme)
        }
        func reason(_ link: String) throws -> String? {
            guard case let .failure(failure) = MobileLocalAPI.parse(try XCTUnwrap(URL(string: "pichivoice://\(link)&return_url=\(returnURL)"))) else { return nil }
            XCTAssertEqual(failure.returnURL, URL(string: returnURL), "the caller is told why")
            return failure.reason
        }
        XCTAssertEqual(try reason("v1/session/stop?token=short"), "unauthorized")
        XCTAssertEqual(try reason("v1/connect?title=A"), "unknown_command")
        XCTAssertEqual(try reason("v1/session/stop?token=\(MobileLocalAPI.makeToken())&session_id=visit-1"), "invalid_session_id")
        let long = String(repeating: "a", count: 201)
        XCTAssertEqual(try reason("v1/session/start?external_id=\(long)"), "invalid_external_id")
        XCTAssertEqual(try reason("v1/session/start?title=\(long)"), "invalid_title")
        XCTAssertEqual(try reason("v1/session/start?location=\(long)"), "invalid_location")
        XCTAssertEqual(try reason("v1/session/start?location=a%0Ab"), "invalid_location")
        for control in ["%00", "%07", "%1B", "%7F", "%C2%85"] {
            XCTAssertEqual(try reason("v1/session/start?title=a\(control)b"), "invalid_title", control)
        }
        for value in ["9", "3601", "0", "-60", "%2B60", "60.5", "60s", "%20", "%D9%A3%D9%A0%D9%A0", "99999999999999999999"] {
            XCTAssertEqual(try reason("v1/session/start?keepalive_s=\(value)"), "invalid_keepalive_s", value)
        }
        for own in ["myapp://pichi/callback", "ru.example.my-app://done"] {
            XCTAssertNotNil(MobileLocalAPI.validatedReturnURL(own), own)
        }
        XCTAssertNil(MobileLocalAPI.validatedReturnURL(String(repeating: "a", count: 101) + "://done"), "the question must be readable")
        XCTAssertEqual(MobileLocalAPI.returnScheme(try XCTUnwrap(URL(string: "MyApp://pichi/callback"))), "myapp")
    }

    func testStartAndStopLinksCarryTheirToken() throws {
        let token = MobileLocalAPI.makeToken()
        let back = try XCTUnwrap(URL(string: returnURL))
        func startToken(_ value: String) throws -> String?? {
            let url = try XCTUnwrap(URL(string: "pichivoice://v1/session/start?token=\(value)&return_url=\(returnURL)"))
            guard case let .success(.start(request)) = MobileLocalAPI.parse(url) else { return nil }
            return .some(request.token)
        }
        XCTAssertEqual(try startToken(token), .some(token))
        XCTAssertEqual(try startToken("damaged"), .some(nil), "a damaged token asks the user again")
        let id = UUID()
        let stop = try XCTUnwrap(URL(string: "pichivoice://v1/session/stop?token=\(token)&session_id=\(id.uuidString)&return_url=\(returnURL)"))
        XCTAssertEqual(MobileLocalAPI.parse(stop), .success(.stop(.init(token: token, sessionID: id, returnURL: back))))
    }

    func testCallbackKeepsTheCallersQueryAndEncodesPlus() throws {
        let base = try XCTUnwrap(URL(string: "myapp://pichi/callback?step=start&status=old"))
        let url = MobileLocalAPI.callbackURL(base, ["status": "ok", "token": "a+b", "port": nil])
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "step" }?.value, "start")
        XCTAssertEqual(items.filter { $0.name == "status" }.map(\.value), ["ok"])
        XCTAssertEqual(items.first { $0.name == "token" }?.value, "a+b")
        XCTAssertFalse(url.absoluteString.contains("port="))
        XCTAssertTrue(url.absoluteString.contains("a%2Bb"))
    }

    func testTokensAreRandomURLSafeAndStoredOnlyAsDigests() {
        let first = MobileLocalAPI.makeToken(), second = MobileLocalAPI.makeToken()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.count, 43)
        XCTAssertTrue(MobileLocalAPI.isWellFormedToken(first))
        XCTAssertEqual(MobileLocalAPI.tokenDigest(first).count, 64)
        XCTAssertEqual(MobileLocalAPI.tokenDigest(first), MobileLocalAPI.tokenDigest(first))
        XCTAssertNotEqual(MobileLocalAPI.tokenDigest(first), first)
    }

    // MARK: Event log

    func testLogTurnsSnapshotsIntoUpsertsPartialRevisionsAndAFinalStop() throws {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        XCTAssertTrue(log.transition(to: .recording))
        let first = UUID(), second = UUID()
        var snapshot = MeetingLiveTranscriptSnapshot()
        snapshot.utterances = [MeetingLiveUtterance(id: first, speaker: .you, text: "Расскажите, как работает этот препарат?", start: 0.5, end: 2.25)]
        snapshot.partials[.you] = MeetingLivePartial(id: second, text: "Он снижает", start: 2.5)
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertFalse(log.ingest(snapshot), "an unchanged snapshot adds nothing")
        XCTAssertEqual(log.partial?.rev, 1)

        snapshot.partials[.you] = MeetingLivePartial(id: second, text: "Он снижает риск", start: 2.5)
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(log.partial?.rev, 2)
        XCTAssertEqual(log.partial?.text, "Он снижает риск")

        // The partial becomes a final utterance; an earlier one is revised.
        snapshot.partials[.you] = nil
        snapshot.utterances[0].text = "Расскажите, как работает препарат?"
        snapshot.utterances.append(MeetingLiveUtterance(id: second, speaker: .you, text: "Он снижает риск госпитализаций?", start: 2.5, end: 4))
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertNil(log.partial)
        let utterances = try log.events.filter { $0.kind == .utterance }.map { try json($0.payload) }
        XCTAssertEqual(utterances.map { $0["seq"] as? Int }, [2, 3, 4])
        XCTAssertEqual(utterances.last?["text"] as? String, "Он снижает риск госпитализаций?")
        XCTAssertEqual(utterances.first?["start"] as? Double, 0.5)

        // Changes after a cursor: only the latest version of each changed utterance, in time order.
        let changed = try log.utterancePayloads(after: 2).map { try json($0)["text"] as? String }
        XCTAssertEqual(changed, ["Расскажите, как работает препарат?", "Он снижает риск госпитализаций?"])

        XCTAssertTrue(log.transition(to: .stopped, duration: 12.3456))
        XCTAssertEqual(log.events.suffix(2).map(\.kind), [.state, .stopped])
        XCTAssertEqual(try json(XCTUnwrap(log.events.last).payload)["duration_s"] as? Double, 12.346)
        XCTAssertFalse(log.transition(to: .recording), "an ended recording stays ended")
        snapshot.utterances.append(MeetingLiveUtterance(id: UUID(), speaker: .you, text: "late", start: 5, end: 6))
        XCTAssertFalse(log.ingest(snapshot))
    }

    /// Pichi finalizes speech as word-sized rows; clients get phrases.
    func testLogJoinsWordRowsIntoPhrases() throws {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        let words = ["Расскажите,", "как", "работает", "этот", "препарат?", "Он", "снижает", "риск"]
        let ids = words.map { _ in UUID() }
        func row(_ index: Int, at start: Double) -> MeetingLiveUtterance {
            MeetingLiveUtterance(id: ids[index], speaker: .you, text: words[index], start: start, end: start + 0.3)
        }
        func utterances() throws -> [[String: Any]] {
            try log.events.filter { $0.kind == .utterance }.map { try json($0.payload) }
        }
        var snapshot = MeetingLiveTranscriptSnapshot()
        snapshot.utterances = (0..<5).map { row($0, at: 1 + Double($0) * 0.4) }
        snapshot.partials[.you] = MeetingLivePartial(id: UUID(), text: "Он снижает", start: 3.5)
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(try utterances().count, 1, "one phrase, not one event per word")
        let first = try XCTUnwrap(utterances().first)
        XCTAssertEqual(first["id"] as? String, ids[0].uuidString)
        XCTAssertEqual(first["text"] as? String, "Расскажите, как работает этот препарат?")
        XCTAssertEqual(first["start"] as? Double, 1)
        XCTAssertEqual(first["end"] as? Double, 2.9)
        XCTAssertEqual(log.partial?.text, "Он снижает")

        // After a sentence end the next words start a phrase, which grows while it has none.
        snapshot.partials[.you] = nil
        snapshot.utterances += [row(5, at: 3.5), row(6, at: 3.9)]
        XCTAssertTrue(log.ingest(snapshot))
        snapshot.utterances.append(row(7, at: 4.4))
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(try utterances().map { $0["id"] as? String }, [ids[0], ids[5], ids[5]].map(\.uuidString))
        XCTAssertEqual(try utterances().last?["text"] as? String, "Он снижает риск")

        // A pause or another speaker starts the next phrase.
        let afterPause = UUID(), reply = UUID()
        snapshot.utterances.append(MeetingLiveUtterance(id: afterPause, speaker: .you, text: "госпитализаций", start: 6, end: 6.5))
        snapshot.utterances.append(MeetingLiveUtterance(id: reply, speaker: .them, text: "Да", start: 6.6, end: 6.8))
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(try utterances().suffix(2).map { $0["id"] as? String }, [afterPause, reply].map(\.uuidString))

        // The same rows change nothing; a corrected word revises its phrase.
        let count = log.events.count
        XCTAssertFalse(log.ingest(snapshot))
        XCTAssertEqual(log.events.count, count)
        snapshot.utterances[3].text = "этот новый"
        XCTAssertTrue(log.ingest(snapshot))
        let revised = try XCTUnwrap(utterances().last)
        XCTAssertEqual(revised["id"] as? String, ids[0].uuidString)
        XCTAssertEqual(revised["text"] as? String, "Расскажите, как работает этот новый препарат?")
        XCTAssertTrue(MobileLocalAPISessionLog.endsPhrase("Правда?»"))
        XCTAssertFalse(MobileLocalAPISessionLog.endsPhrase("риск,"))
    }

    /// Words that privacy cleanup takes back disappear for clients too, wherever they stand.
    func testLogWithdrawsWordsTheAppNoLongerShows() throws {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        func row(_ text: String, at start: Double) -> MeetingLiveUtterance {
            MeetingLiveUtterance(id: UUID(), speaker: .you, text: text, start: start, end: start + 0.3)
        }
        let rows = [row("Первая.", at: 1), row("Пациент", at: 3), row("Иванов", at: 3.4), row("придёт.", at: 3.8), row("Петрова.", at: 6)]
        var snapshot = MeetingLiveTranscriptSnapshot()
        snapshot.utterances = rows
        XCTAssertTrue(log.ingest(snapshot))
        func texts() throws -> [String?] { try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String } }
        XCTAssertEqual(try texts(), ["Первая.", "Пациент Иванов придёт.", "Петрова."])

        // One word and the last phrase were taken back, then the first phrase.
        snapshot.revision = 2
        snapshot.utterances = [rows[0], rows[1], rows[3]]
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(try texts(), ["Первая.", "Пациент придёт.", ""])
        XCTAssertFalse(log.ingest(snapshot))
        snapshot.revision = 3
        snapshot.utterances = [rows[1], rows[3]]
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(try texts(), ["", "Пациент придёт.", ""])

        // Everything was taken back; what cleanup lets through again returns to its phrase.
        snapshot.revision = 4
        snapshot.utterances = []
        snapshot.availability = .available
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(try texts(), ["", "", ""])
        let replay = log.events.map { String(decoding: $0.payload, as: UTF8.self) }.joined()
        for word in ["Первая", "Пациент", "Иванов", "Петрова"] { XCTAssertFalse(replay.contains(word), word) }
        snapshot.revision = 5
        snapshot.utterances = [rows[1], rows[3]]
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(try texts(), ["", "Пациент придёт.", ""])
    }

    /// The recorder clears its text once capture has ended. That is no withdrawal, and neither is
    /// a late draft that comes on top of the cleared text.
    func testLogKeepsItsTextWhenTheRecorderClearsItsOwn() throws {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        var snapshot = MeetingLiveTranscriptSnapshot()
        snapshot.revision = 7
        snapshot.utterances = [MeetingLiveUtterance(id: UUID(), speaker: .you, text: "Первая.", start: 1, end: 1.5)]
        XCTAssertTrue(log.ingest(snapshot))
        log.transition(to: .stopping)
        XCTAssertFalse(log.ingest(.empty))
        var late = MeetingLiveTranscriptSnapshot.empty
            .settingPartial(MeetingLivePartial(id: UUID(), text: "Вторая", start: 2), for: .you)
        late.revision = 1
        XCTAssertTrue(log.ingest(late))
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }, ["Первая."])
        log.transition(to: .stopped)
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }, ["Первая.", "Вторая"])
    }

    /// A client that starts over reads only current text: what was taken back is in no event.
    func testAReplayCarriesOnlyCurrentTextInTheFirstOrder() throws {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        func row(_ text: String, at start: Double) -> MeetingLiveUtterance {
            MeetingLiveUtterance(id: UUID(), speaker: .you, text: text, start: start, end: start + 0.3)
        }
        let rows = [row("Первая.", at: 1), row("Пациент", at: 3), row("Иванов", at: 3.4), row("придёт.", at: 3.8), row("Третья.", at: 6)]
        var snapshot = MeetingLiveTranscriptSnapshot()
        for count in 1...rows.count {
            snapshot.utterances = Array(rows.prefix(count))
            XCTAssertTrue(log.ingest(snapshot))
        }
        snapshot.utterances = [rows[0], rows[1], rows[3], rows[4]]
        XCTAssertTrue(log.ingest(snapshot))

        let replay = try log.events(after: 0).filter { $0.kind == .utterance }.map { try json($0.payload) }
        XCTAssertEqual(replay.map { $0["text"] as? String }, ["Первая.", "Пациент придёт.", "Третья.", "Пациент придёт."],
                       "the phrase keeps its place and its last version")
        XCTAssertEqual(replay.map { $0["seq"] as? Int }, [2, 3, 6, 7], "the number is the event's own")
        XCTAssertEqual(log.lastSeq, 7)
        XCTAssertEqual(try log.utterancePayloads(after: 6).map { try json($0)["text"] as? String }, ["Пациент придёт."])
        XCTAssertTrue(log.transition(to: .stopping))
        XCTAssertEqual(log.events.last?.seq, 8, "a number is never used twice")
    }

    func testAReusedPartialIDKeepsGrowingItsRevision() {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        let id = UUID()
        var snapshot = MeetingLiveTranscriptSnapshot()
        for (text, rev) in [("Он", 1), ("Он снижает", 2), (nil, nil), ("Какая", 4)] as [(String?, Int?)] {
            snapshot.partials[.you] = text.map { MeetingLivePartial(id: id, text: $0, start: 1) }
            snapshot.revision += 1
            XCTAssertTrue(log.ingest(snapshot))
            XCTAssertEqual(log.partial?.rev, rev)
        }
    }

    /// Live text ends together with capture: the words still in the draft arrive as a phrase.
    func testTheLastDraftBecomesAPhraseWhenARecordingEnds() throws {
        let row = MeetingLiveUtterance(id: UUID(), speaker: .you, text: "Он снижает", start: 1, end: 2)
        func phrases(_ draft: MeetingLivePartial, reset: Bool) throws -> [[String: Any]] {
            let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
            log.transition(to: .recording)
            var snapshot = MeetingLiveTranscriptSnapshot()
            snapshot.utterances = [row]
            snapshot.partials[.you] = draft
            log.ingest(snapshot)
            log.transition(to: .stopping)
            if reset { XCTAssertFalse(log.ingest(.empty), "the reset after capture takes nothing back") }
            XCTAssertEqual(log.partial?.text, draft.text)
            log.transition(to: .stopped, duration: 9)
            XCTAssertNil(log.partial)
            XCTAssertEqual(log.events.suffix(3).map(\.kind), [.utterance, .state, .stopped])
            return try log.utterancePayloads(after: 0).map { try json($0) }
        }
        // It continues the open phrase, as any other words do.
        var result = try phrases(.init(id: UUID(), text: "риск", start: 2.2, end: 2.6), reset: true)
        XCTAssertEqual(result.map { $0["text"] as? String }, ["Он снижает риск"])
        XCTAssertEqual(result.first?["end"] as? Double, 2.6)
        // After a pause it is a phrase of its own, up to the stop when its end is not known.
        let draft = MeetingLivePartial(id: UUID(), text: "Сколько стоит", start: 5)
        result = try phrases(draft, reset: false)
        XCTAssertEqual(result.map { $0["text"] as? String }, ["Он снижает", "Сколько стоит"])
        XCTAssertEqual(result.last?["id"] as? String, draft.id.uuidString)
        XCTAssertEqual(result.last?["end"] as? Double, 9)

        // A draft the app took back while recording stays gone.
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        var snapshot = MeetingLiveTranscriptSnapshot(revision: 1)
        snapshot.partials[.you] = draft
        XCTAssertTrue(log.ingest(snapshot))
        snapshot.partials[.you] = nil
        snapshot.revision += 1
        XCTAssertTrue(log.ingest(snapshot))
        log.transition(to: .interrupted)
        XCTAssertFalse(log.events.contains { $0.kind == .utterance })
    }

    /// Clients see words as the person's dictionaries write them; the log itself keeps what was heard.
    func testLiveTextIsWrittenByTheDictionaries() throws {
        let words = WordDictionaryCorrector(words: ["парацетамол", "пирацетам", "амлодипин", "прегабалин"].map { .init(text: $0) })
        let written: MobileWordDictionary.LiveCorrection = { text, _, isUnfinished in words.corrected(text, isUnfinished: isUnfinished) }
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date()), draft = UUID()
        log.transition(to: .recording)
        var snapshot = MeetingLiveTranscriptSnapshot()
        func hear(_ words: String..., draft text: String?) {
            for word in words {
                let start = Double(snapshot.utterances.count) / 2
                snapshot.utterances.append(.init(id: UUID(), speaker: .you, text: word, start: start, end: start + 0.4))
            }
            snapshot.partials[.you] = text.map { .init(id: draft, text: $0, start: Double(snapshot.utterances.count) / 2) }
            XCTAssertTrue(log.ingest(snapshot))
        }
        func phrases() throws -> [String?] { try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String } }

        // Heard before the dictionaries have been read, and sent again after that.
        hear("Назначили", "амлодепин", draft: "и амлодепин на")
        XCTAssertEqual(try phrases(), ["Назначили амлодепин"])
        XCTAssertTrue(log.write(with: written))
        XCTAssertEqual(try phrases(), ["Назначили амлодипин"])
        XCTAssertEqual(log.events.filter { $0.kind == .utterance }.count, 2, "a phrase keeps its id, so clients replace it")
        XCTAssertEqual(log.partial?.text, "и амлодипин на")
        XCTAssertEqual(log.partial?.rev, 2)
        XCTAssertFalse(log.write(with: written), "there is nothing new to send")

        // The last word of a draft may be only the beginning of another one.
        hear(draft: "и парацетам")
        XCTAssertEqual(log.partial?.text, "и парацетам")
        hear(draft: "и парацетам в")
        XCTAssertEqual(log.partial?.text, "и пирацетам в")
        // A word split between two rows, and between a phrase and the draft after it.
        hear("при", "габалин", "при", draft: "габалин")
        XCTAssertEqual(try phrases(), ["Назначили амлодипин прегабалин при"])
        XCTAssertEqual(log.partial?.text, "габалин")
        hear("габалин", draft: "парацетам")
        XCTAssertEqual(try phrases(), ["Назначили амлодипин прегабалин прегабалин"])

        // The recording has ended in the middle of a word, which still may be the beginning of another one.
        XCTAssertEqual(log.partial?.text, "парацетам")
        log.transition(to: .stopped)
        XCTAssertEqual(try phrases(), ["Назначили амлодипин прегабалин прегабалин парацетам"])
        let end = log.lastSeq
        XCTAssertFalse(log.write(with: { text, _, _ in text.uppercased() }))
        XCTAssertEqual(log.lastSeq, end, "nothing follows `stopped`")
    }

    /// Recognition may leave the language open. What was heard lately tells it, and stays bounded in a long recording.
    func testLiveTextTellsTheDictionariesWhatWasHeardLately() {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        XCTAssertFalse(log.write(with: { text, lately, _ in "\(text): \(lately.joined(separator: " "))" }))
        var snapshot = MeetingLiveTranscriptSnapshot()
        snapshot.utterances = (0..<50).map { .init(id: UUID(), speaker: .you, text: "\($0)", start: Double($0), end: Double($0) + 0.5) }
        snapshot.partials[.you] = .init(id: UUID(), text: "Амлодепин", start: 60)
        XCTAssertTrue(log.ingest(snapshot))
        XCTAssertEqual(log.partial?.text, "Амлодепин: " + (30..<50).map(String.init).joined(separator: " "))
    }

    func testEndedRecordingsKeepOnlyTheirID() {
        let hub = MobileLocalAPISessionHub()
        let active = hub.ensureLog(id: UUID(), startedAt: Date())
        active.transition(to: .recording)
        let ended = hub.ensureLog(id: UUID(), startedAt: Date())
        ended.transition(to: .stopped)
        XCTAssertTrue(hub.contains(ended), "clients still read the last words")
        hub.forgetEnded()
        XCTAssertTrue(hub.contains(active), "the recording in progress stays")
        XCTAssertNil(hub.log(ended.id))
        XCTAssertTrue(hub.hasEnded(ended.id))
        XCTAssertFalse(hub.hasEnded(active.id))
        for _ in 0...MobileLocalAPISessionHub.retainedEndedIDs {
            hub.ensureLog(id: UUID(), startedAt: Date()).transition(to: .stopped)
            hub.forgetEnded()
        }
        XCTAssertFalse(hub.hasEnded(ended.id), "the id history is bounded")
        // A recording that never had a text for apps.
        let closed = UUID()
        hub.rememberEnded(closed)
        XCTAssertTrue(hub.hasEnded(closed))
        XCTAssertTrue(hub.logs.allSatisfy { $0.id != closed })
    }

    /// An app goes on from the last number it has seen, however often a recording is opened for reading again.
    func testTheNumbersOfARecordingReadAgainAreHigherEachTime() async throws {
        let hub = MobileLocalAPISessionHub(), id = UUID()
        var text = MeetingLiveTranscriptSnapshot()
        text.utterances = (0..<60).map { .init(id: UUID(), speaker: .you, text: "Фраза \($0).", start: Double($0) * 3, end: Double($0) * 3 + 1) }
        text.revision = 1
        var last: UInt64 = 0
        for launch in 1...3 {
            let log = hub.reopen(id, startedAt: Date())
            XCTAssertGreaterThanOrEqual(log.lastSeq, last, "launch \(launch)")
            log.beginFinishing(duration: 180)
            log.takeSavedText(text, duration: 180, isFinal: true)
            log.transition(to: .stopped)
            XCTAssertEqual(log.events(after: last).count, log.events.count, "launch \(launch): all of it is new to the app")
            last = log.lastSeq
            // An app has read it for some time before Pichi forgets it or is closed.
            try await Task.sleep(for: .milliseconds(100))
            hub.forgetEnded()
        }
    }

    // MARK: Routes

    func testRoutesOpenOneRecordingAndRequireItsKey() async throws {
        let fixture = try Fixture()
        let id = try await fixture.startRecording()
        var response: MobileLocalAPI.Response
        for (token, who) in [(nil, "nobody"), (MobileLocalAPI.makeToken(), "a guess"), (fixture.token, "the app's own token")] as [(String?, String)] {
            for path in ["/v1/status", "/v1/sessions/\(id.uuidString)/transcript", "/v1/sessions/current/events"] {
                response = await fixture.router.route(request(path, token: token))
                XCTAssertEqual(response.status, 401, "\(who) at \(path)")
            }
        }
        response = await fixture.router.route(request("/v1/status", token: fixture.key))
        XCTAssertEqual(response.status, 200)
        let status = try json(response.body)
        XCTAssertEqual(status["api"] as? Int, 1)
        XCTAssertEqual(status["platform"] as? String, "ios")
        XCTAssertEqual(status["active_session_id"] as? String, id.uuidString)

        response = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/transcript", method: "POST", token: fixture.key))
        XCTAssertEqual(response.status, 405)
        for path in ["/v1/sessions", "/v1/sessions/\(id.uuidString)/stop", "/v1/sessions/\(UUID().uuidString)/transcript", "/v2/status"] {
            response = await fixture.router.route(request(path, token: fixture.key))
            XCTAssertEqual(response.status, 404, path)
        }
        XCTAssertEqual(fixture.recorder.stops, 0, "the server cannot control a recording")

        // Another profile's access does not apply.
        fixture.probe.profileID = "workspace-2"
        response = await fixture.router.route(request("/v1/status", token: fixture.key))
        XCTAssertEqual(response.status, 401)
    }

    /// Every start hands over a key for that recording alone, and the app says when it has the whole text: then the key is dead.
    func testAKeyOpensItsOwnRecordingUntilTheAppHasAllOfIt() async throws {
        let fixture = try Fixture(ports: [try await Self.unusedPort()], grace: .seconds(30))
        func status(_ path: String, _ key: String) async -> Int { await fixture.router.route(request(path, token: key)).status }
        var answer = try await fixture.start("external_id=visit-1")
        let first = fixture.key, firstID = try XCTUnwrap(answer["session_id"])
        XCTAssertEqual(answer["session_token"], first)
        XCTAssertNotEqual(first, fixture.token)
        XCTAssertNil(answer["token"])
        answer = try await fixture.start("external_id=visit-1")
        XCTAssertEqual(answer["session_token"], first, "a repeated start finds the key again")
        fixture.recorder.say("Первая фраза")
        var response = await fixture.received(Int(fixture.bridge.sessions.logs[0].lastSeq))
        XCTAssertEqual(response.status, 409, "the recording goes on")
        XCTAssertEqual(try json(response.body)["code"] as? String, "not_all_received")
        fixture.recorder.stopsAt = .completed
        try await fixture.recorder.stop()
        try await waitUntil { fixture.bridge.sessions.logs.first?.state.isEnded == true }
        fixture.recorder.state = .idle

        answer = try await fixture.start("external_id=visit-2")
        let second = fixture.key
        XCTAssertNotEqual(second, first)
        fixture.recorder.say("Чужое для первого ключа")
        response = await fixture.router.route(request("/v1/sessions/current/transcript", token: first))
        let transcript = try json(response.body)
        XCTAssertEqual(transcript["session_id"] as? String, firstID)
        XCTAssertEqual((transcript["utterances"] as? [[String: Any]])?.map { $0["text"] as? String }, ["Первая фраза"])
        let now = try json(await fixture.router.route(request("/v1/status", token: first)).body)
        XCTAssertTrue(now["active_session_id"] is NSNull)
        var code = await status("/v1/sessions/\(try XCTUnwrap(answer["session_id"]))/transcript", first)
        XCTAssertEqual(code, 404)

        let last = try XCTUnwrap(transcript["next_after"] as? Int)
        response = await fixture.received(last - 1, key: first)
        XCTAssertEqual(response.status, 409, "something is still unread")
        response = await fixture.received(last, key: first)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(try json(response.body)["session_id"] as? String, firstID)
        for path in ["/v1/status", "/v1/sessions/\(firstID)/transcript", "/v1/sessions/current/events"] {
            code = await status(path, first)
            XCTAssertEqual(code, 401, path)
        }
        code = await status("/v1/sessions/current/transcript", second)
        XCTAssertEqual(code, 200, "the next recording is not touched")
        fixture.bridge.revoke(try XCTUnwrap(fixture.bridge.grants.first))
        code = await status("/v1/sessions/current/transcript", second)
        XCTAssertEqual(code, 401, "the person has disconnected the app")
        _ = try fixture.connect("myapp")
        code = await status("/v1/sessions/current/transcript", second)
        XCTAssertEqual(code, 401, "allowed anew, the app still has no key to that recording")
        try await fixture.recorder.stop()
    }

    /// Nobody was given a key to a recording that the person began.
    func testARecordingBegunByHandHasNoKey() async throws {
        let fixture = try Fixture()
        _ = try await fixture.startRecording(isRead: false)
        fixture.recorder.say("Только для Pichi")
        for token in [fixture.token, fixture.key] {
            let response = await fixture.router.route(request("/v1/sessions/current/transcript", token: token))
            XCTAssertEqual(response.status, 401)
        }
        let answer = try await fixture.start("external_id=visit-1")
        XCTAssertEqual(answer["reason"], "busy")
        XCTAssertNil(answer["session_token"])
        try await fixture.recorder.stop()
    }

    /// The reference a caller gave comes back to that caller only; it is null for anyone else.
    func testExternalIDReturnsOnlyToTheAppThatSetIt() async throws {
        let fixture = try Fixture()
        let other = try fixture.connect("otherapp")
        func externalIDs() async throws -> [String?] {
            var values: [String?] = []
            for path in ["/v1/status", "/v1/sessions/current/transcript"] {
                let body = try json(await fixture.router.route(request(path, token: fixture.key)).body)
                XCTAssertTrue(body.keys.contains("external_id"), "the key is always there")
                values.append(body["external_id"] as? String)
            }
            return values
        }
        let answer = try await fixture.start("external_id=%22a%22%5C1")
        let id = try XCTUnwrap(answer["session_id"].flatMap(UUID.init(uuidString:)))
        // Without a port the answer carries no key; the log has it all the same.
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id)), owner = try XCTUnwrap(fixture.bridge.grants.first { $0.returnScheme == "myapp" })
        XCTAssertEqual(log.externalID(for: owner.id), #""a"\1"#)
        XCTAssertNil(log.externalID(for: other.grant.id))

        // Its owner is also the only one for whom the same reference repeats a start.
        fixture.bridge.handle(try XCTUnwrap(URL(string: "pichivoice://v1/session/start?token=\(other.token)&external_id=%22a%22%5C1&return_url=otherapp://back")))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer(scheme: "otherapp")["reason"], "busy")
        try await fixture.recorder.stop()

        // A recording the user started has no reference.
        _ = try await fixture.startRecording()
        let values = try await externalIDs()
        XCTAssertEqual(values, [nil, nil])
    }

    /// The reference is known from the first moment, and only on the recording its link started.
    func testExternalIDIsKnownWhileItsRecordingStarts() async throws {
        let fixture = try Fixture()
        let owner = try XCTUnwrap(fixture.bridge.grants.first).id
        /// The recording that is being made and the reference that its app would read.
        func active() throws -> (id: UUID?, externalID: String?) {
            let log = try XCTUnwrap(fixture.bridge.sessions.logs.last)
            return (log.id, log.externalID(for: owner))
        }
        let link = try XCTUnwrap(URL(string: "pichivoice://v1/session/start?token=\(fixture.token)&external_id=visit-1&return_url=\(returnURL)"))
        var early: (id: UUID?, externalID: String?)
        fixture.recorder.whilePreparing = { early = try active() }
        fixture.bridge.handle(link)
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(early.externalID, "visit-1")
        XCTAssertEqual(early.id, fixture.recorder.activeSessionID)
        try await fixture.recorder.stop()

        // The user presses Record while the link is being served: that recording is theirs.
        fixture.recorder.whilePreparing = nil
        fixture.recorder.beforePreparing = { [recorder = fixture.recorder] in
            recorder.prepare(externalID: nil)
            throw MeetingCoordinatorError.activityInProgress
        }
        fixture.bridge.handle(link)
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["reason"], "busy")
        let manual = try active()
        XCTAssertEqual(manual.id, fixture.recorder.activeSessionID)
        XCTAssertNil(manual.externalID)
        try await fixture.recorder.stop()
    }

    func testCurrentTranscriptReturnsChangesAfterACursor() async throws {
        let fixture = try Fixture()
        let id = try await fixture.startRecording()
        fixture.recorder.say("Расскажите, как работает этот препарат?", partial: "Он снижает")

        var response: MobileLocalAPI.Response
        response = await fixture.router.route(request("/v1/sessions/current/transcript", token: fixture.key))
        var transcript = try json(response.body)
        XCTAssertEqual((transcript["utterances"] as? [[String: Any]])?.map { $0["text"] as? String }, ["Расскажите, как работает этот препарат?"])
        XCTAssertEqual((transcript["partial"] as? [String: Any])?["text"] as? String, "Он снижает")
        XCTAssertEqual(Set((transcript["utterances"] as? [[String: Any]])?.first.map { Array($0.keys) } ?? []), ["seq", "id", "text", "start", "end"])
        XCTAssertEqual(Set((transcript["partial"] as? [String: Any])?.keys.map { $0 } ?? []), ["id", "rev", "text"])
        XCTAssertEqual(transcript["session_id"] as? String, id.uuidString)
        XCTAssertEqual(transcript["state"] as? String, "recording")
        XCTAssertEqual(transcript["duration_s"] as? Double, 3)
        XCTAssertEqual(transcript["degraded"] as? Bool, false)
        fixture.recorder.state = .recordingDegraded(id)
        response = await fixture.router.route(request("/v1/sessions/current/transcript", token: fixture.key))
        transcript = try json(response.body)
        XCTAssertEqual(transcript["degraded"] as? Bool, true, "a problem that Pichi shows on its own screen")
        let next = try XCTUnwrap(transcript["next_after"] as? Int)

        response = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/transcript?after=\(next)", token: fixture.key))
        transcript = try json(response.body)
        XCTAssertEqual((transcript["utterances"] as? [Any])?.count, 0)

        // A long poll answers as soon as something changes.
        let started = ContinuousClock.now
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            fixture.recorder.say("Меня волнуют побочные эффекты")
        }
        response = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/transcript?after=\(next)&wait=5", token: fixture.key))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
        transcript = try json(response.body)
        XCTAssertEqual((transcript["utterances"] as? [[String: Any]])?.last?["text"] as? String, "Меня волнуют побочные эффекты")
    }

    func testReadingTheTextKeepsItsRecognitionQuickWhileTheAppIsInTheBackground() async throws {
        let fixture = try Fixture(heartbeat: .milliseconds(100), grace: .seconds(30))
        let id = try await fixture.startRecording()
        func isRead(by work: () async throws -> Void) async rethrows -> Bool {
            // Only a sign given by `work` is younger than this mark.
            let mark = ProcessInfo.processInfo.systemUptime
            try? await Task.sleep(for: .milliseconds(20))
            try await work()
            return MeetingLiveTextAudience.shared.isPresent(now: mark + 0.01 + MeetingLiveTextAudience.patience)
        }
        let status = await isRead { _ = await fixture.router.route(request("/v1/status", token: fixture.key)) }
        XCTAssertFalse(status, "asking whether a recording runs is not reading it")
        let transcript = await isRead { _ = await fixture.router.route(request("/v1/sessions/current/transcript", token: fixture.key)) }
        XCTAssertTrue(transcript)
        let stranger = await isRead { _ = await fixture.router.route(request("/v1/sessions/current/transcript", token: "wrong")) }
        XCTAssertFalse(stranger, "an app without access changes nothing")

        let response = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/events", token: fixture.key))
        var iterator = try XCTUnwrap(response.stream).makeAsyncIterator()
        _ = try await chunk(&iterator)
        _ = try await chunk(&iterator)
        let stream = try await isRead { _ = try await chunk(&iterator) }
        XCTAssertTrue(stream, "an open stream shows itself with every ping")
        try await fixture.recorder.stop()
    }

    // MARK: Server-Sent Events

    func testEventStreamReplaysFromLastEventIDThenStreamsPartialsAndEndsAfterStop() async throws {
        let fixture = try Fixture(heartbeat: .milliseconds(100), grace: .seconds(30))
        let id = try await fixture.startRecording()
        fixture.recorder.say("Первая фраза")
        fixture.recorder.say("Вторая фраза")
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        let firstUtterance = try XCTUnwrap(log.events.first { $0.kind == .utterance }?.seq)

        var events = request("/v1/sessions/\(id.uuidString)/events", token: fixture.key, headers: ["last-event-id": "\(firstUtterance)"])
        let response = await fixture.router.route(events)
        XCTAssertEqual(response.headers["Content-Type"], "text/event-stream; charset=utf-8")
        XCTAssertFalse(String(decoding: response.head, as: UTF8.self).contains("Content-Length"))
        var iterator = try XCTUnwrap(response.stream).makeAsyncIterator()
        let preamble = try await chunk(&iterator)
        XCTAssertTrue(String(decoding: preamble, as: UTF8.self).contains("retry: 2000"))
        let replay = try frames(await chunk(&iterator))
        XCTAssertEqual(replay.map(\.event), ["utterance"], "only events after Last-Event-ID")
        XCTAssertEqual(replay.first?.id, firstUtterance + 1)
        XCTAssertEqual(replay.first?.data["text"] as? String, "Вторая фраза")

        // Idle: a heartbeat, then live partials without ids.
        let ping = try frames(await chunk(&iterator))
        XCTAssertEqual(ping.map(\.event), ["ping"])
        fixture.recorder.say(nil, partial: "Третья")
        let partial = try frames(await chunk(&iterator))
        XCTAssertEqual(partial.map(\.event), ["partial"])
        XCTAssertNil(partial.first?.id)
        XCTAssertEqual(partial.first?.data["rev"] as? Int, 1)

        // The draft's words arrive as a phrase, then the draft closes, and `stopped` is last.
        try await fixture.recorder.stop()
        try await waitUntil { log.state.isEnded }
        let ending = try frames(await chunk(&iterator))
        XCTAssertEqual(ending.map(\.event), ["state", "utterance", "state", "partial", "stopped"])
        XCTAssertEqual(ending[1].data["text"] as? String, "Третья")
        XCTAssertEqual(ending[3].data["text"] as? String, "")
        XCTAssertEqual(ending.last?.data["state"] as? String, "stopped")
        XCTAssertEqual(ending.last?.data["complete"] as? Bool, true)
        let end = await iterator.next()
        XCTAssertNil(end, "the stream ends after stopped")

        // The `after` query is the same cursor for clients without Last-Event-ID.
        events = request("/v1/sessions/\(id.uuidString)/events?after=\(log.lastSeq - 1)", token: fixture.key)
        let tailResponse = await fixture.router.route(events)
        var tail = try XCTUnwrap(tailResponse.stream).makeAsyncIterator()
        _ = try await chunk(&tail)
        let last = try frames(await chunk(&tail))
        XCTAssertEqual(last.map(\.event), ["partial", "stopped"], "a draft the client may still show is closed")
        XCTAssertEqual(last.first?.data["text"] as? String, "")
    }

    /// Pichi's final text can write a word differently, drop one and add another. Apps get only what differs.
    func testTheSavedTextTakesThePlaceOfWhatWasShown() throws {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        XCTAssertFalse(log.write { text, _, _ in text.uppercased() }, "nothing was said yet")
        func row(_ text: String, _ start: Double) -> MeetingLiveUtterance { .init(id: UUID(), speaker: .you, text: text, start: start, end: start + 1) }
        let greeting = row("ДОБРЫЙ ДЕНЬ.", 0), medicine = row("Назначили амлодепин", 3), noise = row("Кхм", 6)
        var live = MeetingLiveTranscriptSnapshot()
        live.utterances = [greeting, medicine, noise]
        live.partials[.you] = .init(id: UUID(), text: "спаси", start: 9)
        live.revision = 7
        log.ingest(live)
        log.beginFinishing(duration: 12)
        XCTAssertEqual(log.state, .stopping)
        XCTAssertTrue(log.isFinishing)
        XCTAssertEqual(log.duration(liveElapsed: 99), 12)
        let shown = log.lastSeq

        var saved = MeetingLiveTranscriptSnapshot()
        var corrected = medicine
        corrected.text = "Назначили амлодипин"
        let thanks = row("Спасибо.", 9)
        saved.utterances = [greeting, corrected, thanks]
        saved.revision = 1
        log.takeSavedText(saved, duration: 12.5, isFinal: true)
        XCTAssertNil(log.partial)
        let changes = try log.utterancePayloads(after: shown).map { try json($0) }
        XCTAssertEqual(changes.map { $0["id"] as? String }, [medicine.id, noise.id, thanks.id].map(\.uuidString))
        XCTAssertEqual(changes.map { $0["text"] as? String }, ["Назначили амлодипин", "", "Спасибо."], "as saved, not corrected once more")
        log.transition(to: .stopped)
        let end = try json(try XCTUnwrap(log.events.last).payload)
        XCTAssertEqual(end["complete"] as? Bool, true)
        XCTAssertEqual(end["duration_s"] as? Double, 12.5)
        log.takeSavedText(live, duration: 1, isFinal: false)
        XCTAssertTrue(log.isComplete, "an ended recording stays as it is")
    }

    /// A pass over the saved sound gives every word a new id. They form sentences again, and what live
    /// recognition had written is taken back.
    func testASecondPassOverTheSoundReplacesTheLiveText() throws {
        let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
        log.transition(to: .recording)
        func words(_ text: String) -> [MeetingLiveUtterance] {
            text.split(separator: " ").enumerated().map { index, word in
                .init(id: UUID(), speaker: .you, text: String(word), start: Double(index) * 0.4, end: Double(index) * 0.4 + 0.3)
            }
        }
        var live = MeetingLiveTranscriptSnapshot()
        live.utterances = words("Добрый тень как вы сибя чувствуете сиводня")
        live.revision = 1
        log.ingest(live)
        log.beginFinishing(duration: 5)
        var saved = MeetingLiveTranscriptSnapshot()
        saved.utterances = words("Добрый день. Как вы себя чувствуете сегодня?")
        saved.revision = 1
        log.takeSavedText(saved, duration: 5, isFinal: true)
        let phrases = try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }
        XCTAssertEqual(phrases.filter { $0 != "" }, ["Добрый день.", "Как вы себя чувствуете сегодня?"])
        XCTAssertEqual(phrases.filter { $0 == "" }.count, 1)
    }

    /// Cut off before everything was saved: the words an app has seen stay, also the draft that recognition
    /// did not get to finish, and the dictionaries still write them.
    func testAnUnfinishedSavedTextTakesNothingBack() throws {
        for savedRows in 0...2 {
            let log = MobileLocalAPISessionLog(id: UUID(), startedAt: Date())
            log.transition(to: .recording)
            XCTAssertFalse(log.write { text, _, _ in text.replacingOccurrences(of: "амлодепин", with: "амлодипин") })
            var live = MeetingLiveTranscriptSnapshot()
            live.utterances = [.init(id: UUID(), speaker: .you, text: "Назначили амлодепин", start: 0, end: 1),
                               .init(id: UUID(), speaker: .you, text: "Второй день", start: 3, end: 4)]
            live.partials[.you] = .init(id: UUID(), text: "и амлодепин на", start: 6)
            live.revision = 2
            log.ingest(live)
            log.beginFinishing(duration: 8)
            var saved = MeetingLiveTranscriptSnapshot()
            saved.utterances = Array(live.utterances.prefix(savedRows))
            saved.revision = 1
            log.takeSavedText(saved, duration: 8, isFinal: false)
            log.transition(to: .interrupted)
            XCTAssertFalse(log.isComplete)
            let phrases = try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }.filter { $0 != "" }
            XCTAssertEqual(phrases, ["Назначили амлодипин", "Второй день", "и амлодипин на"], "\(savedRows) saved")
        }
    }

    /// The dictionaries are read while the recording already runs, and no word waits for them.
    func testARecordingIsWrittenByTheDictionariesItStartedWith() async throws {
        let fixture = try Fixture()
        var read: CheckedContinuation<Void, Never>?
        fixture.recorder.correction = Task { @MainActor in
            await withCheckedContinuation { read = $0 }
            return { text, _, _ in text.replacingOccurrences(of: "депин", with: "дипин") }
        }
        let id = try await fixture.startRecording()
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        try await waitUntil { read != nil }
        fixture.recorder.say("Назначили амлодепин", partial: "Амлодепин утром")
        XCTAssertEqual(log.partial?.text, "Амлодепин утром")

        let version = fixture.bridge.sessions.version
        read?.resume()
        let isTold = await fixture.bridge.sessions.waitForChange(since: version, timeout: .seconds(3))
        XCTAssertTrue(isTold, "waiting apps get the words at once")
        XCTAssertEqual(log.partial?.text, "Амлодипин утром")
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }, ["Назначили амлодипин"])

        fixture.recorder.state = .recordingDegraded(id)
        fixture.recorder.state = .recording(id)
        XCTAssertEqual(fixture.recorder.corrections, 1, "one recording, one dictionary")
        try await fixture.recorder.stop()
        // Without dictionaries the next recording is sent as heard.
        fixture.recorder.correction = nil
        let next = try await fixture.startRecording()
        fixture.recorder.say(nil, partial: "Амлодепин")
        XCTAssertEqual(fixture.bridge.sessions.log(next)?.partial?.text, "Амлодепин")
        XCTAssertEqual(fixture.recorder.corrections, 2)
    }

    /// The connection sends headers without a length, then each chunk after the previous one was
    /// handed to the network, and closes when the stream finishes.
    func testAConnectionStreamsChunksInOrderAndClosesAtTheEnd() async throws {
        final class Router: MobileLocalAPIRouting {
            var continuation: AsyncStream<Data>.Continuation?
            func route(_ request: MobileLocalAPI.Request) async -> MobileLocalAPI.Response {
                let (stream, continuation) = AsyncStream<Data>.makeStream()
                self.continuation = continuation
                return MobileLocalAPI.Response(status: 200, headers: ["Content-Type": "text/event-stream"], stream: stream)
            }
        }
        let router = Router()
        let server = MobileLocalAPIServer(router: router)
        let handler = Self.connection(router)
        var receives: [MobileLocalAPIConnection.ReceiveCompletion] = []
        var sent: [Data] = []
        var cancelled = 0
        handler.receiveForTesting = { receives.append($0) }
        handler.sendForTesting = { data, completion in sent.append(data); completion(nil) }
        handler.cancelForTesting = { cancelled += 1 }
        server.keepForTesting(handler)
        handler.startForTesting()
        try XCTUnwrap(receives.first)(Data("GET /events HTTP/1.1\r\nHost: 127.0.0.1:47733\r\n\r\n".utf8), false, nil)
        try await waitUntil { router.continuation != nil && sent.count == 1 }
        let head = String(decoding: sent[0], as: UTF8.self)
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(head.contains("Content-Type: text/event-stream\r\n"))
        XCTAssertTrue(head.contains("Connection: close\r\n"))
        XCTAssertFalse(head.contains("Content-Length"))
        router.continuation?.yield(Data("one".utf8))
        router.continuation?.yield(Data("two".utf8))
        try await waitUntil { sent.count == 3 }
        XCTAssertEqual(sent.dropFirst().map { String(decoding: $0, as: UTF8.self) }, ["one", "two"])
        XCTAssertEqual(cancelled, 0)
        router.continuation?.finish()
        try await waitUntil { cancelled == 1 && server.connectionCountForTesting == 0 }
    }

    // MARK: Server

    /// A port another listener holds is skipped, and a streamed answer reaches the client in
    /// order without a length, which is how Server-Sent Events are delivered.
    func testABusyPortIsSkippedAndAStreamedAnswerHasNoLength() async throws {
        let holder = try await Self.heldPort()
        defer { holder.listener.cancel() }
        let free = try await Self.unusedPort()
        let router = StreamRouter()
        let server = MobileLocalAPIServer(router: router)
        server.start(ports: [holder.port, free])
        let bound = await server.waitUntilReady()
        XCTAssertEqual(bound, free)
        XCTAssertEqual(server.boundPort, free)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (body, response) = try await session.data(from: XCTUnwrap(URL(string: "http://127.0.0.1:\(free)/v1/events")))
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertNil(http.value(forHTTPHeaderField: "Content-Length"))
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "data: one\n\ndata: two\n\n")
        XCTAssertEqual(router.paths, ["/v1/events"])
        await server.stop().value
        XCTAssertNil(server.boundPort)
    }

    func testEveryPortBusyEndsTheWaitWithoutAPort() async throws {
        let holder = try await Self.heldPort()
        defer { holder.listener.cancel() }
        let server = MobileLocalAPIServer(router: StreamRouter())
        server.start(ports: [holder.port])
        var bound = await server.waitUntilReady()
        XCTAssertNil(bound)
        bound = await server.waitUntilReady()
        XCTAssertNil(bound, "a server that is not listening answers at once")
        // The same server can start again later.
        let free = try await Self.unusedPort()
        server.start(ports: [free])
        bound = await server.waitUntilReady()
        XCTAssertEqual(bound, free)
        await server.stop().value
    }

    /// Another app that takes the clients' address while Pichi serves would receive their requests, with the tokens.
    func testNoOtherAppCanTakeTheClientsAddressWhileTheServerListens() async throws {
        let port = try await Self.unusedPort()
        let server = MobileLocalAPIServer(router: StreamRouter())
        server.start(ports: [port])
        let bound = await server.waitUntilReady()
        XCTAssertEqual(bound, port)
        let other = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(other) }
        var yes: Int32 = 1
        for option in [SO_REUSEADDR, SO_REUSEPORT] {
            XCTAssertEqual(setsockopt(other, SOL_SOCKET, option, &yes, socklen_t(MemoryLayout<Int32>.size)), 0)
        }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let taken = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(other, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        let error = errno
        XCTAssertEqual(taken, -1)
        XCTAssertEqual(error, EADDRINUSE)
        await server.stop().value
    }

    func testRequestsAreReadInPartsAndMalformedOrLargeOnesAreRefused() throws {
        func parse(_ text: String, limit: Int = 1024) -> MobileLocalAPI.ParsedRequest {
            MobileLocalAPI.parse(Data(text.utf8), limit: limit)
        }
        func refusal(_ text: String) -> (Int, String?)? {
            guard case let .failure(response) = parse(text) else { return nil }
            return (response.status, (try? json(response.body))?["code"] as? String)
        }
        let whole = "GET /v1/status?after=3&name=%D0%B0 HTTP/1.1\r\nHost: 127.0.0.1:47733\r\nAuthorization:  Bearer x\r\n\r\n"
        for length in [0, 10, whole.utf8.count - 1] {
            guard case .incomplete = parse(String(decoding: Data(whole.utf8).prefix(length), as: UTF8.self)) else {
                return XCTFail("complete after \(length) bytes")
            }
        }
        guard case let .request(request) = parse(whole) else { return XCTFail("not read") }
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.path, "/v1/status")
        XCTAssertEqual(request.query, ["after": "3", "name": "а"])
        XCTAssertEqual(request.headers, ["host": "127.0.0.1:47733", "authorization": "Bearer x"])
        // A body is waited for although no route reads it.
        guard case .incomplete = parse("POST /v1/status HTTP/1.1\r\nContent-Length: 5\r\n\r\nab") else { return XCTFail("body skipped") }

        XCTAssertEqual(refusal("nonsense\r\n\r\n")?.0, 400)
        XCTAssertEqual(refusal("GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n")?.1, "bad_request")
        XCTAssertEqual(refusal("GET / HTTP/1.1\r\nX-Fill: " + String(repeating: "a", count: 2048))?.0, 413)
        XCTAssertEqual(refusal("POST / HTTP/1.1\r\nContent-Length: 4096\r\n\r\n")?.1, "request_too_large")
        XCTAssertEqual(refusal("POST / HTTP/1.1\r\nContent-Length: \(Int.max)\r\n\r\n")?.0, 413)
    }

    /// A web page can reach 127.0.0.1 under its own host name; an app's request names this server.
    func testOnlyRequestsThatNameThisServerAndComeFromNoBrowserAreServed() {
        func status(_ headers: [String: String]) -> Int? {
            MobileLocalAPI.rejection(of: .init(method: "GET", path: "/v1/status", query: [:], headers: headers), port: 47_735)?.status
        }
        for host in ["127.0.0.1:47735", "localhost:47735", "LOCALHOST:47735", "[::1]:47735"] { XCTAssertNil(status(["host": host]), host) }
        for host in ["127.0.0.1:47733", "127.0.0.1", "pichi.example:47735", ""] { XCTAssertEqual(status(["host": host]), 403, host) }
        XCTAssertEqual(status([:]), 403)
        XCTAssertEqual(status(["host": "127.0.0.1:47735", "origin": "https://pichi.example"]), 403)
    }

    /// The refusal goes out before the body or endless headers are buffered, and is never routed.
    func testARequestAboveTheLimitIsAnsweredWithoutWaitingForTheRest() async throws {
        for received in ["POST /v1/events HTTP/1.1\r\nHost: 127.0.0.1:47733\r\nContent-Length: 4096\r\n\r\n",
                         "GET /v1/events HTTP/1.1\r\nX-Fill: " + String(repeating: "a", count: 2048)] {
            let router = StreamRouter()
            let handler = Self.connection(router, limits: .init(requestBytes: 1024, connections: 1, requestTime: .seconds(10)))
            var receive: MobileLocalAPIConnection.ReceiveCompletion?
            var sent: [Data] = [], cancelled = 0
            handler.receiveForTesting = { receive = $0 }
            handler.sendForTesting = { data, completion in sent.append(data); completion(nil) }
            handler.cancelForTesting = { cancelled += 1 }
            handler.startForTesting()
            try XCTUnwrap(receive)(Data(received.utf8), false, nil)
            try await waitUntil { cancelled == 1 }
            XCTAssertEqual(sent.count, 1)
            XCTAssertTrue(String(decoding: sent.first ?? Data(), as: UTF8.self).hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"))
            XCTAssertEqual(router.paths, [])
        }
    }

    /// A connection that asks for nothing holds its place only briefly. The limit covers the
    /// request: an answer may stream for much longer.
    func testAnIdleConnectionGivesItsPlaceBackAndALongAnswerIsNotCut() async throws {
        let port = try await Self.unusedPort()
        let router = StreamRouter()
        router.pause = .milliseconds(900)
        let server = MobileLocalAPIServer(router: router, limits: .init(requestBytes: 1024, connections: 1, requestTime: .milliseconds(300)))
        server.start(ports: [port])
        let bound = await server.waitUntilReady()
        XCTAssertEqual(bound, port)
        let first = try Self.client(port), second = try Self.client(port)
        defer { first.connection.cancel(); second.connection.cancel() }
        await first.closed.value
        await second.closed.value
        try await waitUntil { server.connectionCountForTesting == 0 }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (body, _) = try await session.data(from: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/events")))
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "data: one\n\ndata: two\n\n")
        XCTAssertEqual(router.paths, ["/v1/events"])
        await server.stop().value
    }

    /// With every place taken, whoever has asked for nothing for the longest time makes room. An
    /// answer on its way is never cut for a newcomer.
    func testIdleConnectionsMakeRoomForARequestButARunningAnswerDoesNot() async throws {
        let port = try await Self.unusedPort()
        let router = StreamRouter()
        router.holdsAnswers = true
        let server = MobileLocalAPIServer(router: router, limits: .init(requestBytes: 1024, connections: 2, requestTime: .seconds(30)))
        server.start(ports: [port])
        let bound = await server.waitUntilReady()
        XCTAssertEqual(bound, port)
        let first = try Self.client(port)
        defer { first.connection.cancel() }
        try await waitUntil { server.connectionCountForTesting == 1 }
        let second = try Self.client(port)
        defer { second.connection.cancel() }
        try await waitUntil { server.connectionCountForTesting == 2 }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/events"))
        async let one = session.data(from: url)
        await first.closed.value
        try await waitUntil { router.paths.count == 1 }
        async let two = session.data(from: url)
        await second.closed.value
        try await waitUntil { router.paths.count == 2 }
        // Both places now hold an answer, so a third caller is turned away.
        let third = try Self.client(port)
        defer { third.connection.cancel() }
        await third.closed.value
        XCTAssertEqual(server.connectionCountForTesting, 2)
        router.holdsAnswers = false
        let bodies = try await [one.0, two.0].map { String(decoding: $0, as: UTF8.self) }
        XCTAssertEqual(bodies, Array(repeating: "data: one\n\ndata: two\n\n", count: 2))
        await server.stop().value
    }

    /// Clients know the port only from the start answer, so a restarted server takes the same one.
    /// The system frees it a moment after the stop, and the connections that the server closed
    /// itself linger for longer.
    func testARestartedServerGetsItsPortBackAtOnce() async throws {
        let port = try await Self.unusedPort(), other = try await Self.unusedPort()
        let router = StreamRouter()
        let server = MobileLocalAPIServer(router: router)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/events"))
        for round in 1...5 {
            server.start(ports: [port, other])
            let bound = await server.waitUntilReady()
            XCTAssertEqual(bound, port, "start \(round)")
            // One answer ends by itself, one stream is still open when the server stops.
            router.pause = .zero
            _ = try await session.data(from: url)
            router.pause = .seconds(5)
            let (bytes, _) = try await session.bytes(from: url)
            var lines = bytes.lines.makeAsyncIterator()
            let first = try await lines.next()
            XCTAssertEqual(first, "data: one")
            server.stop()
        }
        // Stopped while it still waits for its port, it does not come back.
        server.start(ports: [port, other])
        server.stop()
        let none = await server.waitUntilReady()
        XCTAssertNil(none)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(server.boundPort)
    }

    /// The owner learns about a listener that stopped serving, not about one that never served.
    func testOnlyAServingListenerReportsItsLoss() async {
        let server = MobileLocalAPIServer(router: StreamRouter())
        var losses = 0
        server.onListenerLost = { losses += 1 }
        var generation = server.listenForTesting(ports: [47_733])
        server.handleForTesting(.failed(.posix(.ECONNABORTED)), generation: generation)
        XCTAssertEqual(losses, 0)
        generation = server.listenForTesting(ports: [47_733])
        server.handleForTesting(.ready, generation: generation)
        XCTAssertEqual(server.boundPort, 47_733)
        server.handleForTesting(.failed(.posix(.ECONNABORTED)), generation: generation)
        XCTAssertEqual(losses, 1)
        XCTAssertNil(server.boundPort)
        server.handleForTesting(.ready, generation: generation)
        XCTAssertNil(server.boundPort, "a retired listener changes nothing")
    }

    // MARK: Links end to end

    func testFirstStartAsksOnceThenStartsAndStopsWithTheToken() async throws {
        let fixture = try Fixture(grant: false)
        func link(_ command: String, _ items: String) throws -> URL {
            try XCTUnwrap(URL(string: "pichivoice://v1/session/\(command)?\(items)&return_url=\(returnURL)"))
        }
        func answer(to url: URL) async throws -> [String: String] {
            XCTAssertTrue(fixture.bridge.handle(url))
            await fixture.bridge.waitForLinks()
            return try fixture.probe.lastAnswer()
        }

        fixture.probe.allow = false
        var reply = try await answer(to: link("start", "external_id=visit-1&title=Visit"))
        XCTAssertEqual(reply["status"], "denied")
        XCTAssertNil(reply["token"])
        XCTAssertTrue(fixture.bridge.grants.isEmpty)
        XCTAssertTrue(fixture.recorder.started.isEmpty)

        // Allowed: one answer starts the recording and hands over the token.
        fixture.probe.allow = true
        reply = try await answer(to: link("start", "external_id=visit-1&title=Visit&location=Office"))
        XCTAssertEqual(reply["status"], "recording")
        XCTAssertEqual(fixture.probe.consents.last, .init(returnScheme: "myapp"))
        XCTAssertEqual(fixture.probe.consents.count, 2)
        let token = try XCTUnwrap(reply["token"])
        XCTAssertNotNil(fixture.bridge.grant(forToken: token))
        XCTAssertEqual(fixture.store.grants.map(\.tokenSHA256), [MobileLocalAPI.tokenDigest(token)], "only a digest is stored")
        let sessionID = try XCTUnwrap(reply["session_id"].flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(fixture.recorder.started, [.init(title: "Visit", location: "Office", externalID: "visit-1")])
        let owner = try XCTUnwrap(fixture.bridge.grants.first).id
        XCTAssertEqual(fixture.bridge.sessions.log(sessionID)?.externalID(for: owner), "visit-1")

        // The same start again answers with the same recording; another one is busy.
        reply = try await answer(to: link("start", "token=\(token)&external_id=visit-1"))
        XCTAssertEqual(reply["session_id"], sessionID.uuidString)
        reply = try await answer(to: link("start", "token=\(token)&external_id=visit-2"))
        XCTAssertEqual(reply["reason"], "busy")
        reply = try await answer(to: link("start", "external_id=visit-1"))
        XCTAssertEqual(reply["reason"], "busy", "nobody is asked for access in the middle of a recording")
        XCTAssertEqual(fixture.recorder.started.count, 1)

        reply = try await answer(to: link("stop", "token=\(token)&session_id=\(sessionID.uuidString)"))
        XCTAssertEqual(reply["status"], "stopped")
        XCTAssertEqual(fixture.recorder.stops, 1)
        try await waitUntil { fixture.probe.backgroundActivities == 0 }

        // From the second time on: no question and no token in the answer.
        reply = try await answer(to: link("start", "token=\(token)&external_id=visit-2"))
        XCTAssertEqual(reply["status"], "recording")
        XCTAssertNil(reply["token"])
        XCTAssertEqual(fixture.probe.consents.count, 2)
        reply = try await answer(to: link("stop", "token=\(MobileLocalAPI.makeToken())"))
        XCTAssertEqual(reply["reason"], "unauthorized")
        XCTAssertEqual(fixture.recorder.stops, 1)
        try await fixture.recorder.stop()

        fixture.probe.refusalReason = "restricted_mode"
        reply = try await answer(to: link("start", "token=\(token)"))
        XCTAssertEqual(reply["reason"], "restricted_mode")
        XCTAssertEqual(fixture.recorder.started.count, 2)
    }

    func testRemovedOrForeignAccessAsksAgainAndAFailedStartKeepsNewAccess() async throws {
        let fixture = try Fixture()
        let old = try XCTUnwrap(fixture.bridge.grants.first)
        fixture.bridge.revoke(old)
        XCTAssertNil(fixture.bridge.grant(forToken: fixture.token))
        let response = await fixture.router.route(request("/v1/status", token: fixture.key))
        XCTAssertEqual(response.status, 401)

        // The removed token asks again; the new access survives a recording that could not start.
        fixture.recorder.startError = MeetingCoordinatorError.activityInProgress
        let start = "pichivoice://v1/session/start?return_url=\(returnURL)&token="
        fixture.bridge.handle(try XCTUnwrap(URL(string: start + fixture.token)))
        await fixture.bridge.waitForLinks()
        var reply = try fixture.probe.lastAnswer()
        XCTAssertEqual(reply["reason"], "busy")
        XCTAssertEqual(fixture.probe.consents.count, 1)
        let token = try XCTUnwrap(reply["token"])
        XCTAssertNotEqual(token, fixture.token)
        XCTAssertNotNil(fixture.bridge.grant(forToken: token))

        // A token counts only when the answer returns to the scheme it was issued to.
        fixture.recorder.startError = nil
        fixture.probe.allow = false
        fixture.bridge.handle(try XCTUnwrap(URL(string: "pichivoice://v1/session/start?token=\(token)&return_url=otherapp://back")))
        await fixture.bridge.waitForLinks()
        reply = try fixture.probe.lastAnswer(scheme: "otherapp")
        XCTAssertEqual(reply["status"], "denied")
        XCTAssertEqual(fixture.probe.consents.last, .init(returnScheme: "otherapp"))
        XCTAssertTrue(fixture.recorder.started.isEmpty)
        _ = try await fixture.startRecording()
        fixture.bridge.handle(try XCTUnwrap(URL(string: "pichivoice://v1/session/stop?token=\(token)&return_url=otherapp://back")))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer(scheme: "otherapp")["reason"], "unauthorized")
        XCTAssertEqual(fixture.recorder.stops, 0)
        try await fixture.recorder.stop()
    }

    /// Access belongs to the scheme: allowing it again replaces the old token instead of adding an app.
    func testAllowingTheSameSchemeAgainReplacesItsToken() async throws {
        let fixture = try Fixture()
        fixture.bridge.handle(try XCTUnwrap(URL(string: "pichivoice://v1/session/start?return_url=MYAPP://pichi/callback")))
        await fixture.bridge.waitForLinks()
        let token = try XCTUnwrap(fixture.probe.lastAnswer()["token"])
        XCTAssertEqual(fixture.bridge.grants.map(\.returnScheme), ["myapp"])
        XCTAssertNil(fixture.bridge.grant(forToken: fixture.token), "the old token no longer works")
        XCTAssertNotNil(fixture.bridge.grant(forToken: token))
        try await fixture.recorder.stop()
    }

    /// Every state in which Pichi cannot serve a link is answered with its own reason.
    func testStartAndStopLinksAnswerWithTheReasonTheyFail() async throws {
        let fixture = try Fixture()
        let start = "pichivoice://v1/session/start?token=\(fixture.token)&return_url=\(returnURL)"
        let firstStart = "pichivoice://v1/session/start?return_url=newapp://back"
        let stop = "pichivoice://v1/session/stop?token=\(fixture.token)&return_url=\(returnURL)"
        func reason(_ link: String) async throws -> String? {
            fixture.bridge.handle(try XCTUnwrap(URL(string: link)))
            await fixture.bridge.waitForLinks()
            return try fixture.probe.lastAnswer(scheme: link == firstStart ? "newapp" : "myapp")["reason"]
        }
        var answer = try await reason(stop)
        XCTAssertEqual(answer, "not_recording")
        fixture.probe.refusalReason = "setup_required"
        answer = try await reason(start)
        XCTAssertEqual(answer, "setup_required")
        fixture.probe.refusalReason = nil
        fixture.probe.profileID = nil
        for link in [start, stop] {
            answer = try await reason(link)
            XCTAssertEqual(answer, "unavailable", "hidden private data is not a lost permission")
        }
        fixture.probe.profileID = "guest"

        fixture.recorder.startError = URLError(.cannotOpenFile)
        answer = try await reason(start)
        XCTAssertEqual(answer, "start_failed")
        fixture.probe.microphoneIsDenied = true
        answer = try await reason(start)
        XCTAssertEqual(answer, "microphone_denied")
        fixture.probe.microphoneIsDenied = false
        fixture.recorder.startError = nil
        fixture.store.failure = MobileLocalAPIGrantStoreError.invalidItem
        answer = try await reason(firstStart)
        XCTAssertEqual(answer, "storage_failed")
        fixture.store.failure = nil
        XCTAssertTrue(fixture.recorder.started.isEmpty)
        let questions = fixture.probe.consents.count

        // While Pichi ends or processes a recording nobody is asked for access in vain.
        let id = try await fixture.startRecording()
        fixture.recorder.stopsAt = .stopping
        fixture.bridge.handle(try XCTUnwrap(URL(string: stop)))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping")
        answer = try await reason(firstStart)
        XCTAssertEqual(answer, "busy")
        // The same link again, or one after the user pressed Stop in Pichi, only waits for the end.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            fixture.recorder.process(id)
            fixture.recorder.complete(id)
        }
        fixture.bridge.handle(try XCTUnwrap(URL(string: stop)))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopped")
        XCTAssertEqual(try fixture.probe.lastAnswer()["session_id"], id.uuidString)
        XCTAssertEqual(fixture.recorder.stops, 1)

        // Pichi still makes the final text of a recording: nobody is told that it has all of it.
        let next = try await fixture.startRecording()
        fixture.recorder.stopsAt = .processing
        try await fixture.recorder.stop()
        answer = try await reason(firstStart)
        XCTAssertEqual(answer, "busy")
        fixture.bridge.handle(try fixture.link("stop", "session_id=\(next.uuidString)"))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping")
        XCTAssertEqual(fixture.probe.consents.count, questions)
    }

    /// The next visit begins at once: what is left of the last recording waits, as after the Record button.
    func testAStartLinkDoesNotWaitUntilTheLastRecordingIsProcessed() async throws {
        let fixture = try Fixture(startWaitLimit: .milliseconds(50))
        let first = try await fixture.startRecording()
        fixture.recorder.stopsAt = .processing
        try await fixture.recorder.stop()
        // Pichi forgets it soon after its end, possibly before this test looks.
        let ended = try XCTUnwrap(fixture.bridge.sessions.log(first))
        let link = try XCTUnwrap(URL(string: "pichivoice://v1/session/start?token=\(fixture.token)&external_id=visit-2&return_url=\(returnURL)"))
        fixture.bridge.handle(link)
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["reason"], "busy", "Its sound is not on disk yet")

        fixture.recorder.canMakeRoom = true
        fixture.bridge.handle(link)
        await fixture.bridge.waitForLinks()
        let answer = try fixture.probe.lastAnswer()
        XCTAssertEqual(answer["status"], "recording")
        XCTAssertEqual(answer["session_id"], fixture.recorder.activeSessionID?.uuidString)
        XCTAssertNotEqual(answer["session_id"], first.uuidString)
        XCTAssertEqual(ended.state, .stopped, "Its readers know that it is over")
        XCTAssertFalse(ended.isComplete, "and that its final text was not ready yet")
    }

    /// Without its sound a recording cannot be finished later, so the next one begins as soon as its text is there.
    func testAStartWaitsForTheTextOfARecordingWithoutSound() async throws {
        let fixture = try Fixture(startWaitLimit: .seconds(60))
        let first = try await fixture.startRecording()
        let log = try XCTUnwrap(fixture.bridge.sessions.log(first))
        fixture.recorder.stopsAt = .processing
        try await fixture.recorder.stop()
        fixture.bridge.handle(try fixture.link("start", "external_id=visit-2"))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(fixture.probe.opened.isEmpty)
        XCTAssertEqual(fixture.recorder.started.count, 1)

        // For a moment after that the recorder still takes no new recording.
        fixture.recorder.isCleaningUp = true
        fixture.recorder.complete(first)
        try await waitUntil { log.isComplete }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(fixture.probe.opened.isEmpty)
        fixture.recorder.isCleaningUp = false
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "recording")
        XCTAssertEqual(fixture.recorder.started.count, 2)
    }

    /// The text of the last recording makes room for the next one and is finished after it. Its app reads on, and the
    /// time iOS gives in the background is kept for the end: an app that records runs without it.
    func testATextThatMadeRoomIsFinishedAfterTheNextRecording() async throws {
        let fixture = try Fixture()
        let first = try await fixture.startRecording()
        fixture.recorder.say("Первая фраза")
        let log = try XCTUnwrap(fixture.bridge.sessions.log(first)), itsTurn = Gate()
        fixture.recorder.afterBreakingOff = { id in
            await itsTurn.wait()
            fixture.recorder.saved[id] = Self.recording(["Первая фраза", "и ещё пара слов"])
        }
        fixture.recorder.stopsAt = .processing
        try await fixture.recorder.stop()
        XCTAssertEqual(fixture.probe.backgroundActivities, 1)

        fixture.recorder.canMakeRoom = true
        fixture.recorder.beforePreparing = { fixture.recorder.state = .interrupted(first) }
        let answer = try await fixture.start("external_id=visit-2")
        XCTAssertEqual(answer["status"], "recording")
        try await waitUntil { fixture.probe.backgroundActivities == 0 }
        XCTAssertEqual(log.state, .stopping, "its end is still to come")
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }, ["Первая фраза"])

        let second = try XCTUnwrap(fixture.recorder.activeSessionID)
        let next = try XCTUnwrap(fixture.bridge.sessions.log(second))
        try await fixture.recorder.stop()
        XCTAssertEqual(fixture.probe.backgroundActivities, 1)
        fixture.recorder.complete(second)
        try await waitUntil { next.state.isEnded }
        XCTAssertTrue(next.isComplete)
        XCTAssertFalse(log.state.isEnded)
        XCTAssertGreaterThan(fixture.probe.backgroundActivities, 0)
        itsTurn.open()
        try await waitUntil { log.state.isEnded }
        XCTAssertEqual(log.state, .stopped)
        XCTAssertTrue(log.isComplete)
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }.filter { $0 != "" },
                       ["Первая фраза", "и ещё пара слов"])
    }

    /// The user has just begun a recording in Pichi when an app asks to stop it. The microphone
    /// is not running yet, and stopping it now would break it until the next launch.
    func testAStopLinkWaitsUntilTheRecordingRuns() async throws {
        let fixture = try Fixture()
        let stop = try XCTUnwrap(URL(string: "pichivoice://v1/session/stop?token=\(fixture.token)&return_url=\(returnURL)"))
        let id = fixture.recorder.prepare(externalID: nil)
        fixture.bridge.handle(stop)
        try await waitUntil { fixture.probe.backgroundActivities == 1 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(fixture.recorder.stops, 0, "still being prepared")
        fixture.recorder.state = .recording(id)
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(fixture.recorder.stops, 1)
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopped")
        XCTAssertEqual(try fixture.probe.lastAnswer()["session_id"], id.uuidString)

        // This one never begins, so there is nothing to stop.
        try await waitUntil { fixture.probe.backgroundActivities == 0 }
        let failed = fixture.recorder.prepare(externalID: nil)
        fixture.bridge.handle(stop)
        try await waitUntil { fixture.probe.backgroundActivities == 1 }
        fixture.recorder.state = .interrupted(failed)
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(fixture.recorder.stops, 1)
        XCTAssertEqual(try fixture.probe.lastAnswer()["session_id"], failed.uuidString)
    }

    // MARK: A link's screen, log and speed

    /// The screen comes with the link itself, the answer waits for the microphone, and one line
    /// of the log says how long each step took, with nothing about the recording or its app.
    func testAStartLinkHoldsItsScreenAnswersOnlyWithARunningMicrophoneAndLogsItsSteps() async throws {
        let fixture = try Fixture()
        fixture.bridge.setSceneActive(true)
        let microphone = Gate()
        fixture.recorder.whilePreparing = { await microphone.wait() }
        fixture.bridge.handle(try fixture.link("start", "external_id=visit-1&title=Synthetic%20visit"))
        XCTAssertEqual(fixture.bridge.linkPhase, .starting, "set before anything else is drawn or read")
        try await waitUntil { fixture.recorder.started.count == 1 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(fixture.probe.opened.isEmpty, "status=recording is never said without a microphone")

        microphone.open()
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "recording")
        XCTAssertEqual(fixture.bridge.linkPhase, .starting, "kept while iOS switches to the other app")
        let line = try XCTUnwrap(fixture.probe.lines.last)
        XCTAssertEqual(fixture.probe.lines.count, 1)
        XCTAssertNotNil(line.range(of: #"^Local API link command=start outcome=recording readyMs=\d+ sessionMs=\d+ microphoneMs=\d+( portMs=\d+)? openMs=\d+$"#,
                                   options: .regularExpression), line)
        XCTAssertFalse(line.contains(fixture.token) || line.contains("visit") || line.contains("myapp"))

        // Pichi is left; the person comes back later and finds the ordinary screen.
        fixture.bridge.setSceneActive(false)
        XCTAssertEqual(fixture.bridge.linkPhase, .starting, "nothing is read behind the other app")
        fixture.bridge.setSceneActive(true)
        XCTAssertNil(fixture.bridge.linkPhase)
    }

    func testAnAnswerThatOpensNothingLeavesTheLinkScreenAfterAMoment() async throws {
        let fixture = try Fixture(linger: .milliseconds(50))
        fixture.bridge.setSceneActive(true)
        _ = try await fixture.start("external_id=visit-1")
        try await waitUntil { fixture.bridge.linkPhase == nil }
    }

    func testAFailedRefusedOrDeniedStartShowsTheOrdinaryScreen() async throws {
        let fixture = try Fixture(grant: false)
        fixture.bridge.setSceneActive(true)
        fixture.probe.allow = false
        var reply = try await fixture.start("external_id=visit-1")
        XCTAssertEqual(reply["status"], "denied")
        XCTAssertNil(fixture.bridge.linkPhase)

        // The question stands over Pichi's own screen; after "Allow" the start is served as usual.
        fixture.probe.allow = true
        var whileAsked: MobileLinkPhase? = .stopping
        var whileStarting: MobileLinkPhase?
        fixture.probe.whenAsked = { whileAsked = fixture.bridge.linkPhase }
        fixture.recorder.whilePreparing = { whileStarting = fixture.bridge.linkPhase }
        reply = try await fixture.start("external_id=visit-1")
        XCTAssertEqual(reply["status"], "recording")
        XCTAssertNil(whileAsked)
        XCTAssertEqual(whileStarting, .starting)

        try await fixture.recorder.stop()
        fixture.recorder.startError = MobileLocalAPIStartError.unavailable
        reply = try await fixture.start("external_id=visit-2&token=\(try XCTUnwrap(reply["token"]))")
        XCTAssertEqual(reply["status"], "error")
        XCTAssertNil(fixture.bridge.linkPhase)
        XCTAssertEqual(fixture.probe.lines.last?.contains("outcome=error:unavailable"), true)

        for refusal in ["restricted_mode", "setup_required"] {
            fixture.probe.refusalReason = refusal
            fixture.bridge.handle(try fixture.link("start"))
            XCTAssertNil(fixture.bridge.linkPhase, refusal)
            await fixture.bridge.waitForLinks()
        }
    }

    func testAStopLinkAnswersOnceTheSoundIsSavedWhileTheTextIsFinished() async throws {
        let fixture = try Fixture(stopAnswerLimit: .seconds(60))
        fixture.bridge.setSceneActive(true)
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        let textDone = Gate()
        fixture.recorder.whileStopping = { id in
            fixture.recorder.audioSaved.send(id)
            await textDone.wait()
            fixture.recorder.say("Последние слова")
        }
        fixture.bridge.handle(try fixture.link("stop", "session_id=\(id.uuidString)"))
        XCTAssertEqual(fixture.bridge.linkPhase, .stopping)
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping")
        XCTAssertEqual(fixture.recorder.state, .stopping(id), "the answer did not wait for the text")
        XCTAssertGreaterThan(fixture.probe.backgroundActivities, 0, "iOS is still asked for time to finish")
        let line = try XCTUnwrap(fixture.probe.lines.last)
        XCTAssertNotNil(line.range(of: #"^Local API link command=stop outcome=stopping readyMs=\d+ microphoneMs=\d+ openMs=\d+$"#,
                                   options: .regularExpression), line)

        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        textDone.open()
        try await waitUntil { log.state.isEnded }
        XCTAssertTrue(log.isComplete)
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }, ["Последние слова"])
    }

    /// The next visit starts while the last one is still saved: it waits instead of answering
    /// `busy`, and its own stop works although the earlier stop has not returned.
    func testAStartRightAfterAStopWaitsForTheLastRecordingAndCanBeStopped() async throws {
        let fixture = try Fixture(stopAnswerLimit: .seconds(60), startWaitLimit: .seconds(60))
        fixture.bridge.setSceneActive(true)
        let started = try await fixture.start("external_id=visit-1")
        let first = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        let firstText = Gate()
        fixture.recorder.stopsAt = .stopping
        fixture.recorder.whileStopping = { id in
            fixture.recorder.audioSaved.send(id)
            if id == first { await firstText.wait() }
        }
        _ = try await fixture.start("external_id=visit-1")
        fixture.bridge.handle(try fixture.link("stop", "session_id=\(first.uuidString)"))
        await fixture.bridge.waitForLinks()
        let answered = fixture.probe.opened.count

        var whileStarting: MobileLinkPhase?
        fixture.recorder.whilePreparing = { whileStarting = fixture.bridge.linkPhase }
        fixture.bridge.handle(try fixture.link("start", "external_id=visit-2"))
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(fixture.bridge.linkPhase, .stopping, "the person sees what Pichi waits for")
        XCTAssertEqual(fixture.probe.opened.count, answered, "no busy answer while the sound is being saved")
        fixture.recorder.canMakeRoom = true
        fixture.recorder.state = .processing(first, .transcribing)
        await fixture.bridge.waitForLinks()
        let second = try XCTUnwrap(try fixture.probe.lastAnswer()["session_id"].flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "recording")
        XCTAssertEqual(whileStarting, .starting)

        fixture.bridge.handle(try fixture.link("stop", "session_id=\(second.uuidString)"))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping")
        XCTAssertEqual(fixture.recorder.stops, 2)
        firstText.open()
    }

    /// A start that waited for the last recording goes by what is allowed now, not by what was when its link came.
    func testAStartThatWaitedChecksAgainWhetherItMayRecord() async throws {
        let changes: [(what: String, answer: String, change: @MainActor (Fixture) throws -> Void)] = [
            ("Restricted mode is on", "restricted_mode", { $0.probe.refusalReason = "restricted_mode" }),
            ("private data is hidden", "unavailable", { $0.probe.profileID = nil }),
            ("the person has left Pichi", "unavailable", { $0.probe.isInFront = false }),
            ("the app was disconnected", "denied", { fixture in
                fixture.probe.allow = false
                fixture.bridge.revoke(try XCTUnwrap(fixture.bridge.grants.first))
            }),
        ]
        for (what, expected, change) in changes {
            let fixture = try Fixture(stopAnswerLimit: .seconds(60), startWaitLimit: .seconds(60))
            fixture.bridge.setSceneActive(true)
            let started = try await fixture.start("external_id=visit-1")
            let first = try XCTUnwrap(started["session_id"])
            fixture.recorder.stopsAt = .stopping
            fixture.recorder.whileStopping = { fixture.recorder.audioSaved.send($0) }
            // The start comes before the stop is answered, and still says what it waits for.
            fixture.bridge.handle(try fixture.link("stop", "session_id=\(first)"))
            fixture.bridge.handle(try fixture.link("start", "external_id=visit-2"))
            try await waitUntil { fixture.probe.opened.count == 2 && fixture.bridge.linkPhase == .stopping }
            XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping")

            try change(fixture)
            fixture.recorder.canMakeRoom = true
            await fixture.bridge.waitForLinks()
            let answer = try fixture.probe.lastAnswer()
            XCTAssertEqual(answer["reason"] ?? answer["status"], expected, what)
            XCTAssertEqual(fixture.recorder.started.count, 1, "nothing is recorded: \(what)")
        }
    }

    private final class Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    /// The text goes away soon after it has ended, however long Pichi needed to finish it; its id still
    /// answers a late stop link.
    func testARecordingIsForgottenSoonAfterItsTextHasEnded() async throws {
        let fixture = try Fixture(ports: [try await Self.unusedPort()])
        fixture.recorder.stopsAt = .processing
        let id = try await fixture.startRecording()
        fixture.recorder.say("Вторая фраза")
        try await fixture.recorder.stop()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(fixture.bridge.isServingForTesting, "the final text is still being made")
        var response = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/transcript", token: fixture.key))
        let transcript = try json(response.body)
        XCTAssertEqual(transcript["state"] as? String, "stopping")
        XCTAssertEqual(transcript["complete"] as? Bool, false)
        XCTAssertEqual(transcript["duration_s"] as? Double, 3, "its length no longer grows")
        let sign = await fixture.keepAlive(id.uuidString)
        XCTAssertEqual(sign.status, 404, "there is no recording to keep alive")

        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        fixture.recorder.complete(id)
        try await waitUntil { fixture.bridge.sessions.logs.isEmpty }
        XCTAssertEqual(log.state, .stopped)
        XCTAssertTrue(log.isComplete)
        XCTAssertFalse(fixture.bridge.isServingForTesting)
        response = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/transcript", token: fixture.key))
        XCTAssertEqual(response.status, 401)
        fixture.bridge.handle(try XCTUnwrap(URL(string: "pichivoice://v1/session/stop?token=\(fixture.token)&session_id=\(id.uuidString)&return_url=\(returnURL)")))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopped")
    }

    /// A stop link brings Pichi to the front and leaves it at once: iOS must not suspend Pichi
    /// before clients have read the end.
    func testTheEndIsServedInTheBackgroundWhereverTheRecordingEnded() async throws {
        // A port of its own: a server without one would be gone before the end is read.
        let fixture = try Fixture(ports: [try await Self.unusedPort()], grace: .seconds(1))
        fixture.bridge.setSceneActive(true)
        _ = try await fixture.startRecording()
        XCTAssertEqual(fixture.probe.backgroundActivities, 0, "the audio mode keeps Pichi running while it records")
        fixture.recorder.stopsAt = .processing
        try await fixture.recorder.stop()
        XCTAssertEqual(fixture.probe.backgroundActivities, 1, "from the moment the microphone stops")
        fixture.bridge.setSceneActive(false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.probe.backgroundActivities, 1, "for as long as the text is not finished")
        // iOS limits this time and counts it anew once Pichi has been in front.
        let asked = fixture.probe.activities.count
        fixture.bridge.setSceneActive(true)
        fixture.bridge.setSceneActive(false)
        XCTAssertEqual(fixture.probe.activities.count, asked + 1)
        XCTAssertEqual(fixture.probe.backgroundActivities, 1)
        let id = try XCTUnwrap(fixture.recorder.activeSessionID), log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        fixture.recorder.complete(id)
        try await waitUntil { log.state == .stopped }
        XCTAssertTrue(fixture.bridge.isServingForTesting)
        try await waitUntil { !fixture.bridge.isServingForTesting }
        XCTAssertEqual(fixture.probe.backgroundActivities, 0)
    }

    /// While Pichi is suspended, its clients would wait for nothing. So they lose the connection just before, and a stop
    /// link brings Pichi and its server back, on the same port.
    func testClientsLearnThatPichiSleepsAndAStopLinkBringsItBack() async throws {
        let port = try await Self.unusedPort()
        let fixture = try Fixture(ports: [port], grace: .seconds(30))
        fixture.bridge.setSceneActive(true)
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        fixture.recorder.say("Первая фраза")
        try await waitUntil { fixture.bridge.servingPort == port }
        fixture.bridge.setSceneActive(false)
        fixture.recorder.stopsAt = .stopping
        try await fixture.recorder.stop()

        var events = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/sessions/\(id.uuidString)/events")))
        events.setValue("Bearer \(fixture.key)", forHTTPHeaderField: "Authorization")
        let (bytes, _) = try await URLSession.shared.bytes(for: events)
        var lines: [String] = []
        let reading = Task { @MainActor in
            do { for try await line in bytes.lines { lines.append(line) } } catch {}
        }
        try await waitUntil { lines.contains { $0.contains("Первая фраза") } }
        fixture.probe.timeRunsOut()
        await reading.value
        XCTAssertFalse(lines.contains("event: stopped"), "the text has not ended")
        let refused = Date()
        do {
            _ = try await URLSession(configuration: .ephemeral).data(for: events)
            XCTFail("nobody listens any more")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(refused), 30, "said at once, not after a timeout")
        }
        let stop = try fixture.link("stop", "session_id=\(id.uuidString)")
        func answerToStop() async throws -> [String: String] {
            fixture.bridge.handle(stop)
            await fixture.bridge.waitForLinks()
            return try fixture.probe.lastAnswer()
        }
        var answer = try await answerToStop()
        XCTAssertEqual(answer["status"], "stopping")
        XCTAssertEqual(answer["port"], String(port))

        // It sleeps again while it makes the final text. What it still does before that opens nothing.
        fixture.recorder.process(id)
        XCTAssertTrue(fixture.bridge.isServingForTesting)
        fixture.probe.timeRunsOut()
        fixture.recorder.state = .processing(id, .finalizing)
        XCTAssertFalse(fixture.bridge.isServingForTesting)
        answer = try await answerToStop()
        XCTAssertEqual(answer["status"], "stopping")
        XCTAssertEqual(answer["port"], String(port))
        fixture.recorder.complete(id)
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        try await waitUntil { log.state.isEnded }
        XCTAssertTrue(log.isComplete)

        // Its end is still there for a client that did not come before Pichi slept once more.
        fixture.probe.timeRunsOut()
        XCTAssertFalse(fixture.bridge.isServingForTesting)
        answer = try await answerToStop()
        XCTAssertEqual(answer["status"], "stopped")
        XCTAssertEqual(answer["port"], String(port))

        // A recording that begins without a link: iOS does not suspend an app that records.
        fixture.probe.timeRunsOut()
        XCTAssertFalse(fixture.bridge.isServingForTesting)
        _ = try await fixture.startRecording()
        fixture.probe.timeRunsOut()
        XCTAssertTrue(fixture.bridge.isServingForTesting)
        try await fixture.recorder.stop()
        XCTAssertTrue(fixture.bridge.isServingForTesting, "and its own last words have the whole time")
    }

    /// The final text could not be made: the recording itself has ended as usual, with the words heard so far.
    func testAFailedFinalTextEndsTheRecordingWithTheWordsHeardSoFar() async throws {
        let fixture = try Fixture()
        fixture.recorder.stopsAt = .stopping
        let id = try await fixture.startRecording()
        fixture.recorder.say("Первая фраза", partial: "и ещё пара слов")
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        try await fixture.recorder.stop()
        fixture.recorder.state = .processing(id, .transcribing)
        fixture.recorder.state = .failed(id, .init(id: UUID(), occurredAt: Date(), domain: .processing, code: "synthetic",
                                                   message: "Synthetic", recoverable: true))
        try await waitUntil { log.state.isEnded }
        XCTAssertEqual(log.state, .stopped)
        XCTAssertFalse(log.isComplete)
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }, ["Первая фраза", "и ещё пара слов"])
    }

    /// The microphone was lost in the middle of a visit. Pichi finishes the text from the saved sound by itself,
    /// and the app that reads along gets all of it before it is told that the recording has broken off.
    func testARecordingThatBreaksOffIsReadToItsEnd() async throws {
        let fixture = try Fixture()
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        fixture.recorder.say("Первая фраза", partial: "и ещё")
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id)), finished = Gate()
        fixture.recorder.afterBreakingOff = { id in
            await finished.wait()
            fixture.recorder.state = .processing(id, .transcribing)
            fixture.recorder.saved[id] = Self.recording(["Первая фраза", "и ещё пара слов"])
            fixture.recorder.state = .completed(id)
        }
        // Capture breaks off, and says so again once its file is closed.
        fixture.recorder.state = .interrupted(id)
        fixture.recorder.state = .interrupted(id)
        XCTAssertEqual(log.state, .stopping, "its last words are still written down")
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }, ["Первая фраза"])
        XCTAssertEqual(log.partial?.text, "и ещё")
        XCTAssertGreaterThan(fixture.probe.backgroundActivities, 0, "iOS is asked for the time")
        XCTAssertTrue(fixture.bridge.isServingForTesting)

        // The app ends its visit meanwhile, with or without the id of the recording.
        for items in ["", "session_id=\(id.uuidString)"] {
            fixture.bridge.handle(try fixture.link("stop", items))
            await fixture.bridge.waitForLinks()
            XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping", items)
            XCTAssertEqual(try fixture.probe.lastAnswer()["session_id"], id.uuidString, items)
        }
        XCTAssertEqual(fixture.recorder.stops, 0)

        finished.open()
        try await waitUntil { log.state.isEnded }
        let end = try json(try XCTUnwrap(log.events.last).payload)
        XCTAssertEqual(end["state"] as? String, "interrupted")
        XCTAssertEqual(end["complete"] as? Bool, true)
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }.filter { $0 != "" },
                       ["Первая фраза", "и ещё пара слов"])
        XCTAssertEqual(log.events.filter { $0.kind == .stopped }.count, 1)
    }

    // MARK: Reading a recording after its end

    /// The person has stopped the recording in Pichi, and the app's stop link comes while the text is still made.
    func testAStopLinkFindsTheRecordingWhoseTextIsStillMade() async throws {
        let fixture = try Fixture(ports: [try await Self.unusedPort()], grace: .seconds(1))
        let other = try fixture.connect("otherapp")
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        fixture.recorder.say("Первая фраза")
        fixture.recorder.stopsAt = .processing
        try await fixture.recorder.stop()
        try await waitUntil { fixture.bridge.servingPort != nil }
        fixture.bridge.handle(try fixture.link("stop"))
        await fixture.bridge.waitForLinks()
        let answer = try fixture.probe.lastAnswer()
        XCTAssertEqual(answer["status"], "stopping")
        XCTAssertEqual(answer["session_id"], id.uuidString)
        XCTAssertEqual(answer["port"], fixture.bridge.servingPort.map(String.init))
        XCTAssertEqual(fixture.recorder.stops, 1, "it is stopped only once")
        XCTAssertEqual(answer["session_token"], started["session_token"], "it reads on with the same key")
        // It stays this app's also after its text has been forgotten.
        XCTAssertEqual(fixture.store.grants.first { $0.returnScheme == "myapp" }?.recordings, [id])
        fixture.recorder.complete(id)
        try await waitUntil { fixture.bridge.sessions.logs.isEmpty }
        fixture.bridge.handle(try fixture.link("stop", "session_id=\(id.uuidString)"))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopped")
        XCTAssertNotNil(try fixture.probe.lastAnswer()["port"])

        // While one app reads its recording again, another one without a recording hears that there is none.
        fixture.recorder.saved[id] = Self.recording(["Первая фраза"], isFinal: false)
        try await waitUntil { fixture.bridge.sessions.logs.isEmpty }
        let gate = Gate()
        fixture.recorder.whileFinishing = { await gate.wait() }
        fixture.bridge.handle(try fixture.link("stop", "session_id=\(id.uuidString)"))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping")
        fixture.bridge.handle(try XCTUnwrap(URL(string: "pichivoice://v1/session/stop?token=\(other.token)&return_url=otherapp://back")))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer(scheme: "otherapp")["reason"], "not_recording")
        gate.open()
        try await waitUntil { fixture.bridge.sessions.logs.allSatisfy(\.state.isEnded) }
    }

    /// The app slept through the end, or its connection broke. The same stop link gives it the recording
    /// again, as Pichi has it by now, and nobody else.
    func testAnAppThatMissedTheEndReadsItsRecordingAgain() async throws {
        let fixture = try Fixture(ports: [try await Self.unusedPort()])
        let other = try fixture.connect("otherapp")
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        fixture.recorder.say("Первая фраза")
        let stop = try fixture.link("stop", "session_id=\(id.uuidString)")
        func answer() async throws -> [String: String] {
            fixture.bridge.handle(stop)
            await fixture.bridge.waitForLinks()
            return try fixture.probe.lastAnswer()
        }
        func read(_ token: String?, after seq: String = "0") async -> MobileLocalAPI.Response {
            await fixture.router.route(request("/v1/sessions/\(id.uuidString)/transcript?after=\(seq)", token: token))
        }
        var reply = try await answer()
        XCTAssertEqual(reply["status"], "stopped")
        XCTAssertEqual(reply["port"], started["port"])
        XCTAssertEqual(reply["session_token"], started["session_token"])
        let first = try json(await read(reply["session_token"]).body)
        let seen = try XCTUnwrap(first["next_after"] as? Int)
        try await waitUntil { !fixture.bridge.isServingForTesting }
        XCTAssertTrue(fixture.bridge.sessions.logs.isEmpty)

        // Meanwhile the person has begun another recording, which goes on.
        fixture.recorder.saved[id] = Self.recording(["Первая фраза", "Последние слова"], externalID: "visit-1")
        let running = try await fixture.startRecording()
        reply = try await answer()
        XCTAssertEqual(reply["status"], "stopped")
        XCTAssertEqual(reply["session_id"], id.uuidString)
        XCTAssertEqual(reply["port"], started["port"])
        XCTAssertEqual(fixture.recorder.stops, 1)
        XCTAssertEqual(fixture.recorder.state, .recording(running))
        XCTAssertNotEqual(reply["session_token"], started["session_token"], "the old key went with the text")
        let old = await read(started["session_token"])
        XCTAssertEqual(old.status, 401)
        let transcript = try json(await read(reply["session_token"]).body)
        XCTAssertEqual((transcript["utterances"] as? [[String: Any]])?.map { $0["text"] as? String }, ["Первая фраза", "Последние слова"])
        XCTAssertEqual(transcript["complete"] as? Bool, true)
        XCTAssertEqual(transcript["state"] as? String, "stopped")
        XCTAssertEqual(transcript["external_id"] as? String, "visit-1")
        XCTAssertEqual(transcript["duration_s"] as? Double, 42)
        let resumed = try json(await read(reply["session_token"], after: String(seen)).body)
        XCTAssertEqual((resumed["utterances"] as? [[String: Any]])?.count, 2, "going on from the last number loses nothing")
        let foreign = await read(other.token)
        XCTAssertEqual(foreign.status, 401, "only the app it belongs to")
        try await fixture.recorder.stop()
        try await waitUntil { !fixture.bridge.isServingForTesting }
        XCTAssertEqual(fixture.recorder.finishes, 0, "a finished text is not made again")

        // Deleted in Pichi: the link is still answered, and there is nothing to read.
        fixture.recorder.saved[id] = nil
        reply = try await answer()
        XCTAssertEqual(reply["status"], "stopped")
        XCTAssertNil(reply["port"])
        XCTAssertNil(reply["session_token"])
    }

    /// The app has said that it has everything: from then on neither its key nor a stop link opens the text.
    func testNothingBringsARecordingBackOnceItsAppHasAllOfIt() async throws {
        let fixture = try Fixture(ports: [try await Self.unusedPort()], grace: .seconds(30))
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        fixture.recorder.say("Первая фраза")
        fixture.recorder.stopsAt = .processing
        fixture.bridge.handle(try fixture.link("stop", "session_id=\(id.uuidString)"))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping")
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        var response = await fixture.received(Int(log.lastSeq))
        XCTAssertEqual(response.status, 409, "the last words are still written down")
        XCTAssertEqual(fixture.store.grants.first?.recordings, [id])

        fixture.recorder.saved[id] = Self.recording(["Первая фраза", "Последние слова"], externalID: "visit-1")
        fixture.recorder.complete(id)
        try await waitUntil { log.state.isEnded }
        response = await fixture.received(Int(log.lastSeq))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(fixture.store.grants.first?.recordings, [])
        for path in ["/v1/status", "/v1/sessions/\(id.uuidString)/transcript", "/v1/sessions/current/events"] {
            response = await fixture.router.route(request(path, token: fixture.key))
            XCTAssertEqual(response.status, 401, path)
        }
        fixture.bridge.handle(try fixture.link("stop", "session_id=\(id.uuidString)"))
        await fixture.bridge.waitForLinks()
        let late = try fixture.probe.lastAnswer()
        XCTAssertEqual(late["status"], "stopped")
        XCTAssertNil(late["port"])
        XCTAssertNil(late["session_token"])
        XCTAssertTrue(fixture.bridge.sessions.logs.isEmpty)
    }

    /// The person presses stop just as the end arrives: the app confirms while Pichi still reads the recording for the link.
    func testAStopLinkOnItsWayDoesNotReopenAConfirmedRecording() async throws {
        let fixture = try Fixture(ports: [try await Self.unusedPort()], grace: .seconds(30))
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        fixture.recorder.say("Первая фраза")
        try await fixture.recorder.stop()
        fixture.recorder.saved[id] = Self.recording(["Первая фраза"], externalID: "visit-1")
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        try await waitUntil { log.state.isEnded && log.isComplete }
        var confirmed = 0
        fixture.recorder.whileReading = { confirmed = await fixture.received(Int(log.lastSeq)).status }
        fixture.bridge.handle(try fixture.link("stop", "session_id=\(id.uuidString)"))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(confirmed, 200)
        let answer = try fixture.probe.lastAnswer()
        XCTAssertEqual(answer["status"], "stopped")
        XCTAssertNil(answer["port"])
        XCTAssertNil(answer["session_token"])
        XCTAssertTrue(fixture.bridge.sessions.logs.isEmpty)
    }

    /// Pichi was closed before the text was finished. The link makes it finish, and tells honestly when it could not.
    func testARecordingThatWasCutOffIsFinishedForTheAppThatAsks() async throws {
        let fixture = try Fixture(ports: [try await Self.unusedPort()])
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        fixture.recorder.stopsAt = .stopping
        try await fixture.recorder.stop()
        let cutOff = try XCTUnwrap(fixture.bridge.sessions.log(id))
        fixture.recorder.state = .interrupted(id)
        try await waitUntil { fixture.bridge.sessions.logs.isEmpty }
        XCTAssertEqual(cutOff.state, .interrupted)
        fixture.recorder.saved[id] = Self.recording(["Первая фраза"], isFinal: false)
        let stop = try fixture.link("stop", "session_id=\(id.uuidString)")

        // Another transcription runs just now: the app gets the words so far and may ask again.
        fixture.bridge.handle(stop)
        await fixture.bridge.waitForLinks()
        // Held here: the bridge forgets an ended recording soon, and a loaded computer can miss that moment.
        let unfinished = try XCTUnwrap(fixture.bridge.sessions.log(id))
        try await waitUntil { unfinished.state.isEnded }
        XCTAssertEqual(unfinished.state, .stopped)
        XCTAssertFalse(unfinished.isComplete)

        let gate = Gate()
        fixture.recorder.finished = Self.recording(["Первая фраза", "Последние слова"])
        fixture.recorder.whileFinishing = {
            fixture.recorder.state = .processing(id, .transcribing)
            await gate.wait()
            fixture.recorder.state = .completed(id)
        }
        fixture.bridge.handle(stop)
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopping")
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        try await waitUntil { fixture.recorder.finishes == 2 }
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }, ["Первая фраза"])
        XCTAssertFalse(log.isComplete)
        XCTAssertGreaterThan(fixture.probe.backgroundActivities, 0)
        gate.open()
        try await waitUntil { log.state.isEnded }
        XCTAssertTrue(log.isComplete)
        XCTAssertEqual(try log.utterancePayloads(after: 0).map { try json($0)["text"] as? String }.filter { $0 != "" }, ["Первая фраза", "Последние слова"])
        XCTAssertEqual(log.events.filter { $0.kind == .stopped }.count, 1)
    }

    /// Each recording belongs to one app, the last fifty of them, and nothing brings removed access back.
    func testARecordingBelongsToTheAppThatBeganIt() async throws {
        let fixture = try Fixture()
        let other = try fixture.connect("otherapp")
        func recordings(_ scheme: String) -> [UUID]? { fixture.store.grants.first { $0.returnScheme == scheme }?.recordings }
        var earlier = try XCTUnwrap(fixture.store.grants.first { $0.returnScheme == "myapp" })
        let old = (0..<50).map { _ in UUID() }
        earlier.recordings = old
        try fixture.store.save(earlier)
        let started = try await fixture.start("external_id=visit-1")
        let id = try XCTUnwrap(started["session_id"].flatMap(UUID.init(uuidString:)))
        XCTAssertEqual(recordings("myapp"), Array(old.dropFirst()) + [id])

        // Another app may stop it, but the recording stays with the app that began it.
        func stop(by token: String, _ id: UUID) async throws {
            fixture.bridge.handle(try XCTUnwrap(URL(string: "pichivoice://v1/session/stop?token=\(token)&session_id=\(id.uuidString)&return_url=otherapp://back")))
            await fixture.bridge.waitForLinks()
            XCTAssertEqual(try fixture.probe.lastAnswer(scheme: "otherapp")["status"], "stopped")
        }
        try await stop(by: other.token, id)
        XCTAssertNil(recordings("otherapp"))
        // One that the person began belongs to nobody, also when an app stopped it.
        let manual = try await fixture.startRecording()
        try await stop(by: other.token, manual)
        XCTAssertNil(recordings("otherapp"))
        let answer = try fixture.probe.lastAnswer(scheme: "otherapp")
        XCTAssertNil(answer["port"])
        XCTAssertNil(answer["session_token"])

        fixture.recorder.whilePreparing = { fixture.bridge.revoke(other.grant) }
        _ = try await fixture.startRecording()
        XCTAssertNil(fixture.store.grants.first { $0.returnScheme == "otherapp" })
        fixture.recorder.whilePreparing = { fixture.bridge.revoke(earlier) }
        try await fixture.recorder.stop()
        _ = try await fixture.start("external_id=visit-2")
        XCTAssertTrue(fixture.store.grants.isEmpty, "the person has just removed this access")
    }

    /// Restricted mode promises that transcripts open only with the administrator password.
    func testRestrictedModeClosesTheAPIForConnectedApps() async throws {
        let fixture = try Fixture()
        fixture.probe.refusalReason = "restricted_mode"
        let id = try await fixture.startRecording()
        fixture.recorder.say("Первая фраза")
        XCTAssertTrue(fixture.bridge.sessions.logs.isEmpty, "nothing is kept for other apps")
        XCTAssertFalse(fixture.bridge.isServingForTesting)
        for command in ["start?external_id=a", "stop?session_id=\(id.uuidString)"] {
            fixture.bridge.handle(try XCTUnwrap(URL(string: "pichivoice://v1/session/\(command)&token=\(fixture.token)&return_url=\(returnURL)")))
            await fixture.bridge.waitForLinks()
            XCTAssertEqual(try fixture.probe.lastAnswer()["reason"], "restricted_mode", command)
        }
        XCTAssertEqual(fixture.recorder.stops, 0, "another app cannot end the recording")
        XCTAssertEqual(fixture.bridge.grants.count, 1, "the access itself stays")
        try await fixture.recorder.stop()
    }

    /// Switched off during a recording, Restricted mode still keeps what was said under it.
    func testARecordingBegunInRestrictedModeStaysClosedButCanBeStopped() async throws {
        let fixture = try Fixture()
        fixture.probe.refusalReason = "restricted_mode"
        let id = try await fixture.startRecording()
        fixture.recorder.say("Сказано в режиме киоска")
        fixture.probe.refusalReason = nil
        fixture.recorder.state = .recordingDegraded(id)
        fixture.recorder.say("Сказано позже")
        XCTAssertTrue(fixture.bridge.sessions.logs.isEmpty)
        let transcript = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/transcript", token: fixture.key))
        XCTAssertEqual(transcript.status, 401)

        let stop = try XCTUnwrap(URL(string: "pichivoice://v1/session/stop?session_id=\(id.uuidString)&token=\(fixture.token)&return_url=\(returnURL)"))
        for attempt in ["first", "repeated"] {
            fixture.bridge.handle(stop)
            await fixture.bridge.waitForLinks()
            XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "stopped", attempt)
        }
        XCTAssertEqual(fixture.recorder.stops, 1)

        XCTAssertNil(fixture.store.grants.first?.recordings, "it cannot be read later either")

        // The next recording is an ordinary one again.
        let next = try await fixture.startRecording()
        fixture.recorder.say("Обычная запись")
        XCTAssertEqual(fixture.bridge.sessions.logs.map(\.id), [next])
        try await fixture.recorder.stop()
    }

    /// Clients know the port only from the start answer, so the server returns to the same one.
    func testTheServerKeepsItsPortWhenAnotherAppIsDisconnected() async throws {
        let holder = try await Self.heldPort()
        defer { holder.listener.cancel() }
        let second = try await Self.unusedPort()
        XCTAssertNotEqual(holder.port, second)
        let fixture = try Fixture(ports: [holder.port, second])
        let other = try fixture.connect("otherapp")

        // Keep the first port busy until the caller has actually received the second one.
        XCTAssertTrue(fixture.bridge.handle(try fixture.link("start", "external_id=visit-1")))
        try await waitUntil(timeout: .seconds(5)) { !fixture.probe.opened.isEmpty }
        guard !fixture.probe.opened.isEmpty else {
            try await fixture.bridge.prepareForPrivateProfileTransition()
            return
        }
        let answer = try fixture.probe.lastAnswer()
        let announced = try XCTUnwrap(answer["port"].flatMap { UInt16($0) })
        guard announced == second else { return XCTFail("Start returned \(announced), expected \(second)") }
        try await waitUntil(timeout: .seconds(5)) { fixture.bridge.servingPort == second }
        guard fixture.bridge.servingPort == second else { return }

        await Self.releasePort(holder.listener)
        fixture.bridge.revoke(other.grant)
        XCTAssertNil(fixture.bridge.servingPort, "revoking access clears the advertised port immediately")
        try await waitUntil(timeout: .seconds(5)) { fixture.bridge.servingPort != nil }
        XCTAssertEqual(fixture.bridge.servingPort, announced, "the first port is free, but the caller only knows the second")
        XCTAssertEqual(fixture.bridge.grants.map(\.returnScheme), ["myapp"])
        try await fixture.recorder.stop()
    }

    func testRecordingsAreNotKeptWithoutAConnectedApp() async throws {
        let fixture = try Fixture(grant: false)
        _ = try await fixture.startRecording()
        fixture.recorder.say("Обычная запись")
        XCTAssertTrue(fixture.bridge.sessions.logs.isEmpty)
        XCTAssertFalse(fixture.bridge.isServingForTesting)
    }

    /// After an ordinary launch the saved profile opens later than the bridge begins, and for a guest the
    /// profile service reports nothing. A recording started with the Record button must be readable all the same.
    func testConnectedAppsAreKnownOnceTheSavedProfileHasOpened() async throws {
        let fixture = try Fixture(profile: nil)
        let profiles = PrivateProfileService(), restored = CurrentValueSubject<Bool, Never>(false)
        fixture.bridge.observe(profiles, restored: restored)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(fixture.bridge.grants, [], "nothing of a profile that is still closed")
        fixture.probe.profileID = "guest"
        restored.send(true)
        try await waitUntil { fixture.bridge.grants.map(\.returnScheme) == ["myapp"] }
        let id = try await fixture.startRecording()
        fixture.recorder.say("Запись кнопкой")
        XCTAssertTrue(fixture.bridge.isServingForTesting)
        let answer = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/transcript", token: fixture.key))
        XCTAssertEqual(answer.status, 200)
        XCTAssertTrue(String(decoding: answer.body, as: UTF8.self).contains("Запись кнопкой"))
        try await fixture.recorder.stop()
    }

    func testAProfileChangeEndsStreamsAndForgetsTheRecording() async throws {
        let fixture = try Fixture()
        let id = try await fixture.startRecording()
        fixture.recorder.say("Первая фраза")
        let response = await fixture.router.route(request("/v1/sessions/\(id.uuidString)/events", token: fixture.key))
        var iterator = try XCTUnwrap(response.stream).makeAsyncIterator()
        _ = try await chunk(&iterator)
        _ = try await chunk(&iterator)
        try await fixture.bridge.prepareForPrivateProfileTransition()
        let end = await iterator.next()
        XCTAssertNil(end)
        XCTAssertTrue(fixture.bridge.sessions.logs.isEmpty)
        XCTAssertFalse(fixture.bridge.isServingForTesting)
    }

    /// Links wait for each other, so an alert that is taken down unanswered must count as «no».
    func testAConsentAlertTakenDownWithoutAnAnswerIsRefused() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let request = MobileLocalAPIBridge.ConsentRequest(returnScheme: "myapp")
        let answer = Task { @MainActor in await MobileLocalAPIConsentAlert.ask(request, over: presenter) }
        try await waitUntil { presenter.presentedViewController is UIAlertController }
        let alert = try XCTUnwrap(presenter.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, MobileLocalAPIConsentAlert.title(request))
        XCTAssertEqual(alert.message, MobileLocalAPIConsentAlert.message(request))
        for text in [alert.title, alert.message] { XCTAssertTrue(text?.contains("myapp") == true, "the question names the caller's scheme") }
        XCTAssertEqual(alert.actions.map(\.style), [.cancel, .default])
        presenter.dismiss(animated: false)
        let allowed = await answer.value
        XCTAssertFalse(allowed)
    }

    /// A real NWListener on 127.0.0.1, read with URLSession: it runs only with a recording and
    /// serves JSON and an event stream whose next event arrives while the response is open.
    func testLoopbackServerServesJSONAndUnbufferedEvents() async throws {
        let port = try await Self.unusedPort()
        let fixture = try Fixture(ports: [port], heartbeat: .seconds(30))
        fixture.bridge.setSceneActive(true)
        XCTAssertFalse(fixture.bridge.isServingForTesting, "an open app without a recording serves nothing")
        let id = try await fixture.startRecording()
        try await waitUntil(timeout: .seconds(5)) { fixture.bridge.servingPort == port }
        fixture.recorder.say("Первая фраза")

        var status = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/status")))
        status.setValue("Bearer \(fixture.key)", forHTTPHeaderField: "Authorization")
        let (body, response) = try await URLSession.shared.data(for: status)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(try json(body)["active_session_id"] as? String, id.uuidString)

        var events = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/sessions/\(id.uuidString)/events")))
        events.setValue("Bearer \(fixture.key)", forHTTPHeaderField: "Authorization")
        events.timeoutInterval = 10
        let (bytes, eventsResponse) = try await URLSession.shared.bytes(for: events)
        XCTAssertEqual((eventsResponse as? HTTPURLResponse)?.statusCode, 200)
        var lines = bytes.lines.makeAsyncIterator()
        func nextText() async throws -> String {
            while let line = try await lines.next() {
                guard line.hasPrefix("data: ") else { continue }
                if let text = try json(Data(line.dropFirst(6).utf8))["text"] as? String { return text }
            }
            throw URLError(.networkConnectionLost)
        }
        let first = try await nextText()
        XCTAssertEqual(first, "Первая фраза")
        let said = ContinuousClock.now
        fixture.recorder.say("Вторая фраза")
        let second = try await nextText()
        XCTAssertEqual(second, "Вторая фраза")
        XCTAssertLessThan(ContinuousClock.now - said, .seconds(2), "events are not held back by response buffering")

        // Disconnecting the app ends its open stream at once.
        fixture.bridge.revoke(try XCTUnwrap(fixture.bridge.grants.first))
        do {
            while let line = try await lines.next() { XCTAssertFalse(line.hasPrefix("data: "), line) }
        } catch { XCTAssertTrue(error is URLError) }
        try await waitUntil { !fixture.bridge.isServingForTesting }
        XCTAssertTrue(fixture.bridge.sessions.logs.isEmpty)
        XCTAssertNil(fixture.bridge.servingPort)
        try await fixture.recorder.stop()
    }

    func testAClientThatStopsReadingEndsItsStream() async throws {
        let fixture = try Fixture()
        let id = try await fixture.startRecording()
        let server = MobileLocalAPIServer(router: fixture.router)
        let handler = Self.connection(fixture.router)
        var receive: MobileLocalAPIConnection.ReceiveCompletion?
        var sends = 0, cancelled = 0
        handler.receiveForTesting = { receive = $0 }
        handler.sendForTesting = { _, completion in
            sends += 1
            completion(sends > 2 ? .posix(.EPIPE) : nil)
        }
        handler.cancelForTesting = { cancelled += 1 }
        server.keepForTesting(handler)
        handler.startForTesting()
        let head = "GET /v1/sessions/\(id.uuidString)/events HTTP/1.1\r\nHost: 127.0.0.1:47733\r\nAuthorization: Bearer \(fixture.key)\r\n\r\n"
        try XCTUnwrap(receive)(Data(head.utf8), false, nil)
        try await waitUntil { cancelled == 1 && server.connectionCountForTesting == 0 }
        XCTAssertEqual(sends, 3, "headers, preamble, then the first event that could not be sent")
    }

    // MARK: Keep-alive

    /// With a port of its own: without one the mode stays off.
    private func keepAliveFixture(_ second: Duration, grant: Bool = true) async throws -> Fixture {
        try Fixture(grant: grant, ports: [try await Self.unusedPort()], keepAliveSecond: second)
    }

    /// The app asks for a period in its start link; when it passes without a sign, Pichi ends the
    /// recording as a stop link would and stores why.
    func testARecordingEndsWhenItsAppGoesSilent() async throws {
        let fixture = try await keepAliveFixture(.milliseconds(10))
        let began = ContinuousClock.now
        let reply = try await fixture.start("external_id=visit-1&keepalive_s=30")
        XCTAssertEqual(reply["status"], "recording")
        XCTAssertEqual(reply["keepalive_s"], "30", "the app learns that this Pichi knows the mode")
        let id = try XCTUnwrap(fixture.recorder.activeSessionID)
        let log = try XCTUnwrap(fixture.bridge.sessions.log(id))
        // Reading is not a sign, however often it happens.
        while fixture.recorder.stops == 0, ContinuousClock.now - began < .seconds(3) {
            _ = await fixture.router.route(request("/v1/sessions/current/transcript", token: fixture.key))
            _ = await fixture.router.route(request("/v1/status", token: fixture.key))
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(fixture.recorder.stops, 1)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - began, .milliseconds(300))
        XCTAssertEqual(fixture.recorder.expiredKeepAliveSeconds, 30)
        try await waitUntil { log.state.isEnded }
        XCTAssertEqual(log.state, .stopped)
        XCTAssertEqual(log.events.last?.kind, .stopped)
        let late = await fixture.keepAlive(id.uuidString)
        XCTAssertTrue([401, 404].contains(late.status), "a sign does not bring an ended recording back")
        try await waitUntil { fixture.probe.backgroundActivities == 0 }
        XCTAssertEqual(fixture.recorder.stops, 1)
    }

    func testEverySignStartsTheCountdownOver() async throws {
        let fixture = try await keepAliveFixture(.milliseconds(25))
        _ = try await fixture.start("keepalive_s=40")
        let id = try XCTUnwrap(fixture.recorder.activeSessionID)
        for round in 0..<8 {
            try await Task.sleep(for: .milliseconds(150))
            let response = await fixture.keepAlive(round.isMultiple(of: 2) ? id.uuidString : "current")
            XCTAssertEqual(response.status, 200)
            let body = try json(response.body)
            XCTAssertEqual(Set(body.keys), ["session_id", "state", "keepalive_s"])
            XCTAssertEqual(body["session_id"] as? String, id.uuidString)
            XCTAssertEqual(body["state"] as? String, "recording")
            XCTAssertEqual(body["keepalive_s"] as? Int, 40)
        }
        XCTAssertEqual(fixture.recorder.stops, 0, "more than the period has passed")
        try await waitUntil { fixture.recorder.stops == 1 }
        XCTAssertEqual(fixture.recorder.expiredKeepAliveSeconds, 40)
    }

    /// Without the parameter a recording waits for a stop, and a stop by hand has no such reason.
    func testTheModeIsOffUnlessTheStartLinkAsksForIt() async throws {
        let fixture = try await keepAliveFixture(.milliseconds(1))
        let reply = try await fixture.start("external_id=visit-1")
        XCTAssertNotNil(reply["port"])
        XCTAssertNil(reply["keepalive_s"])
        var response = await fixture.keepAlive()
        XCTAssertEqual(response.status, 409)
        XCTAssertEqual(try json(response.body)["code"] as? String, "keepalive_off")
        XCTAssertTrue(String(decoding: response.head, as: UTF8.self).hasPrefix("HTTP/1.1 409 Conflict\r\n"))
        response = await fixture.router.route(request("/v1/sessions/current/keepalive", token: fixture.key))
        XCTAssertEqual(response.status, 405, "reading the address is no sign")
        response = await fixture.router.route(request("/v1/sessions/\(UUID().uuidString)/keepalive", method: "POST", token: fixture.key))
        XCTAssertEqual(response.status, 404)
        response = await fixture.router.route(request("/v1/sessions/current/keepalive", method: "POST", token: nil))
        XCTAssertEqual(response.status, 401)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fixture.recorder.stops, 0)

        // The app asks for it later by repeating its own start link.
        let repeated = try await fixture.start("external_id=visit-1&keepalive_s=3600")
        XCTAssertEqual(repeated["keepalive_s"], "3600")
        response = await fixture.keepAlive()
        XCTAssertEqual(response.status, 200)
        fixture.bridge.handle(try fixture.link("stop"))
        await fixture.bridge.waitForLinks()
        XCTAssertEqual(fixture.recorder.stops, 1)
        XCTAssertNil(fixture.recorder.expiredKeepAliveSeconds)
    }

    /// The same start link again is a sign too. It can change the period; without one the mode stays.
    func testRepeatingTheStartLinkIsASignAndCanChangeThePeriod() async throws {
        let fixture = try await keepAliveFixture(.milliseconds(25))
        _ = try await fixture.start("external_id=visit-1&keepalive_s=40")
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(300))
            let reply = try await fixture.start("external_id=visit-1")
            XCTAssertEqual(reply["keepalive_s"], "40")
        }
        XCTAssertEqual(fixture.recorder.stops, 0)
        let reply = try await fixture.start("external_id=visit-1&keepalive_s=20")
        XCTAssertEqual(reply["keepalive_s"], "20")
        XCTAssertEqual(fixture.recorder.started.count, 1)
        try await waitUntil { fixture.recorder.stops == 1 }
        XCTAssertEqual(fixture.recorder.expiredKeepAliveSeconds, 20)
    }

    /// The mode belongs to the app that started the recording.
    func testOnlyTheAppThatBeganARecordingKeepsItAlive() async throws {
        let fixture = try await keepAliveFixture(.milliseconds(25))
        let other = try fixture.connect("otherapp")
        _ = try await fixture.start("external_id=visit-1&keepalive_s=60")
        func seconds() async throws -> Int? {
            let body = try json(await fixture.router.route(request("/v1/status", token: fixture.key)).body)
            XCTAssertTrue(body.keys.contains("keepalive_s"), "the key is always there")
            return body["keepalive_s"] as? Int
        }
        let own = try await seconds()
        XCTAssertEqual(own, 60)
        let began = ContinuousClock.now
        while fixture.recorder.stops == 0, ContinuousClock.now - began < .seconds(5) {
            let response = await fixture.keepAlive(token: other.token)
            XCTAssertEqual(response.status, 401)
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(fixture.recorder.stops, 1)

        // Nobody is waited for in a recording that the user began.
        fixture.recorder.stops = 0
        _ = try await fixture.startRecording()
        let response = await fixture.keepAlive()
        XCTAssertEqual(response.status, 409)
        let manual = try await seconds()
        XCTAssertNil(manual)
        try await fixture.recorder.stop()
    }

    /// The user took the access away, even before the recording ran, or private data was hidden:
    /// Pichi promises to keep recording.
    func testARecordingGoesOnWhenItsAppIsNoLongerLetIn() async throws {
        for step in ["disconnected", "disconnected while preparing", "hidden"] {
            let fixture = try await keepAliveFixture(.milliseconds(25))
            // Another app stays connected, so the server comes back and the countdown could run.
            _ = try fixture.connect("otherapp")
            let app = try XCTUnwrap(fixture.bridge.grants.first { $0.returnScheme == "myapp" })
            if step == "disconnected while preparing" {
                fixture.recorder.whilePreparing = { fixture.bridge.revoke(app) }
            }
            let reply = try await fixture.start("keepalive_s=20")
            XCTAssertNotNil(reply["port"], step)
            XCTAssertEqual(reply["keepalive_s"], step == "disconnected while preparing" ? nil : "20", step)
            let id = try XCTUnwrap(fixture.recorder.activeSessionID)
            if step == "disconnected" { fixture.bridge.revoke(app) }
            if step == "hidden" {
                try await fixture.bridge.prepareForPrivateProfileTransition()
                fixture.bridge.setSceneActive(true)
            }
            XCTAssertNil(fixture.bridge.keepAliveSeconds(of: id, for: app.id), step)
            if step == "disconnected" { try await waitUntil { fixture.bridge.servingPort == nil } }
            try await waitUntil { fixture.bridge.servingPort != nil }
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertEqual(fixture.recorder.stops, 0, step)
            try await fixture.recorder.stop()
        }
    }

    /// Another app was disconnected, which restarts the server: the time without it does not count.
    func testARestartingServerGivesTheAppAWholeNewPeriod() async throws {
        let fixture = try await keepAliveFixture(.milliseconds(50))
        let other = try fixture.connect("otherapp")
        _ = try await fixture.start("keepalive_s=20")
        try await waitUntil { fixture.bridge.servingPort != nil }
        try await Task.sleep(for: .milliseconds(300))
        let revoked = ContinuousClock.now
        fixture.bridge.revoke(other.grant)
        try await waitUntil { fixture.recorder.stops == 1 }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - revoked, .seconds(1), "the whole period, not the 700 ms that were left of it")
        XCTAssertEqual(fixture.recorder.expiredKeepAliveSeconds, 20)
    }

    /// Without a port the app could give no sign, so the mode is not switched on.
    func testWithoutAPortTheModeStaysOffAndTheAnswerShowsIt() async throws {
        let holder = try await Self.heldPort()
        defer { holder.listener.cancel() }
        let fixture = try Fixture(ports: [holder.port], keepAliveSecond: .milliseconds(1))
        let reply = try await fixture.start("keepalive_s=10")
        XCTAssertEqual(reply["status"], "recording")
        XCTAssertNil(reply["port"])
        XCTAssertNil(reply["keepalive_s"])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fixture.recorder.stops, 0)
        try await fixture.recorder.stop()
    }

    /// The question to the user and loading the model belong to Pichi, not to the app's period.
    func testTheCountdownBeginsOnceTheAppIsAskedBack() async throws {
        let fixture = try await keepAliveFixture(.milliseconds(10), grant: false)
        fixture.recorder.whilePreparing = { try await Task.sleep(for: .milliseconds(400)) }
        let began = ContinuousClock.now
        let reply = try await fixture.start("keepalive_s=30")
        XCTAssertEqual(reply["keepalive_s"], "30")
        try await waitUntil { fixture.recorder.stops == 1 }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - began, .milliseconds(700))
    }

    /// iOS can suspend Pichi, for example during a phone call. It heard nothing meanwhile, so the app
    /// gets the whole period again, however close its end was. A stop that failed is tried once more.
    func testTimeInWhichPichiItselfWasSuspendedIsNotSilence() async throws {
        let start = ContinuousClock.now
        var now = start, silences: [Duration] = []
        let timer = MobileLocalAPIKeepAlive(now: { now }, sleep: { wake in
            await Task.yield()
            // Five seconds before the end of the first period iOS lets Pichi sleep for eleven.
            now = wake.advanced(by: wake == start.advanced(by: .seconds(295)) ? .seconds(11) : .zero)
        })
        timer.onSilence = { watch in
            XCTAssertEqual(watch.seconds, 300)
            silences.append(now - start)
            if silences.count == 2 { timer.end() }
        }
        timer.begin(.init(sessionID: UUID(), app: "guest/myapp", seconds: 300))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(now, start, "nobody can reach Pichi yet")
        timer.isReachable = true
        try await waitUntil { silences.count == 2 }
        XCTAssertEqual(silences, [.seconds(606), .seconds(906)])
        let ended = now
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(now, ended, "nothing runs without a recording to watch")
    }

    // MARK: Early answer

    func testTheAnswerLeavesWhileTheStartIsStillSavingTheMeeting() async throws {
        let fixture = try Fixture()
        var saving: CheckedContinuation<Void, Never>?
        fixture.recorder.afterCapture = { await withCheckedContinuation { saving = $0 } }
        fixture.bridge.handle(try fixture.link("start"))
        try await waitUntil { !fixture.probe.opened.isEmpty }
        XCTAssertEqual(try fixture.probe.lastAnswer()["status"], "recording")

        // The person is back in Pichi before the start has returned: its screen does not stay.
        fixture.bridge.setSceneActive(true)
        fixture.bridge.setSceneActive(false)
        fixture.bridge.setSceneActive(true)
        XCTAssertEqual(fixture.bridge.linkPhase, .starting)
        try XCTUnwrap(saving).resume()
        await fixture.bridge.waitForLinks()
        XCTAssertNil(fixture.bridge.linkPhase)
        XCTAssertEqual(fixture.probe.opened.count, 1, "one link, one answer")
        try await fixture.recorder.stop()
    }

    func testAFailureAfterTheAnswerSendsNoSecondAnswer() async throws {
        let fixture = try Fixture()
        fixture.recorder.afterCapture = { throw CancellationError() }
        let reply = try await fixture.start("")
        XCTAssertEqual(reply["status"], "recording")
        XCTAssertEqual(fixture.probe.opened.count, 1)
        try await fixture.recorder.stop()
    }

    // MARK: Fixture

    @MainActor
    private final class Fixture {
        let recorder = FakeRecorder()
        let store: MobileLocalAPIMemoryGrantStore
        let probe = EnvironmentProbe()
        let bridge: MobileLocalAPIBridge
        let router: MobileLocalAPIRouter
        let token: String
        /// The key of the recording that began last; before the first one it opens nothing.
        private(set) var key = MobileLocalAPI.makeToken()

        /// `grace` leaves a loaded computer time to look at a recording that has just ended.
        init(grant: Bool = true, profile: String? = "guest", ports: [UInt16] = [47_799], heartbeat: Duration = .seconds(15),
             grace: Duration = .seconds(1), keepAliveSecond: Duration = .seconds(1),
             stopAnswerLimit: Duration = .seconds(2), startWaitLimit: Duration = .seconds(2),
             linger: Duration = .seconds(30)) throws {
            probe.profileID = profile
            token = MobileLocalAPI.makeToken()
            store = MobileLocalAPIMemoryGrantStore(grant ? [MobileLocalAPI.Grant(returnScheme: "myapp",
                profileID: "guest", tokenSHA256: MobileLocalAPI.tokenDigest(token), createdAt: Date())] : [])
            bridge = MobileLocalAPIBridge(recorder: recorder, grantStore: store, environment: probe.environment,
                ports: ports, heartbeat: heartbeat, stopAnswerLimit: stopAnswerLimit,
                startWaitLimit: startWaitLimit, endedRecordingGrace: grace,
                linkScreenLimit: .seconds(30), linkScreenLinger: linger,
                keepAliveTimer: .init(second: keepAliveSecond, sleep: { try? await Task.sleep(until: $0, clock: .continuous) }))
            router = MobileLocalAPIRouter(host: bridge, heartbeat: heartbeat)
            bridge.setSceneActive(false)
        }

        /// As the Record button does, without a caller; the connected app reads it as one it began, unless `isRead` is false.
        func startRecording(isRead: Bool = true) async throws -> UUID {
            let id = try await recorder.start(.init())
            if isRead, let app = bridge.grants.first, let key = bridge.sessions.log(id)?.openAccess(to: app.id) { self.key = key }
            return id
        }

        func link(_ command: String, _ items: String = "") throws -> URL {
            try XCTUnwrap(URL(string: "pichivoice://v1/session/\(command)?token=\(token)&return_url=myapp://pichi/callback&\(items)"))
        }

        /// Opens the app's start link and returns Pichi's answer.
        func start(_ items: String) async throws -> [String: String] {
            bridge.handle(try link("start", items))
            await bridge.waitForLinks()
            let answer = try probe.lastAnswer()
            if let key = answer["session_token"] { self.key = key }
            return answer
        }

        func received(_ after: Int, key: String? = nil) async -> MobileLocalAPI.Response {
            await router.route(MobileLocalAPI.Request(method: "POST", path: "/v1/sessions/current/received", query: ["after": "\(after)"],
                                                      headers: ["authorization": "Bearer \(key ?? self.key)"]))
        }

        func keepAlive(_ id: String = "current", token: String? = nil) async -> MobileLocalAPI.Response {
            await router.route(MobileLocalAPI.Request(method: "POST", path: "/v1/sessions/\(id)/keepalive", query: [:],
                                                      headers: ["authorization": "Bearer \(token ?? self.key)"]))
        }

        /// One more app that the user allowed.
        func connect(_ scheme: String) throws -> (grant: MobileLocalAPI.Grant, token: String) {
            let token = MobileLocalAPI.makeToken()
            let grant = MobileLocalAPI.Grant(returnScheme: scheme, profileID: "guest",
                                             tokenSHA256: MobileLocalAPI.tokenDigest(token), createdAt: Date())
            try store.save(grant)
            bridge.setSceneActive(true)
            return (grant, token)
        }
    }

    @MainActor
    private final class EnvironmentProbe {
        var profileID: String? = "guest"
        var refusalReason: String?
        var microphoneIsDenied = false
        var isInFront = true
        var allow = true
        var consents: [MobileLocalAPIBridge.ConsentRequest] = []
        var opened: [URL] = []
        var backgroundActivities = 0
        var activities: [String] = []
        private var whenTimeIsUp: [UUID: @MainActor () -> Void] = [:]
        var lines: [String] = []
        var whenAsked: (@MainActor () -> Void)?

        var environment: MobileLocalAPIEnvironment {
            // Weak: a bridge's short timers may outlive the test that made it.
            MobileLocalAPIEnvironment(
                waitUntilReady: {},
                visibleProfileID: { [weak self] in self?.profileID },
                refusal: { [weak self] in self?.refusalReason },
                confirm: { [weak self] request in
                    self?.consents.append(request)
                    self?.whenAsked?()
                    return self?.allow ?? false
                },
                open: { [weak self] in self?.opened.append($0) },
                microphoneDenied: { [weak self] in self?.microphoneIsDenied ?? false },
                isInFront: { [weak self] in self?.isInFront ?? false },
                beginBackgroundActivity: { [weak self] name, timeIsUp in
                    let id = UUID()
                    self?.activities.append(name)
                    self?.whenTimeIsUp[id] = timeIsUp
                    self?.backgroundActivities += 1
                    return { [weak self] in
                        self?.whenTimeIsUp[id] = nil
                        self?.backgroundActivities -= 1
                    }
                },
                logLink: { [weak self] in self?.lines.append($0) })
        }

        /// iOS gives no more time and is about to suspend Pichi.
        func timeRunsOut() {
            for timeIsUp in Array(whenTimeIsUp.values) { timeIsUp() }
        }

        func lastAnswer(scheme: String = "myapp") throws -> [String: String] {
            let url = try XCTUnwrap(opened.last)
            XCTAssertEqual(url.scheme?.lowercased(), scheme)
            var answer: [String: String] = [:]
            for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] { answer[item.name] = item.value }
            return answer
        }
    }

    @MainActor
    private final class FakeRecorder: MobileLocalAPIRecording {
        @Published var state: MeetingCoordinatorState = .idle
        @Published var liveTranscript: MeetingLiveTranscriptSnapshot = .empty
        var statePublisher: AnyPublisher<MeetingCoordinatorState, Never> { $state.eraseToAnyPublisher() }
        var transcriptPublisher: AnyPublisher<MeetingLiveTranscriptSnapshot, Never> { $liveTranscript.eraseToAnyPublisher() }
        var activeSessionID: UUID?
        var activeSessionStartedAt: Date?
        var activeSessionExternalID: String?
        var elapsedTime: TimeInterval = 3
        /// What is left of the recording being finished can wait for the next one.
        var canMakeRoom = false
        /// Right after a recording is complete, Pichi still puts its devices back.
        var isCleaningUp = false
        var canStartNewRecording: Bool {
            switch state {
            case .stopping, .processing: return canMakeRoom
            default: return !isCleaningUp
            }
        }
        var started: [MobileLocalAPI.RecordingDetails] = []
        var stops = 0
        private(set) var expiredKeepAliveSeconds: Int?
        var startError: Error?
        var beforePreparing: (@MainActor () throws -> Void)?
        var whilePreparing: (@MainActor () async throws -> Void)?
        /// Pichi processes a recording after its capture has ended.
        enum StopPoint { case stopping, processing, completed }
        var stopsAt = StopPoint.completed
        var correction: Task<MobileWordDictionary.LiveCorrection, Never>?
        private(set) var corrections = 0
        let audioSaved = PassthroughSubject<UUID, Never>()
        var audioSavedPublisher: AnyPublisher<UUID, Never> { audioSaved.eraseToAnyPublisher() }
        var whileStopping: (@MainActor (UUID) async -> Void)?
        /// Each recording as Pichi's own list has it. The words of a draft are finished by the time it is saved.
        var saved: [UUID: MobileLocalAPISavedText] = [:]
        /// What transcribing a recording that was cut off gives; nil when it cannot be done now.
        var finished: MobileLocalAPISavedText?
        private(set) var finishes = 0
        var whileFinishing: (@MainActor () async -> Void)?
        var whileReading: (@MainActor () async -> Void)?
        /// What Pichi still does by itself with a recording that broke off.
        var afterBreakingOff: (@MainActor (UUID) async -> Void)?
        private var clock: TimeInterval = 0

        func start(_ details: MobileLocalAPI.RecordingDetails) async throws -> UUID {
            if let startError { throw startError }
            try beforePreparing?()
            started.append(details)
            let id = prepare(externalID: details.externalID)
            try await whilePreparing?()
            state = .recording(id)
            return id
        }

        /// What Pichi still does once the microphone records: it saves the meeting.
        var afterCapture: (@MainActor () async throws -> Void)?

        func start(_ details: MobileLocalAPI.RecordingDetails,
                   capturing: @escaping @MainActor @Sendable (UUID) -> Void) async throws -> UUID {
            let id = try await start(details)
            capturing(id)
            try await afterCapture?()
            return id
        }

        @discardableResult
        func prepare(externalID: String?) -> UUID {
            let id = UUID()
            activeSessionID = id
            activeSessionStartedAt = Date()
            activeSessionExternalID = externalID
            state = .preparing(id)
            liveTranscript = .empty
            return id
        }

        func liveCorrection() -> Task<MobileWordDictionary.LiveCorrection, Never>? {
            corrections += 1
            return correction
        }

        func stop() async throws { try await stop(expiredKeepAliveSeconds: nil) }

        func stop(expiredKeepAliveSeconds: Int?) async throws {
            stops += 1
            self.expiredKeepAliveSeconds = expiredKeepAliveSeconds
            guard let id = activeSessionID else { return }
            state = .stopping(id)
            await whileStopping?(id)
            switch stopsAt {
            case .stopping: break
            case .processing: process(id)
            case .completed:
                process(id)
                complete(id)
            }
        }

        /// Capture is over: the live text is cleared, and Pichi makes the final one.
        func process(_ id: UUID) {
            save(id, isFinal: false)
            liveTranscript = .empty
            state = .processing(id, .transcribing)
        }

        func complete(_ id: UUID) {
            if let text = saved[id] {
                saved[id] = .init(startedAt: text.startedAt, duration: text.duration, externalID: text.externalID,
                                  text: text.text, isFinal: true)
            }
            state = .completed(id)
        }

        private func save(_ id: UUID, isFinal: Bool) {
            var text = liveTranscript
            for (speaker, draft) in text.partials {
                text.utterances.append(MeetingLiveUtterance(id: draft.id, speaker: speaker, text: draft.text, start: draft.start, end: draft.start + 1))
            }
            text.partials = [:]
            saved[id] = .init(startedAt: activeSessionStartedAt ?? Date(), duration: elapsedTime,
                              externalID: activeSessionExternalID, text: text, isFinal: isFinal)
        }

        func savedText(of id: UUID) async -> MobileLocalAPISavedText? {
            await whileReading?()
            return saved[id]
        }

        func finishText(of id: UUID) async throws {
            finishes += 1
            await whileFinishing?()
            guard let finished else { throw MeetingCoordinatorError.activityInProgress }
            saved[id] = finished
        }

        func joinInterrupted(_ id: UUID) async { await afterBreakingOff?(id) }

        /// Finalizes `text` as one phrase followed by a pause and shows `partial` as the turn in progress.
        func say(_ text: String?, partial: String? = nil) {
            var snapshot = liveTranscript
            if let text {
                snapshot.utterances.append(MeetingLiveUtterance(id: UUID(), speaker: .you, text: text, start: clock, end: clock + 1))
                clock += 3
            }
            snapshot.partials[.you] = partial.map { MeetingLivePartial(id: UUID(), text: $0, start: clock) }
            snapshot.revision += 1
            liveTranscript = snapshot
        }
    }

    /// A recording in Pichi's list with one phrase for each text, three seconds apart.
    private static func recording(_ texts: [String], isFinal: Bool = true, externalID: String? = nil) -> MobileLocalAPISavedText {
        var text = MeetingLiveTranscriptSnapshot.empty
        text.utterances = texts.enumerated().map { index, words in
            MeetingLiveUtterance(id: UUID(), speaker: .you, text: words, start: Double(index) * 3, end: Double(index) * 3 + 1)
        }
        text.revision = 1
        return .init(startedAt: Date(timeIntervalSinceNow: -60), duration: 42, externalID: externalID, text: text, isFinal: isFinal)
    }

    // MARK: Helpers

    /// Answers every request with two events and a pause between them.
    @MainActor
    private final class StreamRouter: MobileLocalAPIRouting {
        private(set) var paths: [String] = []
        var pause: Duration = .zero
        /// The first half of every answer is out, the second waits.
        var holdsAnswers = false

        func route(_ request: MobileLocalAPI.Request) async -> MobileLocalAPI.Response {
            paths.append(request.path)
            let pause = pause
            let stream = AsyncStream<Data> { continuation in
                Task {
                    continuation.yield(Data("data: one\n\n".utf8))
                    if pause > .zero { try? await Task.sleep(for: pause) }
                    while self.holdsAnswers { try? await Task.sleep(for: .milliseconds(10)) }
                    continuation.yield(Data("data: two\n\n".utf8))
                    continuation.finish()
                }
            }
            return MobileLocalAPI.Response(status: 200, headers: ["Content-Type": "text/event-stream"], stream: stream)
        }
    }

    /// A connection whose bytes the test supplies.
    private static func connection(_ router: any MobileLocalAPIRouting,
                                   limits: MobileLocalAPI.Limits = MobileLocalAPI.limits) -> MobileLocalAPIConnection {
        MobileLocalAPIConnection(connection: NWConnection(host: "127.0.0.1", port: 9, using: .tcp),
                                 router: router, port: 47_733, limits: limits)
    }

    /// Connects and sends nothing; `closed` completes when the server ends the connection.
    private static func client(_ port: UInt16) throws -> (connection: NWConnection, closed: Task<Void, Never>) {
        let connection = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp)
        connection.start(queue: DispatchQueue(label: "local-api-idle-client"))
        return (connection, Task {
            await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16) { _, _, _, _ in continuation.resume() }
            }
        })
    }

    private static func heldPort() async throws -> (listener: NWListener, port: UInt16) {
        let listener = try NWListener(using: MobileLocalAPIServer.listenerParameters(port: .any))
        listener.newConnectionHandler = { $0.cancel() }
        let states = AsyncStream<NWListener.State> { continuation in
            listener.stateUpdateHandler = { continuation.yield($0) }
        }
        listener.start(queue: DispatchQueue(label: "local-api-held-port"))
        for await state in states {
            if case .ready = state { break }
            if case let .failed(error) = state { throw error }
        }
        return (listener, try XCTUnwrap(listener.port?.rawValue))
    }

    static func unusedPort() async throws -> UInt16 {
        let held = try await heldPort()
        await releasePort(held.listener)
        return held.port
    }

    private static func releasePort(_ listener: NWListener) async {
        let states = AsyncStream<NWListener.State> { continuation in
            listener.stateUpdateHandler = { continuation.yield($0) }
        }
        listener.cancel()
        for await state in states { if case .cancelled = state { break } }
    }

    private func request(_ target: String, method: String = "GET", token: String?,
                         headers: [String: String] = [:]) -> MobileLocalAPI.Request {
        let components = URLComponents(string: "http://127.0.0.1" + target)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        var allHeaders = headers
        if let token { allHeaders["authorization"] = "Bearer \(token)" }
        return MobileLocalAPI.Request(method: method, path: components?.path ?? target, query: query, headers: allHeaders)
    }

    private struct Frame {
        let id: UInt64?
        let event: String
        let data: [String: Any]
    }

    private func frames(_ chunk: Data) throws -> [Frame] {
        try String(decoding: chunk, as: UTF8.self).components(separatedBy: "\n\n").filter { !$0.isEmpty }.map { block in
            var id: UInt64?, event = "", data: [String: Any] = [:]
            for line in block.split(separator: "\n") {
                if line.hasPrefix("id: ") { id = UInt64(line.dropFirst(4)) }
                else if line.hasPrefix("event: ") { event = String(line.dropFirst(7)) }
                else if line.hasPrefix("data: ") { data = try json(Data(line.dropFirst(6).utf8)) }
            }
            return Frame(id: id, event: event, data: data)
        }
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func chunk(_ iterator: inout AsyncStream<Data>.Iterator, file: StaticString = #filePath,
                       line: UInt = #line) async throws -> Data {
        let next = await iterator.next()
        return try XCTUnwrap(next, "the stream ended early", file: file, line: line)
    }

    private func waitUntil(timeout: Duration = .seconds(15), file: StaticString = #filePath, line: UInt = #line,
                           _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("condition not met in time", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
