@testable import FluidVoice_Debug
import Foundation
import AVFoundation
import Network
import XCTest

@MainActor
final class MeetingAPIControllerTests: XCTestCase {
    func testListReturnsNewestMeetingsWithIDsAndBoundedLimit() async throws {
        try await self.withStore { store in
            let older = self.makeSession(startedAt: Date(timeIntervalSince1970: 1_700_000_000))
            let newer = self.makeSession(startedAt: older.startedAt.addingTimeInterval(120))
            try await store.create(newer)
            try await store.create(older)
            let router = LocalAPIRouter(meetingStore: store)

            for limit in ["1", "0", "-1"] {
                let response = await router.route(self.request(path: "/v1/meetings", query: ["limit": limit]))
                XCTAssertEqual(response.status, 200)
                let body = try self.json(response)
                XCTAssertEqual(body["count"] as? Int, 1)
                let items = try XCTUnwrap(body["items"] as? [[String: Any]])
                XCTAssertEqual(items.count, 1)
                XCTAssertEqual(items.first?["id"] as? String, newer.id.uuidString)
                XCTAssertEqual(items.first?["state"] as? String, "completed")
                XCTAssertEqual(items.first?["segmentCount"] as? Int, 1)
                XCTAssertEqual(items.first?["transcriptIsComplete"] as? Bool, true)
                XCTAssertNil(items.first?["audioTracks"])
            }

            let response = await router.route(self.request(path: "/v1/meetings"))
            let items = try XCTUnwrap(self.json(response)["items"] as? [[String: Any]])
            XCTAssertEqual(items.compactMap { $0["id"] as? String }, [newer.id.uuidString, older.id.uuidString])
        }
    }

    func testSystemAudioScopeIsExposedWithoutInventingApplicationIdentity() async throws {
        try await self.withStore { store in
            var session = self.makeSession()
            session.mode = .onlineCall
            session.applicationAudioScope = .systemAudio
            session.capturedApplication = nil
            session.audioTracks.append(MeetingAudioTrack(
                id: UUID(), kind: .applicationAudio, sourceIdentifier: "system-audio",
                sourceDisplayName: "System audio", format: nil, timebase: session.timebase,
                health: .waiting, chunks: []
            ))
            try await store.create(session)
            let router = LocalAPIRouter(meetingStore: store)
            let list = await router.route(self.request(path: "/v1/meetings"))
            let items = try XCTUnwrap(self.json(list)["items"] as? [[String: Any]])
            XCTAssertEqual(items.first?["applicationAudioScope"] as? String, "systemAudio")
            let transcript = await router.route(self.request(query: ["id": session.id.uuidString]))
            let body = try self.json(transcript)
            XCTAssertEqual(body["applicationAudioScope"] as? String, "systemAudio")
            XCTAssertNil(body["applicationDisplayName"])
        }
    }

    func testJSONTranscriptPreservesTextTimestampsSpeakersAndEchoFlags() async throws {
        try await self.withStore { store in
            var session = self.makeSession()
            session.transcriptSegments[0].text = String(repeating: "Résumé 👋\n", count: 2000)
            var earlier = session.transcriptSegments[0]
            earlier.id = UUID()
            earlier.start = MeetingMediaTime(value: 0, timescale: 1000)
            earlier.end = MeetingMediaTime(value: 500, timescale: 1000)
            earlier.text = "Echo"
            earlier.isLikelyEcho = true
            earlier.nativePrecision = .word
            earlier.nativeUnitID = "api-word-echo"
            let nativeToken = MeetingBackendSpeakerToken(
                analysisEpochID: .init(trackID: earlier.sourceTrackID, ordinal: 0), label: "slot-0"
            )
            earlier.nativeSpeakerAssignment = .assigned(nativeToken)
            earlier.nativeTiming = .init(start: 0.000125, end: 0.499875)
            session.transcriptSegments.append(earlier)
            try await store.create(session)

            let router = LocalAPIRouter(meetingStore: store)
            let response = await router.route(self.request(query: ["id": session.id.uuidString.lowercased()]))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.headers["Content-Type"], "application/json; charset=utf-8")
            let body = try self.json(response)
            XCTAssertEqual(body["schemaVersion"] as? Int, 2)
            XCTAssertEqual(body["title"] as? String, "API meeting")
            let segments = try XCTUnwrap(body["segments"] as? [[String: Any]])
            XCTAssertEqual(segments.count, 2)
            XCTAssertEqual(segments[0]["id"] as? String, earlier.id.uuidString)
            XCTAssertEqual(segments[0]["text"] as? String, "Echo")
            XCTAssertEqual(segments[0]["isLikelyEcho"] as? Bool, true)
            XCTAssertEqual(segments[0]["startSeconds"] as? Double, 0)
            XCTAssertEqual(segments[0]["endSeconds"] as? Double, 0.5)
            XCTAssertEqual(segments[0]["nativePrecision"] as? String, "word")
            XCTAssertEqual(segments[0]["nativeUnitID"] as? String, earlier.nativeUnitID)
            let timing = try XCTUnwrap(segments[0]["nativeTiming"] as? [String: Any])
            XCTAssertEqual(try XCTUnwrap(timing["start"] as? Double), 0.000125, accuracy: 1e-12)
            XCTAssertEqual(try XCTUnwrap(timing["end"] as? Double), 0.499875, accuracy: 1e-12)
            let nativeAssignment = try XCTUnwrap(segments[0]["nativeSpeakerAssignment"] as? [String: Any])
            let decodedAssignment = try JSONDecoder().decode(MeetingBackendSpeakerAssignment.self,
                from: JSONSerialization.data(withJSONObject: nativeAssignment))
            XCTAssertEqual(decodedAssignment, .assigned(nativeToken))
            XCTAssertEqual(segments[1]["text"] as? String, session.transcriptSegments[0].text)
            XCTAssertEqual(segments[1]["startSeconds"] as? Double, 1.25)
            XCTAssertEqual(segments[1]["endSeconds"] as? Double, 2.5)
            XCTAssertEqual(segments[1]["speakerID"] as? String, session.speakers[0].id.uuidString)
            XCTAssertNil(segments[1]["nativePrecision"], "Legacy envelopes do not acquire invented word metadata")
            XCTAssertNil(segments[1]["nativeTiming"])
            let speakers = try XCTUnwrap(body["speakers"] as? [[String: Any]])
            XCTAssertEqual(speakers.first?["displayName"] as? String, "Maya")
            XCTAssertNil(body["selectedMicrophone"])
            XCTAssertNil(body["audioTracks"])
        }
    }

    func testTextTranscriptReflectsSavedCorrectionsAndOmitsEchoes() async throws {
        try await self.withStore { store in
            var session = self.makeSession()
            try await store.create(session)
            let router = LocalAPIRouter(meetingStore: store)
            _ = await router.route(self.request(query: ["id": session.id.uuidString, "format": "text"]))

            session.speakers[0].displayName = "Renée"
            session.transcriptSegments[0].text = "Corrected words 👋"
            var echo = session.transcriptSegments[0]
            echo.id = UUID()
            echo.text = "Hidden echo"
            echo.isLikelyEcho = true
            session.transcriptSegments.append(echo)
            try await store.save(session)

            let response = await router.route(self.request(query: ["id": session.id.uuidString, "format": "text"]))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.headers["Content-Type"], "text/plain; charset=utf-8")
            XCTAssertEqual(String(data: response.body, encoding: .utf8), "[00:01] Renée: Corrected words 👋")
        }
    }

    func testMarkdownTranscriptMatchesExporterOmitsEchoesAndEscapesContent() async throws {
        try await self.withStore { store in
            var session = self.makeSession()
            session.speakers[0].displayName = "Renée [lead]"
            session.transcriptSegments[0].text = "Corrected **words** 👋"
            var echo = session.transcriptSegments[0]
            echo.id = UUID()
            echo.text = "Hidden echo"
            echo.isLikelyEcho = true
            session.transcriptSegments.append(echo)
            try await store.create(session)
            let router = LocalAPIRouter(meetingStore: store)

            let response = await router.route(self.request(query: ["id": session.id.uuidString, "format": "markdown"]))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.headers["Content-Type"], "text/markdown; charset=utf-8")
            let body = try XCTUnwrap(String(data: response.body, encoding: .utf8))
            XCTAssertEqual(body, MeetingTranscriptExporter.markdown(for: session))
            XCTAssertFalse(body.contains("Hidden echo"))
            XCTAssertTrue(body.contains(#"Renée \[lead\]"#))
            XCTAssertTrue(body.contains(#"Corrected \*\*words\*\* 👋"#))
        }
    }

    func testMarkdownTranscriptForEmptySessionReturnsHeadings() async throws {
        try await self.withStore { store in
            var session = self.makeSession()
            session.state = .recording
            session.endedAt = nil
            session.transcriptSegments = []
            session.transcriptIsComplete = nil
            try await store.create(session)
            let router = LocalAPIRouter(meetingStore: store)

            let response = await router.route(self.request(query: ["id": session.id.uuidString, "format": "markdown"]))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.headers["Content-Type"], "text/markdown; charset=utf-8")
            let body = try XCTUnwrap(String(data: response.body, encoding: .utf8))
            XCTAssertEqual(body, MeetingTranscriptExporter.markdown(for: session))
            XCTAssertEqual(body, "# API meeting\n\n## Transcript\n")
            XCTAssertFalse(body.isEmpty)
        }
    }

    func testExistingMeetingWithoutTranscriptReturnsEmptyExport() async throws {
        try await self.withStore { store in
            var session = self.makeSession()
            session.state = .recording
            session.endedAt = nil
            session.transcriptSegments = []
            session.transcriptIsComplete = nil
            try await store.create(session)
            let router = LocalAPIRouter(meetingStore: store)

            let response = await router.route(self.request(query: ["id": session.id.uuidString]))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(try (self.json(response)["segments"] as? [Any])?.count, 0)
            let text = await router.route(self.request(query: ["id": session.id.uuidString, "format": "text"]))
            XCTAssertEqual(text.status, 200)
            XCTAssertTrue(text.body.isEmpty)
        }
    }

    func testInvalidIDAndFormatReturnBadRequest() async throws {
        try await self.withStore { store in
            let router = LocalAPIRouter(meetingStore: store)
            let queries = [
                [:], ["id": ""], ["id": "../session.json"],
                ["id": UUID().uuidString, "format": "xml"],
            ]
            for query in queries {
                let response = await router.route(self.request(query: query))
                XCTAssertEqual(response.status, 400)
                XCTAssertNotNil(try self.json(response)["error"] as? String)
            }

            for format in ["xml", "html", "md", "Markdown"] {
                let response = await router.route(self.request(query: ["id": UUID().uuidString, "format": format]))
                XCTAssertEqual(response.status, 400, format)
                let message = try XCTUnwrap(self.json(response)["error"] as? String)
                XCTAssertTrue(message.contains("markdown"), message)
                XCTAssertTrue(message.contains("json"), message)
                XCTAssertTrue(message.contains("text"), message)
            }
        }
    }

    func testMissingAndDeletedMeetingsReturnNotFound() async throws {
        try await self.withStore { store in
            let session = self.makeSession()
            let router = LocalAPIRouter(meetingStore: store)
            let request = self.request(query: ["id": session.id.uuidString])
            let missing = await router.route(request)
            XCTAssertEqual(missing.status, 404)

            try await store.create(session)
            try await store.delete(id: session.id)
            let deleted = await router.route(request)
            XCTAssertEqual(deleted.status, 404)
        }
    }

    func testRoutesRejectWritesAndUnknownPaths() async throws {
        try await self.withStore { store in
            let router = LocalAPIRouter(meetingStore: store)
            for path in ["/v1/meetings", "/v1/meetings/transcript"] {
                for method in ["POST", "DELETE", "PUT"] {
                    let response = await router.route(self.request(method: method, path: path))
                    XCTAssertEqual(response.status, 405)
                }
            }
            let unknown = await router.route(self.request(path: "/v1/meetings/unknown"))
            XCTAssertEqual(unknown.status, 404)
            let health = await router.route(self.request(path: "/v1/health"))
            XCTAssertEqual(health.status, 200)
        }
    }

    func testCorruptMeetingReturnsServiceUnavailable() async throws {
        try await self.withStore { store in
            let session = self.makeSession()
            try await store.create(session)
            let directory = try await store.sessionDirectory(for: session.id)
            try Data("invalid private manifest".utf8).write(to: directory.appendingPathComponent("session.json"))
            let response = await LocalAPIRouter(meetingStore: store).route(self.request(query: ["id": session.id.uuidString]))
            XCTAssertEqual(response.status, 503)
            let body = try XCTUnwrap(String(data: response.body, encoding: .utf8))
            XCTAssertFalse(body.contains(directory.path))
        }
    }

    func testEmptyListAndUnavailableStore() async throws {
        try await self.withStore { store in
            let response = await LocalAPIRouter(meetingStore: store).route(self.request(path: "/v1/meetings"))
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(try self.json(response)["count"] as? Int, 0)
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root)
        let store = MeetingSessionStore(rootDirectory: root)
        let response = await LocalAPIRouter(meetingStore: store).route(self.request(path: "/v1/meetings"))
        XCTAssertEqual(response.status, 503)
    }

    private func withStore(_ body: (MeetingSessionStore) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(MeetingSessionStore(rootDirectory: root))
    }

    private func request(
        method: String = "GET",
        path: String = "/v1/meetings/transcript",
        query: [String: String] = [:]
    ) -> LocalAPI.Request {
        LocalAPI.Request(method: method, path: path, query: query, headers: [:], body: Data())
    }

    private func json(_ response: LocalAPI.Response) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    private func makeSession(startedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> MeetingSession {
        let configuration = MeetingCaptureConfiguration(
            mode: .inRoom,
            title: "API meeting",
            microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic", displayName: "Mic")
        )
        var session = MeetingSession(
            configuration: configuration,
            startedAt: startedAt,
            timebase: MeetingTimebaseMetadata(
                startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil
            )
        )
        session.state = .completed
        session.endedAt = startedAt.addingTimeInterval(60)
        session.transcriptIsComplete = true
        let trackID = UUID()
        let speakerID = UUID()
        session.audioTracks = [MeetingAudioTrack(
            id: trackID,
            kind: .microphone,
            sourceIdentifier: "mic",
            sourceDisplayName: "Mic",
            format: nil,
            timebase: session.timebase,
            health: .waiting,
            chunks: []
        )]
        session.speakers = [MeetingSessionSpeaker(
            id: speakerID,
            displayName: "Maya",
            diarizationClusterID: nil,
            trackKind: .microphone,
            isLocalUser: false,
            identityCandidates: []
        )]
        session.transcriptSegments = [MeetingTranscriptSegment(
            id: UUID(),
            start: MeetingMediaTime(value: 1250, timescale: 1000),
            end: MeetingMediaTime(value: 2500, timescale: 1000),
            sourceTrackID: trackID,
            speakerID: speakerID,
            text: "Hello",
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete
        )]
        return session
    }
}

@MainActor
private final class APIRequestGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async {
        if self.isOpen { return }
        await withCheckedContinuation { self.waiters.append($0) }
    }
    func open() {
        self.isOpen = true
        let waiters = self.waiters
        self.waiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private final nonisolated class APICancellationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { self.lock.withLock { self.value } }
    func mark() { self.lock.withLock { self.value = true } }
}

@MainActor
private func waitForAPICondition(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await condition()) {
        if ContinuousClock.now >= deadline { throw APIWaitError.timedOut }
        try await Task.sleep(for: .milliseconds(1))
    }
}

private enum APIWaitError: Error { case timedOut }

@MainActor
final class TranscriptionExecutorCancellationTests: XCTestCase {
    func testQueuedCallerCancellationNeverInvokesItsOperationOrCancelsPredecessor() async throws {
        let executor = TranscriptionExecutor()
        let gate = APIRequestGate()
        var events: [String] = []
        let first = Task { @MainActor in
            try await executor.run {
                events.append("first")
                await gate.wait()
                XCTAssertFalse(Task.isCancelled)
                return "first-result"
            }
        }
        self.addTeardownBlock { @MainActor in
            gate.open()
            await executor.cancelAndAwaitPending()
            _ = await first.result
        }
        try await waitForAPICondition { events == ["first"] }
        let queued = Task { @MainActor in
            try await executor.run { events.append("queued"); return "wrong" }
        }
        self.addTeardownBlock { @MainActor in gate.open(); _ = await queued.result }
        try await waitForAPICondition { await executor.pendingOperationCountForTesting == 2 }
        queued.cancel()
        gate.open()
        let firstResult = try await first.value
        XCTAssertEqual(firstResult, "first-result")
        do { _ = try await queued.value; XCTFail("Queued cancelled work must not run") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(events, ["first"])
    }

    func testCancellationJoinsNoncooperativeOperationAndRejectsLateSuccess() async throws {
        let executor = TranscriptionExecutor()
        let gate = APIRequestGate()
        var entered = false
        var returned = false
        var observedCancellation = false
        let task = Task { @MainActor in
            defer { returned = true }
            return try await executor.run {
                entered = true
                await gate.wait()
                observedCancellation = Task.isCancelled
                return "late-success"
            }
        }
        self.addTeardownBlock { @MainActor in gate.open(); _ = await task.result }
        try await waitForAPICondition { entered }
        task.cancel()
        XCTAssertFalse(returned)
        let pendingBeforeRelease = await executor.pendingOperationCountForTesting
        XCTAssertEqual(pendingBeforeRelease, 1)
        gate.open()
        do { _ = try await task.value; XCTFail("Late cancelled success must be suppressed") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(observedCancellation)
        XCTAssertTrue(returned)
        let pendingAfterRelease = await executor.pendingOperationCountForTesting
        XCTAssertEqual(pendingAfterRelease, 0)
    }

    func testAlreadyCancelledCallerIsNotAdmitted() async throws {
        let executor = TranscriptionExecutor()
        var called = false
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await executor.run { called = true; return "wrong" }
        }
        do { _ = try await task.value; XCTFail("Cancelled admission must fail") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(called)
        let pending = await executor.pendingOperationCountForTesting
        XCTAssertEqual(pending, 0)
    }

    func testDrainingOldWorkPreservesCancellationOwnershipOfNewQueuedWork() async throws {
        let executor = TranscriptionExecutor()
        let oldGate = APIRequestGate()
        let newGate = APIRequestGate()
        let oldCancelled = APICancellationSignal()
        let newCancelled = APICancellationSignal()
        var oldEntered = false
        var newEntered = false
        let old = Task { @MainActor in
            try await executor.run {
                oldEntered = true
                await withTaskCancellationHandler { await oldGate.wait() }
                onCancel: { oldCancelled.mark() }
                return "old"
            }
        }
        self.addTeardownBlock { @MainActor in
            oldGate.open(); newGate.open()
            await executor.cancelAndAwaitPending()
            _ = await old.result
        }
        try await waitForAPICondition { oldEntered }
        let firstDrain = Task { await executor.cancelAndAwaitPending() }
        try await waitForAPICondition { oldCancelled.isCancelled }
        let newer = Task { @MainActor in
            try await executor.run {
                newEntered = true
                await withTaskCancellationHandler { await newGate.wait() }
                onCancel: { newCancelled.mark() }
                return "new"
            }
        }
        self.addTeardownBlock { @MainActor in
            oldGate.open(); newGate.open()
            _ = await newer.result
            await firstDrain.value
        }
        try await waitForAPICondition { await executor.pendingOperationCountForTesting == 2 }
        oldGate.open()
        await firstDrain.value
        try await waitForAPICondition { newEntered }
        let newerPending = await executor.pendingOperationCountForTesting
        XCTAssertEqual(newerPending, 1)
        let secondDrain = Task { await executor.cancelAndAwaitPending() }
        try await waitForAPICondition { newCancelled.isCancelled }
        newGate.open()
        await secondDrain.value
        for task in [old, newer] {
            do { _ = try await task.value; XCTFail("The corresponding drain must cancel owned work") }
            catch { XCTAssertTrue(error is CancellationError) }
        }
    }
}

@MainActor
final class LocalAPIRequestLifetimeTests: XCTestCase {
    private final class Route: LocalAPIRouteHandler {
        let body: (LocalAPI.Request) async -> LocalAPI.Response
        init(_ body: @escaping (LocalAPI.Request) async -> LocalAPI.Response) { self.body = body }
        func handle(_ request: LocalAPI.Request) async -> LocalAPI.Response { await self.body(request) }
    }

    @MainActor private final class Transport {
        let handler: LocalAPIConnectionHandler
        let port: UInt16
        var receives: [LocalAPIConnectionHandler.ReceiveCompletion] = []
        var responses: [Data] = []
        var cancellationCount = 0

        init(router: LocalAPIRouter, server: LocalAPIServer) {
            self.port = server.port
            self.handler = LocalAPIConnectionHandler(
                connection: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), router: router, port: server.port
            )
            self.handler.receiveForTesting = { [weak self] completion in self?.receives.append(completion) }
            self.handler.sendForTesting = { [weak self] data, completion in
                self?.responses.append(data)
                completion(nil)
            }
            self.handler.cancelForTesting = { [weak self] in self?.cancellationCount += 1 }
            server.retainConnectionForTesting(self.handler)
            self.handler.startForTesting()
        }

        func deliver(_ data: Data? = nil, complete: Bool = false, error: NWError? = nil) throws {
            let completion = try XCTUnwrap(self.receives.first)
            self.receives.removeFirst()
            completion(data, complete, error)
        }

        func request(_ path: String, method: String = "GET", body: Data = Data(), complete: Bool = false) throws {
            var bytes = Data("\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(self.port)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
            bytes.append(body)
            try self.deliver(bytes, complete: complete)
        }
    }

    private final class BlockingProvider: TranscriptionProvider {
        let name = "Synthetic noncooperative API provider"
        let isAvailable = true
        let isReady = true
        let gate: APIRequestGate
        var entered = false
        var observedCancellation = false
        var callCount = 0
        init(gate: APIRequestGate) { self.gate = gate }
        func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}
        func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
            self.callCount += 1
            self.entered = true
            await self.gate.wait()
            self.observedCancellation = Task.isCancelled
            return ASRTranscriptionResult(text: "late-result")
        }
    }

    func testServerStopJoinsNativeOwnerAndRetainsASRLeaseUntilInferenceDrains() async throws {
        let settings = SettingsStore.shared
        let oldModel = settings.selectedSpeechModel
        settings.selectedSpeechModel = .gigaam
        let gate = APIRequestGate()
        let provider = BlockingProvider(gate: gate)
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        asr.modelProvidersForTesting[.gigaam] = provider
        asr.isAsrReady = true
        let router = LocalAPIRouter()
        router.register(method: "GET", path: "/v1/wait", handler: Route { _ in
            do {
                let result = try await asr.transcribeSamplesForAPI([Float](repeating: 0.125, count: 16_000))
                return LocalAPI.Response(status: 200, body: Data(result.text.utf8))
            } catch { return LocalAPI.error("cancelled", status: 503) }
        })
        let server = LocalAPIServer(router: router)
        let transport = Transport(router: router, server: server)
        self.addTeardownBlock { @MainActor in
            gate.open()
            await server.stop().value
            await asr.shutdownForTermination()
            settings.selectedSpeechModel = oldModel
        }
        try transport.request("/v1/wait")
        try await waitForAPICondition { provider.entered }
        XCTAssertEqual(asr.activeExclusiveActivity, .localAPI)
        let drain = server.stop()
        XCTAssertEqual(transport.cancellationCount, 1)
        XCTAssertEqual(server.activeConnectionCountForTesting, 1)
        XCTAssertEqual(asr.activeExclusiveActivity, .localAPI, "The retiring request still owns native inference")
        XCTAssertThrowsError(try asr.acquireExclusiveActivity(.dictation))
        gate.open()
        await drain.value
        XCTAssertTrue(provider.observedCancellation)
        XCTAssertTrue(transport.responses.isEmpty)
        XCTAssertNil(asr.activeExclusiveActivity)
        XCTAssertEqual(server.activeConnectionCountForTesting, 0)
    }

    func testDefinitePeerFailureCancelsOnlyItsRouteAndSuppressesLateResponse() async throws {
        let gate = APIRequestGate()
        var entered = false
        var cancelled = false
        let router = LocalAPIRouter()
        router.register(method: "GET", path: "/v1/wait", handler: Route { _ in
            entered = true
            await gate.wait()
            cancelled = Task.isCancelled
            return LocalAPI.Response(status: 200)
        })
        let server = LocalAPIServer(router: router)
        let waiting = Transport(router: router, server: server)
        self.addTeardownBlock { @MainActor in gate.open(); await server.stop().value }
        try waiting.request("/v1/wait")
        try await waitForAPICondition { entered }
        try waiting.deliver(error: .posix(.ECONNRESET))
        try await waitForAPICondition { waiting.cancellationCount == 1 }
        XCTAssertEqual(server.activeConnectionCountForTesting, 1)

        let healthy = Transport(router: router, server: server)
        try healthy.request("/v1/health")
        try await waitForAPICondition { healthy.responses.count == 1 && healthy.cancellationCount == 1 }
        XCTAssertEqual(server.activeConnectionCountForTesting, 1)
        gate.open()
        await waiting.handler.waitForPendingRequest()
        XCTAssertTrue(cancelled)
        XCTAssertTrue(waiting.responses.isEmpty)
        XCTAssertEqual(waiting.cancellationCount, 1)
        XCTAssertEqual(server.activeConnectionCountForTesting, 0)
    }

    func testCompleteRequestWithFinalBytesAndEOFStillReceivesResponse() async throws {
        var calls = 0
        let router = LocalAPIRouter()
        router.register(method: "GET", path: "/v1/final", handler: Route { _ in
            calls += 1
            return LocalAPI.Response(status: 200, body: Data("complete".utf8))
        })
        let server = LocalAPIServer(router: router)
        let transport = Transport(router: router, server: server)
        self.addTeardownBlock { @MainActor in await server.stop().value }
        try transport.request("/v1/final", complete: true)
        try await waitForAPICondition { transport.responses.count == 1 && transport.cancellationCount == 1 }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(transport.handler.readEndedForTesting)
        XCTAssertEqual(server.activeConnectionCountForTesting, 0)
        XCTAssertTrue(String(data: transport.responses[0], encoding: .utf8)?.hasSuffix("complete") == true)
    }

    func testSendHalfCloseWhileRouteRunsDoesNotCancelValidHTTPWork() async throws {
        let gate = APIRequestGate()
        var entered = false
        var cancelled = false
        let router = LocalAPIRouter()
        router.register(method: "GET", path: "/v1/wait", handler: Route { _ in
            entered = true
            await gate.wait()
            cancelled = Task.isCancelled
            return LocalAPI.Response(status: 200)
        })
        let server = LocalAPIServer(router: router)
        let transport = Transport(router: router, server: server)
        self.addTeardownBlock { @MainActor in gate.open(); await server.stop().value }
        try transport.request("/v1/wait")
        try await waitForAPICondition { entered }
        try transport.deliver(complete: true)
        try await waitForAPICondition { transport.handler.readEndedForTesting }
        XCTAssertEqual(transport.cancellationCount, 0)
        XCTAssertEqual(server.activeConnectionCountForTesting, 1)
        gate.open()
        await transport.handler.waitForPendingRequest()
        try await waitForAPICondition { transport.cancellationCount == 1 }
        XCTAssertFalse(cancelled)
        XCTAssertEqual(transport.responses.count, 1)
        XCTAssertEqual(server.activeConnectionCountForTesting, 0)
    }

    func testCancellingFileRequestDoesNotStartAnotherChunkAfterNoncooperativeInference() async throws {
        let settings = SettingsStore.shared
        let oldModel = settings.selectedSpeechModel
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("APIFileCancellation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        settings.selectedSpeechModel = .gigaam
        let file = directory.appendingPathComponent("synthetic.wav")
        let gate = APIRequestGate()
        let provider = BlockingProvider(gate: gate)
        let asr = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        asr.modelProvidersForTesting[.gigaam] = provider
        asr.isAsrReady = true
        let router = LocalAPIRouter()
        let controller = InferenceAPIController { url in
            let output = try await asr.transcribeFileForAPI(url)
            return .init(text: output.result.text, confidence: output.result.confidence,
                         sampleCount: output.sampleCount, provider: provider.name)
        }
        router.register(method: "POST", path: "/v1/transcribe", handler: controller)
        let server = LocalAPIServer(router: router)
        let transport = Transport(router: router, server: server)
        self.addTeardownBlock { @MainActor in
            gate.open()
            await server.stop().value
            await asr.shutdownForTermination()
            settings.selectedSpeechModel = oldModel
            try? FileManager.default.removeItem(at: directory)
        }
        try Self.writeLongAudio(to: file)
        let body = try JSONSerialization.data(withJSONObject: ["path": file.path])
        try transport.request("/v1/transcribe", method: "POST", body: body)
        try await waitForAPICondition { provider.entered }
        let drain = server.stop()
        XCTAssertEqual(asr.activeExclusiveActivity, .localAPI)
        gate.open()
        await drain.value
        XCTAssertEqual(provider.callCount, 1, "A cancelled first chunk must not dispatch the remaining tail")
        XCTAssertTrue(provider.observedCancellation)
        XCTAssertTrue(transport.responses.isEmpty)
        XCTAssertNil(asr.activeExclusiveActivity)
        XCTAssertEqual(server.activeConnectionCountForTesting, 0)
    }

    private static func writeLongAudio(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        channel.update(repeating: 0.125, count: 16_000)
        var remaining = 20 * 60 * 16_000 + 4_000
        while remaining > 0 {
            let count = min(16_000, remaining)
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
            remaining -= count
        }
    }

    func testOldListenerCallbacksCannotRetireNewGenerationOrConnection() async throws {
        let router = LocalAPIRouter()
        let server = LocalAPIServer(router: router)
        let old = server.beginListenerGenerationForTesting()
        await server.stop().value
        let current = server.beginListenerGenerationForTesting()
        let transport = Transport(router: router, server: server)
        self.addTeardownBlock { @MainActor in await server.stop().value }
        server.handleStateForTesting(.cancelled, generation: old)
        server.handleStateForTesting(.failed(.posix(.ECONNRESET)), generation: old)
        server.handleConnectionForTesting(NWConnection(host: "127.0.0.1", port: 9, using: .tcp), generation: old)
        XCTAssertEqual(server.listenerGenerationForTesting, current)
        XCTAssertEqual(transport.cancellationCount, 0)
        XCTAssertEqual(server.activeConnectionCountForTesting, 1)
        try transport.request("/v1/health")
        try await waitForAPICondition { transport.responses.count == 1 }
    }

    func testLateReceiveAfterCloseCannotDispatchAndRepeatedCloseIsHarmless() async throws {
        var calls = 0
        let router = LocalAPIRouter()
        router.register(method: "GET", path: "/v1/late", handler: Route { _ in
            calls += 1
            return LocalAPI.Response(status: 200)
        })
        let server = LocalAPIServer(router: router)
        let transport = Transport(router: router, server: server)
        transport.handler.cancel()
        transport.handler.cancel()
        try transport.request("/v1/late")
        await server.stop().value
        // Let the already-delivered transport callback reach its production closed guard.
        await Task { @MainActor in }.value
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(transport.cancellationCount, 1)
        XCTAssertTrue(transport.responses.isEmpty)
        XCTAssertEqual(server.activeConnectionCountForTesting, 0)
    }
}

@MainActor
final class MeetingLiveAPIControllerTests: XCTestCase {
    private let sessionID = UUID()

    func test_live_returnsSnapshot() async throws {
        let utterance = MeetingLiveUtterance(id: UUID(), speaker: .them, text: "Agenda first", start: 0.5, end: 1.75)
        let partial = MeetingLivePartial(id: UUID(), text: "Sounds", start: 2.0)
        var snapshot = MeetingLiveTranscriptSnapshot.empty
            .inserting(utterance)
            .settingPartial(partial, for: .you)
            .settingAvailability(.degraded(reason: "Application audio is silent."))
        snapshot.revision = 12
        let router = self.router(MeetingLiveTranscriptReading(sessionID: self.sessionID, snapshot: snapshot))

        let response = await router.route(self.request())

        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.headers["Content-Type"], "application/json; charset=utf-8")
        let body = try self.json(response)
        XCTAssertEqual(body["sessionID"] as? String, self.sessionID.uuidString)
        XCTAssertEqual(body["revision"] as? Int, 12)
        let availability = try XCTUnwrap(body["availability"] as? [String: Any])
        XCTAssertEqual(availability["state"] as? String, "degraded")
        XCTAssertEqual(availability["reason"] as? String, "Application audio is silent.")
        let utterances = try XCTUnwrap(body["utterances"] as? [[String: Any]])
        XCTAssertEqual(utterances.count, 1)
        XCTAssertEqual(utterances[0]["id"] as? String, utterance.id.uuidString)
        XCTAssertEqual(utterances[0]["speaker"] as? String, "them")
        XCTAssertEqual(utterances[0]["text"] as? String, "Agenda first")
        XCTAssertEqual(utterances[0]["start"] as? Double, 0.5)
        XCTAssertEqual(utterances[0]["end"] as? Double, 1.75)
        let partials = try XCTUnwrap(body["partials"] as? [[String: Any]])
        XCTAssertEqual(partials.count, 1)
        XCTAssertEqual(partials[0]["id"] as? String, partial.id.uuidString)
        XCTAssertEqual(partials[0]["speaker"] as? String, "you")
        XCTAssertEqual(partials[0]["text"] as? String, "Sounds")
    }

    func test_live_sinceAndSessionMatch_returns304() async throws {
        let router = self.router(self.reading(revision: 5))

        let response = await router.route(self.request(query: ["since": "5", "session": self.sessionID.uuidString.lowercased()]))

        XCTAssertEqual(response.status, 304)
        XCTAssertTrue(response.body.isEmpty)
    }

    func test_live_sinceMatchesButSessionMissing_returns200() async throws {
        let router = self.router(self.reading(revision: 5))

        let response = await router.route(self.request(query: ["since": "5"]))

        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(try self.json(response)["revision"] as? Int, 5)
    }

    func test_live_sessionMatchesButSinceMissing_returns200() async throws {
        let router = self.router(self.reading(revision: 5))

        let response = await router.route(self.request(query: ["session": self.sessionID.uuidString]))

        XCTAssertEqual(response.status, 200)
    }

    func test_live_sinceBehindCurrentRevision_returns200() async throws {
        let router = self.router(self.reading(revision: 6))

        let response = await router.route(self.request(query: ["since": "5", "session": self.sessionID.uuidString]))

        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(try self.json(response)["revision"] as? Int, 6)
    }

    func test_live_newSessionSameRevision_returns200() async throws {
        // Revisions restart with each meeting, so an old poller's `since` can equal the new
        // meeting's revision. Only the session ID tells them apart.
        let oldSessionID = UUID()
        let router = self.router(self.reading(revision: 3))

        let response = await router.route(self.request(query: ["since": "3", "session": oldSessionID.uuidString]))

        XCTAssertEqual(response.status, 200)
        let body = try self.json(response)
        XCTAssertEqual(body["sessionID"] as? String, self.sessionID.uuidString)
        XCTAssertEqual(body["revision"] as? Int, 3)
    }

    func test_live_noActiveMeeting_returns200WithNullSession() async throws {
        let router = self.router(.idle)

        for query in [[:], ["since": "0"], ["since": "0", "session": self.sessionID.uuidString]] {
            let response = await router.route(self.request(query: query))
            XCTAssertEqual(response.status, 200, "\(query)")
            let body = try self.json(response)
            XCTAssertTrue(body["sessionID"] is NSNull)
            XCTAssertEqual(body["revision"] as? Int, 0)
            XCTAssertEqual((body["availability"] as? [String: Any])?["state"] as? String, "unavailable")
            XCTAssertEqual((body["utterances"] as? [Any])?.count, 0)
            XCTAssertEqual((body["partials"] as? [Any])?.count, 0)
        }
    }

    func test_live_badSince_returns400() async throws {
        let router = self.router(self.reading(revision: 1))

        for since in ["abc", "-1", "", "1.5", "18446744073709551616"] {
            let response = await router.route(self.request(query: ["since": since, "session": self.sessionID.uuidString]))
            XCTAssertEqual(response.status, 400, "since=\(since)")
            let message = try XCTUnwrap(self.json(response)["error"] as? String)
            XCTAssertTrue(message.contains("since"), message)
        }
    }

    func test_live_badSession_returns400() async throws {
        let router = self.router(self.reading(revision: 1))

        for session in ["not-a-uuid", "", "../session.json"] {
            let response = await router.route(self.request(query: ["since": "1", "session": session]))
            XCTAssertEqual(response.status, 400, "session=\(session)")
            let message = try XCTUnwrap(self.json(response)["error"] as? String)
            XCTAssertTrue(message.contains("session"), message)
        }
    }

    func test_live_post_returns405() async throws {
        let router = self.router(self.reading(revision: 1))

        for method in ["POST", "DELETE", "PUT"] {
            let response = await router.route(self.request(method: method))
            XCTAssertEqual(response.status, 405, method)
        }
    }

    func test_live_responsesAreNotCached() async throws {
        let router = self.router(self.reading(revision: 5))

        let full = await router.route(self.request())
        XCTAssertEqual(full.status, 200)
        XCTAssertEqual(full.headers["Cache-Control"], "no-store")
        let notModified = await router.route(self.request(query: ["since": "5", "session": self.sessionID.uuidString]))
        XCTAssertEqual(notModified.status, 304)
        XCTAssertEqual(notModified.headers["Cache-Control"], "no-store")
        let badQuery = await router.route(self.request(query: ["since": "-1"]))
        XCTAssertEqual(badQuery.status, 400)
        XCTAssertEqual(badQuery.headers["Cache-Control"], "no-store")
        let wrongMethod = await router.route(self.request(method: "POST"))
        XCTAssertEqual(wrongMethod.status, 405)
        XCTAssertEqual(wrongMethod.headers["Cache-Control"], "no-store")
    }

    func test_wireHeaders_omitContentLengthWithoutBody() {
        for status in [204, 304] {
            let headers = LocalAPI.wireHeaders(for: LocalAPI.Response(status: status))
            XCTAssertNil(headers["Content-Length"], "\(status)")
            XCTAssertEqual(headers["Connection"], "close")
        }
        let ok = LocalAPI.wireHeaders(for: LocalAPI.Response(status: 200, headers: ["X": "1"], body: Data("{}".utf8)))
        XCTAssertEqual(ok["Content-Length"], "2")
        XCTAssertEqual(ok["Connection"], "close")
        XCTAssertEqual(ok["X"], "1")
    }

    func test_untrustedRequestRejection_allowsLoopbackHostsWithoutOrigin() {
        for host in ["127.0.0.1:47733", "localhost:47733", "LOCALHOST:47733", "[::1]:47733"] {
            let request = self.request(headers: ["host": host])
            XCTAssertNil(LocalAPI.untrustedRequestRejection(for: request, port: 47733), host)
        }
    }

    func test_untrustedRequestRejection_onPort80AllowsHostsWithoutPort() throws {
        for host in ["127.0.0.1", "localhost", "[::1]", "127.0.0.1:80"] {
            let request = self.request(headers: ["host": host])
            XCTAssertNil(LocalAPI.untrustedRequestRejection(for: request, port: 80), host)
        }
        let foreign = try XCTUnwrap(LocalAPI.untrustedRequestRejection(for: self.request(headers: ["host": "evil.example"]), port: 80))
        XCTAssertEqual(foreign.status, 403)
    }

    func test_untrustedRequestRejection_rejectsRebindingHostsAndBrowsers() throws {
        let cases: [[String: String]] = [
            [:],
            ["host": "evil.example:47733"],
            ["host": "127.0.0.1.evil.example:47733"],
            ["host": "127.0.0.1"],
            ["host": "127.0.0.1:8080"],
            ["host": "127.0.0.1:47733", "origin": "http://127.0.0.1:47733"],
            ["host": "localhost:47733", "origin": "null"],
        ]
        for headers in cases {
            let request = self.request(headers: headers)
            let response = try XCTUnwrap(LocalAPI.untrustedRequestRejection(for: request, port: 47733), "\(headers)")
            XCTAssertEqual(response.status, 403, "\(headers)")
        }
    }

    func test_notModified_hasReasonPhrase() {
        XCTAssertEqual(LocalAPI.reasonPhrase(for: 304), "Not Modified")
    }

    private func router(_ reading: MeetingLiveTranscriptReading) -> LocalAPIRouter {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return LocalAPIRouter(
            meetingStore: MeetingSessionStore(rootDirectory: root),
            liveTranscript: FixedLiveTranscriptProvider(reading: reading)
        )
    }

    private func reading(revision: UInt64) -> MeetingLiveTranscriptReading {
        var snapshot = MeetingLiveTranscriptSnapshot.empty.settingAvailability(.available)
        snapshot.revision = revision
        return MeetingLiveTranscriptReading(sessionID: self.sessionID, snapshot: snapshot)
    }

    private func request(
        method: String = "GET",
        query: [String: String] = [:],
        headers: [String: String] = [:]
    ) -> LocalAPI.Request {
        LocalAPI.Request(method: method, path: "/v1/meetings/live", query: query, headers: headers, body: Data())
    }

    private func json(_ response: LocalAPI.Response) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }
}

private struct FixedLiveTranscriptProvider: MeetingLiveTranscriptProviding {
    let reading: MeetingLiveTranscriptReading

    func currentLiveTranscript() async -> MeetingLiveTranscriptReading {
        self.reading
    }
}
