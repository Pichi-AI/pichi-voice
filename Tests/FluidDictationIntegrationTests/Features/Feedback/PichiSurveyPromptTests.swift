import AppKit
import Combine
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class PichiSurveyPromptTests: XCTestCase {
    private let analytics = AnalyticsConfig(postHogApiKey: "phc_survey_fixture", postHogHost: "https://synthetic.invalid")
    private let npsSurveyID = "01a28ae1-7ff0-0000-b96d-088a3456229f"
    private let crashSurveyID = "01a28ae1-814a-0000-6ffd-a7dbc2016afc"
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// A controllable clock shared by a schedule and the test.
    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
        func advance(days: Double = 0, seconds: TimeInterval = 0) { self.now = self.now.addingTimeInterval(days * 86400 + seconds) }
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let name = "PichiSurveyPromptTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        self.addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func schedule(_ clock: Clock, defaults: UserDefaults) -> PichiSurveySchedule {
        PichiSurveySchedule(defaults: defaults, now: { clock.now })
    }

    // MARK: - When NPS is asked

    func testNPSNeedsSevenDaysAndFiveRecordingsTogether() throws {
        for (days, recordings, due) in [(0.0, 10, false), (6.0, 10, false), (8.0, 4, false), (8.0, 5, true), (30.0, 0, false)] {
            let clock = Clock(self.start)
            let schedule = self.schedule(clock, defaults: try self.isolatedDefaults())
            schedule.startClockIfNeeded()
            for _ in 0..<recordings { schedule.recordCompletedRecording() }
            clock.advance(days: days)
            XCTAssertEqual(schedule.isNPSDue, due, "\(days) days, \(recordings) recordings")
        }
    }

    func testNPSIsNotAskedAgainFor180DaysAfterItWasShown() throws {
        let clock = Clock(self.start)
        let schedule = self.schedule(clock, defaults: try self.isolatedDefaults())
        for _ in 0..<5 { schedule.recordCompletedRecording() }
        clock.advance(days: 8)
        XCTAssertTrue(schedule.isNPSDue)
        schedule.markNPSShown()
        XCTAssertFalse(schedule.isNPSDue)
        clock.advance(days: 179)
        XCTAssertFalse(schedule.isNPSDue)
        clock.advance(days: 2)
        XCTAssertTrue(schedule.isNPSDue)
    }

    func testClockStartsOnceAndIsNeverMovedOrBackdated() throws {
        let clock = Clock(self.start)
        let schedule = self.schedule(clock, defaults: try self.isolatedDefaults())
        XCTAssertNil(schedule.clockStart)
        XCTAssertTrue(schedule.startClockIfNeeded())
        clock.advance(days: 3)
        XCTAssertFalse(schedule.startClockIfNeeded())
        schedule.recordCompletedRecording()
        XCTAssertEqual(schedule.clockStart, self.start)
        XCTAssertEqual(schedule.recordingCount, 1)
    }

    func testOnlyMeetingRecordingsThatWereStoppedNormallyCount() throws {
        let schedule = self.schedule(Clock(self.start), defaults: try self.isolatedDefaults())
        let facts = MeetingRecordingFacts(communicationModuleID: "zoom", mode: .onlineCall, duration: 600)
        let mute = MeetingRecordingMuteFacts()
        schedule.noteMeetingActivity(.recordingFinished(facts, stop: .stopped, mute: mute))
        schedule.noteMeetingActivity(.recordingFinished(facts, stop: .stopFailed, mute: mute))
        schedule.noteMeetingActivity(.recordingFinished(facts, stop: .unexpected, mute: mute))
        schedule.noteMeetingActivity(.processingFinished(facts, outcome: .completed, stage: .completed, trigger: .afterRecording))
        XCTAssertEqual(schedule.recordingCount, 1)
        XCTAssertEqual(schedule.clockStart, self.start, "A first recording starts the clock if the launch did not")
    }

    // MARK: - Which prompt a launch shows

    private func dueCoordinator(_ clock: Clock, defaults: UserDefaults, offered: Bool = true) -> PichiSurveyCoordinator {
        let schedule = self.schedule(clock, defaults: defaults)
        schedule.startClockIfNeeded()
        for _ in 0..<5 { schedule.recordCompletedRecording() }
        clock.advance(days: 8)
        return PichiSurveyCoordinator(schedule: schedule, isOffered: { _ in offered })
    }

    func testDueNPSWaitsAfterLaunchThenIsShownOncePerLaunch() throws {
        let clock = Clock(self.start)
        let defaults = try self.isolatedDefaults()
        let coordinator = self.dueCoordinator(clock, defaults: defaults)
        coordinator.start()
        XCTAssertNil(coordinator.nextPrompt(), "NPS waits so a crash reported at launch comes first")
        clock.advance(seconds: PichiSurveyCoordinator.npsLaunchDelay)
        XCTAssertEqual(coordinator.nextPrompt(), .nps)
        coordinator.didShow(.nps)
        XCTAssertNil(coordinator.nextPrompt())
        XCTAssertEqual(coordinator.schedule.npsShownAt, clock.now)

        clock.advance(days: 1)
        let nextLaunch = PichiSurveyCoordinator(schedule: self.schedule(clock, defaults: defaults), isOffered: { _ in true })
        clock.advance(seconds: PichiSurveyCoordinator.npsLaunchDelay)
        XCTAssertNil(nextLaunch.nextPrompt(), "Dismissed or answered, NPS waits 180 days")
    }

    func testBuildsWithoutTheSurveyOrAnalyticsNeverShowAPrompt() throws {
        let clock = Clock(self.start)
        let coordinator = self.dueCoordinator(clock, defaults: try self.isolatedDefaults(), offered: false)
        clock.advance(seconds: PichiSurveyCoordinator.npsLaunchDelay)
        coordinator.crashReportStored(identity: "crash-a")
        XCTAssertNil(coordinator.nextPrompt())

        var unconfigured = BrandDistribution.unconfigured
        XCTAssertNil(PichiSurveyPrompt.nps.surveyID(in: unconfigured))
        unconfigured.npsSurveyID = self.npsSurveyID
        XCTAssertEqual(PichiSurveyPrompt.nps.surveyID(in: unconfigured), self.npsSurveyID)
        XCTAssertFalse(PichiSurveyCoordinator.distributionOffers(.nps), "The test host carries no PostHog configuration")
        XCTAssertFalse(PichiSurveyCoordinator.distributionOffers(.crash))
    }

    func testNewCrashIsAskedOnceAndReplacesNPSForTheLaunch() throws {
        let clock = Clock(self.start)
        let defaults = try self.isolatedDefaults()
        let coordinator = self.dueCoordinator(clock, defaults: defaults)
        clock.advance(seconds: PichiSurveyCoordinator.npsLaunchDelay)
        coordinator.crashReportStored(identity: "crash-a")
        XCTAssertTrue(coordinator.pendingCrash)
        XCTAssertEqual(coordinator.nextPrompt(), .crash)
        coordinator.didShow(.crash)
        XCTAssertFalse(coordinator.pendingCrash)
        XCTAssertNil(coordinator.nextPrompt(), "One prompt per launch, and no NPS after a crash")
        coordinator.crashReportStored(identity: "crash-b")
        XCTAssertFalse(coordinator.pendingCrash, "A second crash in the same launch is not asked about")
        XCTAssertNil(coordinator.schedule.npsShownAt, "The crash question does not count as the NPS question")

        let nextLaunch = PichiSurveyCoordinator(schedule: self.schedule(clock, defaults: defaults), isOffered: { _ in true })
        nextLaunch.crashReportStored(identity: "crash-a")
        XCTAssertFalse(nextLaunch.pendingCrash, "MetricKit can hand the same report over again")
        clock.advance(seconds: PichiSurveyCoordinator.npsLaunchDelay)
        XCTAssertEqual(nextLaunch.nextPrompt(), .nps)
    }

    func testCrashBeforeNPSWasDueStillBlocksNPSForThatLaunch() throws {
        let clock = Clock(self.start)
        let coordinator = self.dueCoordinator(clock, defaults: try self.isolatedDefaults())
        coordinator.crashReportStored(identity: "crash-a")
        coordinator.didShow(.crash)
        clock.advance(seconds: PichiSurveyCoordinator.npsLaunchDelay)
        XCTAssertNil(coordinator.nextPrompt())
    }

    func testCrashesHandedOverOnTheFirstLaunchWithTheFeatureAreRememberedQuietly() throws {
        let clock = Clock(self.start)
        let defaults = try self.isolatedDefaults()
        let coordinator = PichiSurveyCoordinator(schedule: self.schedule(clock, defaults: defaults), isOffered: { _ in true })
        coordinator.start()
        coordinator.crashReportStored(identity: "old-crash")
        XCTAssertFalse(coordinator.pendingCrash, "It may predate this feature")
        XCTAssertNil(coordinator.nextPrompt())

        let nextLaunch = PichiSurveyCoordinator(schedule: self.schedule(clock, defaults: defaults), isOffered: { _ in true })
        nextLaunch.start()
        nextLaunch.crashReportStored(identity: "old-crash")
        XCTAssertFalse(nextLaunch.pendingCrash)
        nextLaunch.crashReportStored(identity: "new-crash")
        XCTAssertEqual(nextLaunch.nextPrompt(), .crash)
    }

    func testLaunchDelayEndIsKnownOnlyWhileADueNPSWaitsForIt() throws {
        let clock = Clock(self.start)
        let coordinator = self.dueCoordinator(clock, defaults: try self.isolatedDefaults())
        XCTAssertEqual(coordinator.launchDelay, PichiSurveyCoordinator.npsLaunchDelay)
        XCTAssertEqual(coordinator.npsLaunchDelayEnds, clock.now.addingTimeInterval(PichiSurveyCoordinator.npsLaunchDelay))
        clock.advance(seconds: PichiSurveyCoordinator.npsLaunchDelay)
        XCTAssertNil(coordinator.npsLaunchDelayEnds, "The delay is over")
        XCTAssertEqual(coordinator.nextPrompt(), .nps)

        let notDue = PichiSurveyCoordinator(schedule: self.schedule(clock, defaults: try self.isolatedDefaults()), launchDelay: 5, isOffered: { _ in true })
        XCTAssertNil(notDue.npsLaunchDelayEnds, "Nothing to wait for without a due question")
        let unoffered = self.dueCoordinator(Clock(self.start), defaults: try self.isolatedDefaults(), offered: false)
        XCTAssertNil(unoffered.npsLaunchDelayEnds, "Builds without the survey never wait for it")
    }

    func testNPSInterruptedBeforeAnAnswerIsNotCountedAndReturns() throws {
        let clock = Clock(self.start)
        let coordinator = self.dueCoordinator(clock, defaults: try self.isolatedDefaults())
        coordinator.schedule.markNPSShown()
        let earlier = clock.now
        clock.advance(days: 181)
        let launch = PichiSurveyCoordinator(schedule: coordinator.schedule, launchDelay: 0, isOffered: { _ in true })
        XCTAssertEqual(launch.nextPrompt(), .nps)
        launch.didShow(.nps)
        XCTAssertEqual(launch.schedule.npsShownAt, clock.now)
        launch.didInterrupt(.crash)
        XCTAssertTrue(launch.askedThisLaunch, "Only the shown prompt can be interrupted")

        launch.didInterrupt(.nps)
        XCTAssertFalse(launch.askedThisLaunch)
        XCTAssertEqual(launch.schedule.npsShownAt, earlier, "The earlier 180-day wait stays as it was")
        XCTAssertEqual(launch.nextPrompt(), .nps, "Asked again at the next free moment")
        launch.didShow(.nps)
        XCTAssertNil(launch.nextPrompt())
        launch.didInterrupt(.nps)
        launch.didInterrupt(.nps)
        XCTAssertEqual(launch.nextPrompt(), .nps)

        let first = self.dueCoordinator(Clock(self.start), defaults: try self.isolatedDefaults())
        let firstLaunch = PichiSurveyCoordinator(schedule: first.schedule, launchDelay: 0, isOffered: { _ in true })
        firstLaunch.didShow(.nps)
        firstLaunch.didInterrupt(.nps)
        XCTAssertNil(firstLaunch.schedule.npsShownAt, "A first question interrupted leaves no wait")
    }

    func testInterruptedCrashQuestionReturnsAndACrashDuringNPSReplacesIt() throws {
        let clock = Clock(self.start)
        let coordinator = PichiSurveyCoordinator(schedule: self.schedule(clock, defaults: try self.isolatedDefaults()), isOffered: { _ in true })
        coordinator.crashReportStored(identity: "crash-a")
        coordinator.didShow(.crash)
        XCTAssertFalse(coordinator.pendingCrash)
        coordinator.didInterrupt(.crash)
        XCTAssertTrue(coordinator.pendingCrash)
        XCTAssertEqual(coordinator.nextPrompt(), .crash)
        XCTAssertNil(coordinator.schedule.npsShownAt)

        let due = self.dueCoordinator(Clock(self.start), defaults: try self.isolatedDefaults())
        let launch = PichiSurveyCoordinator(schedule: due.schedule, launchDelay: 0, isOffered: { _ in true })
        launch.didShow(.nps)
        launch.crashReportStored(identity: "crash-during-nps")
        XCTAssertFalse(launch.pendingCrash, "Asked once per launch")
        launch.didInterrupt(.nps)
        XCTAssertEqual(launch.nextPrompt(), .crash, "The crash comes first, as at launch")
    }

    func testRememberedCrashesStayBounded() throws {
        let schedule = self.schedule(Clock(self.start), defaults: try self.isolatedDefaults())
        for index in 0..<(PichiSurveySchedule.rememberedCrashes + 5) {
            XCTAssertTrue(schedule.rememberCrash("crash-\(index)"))
        }
        XCTAssertFalse(schedule.rememberCrash("crash-\(PichiSurveySchedule.rememberedCrashes + 4)"))
        XCTAssertEqual(schedule.defaults.stringArray(forKey: PichiSurveySchedule.crashIdentitiesKey)?.count, PichiSurveySchedule.rememberedCrashes)
    }

    // MARK: - What is sent

    private func sentEvent(_ answer: PichiSurveyAnswer, surveyID: String) throws -> (item: AnalyticsOutboxItem, event: [String: Any]) {
        let item = try answer.analyticsItem(surveyID: surveyID, appVersion: "0.5.4")
        let request = try AnalyticsUploadTransport.request(items: [item], config: self.analytics)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let batch = try XCTUnwrap(body["batch"] as? [[String: Any]])
        XCTAssertEqual(batch.count, 1)
        let event = try XCTUnwrap(batch.first)
        return (item, event)
    }

    private let transportKeys: Set<String> = ["$process_person_profile", "$geoip_disable", "$ip", "app_bundle_id", "app_product"]
    private let answerKeys: Set<String> = [
        "distinct_id", "platform", "$os", "app_version", "$survey_id", "$survey_response", "$survey_submission_id", "$survey_completed",
        "feedback_category", "feedback_text",
    ]

    func testNPSAnswerIsOneSurveyEventWithTheScoreAndReason() throws {
        let answer = PichiSurveyAnswer(prompt: .nps, score: 9, text: "  Fast and private  ")
        let (item, event) = try self.sentEvent(answer, surveyID: self.npsSurveyID)
        XCTAssertEqual(event["event"] as? String, "survey sent")
        XCTAssertEqual(event["uuid"] as? String, item.id)
        let properties = try XCTUnwrap(event["properties"] as? [String: Any])
        XCTAssertEqual(properties["$survey_id"] as? String, self.npsSurveyID)
        XCTAssertEqual(properties["$survey_response"] as? String, "9")
        XCTAssertEqual(properties["$survey_response_1"] as? String, "Fast and private")
        XCTAssertEqual(properties["feedback_category"] as? String, "nps", "The Slack destination reads only the plain feedback fields")
        XCTAssertEqual(properties["feedback_text"] as? String, "9/10\n\nFast and private")
        XCTAssertEqual(properties["$survey_submission_id"] as? String, item.id)
        XCTAssertEqual(properties["$survey_completed"] as? Bool, true)
        XCTAssertEqual(properties["app_version"] as? String, "0.5.4")
        XCTAssertEqual(properties["$process_person_profile"] as? Bool, false)
        XCTAssertNotEqual(properties["distinct_id"] as? String, item.id)
        XCTAssertNotNil(UUID(uuidString: try XCTUnwrap(properties["distinct_id"] as? String)))
        XCTAssertEqual(Set(properties.keys), self.answerKeys.union(["$survey_response_1"]).union(self.transportKeys))
    }

    func testNPSWithoutAReasonSendsOnlyTheScoreAndEachAnswerIsAnonymous() throws {
        let first = try self.sentEvent(PichiSurveyAnswer(prompt: .nps, score: 0, text: " \n "), surveyID: self.npsSurveyID)
        let properties = try XCTUnwrap(first.event["properties"] as? [String: Any])
        XCTAssertEqual(properties["$survey_response"] as? String, "0")
        XCTAssertEqual(properties["feedback_text"] as? String, "0/10")
        XCTAssertEqual(Set(properties.keys), self.answerKeys.union(self.transportKeys))
        let second = try self.sentEvent(PichiSurveyAnswer(prompt: .nps, score: 10, text: ""), surveyID: self.npsSurveyID)
        let secondProperties = try XCTUnwrap(second.event["properties"] as? [String: Any])
        XCTAssertEqual(secondProperties["$survey_response"] as? String, "10")
        XCTAssertNotEqual(properties["distinct_id"] as? String, secondProperties["distinct_id"] as? String)
    }

    func testCrashAnswerSendsOnlyWhatThePersonWrote() throws {
        let answer = PichiSurveyAnswer(prompt: .crash, score: nil, text: " Stopping a Zoom recording ")
        let (_, event) = try self.sentEvent(answer, surveyID: self.crashSurveyID)
        XCTAssertEqual(event["event"] as? String, "survey sent")
        let properties = try XCTUnwrap(event["properties"] as? [String: Any])
        XCTAssertEqual(properties["$survey_id"] as? String, self.crashSurveyID)
        XCTAssertEqual(properties["$survey_response"] as? String, "Stopping a Zoom recording")
        XCTAssertEqual(properties["feedback_category"] as? String, "crash", "The Slack destination reads only the plain feedback fields")
        XCTAssertEqual(properties["feedback_text"] as? String, "Stopping a Zoom recording")
        XCTAssertEqual(Set(properties.keys), self.answerKeys.union(self.transportKeys))
    }

    func testIncompleteAnswersAreNeverBuilt() {
        let tooLong = String(repeating: "a", count: FeedbackSubmission.messageLimit + 1)
        for answer in [
            PichiSurveyAnswer(prompt: .nps, score: nil, text: "Reason"),
            PichiSurveyAnswer(prompt: .nps, score: 11, text: ""),
            PichiSurveyAnswer(prompt: .nps, score: 7, text: tooLong),
            PichiSurveyAnswer(prompt: .crash, score: nil, text: "  "),
        ] {
            XCTAssertFalse(answer.isValid)
            XCTAssertThrowsError(try answer.analyticsItem(surveyID: self.npsSurveyID, appVersion: "0.5.4"))
        }
    }

    func testCrashAndRecommendationLimitsCountTheSameUnitsAsTheFeedbackForm() {
        let limit = FeedbackSubmission.messageLimit
        let exact = String(repeating: "я", count: limit - 2) + "🎙"
        for prompt in [PichiSurveyPrompt.crash, .nps] {
            var answer = PichiSurveyAnswer(prompt: prompt, score: prompt == .nps ? 9 : nil, text: exact)
            XCTAssertEqual(answer.messageLength, limit)
            XCTAssertFalse(answer.exceedsMessageLimit)
            XCTAssertTrue(answer.isValid)
            answer.text += " "
            XCTAssertTrue(answer.exceedsMessageLimit)
            XCTAssertFalse(answer.isValid, "The limit applies before trimming")
        }
    }

    func testPichiDistributionNamesBothSurveysAndRejectsOtherIDs() {
        XCTAssertEqual(AppBrand.distribution.npsSurveyID, self.npsSurveyID)
        XCTAssertEqual(AppBrand.distribution.crashSurveyID, self.crashSurveyID)
        XCTAssertEqual(PichiSurveyPrompt.crash.surveyID(in: AppBrand.distribution), self.crashSurveyID)
        var distribution = BrandDistribution.unconfigured
        distribution.npsSurveyID = "not a survey"
        XCTAssertThrowsError(try distribution.validate())
        distribution.npsSurveyID = self.npsSurveyID
        distribution.crashSurveyID = "survey"
        XCTAssertThrowsError(try distribution.validate())
        distribution.crashSurveyID = self.crashSurveyID
        distribution.meetingRatingSurveyID = "rating"
        XCTAssertThrowsError(try distribution.validate())
        distribution.meetingRatingSurveyID = "01a29d76-94a1-0000-0ea4-918330d152e5"
        XCTAssertNoThrow(try distribution.validate())
    }

    private func batchSession(status: Int) -> URLSession {
        SurveyBatchProtocol.reset(status: status)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SurveyBatchProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testSendPostsOneAnswerToTheDistributionSurveyAndMapsRejections() async throws {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        try await PichiSurveyAnswer(prompt: .nps, score: 8, text: "").send(config: self.analytics, session: session, appVersion: "0.5.4")
        XCTAssertEqual(SurveyBatchProtocol.bodies.count, 1)
        let body = try XCTUnwrap(SurveyBatchProtocol.bodies.first)
        XCTAssertEqual(body["api_key"] as? String, "phc_survey_fixture")
        let properties = try XCTUnwrap((body["batch"] as? [[String: Any]])?.first?["properties"] as? [String: Any])
        XCTAssertEqual(properties["$survey_id"] as? String, self.npsSurveyID)
        XCTAssertEqual(properties["$survey_response"] as? String, "8")

        SurveyBatchProtocol.reset(status: 400)
        do {
            try await PichiSurveyAnswer(prompt: .crash, score: nil, text: "Typing").send(config: self.analytics, session: session)
            XCTFail("A rejected answer must not look delivered")
        } catch {
            XCTAssertEqual(error as? FeedbackDelivery.Failure, .messageRejected)
        }
    }

    func testSendWithoutAnalyticsOrSurveyPostsNothing() async throws {
        let session = self.batchSession(status: 200)
        defer { session.invalidateAndCancel() }
        let answer = PichiSurveyAnswer(prompt: .crash, score: nil, text: "Typing")
        for (distribution, config) in [(AppBrand.distribution, AnalyticsConfig.from(info: [:])), (BrandDistribution.unconfigured, self.analytics)] {
            do {
                try await answer.send(distribution: distribution, config: config, session: session)
                XCTFail("Nothing may be sent without analytics and a survey")
            } catch {
                XCTAssertEqual(error as? FeedbackClient.Failure, .notConfigured)
            }
        }
        XCTAssertTrue(SurveyBatchProtocol.bodies.isEmpty)
    }

    // MARK: - Prompt buttons (what the sheet drives)

    /// Records what the prompt asked to send, report and close.
    private final class PromptProbe {
        var sent: [PichiSurveyAnswer] = []
        var reported: [String] = []
        var closed = 0
        var failure: Error?
        var sentExpectation: XCTestExpectation?
    }

    private func model(_ prompt: PichiSurveyPrompt, probe: PromptProbe) -> PichiSurveyPromptModel {
        PichiSurveyPromptModel(
            prompt: prompt,
            sender: { answer in
                probe.sent.append(answer)
                probe.sentExpectation?.fulfill()
                if let failure = probe.failure { throw failure }
            },
            reportError: { probe.reported.append(MeetingSessionFailure.diagnosticCode(for: $0)) },
            onClose: { probe.closed += 1 }
        )
    }

    /// Hosts the prompt in an off-screen window so SwiftUI builds its accessibility tree.
    private func host(_ model: PichiSurveyPromptModel) -> (NSWindow, NSView) {
        PichiHostedAccessibility.turnOn(for: self)
        let host = NSHostingView(rootView: PichiSurveyPromptView(model: model).appTheme(.light))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    /// Lets SwiftUI apply a state change before the next press.
    private func settle(_ host: NSView) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
    }

    private func press(_ identifier: String, in host: NSView, file: StaticString = #filePath, line: UInt = #line) throws {
        let element = try XCTUnwrap(AccessibilityTree.element(identifier, under: host), "No \(identifier) control", file: file, line: line)
        AccessibilityTree.press(element)
        self.settle(host)
    }

    func testNotNowClosesTheNPSPromptWithoutSending() throws {
        let probe = PromptProbe()
        let model = self.model(.nps, probe: probe)
        let (window, host) = self.host(model)
        defer { window.close() }
        try self.press("pichi-survey-score-6", in: host)
        XCTAssertEqual(model.score, 6)
        try self.press("pichi-survey-dismiss", in: host)
        XCTAssertTrue(model.closed)
        XCTAssertEqual(probe.closed, 1)
        XCTAssertTrue(probe.sent.isEmpty, "Dismissing sends nothing")
    }

    func testNPSSendNeedsAScoreThenSendsScoreAndReasonAndCloses() async throws {
        let probe = PromptProbe()
        let model = self.model(.nps, probe: probe)
        let (window, host) = self.host(model)
        defer { window.close() }
        XCTAssertFalse(model.canSend)
        try self.press("pichi-survey-send", in: host)
        await Task.yield()
        XCTAssertTrue(probe.sent.isEmpty, "Send does nothing before a score is picked")

        try self.press("pichi-survey-score-9", in: host)
        model.text = "Works offline"
        self.settle(host)
        XCTAssertTrue(model.canSend)
        let sent = self.expectation(description: "answer sent")
        probe.sentExpectation = sent
        try self.press("pichi-survey-send", in: host)
        await self.fulfillment(of: [sent], timeout: 5)
        for _ in 0..<20 where !model.closed { await Task.yield() }
        XCTAssertEqual(probe.sent, [PichiSurveyAnswer(prompt: .nps, score: 9, text: "Works offline")])
        XCTAssertTrue(model.closed)
        XCTAssertEqual(probe.closed, 1)
        XCTAssertTrue(probe.reported.isEmpty)
    }

    func testCrashPromptSendsTheDescriptionAndKeepsItWhenDeliveryFails() async throws {
        let probe = PromptProbe()
        probe.failure = FeedbackClient.Failure.connection
        let model = self.model(.crash, probe: probe)
        let (window, host) = self.host(model)
        defer { window.close() }
        XCTAssertNil(AccessibilityTree.element("pichi-survey-score-5", under: host), "The crash question has no score")
        model.text = "Exporting a meeting"
        self.settle(host)
        let attempted = self.expectation(description: "answer attempted")
        probe.sentExpectation = attempted
        try self.press("pichi-survey-send", in: host)
        await self.fulfillment(of: [attempted], timeout: 5)
        probe.sentExpectation = nil
        for _ in 0..<20 where model.error == nil { await Task.yield() }
        XCTAssertEqual(probe.sent.map(\.text), ["Exporting a meeting"])
        XCTAssertEqual(model.error, FeedbackClient.Failure.connection.localizedDescription)
        XCTAssertFalse(model.closed, "A failed send keeps the prompt and the text")
        XCTAssertEqual(model.text, "Exporting a meeting")
        XCTAssertEqual(probe.reported.count, 1)

        probe.failure = nil
        await model.submit()
        XCTAssertNil(model.error)
        XCTAssertTrue(model.closed)
        XCTAssertEqual(probe.sent.count, 2)
    }

    func testLongAnswerExplainsWhySendIsUnavailableAndCanBeShortenedInPlace() async throws {
        let probe = PromptProbe()
        let model = self.model(.crash, probe: probe)
        let (window, host) = self.host(model)
        defer { window.close() }
        let limit = FeedbackSubmission.messageLimit
        let warning = AppLocalization.text("Please shorten your message before sending.")
        let counter = "pichi-survey-limit"
        model.text = String(repeating: "a", count: limit * 8 / 10)
        self.settle(host)
        XCTAssertNil(AccessibilityTree.element(counter, under: host))

        model.text += "a"
        self.settle(host)
        XCTAssertNotNil(AccessibilityTree.element(counter, under: host))
        XCTAssertFalse(AccessibilityTree.texts(under: host).contains { $0.contains(warning) })
        model.text = String(repeating: "a", count: limit + 1)
        self.settle(host)
        XCTAssertTrue(AccessibilityTree.texts(under: host).contains { $0.contains(warning) })
        XCTAssertTrue(AccessibilityTree.texts(under: host).contains("\(limit + 1) / \(limit)"))
        XCTAssertFalse(model.canSend)
        try self.press("pichi-survey-send", in: host)
        await Task.yield()
        XCTAssertTrue(probe.sent.isEmpty)
        XCTAssertFalse(model.closed)

        model.text.removeLast()
        self.settle(host)
        XCTAssertFalse(AccessibilityTree.texts(under: host).contains { $0.contains(warning) })
        XCTAssertTrue(model.canSend)
        let sent = self.expectation(description: "shortened answer sent")
        probe.sentExpectation = sent
        try self.press("pichi-survey-send", in: host)
        await self.fulfillment(of: [sent], timeout: 5)
        XCTAssertEqual(probe.sent.map(\.text), [String(repeating: "a", count: limit)])
    }

    func testCancelledSendStaysOpenWithoutAnError() async {
        let probe = PromptProbe()
        probe.failure = CancellationError()
        let model = self.model(.crash, probe: probe)
        model.text = "Typing"
        await model.submit()
        XCTAssertNil(model.error)
        XCTAssertFalse(model.closed)
        XCTAssertTrue(probe.reported.isEmpty)
        model.close()
        model.close()
        XCTAssertEqual(probe.closed, 1, "Closing twice reports one close")
        await model.submit()
        XCTAssertEqual(probe.sent.count, 1, "A closed prompt sends nothing")
    }

    func testPromptRendersInBothLanguagesAndThemes() {
        let originalLanguage = getenv("PICHI_INTERFACE_LANGUAGE").map { String(cString: $0) }
        defer {
            if let originalLanguage { setenv("PICHI_INTERFACE_LANGUAGE", originalLanguage, 1) } else { unsetenv("PICHI_INTERFACE_LANGUAGE") }
        }
        for language in [PichiInterfaceLanguage.english, .russian] {
            setenv("PICHI_INTERFACE_LANGUAGE", language.rawValue, 1)
            for theme in [AppTheme.light, AppTheme.dark] {
                for prompt in [PichiSurveyPrompt.nps, .crash] {
                    let view = NSHostingView(rootView: PichiSurveyPromptView(model: PichiSurveyPromptModel(prompt: prompt)).appTheme(theme))
                    XCTAssertEqual(view.fittingSize.width, 560, accuracy: 1)
                    XCTAssertGreaterThan(view.fittingSize.height, 0)
                }
            }
        }
        XCTAssertNotEqual(AppLocalization.text("Send", language: .russian, bundle: .main), "Send")
    }

    // MARK: - Presenter

    func testPresenterShowsNothingWhileTheAppIsBusy() async throws {
        let coordinator = self.dueCoordinatorPastLaunchDelay(try self.isolatedDefaults())
        XCTAssertEqual(coordinator.nextPrompt(), .nps)
        let conditions = PresenterConditions()
        conditions.eligible = false
        let (window, host) = self.hostPresenter(coordinator, conditions: conditions)
        defer { self.closePresenter(window) }
        await self.idle(host, for: 0.3)
        coordinator.crashReportStored(identity: "crash-during-recording")
        await self.idle(host, for: 0.5)
        XCTAssertFalse(coordinator.askedThisLaunch, "No prompt during onboarding, a recording or processing")
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(coordinator.nextPrompt(), .crash, "The crash question waits for a free moment")
    }

    /// Hosts the production presenter in an off-screen window, eligible unless the conditions say otherwise.
    private func hostPresenter(
        _ coordinator: PichiSurveyCoordinator,
        conditions: PresenterConditions,
        settleDelay: Duration = .zero
    ) -> (NSWindow, NSView) {
        PichiHostedAccessibility.turnOn(for: self)
        let root = PresenterHost(conditions: conditions, coordinator: coordinator, settleDelay: settleDelay).appTheme(.light)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func closePresenter(_ window: NSWindow) {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.close()
    }

    /// Runs the main loop until the condition holds or the timeout passes.
    private func waitUntil(_ host: NSView, timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            self.settle(host)
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// Lets the presenter run for a while, to show that nothing happens.
    private func idle(_ host: NSView, for seconds: TimeInterval) async {
        _ = await self.waitUntil(host, timeout: seconds) { false }
    }

    private func dueCoordinatorPastLaunchDelay(_ defaults: UserDefaults) -> PichiSurveyCoordinator {
        let clock = Clock(self.start)
        let coordinator = self.dueCoordinator(clock, defaults: defaults)
        clock.advance(seconds: PichiSurveyCoordinator.npsLaunchDelay)
        return coordinator
    }

    func testPresenterAsksNPSWhenTheLaunchDelayEndsWhileTheWindowIsOpen() async throws {
        let defaults = try self.isolatedDefaults()
        defaults.set(Date().addingTimeInterval(-8 * 86400), forKey: PichiSurveySchedule.clockStartKey)
        defaults.set(PichiSurveySchedule.minimumRecordings, forKey: PichiSurveySchedule.recordingCountKey)
        let coordinator = PichiSurveyCoordinator(schedule: PichiSurveySchedule(defaults: defaults), launchDelay: 1.5, isOffered: { _ in true })
        XCTAssertNotNil(coordinator.npsLaunchDelayEnds)
        let (window, host) = self.hostPresenter(coordinator, conditions: PresenterConditions())
        defer { self.closePresenter(window) }
        self.settle(host)
        XCTAssertNil(window.attachedSheet, "NPS waits for the launch delay")
        XCTAssertFalse(coordinator.askedThisLaunch)

        let shown = await self.waitUntil(host) { window.attachedSheet != nil }
        XCTAssertTrue(shown, "Nothing else happens when the delay ends, so the presenter checks again then")
        XCTAssertTrue(coordinator.askedThisLaunch)
        XCTAssertNotNil(coordinator.schedule.npsShownAt)
        let sheet = try XCTUnwrap(window.attachedSheet?.contentView)
        let scores = await self.waitUntil(sheet) { AccessibilityTree.element("pichi-survey-score-9", under: sheet) != nil }
        XCTAssertTrue(scores, "The sheet is the NPS question")
    }

    func testPresenterAsksAboutACrashReportedWhileTheWindowIsOpen() async throws {
        let coordinator = PichiSurveyCoordinator(schedule: self.schedule(Clock(self.start), defaults: try self.isolatedDefaults()), isOffered: { _ in true })
        let (window, host) = self.hostPresenter(coordinator, conditions: PresenterConditions())
        defer { self.closePresenter(window) }
        await self.idle(host, for: 0.2)
        XCTAssertNil(window.attachedSheet)

        coordinator.crashReportStored(identity: "crash-while-open")
        let shown = await self.waitUntil(host) { window.attachedSheet != nil }
        XCTAssertTrue(shown, "The crash question opens once the report is stored")
        XCTAssertTrue(coordinator.askedThisLaunch)
        XCTAssertFalse(coordinator.pendingCrash)
        let sheet = try XCTUnwrap(window.attachedSheet?.contentView)
        let text = await self.waitUntil(sheet) { AccessibilityTree.element("pichi-survey-text", under: sheet) != nil }
        XCTAssertTrue(text)
        XCTAssertNil(AccessibilityTree.element("pichi-survey-score-5", under: sheet), "The crash question has no score")
        XCTAssertNil(coordinator.schedule.npsShownAt)
    }

    func testPresenterDoesNotOpenWhenARecordingStartsWhileSettling() async throws {
        let coordinator = self.dueCoordinatorPastLaunchDelay(try self.isolatedDefaults())
        let conditions = PresenterConditions()
        conditions.eligible = false
        let (window, host) = self.hostPresenter(coordinator, conditions: conditions, settleDelay: .milliseconds(400))
        defer { self.closePresenter(window) }
        self.settle(host)
        conditions.eligible = true
        self.settle(host)
        conditions.eligible = false
        await self.idle(host, for: 1)
        XCTAssertNil(window.attachedSheet, "The settle step checks the current state, not the one it started with")
        XCTAssertFalse(coordinator.askedThisLaunch)

        conditions.eligible = true
        let shown = await self.waitUntil(host) { window.attachedSheet != nil }
        XCTAssertTrue(shown, "The question waits for the next free moment")
        XCTAssertEqual(coordinator.schedule.npsShownAt, self.start.addingTimeInterval(8 * 86400 + PichiSurveyCoordinator.npsLaunchDelay))
    }

    func testPresenterOpensWhenDictationProcessingFinishes() async throws {
        let notch = NotchContentState.shared
        let wasProcessing = notch.isProcessing
        defer { notch.isProcessing = wasProcessing }
        notch.isProcessing = true
        let coordinator = self.dueCoordinatorPastLaunchDelay(try self.isolatedDefaults())
        let (window, host) = self.hostPresenter(coordinator, conditions: PresenterConditions())
        defer { self.closePresenter(window) }
        await self.idle(host, for: 0.3)
        XCTAssertNil(window.attachedSheet, "No question while a dictation is processed")
        XCTAssertFalse(coordinator.askedThisLaunch)

        notch.isProcessing = false
        let shown = await self.waitUntil(host) { window.attachedSheet != nil }
        XCTAssertTrue(shown, "The end of processing is a free moment too")
        XCTAssertTrue(coordinator.askedThisLaunch)
    }

    func testRecordingStartedWhileTheQuestionIsOpenClosesItWithoutCountingIt() async throws {
        let coordinator = self.dueCoordinatorPastLaunchDelay(try self.isolatedDefaults())
        let conditions = PresenterConditions()
        let (window, host) = self.hostPresenter(coordinator, conditions: conditions)
        defer { self.closePresenter(window) }
        let shown = await self.waitUntil(host) { window.attachedSheet != nil }
        XCTAssertTrue(shown)
        XCTAssertTrue(coordinator.askedThisLaunch)
        XCTAssertNotNil(coordinator.schedule.npsShownAt)

        // A meeting recording started with the global shortcut: nothing was pressed in the sheet, so nothing is sent.
        conditions.eligible = false
        let closed = await self.waitUntil(host) { window.attachedSheet == nil }
        XCTAssertTrue(closed, "The question closes when a recording starts")
        XCTAssertFalse(coordinator.askedThisLaunch, "An interrupted question was not answered or dismissed")
        XCTAssertNil(coordinator.schedule.npsShownAt, "The 180-day wait does not start")
        XCTAssertEqual(coordinator.nextPrompt(), .nps)

        conditions.eligible = true
        let again = await self.waitUntil(host) { window.attachedSheet != nil }
        XCTAssertTrue(again, "Asked again once the recording is over")
        XCTAssertTrue(coordinator.askedThisLaunch)
    }

    func testDictationLeavesAnUntouchedQuestionOpenForItsWords() async throws {
        let notch = NotchContentState.shared
        let wasProcessing = notch.isProcessing
        defer { notch.isProcessing = wasProcessing }
        let coordinator = self.dueCoordinatorPastLaunchDelay(try self.isolatedDefaults())
        let conditions = PresenterConditions()
        let (window, host) = self.hostPresenter(coordinator, conditions: conditions)
        defer { self.closePresenter(window) }
        let shown = await self.waitUntil(host) { window.attachedSheet != nil }
        XCTAssertTrue(shown)

        conditions.dictating = true
        conditions.eligible = false
        await self.idle(host, for: 0.5)
        XCTAssertNotNil(window.attachedSheet, "The first words may be the answer")

        // The shortcut is released; the words reach the field only when their processing ends.
        notch.isProcessing = true
        conditions.dictating = false
        conditions.eligible = true
        await self.idle(host, for: 0.5)
        XCTAssertNotNil(window.attachedSheet, "The dictated words still need the field")
        XCTAssertTrue(coordinator.askedThisLaunch)
        XCTAssertNotNil(coordinator.schedule.npsShownAt)
    }

    func testDictatingTheReasonKeepsTheStartedAnswerOpen() async throws {
        let coordinator = self.dueCoordinatorPastLaunchDelay(try self.isolatedDefaults())
        let conditions = PresenterConditions()
        let (window, host) = self.hostPresenter(coordinator, conditions: conditions)
        defer { self.closePresenter(window) }
        let shown = await self.waitUntil(host) { window.attachedSheet != nil }
        XCTAssertTrue(shown)
        let sheet = try XCTUnwrap(window.attachedSheet?.contentView)
        let scores = await self.waitUntil(sheet) { AccessibilityTree.element("pichi-survey-score-9", under: sheet) != nil }
        XCTAssertTrue(scores)
        try self.press("pichi-survey-score-9", in: sheet)

        // The dictation shortcut, with the cursor in the reason field.
        conditions.eligible = false
        await self.idle(host, for: 0.5)
        XCTAssertNotNil(window.attachedSheet, "Dictating the reason must not close the question")
        XCTAssertTrue(coordinator.askedThisLaunch)
        XCTAssertNotNil(coordinator.schedule.npsShownAt)
    }
}

/// What ContentView tells the presenter, changed by a test as a recording would.
private final class PresenterConditions: ObservableObject {
    @Published var eligible = true
    @Published var dictating = false
}

/// The production presenter on a plain view. An off-screen window of the test host is never the key
/// window of an active app, so the window counts as the frontmost one while it is on screen.
private struct PresenterHost: View {
    @ObservedObject var conditions: PresenterConditions
    let coordinator: PichiSurveyCoordinator
    let settleDelay: Duration

    var body: some View {
        Color.clear.frame(width: 320, height: 200)
            .modifier(PichiSurveyPresenter(
                isEligible: self.conditions.eligible,
                isDictating: self.conditions.dictating,
                coordinator: self.coordinator,
                settleDelay: self.settleDelay,
                isFrontmost: { $0.isVisible }
            ))
    }
}

private final class SurveyBatchProtocol: URLProtocol {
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
