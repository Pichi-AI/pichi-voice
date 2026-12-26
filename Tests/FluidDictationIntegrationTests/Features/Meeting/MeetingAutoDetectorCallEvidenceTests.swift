@testable import FluidVoice_Debug
import Foundation
import PichiCallObservation
import XCTest

// Moved from MeetingAutoDetectorTests.swift, a parent file. The fakes and the harness below are local copies
// of its private ones, trimmed to the members these tests use.

@MainActor
private final class FakeClock: MeetingClockProviding {
    var current: Date
    init(_ date: Date = Date(timeIntervalSince1970: 1_700_000_000)) { self.current = date }
    func now() -> Date { self.current }
}

@MainActor
private final class FakeWorkspaceEvents: WorkspaceEventsProviding {
    var onEvent: ((WorkspaceEvent) -> Void)?
    var frontmostProcessID: Int32?
    /// Applications already running, reported like the live monitor's backfill.
    var running: [WorkspaceEvent] = []
    func start(isRegistryApp: @escaping (String) -> Bool, onBackfill: @escaping ([WorkspaceEvent]) -> Void) {
        let backfill = self.running.filter { isRegistryApp($0.bundleIdentifier) }
        if !backfill.isEmpty { onBackfill(backfill) }
    }
    func stop() {}
}

@MainActor
private final class FakeMicActivity: MicActivitySignalProviding {
    var onEdge: ((MicActivityEdge) -> Void)?
    func start() {}
    func stop() {}
}

@MainActor
private final class FakeAudioProcessActivity: AudioProcessActivityProviding {
    var browserInput: Bool?

    func snapshot() async -> AudioProcessActivitySnapshot {
        guard let browserInput else { return .init(processes: [], owners: [], queryState: .valid) }
        let path = "/Applications/Google Chrome.app"
        let chrome = MeetingProcessOwner(processID: 8, bundleIdentifier: "com.google.Chrome", bundlePath: path)
        let browser = AudioProcessDescriptor(
            processID: 8,
            bundleIdentifier: "com.google.Chrome",
            executablePath: path + "/Contents/MacOS/Google Chrome",
            isInputRunning: browserInput,
            isOutputRunning: true
        )
        return .init(processes: [browser], owners: [chrome], queryState: .valid)
    }
}

@MainActor
private final class FakeWindowSnapshotProvider: WindowSnapshotProviding {
    func snapshot(interestPIDs: Set<Int32>) -> [WindowSnapshot] { [] }
    func titles(processID: Int32) async -> [String] { [] }
}

@MainActor
private final class FakeBrowserTabReader: BrowserTabReading {
    var result: BrowserTabURL?
    var readPIDs: [Int32] = []
    func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? {
        self.readPIDs.append(processID)
        return self.result
    }
}

@MainActor
private final class FakeActivityGate: DetectionActivityGate {
    var isIdle = true
    func preflightPasses() -> Bool { true }
}

/// Plain reference box so the detector's enablement closures don't need to capture `self` while
/// `DetectorHarness` is still mid-initialization.
@MainActor
private final class ToggleFlags {
    var nativeEnabled = true
    var browserEnabled = true
    var lastSpeechAt: Date?
}

@MainActor
private final class DetectorHarness {
    let clock = FakeClock()
    let gate = FakeActivityGate()
    let flags = ToggleFlags()
    let audioProcessActivity = FakeAudioProcessActivity()
    let windowProvider = FakeWindowSnapshotProvider()
    let workspace = FakeWorkspaceEvents()
    let browserReader = FakeBrowserTabReader()
    var prompts: [MeetingAutoDetector.PromptRequest] = []
    var nudges = 0
    let detector: MeetingAutoDetector

    init() {
        let flags = self.flags
        self.detector = MeetingAutoDetector(
            workspaceEvents: self.workspace,
            micActivity: FakeMicActivity(),
            audioProcessActivity: self.audioProcessActivity,
            windowSnapshotProvider: self.windowProvider,
            browserTabReader: self.browserReader,
            activityGate: self.gate,
            clock: self.clock,
            isNativeDetectionEnabled: { flags.nativeEnabled },
            isBrowserDetectionEnabled: { flags.browserEnabled },
            lastSpeechAt: { flags.lastSpeechAt },
            rejectionLogger: { _ in }
        )
        self.detector.onPromptRequested = { [weak self] request in self?.prompts.append(request) }
        self.detector.onStillRecordingNudge = { [weak self] in self?.nudges += 1 }
        self.detector.onStillRecordingNudgeWithdrawn = {}
        self.detector.onEpisodeInvalidated = { _ in }
        // The host's own session must not decide a test: with the screen locked or the lid closed
        // every re-arm would be deferred. Tests of the lock screen set their own session.
        self.detector.sessionInfo = { [:] }
    }

    func advance(_ seconds: TimeInterval) {
        self.clock.current.addTimeInterval(seconds)
    }

    /// A Google Meet call in Chrome, confirmed from the front tab.
    @discardableResult
    func confirmChromeMeet(pid: Int32 = 8) -> UUID? {
        self.workspace.frontmostProcessID = pid
        self.detector.handleBackfill([.init(kind: .launched, bundleIdentifier: "com.google.Chrome", processID: pid)])
        self.detector.handleBrowserTabURL(.init(host: "meet.google.com", path: "/abc-defg-hij"), pid: pid, bundleIdentifier: "com.google.Chrome", at: self.clock.now())
        self.detector.handleMicEdge(.init(isActive: true), at: self.clock.now())
        return self.prompts.last?.episodeID
    }

    /// Teams keeps a window open all day, so only its audio says whether a call is on.
    @discardableResult
    func confirmTeams(pid: Int32 = 300) -> UUID? {
        self.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "com.microsoft.teams2", processID: pid), at: self.clock.now())
        self.detector.handleWindowSnapshot([.init(processID: pid, windowID: 950, title: nil, layer: 0)], at: self.clock.now())
        self.detector.handleMicEdge(.init(isActive: true), at: self.clock.now())
        return self.prompts.last?.episodeID
    }
}

@MainActor
final class MeetingAutoDetectorCallEvidenceTests: XCTestCase {
    private nonisolated struct TabProbe: MeetingCommunicationObservationReading {
        let snapshots: [CommunicationObservationSnapshot]
        func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?,
                     allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                     completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void) {
            completion(snapshots.compactMap { snapshot in
                guard let evidence = modules.resolve(snapshot) else { return nil }
                return .init(snapshot: snapshot, evidence: evidence, acquiredAtHostTime: 1)
            })
        }

        func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?,
                       documentVersion: MeetingAXDocumentVersion?) -> Bool { true }
    }

    func testMeetPreviewConflictCannotFallBackToLegacyConnectedTab() async throws {
        let h = DetectorHarness()
        let chrome = "com.google.Chrome"
        let room = "/abc-defg-hij"
        h.workspace.frontmostProcessID = 8
        h.detector.handleBackfill([.init(kind: .launched, bundleIdentifier: chrome, processID: 8)])
        h.browserReader.result = .init(host: "meet.google.com", path: room, callState: .inCall)
        let leave = CommunicationControlSnapshot(role: "AXButton", labels: ["Leave call"])
        let join = CommunicationControlSnapshot(role: "AXButton", labels: ["Join now"])
        func snapshot(_ controls: [CommunicationControlSnapshot], path: String) -> CommunicationObservationSnapshot {
            .init(bundleIdentifier: chrome, processID: 8, windowID: 12, documentURL: "https://meet.google.com" + path, controls: controls)
        }
        func read(_ snapshots: [CommunicationObservationSnapshot]) async -> BrowserTabURL? {
            let reader = MeetingModuleBrowserTabReader(legacy: h.browserReader, probe: TabProbe(snapshots: snapshots))
            return await reader.frontmostTabURL(bundleIdentifier: chrome, processID: 8)
        }
        let preview = snapshot([join], path: room)
        let connected = snapshot([leave], path: room)
        let conflict = await read([snapshot([leave, join], path: room)])
        XCTAssertNil(conflict)
        h.detector.handleBrowserTabURL(conflict, pid: 8, bundleIdentifier: chrome, at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        XCTAssertTrue(h.prompts.isEmpty)
        let duplicate = await read([preview, connected])
        XCTAssertNil(duplicate)
        let other = await read([snapshot([join, leave], path: "/xyz-abcd-efg")])
        XCTAssertEqual(other?.communicationModuleID, "google-meet")
        let live = await read([connected])
        XCTAssertEqual(live?.communicationCallState, .inCall)
        h.detector.handleBrowserTabURL(live, pid: 8, bundleIdentifier: chrome, at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testTeamsLobbyNeedsCallControlsEvenWithAnActiveMicrophone() {
        for (host, path) in [("teams.live.com", "/v2/pre-join"), ("teams.microsoft.com", "/PREJOIN/meetup-join/123")] {
            let h = DetectorHarness()
            let chrome = "com.google.Chrome"
            h.workspace.frontmostProcessID = 8
            h.detector.handleBackfill([.init(kind: .launched, bundleIdentifier: chrome, processID: 8)])
            var tab = BrowserTabURL(host: host, path: path)
            h.detector.handleBrowserTabURL(tab, pid: 8, bundleIdentifier: chrome, at: h.clock.now())
            h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
            XCTAssertTrue(h.prompts.isEmpty, host)
            tab.communicationModuleID = "microsoft-teams"
            tab.communicationCallState = .inCall
            tab.callState = .inCall
            h.detector.handleBrowserTabURL(tab, pid: 8, bundleIdentifier: chrome, at: h.clock.now())
            XCTAssertEqual(h.prompts.count, 1, host)
        }
    }

    func testSameRoomStillConnectedSupersedesMicrophoneReleaseAndWithdrawsCountdown() async throws {
        let h = DetectorHarness()
        let episode = try XCTUnwrap(h.confirmChromeMeet())
        XCTAssertTrue(h.detector.startTapped(episodeID: episode))
        var withdrawals = 0
        h.detector.onStillRecordingNudgeWithdrawn = { withdrawals += 1 }
        h.audioProcessActivity.browserInput = true
        await h.detector.pollAudioProcessActivity(at: h.clock.now())
        h.audioProcessActivity.browserInput = false
        await h.detector.pollAudioProcessActivity(at: h.clock.now())
        func report(_ state: MeetingBrowserCallState) {
            let tab = BrowserTabURL(host: "meet.google.com", path: "/abc-defg-hij", callState: state)
            h.detector.handleBrowserTabURL(tab, pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
            h.detector.tick(at: h.clock.now())
        }
        h.advance(MeetingAutoDetector.endSignalGraceSeconds + 1)
        report(.inCall)
        XCTAssertEqual(h.nudges, 0)
        await h.detector.pollAudioProcessActivity(at: h.clock.now())
        h.advance(MeetingAutoDetector.endSignalGraceSeconds + 1)
        report(.unknown)
        XCTAssertEqual(h.nudges, 1)
        report(.inCall)
        report(.inCall)
        XCTAssertEqual(withdrawals, 1)
        report(.ended)
        h.advance(MeetingAutoDetector.browserPostCallGraceSeconds + 1)
        h.detector.tick(at: h.clock.now())
        XCTAssertEqual(h.nudges, 2)
    }

    func testPhaseOfAnEarlierMeetingTabDoesNotBlockTheNextMeeting() {
        let h = DetectorHarness()
        h.workspace.frontmostProcessID = 8
        h.detector.handleBackfill([.init(kind: .launched, bundleIdentifier: "com.google.Chrome", processID: 8)])
        var first = BrowserTabURL(host: "meet.google.com", path: "/abc-defg-hij")
        first.communicationCallState = .prejoin
        first.communicationModuleID = "google-meet"
        h.detector.handleBrowserTabURL(first, pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        h.detector.handleBrowserTabURL(.init(host: "meet.google.com", path: "/abc-defg-hij"), pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        XCTAssertTrue(h.prompts.isEmpty, "An unreadable read of the same tab does not prove that the preview was joined")
        first.callState = .ended
        first.communicationCallState = .ended
        h.detector.handleBrowserTabURL(first, pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: false), at: h.clock.now())
        h.advance(600)
        // The next meeting is readable only by its address so far.
        h.detector.handleBrowserTabURL(.init(host: "meet.google.com", path: "/xyz-abcd-efg"), pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testEndedPhaseOfAClosedCallWindowDoesNotBlockTheNextCall() {
        let h = DetectorHarness()
        h.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "com.microsoft.teams2", processID: 300), at: h.clock.now())
        h.detector.handleWindowSnapshot([.init(processID: 300, windowID: 950, title: "Call", layer: 0, communicationCallState: .ended)], at: h.clock.now())
        h.advance(600)
        h.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "com.microsoft.teams2", processID: 300), at: h.clock.now())
        h.detector.handleWindowSnapshot([.init(processID: 300, windowID: 951, title: "Call", layer: 0)], at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertEqual(h.detector.automaticTarget?.windowID, 951)
    }

    func testEndOfAnEarlierCallDoesNotAskDuringTheNextRecording() throws {
        let h = DetectorHarness()
        let episode = try XCTUnwrap(h.confirmTeams())
        XCTAssertTrue(h.detector.startTapped(episodeID: episode))
        h.detector.handleWindowSnapshot([.init(processID: 300, windowID: 950, title: "Call", layer: 0, communicationCallState: .ended)], at: h.clock.now())
        h.advance(MeetingAutoDetector.browserPostCallGraceSeconds + 1)
        h.detector.tick(at: h.clock.now())
        XCTAssertEqual(h.nudges, 1)
        h.detector.recordingStopped()
        h.advance(600)
        // The next call shows no readable phase, only its window and audio.
        h.gate.isIdle = false
        h.detector.handleWindowSnapshot([.init(processID: 300, windowID: 951, title: "Call", layer: 0)], at: h.clock.now())
        h.detector.recordingStarted(sessionID: MeetingSessionID(), application: .init(
            bundleIdentifier: "com.microsoft.teams2", processID: 300, displayName: "Teams"
        ))
        h.detector.handleAudioProcessActivity(true, pid: 300, at: h.clock.now())
        h.flags.lastSpeechAt = h.clock.now()
        h.detector.tick(at: h.clock.now())
        XCTAssertEqual(h.nudges, 1, "The previous call's end must not end this recording")
    }

    func testTeamsMainAndCallWindowsStillGiveWindowEvidence() {
        let h = DetectorHarness()
        h.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "com.microsoft.teams2", processID: 300), at: h.clock.now())
        // Front to back, as the window server lists them; neither window has a readable phase.
        h.detector.handleWindowSnapshot([951, 950].map { .init(processID: 300, windowID: $0, title: nil, layer: 0) }, at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertEqual(h.detector.automaticTarget?.windowID, 951)
    }

    func testCallRunningAcrossSleepIsDetectedAgainWithoutSwitchingApplications() {
        let h = DetectorHarness()
        h.workspace.running = [.init(kind: .launched, bundleIdentifier: "us.zoom.xos", processID: 100)]
        h.workspace.frontmostProcessID = 100
        h.detector.start(externallyDriven: true)
        defer { h.detector.stop() }
        h.detector.disarmAndClearTransientState()
        h.advance(600)
        h.detector.rearmAfterTransientDisarm()
        h.detector.handleWindowSnapshot([.init(processID: 100, windowID: 900, title: "Zoom Meeting", layer: 0)], at: h.clock.now())
        h.detector.handleAudioProcessActivity(true, pid: 100, at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertEqual(h.detector.automaticTarget?.windowID, 900)
    }

    func testBrowserIsNoLongerReadOnceTheCallEpisodeHasEnded() async throws {
        let h = DetectorHarness()
        h.detector.start(externallyDriven: true)
        defer { h.detector.stop() }
        _ = try XCTUnwrap(h.confirmChromeMeet())
        h.detector.handleBrowserTabURL(.init(host: "example.com", path: "/"), pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        h.advance(MeetingAutoDetector.micReleaseEpisodeEndSeconds + 1)
        h.detector.tick(at: h.clock.now())
        h.advance(3)
        await h.detector.pollTick()
        let reads = h.browserReader.readPIDs.count
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertEqual(h.browserReader.readPIDs.count, reads, "Idle detection does not read the browser through Accessibility")
        // A new call still starts at the microphone edge, as before the first call.
        h.detector.handleMicEdge(.init(isActive: false), at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertEqual(h.browserReader.readPIDs.count, reads + 1)
    }

    func testPromptNamesAServiceRecognizedByAModule() {
        let h = DetectorHarness()
        h.workspace.frontmostProcessID = 8
        h.detector.handleBackfill([.init(kind: .launched, bundleIdentifier: "com.google.Chrome", processID: 8)])
        var url = BrowserTabURL(host: "telemost.yandex.ru", path: "/j/12345678901234")
        url.communicationCallState = .inCall
        url.communicationModuleID = "yandex-telemost"
        h.detector.handleBrowserTabURL(url, pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertEqual(h.prompts.first?.serviceName, "Яндекс Телемост")
        XCTAssertEqual(MeetingAutoDetector.serviceName(forEvidenceKey: "url:meet.google.com/abc-defg-hij"), "Google Meet")
        XCTAssertNil(MeetingAutoDetector.serviceName(forEvidenceKey: "url:example.com/j/1"))
        XCTAssertNil(MeetingAutoDetector.serviceName(forEvidenceKey: "win:900"))
    }

    /// Call controls are watched in every browser whose call address the registry reads, so a browser the
    /// parent adds (Helium, #1480) never offers a call whose mute and leave buttons go unobserved.
    func testCallControlsAreObservedInEveryBrowserTheRegistryReads() {
        let observed = Set(MeetingCommunicationProfiles.browsers)
        XCTAssertTrue(MeetingAppRegistry.browserBundleIdentifiers.isSubset(of: observed),
                      "Missing: \(MeetingAppRegistry.browserBundleIdentifiers.subtracting(observed).sorted())")
        XCTAssertTrue(observed.contains("net.imput.helium"))
        XCTAssertEqual(observed.count, MeetingCommunicationProfiles.browsers.count, "No browser is listed twice")
    }

    func testRecurringMeetingLinkIsDetectedAfterItsEndedPhase() {
        let h = DetectorHarness()
        h.workspace.frontmostProcessID = 8
        h.detector.handleBackfill([.init(kind: .launched, bundleIdentifier: "com.google.Chrome", processID: 8)])
        var ended = BrowserTabURL(host: "meet.google.com", path: "/abc-defg-hij")
        ended.callState = .ended
        ended.communicationCallState = .ended
        ended.communicationModuleID = "google-meet"
        h.detector.handleBrowserTabURL(ended, pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        h.advance(24 * 3600)
        // The next day the same link is joined; the module cannot read the phase this time.
        let link = BrowserTabURL(host: "meet.google.com", path: "/abc-defg-hij")
        h.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "com.google.Chrome", processID: 8), at: h.clock.now())
        h.detector.handleBrowserTabURL(link, pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        XCTAssertTrue(h.prompts.isEmpty, "Only a read after the new audio can tell that the page no longer shows the end")
        h.advance(3)
        h.detector.handleBrowserTabURL(link, pid: 8, bundleIdentifier: "com.google.Chrome", at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testBringingTheOtherTeamsWindowForwardIsNotANewCall() throws {
        let h = DetectorHarness()
        h.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "com.microsoft.teams2", processID: 300), at: h.clock.now())
        h.detector.handleWindowSnapshot([951, 950].map { .init(processID: 300, windowID: $0, title: nil, layer: 0) }, at: h.clock.now())
        h.detector.handleMicEdge(.init(isActive: true), at: h.clock.now())
        let episode = try XCTUnwrap(h.prompts.last?.episodeID)
        h.detector.timeoutDismissed(episodeID: episode)
        h.advance(10)
        // The user clicks the main window; the call window is still open behind it.
        h.detector.handleWindowSnapshot([950, 951].map { .init(processID: 300, windowID: $0, title: nil, layer: 0) }, at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1, "A timed-out call is not offered again in the same meeting")
        XCTAssertEqual(h.detector.automaticTarget?.windowID, 951)
    }

    func testCallAppInTheBackgroundIsDetectedAfterUnlock() {
        let h = DetectorHarness()
        h.detector.sessionInfo = { [:] }
        h.workspace.running = [.init(kind: .launched, bundleIdentifier: "us.zoom.xos", processID: 100)]
        h.detector.start(externallyDriven: true)
        defer { h.detector.stop() }
        h.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "us.zoom.xos", processID: 100), at: h.clock.now())
        h.advance(120)
        h.workspace.frontmostProcessID = 500 // the user takes notes in an app that is not a call app
        h.detector.disarmAndClearTransientState()
        h.advance(60)
        h.detector.rearmAfterTransientDisarm(screenJustUnlocked: true)
        h.detector.handleWindowSnapshot([.init(processID: 100, windowID: 900, title: "Zoom Meeting", layer: 0)], at: h.clock.now())
        h.detector.handleAudioProcessActivity(true, pid: 100, at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testDisplayWakingOnTheLockScreenDoesNotOfferTheCall() {
        let h = DetectorHarness()
        var locked = true
        h.detector.sessionInfo = { locked ? ["CGSSessionScreenIsLocked": true] : [:] }
        h.workspace.running = [.init(kind: .launched, bundleIdentifier: "us.zoom.xos", processID: 100)]
        h.workspace.frontmostProcessID = 100
        h.detector.start(externallyDriven: true)
        defer { h.detector.stop() }
        h.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "us.zoom.xos", processID: 100), at: h.clock.now())
        h.detector.disarmAndClearTransientState() // lock
        h.detector.disarmAndClearTransientState() // display sleeps
        h.advance(60)
        h.detector.rearmAfterTransientDisarm() // display wakes on the lock screen
        h.detector.handleWindowSnapshot([.init(processID: 100, windowID: 900, title: "Zoom Meeting", layer: 0)], at: h.clock.now())
        h.detector.handleAudioProcessActivity(true, pid: 100, at: h.clock.now())
        XCTAssertTrue(h.prompts.isEmpty, "Nothing is offered while the screen is locked")
        locked = false
        h.advance(5)
        h.detector.rearmAfterTransientDisarm(screenJustUnlocked: true)
        h.detector.handleWindowSnapshot([.init(processID: 100, windowID: 900, title: "Zoom Meeting", layer: 0)], at: h.clock.now())
        h.detector.handleAudioProcessActivity(true, pid: 100, at: h.clock.now())
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertFalse(MeetingAutoDetector.sessionIsInteractive(["kCGSSessionOnConsoleKey": false], screenJustUnlocked: true))
        XCTAssertTrue(MeetingAutoDetector.sessionIsInteractive(["CGSSessionScreenIsLocked": true], screenJustUnlocked: true))
    }

    func testHoldPhaseEndsWithItsWindowSoTheEndQuestionCanFollow() {
        let h = DetectorHarness()
        self.synchronize(h, self.session())
        h.detector.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: "us.zoom.xos", processID: 100), at: h.clock.now())
        h.detector.handleWindowSnapshot([.init(processID: 100, windowID: 900, title: "Zoom Meeting", layer: 0,
                                                communicationCallState: .onHold)], at: h.clock.now())
        h.detector.handleAudioProcessActivity(true, pid: 100, at: h.clock.now())
        // The call window closes and the application lets go of its audio.
        h.detector.handleWindowSnapshot([], at: h.clock.now())
        h.detector.handleAudioProcessActivity(false, pid: 100, at: h.clock.now())
        h.advance(MeetingAutoDetector.endSignalGraceSeconds + 1)
        h.detector.tick(at: h.clock.now())
        XCTAssertEqual(h.nudges, 1)
    }

    private func session(bundle: String? = "us.zoom.xos", pid: Int32? = 100) -> MeetingSession {
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: bundle == nil ? .inRoom : .onlineCall,
                title: "End detection fixture",
                application: bundle.map { MeetingApplicationIdentity(bundleIdentifier: $0, processID: pid, displayName: "Call") },
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "fixture-mic", displayName: "Microphone")
            ),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1)
        )
        session.state = .recording
        return session
    }

    private func synchronize(_ h: DetectorHarness, _ session: MeetingSession, state: MeetingCoordinatorState? = nil) {
        AppServices.synchronizeMeetingEndWatch(state: state ?? .recording(session.id), session: session, detector: h.detector)
    }
}
