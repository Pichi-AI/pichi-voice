import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

@MainActor
final class PichiMeetingRatingPromptTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// What the prompt asks of the system, controlled by the test.
    private final class Conditions {
        var screenBusy = false
        var mainWindowInUse = false
        var screenChecks = 0
        var opened: [MeetingSessionID] = []
        var sent: [PichiMeetingRatingAnswer] = []
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let name = "PichiMeetingRatingPromptTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        self.addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func meeting(endedSecondsAgo seconds: TimeInterval = 60) -> MeetingSession {
        let ended = self.now.addingTimeInterval(-seconds)
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom,
                title: "Test",
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")
            ),
            startedAt: ended.addingTimeInterval(-3600),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil)
        )
        session.state = .completed
        session.endedAt = ended
        return session
    }

    private func model(_ session: MeetingSession, defaults: UserDefaults, conditions: Conditions) -> PichiMeetingRatingModel {
        let now = self.now
        return PichiMeetingRatingModel(
            session: session,
            schedule: PichiMeetingRatingSchedule(defaults: defaults, now: { now }),
            isOffered: true,
            registeredModuleIDs: [],
            sender: { conditions.sent.append($0) },
            log: { _ in },
            reportError: { _ in }
        )
    }

    private func controller(
        _ conditions: Conditions,
        defaults: UserDefaults,
        autoDismissDelay: Duration = .seconds(60),
        thanksDelay: Duration = .seconds(60)
    ) -> PichiMeetingRatingPromptController {
        let now = self.now
        let controller = PichiMeetingRatingPromptController(
            makeModel: { session in
                PichiMeetingRatingModels.model(for: session) { self.model($0, defaults: defaults, conditions: conditions) }
            },
            isScreenBusy: {
                conditions.screenChecks += 1
                return conditions.screenBusy
            },
            isMainWindowInUse: { conditions.mainWindowInUse },
            autoDismissDelay: autoDismissDelay,
            thanksDelay: thanksDelay,
            now: { now }
        )
        controller.onOpenRecording = { conditions.opened.append($0) }
        self.addTeardownBlock { @MainActor in controller.hide() }
        return controller
    }

    private func finish(_ session: MeetingSession, in controller: PichiMeetingRatingPromptController) {
        controller.stateChanged(.recording(session.id), completed: nil)
        controller.stateChanged(.stopping(session.id), completed: nil)
        controller.stateChanged(.processing(session.id, .pending), completed: nil)
        controller.stateChanged(.completed(session.id), completed: session)
    }

    private func waitForPresentation(_ controller: PichiMeetingRatingPromptController, _ expected: Bool) async {
        let changed = self.expectation(description: "presented=\(expected)")
        changed.assertForOverFulfill = false
        let subscription = controller.$isPresented.sink { if $0 == expected { changed.fulfill() } }
        await self.fulfillment(of: [changed], timeout: 5)
        subscription.cancel()
        await Task.yield()
    }

    /// Lets the presentation step run after its screen check, to show that nothing opens.
    private func settlePresentation() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// The controller reads model changes on the next turn of the main queue.
    private func mainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func press(_ identifier: String, in host: NSView, file: StaticString = #filePath, line: UInt = #line) throws {
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        let element = try XCTUnwrap(AccessibilityTree.element(identifier, under: host), "No \(identifier) control", file: file, line: line)
        AccessibilityTree.press(element)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    // MARK: - When it opens

    func testOnlyTheFirstTranscriptOfARecordingFromThisLaunchCounts() {
        let id = UUID()
        var trigger = PichiMeetingRatingTrigger()
        XCTAssertNil(trigger.finishedRecording(.processing(id, .pending)))
        XCTAssertNil(trigger.finishedRecording(.completed(id)), "A retry of an older meeting")
        for recording in [MeetingCoordinatorState.recording(id), .recordingDegraded(id)] {
            XCTAssertNil(trigger.finishedRecording(recording))
            XCTAssertNil(trigger.finishedRecording(.stopping(id)))
            XCTAssertNil(trigger.finishedRecording(.processing(id, .pending)))
            XCTAssertEqual(trigger.finishedRecording(.completed(id)), id)
            XCTAssertNil(trigger.finishedRecording(.completed(id)), "Reported once")
        }
        XCTAssertNil(trigger.finishedRecording(.recording(id)))
        XCTAssertNil(trigger.finishedRecording(.interrupted(id)))
        XCTAssertNil(trigger.finishedRecording(.completed(id)), "A later retry of an interrupted recording")
        XCTAssertNil(trigger.finishedRecording(.recording(id)))
        XCTAssertNil(trigger.finishedRecording(.completed(UUID())), "Another meeting")
    }

    func testOpensAboveOtherAppsWhenTheTranscriptIsReady() async throws {
        let controller = self.controller(Conditions(), defaults: try self.isolatedDefaults())
        let session = self.meeting()
        controller.stateChanged(.recording(session.id), completed: nil)
        controller.stateChanged(.processing(session.id, .pending), completed: nil)
        await self.settlePresentation()
        XCTAssertFalse(controller.isPresented, "Nothing is asked before the transcript is ready")

        controller.stateChanged(.completed(session.id), completed: session)
        await self.waitForPresentation(controller, true)
        let panel = try XCTUnwrap(controller.panel)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.level, .floating)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertEqual(panel.frame.width, PichiMeetingRatingPromptController.width, accuracy: 1)
        XCTAssertEqual(panel.frame.height, try XCTUnwrap(panel.contentView).fittingSize.height, accuracy: 1)
    }

    func testStaysClosedForALateTranscriptABusyScreenOrTheOpenRow() async throws {
        let late = Conditions()
        let lateController = self.controller(late, defaults: try self.isolatedDefaults())
        self.finish(self.meeting(endedSecondsAgo: 601), in: lateController)
        await self.settlePresentation()
        XCTAssertFalse(lateController.isPresented)
        XCTAssertEqual(late.screenChecks, 0)

        let busy = Conditions()
        busy.screenBusy = true
        let busyController = self.controller(busy, defaults: try self.isolatedDefaults())
        self.finish(self.meeting(), in: busyController)
        await self.settlePresentation()
        XCTAssertEqual(busy.screenChecks, 1)
        XCTAssertFalse(busyController.isPresented)

        let open = Conditions()
        open.mainWindowInUse = true
        let openController = self.controller(open, defaults: try self.isolatedDefaults())
        let session = self.meeting()
        openController.rowAppeared(session.id)
        self.finish(session, in: openController)
        await self.settlePresentation()
        XCTAssertEqual(open.screenChecks, 1)
        XCTAssertFalse(openController.isPresented)
    }

    func testARowBehindAnotherAppDoesNotKeepTheQuestionClosed() async throws {
        let conditions = Conditions()
        let controller = self.controller(conditions, defaults: try self.isolatedDefaults())
        let session = self.meeting()
        controller.rowAppeared(session.id)
        self.finish(session, in: controller)
        await self.waitForPresentation(controller, true)

        conditions.mainWindowInUse = true
        controller.rowAppeared(session.id)
        XCTAssertFalse(controller.isPresented, "The row in front replaces the window")
    }

    func testShowingTheRowInFrontClosesTheWindow() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let conditions = Conditions()
        let defaults = try self.isolatedDefaults()
        let controller = self.controller(conditions, defaults: defaults)
        let session = self.meeting()
        self.finish(session, in: controller)
        await self.waitForPresentation(controller, true)

        conditions.mainWindowInUse = true
        let host = NSHostingView(rootView: PichiMeetingRatingView(
            session: session,
            makeModel: { _ in self.model(session, defaults: defaults, conditions: conditions) },
            prompt: controller
        ).appTheme(.dark))
        host.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        await self.waitForPresentation(controller, false)
        XCTAssertNotNil(AccessibilityTree.element("pichi-meeting-rating-good", under: host))
    }

    // MARK: - How it closes

    func testANewRecordingClosesIt() async throws {
        let defaults = try self.isolatedDefaults()
        let controller = self.controller(Conditions(), defaults: defaults)
        let session = self.meeting()
        self.finish(session, in: controller)
        await self.waitForPresentation(controller, true)
        controller.stateChanged(.preparing(UUID()), completed: session)
        XCTAssertFalse(controller.isPresented)
        XCTAssertNil(controller.panel)
    }

    func testClosesItselfAndTheMeetingCanStillBeRated() async throws {
        let conditions = Conditions()
        let defaults = try self.isolatedDefaults()
        let controller = self.controller(conditions, defaults: defaults, autoDismissDelay: .milliseconds(50))
        let session = self.meeting()
        self.finish(session, in: controller)
        await self.waitForPresentation(controller, true)
        await self.waitForPresentation(controller, false)
        XCTAssertTrue(conditions.sent.isEmpty)
        XCTAssertEqual(self.model(session, defaults: defaults, conditions: conditions).phase, .asking)
    }

    func testNotNowKeepsTheRowAndSendsNothing() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let conditions = Conditions()
        let defaults = try self.isolatedDefaults()
        let controller = self.controller(conditions, defaults: defaults)
        let session = self.meeting()
        self.finish(session, in: controller)
        await self.waitForPresentation(controller, true)
        try self.press("pichi-meeting-rating-dismiss", in: XCTUnwrap(controller.panel?.contentView))
        XCTAssertFalse(controller.isPresented)
        XCTAssertTrue(conditions.sent.isEmpty)
        XCTAssertEqual(self.model(session, defaults: defaults, conditions: conditions).phase, .asking)
    }

    func testOpenRecordingClosesTheWindowAndOpensThatRecording() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let conditions = Conditions()
        let controller = self.controller(conditions, defaults: try self.isolatedDefaults())
        let session = self.meeting()
        self.finish(session, in: controller)
        await self.waitForPresentation(controller, true)
        try self.press("pichi-meeting-rating-open", in: XCTUnwrap(controller.panel?.contentView))
        XCTAssertFalse(controller.isPresented)
        XCTAssertEqual(conditions.opened, [session.id])
    }

    /// The request posted first would find the main window still behind, or on another page.
    func testOpeningARecordingShowsTheMeetingPageAndThenAsksForThatRecording() throws {
        let controller = self.controller(Conditions(), defaults: try self.isolatedDefaults())
        var steps: [String] = []
        controller.connectRecordingPage { steps.append("page") }
        let observer = NotificationCenter.default.addObserver(forName: .appNavigationRequested, object: nil, queue: nil) { _ in
            steps.append("request")
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertEqual(steps, [], "Connecting opens nothing")

        let id = MeetingSessionID()
        controller.onOpenRecording?(id)
        XCTAssertEqual(steps, ["page", "request"])
        XCTAssertEqual(AppNavigationRouter.shared.consumePendingDestination()?.meetingRoute, .meeting(id))
    }

    func testOnlyTheMeetingDestinationsNameWhatTheMeetingPageShows() {
        let id = MeetingSessionID()
        XCTAssertEqual(AppNavigationDestination.meeting(id).meetingRoute, .meeting(id))
        XCTAssertEqual(AppNavigationDestination.meetingHome.meetingRoute, .home)
        for destination in [AppNavigationDestination.aiEnhancements, .history, .dictationShortcuts, .meetingTranscription, .feedback] {
            XCTAssertNil(destination.meetingRoute, "\(destination)")
        }
    }

    /// The main window may still be closed when the person asks for the recording: the request waits for it, once.
    func testTheRequestedRecordingWaitsForTheWindow() {
        let id = MeetingSessionID()
        AppNavigationRouter.shared.request(.meeting(id))
        guard case let .meeting(requested)? = AppNavigationRouter.shared.consumePendingDestination() else {
            return XCTFail("The request must name the recording")
        }
        XCTAssertEqual(requested, id)
        XCTAssertNil(AppNavigationRouter.shared.consumePendingDestination())
    }

    func testRatingInTheWindowAlsoAnswersTheRowAndThenCloses() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let conditions = Conditions()
        let defaults = try self.isolatedDefaults()
        let controller = self.controller(conditions, defaults: defaults, thanksDelay: .milliseconds(50))
        let session = self.meeting()
        self.finish(session, in: controller)
        await self.waitForPresentation(controller, true)
        let row = PichiMeetingRatingModels.model(for: session) { _ in
            XCTFail("The row must use the state of the window")
            return self.model(session, defaults: defaults, conditions: conditions)
        }
        XCTAssertTrue(row === controller.model)

        let content = try XCTUnwrap(controller.panel?.contentView)
        let height = try XCTUnwrap(controller.panel?.frame.height)
        let top = try XCTUnwrap(controller.panel?.frame.maxY)
        try self.press("pichi-meeting-rating-bad", in: content)
        XCTAssertEqual(row.rating, .bad)
        await self.mainQueueTurn()
        XCTAssertNil(AccessibilityTree.element("pichi-meeting-rating-open", under: content), "A chosen rating leaves only the comment and Send")
        XCTAssertGreaterThan(try XCTUnwrap(controller.panel?.frame.height), height, "The comment needs room")
        XCTAssertEqual(try XCTUnwrap(controller.panel?.frame.maxY), top, accuracy: 1)

        row.comment = "Words are missing"
        try self.press("pichi-meeting-rating-send", in: content)
        await self.waitForPresentation(controller, false)
        XCTAssertEqual(conditions.sent.map(\.rating), [.bad])
        XCTAssertEqual(conditions.sent.map(\.comment), ["Words are missing"])
        XCTAssertEqual(row.phase, .thanked)
        XCTAssertEqual(self.model(session, defaults: defaults, conditions: conditions).phase, .hidden)
    }

    func testAChosenRatingKeepsTheWindowOpen() async throws {
        let controller = self.controller(Conditions(), defaults: try self.isolatedDefaults(), autoDismissDelay: .milliseconds(300))
        self.finish(self.meeting(), in: controller)
        await self.waitForPresentation(controller, true)
        controller.model?.choose(.bad)
        let closed = self.expectation(description: "closed")
        closed.isInverted = true
        let subscription = controller.$isPresented.sink { if !$0 { closed.fulfill() } }
        await self.fulfillment(of: [closed], timeout: 0.8)
        subscription.cancel()
        XCTAssertTrue(controller.isPresented)
    }
}
