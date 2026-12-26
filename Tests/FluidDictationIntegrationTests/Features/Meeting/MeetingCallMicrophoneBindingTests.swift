import ApplicationServices
import Foundation
import PichiCallObservation
import XCTest
@testable import FluidVoice_Debug

private final nonisolated class BindingProbe: MeetingCommunicationObservationReading, @unchecked Sendable {
    let bundle: String
    let url: String
    let leave: String
    private let lock = NSLock()
    private var states: [Int32: (String, Int)] = [:]
    private var requests: [Int32] = []
    var requiresFocusedWindow = false
    var unavailablePID: Int32?
    private var readCallback: (@Sendable (Int32) -> Void)?
    var onRead: (@Sendable (Int32) -> Void)? {
        get { self.lock.withLock { self.readCallback } }
        set { self.lock.withLock { self.readCallback = newValue } }
    }

    init(bundle: String = "com.apple.Safari", url: String = "https://telemost.yandex.ru/j/fixture", leave: String = "Выйти из встречи") {
        self.bundle = bundle
        self.url = url
        self.leave = leave
    }

    func configure(_ values: [Int32: (String, Int)]) { self.lock.withLock { self.states = values } }
    var visited: [Int32] { self.lock.withLock { self.requests } }
    func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?, allowFocusedBrowserWindow: Bool, modules: MeetingCommunicationModuleSnapshot,
                 completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void) {
        let pid = application.processID ?? 0
        let value = self.lock.withLock { self.requests.append(pid); return self.states[pid] }
        if self.requiresFocusedWindow && !allowFocusedBrowserWindow { completion([]) }
        else if pid == self.unavailablePID { completion(nil) }
        else if let (label, frameID) = value {
            let snapshot = CommunicationObservationSnapshot(bundleIdentifier: self.bundle, processID: pid, windowID: 7, documentURL: self.url,
                controls: [.init(role: "AXButton", labels: [self.leave]), .init(role: "AXButton", labels: [label])])
            if let evidence = modules.resolve(snapshot) {
                // Stand-in AX identities distinguish two documents with exactly the same URL.
                let frame = AXUIElementCreateApplication(pid_t(frameID))
                let version = MeetingAXDocumentVersion(urlFingerprint: self.url.hashValue, frames: [frame])
                completion([.init(snapshot: snapshot, evidence: evidence, acquiredAtHostTime: mach_absolute_time(), documentVersion: version)])
            } else { completion([]) }
        } else { completion([]) }
        self.onRead?(pid)
    }
    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?, documentVersion: MeetingAXDocumentVersion?) -> Bool { false }
}

private final nonisolated class TileBindingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = 0.0
    private var readCount = 0
    func recordRead() -> Int { self.lock.withLock { self.readCount += 1; return self.readCount } }
    var reads: Int { self.lock.withLock { self.readCount } }
    var now: Double { self.lock.withLock { self.time } }
    func set(_ value: Double) { self.lock.withLock { self.time = value } }
}

private final nonisolated class BindingStates: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MeetingMicrophoneMuteState] = []
    let arrivals: [XCTestExpectation]
    init(_ arrivals: [XCTestExpectation]) { self.arrivals = arrivals }
    func append(_ value: MeetingMicrophoneMuteObservation) {
        self.appendState(value.state)
    }
    func appendState(_ state: MeetingMicrophoneMuteState) {
        let index = self.lock.withLock { self.values.append(state); return self.values.count - 1 }
        if index < self.arrivals.count { self.arrivals[index].fulfill() }
    }
    var states: [MeetingMicrophoneMuteState] { self.lock.withLock { self.values } }
}

final class MeetingCallMicrophoneBindingTests: XCTestCase {
    func testOnlyBoundBrowserDocumentSuppliesTilesAndStopRetiresReader() async throws {
        let probe = BindingProbe()
        let app = MeetingApplicationIdentity(bundleIdentifier: probe.bundle, processID: 42, displayName: "Browser")
        let requests = (0...4).map { expectation(description: "read bound page \($0)") }
        let clock = TileBindingClock()
        let speakers = MeetingCallSpeakerMonitor(sessionID: UUID(), clock: { clock.now }, readPage: { profile, document, version in
            XCTAssertEqual(profile, TelemostCommunicationModule.speakerPage)
            XCTAssertEqual(document, probe.url)
            XCTAssertEqual(version.urlFingerprint, probe.url.hashValue)
            let index = clock.recordRead() - 1
            if requests.indices.contains(index) { requests[index].fulfill() }
            return [.init(name: "Remote", isSpeaking: true)]
        })
        let observer = MeetingModuleMicrophoneObserver(application: app, snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe, speakers: speakers, handler: { _ in })
        observer.start()
        for second in 0...4 {
            clock.set(100 + Double(second))
            probe.configure([42: ("Выключить микрофон", 1)])
            observer.requestPoll()
            await fulfillment(of: [requests[second]], timeout: 2)
            await speakers.joinCurrentRead()
        }
        let replaced = expectation(description: "Replaced tab observed")
        clock.set(105)
        probe.configure([42: ("Включить микрофон", 2)])
        probe.onRead = { _ in replaced.fulfill() }
        observer.requestPoll()
        await fulfillment(of: [replaced], timeout: 2)
        await observer.stop()
        await speakers.joinCurrentRead()
        await speakers.stop()
        XCTAssertEqual(clock.reads, 5)
        XCTAssertEqual(speakers.takeTimeline()?.turns, [.init(name: "Remote", start: 100, end: 104)])
    }

    func testChromeMeetPassesLaterMuteAndUnmuteToRecordingControl() async {
        let probe = BindingProbe(bundle: "com.google.Chrome", url: "https://meet.google.com/abc-defg-hij", leave: "Leave call")
        probe.requiresFocusedWindow = true
        var application = MeetingApplicationIdentity(bundleIdentifier: probe.bundle, processID: 42, displayName: "Chrome")
        application.capturesAllInstances = true
        let owner = MeetingProcessOwner(processID: 42, bundleIdentifier: probe.bundle, bundlePath: "/fixture")
        let gate = MeetingMicrophonePrivacyGate(configuration: .init(admissionPolicy: .latchedTransitions))
        let initialized = expectation(description: "Recording starts with its microphone enabled")
        let started = expectation(description: "Observer starts before binding")
        let muted = expectation(description: "Meet closes the microphone")
        let reopened = expectation(description: "Meet reopens the microphone")
        let actual = BindingStates([initialized, started, muted, reopened])
        let control = MeetingMicrophoneRecordingControl(gate: gate, publish: actual.appendState)
        let observer = MeetingModuleMicrophoneObserver(
            application: application,
            snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe,
            runningOwners: { [owner] },
            handler: control.observe
        )
        let bound = expectation(description: "Read the connected call before mute")
        probe.onRead = { _ in bound.fulfill() }
        probe.configure([42: ("Turn off microphone", 1)])
        observer.start()
        await fulfillment(of: [initialized, started], timeout: 2)
        observer.requestPoll()
        await fulfillment(of: [bound], timeout: 2)
        probe.onRead = nil
        probe.configure([42: ("Turn on microphone", 1)])
        observer.requestPoll()
        await fulfillment(of: [muted], timeout: 2)
        XCTAssertEqual(actual.states, [.unmuted, .unmuted, .muted])

        let unrelated = expectation(description: "A replaced document cannot reopen the microphone")
        probe.onRead = { _ in unrelated.fulfill() }
        probe.configure([42: ("Turn off microphone", 2)])
        observer.requestPoll()
        await fulfillment(of: [unrelated], timeout: 2)

        // A false unmute from the replaced document would produce an extra mute here.
        let stillMuted = expectation(description: "Read the original call while it is still muted")
        probe.onRead = { _ in stillMuted.fulfill() }
        probe.configure([42: ("Turn on microphone", 1)])
        observer.requestPoll()
        await fulfillment(of: [stillMuted], timeout: 2)

        probe.onRead = nil
        probe.configure([42: ("Turn off microphone", 1)])
        observer.requestPoll()
        await fulfillment(of: [reopened], timeout: 2)
        await observer.stop()
        control.finish()
        await gate.stop()
        XCTAssertEqual(actual.states, [.unmuted, .unmuted, .muted, .unmuted])
    }

    @MainActor
    func testSavedMicrophonePreferenceReopensIndependentlyOfDetection() throws {
        let suite = "MeetingCallMicrophoneBindingTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults, initializeDesktop: false)
        XCTAssertTrue(MeetingTranscriptionSetupDraft(settings: store).followCallMicrophone)
        store.meetingAutoDetectEnabled = false
        store.meetingFollowCallMicrophone = false
        let reopened = SettingsStore(defaults: defaults, initializeDesktop: false)
        XCTAssertFalse(MeetingTranscriptionSetupDraft(settings: reopened).followCallMicrophone)
        reopened.meetingFollowCallMicrophone = true
        XCTAssertFalse(reopened.meetingAutoDetectEnabled)
        XCTAssertTrue(MeetingTranscriptionSetupDraft(settings: reopened).followCallMicrophone)
        let original = MeetingCaptureConfiguration(mode: .systemAudio, title: "Legacy", microphone: .init(captureDeviceID: "fixture", displayName: "Fixture"))
        let data = try JSONEncoder().encode(original)
        XCTAssertNil(try JSONDecoder().decode(MeetingCaptureConfiguration.self, from: data).followCallMicrophone)
    }

    func testSystemAudioBindsOnlyConnectedOwnerAndStaysWithOriginalDocument() async throws {
        let probe = BindingProbe(), owners = [11, 22].map { MeetingProcessOwner(processID: Int32($0), bundleIdentifier: "com.apple.Safari", bundlePath: "/fixture") }
        let arrivals = ["initial", "muted", "unmuted"].map { self.expectation(description: $0) }
        let capture = BindingStates(arrivals)
        let observer = MeetingModuleMicrophoneObserver(application: nil, snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe, runningOwners: { owners }, handler: capture.append)
        probe.configure([22: ("Включить микрофон", 1)])
        observer.start()
        await fulfillment(of: [arrivals[0]], timeout: 2)
        observer.requestPoll()
        await fulfillment(of: [arrivals[1]], timeout: 2)
        let wrongRoom = expectation(description: "observed another room")
        probe.onRead = { _ in wrongRoom.fulfill() }
        probe.configure([11: ("Отключить микрофон", 1), 22: ("Отключить микрофон", 2)])
        observer.requestPoll()
        await fulfillment(of: [wrongRoom], timeout: 2)
        probe.onRead = nil
        probe.configure([22: ("Отключить микрофон", 1)])
        observer.requestPoll()
        await fulfillment(of: [arrivals[2]], timeout: 2)
        await observer.stop()
        XCTAssertEqual(probe.visited, [11, 22, 22, 22])
        XCTAssertEqual(capture.states, [.unmuted, .muted, .unmuted])
    }

    func testBundleWideSourceWithTwoConnectedInstancesDoesNotChooseOne() async throws {
        let probe = BindingProbe()
        let owners = [MeetingProcessOwner(processID: 1, bundleIdentifier: "com.apple.Safari", bundlePath: "/app"),
                      MeetingProcessOwner(processID: 2, bundleIdentifier: "com.apple.Safari", bundlePath: "/app"),
                      MeetingProcessOwner(processID: 3, bundleIdentifier: "com.google.Chrome", bundlePath: "/other")]
        let initial = expectation(description: "initial"), last = expectation(description: "scanned second instance")
        let states = BindingStates([initial])
        var application = MeetingApplicationIdentity(bundleIdentifier: probe.bundle, processID: 1, displayName: "Safari")
        application.capturesAllInstances = true
        let observer = MeetingModuleMicrophoneObserver(application: application, snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe, runningOwners: { owners }, handler: states.append)
        probe.configure([1: ("Включить микрофон", 1), 2: ("Включить микрофон", 1)])
        probe.onRead = { if $0 == 2 { last.fulfill() } }
        observer.start()
        await fulfillment(of: [initial], timeout: 2)
        observer.requestPoll()
        await fulfillment(of: [last], timeout: 2)
        await observer.stop()
        XCTAssertEqual(probe.visited, [1, 2])
        XCTAssertEqual(states.states, [.unmuted])
    }

    func testIncompleteDiscoveryCannotBindTheOnlyRespondingCall() async {
        let probe = BindingProbe()
        let owners = [11, 22].map { MeetingProcessOwner(processID: Int32($0), bundleIdentifier: probe.bundle, bundlePath: "/fixture") }
        probe.configure([11: ("Включить микрофон", 1)])
        probe.unavailablePID = 22
        let initial = expectation(description: "initial"), last = expectation(description: "unavailable second app")
        let states = BindingStates([initial])
        probe.onRead = { if $0 == 22 { last.fulfill() } }
        let observer = MeetingModuleMicrophoneObserver(application: nil, snapshot: MeetingCommunicationModuleHost.snapshot,
            probe: probe, runningOwners: { owners }, handler: states.append)
        observer.start()
        await fulfillment(of: [initial], timeout: 2)
        observer.requestPoll()
        await fulfillment(of: [last], timeout: 2)
        await observer.stop()
        XCTAssertEqual(states.states, [.unmuted])
    }

    func testRenderedHandoffPreservesPreviousDenialUntilRenderedUnmute() {
        let observation = MeetingCommunicationObservation(snapshot: .init(bundleIdentifier: "com.google.Chrome", processID: 1, windowID: 7,
            documentURL: "https://meet.google.com/abc-defg-hij"), evidence: .init(moduleID: "google-meet", callState: .inCall, microphoneState: .unmuted),
            acquiredAtHostTime: mach_absolute_time())
        XCTAssertTrue(MeetingRenderedMicrophoneBinding(observation: observation, previous: .muted).initiallyMuted)
        XCTAssertFalse(MeetingRenderedMicrophoneBinding(observation: observation, previous: .unmuted).initiallyMuted)
    }

    func testRenderedHandoffKeepsFirstObservedMuteWithoutScreenSharingPermission() async {
        let start = self.expectation(description: "first published state")
        let states = BindingStates([start])
        let first = MeetingCommunicationObservation(snapshot: .init(bundleIdentifier: "com.google.Chrome", processID: 1, windowID: 7,
            documentURL: "https://meet.google.com/abc-defg-hij"), evidence: .init(moduleID: "google-meet", callState: .inCall, microphoneState: .muted),
            acquiredAtHostTime: mach_absolute_time())
        let monitor = MeetingMicrophoneMuteMonitor(application: nil, controlPlatform: .googleMeet, binding: .init(observation: first, previous: .unmuted), handler: states.append)
        monitor.start()
        await fulfillment(of: [start], timeout: 2)
        await monitor.stop()
        XCTAssertEqual(states.states, [.muted])
    }
}
