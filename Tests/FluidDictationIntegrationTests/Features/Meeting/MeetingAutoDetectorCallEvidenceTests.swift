@testable import FluidVoice_Debug
import Foundation
import os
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
    var pendingPID: Int32?
    var focusChanged: (@MainActor () -> Void)?
    func observePendingJoin(processID: Int32?, changed: @escaping @MainActor () -> Void) {
        pendingPID = processID
        focusChanged = processID == nil ? nil : changed
    }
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
    private(set) var starts = 0
    private(set) var stops = 0
    func start() { self.starts += 1 }
    func stop() { self.stops += 1 }
}

@MainActor
private final class PageChanges: MeetingBrowserSignalListening {
    var changed: (@MainActor () -> Void)?
    func start(_ changed: @escaping @MainActor () -> Void) { self.changed = changed }
    func stop() { self.changed = nil }
    func forget(_ pid: Int32) {}
    func evidence(for pid: Int32) -> MeetingBrowserEvidence { .absent }
    func endRestriction() -> MeetingBrowserEndRestriction? { nil }
    func ended(_ room: MeetingBrowserSignal.Room, pid: Int32) -> Bool { false }
    func matchesRoom(_ room: MeetingBrowserSignal.Room, document: String) -> Bool? { nil }
}

@MainActor
private final class InputChanges: MeetingProcessInputObserving {
    var changed: (@MainActor @Sendable () -> Void)?
    func start(_ changed: @escaping @MainActor @Sendable () -> Void) { self.changed = changed }
    func stop() { self.changed = nil }
}

@MainActor
private final class FakeAudioProcessActivity: AudioProcessActivityProviding {
    var browserInput: Bool?
    var inputEvents: (any MeetingProcessInputObserving)?
    var reading: AudioProcessActivitySnapshot?
    var snapshots = 0
    var duringRead: (() -> Void)?
    var waitForDrain = false
    var recovery: (@MainActor () -> Void)?
    var waitingForRecovery: (() -> Void)?
    var requests = 0

    func retryWhenAvailable(_ wake: (@MainActor () -> Void)?) {
        if wake != nil { self.requests += 1 }
        if self.waitForDrain {
            self.recovery = wake
            if wake != nil { self.waitingForRecovery?() }
        } else {
            wake?()
        }
    }

    func snapshot() async -> AudioProcessActivitySnapshot {
        snapshots += 1
        let event = self.duringRead
        self.duringRead = nil
        event?()
        if let reading { return reading }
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
    var windows: [WindowSnapshot] = []
    var match: MeetingGenericCallMatch?
    var scans: [Int32] = []
    var axTitles: [String] = []
    func connectedWindow(processID: Int32, bundleIdentifier: String, browser: Bool, allowWeb: Bool) async -> MeetingGenericCallMatch? {
        self.scans.append(processID)
        return self.match
    }
    func snapshot(interestPIDs: Set<Int32>) -> [WindowSnapshot] {
        self.windows.filter { interestPIDs.contains($0.processID) }
    }
    func titles(processID: Int32) async -> [String] { self.axTitles }
}

@MainActor
private final class FakeBrowserTabReader: BrowserTabReading {
    var signalSource: (any MeetingBrowserSignalListening)?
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
    let mic = FakeMicActivity()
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
            micActivity: self.mic,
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
    private nonisolated final class HeldToolbar: MeetingCommunicationObservationReading, Sendable {
        private let pending = OSAllocatedUnfairLock<MeetingCommunicationAXProbe.Completion?>(initialState: nil)
        var waiting: Bool { self.pending.withLock { $0 != nil } }

        func requestCallWindows(application: MeetingApplicationIdentity, modules: MeetingCommunicationModuleSnapshot,
                                completion: @escaping MeetingCommunicationAXProbe.Completion) {
            XCTFail("A delayed toolbar cannot substitute another window")
            completion(nil)
        }

        func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?,
                     allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                     completion: @escaping MeetingCommunicationAXProbe.Completion) {
            let admitted = self.pending.withLock {
                if $0 != nil { return false }
                $0 = completion
                return true
            }
            if !admitted {
                XCTFail("A second request cannot queue behind the first")
                completion(nil)
            }
        }

        func release() {
            let completion = self.pending.withLock { stored in
                defer { stored = nil }
                return stored
            }
            completion?([])
        }

        func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?,
                       documentVersion: MeetingAXDocumentVersion?) -> Bool { true }
    }

    func testAnUnresponsiveToolbarCannotHoldTheSchedulerOrReturnThePreviousCall() async {
        let h = DetectorHarness()
        h.browserReader.result = BrowserTabURL(host: "meet.google.com", path: "/abc-defg-hij", callState: .inCall)
        let probe = HeldToolbar()
        let limit = Task {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            probe.release()
        }
        defer { limit.cancel(); probe.release() }
        let reader = MeetingModuleBrowserTabReader(legacy: h.browserReader, probe: probe, budget: .milliseconds(150))
        let result = await reader.inputOwnerTab(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertTrue(probe.waiting)
        XCTAssertNil(result)
        let overlap = await reader.frontmostTabURL(bundleIdentifier: "com.google.Chrome", processID: 8)
        XCTAssertNil(overlap)
        XCTAssertEqual(h.browserReader.readPIDs, [8])
        probe.release()
    }

    private nonisolated struct TabProbe: MeetingCommunicationObservationReading {
        let snapshots: [CommunicationObservationSnapshot]
        var unavailable = false
        func requestCallWindows(application: MeetingApplicationIdentity, modules: MeetingCommunicationModuleSnapshot,
                                completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void) {
            completion(unavailable ? nil : snapshots.compactMap { snapshot in
                guard let evidence = modules.resolve(snapshot) else { return nil }
                return .init(snapshot: snapshot, evidence: evidence, acquiredAtHostTime: 1)
            })
        }
        func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?,
                     allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                     completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void) {
            XCTAssertTrue(allowFocusedBrowserWindow)
            XCTAssertNotNil(boundDocument)
            if unavailable { completion(nil); return }
            completion(snapshots.compactMap { snapshot in
                guard let evidence = modules.resolve(snapshot) else { return nil }
                return .init(snapshot: snapshot, evidence: evidence, acquiredAtHostTime: 1)
            })
        }

        func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?,
                       documentVersion: MeetingAXDocumentVersion?) -> Bool { true }
    }

    func testLostProbeDoesNotReuseStaleMeetConnection() async {
        let h = DetectorHarness()
        h.browserReader.result = .init(host: "meet.google.com", path: "/abc-defg-hij", callState: .inCall)
        for unavailable in [true, false] {
            let reader = MeetingModuleBrowserTabReader(legacy: h.browserReader, probe: TabProbe(snapshots: [], unavailable: unavailable))
            let value = await reader.inputOwnerTab(bundleIdentifier: "com.google.Chrome", processID: 8)
            XCTAssertNotEqual(value?.callState, .inCall)
            XCTAssertNotEqual(value?.communicationCallState, .inCall)
            if unavailable { XCTAssertNil(value) }
        }
    }

    func testMissingFocusMayReadAnotherVerifiedWindowButTimeoutCannot() async {
        let chrome = "com.google.Chrome"
        let live = CommunicationObservationSnapshot(
            bundleIdentifier: chrome, processID: 8, windowID: 33,
            documentURL: "https://meet.google.com/abc-defg-hij",
            controls: [.init(role: "AXButton", labels: ["Leave call"]), .init(role: "AXButton", labels: ["Turn on microphone"])]
        )
        for (outcome, expected) in [(AXBrowserTabReader.ReadOutcome.missingFocusedWindow, true),
                                    (.timedOut, false), (.notFound("invalid"), false)] {
            let legacy = AXBrowserTabReader(read: { _ in outcome }, log: { _ in })
            let reader = MeetingModuleBrowserTabReader(legacy: legacy, probe: TabProbe(snapshots: [live]))
            let value = await reader.inputOwnerTab(bundleIdentifier: chrome, processID: 8)
            XCTAssertEqual(value?.verifiedWindowID == 33, expected)
            XCTAssertFalse(legacy.focusUnavailable(bundleIdentifier: chrome, processID: 9))
            let withoutInput = await reader.frontmostTabURL(bundleIdentifier: chrome, processID: 8)
            XCTAssertNil(withoutInput)
        }
    }

    func testOnlyOneBackgroundCallWithItsOwnMicCanReplaceANonCallWindow() async throws {
        let h = DetectorHarness()
        let chrome = "com.google.Chrome"
        let leave = CommunicationControlSnapshot(role: "AXButton", labels: ["Выйти из встречи"])
        let mute = CommunicationControlSnapshot(role: "AXButton", labels: ["Включить микрофон"])
        func snapshot(_ pid: Int32, _ id: UInt32, _ controls: [CommunicationControlSnapshot]) -> CommunicationObservationSnapshot {
            .init(bundleIdentifier: chrome, processID: pid, windowID: id, documentURL: "https://telemost.yandex.ru/j/12345678901234", controls: controls)
        }
        h.browserReader.result = .init(host: "example.invalid", path: "/notes")
        let live = snapshot(8, 44, [leave, mute])
        let reader = MeetingModuleBrowserTabReader(legacy: h.browserReader, probe: TabProbe(snapshots: [live]))
        let focused = await reader.frontmostTabURL(bundleIdentifier: chrome, processID: 8)
        XCTAssertEqual(focused, h.browserReader.result)
        let known = await reader.inputOwnerTab(bundleIdentifier: chrome, processID: 8)
        XCTAssertEqual(known?.verifiedWindowID, 44)
        XCTAssertEqual(known?.communicationModuleID, "yandex-telemost")
        XCTAssertEqual(known?.callState, .inCall)
        for rows in [[snapshot(9, 44, [leave, mute])], [snapshot(8, 44, [leave])], [live, snapshot(8, 45, [leave, mute])]] {
            let ambiguous = MeetingModuleBrowserTabReader(legacy: h.browserReader, probe: TabProbe(snapshots: rows))
            let value = await ambiguous.inputOwnerTab(bundleIdentifier: chrome, processID: 8)
            XCTAssertEqual(value, h.browserReader.result)
        }
        h.browserReader.result = .init(host: "meet.google.com", path: "/abc-defg-hij")
        let preview = await reader.inputOwnerTab(bundleIdentifier: chrome, processID: 8)
        XCTAssertNotEqual(preview?.callState, .inCall)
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

@MainActor
final class MeetingProcessInputDetectionTests: XCTestCase {
    private let chrome = "com.google.Chrome"
    private let unknown = "example.conference"
    private let call = BrowserTabURL(
        host: "meet.google.com", path: "/abc-defg-hij", callState: .inCall,
        communicationCallState: .inCall, communicationModuleID: "google-meet"
    )

    private func snapshot(_ bundle: String, input: Bool = true, output: Bool = false) -> AudioProcessActivitySnapshot {
        let path = "/Applications/" + bundle + ".app"
        let owner = MeetingProcessOwner(processID: 8, bundleIdentifier: bundle, bundlePath: path)
        let helper = AudioProcessDescriptor(
            processID: 39, bundleIdentifier: bundle + ".helper",
            executablePath: path + "/Contents/Frameworks/Audio.app/Contents/MacOS/Audio",
            isInputRunning: input, isOutputRunning: output
        )
        return .init(processes: [helper], owners: [owner], queryState: .valid)
    }

    private func prepare(_ h: DetectorHarness, managed: Bool = false) -> InputChanges {
        let changes = InputChanges()
        h.audioProcessActivity.inputEvents = changes
        h.workspace.frontmostProcessID = 8
        if !managed {
            h.detector.onDetectionWakeup = {}
            h.detector.start(externallyDriven: true)
        }
        return changes
    }

    private func page(_ session: UUID, _ sequence: Int, _ phase: String = "connected",
                      mute: String = "muted", provider: String = "yandex-telemost") -> Data {
        let state = phase == "connected" ? mute : "unknown"
        return Data("""
        {"version":1,"provider":"\(provider)","session":"\(session)","sequence":\(sequence),"phase":"\(phase)",
         "mute":"\(state)","sharing":"unknown","participants":null,"activeSpeakers":null}
        """.utf8)
    }

    func testUnconfirmedInputDoesNotStartAnotherTabReadOrDelayFreshConfirmation() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        events.changed?()
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        XCTAssertEqual(h.browserReader.readPIDs, [8])
        h.advance(3)
        h.audioProcessActivity.waitForDrain = true
        h.audioProcessActivity.reading = .init(processes: [], owners: [], queryState: .unknown)
        h.browserReader.result = call
        events.changed?()
        await h.detector.pollTick()
        XCTAssertEqual(h.browserReader.readPIDs, [8])
        XCTAssertTrue(h.prompts.isEmpty)
        XCTAssertNil(h.detector.automaticTarget)
        h.audioProcessActivity.reading = snapshot(chrome)
        let resume = try XCTUnwrap(h.audioProcessActivity.recovery)
        resume()
        await h.detector.pollTick()
        XCTAssertEqual(h.browserReader.readPIDs, [8, 8])
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testRecoveryRechecksTheCurrentRoomAndNeverReusesOldApproval() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
        h.browserReader.signalSource = source
        h.audioProcessActivity.waitForDrain = true
        h.audioProcessActivity.reading = .init(processes: [], owners: [], queryState: .unknown)
        _ = prepare(h)
        defer { h.detector.stop() }
        let first = UUID(), next = UUID()
        source.receive(8, data: page(first, 1))
        await h.detector.pollTick()
        let retired = try XCTUnwrap(h.audioProcessActivity.recovery)
        source.receive(8, data: page(first, 2, "ended"))
        source.receive(8, data: page(next, 1))
        await h.detector.pollTick()
        let current = try XCTUnwrap(h.audioProcessActivity.recovery)
        XCTAssertTrue(h.prompts.isEmpty)
        XCTAssertNil(h.detector.automaticTarget)
        var wakes = 0
        h.detector.onDetectionWakeup = { wakes += 1 }
        retired()
        XCTAssertEqual(wakes, 0)
        current()
        XCTAssertEqual(wakes, 1)
        XCTAssertTrue(h.prompts.isEmpty, "A free slot does not prove audio ownership")
        h.audioProcessActivity.reading = snapshot(chrome)
        await h.detector.pollTick()
        XCTAssertEqual(h.detector.browserObservation(for: 8)?.session, next)
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertNil(h.audioProcessActivity.recovery)
        XCTAssertNil(h.detector.resolvedTarget(for: try XCTUnwrap(h.prompts.first).episodeID))
    }

    func testDrainAloneTriggersExactlyOneManagedReadOfTheBackgroundRoom() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        _ = prepare(h, managed: true)
        h.workspace.frontmostProcessID = 45
        let service = MeetingCallObservationService(automaticScheduling: false)
        defer { service.detachDetection(h.detector) }
        h.audioProcessActivity.waitForDrain = true
        h.audioProcessActivity.reading = .init(processes: [], owners: [], queryState: .unknown)
        let pending = expectation(description: "The blocked input is waiting for a fresh sample")
        h.audioProcessActivity.waitingForRecovery = { pending.fulfill() }
        let shown = expectation(description: "A new read after drain confirms the current room")
        h.detector.onPromptRequested = { [weak h] request in
            h?.prompts.append(request)
            shown.fulfill()
        }
        service.attachDetection(h.detector)
        let session = UUID()
        source.receive(8, data: page(session, 1))
        await fulfillment(of: [pending], timeout: 2)
        XCTAssertTrue(h.prompts.isEmpty)
        let attempts = h.audioProcessActivity.snapshots
        let resume = try XCTUnwrap(h.audioProcessActivity.recovery)
        h.audioProcessActivity.reading = snapshot(chrome)
        resume()
        // No tick, second page signal, focus change or synthetic audio edge.
        await fulfillment(of: [shown], timeout: 2)
        XCTAssertEqual(h.audioProcessActivity.snapshots, attempts + 1)
        XCTAssertEqual(h.detector.browserObservation(for: 8)?.session, session)
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertEqual(h.prompts.first?.cta, .setup)
        XCTAssertNil(h.detector.automaticTarget)
        await service.shutdown()
    }

    func testRepeatedUnavailableReadsDoNotCreateARetryLoopOrSurviveStop() async throws {
        let h = DetectorHarness()
        _ = prepare(h)
        h.audioProcessActivity.reading = .init(processes: [], owners: [], queryState: .unknown)
        await h.detector.pollAudioProcessActivity(at: h.clock.now())
        for _ in 0..<25 { await h.detector.pollTick() }
        XCTAssertEqual(h.audioProcessActivity.requests, 1)
        h.audioProcessActivity.reading = snapshot(chrome)
        await h.detector.pollTick()
        h.audioProcessActivity.waitForDrain = true
        h.audioProcessActivity.reading = .init(processes: [], owners: [], queryState: .unknown)
        await h.detector.pollTick()
        let retired = try XCTUnwrap(h.audioProcessActivity.recovery)
        XCTAssertEqual(h.audioProcessActivity.requests, 2)
        h.detector.stop()
        XCTAssertNil(h.audioProcessActivity.recovery)
        var late = 0
        h.detector.onDetectionWakeup = { late += 1 }
        retired()
        XCTAssertEqual(late, 0)
    }

    func testBackgroundPagePlusVerifiedInputOffersOnlySetupEvenAfterUnmute() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        let events = prepare(h, managed: true)
        h.workspace.frontmostProcessID = 45
        let service = MeetingCallObservationService(automaticScheduling: false)
        service.attachDetection(h.detector)
        h.audioProcessActivity.reading = snapshot(chrome)
        let shown = expectation(description: "Page notification drives the real observation scheduler")
        let id = UUID()
        h.detector.onPromptRequested = { [weak h] request in
            h?.prompts.append(request)
            shown.fulfill()
        }
        source.receive(8, data: page(id, 1))
        await fulfillment(of: [shown], timeout: 2)
        let prompt = try XCTUnwrap(h.prompts.first)
        XCTAssertEqual(prompt.communicationModuleID, "yandex-telemost")
        XCTAssertNotNil(prompt.serviceName)
        XCTAssertNil(prompt.browserCallEvidence)
        XCTAssertEqual(h.browserReader.readPIDs, [8])
        XCTAssertEqual(prompt.cta, .setup)
        XCTAssertNil(h.detector.resolvedTarget(for: prompt.episodeID))
        XCTAssertNil(h.detector.automaticTarget)
        XCTAssertFalse(h.detector.canStart(episodeID: prompt.episodeID))
        let before = h.audioProcessActivity.snapshots
        for i in 2...32 { source.receive(8, data: page(id, i, mute: "unmuted")) }
        XCTAssertEqual(h.detector.browserObservation(for: 8)?.mute, .unmuted)
        XCTAssertEqual(h.audioProcessActivity.snapshots, before)
        let valid = await h.detector.verifyStart(episodeID: prompt.episodeID)
        XCTAssertFalse(valid)
        h.audioProcessActivity.reading = snapshot(chrome, input: false, output: true)
        let stale = await h.detector.verifyStart(episodeID: prompt.episodeID)
        XCTAssertFalse(stale)
        XCTAssertEqual(h.prompts.count, 1)
        await service.shutdown()
        XCTAssertNil(events.changed)
        XCTAssertEqual(source.evidence(for: 8), .absent)
    }

    func testPageDoesNotOverrideOwnerOrSettingsAndCannotOutliveDisarm() async {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        let events = prepare(h)
        defer { h.detector.stop() }
        h.workspace.frontmostProcessID = 45
        h.audioProcessActivity.reading = snapshot(chrome, input: false)
        let id = UUID()
        source.receive(8, data: page(id, 1))
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        source.receive(8, data: page(id, 2, "lobby"))
        source.receive(9, data: page(UUID(), 1))
        h.audioProcessActivity.reading = snapshot(chrome)
        events.changed?()
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        h.flags.browserEnabled = false
        await h.detector.pollTick()
        source.receive(8, data: page(id, 3))
        XCTAssertEqual(source.evidence(for: 8), .absent)
        h.flags.browserEnabled = true
        await h.detector.pollTick()
        source.receive(8, data: page(id, 4))
        h.detector.disarmAndClearTransientState()
        XCTAssertEqual(source.evidence(for: 8), .absent)
        XCTAssertTrue(h.prompts.isEmpty)
    }

    func testPageConflictsExpiryEndAndRejoinCannotReuseOldPrompt() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        let a = UUID(), b = UUID()
        source.receive(8, data: page(a, 1))
        await h.detector.pollTick()
        let episode = try XCTUnwrap(h.prompts.first?.episodeID)
        source.receive(8, data: page(b, 1))
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        XCTAssertFalse(h.detector.canStart(episodeID: episode))
        source.receive(8, data: page(b, 2, "unknown"))
        await h.detector.pollTick()
        XCTAssertEqual(h.detector.browserObservation(for: 8)?.session, a)
        XCTAssertFalse(h.detector.canStart(episodeID: episode))
        XCTAssertEqual(h.prompts.count, 1)
        h.advance(10)
        XCTAssertNil(h.detector.browserObservation(for: 8))
        XCTAssertFalse(h.detector.canStart(episodeID: episode))
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        h.advance(6)
        await h.detector.pollTick()
        source.receive(8, data: page(a, 2))
        await h.detector.pollTick()
        XCTAssertEqual(h.detector.browserObservation(for: 8)?.session, a)
        XCTAssertEqual(h.prompts.count, 1)
        source.receive(8, data: page(a, 3, "ended"))
        var withdrawn: [UUID] = []
        h.detector.onEpisodeInvalidated = { withdrawn.append($0) }
        await h.detector.pollTick()
        XCTAssertEqual(withdrawn, [episode])
        source.receive(8, data: page(UUID(), 1))
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 2)
        XCTAssertFalse(h.detector.canStart(episodeID: episode))
    }

    func testReplacingTheOnlyPageRetiresItsSetupPromptWithoutClaimingHangup() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        let first = UUID(), next = UUID()
        source.receive(8, data: page(first, 1))
        await h.detector.pollTick()
        let old = try XCTUnwrap(h.prompts.first?.episodeID)
        var withdrawn: [UUID] = []
        h.detector.onEpisodeInvalidated = { withdrawn.append($0) }
        source.receive(8, data: page(first, 2, "unknown"))
        source.receive(8, data: page(next, 1, provider: "google-meet"))
        await h.detector.pollTick()
        XCTAssertEqual(withdrawn, [old])
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 2)
        XCTAssertEqual(h.prompts.last?.communicationModuleID, "google-meet")
        XCTAssertEqual(h.prompts.last?.cta, .setup)
        XCTAssertEqual(h.detector.browserObservation(for: 8)?.session, next)
        XCTAssertNil(h.detector.automaticTarget)
        XCTAssertEqual(h.nudges, 0)
    }

    func testExpiredPageFallsBackToCurrentCallWithoutGrantingOrRepeatingTheSetupOffer() async throws {
        for version in [1, 2] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
            h.browserReader.signalSource = source
            _ = prepare(h)
            defer { h.detector.stop() }
            h.audioProcessActivity.reading = snapshot(chrome)
            let room = BrowserMuteFixture()
            source.receive(8, data: version == 2 ? room.event(1, "muted") : page(room.session, 1, provider: room.provider))
            await h.detector.pollTick()
            let offer = try XCTUnwrap(h.prompts.first)
            XCTAssertEqual(offer.cta, .setup)
            let reads = h.browserReader.readPIDs.count
            h.browserReader.result = call
            h.browserReader.result?.verifiedWindowID = 12
            h.advance(10)
            await h.detector.pollTick()
            XCTAssertEqual(h.browserReader.readPIDs.count, reads + 1)
            XCTAssertNil(h.detector.browserObservation(for: 8))
            XCTAssertFalse(h.detector.canStart(episodeID: offer.episodeID))
            XCTAssertNil(h.detector.automaticTarget)
            h.advance(2)
            await h.detector.pollTick()
            XCTAssertEqual(h.prompts.count, 1)
            h.browserReader.result?.path = "/zyx-wvut-srq"
            h.advance(2)
            await h.detector.pollTick()
            XCTAssertEqual(h.prompts.count, 2)
            let next = try XCTUnwrap(h.prompts.last)
            XCTAssertEqual(next.browserCallEvidence, "meet.google.com/zyx-wvut-srq")
            XCTAssertNotEqual(next.episodeID, offer.episodeID)
            XCTAssertEqual(next.cta, .record)
            let valid = await h.detector.verifyStart(episodeID: next.episodeID)
            XCTAssertTrue(valid)
        }
    }

    func testFirstNativeReadAfterLossRecognizesADifferentRoomEvenInTheSameService() async throws {
        for provider in ["google-meet", "yandex-telemost"] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil)
            h.browserReader.signalSource = source
            _ = prepare(h)
            defer { h.detector.stop() }
            h.audioProcessActivity.reading = snapshot(chrome)
            let room = BrowserMuteFixture(provider)
            source.receive(8, data: room.event(1, "muted"))
            await h.detector.pollTick()
            let old = try XCTUnwrap(h.prompts.first)
            var withdrawn: [UUID] = []
            h.detector.onEpisodeInvalidated = { withdrawn.append($0) }
            h.browserReader.result = call
            h.browserReader.result?.path = "/zyx-wvut-srq"
            h.browserReader.result?.verifiedWindowID = 14
            source.receive(8, data: room.event(2, "unknown", phase: "unknown"))
            await h.detector.pollTick()
            XCTAssertEqual(withdrawn, [old.episodeID])
            XCTAssertEqual(h.prompts.count, 2)
            XCTAssertFalse(h.detector.canStart(episodeID: old.episodeID))
            let next = try XCTUnwrap(h.prompts.last)
            XCTAssertNotEqual(old.episodeID, next.episodeID)
            XCTAssertEqual(next.communicationModuleID, "google-meet")
            XCTAssertEqual(next.cta, .record)
            XCTAssertTrue(h.detector.canStart(episodeID: next.episodeID))
            XCTAssertEqual(h.nudges, 0)
        }
    }

    func testExpiredPageDoesNotTurnSettingsOrPreviewIntoACall() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        source.receive(8, data: BrowserMuteFixture("yandex-telemost").event(1, "muted"))
        await h.detector.pollTick()
        let old = try XCTUnwrap(h.prompts.first)
        h.advance(10)
        for tab in [
            BrowserTabURL(host: "example.invalid", path: "/settings"),
            BrowserTabURL(host: call.host, path: call.path, communicationCallState: .prejoin, communicationModuleID: "google-meet"),
            BrowserTabURL(host: call.host, path: call.path)
        ] {
            h.browserReader.result = tab
            await h.detector.pollTick()
            XCTAssertEqual(h.prompts.count, 1)
            XCTAssertFalse(h.detector.canStart(episodeID: old.episodeID))
            XCTAssertNil(h.detector.automaticTarget)
            h.advance(2)
        }
        h.browserReader.result = call
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 2)
        XCTAssertEqual(h.prompts.last?.cta, .record)
    }

    func testActivePageForAnotherRoomVetoesAnOtherwiseValidShortcut() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        h.browserReader.result?.path = "/zyx-wvut-srq"
        h.browserReader.result?.verifiedWindowID = 12
        let room = BrowserMuteFixture()
        source.receive(8, data: room.event(1, "unmuted"))
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        XCTAssertNil(h.detector.automaticTarget)
        // If the next AX lookup times out, a previously mismatched page
        // still cannot borrow this browser's audio for an offer.
        let conflictingRoom = h.browserReader.result
        h.browserReader.result = nil
        for sequence in 2...8 {
            h.advance(2)
            source.receive(8, data: room.event(sequence, "unmuted"))
            await h.detector.pollTick()
            XCTAssertTrue(h.prompts.isEmpty)
            XCTAssertNil(h.detector.browserObservation(for: 8))
            XCTAssertNil(h.detector.automaticTarget)
        }
        h.browserReader.result = conflictingRoom
        source.receive(8, data: room.event(9, "unknown", phase: "unknown"))
        await h.detector.pollTick()
        let offered = try XCTUnwrap(h.prompts.first)
        XCTAssertTrue(h.detector.canStart(episodeID: offered.episodeID))
        source.receive(8, data: room.event(10, "unmuted"))
        XCTAssertFalse(h.detector.canStart(episodeID: offered.episodeID))
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testRoomConflictDoesNotAdoptAManualRecordingAfterTheWindowExpires() async {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        h.browserReader.result?.path = "/zyx-wvut-srq"
        h.browserReader.result?.verifiedWindowID = 12
        let room = BrowserMuteFixture()
        source.receive(8, data: room.event(1, "unmuted"))
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        h.browserReader.result = nil
        for sequence in 2...6 {
            h.advance(2)
            source.receive(8, data: room.event(sequence, "unmuted"))
            await h.detector.pollTick()
        }
        h.gate.isIdle = false
        let session = recording(of: chrome)
        AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
        source.receive(8, data: room.event(7, "unmuted"))
        events.changed?()
        await h.detector.pollTick()
        XCTAssertNil(h.detector.browserObservation(for: 8))
        source.receive(8, data: room.event(8, "unknown", phase: "ended"))
        await h.detector.pollTick()
        h.advance(MeetingAutoDetector.browserPostCallGraceSeconds + 1)
        await h.detector.pollTick()
        XCTAssertNil(h.detector.pendingEndConfirmationSessionID)
        XCTAssertEqual(h.nudges, 0)
    }

    func testVerifiedSameRoomClearsTheTemporaryConflictVeto() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        let room = BrowserMuteFixture()
        h.browserReader.result = call
        h.browserReader.result?.path = "/zyx-wvut-srq"
        h.browserReader.result?.verifiedWindowID = 12
        source.receive(8, data: room.event(1, "unmuted"))
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        h.advance(2)
        h.browserReader.result = call
        h.browserReader.result?.verifiedWindowID = 12
        source.receive(8, data: room.event(2, "unmuted"))
        await h.detector.pollTick()
        let current = try XCTUnwrap(h.prompts.first)
        XCTAssertEqual(current.cta, .record)
        let verified = await h.detector.verifyStart(episodeID: current.episodeID)
        XCTAssertTrue(verified)
    }

    func testV2OffersOnlySetupUntilTheVerifiedDocumentMatchesTheRoom() async throws {
        for (room, host, path) in [
            (BrowserMuteFixture(konturRoom: "team/sample-room"), "team.ktalk.ru", "/sample-room"),
            (BrowserMuteFixture(), "meet.google.com", "/abc-defg-hij"),
            (BrowserMuteFixture("yandex-telemost"), "telemost.yandex.ru", "/j/12345678901234")
        ] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil)
            h.browserReader.signalSource = source
            _ = prepare(h)
            defer { h.detector.stop() }
            h.audioProcessActivity.reading = snapshot(chrome)
            h.browserReader.result = BrowserTabURL(
                host: host,
                path: "/join/other-room",
                callState: .inCall,
                communicationCallState: .inCall,
                communicationModuleID: room.provider,
                verifiedWindowID: 12
            )
            source.receive(8, data: room.event(1, "unmuted"))
            await h.detector.pollTick()
            let setup = try XCTUnwrap(h.prompts.first, host)
            XCTAssertEqual(setup.browserCallEvidence, host + "/join/other-room", host)
            XCTAssertEqual(setup.cta, .setup, host)
            XCTAssertNil(h.detector.resolvedTarget(for: setup.episodeID), host)
            XCTAssertNil(h.detector.automaticTarget, host)
            XCTAssertFalse(h.detector.canStart(episodeID: setup.episodeID), host)
            let unverified = await h.detector.verifyStart(episodeID: setup.episodeID)
            XCTAssertFalse(unverified, host)

            h.browserReader.result?.path = path
            h.advance(2)
            await h.detector.pollTick()
            let matched = try XCTUnwrap(h.prompts.last, host)
            XCTAssertEqual(matched.cta, .record, host)
            XCTAssertEqual(h.detector.automaticTarget?.pid, 8, host)
            XCTAssertFalse(h.detector.canStart(episodeID: setup.episodeID), host)
            let verified = await h.detector.verifyStart(episodeID: matched.episodeID)
            XCTAssertTrue(verified, host)

            XCTAssertTrue(h.detector.startTapped(episodeID: matched.episodeID), host)
            h.gate.isIdle = false
            h.browserReader.result?.path = "/join/other-room"
            h.advance(2)
            await h.detector.pollTick()
            h.advance(MeetingAutoDetector.browserPostCallGraceSeconds + 1)
            h.detector.tick(at: h.clock.now())
            XCTAssertEqual(h.nudges, 0, host)
        }
    }

    func testLateV2SignalBlocksShortcutForAnUnidentifiedDocumentInTheSameWindow() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        h.browserReader.result?.path = "/lookup/other-room"
        h.browserReader.result?.verifiedWindowID = 12
        events.changed?()
        await h.detector.pollTick()
        let offer = try XCTUnwrap(h.prompts.first)
        XCTAssertTrue(h.detector.canStart(episodeID: offer.episodeID))

        XCTAssertEqual(h.detector.automaticTarget?.pid, 8)
        source.receive(8, data: BrowserMuteFixture().event(1, "unmuted"))
        XCTAssertNil(h.detector.automaticTarget, "The menu cannot keep the previous shortcut until the next poll")
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        XCTAssertFalse(h.detector.canStart(episodeID: offer.episodeID))
        let valid = await h.detector.verifyStart(episodeID: offer.episodeID)
        XCTAssertFalse(valid)
    }

    func testKonturTalkV2RequiresTheMatchingRoomAndRechecksTheWindowAtStart() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        let page = BrowserMuteFixture(konturRoom: "team/Sample-Room")
        source.receive(8, data: page.event(1, "unmuted"))
        h.browserReader.result = BrowserTabURL(
            host: "team.ktalk.ru",
            path: "/Sample-Room",
            callState: .inCall,
            communicationCallState: .inCall,
            communicationModuleID: page.provider,
            verifiedWindowID: 12
        )
        await h.detector.pollTick()
        let offer = try XCTUnwrap(h.prompts.first)
        XCTAssertEqual(offer.cta, .record)
        XCTAssertEqual(offer.browserCallEvidence, "team.ktalk.ru/Sample-Room")
        let matched = await h.detector.verifyStart(episodeID: offer.episodeID)
        XCTAssertTrue(matched)

        h.browserReader.result?.verifiedWindowID = 13
        let replaced = await h.detector.verifyStart(episodeID: offer.episodeID)
        XCTAssertFalse(replaced)
        h.browserReader.result?.verifiedWindowID = 12
        h.browserReader.result?.path = "/sample-room"
        let navigated = await h.detector.verifyStart(episodeID: offer.episodeID)
        XCTAssertFalse(navigated)

        h.browserReader.result?.path = "/Sample-Room"
        let other = BrowserMuteFixture(konturRoom: "other/Sample-Room")
        source.receive(8, data: other.event(1, "unmuted"))
        XCTAssertEqual(source.evidence(for: 8), .ambiguous)
        XCTAssertFalse(h.detector.canStart(episodeID: offer.episodeID))
        source.receive(8, data: page.event(2, "unknown", phase: "ended"))
        await h.detector.pollTick()
        XCTAssertFalse(h.detector.canStart(episodeID: offer.episodeID))
        XCTAssertNil(h.detector.automaticTarget)
    }

    func testOnlyAnIndependentlyMatchedRoomCanContinueThePageEndWatch() async {
        for sameRoom in [false, true] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
            h.browserReader.signalSource = source
            _ = prepare(h)
            defer { h.detector.stop() }
            h.audioProcessActivity.reading = snapshot(chrome)
            let room = BrowserMuteFixture()
            source.receive(8, data: room.event(1, "muted"))
            await h.detector.pollTick()
            h.gate.isIdle = false
            h.detector.recordingStarted(sessionID: MeetingSessionID(), application: .init(
                bundleIdentifier: chrome, processID: 8, displayName: "Chrome"
            ))
            h.advance(10)
            h.browserReader.result = call
            if !sameRoom { h.browserReader.result?.path = "/zyx-wvut-srq" }
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, 0)
            h.advance(2)
            h.browserReader.result?.callState = .ended
            h.browserReader.result?.communicationCallState = .ended
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, 0)
            h.advance(MeetingAutoDetector.browserPostCallGraceSeconds + 1)
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, sameRoom ? 1 : 0)
        }
    }

    func testIndependentlyVerifiedCallStillUsesNativeChecksWithExtensionPresent() async throws {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        let id = UUID()
        h.browserReader.result?.verifiedWindowID = 150
        source.receive(8, data: page(id, 1, mute: "unmuted", provider: "google-meet"))
        await h.detector.pollTick()
        let request = try XCTUnwrap(h.prompts.first)
        XCTAssertEqual(request.cta, .record)
        XCTAssertTrue(h.detector.canStart(episodeID: request.episodeID))
        source.receive(8, data: page(id, 2, provider: "google-meet"))
        XCTAssertFalse(h.detector.canStart(episodeID: request.episodeID))
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        let muted = await h.detector.verifyStart(episodeID: request.episodeID)
        XCTAssertFalse(muted)
        source.receive(8, data: page(id, 3, mute: "unmuted", provider: "google-meet"))
        h.browserReader.result = nil
        let stillValid = await h.detector.verifyStart(episodeID: request.episodeID)
        XCTAssertFalse(stillValid)
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
    }

    /// Chrome names the call only through the extension's page. That page may not start a recording,
    /// but a recording the person started themselves still has to ask when this call ends.
    func testRecordingStartedDuringAPageOnlyCallAsksWhenTheCallEnds() async throws {
        for endsByPage in [true, false] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
            h.browserReader.signalSource = source
            let events = prepare(h)
            defer { h.detector.stop() }
            h.audioProcessActivity.reading = snapshot(chrome)
            let id = UUID()
            source.receive(8, data: page(id, 1, mute: "unmuted", provider: "google-meet"))
            await h.detector.pollTick()
            XCTAssertEqual(h.prompts.first?.cta, .setup)
            XCTAssertNil(h.detector.automaticTarget, "A page selects no source")

            // The call has been running for longer than a start prompt would accept.
            h.advance(78)
            source.receive(8, data: page(id, 2, mute: "unmuted", provider: "google-meet"))
            await h.detector.pollTick()
            h.gate.isIdle = false
            let session = recording(of: chrome)
            AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, 0)
            XCTAssertNil(h.detector.pendingEndConfirmationSessionID)
            XCTAssertNil(h.detector.automaticTarget, "Watching the end changes nothing about the source")

            if endsByPage {
                source.receive(8, data: page(id, 3, "ended", provider: "google-meet"))
                await h.detector.pollTick()
                h.advance(MeetingAutoDetector.browserPostCallGraceSeconds + 1)
            } else {
                // The extension falls silent while the call goes on. That alone ends nothing.
                for _ in 0..<3 {
                    h.advance(MeetingAutoDetector.endSignalGraceSeconds / 2 + 1)
                    await h.detector.pollTick()
                }
                XCTAssertEqual(h.nudges, 0, "A silent page is not the end of a call")
                // A muted tab can release the microphone while its heartbeat is suspended.
                h.audioProcessActivity.reading = snapshot(chrome, input: false)
                events.changed?()
                await h.detector.pollTick()
                h.advance(120)
                await h.detector.pollTick()
                XCTAssertEqual(h.nudges, 0)
                XCTAssertNil(h.detector.pendingEndConfirmationSessionID)
                XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
                // The start offer has expired, but the recording remembers the actual page.
                source.receive(8, data: page(id, 3, "ended", provider: "google-meet"))
                await h.detector.pollTick()
                h.advance(MeetingAutoDetector.browserPostCallGraceSeconds + 1)
            }
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, 1, "endsByPage=\(endsByPage)")
            XCTAssertEqual(h.detector.pendingEndConfirmationSessionID, session.id)
        }
    }

    func testMutedMeetDoesNotEndManualRecordingWhenItsTabDisappears() async {
        for scope in ["pid", "application", "system"] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
            h.browserReader.signalSource = source
            let events = prepare(h)
            defer { h.detector.stop() }
            h.gate.isIdle = false
            var session = recording(of: chrome)
            if scope == "pid" {
                session.capturedApplication?.capturesAllInstances = false
                session.capturedApplication?.processID = 8
            } else if scope == "system" {
                session.capturedApplication = nil
                session.applicationAudioScope = .systemAudio
            }
            AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
            let page = BrowserMuteFixture()
            h.audioProcessActivity.reading = snapshot(chrome)
            source.receive(8, data: page.event(1, "unmuted"))
            await h.detector.pollTick()
            source.receive(8, data: page.event(2, "muted"))
            h.audioProcessActivity.reading = snapshot(chrome, input: false)
            events.changed?()
            await h.detector.pollTick()
            source.receive(8, data: page.event(3, "unknown", phase: "unknown"))
            h.browserReader.result = .init(host: "example.com", path: "/notes")
            for seconds in [2.0, 11, 21, 31, 90] {
                h.advance(seconds)
                await h.detector.pollTick()
                XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: session.id), scope)
            }
            XCTAssertTrue(h.prompts.isEmpty)
            XCTAssertNil(h.detector.automaticTarget)
            XCTAssertEqual(h.nudges, 0, scope)

            source.receive(8, data: page.event(4, "unknown", phase: "ended"))
            await h.detector.pollTick()
            h.advance(3)
            await h.detector.pollTick()
            XCTAssertTrue(h.detector.canStopAfterEndConfirmation(sessionID: session.id), scope)
            XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: UUID()))
            h.advance(31)
            XCTAssertTrue(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
            h.detector.stillRecordingNudgeDismissed(sessionID: session.id)
            XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
            XCTAssertEqual(h.nudges, 1)
        }
    }

    func testMeetReleaseCannotTransferEndWatchToAnotherRoomInTheSameBrowser() async {
        for sameRoom in [false, true] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
            h.browserReader.signalSource = source
            let events = prepare(h)
            defer { h.detector.stop() }
            let page = BrowserMuteFixture()
            h.audioProcessActivity.reading = snapshot(chrome)
            source.receive(8, data: page.event(1, "muted"))
            await h.detector.pollTick()
            let session = recording(of: chrome)
            h.gate.isIdle = false
            AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
            h.advance(11)
            h.audioProcessActivity.reading = snapshot(chrome, input: false)
            events.changed?()
            await h.detector.pollTick()
            h.advance(80)
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, 0)
            h.browserReader.result = call
            if !sameRoom {
                h.browserReader.result?.path = "/zyx-wvut-srq"
                h.audioProcessActivity.reading = snapshot(chrome)
                events.changed?()
                await h.detector.pollTick()
            }
            // The first AX sighting of the original room may already be its exit screen.
            h.browserReader.result?.callState = .ended
            h.browserReader.result?.communicationCallState = .ended
            h.advance(2)
            await h.detector.pollTick()
            h.advance(3)
            await h.detector.pollTick()
            XCTAssertEqual(h.detector.canStopAfterEndConfirmation(sessionID: session.id), sameRoom)
            XCTAssertEqual(h.nudges, sameRoom ? 1 : 0)
        }
    }

    func testVerifiedMeetReloadCancelsCountdownAndNeedsItsOwnEnd() async {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
        h.browserReader.signalSource = source
        let events = prepare(h)
        defer { h.detector.stop() }
        let first = BrowserMuteFixture(), replacement = BrowserMuteFixture()
        h.browserReader.result = call
        h.browserReader.result?.verifiedWindowID = 12
        h.audioProcessActivity.reading = snapshot(chrome)
        source.receive(8, data: first.event(1, "unmuted"))
        await h.detector.pollTick()
        let session = recording(of: chrome)
        h.gate.isIdle = false
        AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
        var withdrawals = 0
        h.detector.onStillRecordingNudgeWithdrawn = { withdrawals += 1 }
        h.browserReader.result = nil
        h.audioProcessActivity.reading = snapshot(chrome, input: false)
        events.changed?()
        await h.detector.pollTick()
        h.advance(90)
        await h.detector.pollTick()
        XCTAssertEqual(h.nudges, 0)
        source.receive(8, data: first.event(2, "unknown", phase: "ended"))
        await h.detector.pollTick()
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertTrue(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
        source.receive(8, data: replacement.event(1, "muted"))
        XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
        XCTAssertEqual(withdrawals, 1)
        h.advance(35)
        await h.detector.pollTick()
        XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
        source.receive(8, data: replacement.event(2, "unknown", phase: "ended"))
        await h.detector.pollTick()
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertTrue(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
        XCTAssertEqual(h.nudges, 2)
    }

    func testReplacementWithoutAWindowCannotRearmThePriorPagesCountdownOrTransferIt() async {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        let first = BrowserMuteFixture(), replacement = BrowserMuteFixture()
        h.audioProcessActivity.reading = snapshot(chrome)
        source.receive(8, data: first.event(1, "muted"))
        await h.detector.pollTick()
        let session = recording(of: chrome)
        h.gate.isIdle = false
        AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
        source.receive(8, data: first.event(2, "unknown", phase: "ended"))
        await h.detector.pollTick()
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertTrue(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
        source.receive(8, data: replacement.event(1, "muted"))
        await h.detector.pollTick()
        XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
        // The original post-call signal is still in the cache. It must be spent.
        source.receive(8, data: replacement.event(2, "unknown", phase: "ended"))
        await h.detector.pollTick()
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
        XCTAssertEqual(h.nudges, 1)
    }

    func testChromeUsesAudioFallbackOnlyWithoutKnownMeetOrCompetingPages() async {
        for kind in ["noPage", "meet", "competing"] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
            h.browserReader.signalSource = source
            let events = prepare(h)
            defer { h.detector.stop() }
            var session = recording(of: chrome)
            session.capturedApplication?.capturesAllInstances = false
            session.capturedApplication?.processID = 8
            h.gate.isIdle = false
            AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
            h.audioProcessActivity.reading = snapshot(chrome)
            if kind == "meet" { h.browserReader.result = call }
            if kind == "competing" {
                source.receive(8, data: BrowserMuteFixture().event(1, "muted"))
                source.receive(8, data: BrowserMuteFixture().event(1, "muted"))
            }
            events.changed?()
            await h.detector.pollTick()
            h.browserReader.result = nil
            h.audioProcessActivity.reading = snapshot(chrome, input: false)
            events.changed?()
            await h.detector.pollTick()
            h.advance(90)
            await h.detector.pollTick()
            XCTAssertEqual(h.detector.canStopAfterEndConfirmation(sessionID: session.id), kind == "noPage", kind)
            XCTAssertEqual(h.nudges, kind == "noPage" ? 1 : 0, kind)
        }
    }

    func testManualStartAlreadyMutedRequiresTheOriginalMeetBeforeAnyInput() async {
        for path in ["page", "matchingWindow", "otherWindow", "replacement", "competing", "conflictAtStart"] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
            h.browserReader.signalSource = source
            _ = prepare(h)
            defer { h.detector.stop() }
            h.gate.isIdle = false
            var session = recording(of: chrome)
            session.capturedApplication?.capturesAllInstances = false
            session.capturedApplication?.processID = 8
            AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
            let original = BrowserMuteFixture(), other = BrowserMuteFixture()
            h.audioProcessActivity.reading = snapshot(chrome, input: false)
            source.receive(8, data: original.event(1, "muted"))
            if path == "competing" { source.receive(8, data: other.event(1, "muted")) }
            var foreign = call
            foreign.path = "/zyx-wvut-srq"
            if path == "conflictAtStart" { h.browserReader.result = foreign }
            await h.detector.pollTick()
            XCTAssertNil(h.detector.browserObservation(for: 8))
            h.advance(MeetingBrowserSignals.lifetime + 1)
            if path == "page" {
                source.receive(8, data: original.event(2, "unknown", phase: "ended"))
            } else if path == "replacement" {
                h.audioProcessActivity.reading = snapshot(chrome)
                source.receive(8, data: other.event(1, "muted"))
                await h.detector.pollTick()
                source.receive(8, data: other.event(2, "unknown", phase: "ended"))
            } else {
                h.browserReader.result = path == "matchingWindow" ? call : foreign
                await h.detector.pollTick()
                h.advance(2)
                h.browserReader.result?.callState = .ended
                h.browserReader.result?.communicationCallState = .ended
            }
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, 0, path)
            h.advance(3)
            await h.detector.pollTick()
            let shouldAsk = path == "page" || path == "matchingWindow"
            XCTAssertEqual(h.nudges, shouldAsk ? 1 : 0, path)
            XCTAssertEqual(h.detector.canStopAfterEndConfirmation(sessionID: session.id), shouldAsk, path)
            XCTAssertTrue(h.prompts.isEmpty)
            XCTAssertNil(h.detector.automaticTarget)
        }
    }

    func testPendingManualWatchCannotBorrowAnUnrelatedCallAfterAMutedPageExpires() async {
        for scope in ["application", "system", "systemMode"] {
            for scenario in ["otherRoom", "otherPage", "competing", "noInput", "samePage", "matched", "noPage", "lobby"] {
                let h = DetectorHarness()
                let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
                h.browserReader.signalSource = source
                let events = prepare(h)
                defer { h.detector.stop() }
                h.gate.isIdle = false
                var session = recording(of: chrome)
                if scope != "application" {
                    session.capturedApplication = nil
                    session.applicationAudioScope = .systemAudio
                    if scope == "systemMode" { session.mode = .systemAudio }
                }
                let detail = "\(scope) \(scenario)"
                let first = BrowserMuteFixture(), next = BrowserMuteFixture()
                h.audioProcessActivity.reading = snapshot(chrome, input: false)
                // Cover both a tab that predates Record and an event arriving before the first audio poll.
                if scope != "application", scenario != "noPage", scenario != "lobby" {
                    source.receive(8, data: first.event(1, "muted"))
                }
                if scenario == "competing" { source.receive(9, data: next.event(1, "muted")) }
                AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
                if scenario == "lobby" {
                    source.receive(8, data: first.event(1, "unknown", phase: "lobby"))
                } else if scope == "application", scenario != "noPage" {
                    source.receive(8, data: first.event(1, "muted"))
                }
                await h.detector.pollTick()
                XCTAssertNil(h.detector.browserObservation(for: 8), detail)
                h.advance(MeetingBrowserSignals.lifetime + 1)
                AppServices.synchronizeMeetingEndWatch(state: .recordingDegraded(session.id), session: session, detector: h.detector)
                h.audioProcessActivity.reading = snapshot(chrome, input: scenario != "noInput")
                events.changed?()
                if ["samePage", "otherPage", "noInput"].contains(scenario) {
                    let page = scenario == "otherPage" ? next : first
                    source.receive(8, data: page.event(2, "muted"))
                    await h.detector.pollTick()
                    source.receive(8, data: page.event(3, "unknown", phase: "ended"))
                } else {
                    h.browserReader.result = call
                    if scenario != "matched" { h.browserReader.result?.path = "/zyx-wvut-srq" }
                    await h.detector.pollTick()
                    h.advance(2)
                    h.browserReader.result?.callState = .ended
                    h.browserReader.result?.communicationCallState = .ended
                }
                await h.detector.pollTick()
                h.advance(MeetingAutoDetector.browserPostCallGraceSeconds + 1)
                await h.detector.pollTick()
                let shouldAsk = ["samePage", "matched", "noPage", "lobby"].contains(scenario)
                XCTAssertEqual(h.nudges, shouldAsk ? 1 : 0, detail)
                XCTAssertEqual(h.detector.canStopAfterEndConfirmation(sessionID: session.id), shouldAsk, detail)
                XCTAssertTrue(h.prompts.isEmpty, detail)
                XCTAssertNil(h.detector.automaticTarget, detail)
            }
        }
    }

    func testWaitingBeforeDetectorStartupRemembersAnExistingPageAndResetsAtStop() async {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil, now: { [clock = h.clock] in clock.now().timeIntervalSince1970 })
        h.browserReader.signalSource = source
        let events = prepare(h, managed: true)
        h.gate.isIdle = false
        source.start {}
        source.receive(9, data: BrowserMuteFixture().event(1, "muted"))
        let first = recording(of: chrome)
        AppServices.synchronizeMeetingEndWatch(state: .recording(first.id), session: first, detector: h.detector)
        h.detector.onDetectionWakeup = {}
        h.detector.start(externallyDriven: true)
        defer { h.detector.stop() }
        h.advance(MeetingBrowserSignals.lifetime + 1)
        // Same room address but a different Chrome process. Even a late source
        // selection must not give it ownership of the first recording's end.
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        events.changed?()
        await h.detector.pollTick()
        h.detector.recordingStarted(sessionID: first.id, application: .init(bundleIdentifier: chrome, processID: 8, displayName: "Chrome"))
        h.advance(2)
        h.browserReader.result?.callState = .ended
        h.browserReader.result?.communicationCallState = .ended
        await h.detector.pollTick()
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertFalse(h.detector.canStopAfterEndConfirmation(sessionID: first.id))
        XCTAssertEqual(h.nudges, 0)
        h.detector.recordingStopped()
        let second = recording(of: chrome)
        AppServices.synchronizeMeetingEndWatch(state: .recording(second.id), session: second, detector: h.detector)
        h.browserReader.result = call
        h.advance(2)
        await h.detector.pollTick()
        h.browserReader.result?.callState = .ended
        h.browserReader.result?.communicationCallState = .ended
        h.advance(2)
        await h.detector.pollTick()
        h.advance(3)
        await h.detector.pollTick()
        XCTAssertTrue(h.detector.canStopAfterEndConfirmation(sessionID: second.id))
        XCTAssertEqual(h.nudges, 1)
    }

    func testChromeProcessExitStillAsksAfterAPageOnlyCall() async {
        let h = DetectorHarness()
        let source = MeetingBrowserSignals(transport: nil)
        h.browserReader.signalSource = source
        _ = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        source.receive(8, data: BrowserMuteFixture().event(1, "muted"))
        await h.detector.pollTick()
        h.gate.isIdle = false
        let session = recording(of: chrome)
        AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
        h.detector.handleWorkspaceEvent(.init(kind: .terminated, bundleIdentifier: chrome, processID: 8), at: h.clock.now())
        h.detector.tick(at: h.clock.now())
        XCTAssertEqual(h.nudges, 0)
        h.advance(MeetingAutoDetector.endSignalGraceSeconds + 1)
        h.detector.tick(at: h.clock.now())
        XCTAssertTrue(h.detector.canStopAfterEndConfirmation(sessionID: session.id))
        XCTAssertEqual(h.nudges, 1)
    }

    func testAmbiguousPagesAndOtherApplicationsDoNotAttachARecording() async {
        for ambiguous in [true, false] {
            let h = DetectorHarness()
            let source = MeetingBrowserSignals(transport: nil)
            h.browserReader.signalSource = source
            let events = prepare(h)
            defer { h.detector.stop() }
            h.audioProcessActivity.reading = snapshot(chrome)
            h.gate.isIdle = false
            let session = recording(of: ambiguous ? chrome : "us.zoom.xos")
            source.receive(8, data: page(UUID(), 1, provider: "google-meet"))
            if ambiguous { source.receive(8, data: page(UUID(), 1, provider: "google-meet")) }
            AppServices.synchronizeMeetingEndWatch(state: .recording(session.id), session: session, detector: h.detector)
            await h.detector.pollTick()
            h.audioProcessActivity.reading = snapshot(chrome, input: false)
            events.changed?()
            await h.detector.pollTick()
            h.advance(MeetingAutoDetector.endSignalGraceSeconds + 1)
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, 0, "ambiguous=\(ambiguous)")
            XCTAssertNil(h.detector.pendingEndConfirmationSessionID)
        }
    }

    /// The recording captures every process of the application, as a manual start does.
    private func recording(of bundle: String) -> MeetingSession {
        var application = MeetingApplicationIdentity(bundleIdentifier: bundle, processID: nil, displayName: "Call")
        application.capturesAllInstances = true
        var session = MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .onlineCall, title: "Page call", application: application,
                microphone: MeetingMicrophoneIdentity(captureDeviceID: "fixture-mic", displayName: "Microphone")
            ),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1)
        )
        session.state = .recording
        return session
    }

    func testInputNotificationDrivesRealServiceWithoutGlobalEdgeOrTimer() async {
        let h = DetectorHarness()
        let events = prepare(h, managed: true)
        let service = MeetingCallObservationService(automaticScheduling: false)
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        let request = expectation(description: "Ready on the event, without a scheduler tick")
        h.detector.onPromptRequested = { [weak h] prompt in
            XCTAssertTrue(h?.detector.canStart(episodeID: prompt.episodeID) == true)
            request.fulfill()
        }
        service.attachDetection(h.detector)
        h.audioProcessActivity.duringRead = {
            for _ in 0..<50 { events.changed?() }
        }
        events.changed?()
        await fulfillment(of: [request], timeout: 1)
        await service.shutdown()
        XCTAssertNil(events.changed)
        XCTAssertEqual(h.audioProcessActivity.snapshots, 2)
        XCTAssertEqual(h.browserReader.readPIDs, [8])
    }

    func testGlobalMicEdgeCannotCreditAnIdleBrowserOrTriggerPeriodicReads() async {
        let h = DetectorHarness()
        _ = prepare(h)
        defer { h.detector.stop() }
        h.browserReader.result = call
        h.workspace.onEvent?(.init(kind: .activated, bundleIdentifier: chrome, processID: 8))
        h.mic.onEdge?(.init(isActive: true))
        await h.detector.pollTick()
        for _ in 0..<10 {
            h.advance(2)
            await h.detector.pollTick()
        }
        XCTAssertEqual(h.audioProcessActivity.snapshots, 1)
        XCTAssertTrue(h.browserReader.readPIDs.isEmpty)
        XCTAssertTrue(h.prompts.isEmpty)
    }

    func testAudioSettingsAndMeetPreviewNeverProposeRecording() async {
        for bundle in ["us.zoom.xos", "com.microsoft.teams2", unknown, chrome] {
            let h = DetectorHarness()
            let events = prepare(h)
            defer { h.detector.stop() }
            h.audioProcessActivity.reading = snapshot(bundle, output: true)
            h.windowProvider.windows = [.init(processID: 8, windowID: 55, title: "Audio Settings", layer: 0)]
            h.browserReader.result = .init(host: call.host, path: call.path)
            events.changed?()
            await h.detector.pollTick()
            h.browserReader.result?.communicationCallState = .prejoin
            h.advance(5)
            await h.detector.pollTick()
            XCTAssertTrue(h.prompts.isEmpty, bundle)
        }
    }

    func testJoinAfterLongPreviewUsesFocusWithoutReopeningMicrophone() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.browserReader.result = .init(host: call.host, path: call.path, communicationCallState: .prejoin)
        h.audioProcessActivity.reading = snapshot(chrome)
        events.changed?()
        await h.detector.pollTick()
        XCTAssertEqual(h.workspace.pendingPID, 8)
        let wake = try XCTUnwrap(h.workspace.focusChanged)
        h.advance(180)
        var wakes = 0
        h.detector.onDetectionWakeup = { wakes += 1 }
        for _ in 0..<80 { wake() }
        XCTAssertEqual(wakes, 1)
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty, "Focus is not a connection")
        h.advance(0.3)
        h.browserReader.result = call
        wake()
        XCTAssertEqual(wakes, 2)
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertNil(h.workspace.pendingPID)
        h.advance(1)
        wake()
        XCTAssertEqual(wakes, 2)
    }

    func testBrowserJoinFromBackgroundNeedsTheVerifiedPreviewInTheSameRoom() async {
        for sameRoom in [true, false] {
            let h = DetectorHarness()
            let events = prepare(h)
            defer { h.detector.stop() }
            h.workspace.frontmostProcessID = 64
            h.audioProcessActivity.reading = snapshot(chrome)
            h.browserReader.result = .init(
                host: call.host, path: call.path, communicationCallState: .prejoin, communicationModuleID: "google-meet"
            )
            events.changed?()
            await h.detector.pollTick()
            XCTAssertEqual(h.workspace.pendingPID, 8)
            XCTAssertTrue(h.prompts.isEmpty)
            h.browserReader.result = call
            if !sameRoom { h.browserReader.result?.path = "/zyx-wvut-srq" }
            h.workspace.focusChanged?()
            await h.detector.pollTick()
            XCTAssertEqual(h.prompts.count, sameRoom ? 1 : 0)
        }
    }

    func testJoinFocusCanRediscoverToolbarBeforeTheNextTimerTick() async throws {
        XCTAssertLessThan(MeetingCommunicationAXProbe.discoveryInterval(browser: true, document: call.host, windowID: nil), 0.23)
        XCTAssertEqual(MeetingCommunicationAXProbe.discoveryInterval(browser: true, document: call.host, windowID: 8), 1)
        XCTAssertEqual(MeetingCommunicationAXProbe.discoveryInterval(browser: false, document: nil, windowID: nil), 1)
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = .init(
            host: call.host, path: call.path, communicationCallState: .prejoin, communicationModuleID: "google-meet"
        )
        events.changed?()
        await h.detector.pollTick()
        h.workspace.focusChanged?()
        await h.detector.pollTick()
        h.browserReader.result = call
        let retry = expectation(description: "One retry when the toolbar appears after focus")
        h.detector.onDetectionWakeup = { retry.fulfill() }
        await fulfillment(of: [retry], timeout: 1)
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertNil(h.workspace.pendingPID)
    }

    func testLobbyDisappearingWithoutAnyNewAudioOrFocusWakesAndStopsWhenConnected() async {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.workspace.frontmostProcessID = 77
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = .init(
            host: call.host, path: call.path, communicationCallState: .prejoin, communicationModuleID: "google-meet"
        )
        events.changed?()
        await h.detector.pollTick()
        // Drain the audio setup burst before testing the independent UI transition.
        try? await Task.sleep(for: .milliseconds(650))
        h.advance(4)
        h.browserReader.result?.communicationCallState = nil
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        let recheck = expectation(description: "Lobby removal alone schedules another check")
        h.detector.onDetectionWakeup = { recheck.fulfill() }
        await fulfillment(of: [recheck], timeout: 1.5)
        h.browserReader.result = call
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertNil(h.workspace.pendingPID)
    }

    func testTelemostTransitionWithoutReadablePreviewRechecksAfterFocus() async {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        events.changed?()
        await h.detector.pollTick()
        try? await Task.sleep(for: .milliseconds(650))
        h.advance(10)
        h.workspace.focusChanged?()
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        let retry = expectation(description: "Delayed controls after an empty browser surface")
        h.detector.onDetectionWakeup = { retry.fulfill() }
        await fulfillment(of: [retry], timeout: 1)
        h.browserReader.result = .init(
            host: "telemost.yandex.ru", path: "/j/12345678901234", callState: .inCall,
            communicationCallState: .inCall, communicationModuleID: "yandex-telemost"
        )
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.map(\.communicationModuleID), ["yandex-telemost"])
        XCTAssertNil(h.workspace.pendingPID)
    }

    func testSlowOwnerAndMissingControlsDoNotRetireAndReofferTheSameCall() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        events.changed?()
        await h.detector.pollTick()
        let first = try XCTUnwrap(h.prompts.first)
        XCTAssertNotNil(h.detector.automaticTarget)
        h.audioProcessActivity.reading = .init(processes: [], owners: [], queryState: .unknown)
        events.changed?()
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        h.browserReader.result = nil
        for _ in 0..<3 {
            h.advance(65)
            await h.detector.pollTick()
            XCTAssertFalse(h.detector.canStart(episodeID: first.episodeID))
        }
        h.advance(3)
        h.audioProcessActivity.reading = snapshot(chrome)
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        h.advance(3)
        h.browserReader.result = call
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
        XCTAssertNotNil(h.detector.automaticTarget)
        XCTAssertTrue(h.detector.canStart(episodeID: first.episodeID))
        h.browserReader.result?.callState = .ended
        h.browserReader.result?.communicationCallState = .ended
        events.changed?()
        await h.detector.pollTick()
        XCTAssertFalse(h.detector.canStart(episodeID: first.episodeID))
    }

    func testImmediatePreviewPollDoesNotPostponeTheScheduledBrowserRead() async {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = .init(host: call.host, path: call.path, communicationCallState: .prejoin)
        events.changed?()
        await h.detector.pollTick()
        await h.detector.pollTick()
        h.advance(0.3)
        h.workspace.focusChanged?()
        await h.detector.pollTick()
        h.advance(1.71)
        h.browserReader.result = call
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testPendingFocusStopsOnSwitchReleaseAndLock() async {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(unknown)
        events.changed?()
        await h.detector.pollTick()
        XCTAssertEqual(h.workspace.pendingPID, 8)
        h.workspace.frontmostProcessID = 9
        h.workspace.onEvent?(.init(kind: .activated, bundleIdentifier: "example.other", processID: 9))
        XCTAssertNil(h.workspace.pendingPID)
        h.workspace.frontmostProcessID = 8
        await h.detector.pollTick()
        XCTAssertEqual(h.workspace.pendingPID, 8)
        h.audioProcessActivity.reading = snapshot(unknown, input: false)
        events.changed?()
        await h.detector.pollTick()
        XCTAssertNil(h.workspace.pendingPID)
        h.audioProcessActivity.reading = snapshot(unknown)
        events.changed?()
        await h.detector.pollTick()
        XCTAssertEqual(h.workspace.pendingPID, 8)
        h.detector.disarmAndClearTransientState()
        XCTAssertNil(h.workspace.pendingPID)
        XCTAssertTrue(h.prompts.isEmpty)
    }

    func testZoomAudioMeterWithHiddenAppWindowCannotPromptOnDelayedActivation() async {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.workspace.frontmostProcessID = 23
        h.audioProcessActivity.reading = snapshot("us.zoom.xos", output: true)
        h.windowProvider.windows = [
            .init(processID: 8, windowID: 31, title: "Zoom", layer: 0, isOnScreen: false),
            .init(processID: 8, windowID: 32, title: "Zoom Workplace", layer: 0),
            .init(processID: 8, windowID: 33, title: "Settings", layer: 0)
        ]
        events.changed?()
        await h.detector.pollTick()
        h.advance(11.4)
        h.workspace.frontmostProcessID = 8
        h.workspace.onEvent?(.init(kind: .activated, bundleIdentifier: "us.zoom.xos", processID: 8))
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        XCTAssertTrue(h.prompts.isEmpty)
        h.windowProvider.windows[0].title = "Zoom Meeting"
        await h.detector.pollTick()
        h.windowProvider.windows[0].title = "Zoom"
        h.windowProvider.windows[0].isOnScreen = true
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        h.windowProvider.windows[0].communicationCallState = .inCall
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
    }

    func testEmptyZoomWindowListOnlyAcceptsTheFocusedOwnersConference() {
        let main = "zm.meeting.window.main"
        XCTAssertEqual(CGWindowSnapshotProvider.titleWindows([1]) { XCTFail(); return nil }, [1])
        XCTAssertEqual(CGWindowSnapshotProvider.titleWindows([]) { (2, true, main) }, [2])
        XCTAssertEqual(CGWindowSnapshotProvider.titleWindows([]) { (2, false, main) }, [])
        XCTAssertEqual(CGWindowSnapshotProvider.titleWindows([]) { (2, true, "settings") }, [])
        XCTAssertEqual(CGWindowSnapshotProvider.titleWindows([]) { (2, true, nil) }, [])
    }

    func testBackgroundZoomRequiresOneSpecificMeetingInBothWindowLists() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.workspace.frontmostProcessID = 99
        h.audioProcessActivity.reading = snapshot("us.zoom.xos")
        h.windowProvider.windows = [
            .init(processID: 8, windowID: 31, title: "Zoom Meeting", layer: 0, isOnScreen: false),
            .init(processID: 8, windowID: 32, title: "Zoom Workplace", layer: 0, isOnScreen: false)
        ]
        for titles in [["Zoom"], ["Zoom Webinar"], ["Zoom Meeting", "Zoom Meeting"]] {
            h.windowProvider.axTitles = titles
            events.changed?()
            await h.detector.pollTick()
            XCTAssertTrue(h.prompts.isEmpty)
        }
        h.windowProvider.axTitles = ["Zoom Meeting", "Zoom Workplace"]
        events.changed?()
        await h.detector.pollTick()
        let id = try XCTUnwrap(h.prompts.first?.episodeID)
        let live = await h.detector.verifyStart(episodeID: id)
        XCTAssertTrue(live)
        h.windowProvider.axTitles = ["Settings", "Zoom Workplace"]
        let gone = await h.detector.verifyStart(episodeID: id)
        XCTAssertFalse(gone)
    }

    func testPendingFocusInSettingsDoesNotInvalidateAnotherCallsStart() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.browserReader.result = call
        var sample = snapshot(chrome)
        h.audioProcessActivity.reading = sample
        events.changed?()
        await h.detector.pollTick()
        let id = try XCTUnwrap(h.prompts.first?.episodeID)
        var zoom = snapshot("us.zoom.xos")
        zoom.owners[0].processID = 9
        zoom.processes[0].processID = 40
        sample.owners += zoom.owners
        sample.processes += zoom.processes
        h.audioProcessActivity.reading = sample
        h.workspace.frontmostProcessID = 9
        events.changed?()
        await h.detector.pollTick()
        XCTAssertEqual(h.workspace.pendingPID, 9)
        h.workspace.focusChanged?()
        XCTAssertTrue(h.detector.canStart(episodeID: id))
        events.changed?()
        XCTAssertFalse(h.detector.canStart(episodeID: id))
    }

    func testSystemRecordingCanObserveLaterUnregisteredCallWithoutPrompt() async {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.gate.isIdle = false
        let session = MeetingSessionID()
        h.detector.awaitDetectedCall(sessionID: session, applicationBundleIdentifier: nil)
        h.audioProcessActivity.reading = snapshot(unknown)
        h.windowProvider.match = .init(windowID: 42, documentID: nil)
        events.changed?()
        await h.detector.pollTick()
        h.audioProcessActivity.reading = snapshot(unknown, input: false)
        h.windowProvider.match = nil
        events.changed?()
        await h.detector.pollTick()
        h.advance(MeetingAutoDetector.endSignalGraceSeconds + 1)
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        XCTAssertEqual(h.detector.pendingEndConfirmationSessionID, session)
    }

    func testZoomOutputAloneNeedsMeetingWindowAndRechecksItOnTap() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot("us.zoom.xos", input: false, output: true)
        h.windowProvider.windows = [.init(processID: 8, windowID: 33, title: "Zoom Workplace", layer: 0)]
        events.changed?()
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        h.windowProvider.windows[0].title = "Zoom Meeting"
        events.changed?()
        await h.detector.pollTick()
        let id = try XCTUnwrap(h.prompts.first?.episodeID)
        let connected = await h.detector.verifyStart(episodeID: id)
        XCTAssertTrue(connected)
        h.windowProvider.windows[0].title = "Audio Settings"
        let stale = await h.detector.verifyStart(episodeID: id)
        XCTAssertFalse(stale)
    }

    func testRedactedZoomBindsOneWindowAtBothChecksAndRespectsLobby() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot("us.zoom.xos")
        h.windowProvider.windows = [
            .init(processID: 8, windowID: 33, title: nil, layer: 0),
            .init(processID: 8, windowID: 44, title: nil, layer: 0)
        ]
        h.windowProvider.axTitles = ["Zoom Meeting"]
        events.changed?()
        await h.detector.pollTick()
        XCTAssertTrue(h.prompts.isEmpty)
        h.windowProvider.windows.removeLast()
        await h.detector.pollTick()
        let id = try XCTUnwrap(h.prompts.first?.episodeID)
        let live = await h.detector.verifyStart(episodeID: id)
        XCTAssertTrue(live)
        h.windowProvider.windows[0].communicationCallState = .prejoin
        h.windowProvider.windows[0].title = "Zoom Meeting"
        let prejoin = await h.detector.verifyStart(episodeID: id)
        XCTAssertFalse(prejoin)
    }

    func testInstalledWebAppUsesParentBrowserInputWhenAlreadyInFront() async throws {
        let h = DetectorHarness()
        let webApp = "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan"
        h.workspace.running = [.init(kind: .launched, bundleIdentifier: webApp, processID: 20)]
        let events = prepare(h)
        defer { h.detector.stop() }
        h.workspace.frontmostProcessID = 20
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        events.changed?()
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.map(\.pid), [20])
    }

    func testConfirmedBrowserWindowInBackgroundRechecksExactWindowBeforeStart() async throws {
        let h = DetectorHarness()
        let changes = prepare(h)
        defer { h.detector.stop() }
        h.workspace.frontmostProcessID = 21
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        h.browserReader.result?.verifiedWindowID = 302
        changes.changed?()
        await h.detector.pollTick()
        let id = try XCTUnwrap(h.prompts.first?.episodeID)
        let initial = await h.detector.verifyStart(episodeID: id)
        XCTAssertTrue(initial)
        h.browserReader.result?.verifiedWindowID = 303
        let changed = await h.detector.verifyStart(episodeID: id)
        XCTAssertFalse(changed)
        changes.changed?()
        await h.detector.pollTick()
        XCTAssertNil(h.detector.automaticTarget)
        XCTAssertFalse(h.detector.canStart(episodeID: id))
    }

    func testBrowserRequiresLiveControlsAndSameRoomAtTap() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        events.changed?()
        await h.detector.pollTick()
        let id = try XCTUnwrap(h.prompts.first?.episodeID)
        let connected = await h.detector.verifyStart(episodeID: id)
        XCTAssertTrue(connected)
        h.browserReader.result?.path = "/xyz-abcd-efg"
        let stale = await h.detector.verifyStart(episodeID: id)
        XCTAssertFalse(stale)
        events.changed?()
        XCTAssertFalse(h.detector.canStart(episodeID: id))
        h.audioProcessActivity.reading = snapshot(chrome, input: false)
        await h.detector.pollTick()
        XCTAssertFalse(h.detector.startTapped(episodeID: id))
    }

    func testUnregisteredNativeAndBrowserCallsNeedCurrentForegroundAndStableDocument() async throws {
        for bundle in [unknown, chrome] {
            let h = DetectorHarness()
            let events = prepare(h)
            defer { h.detector.stop() }
            h.workspace.frontmostProcessID = 7
            h.audioProcessActivity.reading = snapshot(bundle)
            h.browserReader.result = .init(host: "meet.jit.si", path: "/room")
            h.windowProvider.match = .init(windowID: 42, documentID: bundle == chrome ? 1 : nil)
            events.changed?()
            await h.detector.pollTick()
            XCTAssertTrue(h.windowProvider.scans.isEmpty)
            XCTAssertTrue(h.prompts.isEmpty)
            h.workspace.frontmostProcessID = 8
            h.workspace.onEvent?(.init(kind: .activated, bundleIdentifier: bundle, processID: 8))
            await h.detector.pollTick()
            let id = try XCTUnwrap(h.prompts.first?.episodeID)
            h.windowProvider.match?.microphoneState = .muted
            let connected = await h.detector.verifyStart(episodeID: id)
            XCTAssertTrue(connected)
            h.windowProvider.match = .init(windowID: bundle == chrome ? 42 : 43, documentID: bundle == chrome ? 2 : nil)
            let stale = await h.detector.verifyStart(episodeID: id)
            XCTAssertFalse(stale)
            h.detector.disarmAndClearTransientState()
            XCTAssertNil(events.changed)
            XCTAssertFalse(h.detector.canStart(episodeID: id))
            h.detector.rearmAfterTransientDisarm(screenJustUnlocked: true)
            XCTAssertNotNil(events.changed)
        }
    }

    func testMuteWithSameGenericControlsDoesNotEndCall() async throws {
        for bundle in [unknown, chrome] {
            let h = DetectorHarness()
            let events = prepare(h)
            defer { h.detector.stop() }
            h.audioProcessActivity.reading = snapshot(bundle)
            h.windowProvider.match = .init(windowID: 42, documentID: bundle == chrome ? 1 : nil)
            events.changed?()
            await h.detector.pollTick()
            let id = try XCTUnwrap(h.prompts.first?.episodeID)
            XCTAssertTrue(h.detector.startTapped(episodeID: id))
            h.gate.isIdle = false
            h.audioProcessActivity.reading = snapshot(bundle, input: false)
            events.changed?()
            await h.detector.pollTick()
            h.advance(MeetingAutoDetector.endSignalGraceSeconds + 1)
            await h.detector.pollTick()
            XCTAssertEqual(h.nudges, 0, bundle)
            XCTAssertEqual(h.prompts.count, 1)
        }
    }

    func testDisabledDetectionDoesNotReadDocumentsOrKeepSubscriptions() async {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        XCTAssertEqual(h.mic.starts, 1)
        h.flags.browserEnabled = false
        h.audioProcessActivity.reading = snapshot(chrome)
        h.browserReader.result = call
        events.changed?()
        await h.detector.pollTick()
        XCTAssertTrue(h.browserReader.readPIDs.isEmpty)
        XCTAssertTrue(h.windowProvider.scans.isEmpty)
        XCTAssertNotNil(h.mic.onEdge)
        XCTAssertEqual(h.mic.stops, 0)
        h.flags.nativeEnabled = false
        await h.detector.pollTick()
        XCTAssertNil(h.mic.onEdge)
        XCTAssertEqual(h.mic.stops, 1)
        XCTAssertNil(events.changed)
        XCTAssertTrue(h.prompts.isEmpty)
    }

    func testManualEndWatchOwnsTheOnlyMicrophoneSubscriptionWhenDetectionIsOff() async {
        let h = DetectorHarness()
        h.flags.nativeEnabled = false
        h.flags.browserEnabled = false
        let changes = self.prepare(h)
        defer { h.detector.stop() }
        await h.detector.pollTick()
        XCTAssertNil(changes.changed)
        XCTAssertNil(h.mic.onEdge)
        XCTAssertEqual(h.mic.starts, 0)
        h.detector.awaitDetectedCall(sessionID: MeetingSessionID(), applicationBundleIdentifier: nil)
        await h.detector.pollTick()
        await h.detector.pollTick()
        XCTAssertEqual(h.mic.starts, 1)
        XCTAssertNotNil(changes.changed)
        XCTAssertNotNil(h.mic.onEdge)
        h.detector.recordingStopped()
        await h.detector.pollTick()
        await h.detector.pollTick()
        XCTAssertEqual(h.mic.stops, 1)
        XCTAssertNil(changes.changed)
        XCTAssertNil(h.mic.onEdge)
    }

    func testPageCallbacksExpireEvenWhenNativeDetectionStaysEnabled() async throws {
        let h = DetectorHarness()
        let pages = PageChanges()
        h.browserReader.signalSource = pages
        let changes = prepare(h)
        defer { h.detector.stop() }
        let stale = try XCTUnwrap(pages.changed)
        h.flags.browserEnabled = false
        await h.detector.pollTick()
        XCTAssertNil(pages.changed)
        XCTAssertNotNil(changes.changed)
        h.flags.browserEnabled = true
        await h.detector.pollTick()
        let current = try XCTUnwrap(pages.changed)
        var wakes = 0
        h.detector.onDetectionWakeup = { wakes += 1 }
        stale()
        XCTAssertEqual(wakes, 0)
        current()
        XCTAssertEqual(wakes, 1)
        XCTAssertEqual(h.mic.starts, 1)
        XCTAssertEqual(h.mic.stops, 0)
    }

    func testDeviceOnlyReleaseRetiresPersistentWindowWhileDetectionIsOff() async throws {
        let h = DetectorHarness()
        h.flags.browserEnabled = false
        h.detector.start(externallyDriven: true)
        defer { h.detector.stop() }
        let first = try XCTUnwrap(h.confirmTeams())
        h.detector.timeoutDismissed(episodeID: first)
        let oldEdge = try XCTUnwrap(h.mic.onEdge)
        oldEdge(.init(isActive: false))
        h.flags.nativeEnabled = false
        await h.detector.pollTick()
        h.advance(MeetingAutoDetector.micReleaseEpisodeEndSeconds + 1)
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
        h.flags.nativeEnabled = true
        h.windowProvider.windows = [.init(processID: 300, windowID: 950, title: nil, layer: 0)]
        await h.detector.pollTick()
        XCTAssertEqual(h.prompts.count, 1)
        let second = try XCTUnwrap(h.confirmTeams())
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(h.prompts.count, 2)
    }

    func testMicrophoneCallbacksAreInvalidAcrossLockAndToggle() async throws {
        let h = DetectorHarness()
        h.flags.nativeEnabled = false
        let changes = self.prepare(h)
        defer { h.detector.stop() }
        let beforeLock = try XCTUnwrap(h.mic.onEdge)
        let ownerBeforeLock = try XCTUnwrap(changes.changed)
        h.detector.disarmAndClearTransientState()
        XCTAssertNil(changes.changed)
        XCTAssertNil(h.mic.onEdge)
        XCTAssertEqual(h.mic.stops, 1)
        h.detector.rearmAfterTransientDisarm()
        let beforeToggle = try XCTUnwrap(h.mic.onEdge)
        let ownerBeforeToggle = try XCTUnwrap(changes.changed)
        XCTAssertEqual(h.mic.starts, 2)
        h.flags.browserEnabled = false
        await h.detector.pollTick()
        XCTAssertEqual(h.mic.stops, 2)
        h.flags.browserEnabled = true
        await h.detector.pollTick()
        let current = try XCTUnwrap(h.mic.onEdge)
        XCTAssertEqual(h.mic.starts, 3)
        var wakes = 0
        h.detector.onDetectionWakeup = { wakes += 1 }
        beforeLock(.init(isActive: true))
        beforeToggle(.init(isActive: false))
        ownerBeforeLock()
        ownerBeforeToggle()
        XCTAssertEqual(wakes, 0)
        current(.init(isActive: true))
        XCTAssertEqual(wakes, 1)
        h.detector.stop()
        current(.init(isActive: false))
        XCTAssertEqual(wakes, 1)
        XCTAssertNil(h.mic.onEdge)
        XCTAssertEqual(h.mic.stops, 3)
    }

    func testDeviceOnlyMicrophoneDoesNotDependOnProcessEventSupport() async throws {
        let h = DetectorHarness()
        h.flags.nativeEnabled = false
        h.flags.browserEnabled = false
        XCTAssertNil(h.audioProcessActivity.inputEvents)
        h.detector.start(externallyDriven: true)
        defer { h.detector.stop() }
        XCTAssertEqual(h.mic.starts, 0)
        h.flags.browserEnabled = true
        await h.detector.pollTick()
        XCTAssertEqual(h.mic.starts, 1)
        let current = try XCTUnwrap(h.mic.onEdge)
        current(.init(isActive: true))
        current(.init(isActive: false))
        h.flags.browserEnabled = false
        await h.detector.pollTick()
        XCTAssertNil(h.mic.onEdge)
        XCTAssertEqual(h.mic.stops, 1)
        h.flags.nativeEnabled = true
        await h.detector.pollTick()
        XCTAssertNotNil(h.mic.onEdge)
        XCTAssertEqual(h.mic.starts, 2)
        h.detector.stop()
        XCTAssertEqual(h.mic.stops, 2)
    }

    func testAmbiguousHelperDoesNotSuppressUnrelatedVerifiedCallAndUnknownBlocksTap() async throws {
        let h = DetectorHarness()
        let events = prepare(h)
        defer { h.detector.stop() }
        var sample = snapshot(chrome)
        let other = snapshot(unknown)
        sample.processes += other.processes
        sample.processes[1].processID = 77
        for pid: Int32 in [11, 12] {
            var owner = other.owners[0]
            owner.processID = pid
            sample.owners.append(owner)
        }
        h.audioProcessActivity.reading = sample
        h.browserReader.result = call
        events.changed?()
        await h.detector.pollTick()
        let id = try XCTUnwrap(h.prompts.first?.episodeID)
        h.audioProcessActivity.reading?.queryState = .unknown
        events.changed?()
        await h.detector.pollTick()
        XCTAssertFalse(h.detector.canStart(episodeID: id))
        h.audioProcessActivity.reading?.queryState = .valid
        await h.detector.pollTick()
        XCTAssertTrue(h.detector.canStart(episodeID: id))
        XCTAssertEqual(h.prompts.count, 1)
    }
}
