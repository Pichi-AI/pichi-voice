import Foundation

// Pichi check of the meeting end watch across a lock. It extends the probe type of
// MeetingEndCountdownTests.swift, a parent file, and runs from the same runner.
extension MeetingEndCountdownTests {
    static func endWatchRecognizesOnlyTheKnownRoom() {
        guard let session = UUID(uuidString: "00000000-0000-4000-8000-000000000001") else {
            fatalError("Invalid fixture session")
        }
        let page = MeetingBrowserSignal.Room(
            session: session,
            provider: "google-meet",
            tag: "e635ff8344451b00b392a97064723bf7b098f2426ef4f98d34912d5e0473fc9b"
        )
        self.check(page.matches(document: "https://meet.google.com/abc-defg-hij") == true, "The same room confirms the page")
        self.check(page.matches(document: "https://meet.google.com/abc-defg-hik") == false, "A second room is different")
        self.check(page.matches(document: "https://meet.google.com/") == nil, "The home page cannot identify a call")
        self.check(page.matches(document: nil) == nil, "An unreadable tab cannot identify a call")
    }

    static func endWatchReturnsAfterLockAndUnlock() {
        let h = DetectorHarness()
        h.detector.sessionInfo = { [:] }
        h.detector.start(externallyDriven: true)
        // What the live monitor reports as already running when the detector starts.
        h.detector.handleBackfill([.init(kind: .launched, bundleIdentifier: "com.microsoft.teams2", processID: 300)])
        defer { h.detector.stop() }
        let services = AppServices()
        let coordinator = MeetingSessionCoordinator()
        let id = UUID()
        coordinator.state = .recording(id)
        coordinator.activeSession = .init(id: id, mode: .onlineCall, capturedApplication: .init(bundleIdentifier: "com.microsoft.teams2", processID: 300, displayName: "Teams"))
        services._meetingSessionCoordinator = coordinator
        services._meetingAutoDetector = h.detector
        services.wireTarget(h.detector)
        h.gate.isIdle = false
        AppServices.synchronizeMeetingEndWatch(state: coordinator.state, session: coordinator.activeSession, detector: h.detector)
        h.detector.handleAudioProcessActivity(true, pid: 300, at: h.clock.now())
        h.detector.disarmAndClearTransientState()
        h.advance(60)
        h.detector.rearmAfterTransientDisarm(screenJustUnlocked: true)
        h.detector.handleAudioProcessActivity(true, pid: 300, at: h.clock.now())
        h.detector.handleAudioProcessActivity(false, pid: 300, at: h.clock.now())
        h.advance(MeetingAutoDetector.endSignalGraceSeconds + 1)
        h.detector.tick(at: h.clock.now())
        self.check(h.nudges == 1, "A recording that kept running across a lock is asked about when its call ends")
    }
}
