@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: the meeting page as merged with the parent's navigation. It loads history from a temporary store,
/// opens meetings by route, returns home, resumes a summary's meeting, deletes from a row menu, links a
/// recording to a calendar event and stops it. Capture, processing and the calendar are doubles.
@MainActor
final class PichiMeetingPageUITests: XCTestCase {
    private final class RouteModel: ObservableObject {
        @Published var route: MeetingRoute?
    }

    /// The page below the window's toolbar, which holds the page's own actions.
    private struct Page: View {
        static let toolbarHeight: CGFloat = 44

        @ObservedObject var model: RouteModel
        let coordinator: MeetingSessionCoordinator
        let asrService: ASRService
        let history: MeetingHistorySnapshot
        let resuming: MeetingSessionID?
        let toolbar = FluidPageToolbarStore()

        var body: some View {
            VStack(spacing: 0) {
                HStack { FluidPageToolbarActions(store: self.toolbar, page: .meetingTranscription) }
                    .frame(maxWidth: .infinity, minHeight: Self.toolbarHeight, maxHeight: Self.toolbarHeight, alignment: .trailing)
                MeetingTranscriptionView(coordinator: self.coordinator, asrService: self.asrService, historySnapshot: self.history,
                                         requestedRoute: self.$model.route, resumingSummarySessionID: self.resuming,
                                         onOpenVoiceEngine: {}, onOpenSettings: { _ in })
                    .environment(\.fluidPageToolbarStore, self.toolbar)
                    .environment(\.fluidPageToolbarPage, .meetingTranscription)
            }
            // Page changes swap screens at once; an off-screen window may never finish a transition.
            .transaction { $0.disablesAnimations = true; $0.animation = nil }
        }
    }

    private final class SectionModel: ObservableObject {
        @Published var section = SidebarItem.meetingTranscription
    }

    /// The page as the main window holds it: another section takes it out of the window, and the way back puts it in again.
    private struct MainWindow: View {
        @ObservedObject var sections: SectionModel
        let page: Page

        var body: some View {
            AppPageHost(page: self.sections.section,
                        inputs: AppPageInputs(colorScheme: .light, accentColor: .brand, customAccentColorHex: nil, accessibilityEnabled: true, isSettingsPresented: false),
                        prewarmPages: [], canPrewarm: { false }) { section, _ in
                section == .meetingTranscription ? AnyView(self.page) : AnyView(Text(verbatim: "Another section"))
            }
        }
    }

    private final class LoadCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { self.lock.withLock { self.value += 1 } }
        var count: Int { self.lock.withLock { self.value } }
    }

    private struct Fixture {
        let store: MeetingSessionStore
        let capture: PichiMeetingUIStubCapture
        let processing: PichiMeetingUIStubProcessing
        let coordinator: MeetingSessionCoordinator
        let history: MeetingHistorySnapshot
        let loads: LoadCounter
        let planning: MeetingSession
        let failed: MeetingSession
    }

    private var profile: PichiMeetingGuestProfile?
    private var calendarSettings: (enabled: Bool, dismissed: Bool)?
    private var previousNotes: MeetingNotesModel?
    private var directory: URL?
    private var watchdog: PichiModalWatchdog?
    private var coordinators: [MeetingSessionCoordinator] = []

    override func setUp() async throws {
        try await super.setUp()
        self.profile = try PichiMeetingGuestProfile(composingAccount: true)
        // The list reads Apple Calendar's status for its prompt; keep the prompt out of the way.
        self.calendarSettings = (SettingsStore.shared.meetingCalendarEnabled, SettingsStore.shared.meetingCalendarPromptDismissed)
        SettingsStore.shared.meetingCalendarEnabled = false
        SettingsStore.shared.meetingCalendarPromptDismissed = true
        self.previousNotes = AppServices.shared.meetingNotes
        AppServices.shared.meetingNotes = nil
        self.watchdog = PichiModalWatchdog()
    }

    override func tearDown() async throws {
        self.watchdog?.stop()
        // A test that failed mid-recording leaves capture running; stop it so it ends with the test.
        for coordinator in self.coordinators where coordinator.isRecording {
            _ = try? await coordinator.stopAndTranscribe()
        }
        self.coordinators = []
        AppServices.shared.meetingNotes = self.previousNotes
        if let settings = self.calendarSettings {
            SettingsStore.shared.meetingCalendarEnabled = settings.enabled
            SettingsStore.shared.meetingCalendarPromptDismissed = settings.dismissed
        }
        self.profile?.restore()
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    private func makeFixture(calendar: PichiMeetingUIFakeCalendar? = nil,
                             beforeReading: @escaping @Sendable (MeetingSessionID) async throws -> Void = { _ in }) async throws -> Fixture {
        let directory = PichiMeetingUIFixtures.temporaryDirectory("PichiMeetingPageUITests")
        self.directory = directory
        let store = MeetingSessionStore(rootDirectory: directory)
        var planning = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.session("Planning", state: .completed, startedAt: Date().addingTimeInterval(-3600))))
        var failed = PichiMeetingUIFixtures.session("Follow-up", state: .failed, startedAt: Date().addingTimeInterval(-7200))
        failed.notes = "Follow up"
        // The app's profile store records the guest as owner; this bare store compares owners exactly.
        planning.profileOwnership = .guest
        failed.profileOwnership = .guest
        try await store.create(planning)
        try await store.create(failed)
        let capture = PichiMeetingUIStubCapture()
        let microphone = PichiMeetingUICoordinators.microphoneTrack()
        capture.startResult = MeetingCaptureStartResult(tracks: [microphone], firstPresentationTime: nil)
        capture.stopResult = MeetingCaptureStopResult(tracks: [microphone], stoppedAt: Date())
        let processing = PichiMeetingUIStubProcessing()
        let coordinator = try PichiMeetingUICoordinators.make(store: store, capture: capture, processing: processing, calendar: calendar)
        self.coordinators.append(coordinator)
        let loads = LoadCounter()
        // The reads of the app: a list without transcripts, and the transcript of the meeting that is open.
        let history = MeetingHistorySnapshot(load: {
            loads.increment()
            return try await store.loadHistoryList()
        }, read: {
            try await beforeReading($0)
            return try await store.loadTranscript(id: $0)
        })
        return Fixture(store: store, capture: capture, processing: processing, coordinator: coordinator, history: history, loads: loads,
                       planning: planning, failed: failed)
    }

    private func host(_ fixture: Fixture, model: RouteModel = RouteModel(), resuming: MeetingSessionID? = nil,
                      dark: Bool = false) -> PichiMeetingUIHost {
        let page = Page(model: model, coordinator: fixture.coordinator, asrService: ASRService(), history: fixture.history,
                        resuming: resuming)
        return PichiMeetingUIHost(page, size: NSSize(width: 1000, height: 900), dark: dark)
    }

    /// The home list is the only screen with an editable text field on the page: its search.
    private func isShowingHome(_ host: PichiMeetingUIHost) -> Bool {
        host.descendants(NSTextField.self).contains { $0.isEditable && host.isOnPage($0) }
            && host.descendants(NSTextView.self).allSatisfy { !$0.isEditable || !host.isOnPage($0) }
    }

    /// The setup of a new recording is the only screen with nothing to type into: the list has its search, and a
    /// meeting being recorded or transcribed has its notes. The notes model still holds the meeting shown before it.
    private func isShowingSetup(_ host: PichiMeetingUIHost) -> Bool {
        host.descendants(NSTextField.self).allSatisfy { !$0.isEditable || !host.isOnPage($0) }
            && host.descendants(NSTextView.self).allSatisfy { !$0.isEditable || !host.isOnPage($0) }
    }

    private func isShowingParagraph(_ text: String, in host: PichiMeetingUIHost) -> Bool {
        host.textView(showing: text, editable: false) != nil
    }

    // MARK: - Navigation

    func testPageOpensMeetingsByRouteAndReturnsHome() async throws {
        // Compare the card itself. A randomly placed seasonal particle can cover the sampled pixel.
        let seasonal = SettingsStore.shared.seasonalThemeEnabled
        defer { SettingsStore.shared.seasonalThemeEnabled = seasonal }
        SettingsStore.shared.seasonalThemeEnabled = false
        let fixture = try await self.makeFixture()
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }

        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, "The page opens on the meeting list\n\(host.dump())")
        XCTAssertEqual(Set(fixture.history.sessions.map(\.id)), [fixture.planning.id, fixture.failed.id])
        XCTAssertGreaterThanOrEqual(fixture.loads.count, 1)
        let notes = try XCTUnwrap(AppServices.shared.meetingNotes, "The page registers its notes for profile switches")

        // A requested route opens the meeting and is consumed.
        model.route = .meeting(fixture.planning.id)
        let opened = await host.settle(timeout: 2) { self.isShowingParagraph("Hello there.", in: host) && !self.isShowingHome(host) }
        XCTAssertTrue(opened, "The completed meeting's transcript is shown instead of the list\n\(host.dump())")
        XCTAssertNil(model.route, "The page clears the route it handled")
        XCTAssertEqual(notes.sessionID, fixture.planning.id, "Notes follow the open meeting")
        let card = PichiMeetingUIHost(AppTheme.light.palette.contentBackground, size: NSSize(width: 40, height: 40))
        defer { card.close() }
        await card.settle(timeout: 0.2)
        XCTAssertEqual(try host.rgb(at: NSPoint(x: 6, y: 6)), try card.rgb(at: NSPoint(x: 6, y: 6)), "The meeting has its page's color")

        // Command-[ is the page's Back.
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33), "The bar above the meeting handles Command-[")
        let back = await host.settle(timeout: 2) { self.isShowingHome(host) && !self.isShowingParagraph("Hello there.", in: host) }
        XCTAssertTrue(back, "Back returns to the list\n\(host.dump())")

        // A failed meeting opens with its notes.
        model.route = .meeting(fixture.failed.id)
        let failedNotes = await host.settle(timeout: 2) {
            host.textView(showing: "Follow up", editable: true) != nil && !self.isShowingHome(host)
        }
        XCTAssertTrue(failedNotes, "The failed meeting shows its notes\n\(host.dump())")
        XCTAssertEqual(notes.sessionID, fixture.failed.id)

        // Command-N in the toolbar opens a new recording's setup, which Back leaves for the list.
        host.keyEquivalent("n", keyCode: 45)
        let setup = await host.settle(timeout: 2) {
            host.textView(showing: "Follow up", editable: true) == nil && !self.isShowingHome(host)
        }
        XCTAssertTrue(setup, "New recording leaves the meeting for the setup\n\(host.dump())")
        host.keyEquivalent("[", keyCode: 33)
        let homeAgain = await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertTrue(homeAgain, "Back from the setup returns to the list\n\(host.dump())")

        // Leaving the page releases its notes; returning within the refresh window reuses the loaded history.
        let loads = fixture.loads.count
        await host.settle(timeout: 0.5)
        let settledLoads = fixture.loads.count
        host.window.contentView = NSView()
        await host.settle(timeout: 0.3)
        XCTAssertNil(AppServices.shared.meetingNotes, "A page that left no longer receives profile-switch flushes")
        host.window.contentView = host.view
        let restored = await host.settle(timeout: 2) { AppServices.shared.meetingNotes === notes && self.isShowingHome(host) }
        XCTAssertTrue(restored, "The same notes model returns with the page")
        await host.settle(timeout: 0.8)
        XCTAssertGreaterThanOrEqual(settledLoads, loads)
        XCTAssertEqual(fixture.loads.count, settledLoads, "A quick return skips the history reload")
    }

    /// The toolbar holds what the open screen allows. A meeting being finished offers the next recording and keeps
    /// its settings to itself; a live one offers neither.
    func testToolbarOffersWhatTheOpenScreenAllows() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let newRecording = AppLocalization.text("New recording"), settings = AppBrand.text("FluidMeet settings")
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        func toolbar() -> [String] {
            [newRecording, settings].filter { name in
                host.centers(ofControlsLabelled: name).contains { $0.y > host.view.bounds.height - Page.toolbarHeight }
            }
        }

        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && toolbar() == [settings] }
        XCTAssertTrue(home, "The list has its own Start recording: \(toolbar())")
        model.route = .meeting(fixture.planning.id)
        let opened = await host.settle(timeout: 2) { toolbar() == [newRecording, settings] }
        XCTAssertTrue(opened, "A finished meeting offers both: \(toolbar())")

        fixture.processing.isHeld = true
        let started = try await fixture.coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "Budget call", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        let live = await host.settle(timeout: 3) { AppServices.shared.meetingNotes?.sessionID == started.id && toolbar().isEmpty }
        XCTAssertTrue(live, "A live recording offers neither: \(toolbar())")

        let stop = Task { try await fixture.coordinator.stopAndTranscribe() }
        let offered = await self.offersNewRecording(whileProcessing: started, fixture, in: host)
        XCTAssertTrue(offered, host.dump())
        let finishing = await host.settle(timeout: 2) { toolbar() == [newRecording] }
        XCTAssertTrue(finishing, "A meeting being finished offers the next recording: \(toolbar())")

        fixture.processing.finish()
        _ = try await stop.value
        let result = await host.settle(timeout: 3) { toolbar() == [newRecording, settings] }
        XCTAssertTrue(result, "The result offers both again: \(toolbar())")
    }

    /// Building the list again took most of the way back, and lost the reader's place in it.
    func testTheListStaysBuiltBehindAnOpenMeeting() async throws {
        let fixture = try await self.makeFixture()
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        let search = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable && host.isOnPage($0) })

        model.route = .meeting(fixture.planning.id)
        let opened = await host.settle(timeout: 2) { self.isShowingParagraph("Hello there.", in: host) && !self.isShowingHome(host) }
        XCTAssertTrue(opened, host.dump())
        XCTAssertTrue(search.window === host.window, "The list waits behind the meeting")
        XCTAssertFalse(search.isEnabled, "The list behind a meeting takes no typing")

        // What changed meanwhile is on the list as soon as it is back.
        _ = try await fixture.coordinator.renameSession(sessionID: fixture.failed.id, to: "Renamed behind the meeting")
        await fixture.history.refresh()
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        let back = await host.settle(timeout: 2) { self.isShowingHome(host) && !self.isShowingParagraph("Hello there.", in: host) }
        XCTAssertTrue(back, host.dump())
        let shown = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable && host.isOnPage($0) })
        XCTAssertTrue(shown === search, "Back shows the same list, not a new one")
        XCTAssertTrue(shown.isEnabled)
    }

    /// A page that begins with a meeting does not wait for a list nobody has seen.
    func testAPageThatBeginsWithAMeetingBuildsNoList() async throws {
        let fixture = try await self.makeFixture()
        await fixture.history.refresh()
        let host = self.host(fixture, resuming: fixture.planning.id)
        defer { host.close() }
        let opened = await host.settle(timeout: 3) { AppServices.shared.meetingNotes?.sessionID == fixture.planning.id }
        XCTAssertTrue(opened, host.dump())
        XCTAssertFalse(host.descendants(NSTextField.self).contains { $0.isEditable }, "No search field, so no list\n\(host.dump())")
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        let back = await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertTrue(back, "Back builds the list then\n\(host.dump())")
    }

    func testResumedSummaryOpensItsMeetingAndAMissingOneFallsBackHome() async throws {
        let fixture = try await self.makeFixture()

        // The summary's meeting opens directly, on its summary.
        do {
            let host = self.host(fixture, resuming: fixture.planning.id)
            defer { host.close() }
            let opened = await host.settle(timeout: 3) {
                fixture.history.hasLoaded && AppServices.shared.meetingNotes?.sessionID == fixture.planning.id
            }
            XCTAssertTrue(opened, "The resumed summary's meeting is open\n\(host.dump())")
            XCTAssertFalse(self.isShowingHome(host))
        }

        // A resumed meeting that is gone leaves the page home, and does not open if it appears later.
        let missing = UUID()
        let loads = fixture.loads.count
        let host = self.host(fixture, resuming: missing)
        defer { host.close() }
        // The list shows while the meeting is missing; the page's own history load then drops the route.
        let loaded = await host.settle(timeout: 3) { fixture.loads.count > loads }
        XCTAssertTrue(loaded, "A new page loads the history")
        await host.settle(timeout: 0.6)
        XCTAssertTrue(self.isShowingHome(host), "A missing meeting falls back to the list\n\(host.dump())")
        var late = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.session("Late", state: .completed)), texts: ["Late arrival."])
        late.id = missing
        try await fixture.store.create(late)
        await fixture.history.refresh()
        XCTAssertTrue(fixture.history.sessions.contains { $0.id == missing })
        await host.settle(timeout: 0.6)
        XCTAssertFalse(self.isShowingParagraph("Late arrival.", in: host), "The page stays home")
        XCTAssertTrue(self.isShowingHome(host))
    }

    /// A summary whose model answers only when `end` is called.
    private func heldSummary(of session: MeetingSession) -> (controller: PichiMeetingSummaryController, begin: () async -> Void, end: () -> Void) {
        let entered = expectation(description: "The model is writing")
        let gate = AsyncStream<Void>.makeStream()
        let controller = AppServices.shared.meetingSummaryController(for: session.id, generator: .init { _ in
            entered.fulfill()
            for await _ in gate.stream {}
            throw CancellationError()
        })
        return (controller, {
            controller.summarize(session: session, configuration: .init(
                providerID: "fixture", modelID: "fixture-model", baseURL: "http://127.0.0.1:11434/v1", apiKey: "", language: "ru"))
            await self.fulfillment(of: [entered], timeout: 5)
        }, { controller.cancel(); gate.continuation.finish() })
    }

    /// The meeting that was just recorded is still the recorder's own page when its summary begins.
    func testBackLeavesAJustFinishedMeetingWhileItsSummaryIsWritten() async throws {
        let fixture = try await self.makeFixture()
        fixture.processing.spoken = ["We ship on Friday."]
        let host = self.host(fixture)
        defer { host.close() }
        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        let (_, stop) = try await self.recordAndStop(fixture, title: "Standup")
        fixture.processing.finish()
        let recorded = try await stop.value
        let result = await host.settle(timeout: 3) { self.isShowingParagraph("We ship on Friday.", in: host) }
        XCTAssertTrue(result, host.dump())

        let (controller, begin, end) = self.heldSummary(of: recorded)
        defer { end() }
        await begin()
        XCTAssertEqual(AppServices.shared.activeMeetingSummarySession?.id, recorded.id)
        // The page takes hold of the summary in the next update; nothing on it shows when that is done.
        await host.settle(timeout: 0.5)
        XCTAssertFalse(self.isShowingHome(host), host.dump())
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        let list = await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertTrue(list, "One Back is enough\n\(host.dump())")
        XCTAssertTrue(controller.generating)
        end()
        let ended = await host.settle(timeout: 3) { !controller.generating }
        XCTAssertTrue(ended)
    }

    /// A summary of a long meeting takes minutes. Meanwhile its transcript, the list and the other meetings
    /// can be read, and dictation starts.
    func testEverythingButTheSummarizedWordsStaysFreeWhileASummaryIsWritten() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let (controller, begin, end) = self.heldSummary(of: fixture.planning)
        defer { end() }
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        func press(_ label: String) throws {
            AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(labeled: AppLocalization.text(label), under: host.view), label))
        }
        func isShowingSummary() -> Bool {
            AccessibilityTree.element(labeled: AppLocalization.text("Cancel"), under: host.view) != nil
                && !self.isShowingParagraph("Hello there.", in: host)
        }

        await begin()
        let opened = await host.settle(timeout: 3) { isShowingSummary() }
        XCTAssertTrue(opened, "The page shows the summary that began\n\(host.dump())")

        try press("Transcript")
        let transcript = await host.settle(timeout: 2) { self.isShowingParagraph("Hello there.", in: host) }
        XCTAssertTrue(transcript, "The transcript can be read meanwhile\n\(host.dump())")
        let dictation = try AppServices.shared.asr.acquireExclusiveActivity(.dictation)
        AppServices.shared.asr.releaseExclusiveActivity(dictation)

        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        let list = await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertTrue(list, "The list opens and stays\n\(host.dump())")
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains { $0.contains(AppLocalization.text("Summarizing…")) },
                      "The list says which meeting is being summarized\n\(host.dump())")
        model.route = .meeting(fixture.failed.id)
        let other = await host.settle(timeout: 2) { host.textView(showing: "Follow up", editable: true) != nil }
        XCTAssertTrue(other, "Another meeting opens\n\(host.dump())")
        XCTAssertTrue(controller.generating)

        // Transcription waits for the model, and says so.
        let asr = AppServices.shared.asr
        defer { asr.showError = false }
        try press("Record again")
        let told = await host.settle(timeout: 2) { asr.showError }
        XCTAssertTrue(told, "A button that has to wait says why\n\(host.dump())")
        XCTAssertEqual(asr.errorTitle, "Summary in Progress")

        model.route = .meeting(fixture.planning.id)
        let again = await host.settle(timeout: 2) { isShowingSummary() }
        XCTAssertTrue(again, "The meeting opens on its running summary\n\(host.dump())")
        try press("Cancel")
        end()
        let ended = await host.settle(timeout: 3) { !controller.generating }
        XCTAssertTrue(ended)
        XCTAssertNil(AppServices.shared.activeMeetingSummarySession)
    }

    // MARK: - Reading the transcript

    private actor ReadGate {
        struct Unreadable: Error {}
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var asked: [MeetingSessionID] = []
        private var failures = 0

        func fail(times: Int) { self.failures = times }
        func open() {
            self.isOpen = true
            self.waiting.forEach { $0.resume() }
            self.waiting = []
        }

        func pass(_ id: MeetingSessionID) async throws {
            self.asked.append(id)
            if self.failures > 0 { self.failures -= 1; throw Unreadable() }
            if !self.isOpen { await withCheckedContinuation { self.waiting.append($0) } }
        }
    }

    private func isReading(_ host: PichiMeetingUIHost) -> Bool {
        AccessibilityTree.element("meeting-transcript-reading", under: host.view) != nil
    }

    private func held(_ fixture: Fixture) -> [MeetingSessionID] {
        fixture.history.sessions.filter { !$0.transcriptSegments.isEmpty }.map(\.id)
    }

    /// The page stands at once with a sign that the words are being read, and the words of a meeting that was left
    /// meanwhile never come up in the next one.
    func testAMeetingOpensBeforeItsTranscriptIsReadAndAnotherOneIsNeverShown() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let gate = ReadGate()
        let fixture = try await self.makeFixture(beforeReading: { try await gate.pass($0) })
        var second = PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.session("Second", state: .completed)), texts: ["Something else entirely."])
        second.profileOwnership = .guest
        try await fixture.store.create(second)
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        await host.settle(timeout: 3) { fixture.history.sessions.count == 3 && self.isShowingHome(host) }
        XCTAssertEqual(self.held(fixture), [], "The list holds no transcript")

        model.route = .meeting(fixture.planning.id)
        let begun = await host.settle(timeout: 3) { self.isReading(host) && !self.isShowingHome(host) }
        XCTAssertTrue(begun, AccessibilityTree.describe(host.view))
        XCTAssertEqual(AppServices.shared.meetingNotes?.sessionID, fixture.planning.id, "The rest of the page is there")
        model.route = .meeting(second.id)
        await host.settle(timeout: 2) { AppServices.shared.meetingNotes?.sessionID == second.id }
        XCTAssertTrue(self.isReading(host), AccessibilityTree.describe(host.view))

        await gate.open()
        let shown = await host.settle(timeout: 3) {
            XCTAssertFalse(self.isShowingParagraph("Hello there.", in: host), "The meeting that was left")
            return self.isShowingParagraph("Something else entirely.", in: host)
        }
        XCTAssertTrue(shown, host.dump())
        XCTAssertFalse(self.isReading(host))
        XCTAssertEqual(self.held(fixture), [second.id])

        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertEqual(self.held(fixture), [], "Nobody has a meeting open")
    }

    func testATranscriptThatCannotBeReadSaysSoAndIsReadAgain() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let gate = ReadGate()
        await gate.open()
        await gate.fail(times: 1)
        let fixture = try await self.makeFixture(beforeReading: { try await gate.pass($0) })
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        model.route = .meeting(fixture.planning.id)
        await host.settle(timeout: 3) { AccessibilityTree.element("meeting-transcript-read-again", under: host.view) != nil }
        let again = try XCTUnwrap(AccessibilityTree.element("meeting-transcript-read-again", under: host.view), AccessibilityTree.describe(host.view))
        XCTAssertFalse(self.isReading(host))
        AccessibilityTree.press(again)
        let shown = await host.settle(timeout: 3) { self.isShowingParagraph("Hello there.", in: host) }
        XCTAssertTrue(shown, host.dump())
        let asked = await gate.asked
        XCTAssertEqual(asked, [fixture.planning.id, fixture.planning.id])
        // The stored meeting is as it was.
        let stored = try await fixture.store.loadTranscript(id: fixture.planning.id)
        XCTAssertEqual(stored?.transcriptSegments, fixture.planning.transcriptSegments)
    }

    // MARK: - Search

    /// A meeting found by a word that was said opens on the page of that word and marks it.
    func testAMeetingFoundByAWordOpensWhereItWasSaid() async throws {
        let fixture = try await self.makeFixture()
        let texts = (0..<60).map { $0 == 40 ? "Vera asked for the new budget." : "Number \($0) is about something else." }
        let (review, host, model) = try await self.openReviewWithRoute(texts, fixture)
        defer { host.close() }
        XCTAssertEqual(host.transcript(showing: texts[0])?.searchedRanges, [])
        XCTAssertNil(host.transcript(showing: texts[40]), "It stands on a later page")
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        await host.settle(timeout: 2) { self.isShowingHome(host) }

        let search = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable && host.isOnPage($0) }, host.dump())
        try host.type("Budget", into: search)
        // The words said are looked up a moment after the last letter.
        await host.settle(timeout: 1)
        // One click opens a row, and a second one soon after it would rename the meeting.
        let places = stride(from: host.frameInWindow(search).minY - 10, to: 20, by: -12).map { NSPoint(x: host.view.bounds.width * 0.3, y: $0) }
        host.click(try XCTUnwrap(places.first { (host.contextMenu(at: $0)?.items.count ?? 0) > 3 }, host.dump()))
        func isInView(_ text: NSView?) -> Bool {
            guard let text, let page = text.enclosingScrollView else { return false }
            return host.frameInWindow(page).contains(host.frameInWindow(text))
        }
        await host.settle(timeout: 3) { isInView(host.transcript(showing: texts[40])) }
        let text = try XCTUnwrap(host.transcript(showing: texts[40]), host.dump())
        XCTAssertTrue(isInView(text), "The words are in view")
        XCTAssertEqual(text.searchedRanges, [(texts[40] as NSString).range(of: "budget")])
        XCTAssertNil(host.transcript(showing: texts[0]))
        XCTAssertEqual(host.transcript(showing: texts[41])?.searchedRanges, [])

        // Corrected, a found word is one no more, and the page stays where it is.
        try host.type("plan", into: try await host.openCorrection(of: "budget", in: text))
        host.pressReturn()
        await host.settle(timeout: 3) { host.correctionField == nil && host.transcript(showing: "Vera asked for the new plan.") != nil }
        XCTAssertEqual(host.transcript(showing: "Vera asked for the new plan.")?.searchedRanges, [], host.dump())

        // Nobody has searched the next recording for these words. The correction is shown before it is saved, and a new
        // recording waits for the save.
        let isOffered = await host.settle(timeout: 3) { host.keyEquivalent("n", keyCode: 45) }
        XCTAssertTrue(isOffered, host.dump())
        await host.settle(timeout: 2) { self.isShowingSetup(host) }
        fixture.processing.spoken = ["This is the budget."]
        let (_, stop) = try await self.recordAndStop(fixture, title: "Next call")
        fixture.processing.finish()
        _ = try await stop.value
        await host.settle(timeout: 3) { host.transcript(showing: "This is the budget.") != nil }
        XCTAssertEqual(host.transcript(showing: "This is the budget.")?.searchedRanges, [], host.dump())

        // Opened in another way, the same meeting begins at its beginning.
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        await host.settle(timeout: 2) { self.isShowingHome(host) }
        model.route = .meeting(review.id)
        await host.settle(timeout: 3) { host.transcript(showing: texts[0]) != nil }
        XCTAssertEqual(host.transcript(showing: texts[0])?.searchedRanges, [], host.dump())
    }

    // MARK: - Corrections

    /// A finished meeting whose paragraphs Ada and Grace say in turn, stored word by word and opened on the page.
    private func openReview(_ texts: [String], _ fixture: Fixture,
                            prepare: (inout MeetingSession) -> Void = { _ in }) async throws -> (meeting: MeetingSession, host: PichiMeetingUIHost) {
        let (meeting, host, _) = try await self.openReviewWithRoute(texts, fixture, prepare: prepare)
        return (meeting, host)
    }

    private func openReviewWithRoute(_ texts: [String], _ fixture: Fixture, prepare: (inout MeetingSession) -> Void = { _ in })
        async throws -> (meeting: MeetingSession, host: PichiMeetingUIHost, model: RouteModel) {
        var review = PichiMeetingUIFixtures.wordByWord(PichiMeetingUIFixtures.withTranscript(PichiMeetingUIFixtures.withFinalizedAudio(
            PichiMeetingUIFixtures.session("Review", state: .completed)), texts: texts))
        review.profileOwnership = .guest
        prepare(&review)
        try await fixture.store.create(review)
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        await host.settle(timeout: 3) { fixture.history.sessions.contains { $0.id == review.id } }
        model.route = .meeting(review.id)
        await host.settle(timeout: 3) { host.transcript(showing: texts[0]) != nil }
        return (review, host, model)
    }

    private func openReviewInMainWindow(_ texts: [String], followedBy later: [String] = [], _ fixture: Fixture)
        async throws -> (meeting: MeetingSession, host: PichiMeetingUIHost, sections: SectionModel) {
        let (review, opened, model) = try await self.openReviewWithRoute(texts + later, fixture)
        opened.close()
        let sections = SectionModel()
        let page = Page(model: model, coordinator: fixture.coordinator, asrService: ASRService(), history: fixture.history, resuming: nil)
        let host = PichiMeetingUIHost(MainWindow(sections: sections, page: page), size: NSSize(width: 1000, height: 900))
        model.route = .meeting(review.id)
        await host.settle(timeout: 3) { texts.allSatisfy { host.transcript(showing: $0) != nil } }
        await host.settle(timeout: 0.5)
        return (review, host, sections)
    }

    /// A finished meeting is stored word by word. A phrase of it is corrected where it is read, without a list of its
    /// words, and a correction typed over a text that changed meanwhile is refused with its draft kept.
    func testAPhraseIsCorrectedWhereItIsReadAndStored() async throws {
        let fixture = try await self.makeFixture()
        let spoken = "Let us start with queue books today.", corrected = "Let us start with QuickBooks today."
        let (review, host) = try await self.openReview(["Hello there.", spoken, "Agreed."], fixture)
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: spoken), host.dump())

        host.drag(from: try host.point(of: "queue", in: text), to: try host.point(of: "books", in: text))
        await host.settle(timeout: 2) { host.correctionField != nil }
        let field = try XCTUnwrap(host.correctionField, host.dump())
        XCTAssertEqual(field.stringValue, "queue books")
        try host.type("QuickBooks", into: field)
        host.pressReturn()
        await host.settle(timeout: 3) { host.correctionField == nil && host.transcript(showing: corrected) != nil }
        XCTAssertNil(host.correctionField)
        XCTAssertTrue(host.transcript(showing: corrected) === text, "The paragraph stays in its place\n\(host.dump())")
        let saved = try await fixture.store.load(id: review.id)
        let stored = try XCTUnwrap(saved)
        XCTAssertEqual(stored.transcriptSegments.map(\.id), review.transcriptSegments.map(\.id))
        XCTAssertTrue(MeetingTranscriptExporter.text(for: stored).contains(corrected))

        // Another window corrects the word that is being typed over here.
        let last = try XCTUnwrap(stored.transcriptSegments.last)
        let late = try await host.openCorrection(of: "Agreed", in: try XCTUnwrap(host.transcript(showing: "Agreed."), host.dump()))
        try host.type("Approved", into: late)
        _ = try await fixture.coordinator.editTranscriptText(sessionID: review.id, segmentID: last.id, text: "Declined.", expectedRevision: last.revision)
        await host.settle(timeout: 0.5) // The page takes no correction while the meeting is being written.
        host.pressReturn()
        await host.settle(timeout: 3) { fixture.history.sessions.first { $0.id == review.id }?.transcriptSegments.last?.text == "Declined." }
        XCTAssertEqual(fixture.history.sessions.first { $0.id == review.id }?.transcriptSegments.last?.text, "Declined.", "The refusal reads the meeting again")
        await host.settle(timeout: 0.5)
        XCTAssertEqual(host.correctionField?.stringValue, "Approved", "The draft is not lost\n\(host.dump())")
        let kept = try await fixture.store.load(id: review.id)
        XCTAssertEqual(kept?.transcriptSegments.last?.text, "Declined.", "The other correction is not overwritten")

        // The page has read the changed word, so trying again starts from it.
        host.press(53, "\u{1b}")
        await host.settle(timeout: 3) { host.transcript(showing: "Declined.") != nil }
        let again = try await host.openCorrection(of: "Declined", in: try XCTUnwrap(host.transcript(showing: "Declined."), host.dump()))
        try host.type("Approved", into: again)
        host.pressReturn()
        await host.settle(timeout: 3) { host.correctionField == nil && host.transcript(showing: "Approved.") != nil }
        let approved = try await fixture.store.load(id: review.id)
        XCTAssertEqual(approved?.transcriptSegments.last?.text, "Approved.")
    }

    /// Corrections follow each other: the next word is double-clicked while the last one is still being written. No
    /// paragraph moves under the pointer, neither for the field nor for what the page says about the correction.
    func testTheNextParagraphIsCorrectedRightAfterTheLastOne() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let (review, host) = try await self.openReview(["Let us start with queue books today.", "Please ask Vika first.", "Agreed."], fixture)
        defer { host.close() }
        let first = try XCTUnwrap(host.transcript(showing: "Let us start with queue books today."), host.dump())
        let second = try XCTUnwrap(host.transcript(showing: "Please ask Vika first.")), last = try XCTUnwrap(host.transcript(showing: "Agreed."))
        func places() -> [CGFloat] { [first, second, last].map { host.frameInWindow($0).maxY } }
        let before = places()

        host.drag(from: try host.point(of: "queue", in: first), to: try host.point(of: "books", in: first))
        await host.settle(timeout: 2) { host.correctionField != nil }
        try host.type("QuickBooks", into: try XCTUnwrap(host.correctionField, host.dump()))
        host.pressReturn()
        host.doubleClick(try host.point(of: "Vika", in: second), throughApplication: true)
        await host.settle(timeout: 3) { host.correctionField?.stringValue == "Vika" }
        let next = try XCTUnwrap(host.correctionField, "The double click is not lost\n\(host.dump())")
        XCTAssertEqual(next.stringValue, "Vika")
        XCTAssertEqual(first.string, "Let us start with QuickBooks today.")
        XCTAssertEqual(places(), before)
        try host.type("Vera", into: next)
        host.pressReturn()
        let offer = AppLocalization.text("Record pronunciation")
        await host.settle(timeout: 3) { host.correctionField == nil && AccessibilityTree.texts(under: host.view).contains(offer) }
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains(offer), host.dump())
        XCTAssertEqual(places(), before)
        let saved = try await fixture.store.load(id: review.id)
        let text = MeetingTranscriptExporter.text(for: try XCTUnwrap(saved))
        for corrected in ["Let us start with QuickBooks today.", "Please ask Vera first.", "Agreed."] {
            XCTAssertTrue(text.contains(corrected), text)
        }
    }

    /// A save of another meeting that lasts until the test ends it. Saves take turns, so nothing corrected meanwhile is stored.
    private func holdSaving(_ fixture: Fixture) async throws -> (end: () -> Void, save: Task<Void, Error>) {
        let title = try XCTUnwrap(fixture.history.showTitle("Held", for: fixture.planning.id))
        let (opened, open) = AsyncStream.makeStream(of: Void.self), (begun, begin) = AsyncStream.makeStream(of: Void.self)
        let save = Task {
            try await fixture.history.saveTitle(title) {
                begin.finish()
                for await _ in opened {}
                return fixture.planning
            }
        }
        for await _ in begun {}
        return ({ open.finish() }, save)
    }

    private func shown(_ id: MeetingSessionID, in fixture: Fixture) throws -> MeetingSession {
        try XCTUnwrap(fixture.history.sessions.first { $0.id == id })
    }

    func testPendingWordIsVisibleBeforeStorageAndARefusalRestoresItsDraft() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let (review, host) = try await self.openReview(["Please ask Vika first.", "Agreed."], fixture)
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: "Please ask Vika first."))
        let field = try await host.openCorrection(of: "Vika", in: text)
        try host.type("Vera", into: field)
        let hold = try await self.holdSaving(fixture)
        defer { hold.end() }
        XCTAssertTrue(text.commitInlineEdit())
        XCTAssertFalse(text.isFieldOpen)
        XCTAssertTrue(text.string.contains("Vera"))
        let pending = await host.settle { fixture.history.isSavingCorrections(of: review.id) }
        XCTAssertTrue(pending)
        XCTAssertTrue(try self.shown(review.id, in: fixture).transcriptSegments.contains { $0.text.contains("Vera") })
        let stored = try await fixture.store.load(id: review.id)
        XCTAssertEqual(stored?.transcriptSegments, review.transcriptSegments)

        let word = try XCTUnwrap(review.transcriptSegments.first { $0.text.contains("Vika") })
        _ = try await fixture.coordinator.editTranscriptTexts(
            sessionID: review.id, edits: [.init(segmentID: word.id, text: "Victoria", expectedRevision: word.revision)])
        hold.end()
        try await hold.save.value
        let reason = MeetingDomainError.staleTranscriptEdit.localizedDescription
        let refused = await host.settle {
            text.isFieldOpen && AccessibilityTree.texts(under: host.view).contains { $0.contains(reason) }
        }
        XCTAssertTrue(refused)
        XCTAssertEqual(host.correctionField?.stringValue, "Vera")
        XCTAssertFalse(fixture.history.isSavingEdits)
        let disk = try await fixture.store.load(id: review.id)
        XCTAssertTrue(disk?.transcriptSegments.contains { $0.text == "Victoria" } == true)
    }

    /// The owner's rule: what was confirmed is on the page at once and stays there, and nothing waits for the disk.
    func testEveryCorrectionShowsAtOnceAndNoneWaitsForTheLastOneToBeStored() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let (review, host) = try await self.openReview(["Let us start with queue books today.", "Please ask Vika first.", "Agreed."], fixture)
        defer { host.close() }
        let first = try XCTUnwrap(host.transcript(showing: "Let us start with queue books today."), host.dump())
        let second = try XCTUnwrap(host.transcript(showing: "Please ask Vika first.")), last = try XCTUnwrap(host.transcript(showing: "Agreed."))
        let hold = try await self.holdSaving(fixture)

        // Two words of one paragraph, then a word of another.
        for (word, typed, text) in [("queue", "cue", first), ("today", "tomorrow", first), ("Vika", "Vera", second)] {
            host.doubleClick(try host.point(of: word, in: text), throughApplication: true)
            await host.settle(timeout: 2) { text.inlineEditor?.stringValue == word }
            let field = try XCTUnwrap(text.inlineEditor, "\(word) opens while the last correction is stored\n\(host.dump())")
            XCTAssertEqual(field.stringValue, word)
            try host.type(typed, into: field)
            host.pressReturn()
            XCTAssertTrue(text.string.contains(typed), text.string)
        }

        // The name of a speaker, from the window that a click on it opens.
        func names() -> [String] {
            let texts = AccessibilityTree.texts(under: host.view)
            return ["Ada", "Grace Hopper", "Grace"].filter { name in texts.contains { $0.contains(name) } }
        }
        XCTAssertEqual(names(), ["Ada", "Grace"])
        let line = host.frameInWindow(second)
        host.click(NSPoint(x: line.minX + 14, y: line.maxY + 20))
        let presented = await host.openedWindow()
        let sheet = try XCTUnwrap(presented, "A click on the name opens the speakers\n\(host.dump())")
        // The window opens before its fields are there.
        func nameField() -> NSTextField? {
            sheet.contentView?.layoutSubtreeIfNeeded()
            return PichiMeetingUIHost.allDescendants(NSTextField.self, in: sheet.contentView).first { $0.isEditable && $0.stringValue == "Grace" }
        }
        await host.settle(timeout: 2) { nameField() != nil }
        let name = try XCTUnwrap(nameField(), "The speakers have fields for their names")
        try host.type("Grace Hopper", into: name)
        await host.settle(timeout: 0.2)
        XCTAssertTrue(host.keyEquivalent("\r", keyCode: 36, modifiers: [], in: sheet))
        await host.settle(timeout: 2) { host.popUp == nil && names().contains("Grace Hopper") }
        XCTAssertNil(host.popUp, "The window does not wait for the disk either")
        XCTAssertTrue(names().contains("Grace Hopper"), host.dump())

        // Ada is the reader. The menu of her name says so.
        let chip = try XCTUnwrap(AccessibilityTree.element(labeled: AppLocalization.format("Edit speaker name: %@", "Ada"), under: host.view), host.dump())
        let button = host.window.convertFromScreen(AccessibilityTree.frame(of: chip))
        let own = try XCTUnwrap(host.contextMenu(at: NSPoint(x: button.midX, y: button.midY)), host.dump())
        let marks = host.populate(own)
        own.performActionForItem(at: try XCTUnwrap(marks.firstIndex { $0.title == AppLocalization.text("Mark as You") }, "\(marks.map(\.title))"))
        await host.settle(timeout: 0.5)

        // The last paragraph goes to Grace too.
        let place = host.frameInWindow(last)
        let menu = try XCTUnwrap(host.contextMenu(at: NSPoint(x: place.minX + 400, y: place.maxY + 14)), host.dump())
        let targets = try XCTUnwrap(host.populate(menu).first { $0.title == AppLocalization.text("Reassign to") }?.submenu)
        let items = host.populate(targets)
        targets.performActionForItem(at: try XCTUnwrap(items.firstIndex { $0.title == "Grace Hopper" }, "\(items.map(\.title))"))
        await host.settle(timeout: 0.5)

        let expected = ["Let us start with cue books tomorrow.", "Please ask Vera first.", "Agreed."]
        let page = try self.shown(review.id, in: fixture)
        let grace = try XCTUnwrap(page.speakers.first { $0.displayName == "Grace Hopper" })
        XCTAssertEqual(page.transcriptSegments.last?.speakerID, grace.id)
        XCTAssertEqual(page.speakers.filter(\.isLocalUser).map(\.id), review.speakers.filter { $0.displayName == "Ada" }.map(\.id))
        for text in expected { XCTAssertTrue(host.descendants(DictionarySelectableTextView.self).contains { $0.string.contains(text) }, "\(text)\n\(host.dump())") }
        let untouched = try await fixture.store.load(id: review.id)
        XCTAssertEqual(untouched?.transcriptSegments, review.transcriptSegments, "Nothing is stored yet")
        XCTAssertEqual(untouched?.speakers, review.speakers)

        // Now everything is stored, one by one, and the page does not change once.
        func painted() -> [String] { host.descendants(DictionarySelectableTextView.self).filter { host.isOnPage($0) }.map(\.string) }
        let before = painted()
        var paintings: Set<[String]> = []
        var seen: Set<String> = []
        let observer = fixture.history.objectWillChange.sink { _ in
            guard let session = try? self.shown(review.id, in: fixture) else { return }
            seen.insert(MeetingTranscriptExporter.text(for: session))
        }
        defer { observer.cancel() }
        hold.end()
        try await hold.save.value
        await host.settle(timeout: 5) {
            paintings.insert(painted())
            return !fixture.history.isSavingEdits
        }
        XCTAssertFalse(fixture.history.isSavingEdits)
        XCTAssertEqual(seen, [MeetingTranscriptExporter.text(for: page)], "Neither an old word nor an old name came back")
        XCTAssertEqual(paintings, [before], "Nor was one drawn")
        let loaded = try await fixture.store.load(id: review.id)
        let stored = try XCTUnwrap(loaded)
        XCTAssertEqual(stored.transcriptSegments, page.transcriptSegments)
        XCTAssertEqual(stored.speakers, page.speakers)

        // Undo is one more correction: the paragraph is Ada's again before that is stored.
        await host.settle(timeout: 2) { host.window.undoManager?.canUndo == true }
        let next = try await self.holdSaving(fixture)
        host.window.undoManager?.undo()
        await host.settle(timeout: 2) { (try? self.shown(review.id, in: fixture))?.transcriptSegments.last?.speakerID != grace.id }
        XCTAssertEqual(try self.shown(review.id, in: fixture).transcriptSegments.last?.speakerID, review.transcriptSegments.last?.speakerID)
        next.end()
        try await next.save.value
        await host.settle(timeout: 5) { !fixture.history.isSavingEdits }
        let undone = try await fixture.store.load(id: review.id)
        XCTAssertEqual(undone?.transcriptSegments.last?.speakerID, review.transcriptSegments.last?.speakerID)
        XCTAssertEqual(undone?.speakers, stored.speakers, "Only the last correction is taken back")
    }

    /// An unknown paragraph gets its name as a whole, without a list of its words, and the name does not wait for the disk.
    func testAnUnknownParagraphHasItsNameAtOnce() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let (review, host) = try await self.openReview(["Let us start today.", "Agreed again."], fixture) { meeting in
            // Two minutes later nothing continues the speaker before.
            meeting.speakerLabelsEnabled = false
            for index in meeting.transcriptSegments.indices.suffix(2) {
                var word = meeting.transcriptSegments[index]
                (word.speakerID, word.attributionState) = (nil, .unassigned)
                word.start.value += 120_000
                word.end.value += 120_000
                word.nativeTiming = .init(start: word.start.seconds, end: word.end.seconds)
                meeting.transcriptSegments[index] = word
            }
        }
        defer { host.close() }
        let watchdog = PichiModalWatchdog()
        defer { watchdog.stop() }
        let text = try XCTUnwrap(host.transcript(showing: "Agreed again."), host.dump())
        let menu = try XCTUnwrap(host.contextMenu(at: NSPoint(x: 400, y: host.frameInWindow(text).maxY + 14)))
        let items = host.populate(menu)
        menu.performActionForItem(at: try XCTUnwrap(items.firstIndex { $0.title == AppLocalization.text("Rename Speaker") }, "\(items.map(\.title))"))
        let presented = await host.presentedSheet()
        let alert = try XCTUnwrap(presented, "The name is asked for at once")
        let field = try XCTUnwrap(PichiMeetingUIHost.allDescendants(NSTextField.self, in: alert.contentView).first(where: \.isEditable))
        try host.type("Vera", into: field)
        await host.settle(timeout: 0.3)
        let hold = try await self.holdSaving(fixture)
        try XCTUnwrap(PichiMeetingUIHost.actionButton(in: alert), PichiMeetingUIHost.describeButtons(in: alert)).performClick(nil)
        await host.settle(timeout: 2) { AccessibilityTree.texts(under: host.view).contains { $0.contains("Vera") } }
        XCTAssertTrue(AccessibilityTree.texts(under: host.view).contains { $0.contains("Vera") }, host.dump())
        let page = try self.shown(review.id, in: fixture)
        let vera = try XCTUnwrap(page.speakers.first { $0.displayName == "Vera" })
        XCTAssertEqual(page.transcriptSegments.map(\.speakerID), review.transcriptSegments.dropLast(2).map(\.speakerID) + [vera.id, vera.id])
        let untouched = try await fixture.store.load(id: review.id)
        XCTAssertEqual(untouched?.speakers, review.speakers, "Nothing is stored yet")

        hold.end()
        try await hold.save.value
        await host.settle(timeout: 5) { !fixture.history.isSavingEdits }
        let stored = try await fixture.store.load(id: review.id)
        XCTAssertEqual(stored?.speakers, page.speakers)
        XCTAssertEqual(stored?.transcriptSegments, page.transcriptSegments)
    }

    /// Undo pressed right after Return does not find the correction stored yet. The old word is back at once all the
    /// same, the dictionary is not offered the undone one, and the disk ends with what the page shows.
    func testUndoDoesNotWaitForTheCorrectionToBeStored() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let (review, host) = try await self.openReview(["Please ask Vika first.", "Agreed."], fixture)
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: "Please ask Vika first."), host.dump())
        func isOffered() -> Bool { AccessibilityTree.texts(under: host.view).contains(AppLocalization.text("Record pronunciation")) }
        // Behind the save of another meeting, and then with nothing in the way of its own save.
        for waits in [true, false] {
            let hold = waits ? try await self.holdSaving(fixture) : nil
            XCTAssertEqual(host.window.undoManager?.canUndo, false)
            try host.type("Vera", into: try await host.openCorrection(of: "Vika", in: text))
            host.pressReturn()
            await host.settle(timeout: 2) { host.window.undoManager?.canUndo == true && isOffered() }
            XCTAssertEqual(text.string, "Please ask Vera first.")
            XCTAssertEqual(host.window.undoManager?.canUndo, true)
            XCTAssertTrue(isOffered(), host.dump())
            host.window.undoManager?.undo()
            await host.settle(timeout: 1) { text.string == "Please ask Vika first." }
            XCTAssertEqual(text.string, "Please ask Vika first.", "waits \(waits)")
            hold?.end()
            try await hold?.save.value
            await host.settle(timeout: 5) { !fixture.history.isSavingEdits }
            XCTAssertFalse(isOffered())
            XCTAssertEqual(text.string, "Please ask Vika first.")
            let loaded = try await fixture.store.load(id: review.id)
            let stored = try XCTUnwrap(loaded)
            XCTAssertEqual(stored.transcriptSegments, review.transcriptSegments)
            await host.settle(timeout: 1) { host.window.undoManager?.canUndo == false }
            XCTAssertFalse(fixture.coordinator.canUndoCorrection(sessionID: review.id))
        }
    }

    /// The paragraph tells why its correction was refused, with the words still in its field. Where that field is gone,
    /// because the reader has left it or corrects the next word already, the page tells the words and the reason.
    func testARefusalIsToldWhereTheReaderIsThen() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        for place in ["the paragraph", "the next word", "the notes", "another meeting", "the list", "another section"] {
            let fixture = try await self.makeFixture()
            let (review, host, model) = try await self.openReviewWithRoute(["Please ask Vika first.", "Agreed."], fixture)
            defer { host.close() }
            let text = try XCTUnwrap(host.transcript(showing: "Please ask Vika first."), host.dump())
            let hold = try await self.holdSaving(fixture)
            try host.type("Vera", into: try await host.openCorrection(of: "Vika", in: text))
            host.pressReturn()
            await host.settle(timeout: 2) { fixture.history.isSavingCorrections(of: review.id) }
            // The same word is corrected elsewhere, so this correction will be refused.
            let word = try XCTUnwrap(review.transcriptSegments.first { $0.text.contains("Vika") })
            _ = try await fixture.coordinator.editTranscriptTexts(
                sessionID: review.id, edits: [.init(segmentID: word.id, text: "Victoria", expectedRevision: word.revision)])
            switch place {
            case "the next word":
                host.doubleClick(try host.point(of: "ask", in: text), throughApplication: true)
                await host.settle(timeout: 2) { text.inlineEditor?.stringValue == "ask" }
                try host.type("tell", into: try XCTUnwrap(text.inlineEditor, host.dump()))
            case "the notes":
                AccessibilityTree.press(try XCTUnwrap(AccessibilityTree.element(labeled: AppLocalization.text("Notes"), under: host.view), host.dump()))
                await host.settle(timeout: 2) { text.window == nil }
            case "another meeting":
                model.route = .meeting(fixture.planning.id)
                await host.settle(timeout: 2) { text.window == nil && self.isShowingParagraph("Hello there.", in: host) }
            case "the list":
                model.route = .home
                await host.settle(timeout: 2) { text.window == nil }
            case "another section": host.window.contentView = NSView()
            default: break
            }
            XCTAssertEqual(text.window == nil, !["the paragraph", "the next word"].contains(place), "\(place)\n\(host.dump())")
            hold.end()
            try await hold.save.value
            if place == "another section" {
                // The page hears of nothing there, so the refusal has to wait for the reader by itself.
                for _ in 0..<100 where fixture.history.isSavingEdits { try await Task.sleep(for: .milliseconds(20)) }
                try await Task.sleep(for: .milliseconds(100))
                host.window.contentView = host.view
            }
            let reason = MeetingDomainError.staleTranscriptEdit.localizedDescription
            let message = place == "the paragraph" ? reason : AppLocalization.format("“%@” was not saved. %@", "Vera", reason)
            func isTold() -> Bool { AccessibilityTree.texts(under: host.view).contains { $0.contains(message) } }
            await host.settle(timeout: 5, until: isTold)
            XCTAssertTrue(isTold(), "\(place)\n\(host.dump())")
            XCTAssertFalse(fixture.history.isSavingEdits)
            XCTAssertEqual(host.correctionField?.stringValue, ["the paragraph": "Vera", "the next word": "tell"][place], place)
        }
    }

    /// A paragraph can join its neighbor when somebody else says it now. With an open field it waits for that, and the
    /// draft is stored like any other.
    func testAnOpenFieldKeepsItsDraftWhileTheMeetingIsGroupedAgain() async throws {
        let fixture = try await self.makeFixture()
        let (review, host) = try await self.openReview(["Hello there.", "Please ask Vika first.", "Agreed."], fixture)
        defer { host.close() }
        let last = try XCTUnwrap(host.transcript(showing: "Agreed."), host.dump())
        try host.type("Approved", into: try await host.openCorrection(of: "Agreed", in: last))
        let ada = try XCTUnwrap(review.transcriptSegments.first?.speakerID)
        let reply = review.transcriptSegments.filter { $0.speakerID != ada }.map(\.id)
        XCTAssertFalse(reply.isEmpty)
        _ = try await fixture.coordinator.reassignSegments(sessionID: review.id, segmentIDs: reply, to: ada)
        await fixture.history.refresh()
        await host.settle(timeout: 1)
        XCTAssertEqual(host.correctionField?.stringValue, "Approved", host.dump())
        XCTAssertTrue(last.window === host.window)

        host.window.makeFirstResponder(host.correctionField)
        host.pressReturn()
        let joined = "Hello there. Please ask Vika first. Approved."
        await host.settle(timeout: 5) { host.transcript(showing: joined) != nil && !fixture.history.isSavingEdits }
        XCTAssertNotNil(host.transcript(showing: joined), "Then the page is grouped again\n\(host.dump())")
        let stored = try await fixture.store.load(id: review.id)
        XCTAssertEqual(stored?.transcriptSegments.last?.text, "Approved.")
    }

    /// The list stays built behind the meeting. The field takes the keyboard from nothing there and gives it nothing,
    /// and Escape closes the field, not the meeting.
    func testTheKeyboardStaysInTheMeetingAndEscapeClosesOnlyTheField() async throws {
        let fixture = try await self.makeFixture()
        let (_, host, model) = try await self.openReviewWithRoute(["Please ask Vika first.", "Agreed."], fixture)
        defer { host.close() }
        // From the search of the list into a meeting, as a person goes.
        model.route = .home
        await host.settle(timeout: 2) { self.isShowingHome(host) }
        let search = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable && host.isOnPage($0) }, host.dump())
        XCTAssertTrue(host.window.makeFirstResponder(search))
        model.route = .meeting(try XCTUnwrap(fixture.history.sessions.first { $0.displayTitle == "Review" }).id)
        await host.settle(timeout: 2) { host.transcript(showing: "Please ask Vika first.") != nil && !self.isShowingHome(host) }
        let text = try XCTUnwrap(host.transcript(showing: "Please ask Vika first."), host.dump())
        XCTAssertTrue(search.window === host.window, "The list waits behind the meeting")
        func focused() -> NSView? {
            let responder = host.window.firstResponder as? NSView
            return (responder as? NSTextView)?.isFieldEditor == true ? (responder as? NSTextView)?.delegate as? NSView : responder
        }

        let field = try await host.openCorrection(of: "Vika", in: text)
        XCTAssertTrue(focused() === field, "\(String(describing: focused()))")
        try host.type("Vera", into: field)
        XCTAssertEqual(search.stringValue, "")
        host.press(53, "\u{1b}")
        await host.settle(timeout: 1) { host.correctionField == nil }
        XCTAssertNil(host.correctionField)
        XCTAssertTrue(text.window === host.window, "The meeting stays open")
        XCTAssertFalse(self.isShowingHome(host))
        XCTAssertTrue(focused() === text, "\(String(describing: focused()))")

        // Tab walks over the meeting and never into the list.
        var visited: [NSView] = []
        for _ in 0..<12 {
            host.press(48, "\t")
            if let view = focused() { visited.append(view) }
        }
        XCTAssertFalse(visited.isEmpty)
        XCTAssertTrue(visited.allSatisfy { $0 !== search && ($0 === host.view || host.isOnPage($0)) }, "\(visited)")
    }

    /// Home and End lead to the ends of the meeting's page, not of the paragraph that has the keyboard.
    func testHomeAndEndReachTheEndsOfAMeetingsPage() async throws {
        let fixture = try await self.makeFixture()
        let lines = (0..<20).map { "Line \($0) of a long talk." }
        let (_, host, _) = try await self.openReviewWithRoute(lines, fixture)
        defer { host.close() }
        for (key, code, characters, near, far) in [("End", 119, "\u{F72B}", 0, 19), ("Home", 115, "\u{F729}", 19, 0),
                                                   ("End again", 119, "\u{F72B}", 0, 19)] as [(String, UInt16, String, Int, Int)] {
            await host.settle(timeout: 3) { host.transcript(showing: lines[near]) != nil }
            let text = try XCTUnwrap(host.transcript(showing: lines[near]), host.dump())
            let scroll = try XCTUnwrap(text.enclosingScrollView), document = try XCTUnwrap(scroll.documentView)
            // The page draws its first lines before it adds the others.
            await host.settle(timeout: 3) { document.frame.height > scroll.documentVisibleRect.height * 1.5 }
            XCTAssertGreaterThan(document.frame.height, scroll.documentVisibleRect.height * 1.5, "The page is longer than its window")
            func isThere() -> Bool {
                guard let end = host.transcript(showing: lines[far]) else { return false }
                let sight = scroll.documentVisibleRect
                return sight.contains(end.convert(end.bounds, to: document)) && abs(far == 0 ? sight.minY : document.frame.height - sight.maxY) < 1
            }
            XCTAssertTrue(host.window.makeFirstResponder(text))
            host.press(code, characters, modifiers: .function)
            await host.settle(timeout: 2, until: isThere)
            await host.settle(timeout: 0.3)
            XCTAssertTrue(isThere(), "\(key): \(scroll.documentVisibleRect) of \(document.frame.height)")
        }
    }

    /// In the main window a page stands in its own container. A field that opens and closes moves no line there either.
    func testNoLineMovesInTheMainWindow() async throws {
        let fixture = try await self.makeFixture()
        let (_, host, _) = try await self.openReviewInMainWindow(["Hello there.", "Please ask Vika first.", "Agreed."], fixture)
        defer { host.close() }
        let lines = try ["Hello there.", "Please ask Vika first.", "Agreed."].map { try XCTUnwrap(host.transcript(showing: $0), host.dump()) }
        func places() -> [NSRect] { lines.map { host.frameInWindow($0) } }
        let before = places()
        for key in [(code: UInt16(53), characters: "\u{1b}"), (code: 36, characters: "\r")] {
            let field = try await host.openCorrection(of: "Vika", in: lines[1])
            await host.settle(timeout: 0.3)
            XCTAssertEqual(places(), before, "The field is open")
            try host.type("Vera", into: field)
            if key.code == 36 { host.pressReturn() } else { host.press(key.code, key.characters) }
            await host.settle(timeout: 3) { host.correctionField == nil && !fixture.history.isSavingEdits }
            await host.settle(timeout: 0.3)
            XCTAssertEqual(places(), before, "It is closed again")
        }
        XCTAssertEqual(lines[1].string, "Please ask Vera first.")
    }

    /// Another section takes the page out of the window, where it hears of nothing. The reader who comes back finds the
    /// words stored meanwhile and no forgotten field, and corrects and undoes as before.
    func testCorrectingGoesOnAfterAnotherSection() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let later = (0..<MeetingResultTranscriptProjection.Document.maximumRowsPerPage).map { "Remark \($0)." }
        let (review, host, sections) = try await self.openReviewInMainWindow(["Please ask Vika first.", "Agreed."], followedBy: later, fixture)
        defer { host.close() }
        func lookElsewhere(_ meanwhile: () async throws -> Void = {}) async throws {
            sections.section = .welcome
            await host.settle(timeout: 2) { host.transcript(showing: "Agreed.") == nil }
            XCTAssertNil(host.transcript(showing: "Agreed."), "Another section is shown")
            // The reader stays away for a while.
            try await Task.sleep(for: .milliseconds(300))
            try await meanwhile()
            sections.section = .meetingTranscription
            await host.settle(timeout: 3) { host.transcript(showing: "Agreed.") != nil }
            await host.settle(timeout: 0.5)
        }
        // The list keeps its paragraphs in the window even when the page has forgotten them and the field in one of them.
        // Then the page would let the reader turn to its second part, and the draft would be gone.
        func canTurnThePage() throws -> Bool {
            let next = try XCTUnwrap(AccessibilityTree.element("meeting-transcript-page-next", under: host.view), host.dump())
            return next.value(forKey: "accessibilityEnabled") as? Bool ?? false
        }
        var text = try XCTUnwrap(host.transcript(showing: "Please ask Vika first."), host.dump())
        let field = try await host.openCorrection(of: "Vika", in: text)
        try host.type("Vera", into: field)
        try await lookElsewhere()
        XCTAssertTrue(text.window === host.window && text.inlineEditor === field, "The draft waits for the reader\n\(host.dump())")
        XCTAssertEqual(field.stringValue, "Vera")
        XCTAssertFalse(try canTurnThePage(), "The page still knows of the open field")

        let hold = try await self.holdSaving(fixture)
        host.window.makeFirstResponder(field)
        host.pressReturn()
        await host.settle(timeout: 2) { fixture.history.isSavingCorrections(of: review.id) }
        try await lookElsewhere {
            hold.end()
            try await hold.save.value
            for _ in 0..<100 where fixture.history.isSavingEdits { try await Task.sleep(for: .milliseconds(20)) }
        }
        await host.settle(timeout: 3) { host.transcript(showing: "Please ask Vera first.") != nil }
        text = try XCTUnwrap(host.transcript(showing: "Please ask Vera first."), host.dump())
        XCTAssertFalse(fixture.history.isSavingEdits)
        XCTAssertTrue(try canTurnThePage())
        func storedWords() async throws -> [String]? { try await fixture.store.load(id: review.id)?.transcriptSegments.map(\.text) }
        let words = review.transcriptSegments.map(\.text)
        let corrected = try await storedWords()
        XCTAssertEqual(corrected, words.map { $0.replacingOccurrences(of: "Vika", with: "Vera") })

        await host.settle(timeout: 2) { host.window.undoManager?.canUndo == true }
        host.window.undoManager?.undo()
        await host.settle(timeout: 3) { text.string == "Please ask Vika first." && !fixture.history.isSavingEdits }
        XCTAssertEqual(text.string, "Please ask Vika first.")
        let undone = try await storedWords()
        XCTAssertEqual(undone, words)
        let next = try await host.openCorrection(of: "first", in: text)
        XCTAssertEqual(next.stringValue, "first")
    }

    /// Where a meeting hides personal data, only the paragraph shows the typed words before the filter has seen them.
    /// Here the filter is missing, so the correction is refused: the words come back into the field and nothing is stored.
    func testWordsOfAMeetingThatHidesPersonalDataWaitForTheFilter() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let (review, host) = try await self.openReview(["Please ask Vika first.", "Agreed."], fixture) { $0.piiRedactionEnabled = true }
        defer { host.close() }
        let text = try XCTUnwrap(host.transcript(showing: "Please ask Vika first."), host.dump())
        let hold = try await self.holdSaving(fixture)
        try host.type("Ivan Testov", into: try await host.openCorrection(of: "Vika", in: text))
        host.pressReturn()
        await host.settle(timeout: 0.3)
        XCTAssertEqual(text.string, "Please ask Ivan Testov first.")
        XCTAssertFalse(AccessibilityTree.texts(under: host.view).contains(AppLocalization.text("Record pronunciation")), "Nor does the dictionary")
        XCTAssertTrue(fixture.history.isSavingEdits)
        XCTAssertEqual(try self.shown(review.id, in: fixture).transcriptSegments, review.transcriptSegments, "A copy or a summary made now does not have them")
        hold.end()
        try await hold.save.value
        await host.settle(timeout: 5) { host.correctionField?.isHiddenOrHasHiddenAncestor == false }
        XCTAssertEqual(host.correctionField?.stringValue, "Ivan Testov", "The draft is not lost\n\(host.dump())")
        XCTAssertFalse(fixture.history.isSavingEdits)
        let kept = try await fixture.store.load(id: review.id)
        XCTAssertEqual(kept?.transcriptSegments, review.transcriptSegments)
    }

    // MARK: - Deletion

    func testRowMenuDeletesAMeetingAfterConfirmation() async throws {
        let fixture = try await self.makeFixture()
        let host = self.host(fixture)
        defer { host.close() }
        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())

        var rowMenu: NSMenu?
        let width = host.view.bounds.width
        for y in stride(from: CGFloat(20), to: host.view.bounds.height - 200, by: 6) where rowMenu == nil {
            if let menu = host.contextMenu(at: NSPoint(x: width * 0.3, y: y)), menu.items.count > 3 { rowMenu = menu }
        }
        let menu = try XCTUnwrap(rowMenu, "A row offers its actions in a context menu\n\(host.dump())")
        _ = host.populate(menu)
        let last = menu.items.count - 1
        XCTAssertTrue(menu.items[last].isEnabled, "Deleting the meeting is the row menu's last action")
        menu.performActionForItem(at: last)

        let sheet = await host.presentedSheet()
        let alert = try XCTUnwrap(sheet, "Deleting asks for confirmation")
        let delete = try XCTUnwrap(PichiMeetingUIHost.actionButton(in: alert), PichiMeetingUIHost.describeButtons(in: alert))
        delete.performClick(nil)
        let removed = await host.settle(timeout: 3) { fixture.history.sessions.count == 1 }
        XCTAssertTrue(removed, "The list reloads without the deleted meeting\n\(host.texts())\n\(host.dump())")
        let remaining = Set(fixture.history.sessions.map(\.id))
        let deleted = try XCTUnwrap([fixture.planning, fixture.failed].first { !remaining.contains($0.id) })
        let stored = try await fixture.store.load(id: deleted.id)
        XCTAssertNil(stored, "The meeting is deleted from the store")
        XCTAssertTrue(self.isShowingHome(host))
    }

    // MARK: - Recording

    func testWindowConnectsMenuToTheExistingCoordinatorBeforeOpeningMeetings() async throws {
        let fixture = try await self.makeFixture()
        let speech = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let services = AppServices.forQuitTests(asr: speech, meetings: fixture.coordinator, account: AppServices.shared.accountSession)
        let menu = MenuBarManager()
        let settings = PichiKeptSettings(\.fluidMeetEnabled)
        defer { settings.restore() }
        SettingsStore.shared.fluidMeetEnabled = true
        _ = try await fixture.coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "Menu start", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        let root = ContentView.dictationModeSwitchFixture(asr: speech, hasActiveMode: false) { view in
            view.configureMeetingUpdates(onlyIfCreated: true)
        }
            .environmentObject(services)
            .environmentObject(menu)
        let host = PichiMeetingUIHost(root, size: NSSize(width: 720, height: 500))
        defer { host.close() }
        let recording = await host.settle(timeout: 3) { menu.meetingAnnouncementForTesting == "Meeting recording started" }
        XCTAssertTrue(recording)
        _ = try await fixture.coordinator.stopAndTranscribe()
        let completed = await host.settle(timeout: 3) { menu.meetingAnnouncementForTesting == "Meeting transcription complete" }
        XCTAssertTrue(completed)
        XCTAssertNil(menu.requestedNavigationDestination)
    }

    func testHomeHasOneStartAndReceivesScreenMoviesThroughTheNormalHistory() async throws {
        PichiHostedAccessibility.turnOn(for: self)
        let fixture = try await self.makeFixture()
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        let home = await host.settle(timeout: 3) {
            fixture.history.hasLoaded && !host.centers(ofControlsLabelled: AppLocalization.text("Start recording")).isEmpty
        }
        XCTAssertTrue(home, host.dump())
        for name in ["Record screen", "Play video", "Show in Finder"] {
            XCTAssertTrue(host.centers(ofControlsLabelled: AppLocalization.text(name)).isEmpty)
        }
        let config = MeetingCaptureConfiguration(mode: .inRoom, title: "Demo", microphone: .init(captureDeviceID: "", displayName: ""))
        var screen = MeetingSession(configuration: config, timebase: PichiMeetingUIFixtures.timebase)
        screen.profileOwnership = .guest
        screen.state = .completed
        screen.endedAt = screen.startedAt.addingTimeInterval(3)
        screen.isScreenRecording = true
        try screen.validateForPersistence()
        MeetingScreenRecorder.shared.savedRecording.send(screen)
        XCTAssertEqual(fixture.history.sessions.first?.id, screen.id)
        MeetingScreenRecorder.shared.savedRecording.send(screen)
        XCTAssertEqual(fixture.history.sessions.filter { $0.id == screen.id }.count, 1)
        model.route = .newRecording
        let setup = await host.settle(timeout: 3) {
            ["meeting.setup.microphone", "meeting.setup.audio", "meeting.setup.video", "meeting.setup.begin"].allSatisfy {
                AccessibilityTree.element($0, under: host.view) != nil
            }
        }
        XCTAssertTrue(setup, host.dump())
        XCTAssertNil(AccessibilityTree.element("meeting.setup.recordingType", under: host.view))
        XCTAssertNil(AccessibilityTree.element("meeting.screen.begin", under: host.view))
    }

    func testHomeReceivesMenuRecordingAndTitleBeforeFirstMeetingsVisit() async throws {
        let fixture = try await self.makeFixture()
        let menu = MenuBarManager()
        var requests = 0
        func meetings() -> MeetingSessionCoordinator {
            requests += 1
            return fixture.coordinator
        }
        ContentView.configureMeetingUpdates(enabled: false, coordinator: meetings(), menu: menu, history: fixture.history)
        XCTAssertEqual(requests, 0, "Disabled meetings must not create a coordinator")
        ContentView.configureMeetingUpdates(enabled: true, coordinator: meetings(), menu: menu, history: fixture.history)
        XCTAssertEqual(requests, 1)
        fixture.history.followSavedMeetings(from: fixture.coordinator)
        fixture.coordinator.generatedTitleSaved.send(fixture.planning)
        XCTAssertFalse(fixture.history.hasLoaded, "One title cannot stand in for a full catalog")
        await fixture.history.refresh()
        XCTAssertEqual(fixture.history.sessions.count, 2)
        let reads = fixture.loads.count
        let started = try await fixture.coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "Menu recording", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        XCTAssertFalse(fixture.history.sessions.contains { $0.id == started.id })
        let finished = try await fixture.coordinator.stopAndTranscribe()
        XCTAssertEqual(finished.state, .completed)
        XCTAssertEqual(fixture.history.sessions.first?.id, started.id)
        XCTAssertEqual(fixture.history.sessions.first?.segmentCount, finished.segmentCount)
        XCTAssertTrue(fixture.history.sessions.first?.transcriptSegments.isEmpty == true)

        var named = fixture.planning
        named.title = "Generated while on Home"
        named.updatedAt = Date()
        fixture.coordinator.generatedTitleSaved.send(named)
        func title() -> String? { fixture.history.sessions.first { $0.id == named.id }?.title }
        XCTAssertEqual(title(), named.title)
        var notifications = 0
        let observation = fixture.history.objectWillChange.sink { notifications += 1 }
        defer { observation.cancel() }
        fixture.coordinator.generatedTitleSaved.send(named)
        XCTAssertEqual(notifications, 0, "A duplicate event does not invalidate the list")
        fixture.coordinator.generatedTitleSaved.send(fixture.planning)
        XCTAssertEqual(title(), named.title, "A late event cannot restore an old title")
        var foreign = named
        foreign.profileOwnership = .init(profileID: "other", issuer: nil, subject: nil, internalUserID: nil, organizationID: nil, workspaceID: nil)
        foreign.title = "Other profile"
        fixture.coordinator.generatedTitleSaved.send(foreign)
        XCTAssertEqual(title(), named.title)
        foreign.id = UUID()
        fixture.coordinator.generatedTitleSaved.send(foreign)
        XCTAssertFalse(fixture.history.sessions.contains { $0.id == foreign.id })
        XCTAssertEqual(fixture.loads.count, reads, "No second library scan for a saved meeting or title")
        try await fixture.history.prepareForPrivateProfileTransition()
        fixture.coordinator.generatedTitleSaved.send(named)
        XCTAssertTrue(fixture.history.sessions.isEmpty)
    }

    func testRecordingLinksAChosenCalendarEventAndStopsIntoItsResult() async throws {
        let now = Date()
        // Only invitations with a room can be linked.
        var weekly = PichiMeetingUIFixtures.event("Weekly sync", start: now.addingTimeInterval(-60))
        weekly.callLinks = [.init(service: .googleMeet, room: "abc-defg-hij")]
        var review = PichiMeetingUIFixtures.event("Design review", start: now.addingTimeInterval(-120))
        review.callLinks = [.init(service: .googleMeet, room: "xyz-abcd-xyz")]
        let calendar = PichiMeetingUIFakeCalendar(access: .granted, events: [weekly, review])
        let fixture = try await self.makeFixture(calendar: calendar)
        let started = try await fixture.coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "Live review", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        XCTAssertEqual(fixture.coordinator.state, .recording(started.id))
        let host = self.host(fixture)
        defer { host.close() }
        let offered = await host.settle(timeout: 3) { fixture.coordinator.calendarChoices.count == 2 }
        XCTAssertTrue(offered, "Two meetings underway are offered as choices")
        let recording = await host.settle(timeout: 2) { AppServices.shared.meetingNotes?.sessionID == started.id }
        XCTAssertTrue(recording, "The page shows the recording with its notes\n\(host.dump())")

        // The calendar chip is the pull-down whose menu lists the meetings underway.
        var chipFrame: NSRect?
        for popUp in host.popUpButtons().filter(\.pullsDown) where chipFrame == nil {
            let titles = host.chooseFromMenu(at: host.center(of: popUp)) { items in
                items.firstIndex { $0.title == weekly.title }
            }
            if titles?.contains(weekly.title) == true {
                chipFrame = host.frameInWindow(popUp)
                XCTAssertEqual(Set(titles ?? []), [weekly.title, review.title], "The chip offers both meetings")
            }
        }
        if chipFrame == nil && !PichiMeetingUIHost.menusMayBeDrawnInSwiftUI {
            XCTFail("The calendar chip offers the choices\n\(host.dump())")
        }
        if let chipFrame {
            let linked = await host.settle(timeout: 2) { fixture.coordinator.activeSession?.calendarLink?.event.id == weekly.id }
            XCTAssertTrue(linked, "Choosing a meeting links the recording to it")
            let listed = await host.settle(timeout: 2) {
                fixture.history.sessions.first { $0.id == started.id }?.calendarLink?.event.id == weekly.id
            }
            XCTAssertTrue(listed, "The list learns the committed link without a reload")

            // The linked chip, in the same place, offers only to unlink.
            await host.settle(timeout: 0.3)
            let linkedChip = try XCTUnwrap(host.popUpButtons().filter(\.pullsDown).min {
                abs(host.frameInWindow($0).midY - chipFrame.midY) < abs(host.frameInWindow($1).midY - chipFrame.midY)
            }, host.dump())
            let titles = host.chooseFromMenu(at: host.center(of: linkedChip)) { items in
                items.firstIndex { !$0.isSeparatorItem && !$0.isHidden }
            }
            XCTAssertEqual(titles?.count, 1, "The linked chip offers only to unlink: \(titles ?? [])")
            XCTAssertFalse(titles?.contains { [weekly.title, review.title].contains($0) } ?? true)
            let declined = await host.settle(timeout: 2) { fixture.coordinator.activeSession?.calendarLinkDeclined == true }
            XCTAssertTrue(declined, "Not this meeting removes the link and remembers the answer")
            XCTAssertNil(fixture.coordinator.activeSession?.calendarLink)
            let listedDecline = await host.settle(timeout: 2) {
                fixture.history.sessions.first { $0.id == started.id }?.calendarLinkDeclined == true
            }
            XCTAssertTrue(listedDecline, "The list learns the declined link without a reload")
        }
        XCTAssertEqual(fixture.coordinator.state, .recording(started.id), "Calendar choices never stop capture")

        // Stop sits in the canvas's bottom trailing corner.
        let corner = NSRect(x: host.view.bounds.width * 0.55, y: 0, width: host.view.bounds.width * 0.45, height: 70)
        for point in host.candidatePoints(in: corner) where fixture.coordinator.state == .recording(started.id) {
            host.click(point)
            await host.settle(timeout: 0.3) { fixture.coordinator.state != .recording(started.id) }
        }
        let completed = await host.settle(timeout: 5) { fixture.coordinator.state == .completed(started.id) }
        XCTAssertTrue(completed, "Stop transcribes the recording\n\(host.dump())")
        let result = await host.settle(timeout: 2) { AppServices.shared.meetingNotes?.sessionID == started.id && !self.isShowingHome(host) }
        XCTAssertTrue(result, "The page shows the stopped meeting's result, not the list")
    }

    // MARK: - While a meeting is transcribed

    /// Renames the row whose menu carries this title through the menu, the alert and its button.
    private func renameRow(titled title: String, to newTitle: String, in host: PichiMeetingUIHost) async throws {
        let width = host.view.bounds.width
        var seen: [String] = []
        // Up to the heading of the first day, which stands under the search field.
        for y in stride(from: CGFloat(20), to: host.view.bounds.height - 100, by: 12) {
            guard let menu = host.contextMenu(at: NSPoint(x: width * 0.3, y: y)), menu.items.count > 3,
                  menu.items[0].isEnabled else { continue }
            menu.performActionForItem(at: 0)
            let sheet = await host.presentedSheet()
            let alert = try XCTUnwrap(sheet, "Rename opens an alert\n\(host.dump())")
            let field = try XCTUnwrap(PichiMeetingUIHost.allDescendants(NSTextField.self, in: alert.contentView).first { $0.isEditable })
            seen.append(field.stringValue)
            let isTarget = field.stringValue == title
            if isTarget { try host.type(newTitle, into: field) }
            let button = isTarget
                ? PichiMeetingUIHost.actionButton(in: alert)
                : PichiMeetingUIHost.alertButtons(in: alert).first { $0.keyEquivalent == "\u{1b}" }
            try XCTUnwrap(button, PichiMeetingUIHost.describeButtons(in: alert)).performClick(nil)
            await host.settle(timeout: 2) { host.window.attachedSheet == nil }
            if isTarget { return }
        }
        XCTFail("No row can be renamed from \(title); saw \(seen)\n\(host.dump())")
    }

    /// The owner's complaint: about a second after Enter the list still showed the old title.
    func testRenamedRowShowsItsTitleBeforeTheMeetingIsSaved() async throws {
        let fixture = try await self.makeFixture()
        let host = self.host(fixture)
        defer { host.close() }
        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        let id = fixture.planning.id
        let before = try XCTUnwrap(fixture.history.sessions.first { $0.id == id })
        // Each entry is what the list held until the next change. Only a save moves the modification date.
        var shown: [(title: String, isSaved: Bool)] = []
        let observer = fixture.history.objectWillChange.sink { _ in
            guard let session = fixture.history.sessions.first(where: { $0.id == id }) else { return }
            shown.append((session.displayTitle, session.updatedAt != before.updatedAt))
        }
        defer { observer.cancel() }

        try await self.renameRow(titled: "Planning", to: "Planning, second round", in: host)
        let saved = await host.settle(timeout: 3) {
            !fixture.history.isRenaming && fixture.history.sessions.contains { $0.id == id && $0.updatedAt != before.updatedAt }
        }
        XCTAssertTrue(saved, "The title is saved\n\(host.dump())")
        XCTAssertTrue(shown.contains { $0.title == "Planning, second round" && !$0.isSaved }, "The title waited for its save: \(shown)")
        let first = try XCTUnwrap(shown.firstIndex { $0.title == "Planning, second round" })
        XCTAssertTrue(shown[first...].allSatisfy { $0.title == "Planning, second round" }, "The old title came back: \(shown)")
        let stored = try await fixture.store.load(id: id)
        XCTAssertEqual(stored?.title, "Planning, second round")
    }

    /// The page of a meeting being transcribed offers a new recording a moment after it appears: once the audio is saved.
    private func offersNewRecording(whileProcessing session: MeetingSession, _ fixture: Fixture, in host: PichiMeetingUIHost) async -> Bool {
        let offers = await host.settle(timeout: 3) {
            fixture.coordinator.isProcessing && fixture.coordinator.canStartNewRecording
                && AppServices.shared.meetingNotes?.sessionID == session.id
        }
        await host.settle(timeout: 0.3)
        return offers
    }

    private func recordAndStop(_ fixture: Fixture, title: String) async throws -> (MeetingSession, Task<MeetingSession, Error>) {
        fixture.processing.isHeld = true
        let started = try await fixture.coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: title, microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        // A put-aside meeting is read back from the store, which checks its audio files.
        let directory = try await fixture.store.sessionDirectory(for: started.id)
        for chunk in fixture.capture.stopResult?.tracks.flatMap(\.chunks) ?? [] {
            let file = chunk.fileURL(relativeTo: directory)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: Int(chunk.byteCount)).write(to: file)
        }
        return (started, Task { try await fixture.coordinator.stopAndTranscribe() })
    }

    /// The owner's complaint: after Stop the window must stay usable until the transcript is ready. Everything
    /// here is done in the window while transcription is held, and read back from the store.
    func testWindowStaysUsableWhileTheStoppedMeetingIsTranscribed() async throws {
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        let (started, stop) = try await self.recordAndStop(fixture, title: "Budget call")
        let processingShown = await host.settle(timeout: 3) {
            fixture.coordinator.isProcessing && AppServices.shared.meetingNotes?.sessionID == started.id && !self.isShowingHome(host)
        }
        XCTAssertTrue(processingShown, "The page follows the stopped meeting\n\(host.dump())")

        // Back leaves the transcription running and shows the list.
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33), "The processing page can be left")
        let back = await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertTrue(back, "The list is reachable during transcription\n\(host.dump())")
        XCTAssertTrue(fixture.coordinator.isProcessing)

        // Both the meeting being transcribed and another one are renamed from the list and saved at once.
        try await self.renameRow(titled: "Budget call", to: "Budget for the quarter", in: host)
        try await self.renameRow(titled: "Planning", to: "Planning, second round", in: host)
        var savedBusy: MeetingSession?, savedOther: MeetingSession?
        for _ in 0..<200 {
            savedBusy = try await fixture.store.load(id: started.id)
            savedOther = try await fixture.store.load(id: fixture.planning.id)
            if savedBusy?.title == "Budget for the quarter", savedOther?.title == "Planning, second round" { break }
            await host.settle(timeout: 0.02)
        }
        XCTAssertEqual(savedBusy?.title, "Budget for the quarter", "The title is on disk before the transcript is ready")
        XCTAssertEqual(savedOther?.title, "Planning, second round")
        XCTAssertTrue(fixture.coordinator.isProcessing, "Renaming never touches the transcription")

        // Another meeting opens and is read.
        model.route = .meeting(fixture.planning.id)
        let opened = await host.settle(timeout: 2) { self.isShowingParagraph("Hello there.", in: host) }
        XCTAssertTrue(opened, "Another meeting opens during transcription\n\(host.dump())")

        // The finished transcription is saved without taking the page away.
        fixture.processing.finish()
        let finished = try await stop.value
        XCTAssertEqual(finished.title, "Budget for the quarter")
        await host.settle(timeout: 0.6)
        XCTAssertTrue(self.isShowingParagraph("Hello there.", in: host), "The result does not replace the open meeting\n\(host.dump())")
        let stored = try await fixture.store.load(id: started.id)
        XCTAssertEqual(stored?.state, .completed)
        XCTAssertEqual(stored?.title, "Budget for the quarter")
        host.keyEquivalent("[", keyCode: 33)
        let homeAgain = await host.settle(timeout: 2) {
            self.isShowingHome(host) && fixture.history.sessions.contains { $0.id == started.id && $0.state == .completed }
        }
        XCTAssertTrue(homeAgain, "The list holds the finished meeting\n\(host.dump())")
    }

    /// A transcription that fails behind the setup was never shown, so Back and New Recording must not
    /// dismiss it: retention deletes the audio of a dismissed meeting, here right away.
    func testFailureBehindAnotherPageKeepsTheOnlyAudio() async throws {
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let host = self.host(fixture)
        defer { host.close() }
        await host.settle(timeout: 3) { fixture.history.hasLoaded }
        let (started, stop) = try await self.recordAndStop(fixture, title: "Lost call")
        let processingShown = await self.offersNewRecording(whileProcessing: started, fixture, in: host)
        XCTAssertTrue(processingShown, host.dump())
        XCTAssertTrue(host.keyEquivalent("n", keyCode: 45))
        let setup = await host.settle(timeout: 2) { self.isShowingSetup(host) }
        XCTAssertTrue(setup, host.dump())

        fixture.processing.failure = CocoaError(.fileReadCorruptFile)
        fixture.processing.finish()
        _ = try? await stop.value
        await host.settle(timeout: 2) { fixture.coordinator.isQuiescent && fixture.coordinator.activeSession == nil }
        XCTAssertNil(fixture.coordinator.activeSession, "The unseen failure waits in the list, not under the page")
        host.keyEquivalent("[", keyCode: 33)
        let home = await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        host.keyEquivalent("n", keyCode: 45)
        await host.settle(timeout: 0.5)

        let stored = try await fixture.store.load(id: started.id)
        XCTAssertEqual(stored?.state, .failed)
        XCTAssertNil(stored?.recoveryResolvedAt, "Nobody dismissed the failure")
        XCTAssertNil(stored?.retention.audioDeletedAt)
        XCTAssertEqual(stored?.hasRetryableAudio, true, "Retry still has the audio")
    }

    /// The notification about an interrupted recording asks for `.home`. Before, its click showed the meeting
    /// that was open when the recording started.
    func testHomeRouteShowsTheInterruptedMeetingInsteadOfTheOneOpenedEarlier() async throws {
        let fixture = try await self.makeFixture()
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        await host.settle(timeout: 3) { fixture.history.hasLoaded }
        model.route = .meeting(fixture.planning.id)
        let opened = await host.settle(timeout: 2) { AppServices.shared.meetingNotes?.sessionID == fixture.planning.id }
        XCTAssertTrue(opened, host.dump())

        let started = try await fixture.coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "Lost call", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        let emit = try XCTUnwrap(fixture.capture.emit)
        emit(.interrupted(kind: .captureStoppedUnexpectedly, trackID: nil, detail: "Synthetic stop"))
        let returned = await host.settle(timeout: 3) {
            fixture.coordinator.state == .interrupted(started.id) && fixture.coordinator.isQuiescent
                && AppServices.shared.meetingNotes?.sessionID == fixture.planning.id
        }
        XCTAssertTrue(returned, "The page goes back to the meeting opened from the list\n\(host.dump())")

        model.route = .home
        let shown = await host.settle(timeout: 2) { AppServices.shared.meetingNotes?.sessionID == started.id }
        XCTAssertTrue(shown, "The interrupted meeting is on the page\n\(host.dump())")
        XCTAssertFalse(self.isShowingParagraph("Hello there.", in: host))
    }

    /// Command-N on the processing page opens the setup, and the recording started meanwhile takes the
    /// microphone; the transcription continues by itself after it, behind the new meeting's result.
    func testNewRecordingStartsFromTheProcessingPage() async throws {
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let host = self.host(fixture)
        defer { host.close() }
        await host.settle(timeout: 3) { fixture.history.hasLoaded }
        let (first, firstStop) = try await self.recordAndStop(fixture, title: "First call")
        let processingShown = await self.offersNewRecording(whileProcessing: first, fixture, in: host)
        XCTAssertTrue(processingShown, host.dump())

        XCTAssertTrue(host.keyEquivalent("n", keyCode: 45), "The processing page offers a new recording")
        let setup = await host.settle(timeout: 2) { self.isShowingSetup(host) }
        XCTAssertTrue(setup, "The setup replaces the processing page\n\(host.dump())")
        XCTAssertTrue(fixture.coordinator.isProcessing, "Opening the setup does not stop the transcription")

        let second = try await fixture.coordinator.startRecording(configuration: MeetingCaptureConfiguration(
            mode: .inRoom, title: "Second call", microphone: MeetingMicrophoneIdentity(captureDeviceID: "mic-1", displayName: "Mic")))
        XCTAssertTrue(fixture.coordinator.isRecording)
        XCTAssertTrue(fixture.coordinator.waitingProcessing.contains(first.id))
        _ = try await firstStop.value
        let recordingShown = await host.settle(timeout: 2) { AppServices.shared.meetingNotes?.sessionID == second.id }
        XCTAssertTrue(recordingShown, "The page shows the live recording\n\(host.dump())")

        fixture.processing.finish()
        let secondResult = try await fixture.coordinator.stopAndTranscribe()
        XCTAssertEqual(secondResult.state, .completed)
        var stored: MeetingSession?
        for _ in 0..<500 where stored?.state != .completed {
            stored = try await fixture.store.load(id: first.id)
            await host.settle(timeout: 0.02)
        }
        XCTAssertEqual(stored?.state, .completed, "The first meeting is finished without anybody asking")
        XCTAssertTrue(fixture.coordinator.waitingProcessing.isEmpty)
    }

    // MARK: - A transcription that waits for another meeting

    /// The first meeting waits, and the second is stopped outside the window and transcribed while held.
    /// Returns before the second one is finished; `finish(holding:)` then lets only it through.
    private func recordOverATranscription(_ fixture: Fixture, host: PichiMeetingUIHost)
        async throws -> (first: MeetingSession, second: MeetingSession, stop: Task<MeetingSession, Error>)
    {
        await host.settle(timeout: 3) { fixture.history.hasLoaded }
        let (first, firstStop) = try await self.recordAndStop(fixture, title: "First call")
        let processingShown = await self.offersNewRecording(whileProcessing: first, fixture, in: host)
        XCTAssertTrue(processingShown, host.dump())
        XCTAssertTrue(host.keyEquivalent("n", keyCode: 45))
        let setup = await host.settle(timeout: 2) { self.isShowingSetup(host) }
        XCTAssertTrue(setup, host.dump())
        let (second, secondStop) = try await self.recordAndStop(fixture, title: "Second call")
        _ = try await firstStop.value
        let shown = await host.settle(timeout: 3) {
            fixture.coordinator.isProcessing && AppServices.shared.meetingNotes?.sessionID == second.id
        }
        XCTAssertTrue(shown, "The page follows the recording stopped outside the window\n\(host.dump())")
        XCTAssertTrue(fixture.coordinator.waitingProcessing.contains(first.id))
        return (first, second, secondStop)
    }

    private func isTranscribing(_ session: MeetingSession, in fixture: Fixture) -> Bool {
        if case let .processing(id, _) = fixture.coordinator.state { return id == session.id }
        return false
    }

    /// The setup page was open when the recording began. Its result must not give way to that setup when
    /// the waiting meeting continues.
    func testResultStaysWhenTheWaitingMeetingContinues() async throws {
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let host = self.host(fixture)
        defer { host.close() }
        let (first, second, stop) = try await self.recordOverATranscription(fixture, host: host)

        fixture.processing.finish(holding: [first.id])
        let result = try await stop.value
        XCTAssertEqual(result.state, .completed)
        let continued = await host.settle(timeout: 3) { self.isTranscribing(first, in: fixture) }
        XCTAssertTrue(continued, "The waiting meeting continues by itself")
        await host.settle(timeout: 0.6)
        XCTAssertEqual(AppServices.shared.meetingNotes?.sessionID, second.id, "The result stays on the page\n\(host.dump())")

        fixture.processing.finish()
        await host.settle(timeout: 3) { fixture.coordinator.isQuiescent }
        await host.settle(timeout: 0.4)
        XCTAssertEqual(AppServices.shared.meetingNotes?.sessionID, second.id, "Nor does the other result replace it")
    }

    /// The person left the second meeting for the list and searches it. Neither its result nor the meeting
    /// that continues next may take the list away.
    /// The menu bar, a shortcut or a detected call begins a recording while the list is in use.
    func testARecordingBegunElsewhereClosesTheListsAlertAndSearch() async throws {
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let host = self.host(fixture)
        defer { host.close() }
        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        let search = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable && host.isOnPage($0) })
        try host.type("Plan", into: search)
        await host.settle(timeout: 0.5)
        var menu: NSMenu?
        for y in stride(from: CGFloat(20), to: host.view.bounds.height - 100, by: 12) where menu == nil {
            menu = host.contextMenu(at: NSPoint(x: host.view.bounds.width * 0.3, y: y)).flatMap { $0.items.count > 3 ? $0 : nil }
        }
        let rowMenu = try XCTUnwrap(menu, "The row found by the search has its menu\n\(host.dump())")
        rowMenu.performActionForItem(at: 0)
        let alert = await host.presentedSheet()
        XCTAssertNotNil(alert, "Rename opens an alert")

        let (recording, stop) = try await self.recordAndStop(fixture, title: "Second call")
        let closed = await host.settle(timeout: 3) { host.window.attachedSheet == nil }
        XCTAssertTrue(closed, "The alert goes with its list, whose buttons no longer work")
        rowMenu.performActionForItem(at: 0)
        await host.settle(timeout: 0.5) { host.window.attachedSheet != nil }
        XCTAssertNil(host.window.attachedSheet, "A menu still open when the page came asks for no alert either")
        fixture.processing.finish()
        _ = try await stop.value
        let listed = await host.settle(timeout: 3) { fixture.history.sessions.contains { $0.id == recording.id } }
        XCTAssertTrue(listed)

        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        let back = await host.settle(timeout: 3) { self.isShowingHome(host) && search.stringValue.isEmpty }
        XCTAssertTrue(back, "The old search would hide the new meeting\n\(host.dump())")
        let planning = try await fixture.store.load(id: fixture.planning.id)
        XCTAssertEqual(planning?.title, "Planning", "Nothing was renamed")
    }

    /// Another page of the app takes this one out of the window, where SwiftUI sees nothing of the recording.
    func testARecordingMadeBehindAnotherPageClearsTheListsSearch() async throws {
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let host = self.host(fixture)
        defer { host.close() }
        let home = await host.settle(timeout: 3) { fixture.history.hasLoaded && self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        func searchField() -> NSTextField? { host.descendants(NSTextField.self).first { $0.isEditable && host.isOnPage($0) } }
        try host.type("Plan", into: XCTUnwrap(searchField()))
        await host.settle(timeout: 0.5)

        host.window.contentView = NSView()
        let (recording, stop) = try await self.recordAndStop(fixture, title: "Second call")
        fixture.processing.finish()
        _ = try await stop.value
        host.window.contentView = host.view

        let listed = await host.settle(timeout: 3) { fixture.history.sessions.contains { $0.id == recording.id } }
        XCTAssertTrue(listed)
        if !self.isShowingHome(host) { XCTAssertTrue(host.keyEquivalent("[", keyCode: 33)) }
        let cleared = await host.settle(timeout: 3) { self.isShowingHome(host) && searchField()?.stringValue == "" }
        XCTAssertTrue(cleared, "The old search would hide the new meeting\n\(host.dump())")
    }

    func testListKeepsItsSearchWhileMeetingsFinishBehindIt() async throws {
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let host = self.host(fixture)
        defer { host.close() }
        let (first, _, stop) = try await self.recordOverATranscription(fixture, host: host)
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        let home = await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertTrue(home, host.dump())
        let search = try XCTUnwrap(host.descendants(NSTextField.self).first { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor })
        try host.type("Plan", into: search)
        await host.settle(timeout: 0.3)
        host.window.makeFirstResponder(nil)

        func assertSearching(_ moment: String) {
            XCTAssertTrue(self.isShowingHome(host), "\(moment)\n\(host.dump())")
            XCTAssertTrue(host.descendants(NSTextField.self).contains { $0.isEditable && $0.stringValue == "Plan" },
                          "\(moment): the search is still there\n\(host.dump())")
        }
        assertSearching("Before the result")
        fixture.processing.finish(holding: [first.id])
        _ = try await stop.value
        let continued = await host.settle(timeout: 3) { self.isTranscribing(first, in: fixture) }
        XCTAssertTrue(continued)
        await host.settle(timeout: 0.6)
        assertSearching("After the second meeting")
        fixture.processing.finish()
        await host.settle(timeout: 3) { fixture.coordinator.isQuiescent }
        await host.settle(timeout: 0.4)
        assertSearching("After the first meeting")
    }

    /// A waiting meeting opened from the list is followed through its transcription to its result, and one
    /// Back leaves it.
    func testOpenWaitingMeetingIsFollowedToItsResult() async throws {
        let fixture = try await self.makeFixture()
        defer { fixture.processing.finish() }
        let model = RouteModel()
        let host = self.host(fixture, model: model)
        defer { host.close() }
        let (first, _, stop) = try await self.recordOverATranscription(fixture, host: host)
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        let listed = await host.settle(timeout: 3) {
            self.isShowingHome(host) && fixture.history.sessions.contains { $0.id == first.id }
        }
        XCTAssertTrue(listed, host.dump())
        model.route = .meeting(first.id)
        let opened = await host.settle(timeout: 2) { AppServices.shared.meetingNotes?.sessionID == first.id }
        XCTAssertTrue(opened, "A waiting meeting opens\n\(host.dump())")

        fixture.processing.finish(holding: [first.id])
        _ = try await stop.value
        let continued = await host.settle(timeout: 3) { self.isTranscribing(first, in: fixture) }
        XCTAssertTrue(continued)
        await host.settle(timeout: 0.6)
        XCTAssertEqual(AppServices.shared.meetingNotes?.sessionID, first.id, "The page stays on its meeting\n\(host.dump())")
        fixture.processing.finish()
        let finished = await host.settle(timeout: 3) {
            fixture.coordinator.isQuiescent && fixture.coordinator.state == .completed(first.id)
        }
        XCTAssertTrue(finished)
        await host.settle(timeout: 0.4)
        XCTAssertEqual(AppServices.shared.meetingNotes?.sessionID, first.id)
        XCTAssertTrue(host.keyEquivalent("[", keyCode: 33))
        let home = await host.settle(timeout: 2) { self.isShowingHome(host) }
        XCTAssertTrue(home, "One Back returns to the list\n\(host.dump())")
    }
}
