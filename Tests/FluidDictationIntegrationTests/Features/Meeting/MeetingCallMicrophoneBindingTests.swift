import Foundation
import PichiCallObservation
import XCTest
@testable import FluidVoice_Debug

private final nonisolated class BindingProbe: MeetingCommunicationObservationReading, @unchecked Sendable {
    let bundle = "com.apple.Safari"
    let url = "https://telemost.yandex.ru/j/fixture"
    private let lock = NSLock()
    private var states: [Int32: (String, Int)] = [:]
    private var requests: [Int32] = []
    var unavailablePID: Int32?
    var onRead: (@Sendable (Int32) -> Void)?

    func configure(_ values: [Int32: (String, Int)]) { self.lock.withLock { self.states = values } }
    var visited: [Int32] { self.lock.withLock { self.requests } }
    func request(application: MeetingApplicationIdentity, boundWindowID: UInt32?, boundDocument: String?, modules: MeetingCommunicationModuleSnapshot,
                 completion: @escaping @Sendable ([MeetingCommunicationObservation]?) -> Void) {
        let pid = application.processID ?? 0
        let value = self.lock.withLock { self.requests.append(pid); return self.states[pid] }
        if pid == self.unavailablePID { completion(nil) }
        else if let (label, version) = value {
            let snapshot = CommunicationObservationSnapshot(bundleIdentifier: self.bundle, processID: pid, windowID: 7, documentURL: self.url,
                controls: [.init(role: "AXButton", labels: ["Выйти из встречи"]), .init(role: "AXButton", labels: [label])])
            if let evidence = modules.resolve(snapshot) {
                completion([.init(snapshot: snapshot, evidence: evidence, acquiredAtHostTime: mach_absolute_time(), documentVersion: version)])
            } else { completion([]) }
        } else { completion([]) }
        self.onRead?(pid)
    }
    func ownsFocus(application: MeetingApplicationIdentity, windowID: UInt32, boundDocument: String?) -> Bool { false }
}

private final nonisolated class BindingStates: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MeetingMicrophoneMuteState] = []
    let arrivals: [XCTestExpectation]
    init(_ arrivals: [XCTestExpectation]) { self.arrivals = arrivals }
    func append(_ value: MeetingMicrophoneMuteObservation) {
        let index = self.lock.withLock { self.values.append(value.state); return self.values.count - 1 }
        if index < self.arrivals.count { self.arrivals[index].fulfill() }
    }
    var states: [MeetingMicrophoneMuteState] { self.lock.withLock { self.values } }
}

final class MeetingCallMicrophoneBindingTests: XCTestCase {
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
        observer.start(externallyDriven: true)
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
        observer.start(externallyDriven: true)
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
        observer.start(externallyDriven: true)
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
        monitor.start(externallyDriven: true)
        await fulfillment(of: [start], timeout: 2)
        await monitor.stop()
        XCTAssertEqual(states.states, [.muted])
    }
}
