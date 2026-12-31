import Foundation
import XCTest
@testable import PichiVoiceMobile

/// The end of a recording as another app receives it: everything Pichi keeps, to the last word. The links,
/// the bridge, its routes, the recorder and the store are the app's own; the microphone and the recognizer
/// are invented. As the real one, the recognizer hands over its last words after the microphone is off.
@MainActor
final class MobileLocalAPILastWordsTests: XCTestCase {
    private static let said = "Thank you for your time."
    private static let lastWords = "And the last thing I wanted to say before the button."

    func testTheWordsSaidRightBeforeStopReachTheApp() async throws {
        for savesAudio in [true, false] {
            let visit = try await Visit(savesAudio: savesAudio)
            addTeardownBlock { await visit.fixture.cleanup() }
            // The final pass also writes a word differently, as a dictionary does.
            visit.fixture.processing.finalSegments = { session in
                session.transcriptSegments.map { segment in
                    var written = segment
                    written.text = segment.text.replacingOccurrences(of: "button", with: "Button")
                    return written
                }
            }
            let id = try await visit.start()
            let app = visit.read(id)
            try await visit.say(Self.said)
            try await visit.draft("And the last")
            // Neither waits for the recording to be finished: a draft first, and then the words themselves.
            await visit.whileStopping {
                try await visit.draft("And the last thing I wanted")
                try await self.waitUntil { app.received.draft == "And the last thing I wanted" }
                try await visit.say(Self.lastWords)
                try await self.waitUntil { app.received.text == "\(Self.said) \(Self.lastWords)" }
                XCTAssertNil(app.received.end)
                XCTAssertEqual(visit.fixture.coordinator.state, .stopping(id))
            }
            let answer = try await visit.stop(id)
            XCTAssertTrue(["stopping", "stopped"].contains(answer["status"]), "\(answer)")
            XCTAssertNotNil(answer["port"], "the text can still be read")

            let received = try await app.toTheEnd()
            let saved = try await visit.saved(id)
            XCTAssertEqual(saved.text, "\(Self.said) And the last thing I wanted to say before the Button.")
            XCTAssertEqual(received.text, saved.text, savesAudio ? "with saved sound" : "without saved sound")
            XCTAssertEqual(received.draft, "", "no draft is left beside the finished text")
            XCTAssertEqual(received.events.last, "stopped")
            XCTAssertEqual(received.end?["state"] as? String, "stopped")
            XCTAssertEqual(received.end?["complete"] as? Bool, true)
            XCTAssertEqual(received.end?["duration_s"] as? Double ?? 0, saved.duration, accuracy: 0.001)

            let transcript = try await visit.transcript(id)
            XCTAssertEqual(transcript["complete"] as? Bool, true)
            XCTAssertEqual(Received.text(transcript), saved.text, "both ways of reading give the same")
        }
    }

    /// The page after Stop: every word is there before the recording is finished, and it says so.
    func testAfterStopTheScreenHasAllWordsBeforeTheRecordingIsFinished() async throws {
        let visit = try await Visit()
        addTeardownBlock { await visit.fixture.cleanup() }
        let id = try await visit.start(), coordinator = visit.fixture.coordinator
        try await visit.say(Self.said)
        try await visit.draft("And the last")
        try await waitUntil { coordinator.liveTranscript.partials[.you]?.text == "And the last" }
        XCTAssertFalse(coordinator.liveTranscript.endsRecording)
        await visit.whileStopping {
            try await visit.draft(Self.lastWords, endsRecording: true)
            try await self.waitUntil { coordinator.liveTranscript.endsRecording }
            XCTAssertEqual(coordinator.state, .stopping(id))
            XCTAssertEqual(coordinator.liveTranscript.partials[.you]?.text, Self.lastWords)
            // The definitive words replace the draft, and all of them stay there.
            try await visit.say(Self.lastWords)
            try await visit.draft("")
            try await self.waitUntil { coordinator.liveTranscript.partials.isEmpty }
            XCTAssertTrue(coordinator.liveTranscript.endsRecording)
        }
        _ = try await visit.stop(id)
        try await waitUntil { coordinator.state == .completed(id) && coordinator.isQuiescent }
        let saved = try await visit.saved(id)
        XCTAssertEqual(saved.text, "\(Self.said) \(Self.lastWords)")

        await visit.whileStopping {}
        let next = try await visit.start("visit-2")
        XCTAssertNotEqual(next, id)
        try await visit.draft("New words")
        try await waitUntil { coordinator.liveTranscript.partials[.you]?.text == "New words" }
        XCTAssertFalse(coordinator.liveTranscript.endsRecording, "the next recording has not ended")
        _ = try await visit.stop(next)
    }

    /// Live recognition gave up under load: the words exist only after the pass over the saved sound,
    /// where every one of them is new.
    func testWordsRecognizedOnlyAfterTheRecordingReachTheApp() async throws {
        let visit = try await Visit()
        addTeardownBlock { await visit.fixture.cleanup() }
        visit.fixture.processing.finalSegments = { try Visit.words("\(Self.said) \(Self.lastWords)", in: $0) }
        let id = try await visit.start()
        let app = visit.read(id)
        try await visit.say("Thank you four")
        try await waitUntil { visit.fixture.coordinator.liveTranscript.utterances.count == 3 }
        await visit.fixture.capture.send(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil, detail: "Synthetic load"))
        try await waitUntil { visit.fixture.coordinator.activeSession?.events.contains { $0.kind == .liveTranscriptionDeferred } == true }
        _ = try await visit.stop(id)

        let received = try await app.toTheEnd()
        let saved = try await visit.saved(id)
        XCTAssertEqual(saved.text, "\(Self.said) \(Self.lastWords)")
        XCTAssertEqual(received.text, saved.text, "what live recognition had written was replaced")
        XCTAssertEqual(received.phrases.values.filter { !$0.text.isEmpty }.count, 2, "sentences, not single words")
        XCTAssertEqual(received.end?["complete"] as? Bool, true)
    }

    /// Pichi was closed before the text was finished. The app opens its stop link again: Pichi finishes the
    /// recording from the saved sound, and the app reads all of it and hears how the recording had ended.
    func testAfterPichiWasClosedTheAppReadsTheRecordingToItsEnd() async throws {
        // Killed, Pichi has no last chance to write: the stored recording still says what it was doing.
        let cases: [(end: String, stored: MeetingSessionState?, state: String)] = [
            ("closed", nil, "stopped"), ("killed while it recorded", .recording, "interrupted"),
            ("killed after Stop", .stopping, "stopped"),
        ]
        for (end, stored, state) in cases {
            let first = try await Visit()
            addTeardownBlock { await first.fixture.cleanup() }
            let id = try await first.start()
            try await first.say(Self.said)
            try await waitUntil { first.fixture.coordinator.liveTranscript.utterances.count == 5 }
            await first.fixture.coordinator.shutdownForTermination()
            if let stored {
                let session = try await first.fixture.store.load(id: id)
                var cut = try XCTUnwrap(session)
                cut.state = stored
                cut.endedAt = nil
                cut.events.removeAll { $0.kind == .appTermination }
                // The end is then taken from the track's own file, which keeps whole seconds.
                cut.startedAt -= 60
                try await first.fixture.store.save(cut)
            }

            let next = try await Visit(after: first)
            addTeardownBlock { await next.fixture.cleanup() }
            next.fixture.processing.finalSegments = { try Visit.words("\(Self.said) \(Self.lastWords)", in: $0) }
            next.fixture.processing.hold = true
            let answer = try await next.stop(id)
            XCTAssertEqual(answer["status"], "stopping", end)
            XCTAssertNotNil(answer["port"], end)
            try await waitForProcessing(next)
            let early = try await next.transcript(id)
            XCTAssertEqual(Received.text(early), Self.said, "\(end): what was recognized before is there at once")
            XCTAssertEqual(early["complete"] as? Bool, false, end)
            XCTAssertEqual(early["state"] as? String, "stopping", end)

            let app = next.read(id)
            next.fixture.processing.finish()
            let received = try await app.toTheEnd()
            let saved = try await next.saved(id)
            XCTAssertEqual(saved.text, "\(Self.said) \(Self.lastWords)", end)
            XCTAssertEqual(received.text, saved.text, end)
            XCTAssertEqual(received.end?["complete"] as? Bool, true, end)
            XCTAssertEqual(received.end?["state"] as? String, state, end)

            // Asked once more, also after another launch, a finished recording is read and not transcribed again.
            let last = try await Visit(after: next)
            addTeardownBlock { await last.fixture.cleanup() }
            for visit in [next, last] {
                visit.fixture.processing.hold = true
                let again = try await visit.stop(id)
                XCTAssertEqual(again["status"], "stopped", end)
                XCTAssertFalse(visit.fixture.processing.isWaiting, end)
                let whole = try await visit.transcript(id)
                XCTAssertEqual(Received.text(whole), saved.text, end)
                XCTAssertEqual(whole["complete"] as? Bool, true, end)
                XCTAssertEqual(whole["state"] as? String, state, end)
            }
        }
    }

    /// Pichi was killed in the middle of a visit: its sound is in a file that nobody closed. The app opens the stop link
    /// and gets the text of all of it, up to the last moment.
    func testAKilledPichiStillGivesTheAppTheWholeVisit() async throws {
        let first = try await Visit()
        addTeardownBlock { await first.fixture.cleanup() }
        let id = try await first.start()
        try await first.say(Self.said)
        try await waitUntil { first.fixture.coordinator.liveTranscript.utterances.count == 5 }
        let ledger = first.fixture.root.appendingPathComponent("meetings/\(id.uuidString)/chunk-ledger")
        try await waitUntil {
            ((try? FileManager.default.contentsOfDirectory(atPath: ledger.path)) ?? []).contains { $0.hasSuffix(".checkpoint.json") }
        }

        let next = try await Visit(after: first, killed: true)
        addTeardownBlock { await next.fixture.cleanup() }
        var sound: [Int64?] = []
        next.fixture.processing.finalSegments = { session in
            sound = session.audioTracks.flatMap(\.chunks).filter { $0.finalizationState == .finalized }.map { $0.captureAnalysisAsset?.frameCount }
            return try Visit.words("\(Self.said) \(Self.lastWords)", in: session)
        }
        // Held, so the text cannot be finished before the link has its answer.
        next.fixture.processing.hold = true
        let answer = try await next.stop(id)
        XCTAssertEqual(answer["status"], "stopping")
        try await waitForProcessing(next)
        let app = next.read(id)
        next.fixture.processing.finish()
        let received = try await app.toTheEnd()
        // A killed process loses what it had not handed to the file yet, a little more than a second at most.
        XCTAssertEqual(sound.count, 1)
        XCTAssertTrue((6_000...24_000).contains(try XCTUnwrap(sound.first ?? nil)), "\(sound)")
        XCTAssertEqual(received.text, "\(Self.said) \(Self.lastWords)")
        XCTAssertEqual(received.end?["complete"] as? Bool, true)
        XCTAssertEqual(received.end?["state"] as? String, "interrupted")
    }

    /// The microphone was lost in the middle of a visit. Pichi makes the whole text from the saved sound by
    /// itself, and the app that reads along has all of it before it hears of the end.
    func testARecordingThatBreaksOffReachesTheAppToItsLastWord() async throws {
        let visit = try await Visit()
        addTeardownBlock { await visit.fixture.cleanup() }
        visit.fixture.coordinator.transcribesAfterUnexpectedStop = true
        visit.fixture.processing.finalSegments = { try Visit.words("\(Self.said) \(Self.lastWords)", in: $0) }
        let id = try await visit.start()
        let app = visit.read(id)
        try await visit.say(Self.said)
        try await visit.draft("And the last")
        await visit.fixture.capture.send(.interrupted(kind: .captureStoppedUnexpectedly, trackID: nil, detail: "Synthetic loss"))

        let received = try await app.toTheEnd()
        let saved = try await visit.saved(id)
        XCTAssertEqual(saved.text, "\(Self.said) \(Self.lastWords)")
        XCTAssertEqual(received.text, saved.text)
        XCTAssertEqual(received.end?["state"] as? String, "interrupted", "how the recording itself ended")
        XCTAssertEqual(received.end?["complete"] as? Bool, true)
        XCTAssertEqual(received.events.filter { $0 == "stopped" }.count, 1)
    }

    /// An app has its recording finished while Pichi offers the person to restore another one. Nobody has
    /// answered that offer, so it stays, and with it the sound.
    func testFinishingARecordingForAnAppLeavesTheOfferOfAnotherOne() async throws {
        let first = try await Visit()
        addTeardownBlock { await first.fixture.cleanup() }
        let id = try await first.start()
        try await first.say(Self.said)
        await first.fixture.coordinator.shutdownForTermination()
        let second = try await Visit(after: first)
        addTeardownBlock { await second.fixture.cleanup() }
        let own = try await second.fixture.coordinator.startRecording(configuration: second.fixture.configuration).id
        await second.fixture.coordinator.shutdownForTermination()

        let next = try await Visit(after: second)
        addTeardownBlock { await next.fixture.cleanup() }
        next.fixture.processing.finalSegments = { try Visit.words("\(Self.said) \(Self.lastWords)", in: $0) }
        await next.fixture.coordinator.ensureRestored()
        XCTAssertEqual(next.fixture.coordinator.activeSession?.id, own, "the latest one is offered")
        let answer = try await next.stop(id)
        XCTAssertNotNil(answer["port"], "\(answer)")
        let received = try await next.read(id).toTheEnd()
        XCTAssertEqual(received.text, "\(Self.said) \(Self.lastWords)")
        XCTAssertEqual(received.end?["complete"] as? Bool, true)
        let stored = try await next.fixture.store.load(id: own)
        let offer = try XCTUnwrap(stored)
        XCTAssertEqual(offer.state, .interrupted)
        XCTAssertNil(offer.recoveryResolvedAt)
        XCTAssertTrue(offer.hasRetryableAudio)
    }

    /// The next visit begins before the text of the last one is finished. That text makes room and goes on by itself
    /// afterwards, and the app that reads it has all of it without doing anything.
    func testTheNextVisitDoesNotCutTheTextOfTheLastOne() async throws {
        let visit = try await Visit()
        addTeardownBlock { await visit.fixture.cleanup() }
        visit.fixture.coordinator.liveTextFinishGrace = .zero
        visit.fixture.processing.finalSegments = { try Visit.words("\(Self.said) \(Self.lastWords)", in: $0) }
        let first = try await visit.start()
        let app = visit.read(first)
        try await visit.say(Self.said)
        visit.fixture.processing.hold = true
        _ = try await visit.stop(first)
        try await waitForProcessing(visit)

        let second = try await visit.start("visit-2")
        XCTAssertNotEqual(second, first)
        XCTAssertTrue(visit.fixture.coordinator.waitingProcessing.contains(first))
        try await waitUntil { app.received.text == Self.said }
        // The app may ask for the first one meanwhile. That neither ends the new recording nor its own reading.
        let asked = try await visit.stop(first)
        XCTAssertEqual(asked["status"], "stopping")
        XCTAssertEqual(asked["session_id"], first.uuidString)
        XCTAssertTrue(visit.fixture.coordinator.isRecording)
        XCTAssertNil(app.received.end)

        visit.fixture.processing.finish()
        let next = visit.read(second)
        _ = try await visit.stop(second)
        for (id, app) in [(second, next), (first, app)] {
            let received = try await app.toTheEnd()
            let saved = try await visit.saved(id)
            XCTAssertEqual(saved.text, "\(Self.said) \(Self.lastWords)")
            XCTAssertEqual(received.text, saved.text)
            XCTAssertEqual(received.end?["state"] as? String, "stopped")
            XCTAssertEqual(received.end?["complete"] as? Bool, true)
        }
    }

    /// Without its sound a recording cannot be finished later: the next visit waits for the whole text of the last one
    /// and then begins by itself, whether its link comes long before the end or at the end.
    func testTheNextVisitWaitsForTheTextOfARecordingWithoutSound() async throws {
        for arrivesEarly in [true, false] {
            let visit = try await Visit(savesAudio: false)
            addTeardownBlock { await visit.fixture.cleanup() }
            let first = try await visit.start()
            let app = visit.read(first)
            try await visit.say(Self.said)
            visit.fixture.processing.hold = true
            let stop = Task { try await visit.stop(first) }
            try await waitForProcessing(visit)
            // Links are answered one after another, so a start that comes at once waits for the answer to the stop too.
            if !arrivesEarly { _ = try await stop.value }
            let next = Task { try await visit.start("visit-2") }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(visit.fixture.coordinator.isRecording)

            visit.fixture.processing.finish()
            let second = try await next.value
            XCTAssertNotEqual(second, first)
            XCTAssertTrue(visit.fixture.coordinator.isRecording)
            let received = try await app.toTheEnd()
            XCTAssertEqual(received.text, Self.said)
            XCTAssertEqual(received.end?["complete"] as? Bool, true)
            _ = try await visit.stop(second)
        }
    }

    /// Pichi finishes one recording at a time. An app that asks for a recording cut off earlier waits for its turn
    /// instead of hearing at once that there is no whole text.
    func testACutRecordingAskedForWhileAnotherIsFinishedTakesItsTurn() async throws {
        let first = try await Visit()
        addTeardownBlock { await first.fixture.cleanup() }
        let cut = try await first.start()
        try await first.say(Self.said)
        await first.fixture.coordinator.shutdownForTermination()

        let next = try await Visit(after: first)
        addTeardownBlock { await next.fixture.cleanup() }
        next.fixture.processing.finalSegments = { try Visit.words("\(Self.said) \(Self.lastWords)", in: $0) }
        let own = try await next.start("visit-2")
        next.fixture.processing.hold = true
        _ = try await next.stop(own)
        try await waitForProcessing(next)
        let answer = try await next.stop(cut)
        XCTAssertEqual(answer["status"], "stopping")
        let app = next.read(cut)
        next.fixture.processing.finish()
        let received = try await app.toTheEnd()
        XCTAssertEqual(received.end?["complete"] as? Bool, true)
        let saved = try await next.saved(cut)
        XCTAssertEqual(saved.text, "\(Self.said) \(Self.lastWords)")
        XCTAssertEqual(received.text, saved.text)
        _ = try await next.saved(own)
    }

    // MARK: Fixture

    /// One visit: the customer's app with its links and its reader, and Pichi with an invented recognizer.
    @MainActor
    private final class Visit {
        private static let token = MobileLocalAPI.makeToken()
        let fixture: MobileKioskRecordingTests.Fixture
        private let grants: MobileLocalAPIMemoryGrantStore
        private let bridge: MobileLocalAPIBridge
        private let router: MobileLocalAPIRouter
        private let answers = Answers()
        private var clock: Int64 = 0
        /// The key of each recording, as the last answer about it gave it.
        private var keys: [String: String] = [:]

        /// `earlier`: the launch before this one, whose recordings and access are still there.
        /// `killed`: it was killed at this moment, so the disk stays as it is now.
        init(savesAudio: Bool = true, after earlier: Visit? = nil, killed: Bool = false) async throws {
            // Two simulators run these tests at once and share the Mac's ports.
            let port = try await MobileLocalAPITests.unusedPort()
            var folder = earlier?.fixture.root
            if killed, let left = folder?.appendingPathExtension("killed"), let running = folder {
                // The recording goes on meanwhile: when it replaces a file under the copy, the copy is made again.
                for attempt in 1...20 {
                    do { try FileManager.default.copyItem(at: running, to: left); break } catch where attempt < 20 {
                        try? FileManager.default.removeItem(at: left)
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
                folder = left
            }
            fixture = try .init(streams: true, savesAudio: savesAudio, folder: folder)
            fixture.processing.finalSegments = { $0.transcriptSegments }
            grants = earlier?.grants ?? MobileLocalAPIMemoryGrantStore([.init(returnScheme: "myapp", profileID: "guest",
                tokenSHA256: MobileLocalAPI.tokenDigest(Self.token), createdAt: Date())])
            let visible = MobilePrivatePublicationContext(profile: PrivateProfileSnapshot(id: "guest", context: nil,
                generation: UUID(), rootDirectory: fixture.root, legacyRootDirectory: fixture.root, isReadable: true),
                projectionRevision: UUID())
            let dictionary = MobileWordDictionary(folder: fixture.root.appendingPathComponent("dictionaries"),
                                                  settings: fixture.settings)
            let recorder = MobileLocalAPICoordinatorRecording(coordinator: fixture.coordinator, required: fixture.required,
                privacyActivation: fixture.privacy, settings: fixture.settings,
                publications: MobilePrivatePublicationTasks(capture: { visible }, validate: { $0 == visible }),
                store: fixture.store, wordDictionary: { dictionary })
            let answers = self.answers
            bridge = MobileLocalAPIBridge(recorder: recorder, grantStore: grants,
                environment: MobileLocalAPIEnvironment(waitUntilReady: {}, visibleProfileID: { "guest" }, refusal: { nil },
                    confirm: { _ in false }, open: { answers.opened.append($0) }, microphoneDenied: { false },
                    isInFront: { true }, beginBackgroundActivity: { _, _ in {} }),
                ports: [port], endedRecordingGrace: .seconds(30))
            router = MobileLocalAPIRouter(host: bridge)
        }

        private func open(_ command: String, _ items: String) async throws -> [String: String] {
            let url = "pichivoice://v1/session/\(command)?token=\(Self.token)&return_url=myapp://done&\(items)"
            XCTAssertTrue(bridge.handle(try XCTUnwrap(URL(string: url))))
            await bridge.waitForLinks()
            var answer: [String: String] = [:]
            let opened = try XCTUnwrap(answers.opened.last)
            for item in URLComponents(url: opened, resolvingAgainstBaseURL: false)?.queryItems ?? [] { answer[item.name] = item.value }
            if let id = answer["session_id"], let key = answer["session_token"] { keys[id] = key }
            return answer
        }

        func start(_ externalID: String = "visit-1") async throws -> UUID {
            let answer = try await open("start", "external_id=\(externalID)")
            XCTAssertEqual(answer["status"], "recording", "\(answer)")
            return try XCTUnwrap(answer["session_id"].flatMap(UUID.init(uuidString:)))
        }

        func stop(_ id: UUID) async throws -> [String: String] { try await open("stop", "session_id=\(id.uuidString)") }

        /// What the recognizer still does once the microphone is off and its file is saved.
        func whileStopping(_ work: @escaping @MainActor () async throws -> Void) async {
            await fixture.capture.onStop { id in
                await MainActor.run { NotificationCenter.default.post(name: .pichiMeetingAudioSaved, object: id) }
                // The answer to the link has left by the time the last words are recognized.
                try? await Task.sleep(for: .milliseconds(150))
                do { try await work() } catch { XCTFail("\(error)") }
            }
        }

        func say(_ sentence: String) async throws {
            let session = try XCTUnwrap(fixture.coordinator.activeSession)
            let words = try Self.words(sentence, in: session, from: clock)
            clock = words.last?.end.value ?? clock
            try await fixture.processing.write(words)
        }

        func draft(_ text: String, endsRecording: Bool = false) async throws {
            try await fixture.processing.draft(text, start: Double(clock) / 1000 + 0.1, endsRecording: endsRecording)
        }

        /// One row for each word, as a recognizer with word times delivers them.
        static func words(_ sentence: String, in session: MeetingSession, from start: Int64 = 0) throws -> [MeetingTranscriptSegment] {
            let track = try XCTUnwrap(session.audioTracks.first).id
            return sentence.split(separator: " ").enumerated().map { index, word in
                let begin = start + Int64(index) * 100
                return .init(id: UUID(), start: .init(value: begin, timescale: 1000), end: .init(value: begin + 90, timescale: 1000),
                             sourceTrackID: track, speakerID: nil, text: String(word), revision: 0, status: .final,
                             overlap: .none, completeness: .complete)
            }
        }

        private func request(_ id: UUID, _ kind: String) -> MobileLocalAPI.Request {
            .init(method: "GET", path: "/v1/sessions/\(id.uuidString)/\(kind)", query: [:],
                  headers: ["authorization": "Bearer \(keys[id.uuidString] ?? "")"])
        }

        /// Reads the event stream until it ends, as an app does.
        func read(_ id: UUID) -> Reader {
            let request = request(id, "events")
            return Reader { [router] in
                let response = await router.route(request)
                return try XCTUnwrap(response.stream)
            }
        }

        func transcript(_ id: UUID) async throws -> [String: Any] {
            let response = await router.route(request(id, "transcript"))
            XCTAssertEqual(response.status, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        }

        /// The recording as Pichi's own list shows it once it is finished.
        func saved(_ id: UUID) async throws -> (text: String, duration: Double) {
            let stored = try await fixture.store.load(id: id)
            let session = try XCTUnwrap(stored)
            XCTAssertEqual(session.state, .completed)
            let rows = session.transcriptSegments.sorted { $0.start.seconds < $1.start.seconds }
            return (rows.map(\.text).joined(separator: " "), session.duration)
        }
    }

    @MainActor
    private final class Reader {
        private(set) var received = Received()
        private var task: Task<Void, Error>?

        init(open: @escaping @MainActor () async throws -> AsyncStream<Data>) {
            task = Task { @MainActor in
                for await chunk in try await open() { try self.received.take(chunk) }
            }
        }

        func toTheEnd() async throws -> Received {
            try await task?.value
            return received
        }
    }

    @MainActor
    private final class Answers {
        var opened: [URL] = []
    }

    /// What an app has after reading, by the rules of the guide: a phrase that comes again replaces the
    /// earlier one, and an empty one is gone.
    private struct Received {
        var phrases: [String: (start: Double, text: String)] = [:]
        var draft = ""
        var events: [String] = []
        var end: [String: Any]?
        var text: String { Self.joined(phrases.values.map { ($0.start, $0.text) }) }

        mutating func take(_ chunk: Data) throws {
            for frame in String(decoding: chunk, as: UTF8.self).components(separatedBy: "\n\n") {
                let lines = frame.components(separatedBy: "\n")
                guard let event = lines.first(where: { $0.hasPrefix("event: ") })?.dropFirst(7),
                      let data = lines.first(where: { $0.hasPrefix("data: ") })?.dropFirst(6),
                      let body = try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else { continue }
                events.append(String(event))
                switch event {
                case "utterance":
                    phrases[try XCTUnwrap(body["id"] as? String)] = (try XCTUnwrap(body["start"] as? Double), try XCTUnwrap(body["text"] as? String))
                case "partial": draft = try XCTUnwrap(body["text"] as? String)
                case "stopped": end = body
                default: break
                }
            }
        }

        static func text(_ transcript: [String: Any]) -> String {
            joined((transcript["utterances"] as? [[String: Any]] ?? []).map { ($0["start"] as? Double ?? 0, $0["text"] as? String ?? "") })
        }

        private static func joined(_ phrases: [(start: Double, text: String)]) -> String {
            phrases.filter { !$0.text.isEmpty }.sorted { $0.start < $1.start }.map(\.text).joined(separator: " ")
        }
    }

    private func waitUntil(line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), line: line)
    }

    /// The step from Stop to the recognizer is rarely slow on GitHub's runner; `MobileKioskRecordingTests` waits as long for it.
    private func waitForProcessing(_ visit: Visit, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        while !visit.fixture.processing.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard !visit.fixture.processing.isWaiting else { return }
        let closed = await visit.fixture.capture.hasStopped
        XCTFail("Stop did not reach the recognizer: state \(visit.fixture.coordinator.state), audio files closed: \(closed)", line: line)
    }
}
