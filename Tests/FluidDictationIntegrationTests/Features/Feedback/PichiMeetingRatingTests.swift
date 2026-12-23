import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class PichiMeetingRatingTests: XCTestCase {
    private let analytics = AnalyticsConfig(postHogApiKey: "phc_rating_fixture", postHogHost: "https://synthetic.invalid")
    private let surveyID = "01a29d76-94a1-0000-0ea4-918330d152e5"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func isolatedDefaults() throws -> UserDefaults {
        let name = "PichiMeetingRatingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        self.addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func schedule(_ defaults: UserDefaults) -> PichiMeetingRatingSchedule {
        let now = self.now
        return PichiMeetingRatingSchedule(defaults: defaults, now: { now })
    }

    private func meeting(state: MeetingSessionState = .completed, endedDaysAgo days: Double = 0, moduleID: String? = "zoom") -> MeetingSession {
        let ended = self.now.addingTimeInterval(-days * 86400)
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom,
                title: "Private budget meeting",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
            ),
            startedAt: ended.addingTimeInterval(-3600),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        session.state = state
        session.endedAt = ended
        session.communicationModuleID = moduleID
        return session
    }

    /// Records what the row asked to send, log and report.
    private final class Probe {
        var sent: [PichiMeetingRatingAnswer] = []
        var logged: [String] = []
        var reported: [String] = []
        var failure: Error?
        var sentExpectation: XCTestExpectation?
        /// Keeps a send in flight until the test resumes `held`.
        var holdsSend = false
        var held: CheckedContinuation<Void, Never>?
    }

    private func model(
        _ session: MeetingSession,
        defaults: UserDefaults,
        probe: Probe,
        isOffered: Bool = true
    ) -> PichiMeetingRatingModel {
        PichiMeetingRatingModel(
            session: session,
            schedule: self.schedule(defaults),
            isOffered: isOffered,
            registeredModuleIDs: ["zoom"],
            sender: { answer in
                probe.sent.append(answer)
                if probe.holdsSend {
                    await withCheckedContinuation { continuation in
                        probe.held = continuation
                        probe.sentExpectation?.fulfill()
                    }
                } else {
                    probe.sentExpectation?.fulfill()
                }
                if let failure = probe.failure { throw failure }
            },
            log: { probe.logged.append($0) },
            reportError: { probe.reported.append(MeetingSessionFailure.diagnosticCode(for: $0)) }
        )
    }

    // MARK: - Which meetings are asked about

    func testOnlyRecentCompletedMeetingsAreAskedAbout() throws {
        let schedule = self.schedule(try self.isolatedDefaults())
        XCTAssertTrue(schedule.canRate(self.meeting()))
        XCTAssertTrue(schedule.canRate(self.meeting(endedDaysAgo: 6.9)))
        XCTAssertFalse(schedule.canRate(self.meeting(endedDaysAgo: 7.1)))
        for state in [MeetingSessionState.recording, .processing, .interrupted, .failed] {
            XCTAssertFalse(schedule.canRate(self.meeting(state: state)), "\(state)")
        }
    }

    func testNothingIsAskedWithoutAnalyticsOrTheSurvey() throws {
        let probe = Probe()
        XCTAssertEqual(self.model(self.meeting(), defaults: try self.isolatedDefaults(), probe: probe, isOffered: false).phase, .hidden)
        XCTAssertEqual(self.model(self.meeting(), defaults: try self.isolatedDefaults(), probe: probe).phase, .asking)
        XCTAssertTrue(PichiMeetingRatingModel.distributionOffers(config: self.analytics))
        XCTAssertFalse(PichiMeetingRatingModel.distributionOffers(config: AnalyticsConfig.from(info: [:])))
        XCTAssertFalse(PichiMeetingRatingModel.distributionOffers(.unconfigured, config: self.analytics))
    }

    func testRememberedMeetingsStayBounded() throws {
        let defaults = try self.isolatedDefaults()
        let schedule = self.schedule(defaults)
        let last = self.meeting()
        for _ in 0..<(PichiMeetingRatingSchedule.rememberedMeetings + 5) { schedule.close(UUID()) }
        schedule.close(last.id)
        schedule.close(last.id)
        XCTAssertFalse(schedule.canRate(last))
        XCTAssertEqual(
            defaults.stringArray(forKey: PichiMeetingRatingSchedule.closedMeetingsKey)?.count,
            PichiMeetingRatingSchedule.rememberedMeetings
        )
    }

    // MARK: - What is sent

    private func batchSession(status: Int) -> URLSession {
        RatingBatchProtocol.reset(status: status)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RatingBatchProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func sentProperties() throws -> [String: Any] {
        XCTAssertEqual(RatingBatchProtocol.bodies.count, 1)
        let batch = try XCTUnwrap(RatingBatchProtocol.bodies.first?["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch.first?["event"] as? String, "survey sent")
        return try XCTUnwrap(batch.first?["properties"] as? [String: Any])
    }

    func testBadRatingIsOneSurveyAnswerWithNothingElseAboutTheMeeting() async throws {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let answer = PichiMeetingRatingAnswer(rating: .bad, comment: "  Words are missing \n", meetingApp: "zoom")
        try await answer.send(config: self.analytics, session: session, appVersion: "0.6.0")

        let properties = try self.sentProperties()
        XCTAssertEqual(properties["$survey_id"] as? String, self.surveyID)
        XCTAssertEqual(properties["$survey_response"] as? String, "👎")
        XCTAssertEqual(properties["$survey_response_2"] as? String, "Words are missing", "The third question of the survey")
        XCTAssertEqual(properties["feedback_category"] as? String, "meeting_rating")
        XCTAssertEqual(properties["feedback_text"] as? String, "👎 (zoom)\n\nWords are missing")
        XCTAssertEqual(Set(properties.keys), AnalyticsUploadTransport.feedbackPropertyKeys
            .union(AnalyticsUploadTransport.surveyPropertyKeys.subtracting(["$survey_response_1"]))
            .union(["$process_person_profile", "$geoip_disable", "$ip", "app_bundle_id", "app_product"]))
    }

    func testGoodRatingAnswersItsOwnCommentQuestion() async throws {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let answer = PichiMeetingRatingAnswer(rating: .good, comment: "Clear summary", meetingApp: "none")
        try await answer.send(config: self.analytics, session: session, appVersion: "0.6.0")

        let properties = try self.sentProperties()
        XCTAssertEqual(properties["$survey_response"] as? String, "👍")
        XCTAssertEqual(properties["$survey_response_1"] as? String, "Clear summary", "The second question of the survey")
        XCTAssertNil(properties["$survey_response_2"])
        XCTAssertEqual(properties["feedback_text"] as? String, "👍 (none)\n\nClear summary")
    }

    func testRatingWithoutACommentSendsOnlyTheRating() throws {
        for rating in [PichiMeetingRating.good, .bad] {
            let item = try PichiMeetingRatingAnswer(rating: rating, comment: " \n ", meetingApp: "zoom")
                .analyticsItem(surveyID: self.surveyID, appVersion: "0.6.0")
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: item.payload) as? [String: Any])
            let properties = try XCTUnwrap(payload["properties"] as? [String: Any])
            XCTAssertEqual(properties["$survey_response"] as? String, rating.rawValue)
            XCTAssertNil(properties["$survey_response_1"])
            XCTAssertNil(properties["$survey_response_2"])
            XCTAssertEqual(properties["feedback_text"] as? String, "\(rating.rawValue) (zoom)")
        }
    }

    func testSendPostsNothingWithoutAnalyticsOrSurveyOrWithATooLongComment() async throws {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let answer = PichiMeetingRatingAnswer(rating: .bad, comment: "", meetingApp: "zoom")
        for (distribution, config) in [(AppBrand.distribution, AnalyticsConfig.from(info: [:])), (BrandDistribution.unconfigured, self.analytics)] {
            do {
                try await answer.send(distribution: distribution, config: config, session: session)
                XCTFail("Nothing may be sent without analytics and a survey")
            } catch {
                XCTAssertEqual(error as? FeedbackClient.Failure, .notConfigured)
            }
        }
        let tooLong = String(repeating: "a", count: FeedbackSubmission.messageLimit + 1)
        do {
            try await PichiMeetingRatingAnswer(rating: .bad, comment: tooLong, meetingApp: "zoom").send(config: self.analytics, session: session)
            XCTFail("A comment over the limit must not be sent")
        } catch {
            XCTAssertEqual(error as? FeedbackClient.Failure, .invalid)
        }
        XCTAssertTrue(RatingBatchProtocol.bodies.isEmpty)
    }

    func testCallServiceIsAKnownNameOrAGenericOne() async throws {
        for (moduleID, reported) in [("zoom", "zoom"), ("private-service", "other"), (nil, "none")] as [(String?, String)] {
            let probe = Probe()
            let model = self.model(self.meeting(moduleID: moduleID), defaults: try self.isolatedDefaults(), probe: probe)
            model.choose(.good)
            await model.submit()
            XCTAssertEqual(probe.sent.map(\.meetingApp), [reported])
        }
    }

    // MARK: - Row buttons

    /// Hosts the row in an off-screen window so SwiftUI builds its accessibility tree.
    private func host(_ session: MeetingSession, model: PichiMeetingRatingModel) -> (NSWindow, NSView) {
        PichiHostedAccessibility.turnOn(for: self)
        let root = PichiMeetingRatingView(session: session, makeModel: { _ in model }).frame(width: 760).appTheme(.light)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        self.settle(host)
        return (window, host)
    }

    private func settle(_ host: NSView) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
    }

    private func press(_ identifier: String, in host: NSView, file: StaticString = #filePath, line: UInt = #line) throws {
        let element = try XCTUnwrap(AccessibilityTree.element(identifier, under: host), "No \(identifier) control", file: file, line: line)
        AccessibilityTree.press(element)
        self.settle(host)
    }

    private func finishSending(_ model: PichiMeetingRatingModel) async {
        for _ in 0..<50 where model.sending { await Task.yield() }
    }

    func testGoodIsSentBySendAndTheMeetingIsNotAskedAboutAgain() async throws {
        let defaults = try self.isolatedDefaults()
        let probe = Probe()
        let session = self.meeting()
        let model = self.model(session, defaults: defaults, probe: probe)
        let (window, host) = self.host(session, model: model)
        defer { window.close() }
        XCTAssertNil(AccessibilityTree.element("pichi-meeting-rating-send", under: host))
        try self.press("pichi-meeting-rating-good", in: host)
        XCTAssertEqual(model.rating, .good)
        XCTAssertNotNil(AccessibilityTree.element("pichi-meeting-rating-comment", under: host))
        XCTAssertTrue(probe.sent.isEmpty, "Good alone sends nothing")

        let sent = self.expectation(description: "rating sent")
        probe.sentExpectation = sent
        try self.press("pichi-meeting-rating-send", in: host)
        await self.fulfillment(of: [sent], timeout: 5)
        await self.finishSending(model)
        self.settle(host)
        XCTAssertEqual(probe.sent.map(\.rating), [.good])
        XCTAssertEqual(probe.sent.map(\.comment), [""])
        XCTAssertEqual(probe.sent.map(\.meetingApp), ["zoom"])
        XCTAssertEqual(model.phase, .thanked)
        XCTAssertNil(AccessibilityTree.element("pichi-meeting-rating-good", under: host))

        model.choose(.bad)
        await model.submit()
        XCTAssertEqual(probe.sent.count, 1, "A rated meeting sends nothing more")
        XCTAssertEqual(self.model(session, defaults: defaults, probe: probe).phase, .hidden, "Also after a relaunch")
        XCTAssertEqual(self.model(self.meeting(), defaults: defaults, probe: probe).phase, .asking, "Other meetings are still asked about")
    }

    func testASendInFlightIsNamedUntilItIsDelivered() async throws {
        let probe = Probe()
        probe.holdsSend = true
        defer { probe.held?.resume() }
        let session = self.meeting()
        let model = self.model(session, defaults: try self.isolatedDefaults(), probe: probe)
        let (window, host) = self.host(session, model: model)
        defer { window.close() }
        let sending = AppLocalization.text("Sending…")
        let privacy = AppLocalization.text("Anonymous, without the recording or transcript. Leave out private information.")
        try self.press("pichi-meeting-rating-good", in: host)
        XCTAssertTrue(AccessibilityTree.texts(under: host).contains(privacy))
        XCTAssertFalse(AccessibilityTree.texts(under: host).contains(sending))

        let started = self.expectation(description: "send started")
        probe.sentExpectation = started
        try self.press("pichi-meeting-rating-send", in: host)
        await self.fulfillment(of: [started], timeout: 30)
        self.settle(host)
        XCTAssertTrue(model.sending)
        XCTAssertTrue(AccessibilityTree.texts(under: host).contains(sending))
        XCTAssertFalse(AccessibilityTree.texts(under: host).contains(privacy))

        let held = try XCTUnwrap(probe.held)
        probe.held = nil
        held.resume()
        await self.finishSending(model)
        self.settle(host)
        XCTAssertEqual(model.phase, .thanked)
        XCTAssertFalse(AccessibilityTree.texts(under: host).contains(sending))
    }

    func testBadOpensACommentAndIsSentOnlyBySend() async throws {
        let probe = Probe()
        let session = self.meeting()
        let model = self.model(session, defaults: try self.isolatedDefaults(), probe: probe)
        let (window, host) = self.host(session, model: model)
        defer { window.close() }
        XCTAssertNil(AccessibilityTree.element("pichi-meeting-rating-comment", under: host))

        try self.press("pichi-meeting-rating-bad", in: host)
        XCTAssertEqual(model.rating, .bad)
        XCTAssertNotNil(AccessibilityTree.element("pichi-meeting-rating-comment", under: host))
        XCTAssertTrue(probe.sent.isEmpty, "Bad alone sends nothing")

        model.comment = "Speakers are mixed up"
        self.settle(host)
        let sent = self.expectation(description: "rating sent")
        probe.sentExpectation = sent
        try self.press("pichi-meeting-rating-send", in: host)
        await self.fulfillment(of: [sent], timeout: 5)
        await self.finishSending(model)
        XCTAssertEqual(probe.sent.map(\.rating), [.bad])
        XCTAssertEqual(probe.sent.map(\.comment), ["Speakers are mixed up"])
        XCTAssertEqual(probe.sent.map(\.meetingApp), ["zoom"])
        XCTAssertEqual(model.phase, .thanked)
    }

    func testNotNowSendsNothingAndTheMeetingIsNotAskedAboutAgain() throws {
        let defaults = try self.isolatedDefaults()
        let probe = Probe()
        let session = self.meeting()
        let model = self.model(session, defaults: defaults, probe: probe)
        let (window, host) = self.host(session, model: model)
        defer { window.close() }
        try self.press("pichi-meeting-rating-bad", in: host)
        try self.press("pichi-meeting-rating-dismiss", in: host)
        XCTAssertEqual(model.phase, .hidden)
        XCTAssertTrue(probe.sent.isEmpty)
        XCTAssertEqual(self.model(session, defaults: defaults, probe: probe).phase, .hidden)
    }

    func testFailureKeepsTheAnswerAndLogsOnlyTheCode() async throws {
        let defaults = try self.isolatedDefaults()
        let probe = Probe()
        probe.failure = FeedbackClient.Failure.connection
        let session = self.meeting()
        let model = self.model(session, defaults: defaults, probe: probe)
        model.choose(.bad)
        model.comment = "Secret comment"
        await model.submit()
        XCTAssertEqual(model.phase, .asking)
        XCTAssertEqual(model.comment, "Secret comment")
        XCTAssertEqual(model.error, FeedbackClient.Failure.connection.localizedDescription)
        let code = MeetingSessionFailure.diagnosticCode(for: FeedbackClient.Failure.connection)
        XCTAssertEqual(probe.logged, ["Meeting rating delivery outcome=failed errorCode=\(code)"])
        XCTAssertEqual(probe.reported, [code])
        XCTAssertTrue(self.schedule(defaults).canRate(session), "A failed rating is still open")

        probe.failure = nil
        await model.submit()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.phase, .thanked)
        XCTAssertEqual(probe.sent.map(\.comment), ["Secret comment", "Secret comment"])

        let events = try probe.sent.map { answer in
            let item = try answer.analyticsItem(surveyID: self.surveyID, appVersion: "0.6.0")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: item.payload) as? [String: Any])
        }
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(Set(events.compactMap { $0["uuid"] as? String }).count, 1, "Another try is the same event")
        for key in ["$survey_submission_id", "distinct_id"] {
            XCTAssertEqual(Set(events.compactMap { ($0["properties"] as? [String: Any])?[key] as? String }).count, 1, key)
        }
    }

    func testEachMeetingGetsItsOwnRandomIDs() throws {
        let probe = Probe()
        let answers = try (0..<2).map { _ in
            let model = self.model(self.meeting(), defaults: try self.isolatedDefaults(), probe: probe)
            model.choose(.good)
            return try XCTUnwrap(model.answer)
        }
        XCTAssertNotEqual(answers[0].eventID, answers[1].eventID)
        XCTAssertNotEqual(answers[0].distinctID, answers[1].distinctID)
        XCTAssertNotEqual(answers[0].eventID, answers[0].distinctID)
    }

    func testACommentOverTheLimitShowsItsLengthAndIsNotSent() async throws {
        let probe = Probe()
        let session = self.meeting()
        let model = self.model(session, defaults: try self.isolatedDefaults(), probe: probe)
        let (window, host) = self.host(session, model: model)
        defer { window.close() }
        try self.press("pichi-meeting-rating-bad", in: host)
        model.comment = String(repeating: "a", count: FeedbackSubmission.messageLimit)
        self.settle(host)
        XCTAssertTrue(model.canSend)
        XCTAssertNil(AccessibilityTree.element("pichi-meeting-rating-limit", under: host))

        model.comment += "a"
        self.settle(host)
        XCTAssertFalse(model.canSend)
        XCTAssertNotNil(AccessibilityTree.element("pichi-meeting-rating-limit", under: host))
        await model.submit()
        XCTAssertTrue(probe.sent.isEmpty)
    }

    func testTheLimitIsShownAlsoAfterAFailedSend() async throws {
        let probe = Probe()
        probe.failure = FeedbackClient.Failure.connection
        let session = self.meeting()
        let model = self.model(session, defaults: try self.isolatedDefaults(), probe: probe)
        let (window, host) = self.host(session, model: model)
        defer { window.close() }
        model.choose(.bad)
        await model.submit()
        XCTAssertNotNil(model.error)

        model.comment = String(repeating: "a", count: FeedbackSubmission.messageLimit + 1)
        self.settle(host)
        XCTAssertFalse(model.canSend)
        XCTAssertNotNil(AccessibilityTree.element("pichi-meeting-rating-limit", under: host))
    }

    func testCancelledSendStaysOpenWithoutAnError() async throws {
        let probe = Probe()
        probe.failure = CancellationError()
        let model = self.model(self.meeting(), defaults: try self.isolatedDefaults(), probe: probe)
        model.choose(.good)
        await model.submit()
        XCTAssertEqual(model.phase, .asking)
        XCTAssertNil(model.error)
        XCTAssertTrue(probe.logged.isEmpty)
        XCTAssertTrue(probe.reported.isEmpty)
    }
}

private final class RatingBatchProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var status = 200
    private nonisolated(unsafe) static var recorded: [[String: Any]] = []

    static var bodies: [[String: Any]] { self.lock.withLock { self.recorded } }

    static func reset(status: Int) {
        self.lock.withLock {
            self.status = status
            self.recorded = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = self.request.httpBody ?? Data()
        if data.isEmpty, let stream = self.request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let status = Self.lock.withLock {
            Self.recorded.append(body)
            return Self.status
        }
        guard let url = self.request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        self.client?.urlProtocol(self, didLoad: Data(#"{"status":1}"#.utf8))
        self.client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
